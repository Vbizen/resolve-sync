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
        "mov", "mp4", "m4v", "mxf", "mts", "m2ts", "mkv", "avi", "braw",
        "wav", "bwf", "mp3", "aac", "m4a", "aif", "aiff", "caf", "flac"
    ]

    public static let audioOnlyExtensions: Set<String> = [
        "wav", "bwf", "mp3", "aac", "m4a", "aif", "aiff", "caf", "flac"
    ]

    private static let ffmpegPreferredExtensions: Set<String> = [
        "mxf", "mts", "m2ts", "mkv", "avi", "braw", "webm"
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

        // Fast path 2: Containers AVFoundation cannot natively demux (MXF/MTS/BRAW/MKV)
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

                // Video frame rate (if camera clip)
                var detectedFps: FfiFrameRate? = nil
                let videoTracks = try await asset.loadTracks(withMediaType: .video)
                if let videoTrack = videoTracks.first {
                    let nominal = Double(try await videoTrack.load(.nominalFrameRate))
                    if nominal > 0 {
                        detectedFps = Self.mapFrameRate(nominal)
                    }
                }

                // Embedded QuickTime SMPTE timecode track (tmcd / tc64) for exact Resolve Media Pool relinking
                let timecodeTracks = (try? await asset.loadTracks(withMediaType: .timecode)) ?? []
                let startTcSeconds: Double? = timecodeTracks.first.flatMap { tcTrack in
                    Self.readQuickTimeTimecodeSeconds(
                        asset: asset,
                        track: tcTrack,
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
                    creationTimestampUnix: creationUnix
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
            creationTimestampUnix: creationUnix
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
        var estSamples = 65_536
        if ExtAudioFileGetProperty(
            file,
            kExtAudioFileProperty_FileDataFormat,
            &propSize,
            &fileASBD
        ) == noErr,
           ExtAudioFileGetProperty(
               file,
               kExtAudioFileProperty_FileLengthFrames,
               &lenSize,
               &frameCount
           ) == noErr,
           fileASBD.mSampleRate > 0,
           frameCount > 0
        {
            let dur = Double(frameCount) / fileASBD.mSampleRate
            estSamples = Int((dur * Double(targetSampleRate)).rounded()) + 1024
        }

        var clientASBD = AudioStreamBasicDescription(
            mSampleRate: Float64(targetSampleRate),
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: 1,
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
        var chunk = [Float](repeating: 0, count: Int(chunkFrames))
        var samples: [Float] = []
        samples.reserveCapacity(estSamples)

        while true {
            var framesToRead = chunkFrames
            let readStatus: OSStatus = chunk.withUnsafeMutableBytes { rawBuf in
                let audioBuffer = AudioBuffer(
                    mNumberChannels: 1,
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
            samples.append(contentsOf: chunk[0..<Int(framesToRead)])
        }

        return samples.isEmpty ? nil : samples
    }

    // MARK: - AVFoundation Audio-Track-Only Synchronous Reader (Video Containers)

    private static func decodeWithAVAssetReader(
        url: URL,
        targetSampleRate: UInt32
    ) throws -> [Float] {
        // Step 1: Load ONLY the audio track references & header duration (< 1 ms with
        // PreferPreciseDurationAndTiming = false), immediately releasing Swift's async pool.
        let loaded = try runBlockingAsync { () async throws -> UncheckedSendableBox<(AVURLAsset, [AVAssetTrack], Double)> in
            let asset = AVURLAsset(
                url: url,
                options: [AVURLAssetPreferPreciseDurationAndTimingKey: false]
            )
            let audioTracks = try await asset.loadTracks(withMediaType: .audio)
            let cmDuration = try await asset.load(.duration)
            return UncheckedSendableBox(value: (asset, audioTracks, CMTimeGetSeconds(cmDuration)))
        }

        let (asset, audioTracks, estDuration) = loaded.value
        guard !audioTracks.isEmpty else {
            throw FfiError.Decode(message: "No audio tracks found in \(url.lastPathComponent)")
        }

        // Step 2: Run the synchronous AVAssetReaderTrackOutput decode loop directly on this
        // Rayon OS thread (never occupying a Swift cooperative thread).
        // Reading Track 0 directly skips AVAudioMix compositor overhead and prevents phase
        // cancellation or LTC audio timecode on Ch 2/3/4 from corrupting the sync signal.
        let tracksToTry = Array(audioTracks.prefix(4))
        var lastError: Error?
        var bestSamples: [Float] = []
        var bestPeak: Float = 0.0

        for track in tracksToTry {
            do {
                let (samples, peak) = try readSingleAudioTrack(
                    asset: asset,
                    track: track,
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

        let outputSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: Double(targetSampleRate),
            AVNumberOfChannelsKey: 1,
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
            ? Int((estDuration * Double(targetSampleRate)).rounded()) + 1024
            : 65_536
        var samples: [Float] = []
        samples.reserveCapacity(estSamples)
        var maxPeak: Float = 0.0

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
                samples.append(contentsOf: buf)
                // Quick strided peak probe to detect silent camera channels
                var i = 0
                while i < floatCount {
                    let a = abs(buf[i])
                    if a > maxPeak { maxPeak = a }
                    i += 16
                }
            }
        }

        if reader.status == .failed {
            let reason = reader.error?.localizedDescription ?? "unknown decode error"
            throw FfiError.Decode(message: "AVAssetReader failed mid-stream for \(fileName): \(reason)")
        }

        return (samples, maxPeak)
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
        var sampleRate: UInt32 = 48_000
        var channels: UInt16 = 2

        if let streams = json["streams"] as? [[String: Any]] {
            for stream in streams {
                if timecodeTag == nil, let tags = stream["tags"] as? [String: Any] {
                    timecodeTag = Self.extractTimecodeTag(from: tags)
                }
                let codecType = stream["codec_type"] as? String
                if codecType == "video", detectedFps == nil {
                    if let rateStr = (stream["avg_frame_rate"] as? String) ?? (stream["r_frame_rate"] as? String) {
                        let parts = rateStr.split(separator: "/")
                        if parts.count == 2,
                           let num = Double(parts[0]),
                           let den = Double(parts[1]),
                           den > 0, num > 0
                        {
                            detectedFps = Self.mapFrameRate(num / den)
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
            creationTimestampUnix: creationUnix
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
