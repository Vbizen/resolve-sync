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
/// Performance & Crash-Safety Engineering:
/// - Diff-checks `visibleSlots` so 60 Hz playback ticks NEVER rebuild SwiftUI's multicam grid
///   unless tracks or active clips actually change.
/// - Caches `AVURLAsset` with `PreferPreciseDurationAndTiming = false` so clip transitions open
///   in < 1 ms without scanning 4K GOP tables on the Main Thread.
/// - Safely skips offline files and non-AVFoundation containers (`MXF`, `BRAW`, `MTS`, `MKV`)
///   so `AVPlayer` never stalls or crashes on unsupported codecs.
@MainActor
@Observable
public final class LipSyncVideoController {
    private static let avFoundationVideoExtensions: Set<String> = [
        "mov", "mp4", "m4v", "qt"
    ]

    public struct TileSlot: Identifiable, Equatable {
        public let id: Int
        public let player: AVPlayer
        public var trackId: UInt32?
        public var trackBadge: String = ""
        public var trackName: String = ""
        public var activeClip: FfiClip?
        public var currentClipId: UInt32?
        public var unsupportedPreviewCodec: Bool = false

        public static func == (lhs: TileSlot, rhs: TileSlot) -> Bool {
            lhs.id == rhs.id
                && lhs.player === rhs.player
                && lhs.trackId == rhs.trackId
                && lhs.trackBadge == rhs.trackBadge
                && lhs.trackName == rhs.trackName
                && lhs.activeClip?.id == rhs.activeClip?.id
                && lhs.currentClipId == rhs.currentClipId
                && lhs.unsupportedPreviewCodec == rhs.unsupportedPreviewCodec
        }
    }

    public var gridMode: MulticamGridMode = .single
    public var currentPage: Int = 0
    public var focusedTrackId: UInt32? = nil
    public private(set) var totalPages: Int = 1
    public private(set) var activeCameraCount: Int = 0
    public private(set) var visibleSlots: [TileSlot] = []

    @ObservationIgnored private var playerPool: [AVPlayer] = []
    @ObservationIgnored private var assetCache: [String: AVURLAsset] = [:]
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

    public func clearAssetCache() {
        assetCache.removeAll()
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

        let allCameras = snapshot.tracks.filter { $0.kind == .camera }
        var cameraBadgeMap: [UInt32: String] = [:]
        for (idx, tr) in allCameras.enumerated() {
            cameraBadgeMap[tr.id] = "V\(idx + 1)"
        }

        let enabledCameras = allCameras.filter { !disabledVideoTracks.contains($0.id) }
        if activeCameraCount != enabledCameras.count {
            activeCameraCount = enabledCameras.count
        }

        let displayedTracks: [FfiTrack]
        if gridMode == .single {
            if totalPages != 1 { totalPages = 1 }
            if currentPage != 0 { currentPage = 0 }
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
            let pages = max(1, (enabledCameras.count + cap - 1) / cap)
            if totalPages != pages { totalPages = pages }
            if currentPage >= pages {
                currentPage = max(0, pages - 1)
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

            var unsupportedCodec = false
            if let clip = clip {
                let ext = URL(fileURLWithPath: clip.media.path).pathExtension.lowercased()
                let playableByAVF = Self.avFoundationVideoExtensions.contains(ext)
                    && FileManager.default.fileExists(atPath: clip.media.path)

                if playableByAVF {
                    let localTimeSec = max(0.0, playheadSeconds - clip.timelineOffsetSeconds)
                    let targetTime = CMTime(seconds: localTimeSec, preferredTimescale: 600)

                    if slotClipIds[idx] != clip.id {
                        let asset = cachedAsset(for: clip.media.path)
                        let item = AVPlayerItem(asset: asset)
                        player.replaceCurrentItem(with: item)
                        slotClipIds[idx] = clip.id
                        let tol = isHeavyGrid ? CMTime(seconds: 0.08, preferredTimescale: 600) : .zero
                        player.seek(to: targetTime, toleranceBefore: tol, toleranceAfter: tol)
                        lastGridSeekTime[idx] = now
                    } else if !isPlaying {
                        let lastSeek = lastGridSeekTime[idx] ?? 0
                        if now - lastSeek >= 0.025 {
                            player.seek(to: targetTime, toleranceBefore: .zero, toleranceAfter: .zero)
                            lastGridSeekTime[idx] = now
                        }
                    } else if fluidPlayback {
                        let currentSec = CMTimeGetSeconds(player.currentTime())
                        if currentSec.isFinite && abs(currentSec - localTimeSec) > 0.20 {
                            let lastSeek = lastGridSeekTime[idx] ?? 0
                            if now - lastSeek >= 0.40 {
                                player.seek(to: targetTime, toleranceBefore: .zero, toleranceAfter: .zero)
                                lastGridSeekTime[idx] = now
                            }
                        }
                    } else {
                        // Heavy 3x3 / 4x4 grid or J/K/L shuttle: smooth frame-paced seeks
                        let lastSeek = lastGridSeekTime[idx] ?? 0
                        let minInterval = isHeavyGrid ? 0.14 : 0.07
                        if now - lastSeek >= minInterval {
                            let tol = CMTime(seconds: 0.10, preferredTimescale: 600)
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
                    unsupportedCodec = FileManager.default.fileExists(atPath: clip.media.path)
                    if slotClipIds[idx] != nil {
                        player.pause()
                        player.replaceCurrentItem(with: nil)
                        slotClipIds.removeValue(forKey: idx)
                    }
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
                    currentClipId: slotClipIds[idx],
                    unsupportedPreviewCodec: unsupportedCodec
                )
            )
        }

        // Only notify SwiftUI when visible tiles actually changed (prevents 60 Hz grid rebuilds!)
        if visibleSlots != nextSlots {
            visibleSlots = nextSlots
        }
    }

    private func cachedAsset(for path: String) -> AVURLAsset {
        if let existing = assetCache[path] {
            return existing
        }
        if assetCache.count > 64 {
            assetCache.removeAll()
        }
        let asset = AVURLAsset(
            url: URL(fileURLWithPath: path),
            options: [AVURLAssetPreferPreciseDurationAndTimingKey: false]
        )
        assetCache[path] = asset
        return asset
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
