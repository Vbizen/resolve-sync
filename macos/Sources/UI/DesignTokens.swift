import AppKit
import Foundation
import simd
import SwiftUI

/// Window appearance preference locked to DaVinci Studio Dark.
public enum AppAppearancePreference: String, CaseIterable, Identifiable, Sendable {
    case studioDark = "studioDark"

    private static let defaultsKey = "com.resolvesync.appearance"

    public var id: String { rawValue }

    public var displayName: String { "Studio Dark" }

    public var colorScheme: ColorScheme? { .dark }

    public static func load() -> AppAppearancePreference { .studioDark }

    public func save() {
        UserDefaults.standard.set(rawValue, forKey: Self.defaultsKey)
    }
}

/// Unified DaVinci Resolve Flat Dark Studio Design System for ResolveSync.
///
/// Uses flat dark charcoal surfaces (`#181818` / `#1F1F1F` / `#242424`), zero glass/blur,
/// 100% opaque solid clip bars (DaVinci steel blue video `#2A4B66`, forest green audio `#1E6340`),
/// crisp 2pt clip corners, maroon-red track badges, and semantic status colors across SwiftUI, AppKit, and Metal.
public enum DesignTokens {
    public enum Space {
        public static let xs: CGFloat = 4
        public static let sm: CGFloat = 8
        public static let md: CGFloat = 12
        public static let lg: CGFloat = 16
        public static let xl: CGFloat = 20
        public static let xxl: CGFloat = 24
    }

    public enum Radius {
        public static let clip: CGFloat = 2
        public static let badge: CGFloat = 3
        public static let card: CGFloat = 4
        public static let panel: CGFloat = 6
    }

    public enum Typography {
        public static let title: Font = .title3.weight(.semibold)
        public static let sheetTitle: Font = .headline
        public static let sectionLabel: Font = .subheadline.weight(.semibold)
        public static let body: Font = .body
        public static let control: Font = .callout
        public static let caption: Font = .caption
        public static let monoMetric: Font = .caption.monospacedDigit()
        public static let monoCode: Font = .caption.monospaced()
        public static let badge: Font = .caption2.weight(.bold).monospaced()

        // AppKit timeline canvas & track header fonts
        @MainActor public static let canvasRulerFont = NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .medium)
        @MainActor public static let canvasIslandFont = NSFont.systemFont(ofSize: 9.0, weight: .semibold)
        @MainActor public static let canvasClipTitleLarge = NSFont.systemFont(ofSize: 10.5, weight: .medium)
        @MainActor public static let canvasClipTitleSmall = NSFont.systemFont(ofSize: 9.5, weight: .medium)
        @MainActor public static let canvasDriftBadgeFont = NSFont.monospacedDigitSystemFont(ofSize: 9.0, weight: .semibold)
        @MainActor public static let trackHeaderSectionFont = NSFont.monospacedSystemFont(ofSize: 9.5, weight: .semibold)
        @MainActor public static let trackHeaderBadgeFont = NSFont.monospacedSystemFont(ofSize: 10.0, weight: .bold)
        @MainActor public static let trackHeaderTitleFont = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        @MainActor public static let trackHeaderMetaFont = NSFont.monospacedDigitSystemFont(ofSize: 10.0, weight: .regular)
    }

    public enum Colors {
        // MARK: - DaVinci Resolve Flat Charcoal Surfaces (AppKit / Metal)

        @MainActor public static let timelineCanvasNS = NSColor(calibratedRed: 0.094, green: 0.094, blue: 0.094, alpha: 1.0)       // #181818
        @MainActor public static let timelineCameraLaneNS = NSColor(calibratedRed: 0.118, green: 0.118, blue: 0.118, alpha: 1.0)    // #1E1E1E
        @MainActor public static let timelineAudioLaneNS = NSColor(calibratedRed: 0.106, green: 0.106, blue: 0.106, alpha: 1.0)     // #1B1B1B
        @MainActor public static let timelineRulerNS = NSColor(calibratedRed: 0.125, green: 0.125, blue: 0.125, alpha: 1.0)         // #202020
        @MainActor public static let timelineHeaderBgNS = NSColor(calibratedRed: 0.137, green: 0.137, blue: 0.137, alpha: 1.0)      // #232323
        @MainActor public static let timelineHeaderRowNS = NSColor(calibratedRed: 0.145, green: 0.145, blue: 0.145, alpha: 1.0)     // #252525
        @MainActor public static let timelineDividerBandNS = NSColor(calibratedRed: 0.071, green: 0.071, blue: 0.071, alpha: 1.0)   // #121212
        @MainActor public static let timelineDividerLineNS = NSColor(calibratedRed: 0.220, green: 0.220, blue: 0.220, alpha: 1.0)   // #383838
        @MainActor public static let timelineLaneSeparatorNS = NSColor(calibratedRed: 0.175, green: 0.175, blue: 0.175, alpha: 1.0) // #2D2D2D
        @MainActor public static let timelineRulerBorderNS = NSColor(calibratedRed: 0.210, green: 0.210, blue: 0.210, alpha: 1.0)   // #363636
        @MainActor public static let timelineRulerTickNS = NSColor(calibratedRed: 0.340, green: 0.340, blue: 0.340, alpha: 1.0)     // #575757
        @MainActor public static let timelineRulerLabelNS = NSColor(calibratedRed: 0.620, green: 0.635, blue: 0.660, alpha: 1.0)

        // MARK: - DaVinci Resolve Flat Charcoal Surfaces (SwiftUI)

        public static let timelineCanvasSwiftUI = Color(red: 0.094, green: 0.094, blue: 0.094)     // #181818
        public static let studioHeaderSurface = Color(red: 0.122, green: 0.122, blue: 0.122)       // #1F1F1F
        public static let studioPanelSurface = Color(red: 0.145, green: 0.145, blue: 0.145)        // #252525
        public static let studioElevatedSurface = Color(red: 0.176, green: 0.176, blue: 0.176)     // #2D2D2D
        public static let studioBorder = Color(red: 0.225, green: 0.225, blue: 0.225)              // #393939
        public static let studioSubtleText = Color(red: 0.620, green: 0.635, blue: 0.660)

        // Dynamic Toolbar Action Accents
        public static let syncAccent = Color(red: 0.176, green: 0.482, blue: 0.941)                // #2D7BF0 Ready Blue
        public static let stopRedAccent = Color(red: 0.851, green: 0.255, blue: 0.247)             // #D9413F Stop Red
        public static let exportReadyAccent = Color(red: 0.118, green: 0.608, blue: 0.388)         // #1E9B63 Export Emerald
        public static let syncedCleanAccent = Color(red: 0.133, green: 0.659, blue: 0.408)         // #22A868 Synced Clean Green
        public static let syncedIssuesAccent = Color(red: 0.851, green: 0.549, blue: 0.149)        // #D98C26 Synced With Issues Amber

        // MARK: - DaVinci Maroon-Red Bordered Track Badges (V1..Vn / A1..Am)

        @MainActor public static let trackBadgeFillNS = NSColor(calibratedRed: 0.176, green: 0.133, blue: 0.145, alpha: 1.0)     // #2D2225
        @MainActor public static let trackBadgeBorderNS = NSColor(calibratedRed: 0.650, green: 0.215, blue: 0.265, alpha: 1.0)   // #A63744
        @MainActor public static let cameraBadgeNS = NSColor(calibratedRed: 0.165, green: 0.294, blue: 0.400, alpha: 1.0)        // #2A4B66
        @MainActor public static let audioBadgeNS = NSColor(calibratedRed: 0.118, green: 0.388, blue: 0.251, alpha: 1.0)         // #1E6340

        @MainActor public static func trackBadgeNSColor(kind: FfiTrackKind) -> NSColor {
            kind == .camera ? cameraBadgeNS : audioBadgeNS
        }

        public static func trackBadgeColor(kind: FfiTrackKind) -> Color {
            kind == .camera
                ? Color(red: 0.165, green: 0.294, blue: 0.400)
                : Color(red: 0.118, green: 0.388, blue: 0.251)
        }

        // MARK: - Sync Group (Island) Top Stripe Palette

        private static let syncGroupPalette: [(r: CGFloat, g: CGFloat, b: CGFloat)] = [
            (0.18, 0.78, 0.88), // Vivid Cyan-Teal
            (0.22, 0.80, 0.52), // Studio Emerald
            (0.62, 0.48, 0.96), // Electric Violet
            (0.95, 0.48, 0.38), // Warm Coral
            (0.28, 0.62, 0.98), // Sapphire Sky
            (0.95, 0.72, 0.24), // Amber Gold
            (0.90, 0.42, 0.72), // Orchid Rose
            (0.52, 0.82, 0.34), // Spring Lime
        ]

        // 100% Opaque Solid DaVinci Clip Bar Colors
        private static let solidVideoClipRGB: (r: CGFloat, g: CGFloat, b: CGFloat) = (0.165, 0.294, 0.400)    // #2A4B66 DaVinci Steel Blue
        private static let solidAudioClipRGB: (r: CGFloat, g: CGFloat, b: CGFloat) = (0.118, 0.388, 0.251)    // #1E6340 DaVinci Forest Green
        private static let solidUnmatchedRGB: (r: CGFloat, g: CGFloat, b: CGFloat) = (0.369, 0.157, 0.157)    // #5E2828 Muted Dark Crimson
        private static let solidVideoSelectedRGB: (r: CGFloat, g: CGFloat, b: CGFloat) = (0.216, 0.373, 0.502) // Brighter steel blue on selection
        private static let solidAudioSelectedRGB: (r: CGFloat, g: CGFloat, b: CGFloat) = (0.157, 0.482, 0.314) // Brighter forest green on selection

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

        /// Solid opaque DaVinci Resolve clip bar fill color (video steel blue / audio forest green / muted crimson unmatched).
        public static func clipBodyRGB(
            for clip: FfiClip,
            kind: FfiTrackKind,
            isSelected: Bool = false
        ) -> (r: CGFloat, g: CGFloat, b: CGFloat) {
            if clip.status == .unmatched {
                return isSelected ? (0.47, 0.20, 0.20) : solidUnmatchedRGB
            }
            if kind == .camera {
                return isSelected ? solidVideoSelectedRGB : solidVideoClipRGB
            }
            return isSelected ? solidAudioSelectedRGB : solidAudioClipRGB
        }

        public static func clipBodyNSColor(
            for clip: FfiClip,
            kind: FfiTrackKind,
            isSelected: Bool = false
        ) -> NSColor {
            let c = clipBodyRGB(for: clip, kind: kind, isSelected: isSelected)
            return NSColor(calibratedRed: c.r, green: c.g, blue: c.b, alpha: 1.0)
        }

        /// Crisp bright silver-grey waveform color rendered inside solid DaVinci clip bars.
        public static func clipWaveformSIMD(for clip: FfiClip, kind: FfiTrackKind) -> SIMD4<Float> {
            if clip.status == .unmatched {
                return SIMD4<Float>(0.85, 0.68, 0.68, 0.50)
            }
            if kind == .camera {
                // Subtle light slate-silver waveform on blue camera bars for visual sync verification
                return SIMD4<Float>(0.72, 0.82, 0.90, 0.52)
            }
            // High-contrast DaVinci silver-green waveform on solid forest-green audio bars
            return SIMD4<Float>(0.74, 0.88, 0.80, 0.82)
        }

        // MARK: - Unified Semantic Status Colors (Timeline Stripe, Inspector, Sync Log)

        private static let syncedHighRGB: (r: CGFloat, g: CGFloat, b: CGFloat) = (0.24, 0.86, 0.54)
        private static let syncedMediumRGB: (r: CGFloat, g: CGFloat, b: CGFloat) = (0.34, 0.68, 0.98)
        private static let syncedLowRGB: (r: CGFloat, g: CGFloat, b: CGFloat) = (0.98, 0.80, 0.24)
        private static let lockedRGB: (r: CGFloat, g: CGFloat, b: CGFloat) = (0.76, 0.52, 0.98)
        private static let warningDriftRGB: (r: CGFloat, g: CGFloat, b: CGFloat) = (0.96, 0.64, 0.20)
        private static let errorOfflineRGB: (r: CGFloat, g: CGFloat, b: CGFloat) = (0.94, 0.34, 0.32)
        private static let pendingRGB: (r: CGFloat, g: CGFloat, b: CGFloat) = (0.52, 0.55, 0.60)

        public static let syncedGreen = Color(red: syncedHighRGB.r, green: syncedHighRGB.g, blue: syncedHighRGB.b)
        public static let warningOrange = Color(red: warningDriftRGB.r, green: warningDriftRGB.g, blue: warningDriftRGB.b)
        public static let errorRed = Color(red: errorOfflineRGB.r, green: errorOfflineRGB.g, blue: errorOfflineRGB.b)
        public static let lockedViolet = Color(red: lockedRGB.r, green: lockedRGB.g, blue: lockedRGB.b)

        public static func statusRGB(for clip: FfiClip, isOffline: Bool = false) -> (r: CGFloat, g: CGFloat, b: CGFloat) {
            if isOffline {
                return errorOfflineRGB
            }
            if clip.driftWarning != nil {
                return warningDriftRGB
            }
            if clip.locked {
                return lockedRGB
            }
            switch clip.status {
            case .synced(let confidence, _):
                switch confidence {
                case .high: return syncedHighRGB
                case .medium: return syncedMediumRGB
                case .low: return syncedLowRGB
                }
            case .locked:
                return lockedRGB
            case .unmatched:
                return errorOfflineRGB
            case .pending:
                return pendingRGB
            }
        }

        public static func statusNSColor(for clip: FfiClip, isOffline: Bool = false) -> NSColor {
            let c = statusRGB(for: clip, isOffline: isOffline)
            return NSColor(calibratedRed: c.r, green: c.g, blue: c.b, alpha: 1.0)
        }

        public static func statusColor(for clip: FfiClip, isOffline: Bool = false) -> Color {
            let c = statusRGB(for: clip, isOffline: isOffline)
            return Color(red: c.r, green: c.g, blue: c.b)
        }
    }
}
