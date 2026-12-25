import AppKit
import AVFoundation
import Foundation
import Observation
import QuartzCore
import SwiftUI

public enum MulticamGridMode: String, Codable, CaseIterable, Sendable {
    case single = "1x1"
    case grid2x2 = "2x2"
    case grid3x3 = "3x3"
    case grid4x4 = "4x4"

    public var label: String { rawValue.replacingOccurrences(of: "x", with: "×") }

    public var columns: Int {
        switch self {
        case .single: return 1
        case .grid2x2: return 2
        case .grid3x3: return 3
        case .grid4x4: return 4
        }
    }

    public var capacity: Int { columns * columns }
}

/// Drives up to 16 hardware-accelerated muted `AVPlayer` tiles for DaVinci Resolve-style
/// `1×1`, `2×2`, `3×3`, and `4×4` multicam lip-sync verification.
///
/// Smart Mac Studio performance:
/// - `1×1` & `2×2`: full fluid hardware playback locked to the timeline playhead.
/// - `3×3` & `4×4`: staggered frame-paced preview (~10 fps during playback, frame-exact on scrub/pause)
///   so 9–16 simultaneous 4K camera streams stay completely responsive without saturating VideoToolbox.
@MainActor
@Observable
public final class LipSyncVideoController {
    public struct TileSlot: Identifiable {
        public let id: Int
        public let player: AVPlayer
        public var trackId: UInt32?
        public var trackBadge: String = ""
        public var trackName: String = ""
        public var activeClip: FfiClip?
        public var currentClipId: UInt32?
    }

    public var gridMode: MulticamGridMode = .single
    public var currentPage: Int = 0
    public var focusedTrackId: UInt32? = nil
    public private(set) var totalPages: Int = 1
    public private(set) var activeCameraCount: Int = 0
    public private(set) var visibleSlots: [TileSlot] = []

    @ObservationIgnored private var playerPool: [AVPlayer] = []
    @ObservationIgnored private var slotClipIds: [Int: UInt32] = [:]
    @ObservationIgnored private var lastGridSeekTime: [Int: CFTimeInterval] = [:]
    @ObservationIgnored private var preZoomGridMode: MulticamGridMode = .grid2x2

    public init() {
        ensurePoolSize(4)
    }

    /// Backwards-compatible primary player accessor for `1×1` mode.
    public var player: AVPlayer {
        ensurePoolSize(1)
        return playerPool[0]
    }

    public func toggleZoomTrack(_ trackId: UInt32) {
        if gridMode == .single && focusedTrackId == trackId && activeCameraCount > 1 {
            gridMode = preZoomGridMode == .single ? .grid2x2 : preZoomGridMode
            focusedTrackId = nil
        } else {
            if gridMode != .single {
                preZoomGridMode = gridMode
            }
            focusedTrackId = trackId
            gridMode = .single
        }
    }

    public func nextPage() {
        guard totalPages > 1 else { return }
        currentPage = (currentPage + 1) % totalPages
    }

    public func previousPage() {
        guard totalPages > 1 else { return }
        currentPage = (currentPage - 1 + totalPages) % totalPages
    }

    public func syncPreview(
        snapshot: FfiProjectSnapshot,
        playheadSeconds: Double,
        preferredClipId: UInt32?,
        disabledVideoTracks: Set<UInt32> = [],
        isPlaying: Bool,
        playbackRate: Double = 1.0
    ) {
        let audioOnlyExts = AVFoundationMediaDecoder.audioOnlyExtensions
        let isVideoFile: (FfiClip) -> Bool = { clip in
            let ext = URL(fileURLWithPath: clip.media.path).pathExtension.lowercased()
            return !audioOnlyExts.contains(ext)
        }

        // Gather enabled camera tracks in V1, V2, V3... order
        let allCameras = snapshot.tracks.filter { $0.kind == .camera }
        var cameraBadgeMap: [UInt32: String] = [:]
        for (idx, tr) in allCameras.enumerated() {
            cameraBadgeMap[tr.id] = "V\(idx + 1)"
        }

        let enabledCameras = allCameras.filter { !disabledVideoTracks.contains($0.id) }
        activeCameraCount = enabledCameras.count

        // Determine which tracks occupy the visible tiles
        let displayedTracks: [FfiTrack]
        if gridMode == .single {
            totalPages = 1
            currentPage = 0
            if let focused = focusedTrackId,
               let tr = enabledCameras.first(where: { $0.id == focused })
            {
                displayedTracks = [tr]
            } else if let prefClipId = preferredClipId,
                      let prefClip = snapshot.clips.first(where: { $0.id == prefClipId && isVideoFile($0) }),
                      let tr = enabledCameras.first(where: { $0.id == prefClip.trackId })
            {
                displayedTracks = [tr]
            } else {
                // DaVinci Resolve priority: highest-numbered enabled camera track (V4 -> V3 -> V2 -> V1)
                // that has a clip intersecting the playhead; fallback to top enabled camera.
                let activeTop = enabledCameras.reversed().first { tr in
                    snapshot.clips.contains { clip in
                        clip.trackId == tr.id
                            && isVideoFile(clip)
                            && playheadSeconds >= clip.timelineOffsetSeconds
                            && playheadSeconds <= clip.timelineOffsetSeconds + clip.media.durationSeconds
                    }
                }
                if let top = activeTop ?? enabledCameras.last {
                    displayedTracks = [top]
                } else {
                    displayedTracks = []
                }
            }
        } else {
            let cap = gridMode.capacity
            totalPages = max(1, (enabledCameras.count + cap - 1) / cap)
            if currentPage >= totalPages {
                currentPage = max(0, totalPages - 1)
            }
            let start = currentPage * cap
            let end = min(enabledCameras.count, start + cap)
            displayedTracks = start < end ? Array(enabledCameras[start..<end]) : []
        }

        let slotCount = max(1, gridMode == .single ? 1 : min(gridMode.capacity, max(1, displayedTracks.count)))
        ensurePoolSize(slotCount)

        let now = CACurrentMediaTime()
        let isHeavyGrid = gridMode == .grid3x3 || gridMode == .grid4x4
        let fluidPlayback = isPlaying && !isHeavyGrid && abs(playbackRate - 1.0) < 0.01

        var nextSlots: [TileSlot] = []
        nextSlots.reserveCapacity(displayedTracks.count)

        for idx in 0..<playerPool.count {
            let player = playerPool[idx]
            guard idx < displayedTracks.count else {
                if slotClipIds[idx] != nil {
                    player.pause()
                    player.replaceCurrentItem(with: nil)
                    slotClipIds.removeValue(forKey: idx)
                }
                continue
            }

            let track = displayedTracks[idx]
            let clip = snapshot.clips.first { c in
                c.trackId == track.id
                    && isVideoFile(c)
                    && playheadSeconds >= c.timelineOffsetSeconds
                    && playheadSeconds <= c.timelineOffsetSeconds + c.media.durationSeconds
            }

            if let clip = clip {
                let localTimeSec = max(0.0, playheadSeconds - clip.timelineOffsetSeconds)
                let targetTime = CMTime(seconds: localTimeSec, preferredTimescale: 600)

                if slotClipIds[idx] != clip.id {
                    let url = URL(fileURLWithPath: clip.media.path)
                    let item = AVPlayerItem(url: url)
                    player.replaceCurrentItem(with: item)
                    slotClipIds[idx] = clip.id
                    let tol = isHeavyGrid ? CMTime(seconds: 0.06, preferredTimescale: 600) : .zero
                    player.seek(to: targetTime, toleranceBefore: tol, toleranceAfter: tol)
                    lastGridSeekTime[idx] = now
                } else if !isPlaying {
                    player.seek(to: targetTime, toleranceBefore: .zero, toleranceAfter: .zero)
                    lastGridSeekTime[idx] = now
                } else if fluidPlayback {
                    let currentSec = CMTimeGetSeconds(player.currentTime())
                    if !currentSec.isFinite || abs(currentSec - localTimeSec) > 0.12 {
                        player.seek(to: targetTime, toleranceBefore: .zero, toleranceAfter: .zero)
                    }
                } else {
                    // Heavy 3x3 / 4x4 grid or J/K/L shuttle: frame-paced staggered seeks (~10 fps)
                    let lastSeek = lastGridSeekTime[idx] ?? 0
                    let minInterval = isHeavyGrid ? 0.11 : 0.06
                    if now - lastSeek >= minInterval {
                        let tol = CMTime(seconds: 0.08, preferredTimescale: 600)
                        player.seek(to: targetTime, toleranceBefore: tol, toleranceAfter: tol)
                        lastGridSeekTime[idx] = now
                    }
                }

                if fluidPlayback {
                    if player.rate == 0 {
                        player.play()
                    }
                } else if player.rate != 0 {
                    player.pause()
                }
            } else {
                if slotClipIds[idx] != nil {
                    player.pause()
                    player.replaceCurrentItem(with: nil)
                    slotClipIds.removeValue(forKey: idx)
                }
            }

            nextSlots.append(
                TileSlot(
                    id: idx,
                    player: player,
                    trackId: track.id,
                    trackBadge: cameraBadgeMap[track.id] ?? "V\(idx + 1)",
                    trackName: track.name,
                    activeClip: clip,
                    currentClipId: slotClipIds[idx]
                )
            )
        }

        visibleSlots = nextSlots
    }

    private func ensurePoolSize(_ needed: Int) {
        while playerPool.count < needed {
            let p = AVPlayer()
            p.isMuted = true
            p.actionAtItemEnd = .pause
            p.automaticallyWaitsToMinimizeStalling = false
            playerPool.append(p)
        }
    }
}

/// Clean DaVinci Resolve-style hardware video layer without bulky macOS `VideoPlayer` transport
/// chrome, so clicking or pressing Spacebar never conflicts with timeline controls.
public struct CleanVideoLayerView: NSViewRepresentable {
    public let player: AVPlayer

    public init(player: AVPlayer) {
        self.player = player
    }

    public func makeNSView(context: Context) -> PlayerLayerNSView {
        let view = PlayerLayerNSView()
        view.playerLayer.player = player
        return view
    }

    public func updateNSView(_ nsView: PlayerLayerNSView, context: Context) {
        if nsView.playerLayer.player !== player {
            nsView.playerLayer.player = player
        }
    }
}

public final class PlayerLayerNSView: NSView {
    public let playerLayer = AVPlayerLayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer = CALayer()
        layer?.backgroundColor = NSColor.black.cgColor
        playerLayer.videoGravity = .resizeAspect
        playerLayer.backgroundColor = NSColor.black.cgColor
        layer?.addSublayer(playerLayer)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        playerLayer.frame = bounds
        CATransaction.commit()
    }
}
