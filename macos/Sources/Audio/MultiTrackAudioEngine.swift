import AVFoundation
import Foundation

/// Real-time multi-track audio playback controller built on `AVAudioEngine`.
///
/// Schedules overlapping clips from a synced timeline with per-track Mute and Solo
/// monitoring so editors can immediately A/B camera scratch audio against external
/// master recorders.
@MainActor
public final class MultiTrackAudioEngine {
    private let engine = AVAudioEngine()
    private var trackNodes: [UInt32: AVAudioPlayerNode] = [:]
    private var audioFiles: [String: AVAudioFile] = [:]

    private var mutedTracks: Set<UInt32> = []
    private var soloedTracks: Set<UInt32> = []

    private var playbackStartWallTime: CFTimeInterval = 0
    private var playbackStartTimelineSeconds: Double = 0
    private var playheadTimer: Timer?

    public private(set) var isPlaying: Bool = false
    public var onPlayheadTick: ((Double) -> Void)?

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

        let outputFormat = engine.mainMixerNode.outputFormat(forBus: 0)
        let sampleRate = outputFormat.sampleRate > 0 ? outputFormat.sampleRate : 48_000.0

        // Ensure one AVAudioPlayerNode exists per track
        for track in snapshot.tracks {
            if trackNodes[track.id] == nil {
                let node = AVAudioPlayerNode()
                engine.attach(node)
                engine.connect(node, to: engine.mainMixerNode, format: nil)
                trackNodes[track.id] = node
            }
        }
        applyMonitorGains()

        if !engine.isRunning {
            try? engine.start()
        }

        // Schedule active and upcoming clips relative to a common host-time anchor
        guard let lastRender = engine.outputNode.lastRenderTime else {
            return
        }
        let anchorSample = lastRender.sampleTime + AVAudioFramePosition(sampleRate * 0.04)

        for clip in snapshot.clips {
            let clipEnd = clip.timelineOffsetSeconds + clip.media.durationSeconds
            guard clipEnd > startSeconds else { continue }
            guard let node = trackNodes[clip.trackId] else { continue }
            guard let audioFile = loadAudioFile(path: clip.media.path) else { continue }

            let fileSr = audioFile.processingFormat.sampleRate
            let totalFrames = audioFile.length
            guard totalFrames > 0, fileSr > 0 else { continue }

            let startInClipSec = max(0.0, startSeconds - clip.timelineOffsetSeconds)
            let delaySec = max(0.0, clip.timelineOffsetSeconds - startSeconds)

            let startFrame = AVAudioFramePosition((startInClipSec * fileSr).rounded())
            guard startFrame < totalFrames else { continue }
            let remainingFrames = AVAudioFrameCount(totalFrames - startFrame)

            let playAtSample = anchorSample + AVAudioFramePosition((delaySec * sampleRate).rounded())
            let playAtTime = AVAudioTime(sampleTime: playAtSample, atRate: sampleRate)

            node.scheduleSegment(
                audioFile,
                startingFrame: startFrame,
                frameCount: remainingFrames,
                at: playAtTime,
                completionHandler: nil
            )
        }

        for node in trackNodes.values {
            node.play()
        }

        isPlaying = true
        playbackStartTimelineSeconds = startSeconds
        playbackStartWallTime = CACurrentMediaTime()

        playheadTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isPlaying else { return }
                let elapsed = CACurrentMediaTime() - self.playbackStartWallTime
                self.onPlayheadTick?(self.playbackStartTimelineSeconds + elapsed)
            }
        }
    }

    public func stop() {
        playheadTimer?.invalidate()
        playheadTimer = nil
        for node in trackNodes.values {
            node.stop()
        }
        isPlaying = false
    }

    private func applyMonitorGains() {
        let hasSolo = !soloedTracks.isEmpty
        for (trackId, node) in trackNodes {
            let audible: Bool
            if hasSolo {
                audible = soloedTracks.contains(trackId) && !mutedTracks.contains(trackId)
            } else {
                audible = !mutedTracks.contains(trackId)
            }
            node.volume = audible ? 1.0 : 0.0
        }
    }

    private func loadAudioFile(path: String) -> AVAudioFile? {
        if let cached = audioFiles[path] {
            return cached
        }
        let url = URL(fileURLWithPath: path)
        guard FileManager.default.fileExists(atPath: path),
              let file = try? AVAudioFile(forReading: url)
        else {
            return nil
        }
        audioFiles[path] = file
        return file
    }
}
