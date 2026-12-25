import AVFoundation
import Foundation

/// Drives a single-stream muted `AVPlayer` synced to the timeline playhead so editors can
/// visually inspect lip-sync while audio is monitored through `MultiTrackAudioEngine`.
@MainActor
public final class LipSyncVideoController {
    public let player: AVPlayer = {
        let p = AVPlayer()
        p.isMuted = true
        p.actionAtItemEnd = .pause
        return p
    }()

    private var currentClipId: UInt32?

    public init() {}

    /// Update the video preview to display the frame at `playheadSeconds` on the selected
    /// camera track (or the top-most camera clip intersecting the playhead).
    public func syncPreview(
        snapshot: FfiProjectSnapshot,
        playheadSeconds: Double,
        preferredClipId: UInt32?,
        isPlaying: Bool
    ) {
        let cameraTrackIds = Set(
            snapshot.tracks.filter { $0.kind == .camera }.map(\.id)
        )

        let audioOnlyExts: Set<String> = ["wav", "mp3", "aac", "m4a", "aif", "aiff", "caf"]
        let isVideoFile: (FfiClip) -> Bool = { clip in
            let ext = URL(fileURLWithPath: clip.media.path).pathExtension.lowercased()
            return !audioOnlyExts.contains(ext)
        }

        let activeClip: FfiClip? = {
            if let preferred = preferredClipId,
               let clip = snapshot.clips.first(where: {
                   $0.id == preferred && cameraTrackIds.contains($0.trackId) && isVideoFile($0)
               }),
               playheadSeconds >= clip.timelineOffsetSeconds,
               playheadSeconds <= clip.timelineOffsetSeconds + clip.media.durationSeconds
            {
                return clip
            }
            return snapshot.clips.first { clip in
                cameraTrackIds.contains(clip.trackId)
                    && isVideoFile(clip)
                    && playheadSeconds >= clip.timelineOffsetSeconds
                    && playheadSeconds <= clip.timelineOffsetSeconds + clip.media.durationSeconds
            }
        }()

        guard let clip = activeClip else {
            if currentClipId != nil {
                player.pause()
                player.replaceCurrentItem(with: nil)
                currentClipId = nil
            }
            return
        }

        let localTimeSec = max(0.0, playheadSeconds - clip.timelineOffsetSeconds)
        let targetTime = CMTime(seconds: localTimeSec, preferredTimescale: 600)

        if currentClipId != clip.id {
            let url = URL(fileURLWithPath: clip.media.path)
            let item = AVPlayerItem(url: url)
            player.replaceCurrentItem(with: item)
            currentClipId = clip.id
            player.seek(to: targetTime, toleranceBefore: .zero, toleranceAfter: .zero)
        } else if !isPlaying {
            player.seek(to: targetTime, toleranceBefore: .zero, toleranceAfter: .zero)
        } else {
            let currentSec = CMTimeGetSeconds(player.currentTime())
            if abs(currentSec - localTimeSec) > 0.08 {
                player.seek(to: targetTime, toleranceBefore: .zero, toleranceAfter: .zero)
            }
        }

        if isPlaying {
            if player.rate == 0 {
                player.play()
            }
        } else {
            player.pause()
        }
    }
}
