import AppKit
import Foundation
import simd
import SwiftUI

/// User-selectable window appearance preference.
/// Studio Dark is the default for video editors; Match System follows macOS Light/Dark mode
/// for window chrome while keeping the timeline canvas dark for waveform contrast.
public enum AppAppearancePreference: String, CaseIterable, Identifiable, Sendable {
    case studioDark = "studioDark"
    case matchSystem = "matchSystem"

    private static let defaultsKey = "com.resolvesync.appearance"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .studioDark: return "Studio Dark"
        case .matchSystem: return "Match System"
        }
    }

    public var colorScheme: ColorScheme? {
        switch self {
        case .studioDark: return .dark
        case .matchSystem: return nil
        }
    }

    public static func load() -> AppAppearancePreference {
        guard let raw = UserDefaults.standard.string(forKey: defaultsKey),
              let pref = AppAppearancePreference(rawValue: raw)
        else {
            return .studioDark
        }
        return pref
    }

    public func save() {
        UserDefaults.standard.set(rawValue, forKey: Self.defaultsKey)
    }
}

/// Unified native macOS Design System for ResolveSync.
///
/// Centralizes typography, spacing (4pt grid), radii, studio-dark timeline surfaces,
/// Sync Group colors, and unified semantic status colors across SwiftUI and AppKit/Metal.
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
        public static let clip: CGFloat = 6
        public static let badge: CGFloat = 5
        public static let card: CGFloat = 8
        public static let panel: CGFloat = 12
    }

    public enum Typography {
        // SwiftUI semantic styles (respect macOS system font metrics)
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
        // MARK: - Pro Studio Blue-Slate Surfaces (AppKit / Metal)

        @MainActor public static let timelineCanvasNS = NSColor(calibratedRed: 0.071, green: 0.082, blue: 0.106, alpha: 1.0)
        @MainActor public static let timelineCameraLaneNS = NSColor(calibratedRed: 0.086, green: 0.102, blue: 0.133, alpha: 1.0)
        @MainActor public static let timelineAudioLaneNS = NSColor(calibratedRed: 0.075, green: 0.094, blue: 0.125, alpha: 1.0)
        @MainActor public static let timelineRulerNS = NSColor(calibratedRed: 0.098, green: 0.114, blue: 0.149, alpha: 0.98)
        @MainActor public static let timelineHeaderBgNS = NSColor(calibratedRed: 0.082, green: 0.098, blue: 0.129, alpha: 1.0)
        @MainActor public static let timelineHeaderRowNS = NSColor(calibratedRed: 0.090, green: 0.106, blue: 0.141, alpha: 1.0)
        @MainActor public static let timelineDividerBandNS = NSColor(calibratedRed: 0.043, green: 0.051, blue: 0.071, alpha: 1.0)
        @MainActor public static let timelineDividerLineNS = NSColor(calibratedRed: 0.176, green: 0.208, blue: 0.271, alpha: 1.0)
        @MainActor public static let timelineLaneSeparatorNS = NSColor(calibratedRed: 0.137, green: 0.161, blue: 0.212, alpha: 0.85)
        @MainActor public static let timelineRulerBorderNS = NSColor(calibratedRed: 0.161, green: 0.188, blue: 0.243, alpha: 1.0)
        @MainActor public static let timelineRulerTickNS = NSColor(calibratedRed: 0.239, green: 0.275, blue: 0.349, alpha: 1.0)
        @MainActor public static let timelineRulerLabelNS = NSColor(calibratedRed: 0.561, green: 0.612, blue: 0.702, alpha: 1.0)

        public static let timelineCanvasSwiftUI = Color(red: 0.071, green: 0.082, blue: 0.106)
        public static let studioHeaderSurface = Color(red: 0.094, green: 0.110, blue: 0.145)
        public static let syncAccent = Color(red: 0.16, green: 0.52, blue: 0.98)
        public static let exportReadyAccent = Color(red: 0.16, green: 0.72, blue: 0.50)

        // MARK: - Track Badges

        @MainActor public static let cameraBadgeNS = NSColor(calibratedRed: 0.20, green: 0.55, blue: 0.94, alpha: 1.0)
        @MainActor public static let audioBadgeNS = NSColor(calibratedRed: 0.14, green: 0.68, blue: 0.56, alpha: 1.0)

        @MainActor public static func trackBadgeNSColor(kind: FfiTrackKind) -> NSColor {
            kind == .camera ? cameraBadgeNS : audioBadgeNS
        }

        public static func trackBadgeColor(kind: FfiTrackKind) -> Color {
            kind == .camera
                ? Color(red: 0.20, green: 0.55, blue: 0.94)
                : Color(red: 0.14, green: 0.68, blue: 0.56)
        }

        // MARK: - Sync Group (Island) Palette

        private static let syncGroupPalette: [(r: CGFloat, g: CGFloat, b: CGFloat)] = [
            (0.13, 0.76, 0.88), // Vivid Cyan-Teal
            (0.18, 0.78, 0.54), // Studio Emerald
            (0.58, 0.44, 0.96), // Electric Violet
            (0.95, 0.45, 0.38), // Warm Coral
            (0.24, 0.58, 0.98), // Sapphire Sky
            (0.94, 0.68, 0.22), // Amber Gold
            (0.88, 0.38, 0.70), // Orchid Rose
            (0.48, 0.80, 0.30), // Spring Lime
        ]

        private static let preSyncCameraRGB: (r: CGFloat, g: CGFloat, b: CGFloat) = (0.28, 0.46, 0.70)
        private static let preSyncAudioRGB: (r: CGFloat, g: CGFloat, b: CGFloat) = (0.20, 0.52, 0.48)
        private static let unmatchedBodyRGB: (r: CGFloat, g: CGFloat, b: CGFloat) = (0.76, 0.28, 0.26)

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

        /// Primary clip bar color on the Read-Only Color-Coded Timeline Map.
        public static func clipBodyRGB(for clip: FfiClip, kind: FfiTrackKind) -> (r: CGFloat, g: CGFloat, b: CGFloat) {
            if clip.status == .unmatched {
                return unmatchedBodyRGB
            }
            if let isl = clip.islandId {
                return islandRGB(islandId: isl)
            }
            return kind == .camera ? preSyncCameraRGB : preSyncAudioRGB
        }

        public static func clipBodyNSColor(for clip: FfiClip, kind: FfiTrackKind) -> NSColor {
            let c = clipBodyRGB(for: clip, kind: kind)
            return NSColor(calibratedRed: c.r, green: c.g, blue: c.b, alpha: 1.0)
        }

        /// Luminous high-contrast waveform color rendered inside each color-coded Sync Group clip bar.
        public static func clipWaveformSIMD(for clip: FfiClip, kind: FfiTrackKind) -> SIMD4<Float> {
            let c = clipBodyRGB(for: clip, kind: kind)
            let r = Float(min(1.0, c.r * 0.48 + 0.52))
            let g = Float(min(1.0, c.g * 0.48 + 0.52))
            let b = Float(min(1.0, c.b * 0.48 + 0.52))
            let alpha: Float = clip.status == .unmatched ? 0.46 : 0.72
            return SIMD4<Float>(r, g, b, alpha)
        }

        // MARK: - Unified Semantic Status Colors (Timeline Stripe, Inspector, Sync Log)

        private static let syncedHighRGB: (r: CGFloat, g: CGFloat, b: CGFloat) = (0.24, 0.88, 0.54)
        private static let syncedMediumRGB: (r: CGFloat, g: CGFloat, b: CGFloat) = (0.34, 0.68, 0.98)
        private static let syncedLowRGB: (r: CGFloat, g: CGFloat, b: CGFloat) = (0.98, 0.80, 0.24)
        private static let lockedRGB: (r: CGFloat, g: CGFloat, b: CGFloat) = (0.72, 0.44, 0.98)
        private static let warningDriftRGB: (r: CGFloat, g: CGFloat, b: CGFloat) = (0.98, 0.62, 0.18)
        private static let errorOfflineRGB: (r: CGFloat, g: CGFloat, b: CGFloat) = (0.96, 0.34, 0.32)
        private static let pendingRGB: (r: CGFloat, g: CGFloat, b: CGFloat) = (0.55, 0.60, 0.68)

        public static let syncedGreen = Color(red: syncedHighRGB.r, green: syncedHighRGB.g, blue: syncedHighRGB.b)
        public static let warningOrange = Color(red: warningDriftRGB.r, green: warningDriftRGB.g, blue: warningDriftRGB.b)
        public static let errorRed = Color(red: errorOfflineRGB.r, green: errorOfflineRGB.g, blue: errorOfflineRGB.b)

        public static func statusRGB(for clip: FfiClip, isOffline: Bool = false) -> (r: CGFloat, g: CGFloat, b: CGFloat) {
            if isOffline {
                return errorOfflineRGB
            }
            if clip.driftWarning != nil {
                return warningDriftRGB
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
