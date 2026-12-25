import AppKit
import Foundation
import simd
import SwiftUI

/// Single source of truth for DaVinci Resolve-style timeline geometry shared across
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
    public let hasDividerAbove: Bool
}

public enum TrackHeightPreset: String, CaseIterable, Sendable {
    case compact = "Compact"
    case medium = "Medium"
    case tall = "Tall"

    public var videoHeight: CGFloat {
        switch self {
        case .compact: return 46
        case .medium: return 68
        case .tall: return 104
        }
    }

    public var audioHeight: CGFloat {
        switch self {
        case .compact: return 40
        case .medium: return 58
        case .tall: return 88
        }
    }
}

public enum TimelineLayout {
    public static let rulerHeight: CGFloat = 32
    public static let trackSpacing: CGFloat = 4
    public static let vaDividerHeight: CGFloat = 10
    public static let leftPadding: CGFloat = 14
    public static let minTrackHeight: CGFloat = 36
    public static let maxTrackHeight: CGFloat = 164

    /// Compute pixel-exact Resolve track rows (`Vn..V1` above divider, `A1..Am` below).
    public static func computeRows(
        snapshot: FfiProjectSnapshot,
        videoHeight: CGFloat,
        audioHeight: CGFloat,
        customHeights: [UInt32: CGFloat]
    ) -> (rows: [TimelineTrackRow], dividerY: CGFloat?, totalContentHeight: CGFloat) {
        var counts: [UInt32: (total: Int, synced: Int, unmatched: Int)] = [:]
        for clip in snapshot.clips {
            var entry = counts[clip.trackId] ?? (0, 0, 0)
            entry.total += 1
            switch clip.status {
            case .synced, .locked:
                entry.synced += 1
            case .unmatched:
                entry.unmatched += 1
            case .pending:
                break
            }
            counts[clip.trackId] = entry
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
            let stats = counts[track.id] ?? (0, 0, 0)
            rows.append(
                TimelineTrackRow(
                    id: track.id,
                    track: track,
                    badge: "V\(vIdx + 1)",
                    y: y,
                    height: h,
                    colorIndex: vIdx,
                    clipCount: stats.total,
                    syncedCount: stats.synced,
                    unmatchedCount: stats.unmatched,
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
            let stats = counts[track.id] ?? (0, 0, 0)
            rows.append(
                TimelineTrackRow(
                    id: track.id,
                    track: track,
                    badge: "A\(aIdx + 1)",
                    y: y,
                    height: h,
                    colorIndex: aIdx,
                    clipCount: stats.total,
                    syncedCount: stats.synced,
                    unmatchedCount: stats.unmatched,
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

    // DaVinci Resolve-inspired restrained pro track palette
    private static let cameraPalette: [(r: CGFloat, g: CGFloat, b: CGFloat)] = [
        (0.24, 0.45, 0.72), // Resolve Steel Blue
        (0.26, 0.52, 0.56), // Slate Teal
        (0.42, 0.38, 0.68), // Muted Indigo
        (0.56, 0.43, 0.28), // Warm Ochre
        (0.52, 0.34, 0.52), // Dusty Plum
        (0.30, 0.52, 0.42), // Pine
    ]

    private static let audioPalette: [(r: CGFloat, g: CGFloat, b: CGFloat)] = [
        (0.18, 0.52, 0.44), // Resolve Audio Emerald-Teal
        (0.20, 0.48, 0.54), // Deep Cyan
        (0.26, 0.54, 0.38), // Sage Green
        (0.24, 0.44, 0.58), // Maritime Blue
    ]

    public static func trackNSColor(kind: FfiTrackKind, colorIndex: Int) -> NSColor {
        let palette = kind == .camera ? cameraPalette : audioPalette
        let c = palette[abs(colorIndex) % palette.count]
        return NSColor(calibratedRed: c.r, green: c.g, blue: c.b, alpha: 1.0)
    }

    public static func trackSwiftUIColor(kind: FfiTrackKind, colorIndex: Int) -> Color {
        let palette = kind == .camera ? cameraPalette : audioPalette
        let c = palette[abs(colorIndex) % palette.count]
        return Color(red: c.r, green: c.g, blue: c.b)
    }

    public static func trackWaveformSIMD(kind: FfiTrackKind, colorIndex: Int, dimmed: Bool) -> SIMD4<Float> {
        let palette = kind == .camera ? cameraPalette : audioPalette
        let c = palette[abs(colorIndex) % palette.count]
        // Brighter waveform strokes over darker Resolve clip bodies
        let r = Float(min(1.0, c.r * 1.45 + 0.14))
        let g = Float(min(1.0, c.g * 1.45 + 0.14))
        let b = Float(min(1.0, c.b * 1.45 + 0.14))
        return SIMD4<Float>(r, g, b, dimmed ? 0.30 : 0.86)
    }

    public static func statusStripeNSColor(for clip: FfiClip) -> NSColor {
        if clip.locked { return NSColor(calibratedRed: 0.72, green: 0.44, blue: 0.98, alpha: 1.0) }
        if clip.driftWarning != nil { return NSColor(calibratedRed: 0.98, green: 0.60, blue: 0.16, alpha: 1.0) }
        switch clip.status {
        case .synced(let confidence, _):
            switch confidence {
            case .high: return NSColor(calibratedRed: 0.24, green: 0.84, blue: 0.48, alpha: 1.0)
            case .medium: return NSColor(calibratedRed: 0.30, green: 0.64, blue: 0.98, alpha: 1.0)
            case .low: return NSColor(calibratedRed: 0.96, green: 0.82, blue: 0.24, alpha: 1.0)
            }
        case .locked: return NSColor(calibratedRed: 0.72, green: 0.44, blue: 0.98, alpha: 1.0)
        case .unmatched: return NSColor(calibratedRed: 0.95, green: 0.30, blue: 0.30, alpha: 1.0)
        case .pending: return NSColor(calibratedWhite: 0.56, alpha: 1.0)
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
}
