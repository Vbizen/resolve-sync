import AVFoundation
import CoreMedia
import Darwin
import Foundation
import Observation
import QuartzCore

/// Real-time multi-track audio playback controller built on `AVAudioEngine`.
///
/// Uses host-time scheduling (`AVAudioTime(hostTime:)`) and per-clip native format
/// connections (`audioFile.processingFormat`) so mono, stereo, and mixed sample-rate
/// tracks play reliably on first launch with instantaneous per-track Mute/Solo switching.
@MainActor
@Observable
public final class MultiTrackAudioEngine {
    @ObservationIgnored private let engine = AVAudioEngine()
    @ObservationIgnored private var activeNodes: [(trackId: UInt32, node: AVAudioPlayerNode)] = []
    @ObservationIgnored private var audioFiles: [String: AVAudioFile] = [:]
    @ObservationIgnored private var extractingPaths: Set<String> = []
    @ObservationIgnored private var playbackStartWallTime: CFTimeInterval = 0
    @ObservationIgnored private var playbackStartTimelineSeconds: Double = 0
    @ObservationIgnored private var playbackEndTimelineSeconds: Double = 0
    @ObservationIgnored private var playheadTimer: Timer?

    public private(set) var mutedTracks: Set<UInt32> = []
    public private(set) var soloedTracks: Set<UInt32> = []
    public private(set) var isPlaying: Bool = false

    @ObservationIgnored public var onPlayheadTick: ((Double) -> Void)?
    @ObservationIgnored public var onPlaybackEnded: (() -> Void)?

    public init() {}

    public func setTrackMuted(_ trackId: UInt32, muted: Bool) {
        if muted {
            mutedTracks.insert(trackId)
        } else {
            mutedTracks.remove(trackId)
        }
        applyMonitorGains()
    }

    public func setTrackSoloed(_ trackId: UInt32, soloed: Bool) {
        if soloed {
            soloedTracks.insert(trackId)
        } else {
            soloedTracks.remove(trackId)
        }
        applyMonitorGains()
    }

    public func isTrackMuted(_ trackId: UInt32) -> Bool {
        mutedTracks.contains(trackId)
    }

    public func isTrackSoloed(_ trackId: UInt32) -> Bool {
        soloedTracks.contains(trackId)
    }

    public func play(snapshot: FfiProjectSnapshot, from startSeconds: Double) {
        stop()

        let maxEnd = snapshot.clips
            .map { $0.timelineOffsetSeconds + $0.media.durationSeconds }
            .max() ?? 0.0
        guard maxEnd > 0.0 else { return }

        // Prepare per-clip AVAudioPlayerNodes using each file's exact processingFormat
        // so mono (1ch) and stereo (2ch) clips never hit channel-count mismatches.
        var scheduled: [(trackId: UInt32, node: AVAudioPlayerNode, file: AVAudioFile, startFrame: AVAudioFramePosition, frameCount: AVAudioFrameCount, delaySec: Double)] = []

        for clip in snapshot.clips {
            let clipEnd = clip.timelineOffsetSeconds + clip.media.durationSeconds
            guard clipEnd > startSeconds else { continue }
            guard let audioFile = loadOrScheduleExtraction(path: clip.media.path) else { continue }

            let fileSr = audioFile.processingFormat.sampleRate
            let totalFrames = audioFile.length
            guard totalFrames > 0, fileSr > 0 else { continue }

            let startInClipSec = max(0.0, startSeconds - clip.timelineOffsetSeconds)
            let delaySec = max(0.0, clip.timelineOffsetSeconds - startSeconds)

            let startFrame = AVAudioFramePosition((startInClipSec * fileSr).rounded())
            guard startFrame < totalFrames else { continue }
            let remainingFrames = AVAudioFrameCount(totalFrames - startFrame)

            let node = AVAudioPlayerNode()
            engine.attach(node)
            engine.connect(node, to: engine.mainMixerNode, format: audioFile.processingFormat)
            activeNodes.append((trackId: clip.trackId, node: node))
            scheduled.append((
                trackId: clip.trackId,
                node: node,
                file: audioFile,
                startFrame: startFrame,
                frameCount: remainingFrames,
                delaySec: delaySec
            ))
        }

        applyMonitorGains()

        if !scheduled.isEmpty {
            engine.prepare()
            if !engine.isRunning {
                do {
                    try engine.start()
                } catch {
                    // Keep playhead & video preview functional even if audio output device is unavailable
                }
            }

            // Host-time anchor works immediately after engine.start() without waiting for lastRenderTime.
            let leadInTicks = AVAudioTime.hostTime(forSeconds: 0.04)
            let anchorHostTime = mach_absolute_time() &+ leadInTicks

            for item in scheduled {
                let delayTicks = AVAudioTime.hostTime(forSeconds: item.delaySec)
                let startTime = AVAudioTime(hostTime: anchorHostTime &+ delayTicks)
                item.node.scheduleSegment(
                    item.file,
                    startingFrame: item.startFrame,
                    frameCount: item.frameCount,
                    at: startTime,
                    completionHandler: nil
                )
            }

            if engine.isRunning {
                for item in scheduled {
                    item.node.play()
                }
            }
        }

        isPlaying = true
        playbackStartTimelineSeconds = startSeconds
        playbackEndTimelineSeconds = maxEnd
        playbackStartWallTime = CACurrentMediaTime() + (scheduled.isEmpty ? 0.0 : 0.04)

        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isPlaying else { return }
                let elapsed = max(0.0, CACurrentMediaTime() - self.playbackStartWallTime)
                let nextPos = self.playbackStartTimelineSeconds + elapsed
                if nextPos >= self.playbackEndTimelineSeconds {
                    self.onPlayheadTick?(self.playbackEndTimelineSeconds)
                    self.stop()
                    self.onPlaybackEnded?()
                } else {
                    self.onPlayheadTick?(nextPos)
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        playheadTimer = timer
    }

    public func stop() {
        playheadTimer?.invalidate()
        playheadTimer = nil
        for entry in activeNodes {
            entry.node.stop()
            engine.detach(entry.node)
        }
        activeNodes.removeAll()
        isPlaying = false
    }

    private func applyMonitorGains() {
        let hasSolo = !soloedTracks.isEmpty
        for entry in activeNodes {
            let audible: Bool
            if hasSolo {
                audible = soloedTracks.contains(entry.trackId) && !mutedTracks.contains(entry.trackId)
            } else {
                audible = !mutedTracks.contains(entry.trackId)
            }
            entry.node.volume = audible ? 1.0 : 0.0
        }
    }

    private func loadOrScheduleExtraction(path: String) -> AVAudioFile? {
        if let cached = audioFiles[path] {
            return cached
        }
        let url = URL(fileURLWithPath: path)
        guard FileManager.default.fileExists(atPath: path) else {
            return nil
        }
        if let file = try? AVAudioFile(forReading: url) {
            audioFiles[path] = file
            return file
        }

        // Video containers (.mp4/.mov with H.264/HEVC) sometimes cannot be opened directly by
        // AVAudioFile; check for a cached CAF proxy or extract one asynchronously in the background.
        let proxyURL = playbackProxyURL(for: path)
        if FileManager.default.fileExists(atPath: proxyURL.path),
           let proxyFile = try? AVAudioFile(forReading: proxyURL)
        {
            audioFiles[path] = proxyFile
            return proxyFile
        }

        if !extractingPaths.contains(path) {
            extractingPaths.insert(path)
            Task.detached(priority: .utility) {
                let ok = Self.extractAudioProxy(from: url, to: proxyURL)
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.extractingPaths.remove(path)
                    if ok, let proxyFile = try? AVAudioFile(forReading: proxyURL) {
                        self.audioFiles[path] = proxyFile
                    }
                }
            }
        }
        return nil
    }

    private func playbackProxyURL(for path: String) -> URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
        let dir = caches.appendingPathComponent("com.resolvesync.app/playback_audio", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var hash: UInt64 = 14695981039346656037
        for byte in path.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 1099511628211
        }
        return dir.appendingPathComponent(String(format: "%016llx.caf", hash))
    }

    private nonisolated static func extractAudioProxy(from sourceURL: URL, to destURL: URL) -> Bool {
        let asset = AVURLAsset(url: sourceURL)
        let semaphore = DispatchSemaphore(value: 0)
        final class TrackBox: @unchecked Sendable {
            var track: AVAssetTrack?
        }
        let box = TrackBox()
        Task {
            box.track = try? await asset.loadTracks(withMediaType: .audio).first
            semaphore.signal()
        }
        semaphore.wait()

        guard let audioTrack = box.track,
              let reader = try? AVAssetReader(asset: asset)
        else {
            return false
        }

        let outputSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 48_000.0,
            AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        let output = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: outputSettings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { return false }
        reader.add(output)
        guard reader.startReading() else { return false }

        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 48_000.0,
            channels: 2,
            interleaved: false
        ) else {
            return false
        }

        let tempURL = destURL.appendingPathExtension("tmp")
        try? FileManager.default.removeItem(at: tempURL)
        guard let writer = try? AVAudioFile(
            forWriting: tempURL,
            settings: format.settings,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        ) else {
            return false
        }

        while let sampleBuffer = output.copyNextSampleBuffer() {
            let numFrames = CMSampleBufferGetNumSamples(sampleBuffer)
            guard numFrames > 0,
                  let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer)
            else { continue }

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
            guard status == noErr, let ptr = dataPointer else { continue }
            let floatCount = totalLength / MemoryLayout<Float>.size
            let frameCount = floatCount / 2
            guard frameCount > 0,
                  let pcmBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frameCount)),
                  let ch0 = pcmBuffer.floatChannelData?[0],
                  let ch1 = pcmBuffer.floatChannelData?[1]
            else { continue }

            pcmBuffer.frameLength = AVAudioFrameCount(frameCount)
            ptr.withMemoryRebound(to: Float.self, capacity: floatCount) { interleaved in
                for i in 0..<frameCount {
                    ch0[i] = interleaved[i * 2]
                    ch1[i] = interleaved[i * 2 + 1]
                }
            }
            try? writer.write(from: pcmBuffer)
        }

        if reader.status == .completed {
            try? FileManager.default.removeItem(at: destURL)
            try? FileManager.default.moveItem(at: tempURL, to: destURL)
            return true
        }
        try? FileManager.default.removeItem(at: tempURL)
        return false
    }
}
