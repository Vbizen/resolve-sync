import AudioToolbox
import AVFoundation
import CoreMedia
import Foundation

/// Safe bridge for calling macOS 14+ async `AVFoundation` metadata APIs from
/// OS / Rayon worker threads (never called from Swift's cooperative pool during sync).
private final class SendableResultBox<T: Sendable>: @unchecked Sendable {
    var result: Result<T, Error>?
}

private struct UncheckedSendableBox<T>: @unchecked Sendable {
    let value: T
}

private struct AVAssetHeaderProbe: Sendable {
    let durationSeconds: Double
    let frameRate: FfiFrameRate?
    let isVfr: Bool
    let quickTimeTimecodeSeconds: Double?
    let sampleRate: UInt32
    let channels: UInt16
    let creationTimestampUnix: Int64?
    let videoWidth: UInt32?
    let videoHeight: UInt32?
    let cameraDeviceId: String?
}

private func runBlockingAsync<T: Sendable>(
    _ operation: @escaping @Sendable () async throws -> T
) throws -> T {
    let semaphore = DispatchSemaphore(value: 0)
    let box = SendableResultBox<T>()
    Task.detached(priority: .userInitiated) {
        do {
            box.result = .success(try await operation())
        } catch {
            box.result = .failure(error)
        }
        semaphore.signal()
    }
    semaphore.wait()
    switch box.result! {
    case .success(let value):
        return value
    case .failure(let error):
        throw error
    }
}

/// Streams multi-channel interleaved PCM with a bounded 30-second probe window:
/// inspects the first 30 seconds via Rust's SMPTE 12M LTC + speech picker, immediately
/// frees unused channels, and streams only the winning speech channel for the rest of the file.
private struct StreamingChannelSelector {
    private let channels: Int
    private let sampleRate: UInt32
    private let probeTargetFrames: Int
    private var probeBuffer: [Float] = []
    private var mono: [Float] = []
    private var chosenChannel: Int?

    init(channels: Int, sampleRate: UInt32, estimatedFrames: Int) {
        let clampedChannels = max(1, channels)
        self.channels = clampedChannels
        self.sampleRate = sampleRate
        self.probeTargetFrames = Int(sampleRate) * 30
        let safeEstimate = max(0, estimatedFrames)
        self.mono.reserveCapacity(safeEstimate)
        if clampedChannels == 1 {
            self.chosenChannel = 0
        } else {
            self.probeBuffer.reserveCapacity(min(safeEstimate, self.probeTargetFrames) * clampedChannels)
        }
    }

    mutating func append(interleaved: UnsafeBufferPointer<Float>) {
        guard !interleaved.isEmpty else { return }
        if channels == 1 {
            mono.append(contentsOf: interleaved)
            return
        }
        if let chosen = chosenChannel {
            let frames = interleaved.count / channels
            var idx = chosen
            for _ in 0..<frames {
                mono.append(interleaved[idx])
                idx += channels
            }
            return
        }
        probeBuffer.append(contentsOf: interleaved)
        if probeBuffer.count / channels >= probeTargetFrames {
            resolveProbeChannel()
        }
    }

    mutating func finalize() -> [Float] {
        if chosenChannel == nil && !probeBuffer.isEmpty {
            resolveProbeChannel()
        }
        return mono
    }

    private mutating func resolveProbeChannel() {
        guard chosenChannel == nil, !probeBuffer.isEmpty else { return }
        let frames = probeBuffer.count / channels
        let analysis = analyzePcmChannelsNative(
            interleaved: probeBuffer,
            channels: UInt16(channels),
            sampleRate: sampleRate
        )
        let chosen = min(Int(analysis.bestSpeechChannel), channels - 1)
        chosenChannel = chosen

        var idx = chosen
        for _ in 0..<frames {
            mono.append(probeBuffer[idx])
            idx += channels
        }
        // Release all losing channels immediately so long 4–8ch recordings use ~1x RAM.
        probeBuffer.removeAll(keepingCapacity: false)
    }
}

/// Native macOS `ForeignMediaDecoder` engineered for ultra-fast parallel probing,
/// bounded memory usage on multi-channel field recordings, and zero deadlocks:
/// 1. Pure-Rust SMPTE ST 377-1 MXF KLV reader for cinema MXF (Sony FX6/FX9, Canon C-series, ARRI).
/// 2. Pure audio files (WAV/BWF/AIFF/MP3/M4A/AAC/CAF/FLAC) decode synchronously via
///    `AudioToolbox` (`ExtAudioFile`), bypassing Swift concurrency & AVAssetReader completely.
/// 3. Video files (MOV/MP4/M4V) open with `AVURLAssetPreferPreciseDurationAndTimingKey: false`
///    (< 1 ms `moov` parse), read embedded QuickTime `tmcd`/`tc64` or Sony XAVC `<LtcChangeTable>`
///    timecode, and decode ONLY the winning audio channel synchronously via `AVAssetReaderTrackOutput`.
/// 4. Non-AVFoundation containers (MTS, M2TS, BRAW, MKV, AVI, exotic codecs) fall back automatically
///    to lazily discovered `ffmpeg`/`ffprobe` (`-vn -sn -dn`) via `FFmpegFallback`.
public final class AVFoundationMediaDecoder: ForeignMediaDecoder, @unchecked Sendable {
    public static let supportedExtensions: Set<String> = [
        "mov", "mp4", "m4v", "mxf", "mts", "m2ts", "mkv", "avi", "webm",
        "braw", "crm", "nev", "r3d",
        "wav", "bwf", "mp3", "aac", "m4a", "aif", "aiff", "caf", "flac"
    ]

    public static let audioOnlyExtensions: Set<String> = [
        "wav", "bwf", "mp3", "aac", "m4a", "aif", "aiff", "caf", "flac"
    ]

    private static let ffmpegPreferredExtensions: Set<String> = [
        "mxf", "mts", "m2ts", "mkv", "avi", "webm", "braw", "crm", "nev", "r3d"
    ]

    /// Adaptive storage-aware decode gates so local NVMe SSDs run at full CPU concurrency while
    /// external HDDs and Synology NAS / SMB shares never thrash with excessive simultaneous reads.
    private let localSSDGate: DispatchSemaphore
    private let externalHddGate: DispatchSemaphore
    private let nasSmbGate: DispatchSemaphore
    private let configLock = NSLock()
    private var storageIOMode: StorageIOMode = StorageIOMode.load()
    private var volumeTierCache: [String: StorageIOMode] = [:]
    private var recordedFailures: [String] = []

    /// Lazy once-resolved `ffmpeg`/`ffprobe` locations so app launch touches zero filesystem paths.
    private let toolLock = NSLock()
    private var resolvedFFmpeg = false
    private var cachedFFmpegPath: String?
    private var resolvedFFprobe = false
    private var cachedFFprobePath: String?

    public init() {
        let cores = max(2, ProcessInfo.processInfo.activeProcessorCount)
        self.localSSDGate = DispatchSemaphore(value: min(8, max(3, cores / 2)))
        self.externalHddGate = DispatchSemaphore(value: min(4, max(2, cores / 4)))
        self.nasSmbGate = DispatchSemaphore(value: 2)
    }

    public func setStorageIOMode(_ mode: StorageIOMode) {
        configLock.lock()
        storageIOMode = mode
        configLock.unlock()
    }

    public func recentDecoderFailures() -> [String] {
        configLock.lock()
        let copy = recordedFailures
        configLock.unlock()
        return copy
    }

    private func recordFailure(path: String, reason: String) {
        let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
        let redacted = Self.redactPaths(in: "[\(ext.isEmpty ? "media" : ext)] \(reason)")
        configLock.lock()
        if recordedFailures.count >= 50 {
            recordedFailures.removeFirst()
        }
        recordedFailures.append(redacted)
        configLock.unlock()
    }

    public static func redactPaths(in text: String) -> String {
        var out = text
        if let userRegex = try? NSRegularExpression(pattern: "/Users/[^/\\s:\"']+", options: []) {
            out = userRegex.stringByReplacingMatches(
                in: out,
                range: NSRange(out.startIndex..., in: out),
                withTemplate: "/Users/<redacted>"
            )
        }
        if let volRegex = try? NSRegularExpression(pattern: "/Volumes/[^/\\s:\"']+", options: []) {
            out = volRegex.stringByReplacingMatches(
                in: out,
                range: NSRange(out.startIndex..., in: out),
                withTemplate: "/Volumes/<redacted>"
            )
        }
        return out
    }

    private func gateForPath(_ path: String) -> DispatchSemaphore {
        configLock.lock()
        let overrideMode = storageIOMode
        configLock.unlock()

        switch overrideMode {
        case .localSSD: return localSSDGate
        case .externalHDD: return externalHddGate
        case .nasSMB: return nasSmbGate
        case .auto:
            let detected = detectVolumeTier(for: path)
            switch detected {
            case .nasSMB: return nasSmbGate
            case .externalHDD: return externalHddGate
            case .localSSD, .auto: return localSSDGate
            }
        }
    }

    private func detectVolumeTier(for path: String) -> StorageIOMode {
        let url = URL(fileURLWithPath: path)
        // Key cache by mount prefix (/Volumes/<name> or root) to avoid repeated statfs syscalls
        let comps = url.pathComponents
        let cacheKey: String
        if comps.count >= 3 && comps[1] == "Volumes" {
            cacheKey = "/Volumes/\(comps[2])"
        } else {
            cacheKey = "/"
        }

        configLock.lock()
        if let cached = volumeTierCache[cacheKey] {
            configLock.unlock()
            return cached
        }
        configLock.unlock()

        let probeURL = URL(fileURLWithPath: cacheKey)
        let tier: StorageIOMode
        if let values = try? probeURL.resourceValues(forKeys: [.volumeIsLocalKey, .volumeIsInternalKey]) {
            if values.volumeIsLocal == false {
                tier = .nasSMB
            } else if values.volumeIsInternal == false {
                tier = .externalHDD
            } else {
                tier = .localSSD
            }
        } else {
            tier = cacheKey.hasPrefix("/Volumes/") ? .externalHDD : .localSSD
        }

        configLock.lock()
        volumeTierCache[cacheKey] = tier
        configLock.unlock()
        return tier
    }

    private func resolveFFmpegPath() -> String? {
        toolLock.lock()
        if resolvedFFmpeg {
            let val = cachedFFmpegPath
            toolLock.unlock()
            return val
        }
        toolLock.unlock()

        let found = FFmpegFallback.locateExecutable(named: "ffmpeg")
        toolLock.lock()
        if !resolvedFFmpeg {
            cachedFFmpegPath = found
            resolvedFFmpeg = true
        }
        let val = cachedFFmpegPath
        toolLock.unlock()
        return val
    }

    private func resolveFFprobePath() -> String? {
        toolLock.lock()
        if resolvedFFprobe {
            let val = cachedFFprobePath
            toolLock.unlock()
            return val
        }
        toolLock.unlock()

        let found = FFmpegFallback.locateExecutable(named: "ffprobe")
        toolLock.lock()
        if !resolvedFFprobe {
            cachedFFprobePath = found
            resolvedFFprobe = true
        }
        let val = cachedFFprobePath
        toolLock.unlock()
        return val
    }

    public func probe(path: String) throws -> FfiMediaMetadata {
        let url = URL(fileURLWithPath: path)
        guard FileManager.default.fileExists(atPath: path) else {
            throw FfiError.Io(message: "File not found: \(path)")
        }

        let attrs = try FileManager.default.attributesOfItem(atPath: path)
        let fileSize = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        let fsCreation = (attrs[.creationDate] as? Date) ?? (attrs[.modificationDate] as? Date)
        let fsCreationUnix = fsCreation.map { Int64($0.timeIntervalSince1970) }
        let ext = url.pathExtension.lowercased()

        // Fast path 0: Pure-Rust native SMPTE ST 377-1 MXF KLV header reader
        if ext == "mxf", let meta = try? probeMxfNative(path: path) {
            return meta
        }

        // Fast path 1: Pure audio files via synchronous AudioToolbox ExtAudioFile (< 0.3 ms)
        if Self.audioOnlyExtensions.contains(ext),
           let meta = Self.probeWithExtAudioFile(
               url: url,
               path: path,
               fileSize: fileSize,
               creationUnix: fsCreationUnix
           )
        {
            return meta
        }

        // Fast path 2: Containers AVFoundation cannot natively demux (MXF/MTS/BRAW/CRM/NEV/R3D/MKV)
        if Self.ffmpegPreferredExtensions.contains(ext),
           let ffprobe = resolveFFprobePath(),
           let meta = FFmpegFallback.probe(
               ffprobePath: ffprobe,
               path: path,
               fileSize: fileSize,
               creationUnix: fsCreationUnix
           )
        {
            return meta
        }

        // Fast path 3: Native AVFoundation header probe with PreferPreciseDurationAndTiming = false.
        let gate = gateForPath(path)
        gate.wait()
        defer { gate.signal() }

        do {
            let avProbe = try runBlockingAsync { () async throws -> AVAssetHeaderProbe in
                let asset = AVURLAsset(
                    url: url,
                    options: [AVURLAssetPreferPreciseDurationAndTimingKey: false]
                )
                let cmDuration = try await asset.load(.duration)
                let durationSec = CMTimeGetSeconds(cmDuration)
                guard durationSec.isFinite, durationSec > 0 else {
                    throw FfiError.Decode(
                        message: "Invalid or zero duration for \(url.lastPathComponent)"
                    )
                }

                // Video frame rate, display dimensions (with rotation), & VFR detection
                var detectedFps: FfiFrameRate? = nil
                var isVfr = false
                var videoWidth: UInt32? = nil
                var videoHeight: UInt32? = nil
                let videoTracks = try await asset.loadTracks(withMediaType: .video)
                if let videoTrack = videoTracks.first {
                    let nominal = Double(try await videoTrack.load(.nominalFrameRate))
                    if nominal > 0 {
                        detectedFps = FrameRateFormatting.match(fps: nominal)
                        if let minDur = try? await videoTrack.load(.minFrameDuration) {
                            let minSec = CMTimeGetSeconds(minDur)
                            if minSec.isFinite && minSec > 0 {
                                let maxInstantFps = 1.0 / minSec
                                if maxInstantFps > nominal * 1.15 && (maxInstantFps - nominal) > 2.5 {
                                    isVfr = true
                                }
                            }
                        }
                    }
                    if let rawSize = try? await videoTrack.load(.naturalSize),
                       rawSize.width > 0, rawSize.height > 0
                    {
                        let transform = (try? await videoTrack.load(.preferredTransform)) ?? .identity
                        let transformed = rawSize.applying(transform)
                        let w = Int(abs(transformed.width).rounded())
                        let h = Int(abs(transformed.height).rounded())
                        if w > 0 && h > 0 {
                            videoWidth = UInt32(w)
                            videoHeight = UInt32(h)
                        }
                    }
                }

                // QuickTime / MP4 camera model metadata (iPhone, Canon, Panasonic, DJI, GoPro)
                var cameraDeviceId: String? = nil
                if let commonMeta = try? await asset.load(.commonMetadata) {
                    for item in commonMeta {
                        if item.commonKey == .commonKeyModel,
                           let val = try? await item.load(.stringValue)
                        {
                            let t = val.trimmingCharacters(in: .whitespacesAndNewlines)
                            if !t.isEmpty {
                                cameraDeviceId = t
                                break
                            }
                        }
                    }
                }

                // 1) QuickTime tmcd/tc64 track (Canon, ProRes, Blackmagic, Panasonic, Nikon, DJI, GoPro)
                let timecodeTracks = (try? await asset.loadTracks(withMediaType: .timecode)) ?? []
                let qtTimecode = timecodeTracks.first.flatMap { tcTrack in
                    TimecodeParsers.readQuickTimeTimecodeSeconds(
                        asset: asset,
                        track: tcTrack,
                        fallbackFps: detectedFps
                    )
                }

                // Audio format properties (sum channels across all discrete audio tracks, e.g. 4x1ch Sony FX3/FX6)
                var sampleRate: UInt32 = 48_000
                var totalChannels: Int = 0
                let audioTracks = try await asset.loadTracks(withMediaType: .audio)
                for audioTrack in audioTracks {
                    let formatDescriptions = try await audioTrack.load(.formatDescriptions)
                    if let cmDesc = formatDescriptions.first,
                       let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(cmDesc)?.pointee
                    {
                        if asbd.mSampleRate > 0 {
                            sampleRate = UInt32(asbd.mSampleRate.rounded())
                        }
                        if asbd.mChannelsPerFrame > 0 {
                            totalChannels += Int(asbd.mChannelsPerFrame)
                        }
                    }
                }
                let channels: UInt16 = audioTracks.isEmpty
                    ? 0
                    : UInt16(min(Int(UInt16.max), max(1, totalChannels)))

                // Prefer container creationDate metadata over filesystem mtime when available
                var creationUnix = fsCreationUnix
                if let creationItem = try? await asset.load(.creationDate),
                   let metaDate = try? await creationItem.load(.dateValue)
                {
                    creationUnix = Int64(metaDate.timeIntervalSince1970)
                }

                return AVAssetHeaderProbe(
                    durationSeconds: durationSec,
                    frameRate: detectedFps,
                    isVfr: isVfr,
                    quickTimeTimecodeSeconds: qtTimecode,
                    sampleRate: sampleRate,
                    channels: channels,
                    creationTimestampUnix: creationUnix,
                    videoWidth: videoWidth,
                    videoHeight: videoHeight,
                    cameraDeviceId: cameraDeviceId
                )
            }

            // 2) Sony XAVC NonRealTimeMeta <LtcChangeTable> (MP4/MOV or *M01.XML sidecar)
            // 3) ffprobe container/stream timecode tag fallback
            // Both run synchronously on this Rayon OS worker thread, outside Swift's cooperative pool.
            var startTcSeconds = avProbe.quickTimeTimecodeSeconds
            if startTcSeconds == nil {
                startTcSeconds = TimecodeParsers.readSonyNonRealTimeMetaTimecodeSeconds(
                    url: url,
                    fallbackFps: avProbe.frameRate
                )
            }
            if startTcSeconds == nil, let ffprobe = resolveFFprobePath() {
                startTcSeconds = FFmpegFallback.readTimecodeSeconds(
                    ffprobePath: ffprobe,
                    path: path,
                    fallbackFps: avProbe.frameRate
                )
            }
            let cameraDeviceId = avProbe.cameraDeviceId
                ?? TimecodeParsers.readSonyCameraDeviceId(url: url)

            return FfiMediaMetadata(
                path: path,
                fileSize: fileSize,
                sampleRate: avProbe.sampleRate,
                channels: avProbe.channels,
                durationSeconds: avProbe.durationSeconds,
                frameRate: avProbe.frameRate,
                startTimecodeSeconds: startTcSeconds,
                creationTimestampUnix: avProbe.creationTimestampUnix,
                audioLtcSeconds: nil,
                isVfr: avProbe.isVfr,
                videoWidth: avProbe.videoWidth,
                videoHeight: avProbe.videoHeight,
                cameraDeviceId: cameraDeviceId
            )
        } catch {
            if let ffprobe = resolveFFprobePath(),
               let meta = FFmpegFallback.probe(
                   ffprobePath: ffprobe,
                   path: path,
                   fileSize: fileSize,
                   creationUnix: fsCreationUnix
               )
            {
                return meta
            }
            recordFailure(path: path, reason: "probe: \(error.localizedDescription)")
            throw error
        }
    }

    public func decodeMonoPcm(path: String, targetSampleRate: UInt32) throws -> [Float] {
        let url = URL(fileURLWithPath: path)
        guard FileManager.default.fileExists(atPath: path) else {
            throw FfiError.Io(message: "File not found: \(path)")
        }
        let ext = url.pathExtension.lowercased()

        let gate = gateForPath(path)
        gate.wait()
        defer { gate.signal() }

        // Fast path 0: Pure-Rust native SMPTE MXF uncompressed PCM decode
        if ext == "mxf",
           let samples = try? decodeMxfPcmNative(path: path, targetSampleRate: targetSampleRate),
           !samples.isEmpty
        {
            return samples
        }

        // Fast path 1: Synchronous CoreAudio ExtAudioFile for pure audio files (bounded 30s channel probe)
        if Self.audioOnlyExtensions.contains(ext),
           let samples = Self.decodeWithExtAudioFile(url: url, targetSampleRate: targetSampleRate)
        {
            return samples
        }

        // Fast path 2: Non-AVFoundation pro containers directly via ffmpeg audio-only demux
        if Self.ffmpegPreferredExtensions.contains(ext),
           let ffmpeg = resolveFFmpegPath(),
           let samples = FFmpegFallback.decodeMonoPcm(
               ffmpegPath: ffmpeg,
               mediaPath: path,
               targetSampleRate: targetSampleRate
           )
        {
            return samples
        }

        // Fast path 3: AVFoundation track-only synchronous read OUTSIDE Swift cooperative pool
        do {
            return try Self.decodeWithAVAssetReader(url: url, targetSampleRate: targetSampleRate)
        } catch {
            if let ffmpeg = resolveFFmpegPath(),
               let samples = FFmpegFallback.decodeMonoPcm(
                   ffmpegPath: ffmpeg,
                   mediaPath: path,
                   targetSampleRate: targetSampleRate
               )
            {
                return samples
            }
            recordFailure(path: path, reason: "decode: \(error.localizedDescription)")
            throw error
        }
    }

    // MARK: - CoreAudio ExtAudioFile Synchronous Fast Path (Pure Audio)

    private static func probeWithExtAudioFile(
        url: URL,
        path: String,
        fileSize: UInt64,
        creationUnix: Int64?
    ) -> FfiMediaMetadata? {
        var extFile: ExtAudioFileRef?
        guard ExtAudioFileOpenURL(url as CFURL, &extFile) == noErr,
              let file = extFile
        else {
            return nil
        }
        defer { ExtAudioFileDispose(file) }

        var fileASBD = AudioStreamBasicDescription()
        var propSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        guard ExtAudioFileGetProperty(
            file,
            kExtAudioFileProperty_FileDataFormat,
            &propSize,
            &fileASBD
        ) == noErr else {
            return nil
        }

        var frameCount: Int64 = 0
        var lenSize = UInt32(MemoryLayout<Int64>.size)
        guard ExtAudioFileGetProperty(
            file,
            kExtAudioFileProperty_FileLengthFrames,
            &lenSize,
            &frameCount
        ) == noErr, fileASBD.mSampleRate > 0, frameCount > 0 else {
            return nil
        }

        let durationSec = Double(frameCount) / fileASBD.mSampleRate
        let sampleRate = UInt32(fileASBD.mSampleRate.rounded())
        let channels = UInt16(max(1, fileASBD.mChannelsPerFrame))
        let ext = url.pathExtension.lowercased()
        let startTcSeconds: Double? = (ext == "wav" || ext == "bwf")
            ? TimecodeParsers.readBwfTimecodeSeconds(url: url, sampleRate: fileASBD.mSampleRate)
            : nil
        let bwfOriginator: String? = (ext == "wav" || ext == "bwf")
            ? TimecodeParsers.readBwfOriginator(url: url)
            : nil

        return FfiMediaMetadata(
            path: path,
            fileSize: fileSize,
            sampleRate: sampleRate,
            channels: channels,
            durationSeconds: durationSec,
            frameRate: nil,
            startTimecodeSeconds: startTcSeconds,
            creationTimestampUnix: creationUnix,
            audioLtcSeconds: nil,
            isVfr: false,
            videoWidth: nil,
            videoHeight: nil,
            cameraDeviceId: bwfOriginator
        )
    }

    private static func decodeWithExtAudioFile(
        url: URL,
        targetSampleRate: UInt32
    ) -> [Float]? {
        var extFile: ExtAudioFileRef?
        guard ExtAudioFileOpenURL(url as CFURL, &extFile) == noErr,
              let file = extFile
        else {
            return nil
        }
        defer { ExtAudioFileDispose(file) }

        var fileASBD = AudioStreamBasicDescription()
        var propSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var frameCount: Int64 = 0
        var lenSize = UInt32(MemoryLayout<Int64>.size)
        var estFrames = 65_536
        var outChannels: UInt32 = 1
        if ExtAudioFileGetProperty(
            file,
            kExtAudioFileProperty_FileDataFormat,
            &propSize,
            &fileASBD
        ) == noErr {
            outChannels = max(1, min(8, fileASBD.mChannelsPerFrame))
            if ExtAudioFileGetProperty(
                   file,
                   kExtAudioFileProperty_FileLengthFrames,
                   &lenSize,
                   &frameCount
               ) == noErr,
               fileASBD.mSampleRate > 0,
               frameCount > 0
            {
                let dur = Double(frameCount) / fileASBD.mSampleRate
                estFrames = Int((dur * Double(targetSampleRate)).rounded()) + 1024
            }
        }

        let bytesPerFrame = 4 * outChannels
        var clientASBD = AudioStreamBasicDescription(
            mSampleRate: Float64(targetSampleRate),
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: bytesPerFrame,
            mFramesPerPacket: 1,
            mBytesPerFrame: bytesPerFrame,
            mChannelsPerFrame: outChannels,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        guard ExtAudioFileSetProperty(
            file,
            kExtAudioFileProperty_ClientDataFormat,
            UInt32(MemoryLayout<AudioStreamBasicDescription>.size),
            &clientASBD
        ) == noErr else {
            return nil
        }

        let chunkFrames: UInt32 = 32_768
        var chunk = [Float](repeating: 0, count: Int(chunkFrames * outChannels))
        var selector = StreamingChannelSelector(
            channels: Int(outChannels),
            sampleRate: targetSampleRate,
            estimatedFrames: estFrames
        )

        while true {
            var framesToRead = chunkFrames
            let readStatus: OSStatus = chunk.withUnsafeMutableBytes { rawBuf in
                let audioBuffer = AudioBuffer(
                    mNumberChannels: outChannels,
                    mDataByteSize: UInt32(rawBuf.count),
                    mData: rawBuf.baseAddress
                )
                var bufferList = AudioBufferList(mNumberBuffers: 1, mBuffers: audioBuffer)
                return ExtAudioFileRead(file, &framesToRead, &bufferList)
            }
            guard readStatus == noErr else {
                return nil
            }
            if framesToRead == 0 {
                break
            }
            let sampleCount = Int(framesToRead * outChannels)
            chunk.withUnsafeBufferPointer { buf in
                let slice = UnsafeBufferPointer(start: buf.baseAddress, count: sampleCount)
                selector.append(interleaved: slice)
            }
        }

        let mono = selector.finalize()
        return mono.isEmpty ? nil : mono
    }

    // MARK: - AVFoundation Audio-Track-Only Synchronous Reader (Video Containers)

    private static func decodeWithAVAssetReader(
        url: URL,
        targetSampleRate: UInt32
    ) throws -> [Float] {
        // Step 1: Load ONLY the audio track references & header duration (< 1 ms with
        // PreferPreciseDurationAndTiming = false), immediately releasing Swift's async pool.
        let loaded = try runBlockingAsync { () async throws -> UncheckedSendableBox<(AVURLAsset, [(AVAssetTrack, Int)], Double)> in
            let asset = AVURLAsset(
                url: url,
                options: [AVURLAssetPreferPreciseDurationAndTimingKey: false]
            )
            let audioTracks = try await asset.loadTracks(withMediaType: .audio)
            var trackPairs: [(AVAssetTrack, Int)] = []
            for t in audioTracks.prefix(4) {
                var ch = 1
                if let descs = try? await t.load(.formatDescriptions),
                   let first = descs.first,
                   let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(first)?.pointee,
                   asbd.mChannelsPerFrame > 0
                {
                    ch = max(1, min(8, Int(asbd.mChannelsPerFrame)))
                }
                trackPairs.append((t, ch))
            }
            let cmDuration = try await asset.load(.duration)
            return UncheckedSendableBox(value: (asset, trackPairs, CMTimeGetSeconds(cmDuration)))
        }

        let (asset, trackPairs, estDuration) = loaded.value
        guard !trackPairs.isEmpty else {
            throw FfiError.Decode(message: "No audio tracks found in \(url.lastPathComponent)")
        }

        // Step 2: Run the synchronous AVAssetReaderTrackOutput decode loop directly on this
        // Rayon OS thread (never occupying a Swift cooperative thread).
        var lastError: Error?
        var bestSamples: [Float] = []
        var bestPeak: Float = 0.0

        for (track, trackChannels) in trackPairs {
            do {
                let (samples, peak) = try readSingleAudioTrack(
                    asset: asset,
                    track: track,
                    channels: trackChannels,
                    estDuration: estDuration,
                    targetSampleRate: targetSampleRate,
                    fileName: url.lastPathComponent
                )
                if peak >= 1e-4 {
                    return samples
                }
                if peak >= bestPeak && !samples.isEmpty {
                    bestPeak = peak
                    bestSamples = samples
                }
            } catch {
                lastError = error
            }
        }

        if !bestSamples.isEmpty {
            return bestSamples
        }
        if let err = lastError {
            throw err
        }
        throw FfiError.Decode(message: "Empty audio stream in \(url.lastPathComponent)")
    }

    private static func readSingleAudioTrack(
        asset: AVURLAsset,
        track: AVAssetTrack,
        channels: Int,
        estDuration: Double,
        targetSampleRate: UInt32,
        fileName: String
    ) throws -> ([Float], Float) {
        let reader: AVAssetReader
        do {
            reader = try AVAssetReader(asset: asset)
        } catch {
            throw FfiError.Decode(
                message: "AVAssetReader init failed for \(fileName): \(error.localizedDescription)"
            )
        }

        let chCount = max(1, min(8, channels))
        let outputSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: Double(targetSampleRate),
            AVNumberOfChannelsKey: chCount,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]

        let output = AVAssetReaderTrackOutput(track: track, outputSettings: outputSettings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else {
            throw FfiError.Decode(message: "Cannot attach audio track output for \(fileName)")
        }
        reader.add(output)

        guard reader.startReading() else {
            let reason = reader.error?.localizedDescription ?? "unknown AVAssetReader error"
            throw FfiError.Decode(message: "AVAssetReader failed to start for \(fileName): \(reason)")
        }

        let estFrames = estDuration.isFinite && estDuration > 0
            ? Int((estDuration * Double(targetSampleRate)).rounded()) + 1024
            : 65_536
        var selector = StreamingChannelSelector(
            channels: chCount,
            sampleRate: targetSampleRate,
            estimatedFrames: estFrames
        )

        while reader.status == .reading {
            let shouldContinue: Bool = autoreleasepool {
                guard let sampleBuffer = output.copyNextSampleBuffer() else {
                    return false
                }
                guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else {
                    return true
                }

                var lengthAtOffset = 0
                var totalLength = 0
                var dataPointer: UnsafeMutablePointer<Int8>?
                let status = CMBlockBufferGetDataPointer(
                    blockBuffer,
                    atOffset: 0,
                    lengthAtOffsetOut: &lengthAtOffset,
                    totalLengthOut: &totalLength,
                    dataPointerOut: &dataPointer
                )
                guard status == kCMBlockBufferNoErr, let ptr = dataPointer, totalLength > 0 else {
                    return true
                }

                let floatCount = totalLength / MemoryLayout<Float>.size
                ptr.withMemoryRebound(to: Float.self, capacity: floatCount) { floatPtr in
                    let buf = UnsafeBufferPointer(start: floatPtr, count: floatCount)
                    selector.append(interleaved: buf)
                }
                return true
            }
            if !shouldContinue {
                break
            }
        }

        if reader.status == .failed {
            let reason = reader.error?.localizedDescription ?? "unknown decode error"
            throw FfiError.Decode(message: "AVAssetReader failed mid-stream for \(fileName): \(reason)")
        }

        let mono = selector.finalize()
        var maxPeak: Float = 0.0
        var i = 0
        while i < mono.count {
            let a = abs(mono[i])
            if a > maxPeak { maxPeak = a }
            i += 16
        }

        return (mono, maxPeak)
    }
}
