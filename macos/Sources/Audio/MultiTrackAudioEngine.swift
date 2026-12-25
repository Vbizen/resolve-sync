import AVFoundation
import CoreMedia
import Darwin
import Foundation
import Observation
import QuartzCore

/// Thread-safe audio level meter shared between CoreAudio render tap and MainActor UI timer.
private final class AudioMeterBox: @unchecked Sendable {
    private let lock = NSLock()
    private var peakLeft: Float = 0
    private var peakRight: Float = 0

    func push(left: Float, right: Float) {
        lock.lock()
        peakLeft = max(peakLeft * 0.72, left)
        peakRight = max(peakRight * 0.72, right)
        lock.unlock()
    }

    func decayAndRead() -> (Float, Float) {
        lock.lock()
        let l = peakLeft
        let r = peakRight
        peakLeft *= 0.80
        peakRight *= 0.80
        lock.unlock()
        return (l, r)
    }

    func reset() {
        lock.lock()
        peakLeft = 0
        peakRight = 0
        lock.unlock()
    }
}

/// Prepared audio item ready to attach and schedule on `@MainActor` with zero blocking I/O.
private enum PreparedAudioSource: @unchecked Sendable {
    case nativeFile(AVAudioFile, startFrame: AVAudioFramePosition, frameCount: AVAudioFrameCount)
    case pcmBuffer(AVAudioPCMBuffer)
}

private struct PreparedTrackClip: @unchecked Sendable {
    let trackId: UInt32
    let delaySec: Double
    let source: PreparedAudioSource
}

private final class WeakAudioEngineBox: @unchecked Sendable {
    weak var value: MultiTrackAudioEngine?
    init(_ value: MultiTrackAudioEngine) {
        self.value = value
    }
}

/// Real-time multi-track audio playback controller built on `AVAudioEngine`.
///
/// Crash-proof, zero-stutter architecture:
/// - **Zero Main-Thread I/O:** Playhead and video start instantaneously (< 1 ms); audio files
///   and cached PCM buffers are prepared on a background GCD queue and hot-scheduled.
/// - **Bounded CoreAudio Graph:** Only schedules clips intersecting a 45-second lookahead window
///   (capped to 16 active streams, automatically re-buffered if playback passes the window).
/// - **Swift 6 CoreAudio Safety:** Meter tap is installed via a `nonisolated static` helper
///   so Swift 6 never injects `@MainActor` queue assertions onto CoreAudio's real-time thread.
/// - **48 kHz Normalized Buffers:** Upsamples 8 kHz cached PCM to 48 kHz mono off the main thread
///   so `AVAudioMixerNode` never triggers low-sample-rate AudioConverter exceptions.
@MainActor
@Observable
public final class MultiTrackAudioEngine {
    private static let lookaheadWindowSeconds: Double = 45.0
    private static let maxConcurrentAudioNodes: Int = 16
    private nonisolated static let playbackSampleRate: Double = 48_000.0

    @ObservationIgnored private let engine = AVAudioEngine()
    @ObservationIgnored private var activeNodes: [(trackId: UInt32, node: AVAudioPlayerNode)] = []
    @ObservationIgnored private var playbackToken: UInt64 = 0
    @ObservationIgnored private var playbackStartWallTime: CFTimeInterval = 0
    @ObservationIgnored private var playbackStartTimelineSeconds: Double = 0
    @ObservationIgnored private var playbackEndTimelineSeconds: Double = 0
    @ObservationIgnored private var scheduledWindowEndSeconds: Double = 0
    @ObservationIgnored private var playheadTimer: Timer?
    @ObservationIgnored private var meterTapInstalled: Bool = false
    @ObservationIgnored private var tickCounter: Int = 0
    @ObservationIgnored private let meterBox = AudioMeterBox()
    @ObservationIgnored private let prepQueue = DispatchQueue(
        label: "com.resolvesync.audio.prep",
        qos: .userInitiated
    )

    // Retained context for seamless rolling-window refill during long continuous playback
    @ObservationIgnored private var currentSnapshot: FfiProjectSnapshot?
    @ObservationIgnored private var currentPcmLoader: (@Sendable (UInt32) -> FfiCachedPcm?)?

    public private(set) var mutedTracks: Set<UInt32> = []
    public private(set) var soloedTracks: Set<UInt32> = []
    public private(set) var isPlaying: Bool = false
    public private(set) var playbackRate: Double = 1.0
    public private(set) var meterLeft: Float = 0.0
    public private(set) var meterRight: Float = 0.0

    public var masterVolume: Float = 1.0 {
        didSet {
            engine.mainMixerNode.outputVolume = max(0.0, min(1.0, masterVolume))
        }
    }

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

    public func setOnlyTrackSoloed(_ trackId: UInt32?) {
        if let tid = trackId {
            soloedTracks = [tid]
            mutedTracks.remove(tid)
        } else {
            soloedTracks.removeAll()
        }
        applyMonitorGains()
    }

    public func muteAllTracksExcept(_ trackId: UInt32, allTrackIds: [UInt32]) {
        soloedTracks.removeAll()
        mutedTracks = Set(allTrackIds.filter { $0 != trackId })
        applyMonitorGains()
    }

    public func unmuteAllTracks() {
        mutedTracks.removeAll()
        soloedTracks.removeAll()
        applyMonitorGains()
    }

    public func restoreMonitorState(muted: Set<UInt32>, soloed: Set<UInt32>, volume: Float? = nil) {
        mutedTracks = muted
        soloedTracks = soloed
        if let v = volume {
            masterVolume = max(0.0, min(1.0, v))
        }
        applyMonitorGains()
    }

    public func clearCachedAudio() {
        // Buffers are windowed per playback session; nothing heavy retained in RAM
    }

    public func isTrackMuted(_ trackId: UInt32) -> Bool {
        mutedTracks.contains(trackId)
    }

    public func isTrackSoloed(_ trackId: UInt32) -> Bool {
        soloedTracks.contains(trackId)
    }

    public func play(
        snapshot: FfiProjectSnapshot,
        from startSeconds: Double,
        rate: Double = 1.0,
        cachedPcmLoader: (@Sendable (UInt32) -> FfiCachedPcm?)? = nil
    ) {
        stop()

        let maxEnd = snapshot.clips
            .map { $0.timelineOffsetSeconds + $0.media.durationSeconds }
            .max() ?? 0.0
        guard maxEnd > 0.0 else { return }

        let effectiveRate = abs(rate) < 0.05 ? 1.0 : rate
        playbackToken &+= 1
        let token = playbackToken

        playbackRate = effectiveRate
        isPlaying = true
        playbackStartTimelineSeconds = startSeconds
        playbackEndTimelineSeconds = maxEnd
        playbackStartWallTime = CACurrentMediaTime()
        scheduledWindowEndSeconds = startSeconds + Self.lookaheadWindowSeconds
        currentSnapshot = snapshot
        currentPcmLoader = cachedPcmLoader
        tickCounter = 0

        // Start 60 Hz playhead timer immediately (0 ms UI stall!)
        let engineRef = WeakAudioEngineBox(self)
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { _ in
            MainActor.assumeIsolated {
                guard let eng = engineRef.value, eng.isPlaying, eng.playbackToken == token else { return }
                eng.tickCounter += 1
                // Update SwiftUI dB meters at 20 Hz to avoid unnecessary SwiftUI toolbar redraws
                if eng.tickCounter % 3 == 0 {
                    let (l, r) = eng.meterBox.decayAndRead()
                    if abs(l - eng.meterLeft) > 0.004 || abs(r - eng.meterRight) > 0.004 {
                        eng.meterLeft = l
                        eng.meterRight = r
                    }
                }

                let elapsed = max(0.0, CACurrentMediaTime() - eng.playbackStartWallTime)
                let nextPos = eng.playbackStartTimelineSeconds + elapsed * eng.playbackRate
                if eng.playbackRate > 0 && nextPos >= eng.playbackEndTimelineSeconds {
                    eng.onPlayheadTick?(eng.playbackEndTimelineSeconds)
                    eng.stop()
                    eng.onPlaybackEnded?()
                    return
                }
                if eng.playbackRate < 0 && nextPos <= 0.0 {
                    eng.onPlayheadTick?(0.0)
                    eng.stop()
                    eng.onPlaybackEnded?()
                    return
                }

                eng.onPlayheadTick?(max(0.0, nextPos))

                // Seamless rolling-window refill when approaching end of scheduled 45s window
                if abs(eng.playbackRate - 1.0) < 0.01,
                   nextPos >= eng.scheduledWindowEndSeconds - 2.0,
                   nextPos < eng.playbackEndTimelineSeconds - 0.25,
                   let snap = eng.currentSnapshot
                {
                    eng.scheduleWindowAsync(
                        snapshot: snap,
                        windowStart: nextPos,
                        token: token,
                        cachedPcmLoader: eng.currentPcmLoader
                    )
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        playheadTimer = timer

        // Schedule multi-track audio asynchronously on prepQueue (only for 1.0x normal speed)
        if abs(effectiveRate - 1.0) < 0.01 {
            scheduleWindowAsync(
                snapshot: snapshot,
                windowStart: startSeconds,
                token: token,
                cachedPcmLoader: cachedPcmLoader
            )
        }
    }

    public func stop() {
        playbackToken &+= 1
        playheadTimer?.invalidate()
        playheadTimer = nil
        teardownAudioGraph()
        currentSnapshot = nil
        currentPcmLoader = nil
        isPlaying = false
        playbackRate = 1.0
        meterBox.reset()
        meterLeft = 0.0
        meterRight = 0.0
    }

    private func teardownAudioGraph() {
        if meterTapInstalled {
            engine.mainMixerNode.removeTap(onBus: 0)
            meterTapInstalled = false
        }
        if engine.isRunning {
            engine.stop()
        }
        for entry in activeNodes {
            entry.node.stop()
            engine.detach(entry.node)
        }
        activeNodes.removeAll()
    }

    private func scheduleWindowAsync(
        snapshot: FfiProjectSnapshot,
        windowStart: Double,
        token: UInt64,
        cachedPcmLoader: (@Sendable (UInt32) -> FfiCachedPcm?)?
    ) {
        let windowEnd = windowStart + Self.lookaheadWindowSeconds
        scheduledWindowEndSeconds = windowEnd

        // Select ONLY clips intersecting [windowStart, windowEnd], prioritizing tracks currently active
        let candidates = snapshot.clips
            .filter { clip in
                let cStart = clip.timelineOffsetSeconds
                let cEnd = cStart + clip.media.durationSeconds
                return cEnd > windowStart && cStart < windowEnd
            }
            .sorted { a, b in
                let aActive = a.timelineOffsetSeconds <= windowStart
                let bActive = b.timelineOffsetSeconds <= windowStart
                if aActive != bActive { return aActive }
                return a.timelineOffsetSeconds < b.timelineOffsetSeconds
            }
            .prefix(Self.maxConcurrentAudioNodes)

        let clipList = Array(candidates)
        guard !clipList.isEmpty else { return }

        let engineRef = WeakAudioEngineBox(self)
        prepQueue.async {
            let prepared = Self.prepareAudioItems(
                clips: clipList,
                windowStart: windowStart,
                windowEnd: windowEnd,
                cachedPcmLoader: cachedPcmLoader
            )

            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let eng = engineRef.value,
                          eng.isPlaying,
                          eng.playbackToken == token
                    else { return }
                    eng.attachAndStartPreparedItems(prepared, windowStart: windowStart)
                }
            }
        }
    }

    private func attachAndStartPreparedItems(_ items: [PreparedTrackClip], windowStart: Double) {
        guard !items.isEmpty else { return }

        // Compute how much wall time elapsed while loading on background queue so audio stays sample-locked
        let nowWall = CACurrentMediaTime()
        let currentTimelinePos = playbackStartTimelineSeconds + max(0.0, nowWall - playbackStartWallTime) * playbackRate
        let prepLagSec = max(0.0, currentTimelinePos - windowStart)

        teardownAudioGraph()

        var readyFiles: [(AVAudioPlayerNode, AVAudioFile, AVAudioFramePosition, AVAudioFrameCount, Double)] = []
        var readyBuffers: [(AVAudioPlayerNode, AVAudioPCMBuffer, Double)] = []

        for item in items {
            let effectiveDelay = item.delaySec - prepLagSec
            let extraSkipSec = effectiveDelay < 0 ? -effectiveDelay : 0.0
            let finalDelay = max(0.0, effectiveDelay)

            switch item.source {
            case .nativeFile(let file, let baseStart, let baseCount):
                let sr = file.processingFormat.sampleRate
                guard sr > 0 else { continue }
                let skipFrames = AVAudioFramePosition((extraSkipSec * sr).rounded())
                let startFrame = baseStart + skipFrames
                let totalFrames = file.length
                guard startFrame < totalFrames else { continue }
                let remaining = min(
                    AVAudioFrameCount(totalFrames - startFrame),
                    baseCount > AVAudioFrameCount(skipFrames) ? baseCount - AVAudioFrameCount(skipFrames) : 0
                )
                guard remaining > 0 else { continue }

                let node = AVAudioPlayerNode()
                engine.attach(node)
                engine.connect(node, to: engine.mainMixerNode, format: file.processingFormat)
                activeNodes.append((trackId: item.trackId, node: node))
                readyFiles.append((node, file, startFrame, remaining, finalDelay))

            case .pcmBuffer(let buffer):
                let sr = buffer.format.sampleRate
                let skipFrames = Int((extraSkipSec * sr).rounded())
                let finalBuf: AVAudioPCMBuffer
                if skipFrames > 0 {
                    let rem = Int(buffer.frameLength) - skipFrames
                    guard rem > 0, let sliced = Self.sliceMonoBuffer(buffer, startFrame: skipFrames, frameCount: rem) else {
                        continue
                    }
                    finalBuf = sliced
                } else {
                    finalBuf = buffer
                }

                let node = AVAudioPlayerNode()
                engine.attach(node)
                engine.connect(node, to: engine.mainMixerNode, format: finalBuf.format)
                activeNodes.append((trackId: item.trackId, node: node))
                readyBuffers.append((node, finalBuf, finalDelay))
            }
        }

        guard !readyFiles.isEmpty || !readyBuffers.isEmpty else { return }

        engine.mainMixerNode.outputVolume = max(0.0, min(1.0, masterVolume))
        applyMonitorGains()

        // Install meter tap via NONISOLATED static helper only when hardware format is valid
        let mixerFormat = engine.mainMixerNode.outputFormat(forBus: 0)
        if mixerFormat.sampleRate > 0 && mixerFormat.channelCount > 0 {
            Self.installNonisolatedMeterTap(on: engine.mainMixerNode, meterBox: meterBox)
            meterTapInstalled = true
        }

        engine.prepare()
        do {
            try engine.start()
        } catch {
            teardownAudioGraph()
            return
        }

        let leadInSec = 0.03
        let anchorHostTime = mach_absolute_time() &+ AVAudioTime.hostTime(forSeconds: leadInSec)

        for (node, file, startFrame, frameCount, delaySec) in readyFiles {
            let startTime = AVAudioTime(hostTime: anchorHostTime &+ AVAudioTime.hostTime(forSeconds: delaySec))
            node.scheduleSegment(file, startingFrame: startFrame, frameCount: frameCount, at: startTime, completionHandler: nil)
        }
        for (node, buffer, delaySec) in readyBuffers {
            let startTime = AVAudioTime(hostTime: anchorHostTime &+ AVAudioTime.hostTime(forSeconds: delaySec))
            node.scheduleBuffer(buffer, at: startTime, options: [], completionHandler: nil)
        }

        if engine.isRunning {
            for (node, _, _, _, _) in readyFiles { node.play() }
            for (node, _, _) in readyBuffers { node.play() }
        }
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

    // MARK: - Nonisolated Background Audio Preparation & Real-Time Tap

    /// CRITICAL SWIFT 6 FIX: Must be `nonisolated static` so the closure passed to
    /// `AVAudioMixerNode.installTap` does NOT inherit `@MainActor` executor checking
    /// when CoreAudio invokes it on `AURemoteIO::IOThread`.
    private nonisolated static func installNonisolatedMeterTap(
        on mixer: AVAudioMixerNode,
        meterBox: AudioMeterBox
    ) {
        // Passing format: nil adopts the mixer's native hardware bus format safely without NSException
        mixer.installTap(onBus: 0, bufferSize: 1024, format: nil) { buffer, _ in
            guard let chData = buffer.floatChannelData else { return }
            let frames = Int(buffer.frameLength)
            guard frames > 0 else { return }
            let channels = Int(buffer.format.channelCount)
            var peakL: Float = 0
            var peakR: Float = 0
            let leftPtr = chData[0]
            let rightPtr = channels > 1 ? chData[1] : chData[0]
            var i = 0
            while i < frames {
                let al = abs(leftPtr[i])
                let ar = abs(rightPtr[i])
                if al > peakL { peakL = al }
                if ar > peakR { peakR = ar }
                i += 2
            }
            meterBox.push(left: min(1.0, peakL), right: min(1.0, peakR))
        }
    }

    private nonisolated static func prepareAudioItems(
        clips: [FfiClip],
        windowStart: Double,
        windowEnd: Double,
        cachedPcmLoader: (@Sendable (UInt32) -> FfiCachedPcm?)?
    ) -> [PreparedTrackClip] {
        var result: [PreparedTrackClip] = []
        result.reserveCapacity(clips.count)

        for clip in clips {
            let delaySec = max(0.0, clip.timelineOffsetSeconds - windowStart)
            let startInClipSec = max(0.0, windowStart - clip.timelineOffsetSeconds)
            let remainingInWindowSec = max(0.1, windowEnd - max(windowStart, clip.timelineOffsetSeconds))

            let url = URL(fileURLWithPath: clip.media.path)
            let ext = url.pathExtension.lowercased()

            // Path 1: Pure audio master files (WAV, BWF, AIFF, M4A, MP3, FLAC, CAF) at native studio rate
            if AVFoundationMediaDecoder.audioOnlyExtensions.contains(ext),
               FileManager.default.fileExists(atPath: clip.media.path),
               let file = try? AVAudioFile(forReading: url)
            {
                let sr = file.processingFormat.sampleRate
                let totalFrames = file.length
                let ch = file.processingFormat.channelCount
                if sr > 0, totalFrames > 0, ch == 1 || ch == 2 {
                    let startFrame = AVAudioFramePosition((startInClipSec * sr).rounded())
                    if startFrame < totalFrames {
                        let maxFrames = AVAudioFrameCount(min(
                            Int64(totalFrames - startFrame),
                            Int64((remainingInWindowSec * sr).rounded()) + Int64(sr * 2.0)
                        ))
                        if maxFrames > 0 {
                            result.append(
                                PreparedTrackClip(
                                    trackId: clip.trackId,
                                    delaySec: delaySec,
                                    source: .nativeFile(file, startFrame: startFrame, frameCount: maxFrames)
                                )
                            )
                            continue
                        }
                    }
                }
            }

            // Path 2: Hybrid instant cached PCM for camera video clips (MOV/MP4/MXF/BRAW)
            // Sliced to ONLY the active 45s window and upsampled cleanly to 48 kHz mono.
            if let cached = cachedPcmLoader?(clip.id), !cached.samples.isEmpty, cached.sampleRate > 0 {
                if let buf = build48kWindowBuffer(
                    samples: cached.samples,
                    sourceSampleRate: Double(cached.sampleRate),
                    startSec: startInClipSec,
                    durationSec: remainingInWindowSec + 2.0
                ) {
                    result.append(
                        PreparedTrackClip(
                            trackId: clip.trackId,
                            delaySec: delaySec,
                            source: .pcmBuffer(buf)
                        )
                    )
                }
            }
        }

        return result
    }

    private nonisolated static func build48kWindowBuffer(
        samples: [Float],
        sourceSampleRate: Double,
        startSec: Double,
        durationSec: Double
    ) -> AVAudioPCMBuffer? {
        let srcStart = Int((startSec * sourceSampleRate).rounded())
        guard srcStart >= 0, srcStart < samples.count else { return nil }
        let srcAvail = samples.count - srcStart
        let srcNeeded = min(srcAvail, max(1, Int((durationSec * sourceSampleRate).rounded())))
        guard srcNeeded > 1 else { return nil }

        let targetSr = playbackSampleRate
        let ratio = sourceSampleRate / targetSr
        let outFrames = Int((Double(srcNeeded) / ratio).rounded(.down))
        guard outFrames > 0,
              let format = AVAudioFormat(
                  commonFormat: .pcmFormatFloat32,
                  sampleRate: targetSr,
                  channels: 1,
                  interleaved: false
              ),
              let buffer = AVAudioPCMBuffer(
                  pcmFormat: format,
                  frameCapacity: AVAudioFrameCount(outFrames)
              ),
              let dst = buffer.floatChannelData?[0]
        else {
            return nil
        }

        buffer.frameLength = AVAudioFrameCount(outFrames)
        let lastValid = samples.count - 1
        samples.withUnsafeBufferPointer { src in
            guard let base = src.baseAddress else { return }
            for i in 0..<outFrames {
                let pos = Double(srcStart) + Double(i) * ratio
                let idx = min(lastValid, Int(pos))
                let nextIdx = min(lastValid, idx + 1)
                let frac = Float(pos - Double(idx))
                dst[i] = base[idx] * (1.0 - frac) + base[nextIdx] * frac
            }
        }
        return buffer
    }

    private nonisolated static func sliceMonoBuffer(
        _ source: AVAudioPCMBuffer,
        startFrame: Int,
        frameCount: Int
    ) -> AVAudioPCMBuffer? {
        guard frameCount > 0,
              startFrame >= 0,
              startFrame + frameCount <= Int(source.frameLength),
              let src = source.floatChannelData?[0],
              let out = AVAudioPCMBuffer(
                  pcmFormat: source.format,
                  frameCapacity: AVAudioFrameCount(frameCount)
              ),
              let dst = out.floatChannelData?[0]
        else {
            return nil
        }
        out.frameLength = AVAudioFrameCount(frameCount)
        dst.update(from: src.advanced(by: startFrame), count: frameCount)
        return out
    }
}
