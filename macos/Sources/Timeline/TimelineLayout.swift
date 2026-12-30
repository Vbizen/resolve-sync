import AppKit
import Foundation
import simd
import SwiftUI

/// Single source of truth for timeline geometry and Sync Group color-coding shared across
/// Track Headers, `WaveformTimelineView`, and `MetalWaveformRenderer`.
///
/// Layout order (matching DaVinci Resolve Edit Page):
/// - Video tracks stacked upward (`Vn ... V2, V1`) above the V/A divider
/// - Audio tracks stacked downward (`A1, A2 ... Am`) below the V/A divider
public struct TimelineTrackRow: Identifiable, Sendable {
    public let id: UInt32
    public let track: FfiTrack
    public let badge: String
    public let y: CGFloat
    public let height: CGFloat
    public let colorIndex: Int
    public let clipCount: Int
    public let syncedCount: Int
    public let unmatchedCount: Int
    public let totalDurationSeconds: Double
    public let hasDividerAbove: Bool
}

public enum TrackHeightPreset: String, CaseIterable, Sendable {
    case compact = "Compact"
    case medium = "Medium"
    case tall = "Tall"
    case fillWindow = "Fill Window"

    public var videoHeight: CGFloat {
        switch self {
        case .compact: return 44
        case .medium: return 64
        case .tall: return 116
        case .fillWindow: return 116
        }
    }

    public var audioHeight: CGFloat {
        switch self {
        case .compact: return 38
        case .medium: return 54
        case .tall: return 96
        case .fillWindow: return 96
        }
    }
}

public enum TimelineLayout {
    public static let rulerHeight: CGFloat = 34
    public static let trackSpacing: CGFloat = 4
    public static let vaDividerHeight: CGFloat = 10
    public static let leftPadding: CGFloat = 14
    public static let trackHeaderWidth: CGFloat = 208
    public static let minTrackHeight: CGFloat = 34
    public static let maxTrackHeight: CGFloat = 220

    /// Compute balanced track heights so all tracks fill the visible timeline viewport cleanly.
    public static func computeFillHeights(
        videoTrackCount: Int,
        audioTrackCount: Int,
        viewportHeight: CGFloat
    ) -> (video: CGFloat, audio: CGFloat) {
        let totalTracks = videoTrackCount + audioTrackCount
        guard totalTracks > 0, viewportHeight.isFinite, viewportHeight > rulerHeight + 60 else {
            return (TrackHeightPreset.tall.videoHeight, TrackHeightPreset.tall.audioHeight)
        }
        let dividerOverhead: CGFloat = (videoTrackCount > 0 && audioTrackCount > 0) ? vaDividerHeight : 0
        let chromeOverhead = rulerHeight + 12 + dividerOverhead + CGFloat(totalTracks) * trackSpacing
        let available = max(120, viewportHeight - chromeOverhead)
        let perTrack = floor(available / CGFloat(totalTracks))
        let videoH = clampHeight(perTrack)
        let audioH = clampHeight(perTrack)
        return (videoH, audioH)
    }

    /// Compute pixel-exact Resolve track rows (`Vn..V1` above divider, `A1..Am` below).
    public static func computeRows(
        snapshot: FfiProjectSnapshot,
        videoHeight: CGFloat,
        audioHeight: CGFloat,
        customHeights: [UInt32: CGFloat]
    ) -> (rows: [TimelineTrackRow], dividerY: CGFloat?, totalContentHeight: CGFloat) {
        var statsMap: [UInt32: (total: Int, synced: Int, unmatched: Int, dur: Double)] = [:]
        statsMap.reserveCapacity(snapshot.tracks.count)
        for clip in snapshot.clips {
            var entry = statsMap[clip.trackId] ?? (0, 0, 0, 0.0)
            entry.total += 1
            entry.dur += clip.activeDurationSeconds
            switch clip.status {
            case .synced, .locked:
                entry.synced += 1
            case .unmatched:
                entry.unmatched += 1
            case .pending:
                break
            }
            statsMap[clip.trackId] = entry
        }

        let cameraTracks = snapshot.tracks.filter { $0.kind == .camera }
        let audioTracks = snapshot.tracks.filter { $0.kind == .externalAudio }

        var rows: [TimelineTrackRow] = []
        rows.reserveCapacity(snapshot.tracks.count)

        var y: CGFloat = rulerHeight + 4

        // Video tracks stacked upward (V4, V3, V2, V1) so V1 sits right above the V/A divider
        for reverseOffset in 0..<cameraTracks.count {
            let vIdx = cameraTracks.count - 1 - reverseOffset
            let track = cameraTracks[vIdx]
            let h = clampHeight(customHeights[track.id] ?? videoHeight)
            let st = statsMap[track.id] ?? (0, 0, 0, 0.0)
            rows.append(
                TimelineTrackRow(
                    id: track.id,
                    track: track,
                    badge: "V\(vIdx + 1)",
                    y: y,
                    height: h,
                    colorIndex: vIdx,
                    clipCount: st.total,
                    syncedCount: st.synced,
                    unmatchedCount: st.unmatched,
                    totalDurationSeconds: st.dur,
                    hasDividerAbove: false
                )
            )
            y += h + trackSpacing
        }

        var dividerY: CGFloat? = nil
        if !cameraTracks.isEmpty && !audioTracks.isEmpty {
            dividerY = y + (vaDividerHeight - trackSpacing) * 0.5
            y += vaDividerHeight
        }

        // Audio tracks stacked downward (A1, A2, A3...)
        for (aIdx, track) in audioTracks.enumerated() {
            let h = clampHeight(customHeights[track.id] ?? audioHeight)
            let st = statsMap[track.id] ?? (0, 0, 0, 0.0)
            rows.append(
                TimelineTrackRow(
                    id: track.id,
                    track: track,
                    badge: "A\(aIdx + 1)",
                    y: y,
                    height: h,
                    colorIndex: aIdx,
                    clipCount: st.total,
                    syncedCount: st.synced,
                    unmatchedCount: st.unmatched,
                    totalDurationSeconds: st.dur,
                    hasDividerAbove: aIdx == 0 && !cameraTracks.isEmpty
                )
            )
            y += h + trackSpacing
        }

        return (rows, dividerY, max(320, y + 36))
    }

    public static func computeRowLookup(_ rows: [TimelineTrackRow]) -> [UInt32: TimelineTrackRow] {
        var lookup: [UInt32: TimelineTrackRow] = [:]
        lookup.reserveCapacity(rows.count)
        for row in rows {
            lookup[row.id] = row
        }
        return lookup
    }

    /// Shared mipmap level selector used by both `MetalWaveformRenderer` and CPU fallback.
    public static func selectMipmapLevel(
        in mipmaps: FfiWaveformMipmaps,
        pixelsPerSecond: Double
    ) -> FfiWaveformLevel? {
        guard !mipmaps.levels.isEmpty else { return nil }
        let samplesPerPixel = Double(mipmaps.sampleRate) / max(pixelsPerSecond, 0.002)
        return mipmaps.levels.last(where: { Double($0.samplesPerBucket) <= samplesPerPixel })
            ?? mipmaps.levels[0]
    }

    public static func clampHeight(_ value: CGFloat) -> CGFloat {
        min(maxTrackHeight, max(minTrackHeight, value))
    }

    // MARK: - Delegated Color & Formatting Helpers (Single Source of Truth)

    public static func islandRGB(islandId: UInt32) -> (r: CGFloat, g: CGFloat, b: CGFloat) {
        DesignTokens.Colors.islandRGB(islandId: islandId)
    }

    public static func islandNSColor(islandId: UInt32) -> NSColor {
        DesignTokens.Colors.islandNSColor(islandId: islandId)
    }

    public static func islandSwiftUIColor(islandId: UInt32) -> Color {
        DesignTokens.Colors.islandSwiftUIColor(islandId: islandId)
    }

    public static func clipBodyRGB(for clip: FfiClip, kind: FfiTrackKind) -> (r: CGFloat, g: CGFloat, b: CGFloat) {
        DesignTokens.Colors.clipBodyRGB(for: clip, kind: kind)
    }

    public static func clipBodyNSColor(for clip: FfiClip, kind: FfiTrackKind) -> NSColor {
        DesignTokens.Colors.clipBodyNSColor(for: clip, kind: kind)
    }

    public static func clipWaveformSIMD(for clip: FfiClip, kind: FfiTrackKind) -> SIMD4<Float> {
        DesignTokens.Colors.clipWaveformSIMD(for: clip, kind: kind)
    }

    public static func trackBadgeColor(kind: FfiTrackKind) -> Color {
        DesignTokens.Colors.trackBadgeColor(kind: kind)
    }

    public static func statusStripeNSColor(for clip: FfiClip, isOffline: Bool = false) -> NSColor {
        DesignTokens.Colors.statusNSColor(for: clip, isOffline: isOffline)
    }

    public static func formatTimecode(seconds: Double, fps: FfiFrameRate) -> String {
        FrameRateFormatting.formatTimecode(seconds: seconds, fps: fps)
    }

    public static func formatShortDuration(_ seconds: Double) -> String {
        FrameRateFormatting.formatShortDuration(seconds)
    }
}
