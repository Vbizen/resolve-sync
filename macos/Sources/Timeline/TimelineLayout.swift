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

    public var videoHeight: CGFloat {
        switch self {
        case .compact: return 44
        case .medium: return 64
        case .tall: return 96
        }
    }

    public var audioHeight: CGFloat {
        switch self {
        case .compact: return 38
        case .medium: return 54
        case .tall: return 82
        }
    }
}

public enum TimelineLayout {
    public static let rulerHeight: CGFloat = 34
    public static let trackSpacing: CGFloat = 4
    public static let vaDividerHeight: CGFloat = 10
    public static let leftPadding: CGFloat = 14
    public static let minTrackHeight: CGFloat = 34
    public static let maxTrackHeight: CGFloat = 156

    /// Compute pixel-exact Resolve track rows (`Vn..V1` above divider, `A1..Am` below).
    public static func computeRows(
        snapshot: FfiProjectSnapshot,
        videoHeight: CGFloat,
        audioHeight: CGFloat,
        customHeights: [UInt32: CGFloat]
    ) -> (rows: [TimelineTrackRow], dividerY: CGFloat?, totalContentHeight: CGFloat) {
        var statsMap: [UInt32: (total: Int, synced: Int, unmatched: Int, dur: Double)] = [:]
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

    public static func clampHeight(_ value: CGFloat) -> CGFloat {
        min(maxTrackHeight, max(minTrackHeight, value))
    }

    // Vivid distinct Sync Group (Island) palette so every synchronized take stands out instantly
    private static let syncGroupPalette: [(r: CGFloat, g: CGFloat, b: CGFloat)] = [
        (0.16, 0.72, 0.84), // Vivid Cyan
        (0.20, 0.74, 0.52), // Emerald
        (0.56, 0.44, 0.92), // Electric Violet
        (0.92, 0.44, 0.36), // Coral
        (0.28, 0.56, 0.94), // Cobalt Sky
        (0.86, 0.62, 0.22), // Warm Gold
        (0.82, 0.36, 0.66), // Magenta Rose
        (0.46, 0.76, 0.28), // Fresh Lime
    ]

    private static let preSyncCameraColor: (r: CGFloat, g: CGFloat, b: CGFloat) = (0.30, 0.44, 0.64)
    private static let preSyncAudioColor: (r: CGFloat, g: CGFloat, b: CGFloat) = (0.22, 0.48, 0.44)
    private static let unmatchedColor: (r: CGFloat, g: CGFloat, b: CGFloat) = (0.68, 0.28, 0.24)

    public static func islandRGB(islandId: UInt32) -> (r: CGFloat, g: CGFloat, b: CGFloat) {
        syncGroupPalette[Int(islandId) % syncGroupPalette.count]
    }

    public static func islandNSColor(islandId: UInt32) -> NSColor {
        let c = islandRGB(islandId: islandId)
        return NSColor(calibratedRed: c.r, green: c.g, blue: c.b, alpha: 1.0)
    }

    public static func islandSwiftUIColor(islandId: UInt32) -> Color {
        let c = islandRGB(islandId: islandId)
        return Color(red: c.r, green: c.g, blue: c.b)
    }

    /// Primary bar color for a clip on the Read-Only Color-Coded Timeline Map:
    /// - Synced/Locked clip with an island → vivid Sync Group color
    /// - Unmatched clip → muted coral/red
    /// - Pending pre-sync clip → clean slate blue (Video) or emerald-teal (Audio)
    public static func clipBodyRGB(for clip: FfiClip, kind: FfiTrackKind) -> (r: CGFloat, g: CGFloat, b: CGFloat) {
        if clip.status == .unmatched {
            return unmatchedColor
        }
        if let isl = clip.islandId {
            return islandRGB(islandId: isl)
        }
        return kind == .camera ? preSyncCameraColor : preSyncAudioColor
    }

    public static func clipBodyNSColor(for clip: FfiClip, kind: FfiTrackKind) -> NSColor {
        let c = clipBodyRGB(for: clip, kind: kind)
        return NSColor(calibratedRed: c.r, green: c.g, blue: c.b, alpha: 1.0)
    }

    /// Subtle high-contrast waveform color rendered inside each color-coded Sync Group clip bar.
    public static func clipWaveformSIMD(for clip: FfiClip, kind: FfiTrackKind) -> SIMD4<Float> {
        let c = clipBodyRGB(for: clip, kind: kind)
        let r = Float(min(1.0, c.r * 0.55 + 0.45))
        let g = Float(min(1.0, c.g * 0.55 + 0.45))
        let b = Float(min(1.0, c.b * 0.55 + 0.45))
        let alpha: Float = clip.status == .unmatched ? 0.42 : 0.62
        return SIMD4<Float>(r, g, b, alpha)
    }

    public static func trackBadgeColor(kind: FfiTrackKind) -> Color {
        kind == .camera
            ? Color(red: 0.24, green: 0.56, blue: 0.88)
            : Color(red: 0.18, green: 0.68, blue: 0.54)
    }

    public static func statusStripeNSColor(for clip: FfiClip) -> NSColor {
        if clip.driftWarning != nil { return NSColor(calibratedRed: 0.98, green: 0.60, blue: 0.16, alpha: 1.0) }
        switch clip.status {
        case .synced(let confidence, _):
            switch confidence {
            case .high: return NSColor(calibratedRed: 0.24, green: 0.86, blue: 0.52, alpha: 1.0)
            case .medium: return NSColor(calibratedRed: 0.34, green: 0.68, blue: 0.98, alpha: 1.0)
            case .low: return NSColor(calibratedRed: 0.98, green: 0.80, blue: 0.22, alpha: 1.0)
            }
        case .locked: return NSColor(calibratedRed: 0.72, green: 0.44, blue: 0.98, alpha: 1.0)
        case .unmatched: return NSColor(calibratedRed: 0.96, green: 0.32, blue: 0.30, alpha: 1.0)
        case .pending: return NSColor(calibratedWhite: 0.55, alpha: 1.0)
        }
    }

    public static func formatTimecode(seconds: Double, fps: FfiFrameRate) -> String {
        let safe = max(0.0, seconds)
        let nominalFps: Double
        let nominalInt: Int
        switch fps {
        case .fps23976: nominalFps = 24_000.0 / 1001.0; nominalInt = 24
        case .fps24: nominalFps = 24.0; nominalInt = 24
        case .fps25: nominalFps = 25.0; nominalInt = 25
        case .fps2997: nominalFps = 30_000.0 / 1001.0; nominalInt = 30
        case .fps30: nominalFps = 30.0; nominalInt = 30
        case .fps50: nominalFps = 50.0; nominalInt = 50
        case .fps5994: nominalFps = 60_000.0 / 1001.0; nominalInt = 60
        case .fps60: nominalFps = 60.0; nominalInt = 60
        }
        let totalFrames = Int((safe * nominalFps).rounded())
        let ff = totalFrames % nominalInt
        let totalSeconds = totalFrames / nominalInt
        let ss = totalSeconds % 60
        let mm = (totalSeconds / 60) % 60
        let hh = totalSeconds / 3600
        return String(format: "%02d:%02d:%02d:%02d", hh, mm, ss, ff)
    }

    public static func formatShortDuration(_ seconds: Double) -> String {
        let s = max(0, Int(seconds.rounded()))
        let h = s / 3600
        let m = (s % 3600) / 60
        let r = s % 60
        if h > 0 { return String(format: "%dh %02dm", h, m) }
        if m > 0 { return String(format: "%dm %02ds", m, r) }
        return "\(r)s"
    }
}
