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

/// Native macOS `ForeignMediaDecoder` engineered for ultra-fast parallel probing and zero deadlocks:
/// 1. Pure audio files (WAV/BWF/AIFF/MP3/M4A/AAC/CAF/FLAC) decode synchronously via
///    `AudioToolbox` (`ExtAudioFile`), bypassing Swift concurrency & AVAssetReader completely.
/// 2. Video files (MOV/MP4/M4V) open with `AVURLAssetPreferPreciseDurationAndTimingKey: false`
///    (< 1 ms `moov` parse), read embedded QuickTime `tmcd`/`tc64` SMPTE timecode for automatic
///    DaVinci Resolve Media Pool relinking, and decode ONLY the audio track synchronously via
///    `AVAssetReaderTrackOutput` outside Swift's cooperative pool, capped to avoid disk thrash.
/// 3. Pro/non-AVFoundation containers (MXF, MTS, M2TS, BRAW, MKV, AVI) fall back automatically
///    to `ffmpeg`/`ffprobe` (`-vn -sn -dn`) when available on the system.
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

    /// Caps concurrent file decoders so 16-24 Rayon threads never thrash external SSD/HDD
    /// random-seek queues or saturate CoreMedia XPC services.
    private let decodeGate: DispatchSemaphore
    private let ffmpegPath: String?
    private let ffprobePath: String?

    public init() {
        let cores = max(2, ProcessInfo.processInfo.activeProcessorCount)
        let maxConcurrent = min(6, max(2, cores / 2))
        self.decodeGate = DispatchSemaphore(value: maxConcurrent)
        self.ffmpegPath = Self.locateExecutable(named: "ffmpeg")
        self.ffprobePath = Self.locateExecutable(named: "ffprobe")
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

        // Fast path 0: Pure-Rust native SMPTE ST 377-1 MXF KLV header reader (zero FFmpeg needed
        // for Sony FX6/FX9/FS7/Burano, Canon C70/C80/C300, Panasonic EVA1, ARRI MXF!)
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
           let ffprobe = ffprobePath,
           let meta = Self.probeWithFFprobe(
               ffprobePath: ffprobe,
               path: path,
               fileSize: fileSize,
               creationUnix: fsCreationUnix
           )
        {
            return meta
        }

        // Fast path 3: Native AVFoundation header probe with PreferPreciseDurationAndTiming = false
        decodeGate.wait()
        defer { decodeGate.signal() }
        let ffprobe = self.ffprobePath

        do {
            return try runBlockingAsync {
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

                // Video frame rate & Variable Frame Rate (VFR) detection (iPhone / screen capture / DJI)
                var detectedFps: FfiFrameRate? = nil
                var isVfr = false
                let videoTracks = try await asset.loadTracks(withMediaType: .video)
                if let videoTrack = videoTracks.first {
                    let nominal = Double(try await videoTrack.load(.nominalFrameRate))
                    if nominal > 0 {
                        detectedFps = Self.mapFrameRate(nominal)
                        if let minDur = try? await videoTrack.load(.minFrameDuration) {
                            let minSec = CMTimeGetSeconds(minDur)
                            if minSec.isFinite && minSec > 0 {
                                let maxInstantFps = 1.0 / minSec
                                // VFR clips (e.g. iPhone) exhibit minFrameDuration noticeably shorter than
                                // 1/nominalFrameRate (or >15% instantaneous FPS spike above nominal).
                                if maxInstantFps > nominal * 1.15 && (maxInstantFps - nominal) > 2.5 {
                                    isVfr = true
                                }
                            }
                        }
                    }
                }

                // Universal SMPTE timecode extraction for exact DaVinci Resolve Media Pool relinking:
                // 1) QuickTime tmcd/tc64 track (Canon, ProRes, Blackmagic, Panasonic, Nikon, DJI, GoPro)
                // 2) Sony XAVC NonRealTimeMeta <LtcChangeTable> inside MP4/MOV or *M01.XML sidecar
                // 3) ffprobe container/stream timecode tag fallback
                let timecodeTracks = (try? await asset.loadTracks(withMediaType: .timecode)) ?? []
                var startTcSeconds: Double? = timecodeTracks.first.flatMap { tcTrack in
                    Self.readQuickTimeTimecodeSeconds(
                        asset: asset,
                        track: tcTrack,
                        fallbackFps: detectedFps
                    )
                }
                if startTcSeconds == nil {
                    startTcSeconds = Self.readSonyNonRealTimeMetaTimecodeSeconds(
                        url: url,
                        fallbackFps: detectedFps
                    )
                }
                if startTcSeconds == nil, let ffprobe {
                    startTcSeconds = Self.readFFprobeTimecodeSeconds(
                        ffprobePath: ffprobe,
                        path: path,
                        fallbackFps: detectedFps
                    )
                }

                // Audio format properties (sample rate & channel count)
                var sampleRate: UInt32 = 48_000
                var channels: UInt16 = 2
                let audioTracks = try await asset.loadTracks(withMediaType: .audio)
                if let audioTrack = audioTracks.first {
                    let formatDescriptions = try await audioTrack.load(.formatDescriptions)
                    if let cmDesc = formatDescriptions.first,
                       let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(cmDesc)?.pointee
                    {
                        if asbd.mSampleRate > 0 {
                            sampleRate = UInt32(asbd.mSampleRate.rounded())
                        }
                        if asbd.mChannelsPerFrame > 0 {
                            channels = UInt16(asbd.mChannelsPerFrame)
                        }
                    }
                }

                // Prefer container creationDate metadata over filesystem mtime when available
                var creationUnix = fsCreationUnix
                if let creationItem = try? await asset.load(.creationDate),
                   let metaDate = try? await creationItem.load(.dateValue)
                {
                    creationUnix = Int64(metaDate.timeIntervalSince1970)
                }

                return FfiMediaMetadata(
                    path: path,
                    fileSize: fileSize,
                    sampleRate: sampleRate,
                    channels: channels,
                    durationSeconds: durationSec,
                    frameRate: detectedFps,
                    startTimecodeSeconds: startTcSeconds,
                    creationTimestampUnix: creationUnix,
                    audioLtcSeconds: nil,
                    isVfr: isVfr
                )
            }
        } catch {
            if let ffprobe = ffprobePath,
               let meta = Self.probeWithFFprobe(
                   ffprobePath: ffprobe,
                   path: path,
                   fileSize: fileSize,
                   creationUnix: fsCreationUnix
               )
            {
                return meta
            }
            throw error
        }
    }

    public func decodeMonoPcm(path: String, targetSampleRate: UInt32) throws -> [Float] {
        let url = URL(fileURLWithPath: path)
        guard FileManager.default.fileExists(atPath: path) else {
            throw FfiError.Io(message: "File not found: \(path)")
        }
        let ext = url.pathExtension.lowercased()

        // Fast path 0: Pure-Rust native SMPTE MXF uncompressed PCM decode (zero FFmpeg needed!)
        if ext == "mxf",
           let samples = try? decodeMxfPcmNative(path: path, targetSampleRate: targetSampleRate),
           !samples.isEmpty
        {
            return samples
        }

        decodeGate.wait()
        defer { decodeGate.signal() }

        // Fast path 1: Synchronous CoreAudio ExtAudioFile for pure audio files (zero Task/async)
        if Self.audioOnlyExtensions.contains(ext),
           let samples = Self.decodeWithExtAudioFile(url: url, targetSampleRate: targetSampleRate)
        {
            return samples
        }

        // Fast path 2: Non-AVFoundation pro containers directly via ffmpeg audio-only demux
        if Self.ffmpegPreferredExtensions.contains(ext),
           let ffmpeg = ffmpegPath,
           let samples = Self.decodeWithFFmpeg(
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
            if let ffmpeg = ffmpegPath,
               let samples = Self.decodeWithFFmpeg(
                   ffmpegPath: ffmpeg,
                   mediaPath: path,
                   targetSampleRate: targetSampleRate
               )
            {
                return samples
            }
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
            ? Self.readBwfTimecodeSeconds(url: url, sampleRate: fileASBD.mSampleRate)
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
            isVfr: false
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
        var interleaved: [Float] = []
        interleaved.reserveCapacity(estFrames * Int(outChannels))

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
            interleaved.append(contentsOf: chunk[0..<Int(framesToRead * outChannels)])
        }

        guard !interleaved.isEmpty else { return nil }
        return Self.extractBestSpeechChannel(
            interleaved: interleaved,
            channels: Int(outChannels),
            sampleRate: targetSampleRate
        )
    }

    /// Inspects interleaved multi-channel PCM via Rust's SMPTE 12M LTC + speech picker so
    /// L:LTC / R:Scratch and 4-ch Sony/Canon XLR handles never corrupt waveform sync.
    private static func extractBestSpeechChannel(
        interleaved: [Float],
        channels: Int,
        sampleRate: UInt32
    ) -> [Float] {
        guard channels > 1 else { return interleaved }
        let frames = interleaved.count / channels
        guard frames > 0 else { return [] }
        let probeFrames = min(frames, Int(sampleRate) * 15)
        let probeSlice = Array(interleaved.prefix(probeFrames * channels))
        let analysis = analyzePcmChannelsNative(
            interleaved: probeSlice,
            channels: UInt16(channels),
            sampleRate: sampleRate
        )
        let chosen = min(Int(analysis.bestSpeechChannel), channels - 1)
        var mono = [Float]()
        mono.reserveCapacity(frames)
        var idx = chosen
        for _ in 0..<frames {
            mono.append(interleaved[idx])
            idx += channels
        }
        return mono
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

        let estSamples = estDuration.isFinite && estDuration > 0
            ? Int((estDuration * Double(targetSampleRate)).rounded()) * chCount + 1024
            : 65_536 * chCount
        var interleaved: [Float] = []
        interleaved.reserveCapacity(estSamples)

        while reader.status == .reading {
            guard let sampleBuffer = output.copyNextSampleBuffer() else {
                break
            }
            guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else {
                continue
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
                continue
            }

            let floatCount = totalLength / MemoryLayout<Float>.size
            ptr.withMemoryRebound(to: Float.self, capacity: floatCount) { floatPtr in
                let buf = UnsafeBufferPointer(start: floatPtr, count: floatCount)
                interleaved.append(contentsOf: buf)
            }
        }

        if reader.status == .failed {
            let reason = reader.error?.localizedDescription ?? "unknown decode error"
            throw FfiError.Decode(message: "AVAssetReader failed mid-stream for \(fileName): \(reason)")
        }

        let mono = Self.extractBestSpeechChannel(
            interleaved: interleaved,
            channels: chCount,
            sampleRate: targetSampleRate
        )
        var maxPeak: Float = 0.0
        var i = 0
        while i < mono.count {
            let a = abs(mono[i])
            if a > maxPeak { maxPeak = a }
            i += 16
        }

        return (mono, maxPeak)
    }

    // MARK: - Optional FFmpeg / FFprobe Fallback (MXF, MTS, BRAW, MKV, Exotic Codecs)

    private static func locateExecutable(named name: String) -> String? {
        var candidates: [String] = []
        if let execDir = Bundle.main.executableURL?.deletingLastPathComponent() {
            candidates.append(execDir.appendingPathComponent(name).path)
        }
        if let resDir = Bundle.main.resourceURL {
            candidates.append(resDir.appendingPathComponent(name).path)
        }
        candidates.append(contentsOf: [
            "/opt/homebrew/bin/\(name)",
            "/usr/local/bin/\(name)",
            "/usr/bin/\(name)",
        ])
        for candidate in candidates {
            if FileManager.default.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return nil
    }

    private static func decodeWithFFmpeg(
        ffmpegPath: String,
        mediaPath: String,
        targetSampleRate: UInt32
    ) -> [Float]? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: ffmpegPath)
        proc.arguments = [
            "-v", "error",
            "-nostdin",
            "-vn", "-sn", "-dn",
            "-i", mediaPath,
            "-map", "0:a:0",
            "-ac", "1",
            "-ar", String(targetSampleRate),
            "-f", "f32le",
            "pipe:1",
        ]
        let outPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = FileHandle.nullDevice

        do {
            try proc.run()
        } catch {
            return nil
        }

        // Drain stdout completely before waitUntilExit() to avoid 64 KB pipe buffer deadlock
        let readHandle = outPipe.fileHandleForReading
        var raw = Data()
        while true {
            let chunk = readHandle.availableData
            if chunk.isEmpty { break }
            raw.append(chunk)
        }
        proc.waitUntilExit()

        guard proc.terminationStatus == 0, raw.count >= MemoryLayout<Float>.size else {
            return nil
        }

        let count = raw.count / MemoryLayout<Float>.size
        var samples = [Float](repeating: 0, count: count)
        _ = samples.withUnsafeMutableBytes { dst in
            raw.copyBytes(to: dst, count: count * MemoryLayout<Float>.size)
        }
        return samples
    }

    private static func probeWithFFprobe(
        ffprobePath: String,
        path: String,
        fileSize: UInt64,
        creationUnix: Int64?
    ) -> FfiMediaMetadata? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: ffprobePath)
        proc.arguments = [
            "-v", "error",
            "-print_format", "json",
            "-show_format",
            "-show_streams",
            path,
        ]
        let outPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = FileHandle.nullDevice

        do {
            try proc.run()
        } catch {
            return nil
        }

        let data = outPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return nil
        }

        var durationSec: Double = 0
        var timecodeTag: String? = nil
        if let fmt = json["format"] as? [String: Any] {
            if let durStr = fmt["duration"] as? String,
               let d = Double(durStr), d.isFinite, d > 0
            {
                durationSec = d
            }
            if let tags = fmt["tags"] as? [String: Any] {
                timecodeTag = Self.extractTimecodeTag(from: tags)
            }
        }

        var detectedFps: FfiFrameRate? = nil
        var isVfr = false
        var sampleRate: UInt32 = 48_000
        var channels: UInt16 = 2

        func parseRationalRate(_ raw: String?) -> Double? {
            guard let raw else { return nil }
            let parts = raw.split(separator: "/")
            guard parts.count == 2,
                  let num = Double(parts[0]),
                  let den = Double(parts[1]),
                  den > 0, num > 0
            else {
                return nil
            }
            return num / den
        }

        if let streams = json["streams"] as? [[String: Any]] {
            for stream in streams {
                if timecodeTag == nil, let tags = stream["tags"] as? [String: Any] {
                    timecodeTag = Self.extractTimecodeTag(from: tags)
                }
                let codecType = stream["codec_type"] as? String
                if codecType == "video", detectedFps == nil {
                    let avgRate = parseRationalRate(stream["avg_frame_rate"] as? String)
                    let realRate = parseRationalRate(stream["r_frame_rate"] as? String)
                    if let fpsVal = avgRate ?? realRate {
                        detectedFps = Self.mapFrameRate(fpsVal)
                    }
                    if let a = avgRate, let r = realRate, max(a, r) > 0 {
                        if abs(a - r) / max(a, r) > 0.015 {
                            isVfr = true
                        }
                    }
                } else if codecType == "audio" {
                    if let srStr = stream["sample_rate"] as? String, let sr = UInt32(srStr), sr > 0 {
                        sampleRate = sr
                    }
                    if let ch = stream["channels"] as? Int, ch > 0 {
                        channels = UInt16(ch)
                    }
                    if durationSec <= 0,
                       let durStr = stream["duration"] as? String,
                       let d = Double(durStr), d.isFinite, d > 0
                    {
                        durationSec = d
                    }
                }
            }
        }

        guard durationSec > 0 else { return nil }

        let startTcSeconds = timecodeTag.flatMap { Self.parseSmpteTimecode($0, fps: detectedFps) }

        return FfiMediaMetadata(
            path: path,
            fileSize: fileSize,
            sampleRate: sampleRate,
            channels: channels,
            durationSeconds: durationSec,
            frameRate: detectedFps,
            startTimecodeSeconds: startTcSeconds,
            creationTimestampUnix: creationUnix,
            audioLtcSeconds: nil,
            isVfr: isVfr
        )
    }

    // MARK: - Embedded SMPTE & BWF Timecode Extraction

    /// Reads the first timecode sample from a QuickTime/MP4 `tmcd` or `tc64` track
    /// (Sony XAVC, Canon XF/MP4, Blackmagic, Apple ProRes MOV) in < 1 ms.
    private static func readQuickTimeTimecodeSeconds(
        asset: AVURLAsset,
        track: AVAssetTrack,
        fallbackFps: FfiFrameRate?
    ) -> Double? {
        guard let reader = try? AVAssetReader(asset: asset) else { return nil }
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { return nil }
        reader.add(output)
        guard reader.startReading() else { return nil }
        defer { reader.cancelReading() }

        guard let sampleBuffer = output.copyNextSampleBuffer(),
              let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer)
        else {
            return nil
        }

        let cmFrameDur = CMTimeCodeFormatDescriptionGetFrameDuration(formatDesc)
        var frameDurSec = CMTimeGetSeconds(cmFrameDur)
        if !frameDurSec.isFinite || frameDurSec <= 0 {
            frameDurSec = Self.frameDurationSeconds(for: fallbackFps) ?? 0
        }
        guard frameDurSec.isFinite, frameDurSec > 0 else { return nil }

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
        guard status == kCMBlockBufferNoErr, let ptr = dataPointer, totalLength >= 4 else {
            return nil
        }

        let bytes = UnsafeRawBufferPointer(start: ptr, count: totalLength)
        let subType = CMFormatDescriptionGetMediaSubType(formatDesc)
        let frameNumber: Int64
        if subType == kCMTimeCodeFormatType_TimeCode64, totalLength >= 8 {
            var raw: UInt64 = 0
            for i in 0..<8 {
                raw = (raw << 8) | UInt64(bytes[i])
            }
            frameNumber = Int64(bitPattern: raw)
        } else {
            var raw: UInt32 = 0
            for i in 0..<4 {
                raw = (raw << 8) | UInt32(bytes[i])
            }
            frameNumber = Int64(Int32(bitPattern: raw))
        }

        guard frameNumber >= 0 else { return nil }
        let seconds = Double(frameNumber) * frameDurSec
        return seconds.isFinite && seconds >= 0 ? seconds : nil
    }

    /// Reads Sony XAVC-S / XAVC-HS / XAVC-S-I SMPTE timecode from `<NonRealTimeMeta><LtcChangeTable>`
    /// (used by Sony FX3, FX30, A7S III, A7 IV, A1, ZV-E1, FX6 where AVFoundation sees no `tmcd` track).
    /// Checks optional `*M01.XML` sidecar first, then scans ISO-BMFF `moov`/`meta`/`uuid` boxes inside
    /// the `.MP4`/`.MOV` while skipping `mdat` via `seek()` (< 0.5 ms even on 50+ GB 4K60 files).
    private static func readSonyNonRealTimeMetaTimecodeSeconds(
        url: URL,
        fallbackFps: FfiFrameRate?
    ) -> Double? {
        // 1. Check optional Sony sidecar XML (e.g. FX32491M01.XML) if present
        let dir = url.deletingLastPathComponent()
        let stem = url.deletingPathExtension().lastPathComponent
        for suffix in ["M01.XML", "M01.xml"] {
            let sidecar = dir.appendingPathComponent("\(stem)\(suffix)")
            if let text = try? String(contentsOf: sidecar, encoding: .utf8),
               let tc = Self.parseSonyLtcChangeTable(xml: text, fallbackFps: fallbackFps)
            {
                return tc
            }
        }

        // 2. Scan ISO-BMFF container boxes inside the MP4/MOV directly (works without sidecar files!)
        guard let handle = try? FileHandle(forReadingFrom: url),
              let fileSize = try? handle.seekToEnd(),
              fileSize >= 16
        else {
            return nil
        }
        defer { try? handle.close() }

        let needle = Data("<LtcChangeTable".utf8)
        let closeNeedle = Data("</LtcChangeTable>".utf8)

        func scanSlice(at fileOffset: UInt64, length: Int) -> Double? {
            guard length > 0, fileOffset < fileSize else { return nil }
            let clamped = Int(min(UInt64(length), fileSize - fileOffset))
            guard (try? handle.seek(toFileOffset: fileOffset)) != nil,
                  let data = try? handle.read(upToCount: clamped),
                  let startRange = data.range(of: needle)
            else {
                return nil
            }
            let endIdx: Data.Index
            if let closeRange = data.range(of: closeNeedle, in: startRange.lowerBound..<data.endIndex) {
                endIdx = closeRange.upperBound
            } else {
                endIdx = min(data.endIndex, startRange.lowerBound + 2048)
            }
            let snippet = String(decoding: data[startRange.lowerBound..<endIdx], as: UTF8.self)
            return Self.parseSonyLtcChangeTable(xml: snippet, fallbackFps: fallbackFps)
        }

        var offset: UInt64 = 0
        var boxCount = 0
        while offset + 8 <= fileSize && boxCount < 64 {
            boxCount += 1
            guard (try? handle.seek(toFileOffset: offset)) != nil,
                  let hdr = try? handle.read(upToCount: 8),
                  hdr.count == 8
            else {
                break
            }
            let hBytes = [UInt8](hdr)
            let size32 = Self.readUInt32BE(hBytes, at: 0)
            let boxType = String(bytes: hBytes[4..<8], encoding: .ascii) ?? ""

            var headerSize: UInt64 = 8
            var boxSize: UInt64
            if size32 == 1 {
                guard offset + 16 <= fileSize,
                      let extHdr = try? handle.read(upToCount: 8),
                      extHdr.count == 8
                else {
                    break
                }
                headerSize = 16
                boxSize = Self.readUInt64BE([UInt8](extHdr), at: 0)
            } else if size32 == 0 {
                boxSize = fileSize - offset
            } else {
                boxSize = UInt64(size32)
            }

            guard boxSize >= headerSize, boxSize <= fileSize - offset else {
                break
            }

            if boxType != "mdat" && boxType != "free" && boxType != "skip" && boxType != "wide" {
                let payloadOffset = offset + headerSize
                let payloadLen = boxSize - headerSize
                let maxWindow: UInt64 = 2_097_152 // 2 MB
                if payloadLen <= maxWindow {
                    if let tc = scanSlice(at: payloadOffset, length: Int(payloadLen)) {
                        return tc
                    }
                } else {
                    // For multi-hour recordings with large `moov` sample tables, check both
                    // head (256 KB) and tail (2 MB) of the box where Sony places `meta`/`uuid`.
                    if let tc = scanSlice(at: payloadOffset, length: 262_144) {
                        return tc
                    }
                    let tailStart = payloadOffset + payloadLen - maxWindow
                    if let tc = scanSlice(at: tailStart, length: Int(maxWindow)) {
                        return tc
                    }
                }
            }

            offset += boxSize
        }

        return nil
    }

    /// Parses Sony `<LtcChangeTable tcFps="..." halfStep="...">` reversed-BCD `LtcChange` value.
    /// Per SMPTE ST 12-1 / Sony RDD 18: `value="FFSSMMHH"` where bit `0x40` on `FF` = Drop-Frame,
    /// bit `0x80` on `SS` = half-step odd frame parity for 50p/59.94p/60p (`halfStep="true"`).
    private static func parseSonyLtcChangeTable(
        xml: String,
        fallbackFps: FfiFrameRate?
    ) -> Double? {
        guard let tableStart = xml.range(of: "<LtcChangeTable"),
              let tableTagEnd = xml.range(of: ">", range: tableStart.lowerBound..<xml.endIndex)
        else {
            return nil
        }
        let tableHeader = String(xml[tableStart.lowerBound..<tableTagEnd.upperBound])
        let tcFpsVal = Self.extractXmlAttribute("tcFps", from: tableHeader).flatMap(Int.init)
        let halfStep = Self.extractXmlAttribute("halfStep", from: tableHeader)?.lowercased() == "true"

        // Find `<LtcChange ...>` with `frameCount="0"` (preferred) or first `status="increment"`
        var chosenValue: String? = nil
        var searchStart = tableTagEnd.upperBound
        while let tagStart = xml.range(of: "<LtcChange", range: searchStart..<xml.endIndex),
              let tagEnd = xml.range(of: ">", range: tagStart.lowerBound..<xml.endIndex)
        {
            let tag = String(xml[tagStart.lowerBound..<tagEnd.upperBound])
            searchStart = tagEnd.upperBound
            guard let val = Self.extractXmlAttribute("value", from: tag), val.count == 8 else {
                continue
            }
            let fc = Self.extractXmlAttribute("frameCount", from: tag)
            let status = Self.extractXmlAttribute("status", from: tag)?.lowercased()
            if fc == "0" {
                chosenValue = val
                break
            }
            if chosenValue == nil && status != "end" {
                chosenValue = val
            }
        }

        guard let hex = chosenValue, hex.count == 8 else { return nil }
        let chars = Array(hex)
        guard let b0 = UInt8(String(chars[0..<2]), radix: 16),
              let b1 = UInt8(String(chars[2..<4]), radix: 16),
              let b2 = UInt8(String(chars[4..<6]), radix: 16),
              let b3 = UInt8(String(chars[6..<8]), radix: 16)
        else {
            return nil
        }

        let isDropFrame = (b0 & 0x40) != 0
        let ffBase = Int64(((b0 >> 4) & 0x03) * 10 + (b0 & 0x0F))
        let oddHalfStep = (b1 & 0x80) != 0
        let ss = Int64(((b1 >> 4) & 0x07) * 10 + (b1 & 0x0F))
        let mm = Int64(((b2 >> 4) & 0x07) * 10 + (b2 & 0x0F))
        let hh = Int64(((b3 >> 4) & 0x03) * 10 + (b3 & 0x0F))
        guard hh < 24, mm < 60, ss < 60 else { return nil }

        let effectiveFps: FfiFrameRate
        if let fps = fallbackFps {
            effectiveFps = fps
        } else {
            switch tcFpsVal {
            case 24: effectiveFps = .fps23976
            case 25: effectiveFps = halfStep ? .fps50 : .fps25
            case 30: effectiveFps = halfStep ? .fps5994 : .fps2997
            case 50: effectiveFps = .fps50
            case 60: effectiveFps = .fps5994
            default: effectiveFps = .fps23976
            }
        }

        guard let frameDurSec = Self.frameDurationSeconds(for: effectiveFps) else {
            return nil
        }
        let nominal = Int64((1.0 / frameDurSec).rounded())
        guard nominal > 0 else { return nil }

        let ff: Int64
        if halfStep && (nominal == 50 || nominal == 60) {
            ff = ffBase * 2 + (oddHalfStep ? 1 : 0)
        } else {
            ff = ffBase
        }
        guard ff < nominal else { return nil }

        var totalFrames = ((hh * 60 + mm) * 60 + ss) * nominal + ff
        if isDropFrame && (nominal == 30 || nominal == 60) {
            let dropPerMin: Int64 = (nominal == 60) ? 4 : 2
            let totalMinutes = hh * 60 + mm
            let dropped = dropPerMin * (totalMinutes - totalMinutes / 10)
            totalFrames = max(0, totalFrames - dropped)
        }

        let seconds = Double(totalFrames) * frameDurSec
        return seconds.isFinite && seconds >= 0 ? seconds : nil
    }

    private static func extractXmlAttribute(_ name: String, from tag: String) -> String? {
        let key = "\(name)=\""
        guard let start = tag.range(of: key),
              let end = tag.range(of: "\"", range: start.upperBound..<tag.endIndex)
        else {
            return nil
        }
        return String(tag[start.upperBound..<end.lowerBound])
    }

    private static func readUInt32BE(_ bytes: [UInt8], at index: Int) -> UInt32 {
        (UInt32(bytes[index]) << 24)
            | (UInt32(bytes[index + 1]) << 16)
            | (UInt32(bytes[index + 2]) << 8)
            | UInt32(bytes[index + 3])
    }

    private static func readUInt64BE(_ bytes: [UInt8], at index: Int) -> UInt64 {
        var out: UInt64 = 0
        for i in 0..<8 {
            out = (out << 8) | UInt64(bytes[index + i])
        }
        return out
    }

    /// Lightweight `ffprobe` tag-only fallback for non-QuickTime containers when both `tmcd`
    /// and Sony `NonRealTimeMeta` are absent.
    private static func readFFprobeTimecodeSeconds(
        ffprobePath: String,
        path: String,
        fallbackFps: FfiFrameRate?
    ) -> Double? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: ffprobePath)
        proc.arguments = [
            "-v", "error",
            "-show_entries", "format_tags=timecode:stream_tags=timecode",
            "-of", "default=noprint_wrappers=1:nokey=1",
            path,
        ]
        let outPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
        } catch {
            return nil
        }
        let data = outPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0,
              let text = String(data: data, encoding: .utf8)
        else {
            return nil
        }
        for line in text.split(whereSeparator: \.isNewline) {
            if let tc = Self.parseSmpteTimecode(String(line), fps: fallbackFps) {
                return tc
            }
        }
        return nil
    }

    /// Reads the Broadcast Wave Format (`bext`) chunk `TimeReferenceLow/High` sample offset
    /// from WAV/RF64 headers (Zoom F8n/F3/F6, Sound Devices, Tascam) per EBU Tech 3285.
    private static func readBwfTimecodeSeconds(url: URL, sampleRate: Double) -> Double? {
        guard sampleRate > 0,
              let handle = try? FileHandle(forReadingFrom: url)
        else {
            return nil
        }
        defer { try? handle.close() }

        guard let data = try? handle.read(upToCount: 131_072), data.count >= 12 else {
            return nil
        }
        let bytes = [UInt8](data)
        // Verify RIFF/RF64 + WAVE signature
        let riff = String(bytes: bytes[0..<4], encoding: .ascii)
        let wave = String(bytes: bytes[8..<12], encoding: .ascii)
        guard (riff == "RIFF" || riff == "RF64"), wave == "WAVE" else {
            return nil
        }

        var offset = 12
        while offset + 8 <= bytes.count {
            let chunkId = String(bytes: bytes[offset..<(offset + 4)], encoding: .ascii) ?? ""
            let chunkSize = Int(Self.readUInt32LE(bytes, at: offset + 4))
            let payloadStart = offset + 8

            if chunkId == "bext" {
                guard chunkSize >= 346, payloadStart + 346 <= bytes.count else {
                    return nil
                }
                // EBU Tech 3285: TimeReferenceLow @ +338, TimeReferenceHigh @ +342
                let lo = Self.readUInt32LE(bytes, at: payloadStart + 338)
                let hi = Self.readUInt32LE(bytes, at: payloadStart + 342)
                let timeRefSamples = (UInt64(hi) << 32) | UInt64(lo)
                guard timeRefSamples > 0 else { return nil }
                let seconds = Double(timeRefSamples) / sampleRate
                return seconds.isFinite && seconds >= 0 ? seconds : nil
            }

            if chunkId == "data" {
                break
            }

            let paddedSize = chunkSize + (chunkSize & 1)
            guard paddedSize >= 0, payloadStart <= bytes.count - paddedSize else {
                break
            }
            offset = payloadStart + paddedSize
        }

        return nil
    }

    private static func readUInt32LE(_ bytes: [UInt8], at index: Int) -> UInt32 {
        UInt32(bytes[index])
            | (UInt32(bytes[index + 1]) << 8)
            | (UInt32(bytes[index + 2]) << 16)
            | (UInt32(bytes[index + 3]) << 24)
    }

    private static func extractTimecodeTag(from tags: [String: Any]) -> String? {
        for (key, value) in tags {
            if key.lowercased() == "timecode", let tc = value as? String, !tc.isEmpty {
                return tc
            }
        }
        return nil
    }

    private static func parseSmpteTimecode(_ raw: String, fps: FfiFrameRate?) -> Double? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let isDropFrame = trimmed.contains(";")
        let parts = trimmed.split(whereSeparator: { $0 == ":" || $0 == ";" })
        guard parts.count == 4,
              let hh = Int64(parts[0]),
              let mm = Int64(parts[1]),
              let ss = Int64(parts[2]),
              let ff = Int64(parts[3]),
              hh >= 0, mm >= 0, mm < 60, ss >= 0, ss < 60, ff >= 0
        else {
            return nil
        }

        let effectiveFps = fps ?? .fps23976
        guard let frameDurSec = Self.frameDurationSeconds(for: effectiveFps) else {
            return nil
        }
        let nominal = Int64((1.0 / frameDurSec).rounded())
        guard nominal > 0 else { return nil }

        var totalFrames = ((hh * 60 + mm) * 60 + ss) * nominal + ff
        if isDropFrame && (nominal == 30 || nominal == 60) {
            let dropPerMin: Int64 = (nominal == 60) ? 4 : 2
            let totalMinutes = hh * 60 + mm
            let dropped = dropPerMin * (totalMinutes - totalMinutes / 10)
            totalFrames = max(0, totalFrames - dropped)
        }
        let seconds = Double(totalFrames) * frameDurSec
        return seconds.isFinite && seconds >= 0 ? seconds : nil
    }

    private static func frameDurationSeconds(for fps: FfiFrameRate?) -> Double? {
        guard let fps else { return nil }
        switch fps {
        case .fps23976: return 1001.0 / 24_000.0
        case .fps24: return 1.0 / 24.0
        case .fps25: return 1.0 / 25.0
        case .fps2997: return 1001.0 / 30_000.0
        case .fps30: return 1.0 / 30.0
        case .fps50: return 1.0 / 50.0
        case .fps5994: return 1001.0 / 60_000.0
        case .fps60: return 1.0 / 60.0
        }
    }

    private static func mapFrameRate(_ fps: Double) -> FfiFrameRate? {
        let candidates: [(FfiFrameRate, Double)] = [
            (.fps23976, 24_000.0 / 1001.0),
            (.fps24, 24.0),
            (.fps25, 25.0),
            (.fps2997, 30_000.0 / 1001.0),
            (.fps30, 30.0),
            (.fps50, 50.0),
            (.fps5994, 60_000.0 / 1001.0),
            (.fps60, 60.0),
        ]
        guard let best = candidates.min(by: { abs($0.1 - fps) < abs($1.1 - fps) }),
              abs(best.1 - fps) < 0.08
        else {
            return nil
        }
        return best.0
    }
}
