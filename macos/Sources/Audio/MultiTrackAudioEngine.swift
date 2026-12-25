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
        peakLeft *= 0.82
        peakRight *= 0.82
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

/// Real-time multi-track audio playback controller built on `AVAudioEngine`.
///
/// Hybrid Instant Playback:
/// - Pure audio master files (WAV, BWF, AIFF, M4A, MP3, FLAC, CAF) stream directly at full
///   native 48 kHz+ studio quality via `AVAudioFile`.
/// - Camera video clips (MOV, MP4, MXF, MTS, BRAW) play instantaneously (0s wait, zero temp
///   files) from ResolveSync's cached analysis PCM buffers (or fast on-demand decode if unsynced).
/// - Supports instantaneous per-track Mute/Solo, master volume, stereo dB level meter, and
///   DaVinci Resolve / Premiere J-K-L shuttle rates (-4x, -2x, -1x, 0, +1x, +2x, +4x).
@MainActor
@Observable
public final class MultiTrackAudioEngine {
    @ObservationIgnored private let engine = AVAudioEngine()
    @ObservationIgnored private var activeNodes: [(trackId: UInt32, node: AVAudioPlayerNode)] = []
    @ObservationIgnored private var audioFiles: [String: AVAudioFile] = [:]
    @ObservationIgnored private var pcmBuffers: [String: AVAudioPCMBuffer] = [:]
    @ObservationIgnored private var playbackStartWallTime: CFTimeInterval = 0
    @ObservationIgnored private var playbackStartTimelineSeconds: Double = 0
    @ObservationIgnored private var playbackEndTimelineSeconds: Double = 0
    @ObservationIgnored private var playheadTimer: Timer?
    @ObservationIgnored private var meterTapInstalled: Bool = false
    @ObservationIgnored private let meterBox = AudioMeterBox()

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
        audioFiles.removeAll()
        pcmBuffers.removeAll()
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
        cachedPcmProvider: ((UInt32) -> FfiCachedPcm?)? = nil,
        fallbackDecoder: AVFoundationMediaDecoder? = nil
    ) {
        stop()

        let maxEnd = snapshot.clips
            .map { $0.timelineOffsetSeconds + $0.media.durationSeconds }
            .max() ?? 0.0
        guard maxEnd > 0.0 else { return }

        let effectiveRate = abs(rate) < 0.05 ? 1.0 : rate
        playbackRate = effectiveRate

        var scheduledFiles: [(
            trackId: UInt32,
            node: AVAudioPlayerNode,
            file: AVAudioFile,
            startFrame: AVAudioFramePosition,
            frameCount: AVAudioFrameCount,
            delaySec: Double
        )] = []
        var scheduledBuffers: [(
            trackId: UInt32,
            node: AVAudioPlayerNode,
            buffer: AVAudioPCMBuffer,
            delaySec: Double
        )] = []

        // Schedule full multi-track audio at standard 1.0x forward speed;
        // fast/reverse J-K-L shuttling runs silent fluid video & playhead scrub cleanly.
        if abs(effectiveRate - 1.0) < 0.01 {
            // Schedule clips near or after the playhead (prioritize immediate window first)
            for clip in snapshot.clips {
                let clipEnd = clip.timelineOffsetSeconds + clip.media.durationSeconds
                guard clipEnd > startSeconds else { continue }
                let delaySec = max(0.0, clip.timelineOffsetSeconds - startSeconds)
                let startInClipSec = max(0.0, startSeconds - clip.timelineOffsetSeconds)

                // Path 1: Native AVAudioFile (48 kHz+ studio quality for WAV/AIFF/M4A/MP3/FLAC)
                if let audioFile = loadNativeAudioFile(path: clip.media.path) {
                    let fileSr = audioFile.processingFormat.sampleRate
                    let totalFrames = audioFile.length
                    guard totalFrames > 0, fileSr > 0 else { continue }
                    let startFrame = AVAudioFramePosition((startInClipSec * fileSr).rounded())
                    guard startFrame < totalFrames else { continue }
                    let remainingFrames = AVAudioFrameCount(totalFrames - startFrame)

                    let node = AVAudioPlayerNode()
                    engine.attach(node)
                    engine.connect(node, to: engine.mainMixerNode, format: audioFile.processingFormat)
                    activeNodes.append((trackId: clip.trackId, node: node))
                    scheduledFiles.append((
                        trackId: clip.trackId,
                        node: node,
                        file: audioFile,
                        startFrame: startFrame,
                        frameCount: remainingFrames,
                        delaySec: delaySec
                    ))
                    continue
                }

                // Path 2: Hybrid instant PCM buffer for camera MOV/MP4/MXF/BRAW clips
                // (zero temp files, 0s wait from DiskCache)
                if let fullBuf = loadCachedOrDecodedBuffer(
                    clip: clip,
                    cachedPcmProvider: cachedPcmProvider,
                    fallbackDecoder: fallbackDecoder,
                    allowOnDemandDecode: delaySec < 2.0
                ) {
                    let sr = fullBuf.format.sampleRate
                    let totalFrames = Int(fullBuf.frameLength)
                    let startFrame = Int((startInClipSec * sr).rounded())
                    guard startFrame < totalFrames else { continue }
                    let remaining = totalFrames - startFrame
                    guard let slice = sliceMonoBuffer(fullBuf, startFrame: startFrame, frameCount: remaining) else {
                        continue
                    }

                    let node = AVAudioPlayerNode()
                    engine.attach(node)
                    engine.connect(node, to: engine.mainMixerNode, format: slice.format)
                    activeNodes.append((trackId: clip.trackId, node: node))
                    scheduledBuffers.append((
                        trackId: clip.trackId,
                        node: node,
                        buffer: slice,
                        delaySec: delaySec
                    ))
                }
            }
        }

        engine.mainMixerNode.outputVolume = max(0.0, min(1.0, masterVolume))
        applyMonitorGains()

        let hasAudio = !scheduledFiles.isEmpty || !scheduledBuffers.isEmpty
        if hasAudio {
            installMeterTapIfNeeded()
            engine.prepare()
            if !engine.isRunning {
                do {
                    try engine.start()
                } catch {
                    // Keep playhead & video preview functional even without audio output hardware
                }
            }

            let leadInTicks = AVAudioTime.hostTime(forSeconds: 0.035)
            let anchorHostTime = mach_absolute_time() &+ leadInTicks

            for item in scheduledFiles {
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

            for item in scheduledBuffers {
                let delayTicks = AVAudioTime.hostTime(forSeconds: item.delaySec)
                let startTime = AVAudioTime(hostTime: anchorHostTime &+ delayTicks)
                item.node.scheduleBuffer(item.buffer, at: startTime, options: [], completionHandler: nil)
            }

            if engine.isRunning {
                for item in scheduledFiles { item.node.play() }
                for item in scheduledBuffers { item.node.play() }
            }
        }

        isPlaying = true
        playbackStartTimelineSeconds = startSeconds
        playbackEndTimelineSeconds = maxEnd
        playbackStartWallTime = CACurrentMediaTime() + (hasAudio ? 0.035 : 0.0)

        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isPlaying else { return }
                let (l, r) = self.meterBox.decayAndRead()
                self.meterLeft = l
                self.meterRight = r

                let elapsed = max(0.0, CACurrentMediaTime() - self.playbackStartWallTime)
                let nextPos = self.playbackStartTimelineSeconds + elapsed * self.playbackRate
                if self.playbackRate > 0 && nextPos >= self.playbackEndTimelineSeconds {
                    self.onPlayheadTick?(self.playbackEndTimelineSeconds)
                    self.stop()
                    self.onPlaybackEnded?()
                } else if self.playbackRate < 0 && nextPos <= 0.0 {
                    self.onPlayheadTick?(0.0)
                    self.stop()
                    self.onPlaybackEnded?()
                } else {
                    self.onPlayheadTick?(max(0.0, nextPos))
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
        playbackRate = 1.0
        meterBox.reset()
        meterLeft = 0.0
        meterRight = 0.0
    }

    private func installMeterTapIfNeeded() {
        guard !meterTapInstalled else { return }
        let mixer = engine.mainMixerNode
        let format = mixer.outputFormat(forBus: 0)
        guard format.channelCount > 0, format.sampleRate > 0 else { return }

        let box = meterBox
        mixer.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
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
            box.push(left: min(1.0, peakL), right: min(1.0, peakR))
        }
        meterTapInstalled = true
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

    private func loadNativeAudioFile(path: String) -> AVAudioFile? {
        if let cached = audioFiles[path] {
            return cached
        }
        let url = URL(fileURLWithPath: path)
        let ext = url.pathExtension.lowercased()
        // Only open pure audio containers via AVAudioFile so MOV/MP4 video files use instant PCM
        guard AVFoundationMediaDecoder.audioOnlyExtensions.contains(ext),
              FileManager.default.fileExists(atPath: path),
              let file = try? AVAudioFile(forReading: url)
        else {
            return nil
        }
        audioFiles[path] = file
        return file
    }

    private func loadCachedOrDecodedBuffer(
        clip: FfiClip,
        cachedPcmProvider: ((UInt32) -> FfiCachedPcm?)?,
        fallbackDecoder: AVFoundationMediaDecoder?,
        allowOnDemandDecode: Bool
    ) -> AVAudioPCMBuffer? {
        let key = clip.contentHash.isEmpty ? clip.media.path : clip.contentHash
        if let existing = pcmBuffers[key] {
            return existing
        }

        if let cached = cachedPcmProvider?(clip.id), !cached.samples.isEmpty {
            if let buf = makeMonoBuffer(samples: cached.samples, sampleRate: Double(cached.sampleRate)) {
                pcmBuffers[key] = buf
                return buf
            }
        }

        // If user hits Play before running Sync, decode intersecting video clip cleanly at 8 kHz
        if allowOnDemandDecode,
           let dec = fallbackDecoder,
           FileManager.default.fileExists(atPath: clip.media.path),
           let samples = try? dec.decodeMonoPcm(path: clip.media.path, targetSampleRate: 8_000),
           !samples.isEmpty,
           let buf = makeMonoBuffer(samples: samples, sampleRate: 8_000.0)
        {
            pcmBuffers[key] = buf
            return buf
        }

        return nil
    }

    private func makeMonoBuffer(samples: [Float], sampleRate: Double) -> AVAudioPCMBuffer? {
        guard !samples.isEmpty,
              let format = AVAudioFormat(
                  commonFormat: .pcmFormatFloat32,
                  sampleRate: sampleRate,
                  channels: 1,
                  interleaved: false
              ),
              let buffer = AVAudioPCMBuffer(
                  pcmFormat: format,
                  frameCapacity: AVAudioFrameCount(samples.count)
              ),
              let dst = buffer.floatChannelData?[0]
        else {
            return nil
        }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { src in
            if let base = src.baseAddress {
                dst.update(from: base, count: samples.count)
            }
        }
        return buffer
    }

    private func sliceMonoBuffer(
        _ source: AVAudioPCMBuffer,
        startFrame: Int,
        frameCount: Int
    ) -> AVAudioPCMBuffer? {
        guard frameCount > 0,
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
