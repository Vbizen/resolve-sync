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
        public static let clip: CGFloat = 4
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
        @MainActor public static let canvasClipTitleLarge = NSFont.systemFont(ofSize: 10.0, weight: .medium)
        @MainActor public static let canvasClipTitleSmall = NSFont.systemFont(ofSize: 9.0, weight: .medium)
        @MainActor public static let trackHeaderSectionFont = NSFont.monospacedSystemFont(ofSize: 9.5, weight: .semibold)
        @MainActor public static let trackHeaderBadgeFont = NSFont.monospacedSystemFont(ofSize: 10.0, weight: .bold)
        @MainActor public static let trackHeaderTitleFont = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        @MainActor public static let trackHeaderMetaFont = NSFont.monospacedDigitSystemFont(ofSize: 10.0, weight: .regular)
    }

    public enum Colors {
        // MARK: - Studio Dark Timeline Surfaces (AppKit / Metal)

        @MainActor public static let timelineCanvasNS = NSColor(calibratedWhite: 0.095, alpha: 1.0)
        @MainActor public static let timelineCameraLaneNS = NSColor(calibratedWhite: 0.125, alpha: 1.0)
        @MainActor public static let timelineAudioLaneNS = NSColor(calibratedRed: 0.105, green: 0.125, blue: 0.136, alpha: 1.0)
        @MainActor public static let timelineRulerNS = NSColor(calibratedWhite: 0.145, alpha: 0.98)
        @MainActor public static let timelineHeaderBgNS = NSColor(calibratedWhite: 0.115, alpha: 1.0)
        @MainActor public static let timelineHeaderRowNS = NSColor(calibratedWhite: 0.125, alpha: 1.0)
        @MainActor public static let timelineDividerBandNS = NSColor(calibratedWhite: 0.06, alpha: 1.0)
        @MainActor public static let timelineDividerLineNS = NSColor(calibratedWhite: 0.25, alpha: 1.0)
        @MainActor public static let timelineLaneSeparatorNS = NSColor(calibratedWhite: 0.17, alpha: 0.85)
        @MainActor public static let timelineRulerBorderNS = NSColor(calibratedWhite: 0.24, alpha: 1.0)
        @MainActor public static let timelineRulerTickNS = NSColor(calibratedWhite: 0.34, alpha: 1.0)
        @MainActor public static let timelineRulerLabelNS = NSColor(calibratedWhite: 0.68, alpha: 1.0)

        public static let timelineCanvasSwiftUI = Color(white: 0.095)

        // MARK: - Track Badges

        @MainActor public static let cameraBadgeNS = NSColor(calibratedRed: 0.24, green: 0.56, blue: 0.88, alpha: 1.0)
        @MainActor public static let audioBadgeNS = NSColor(calibratedRed: 0.18, green: 0.68, blue: 0.54, alpha: 1.0)

        @MainActor public static func trackBadgeNSColor(kind: FfiTrackKind) -> NSColor {
            kind == .camera ? cameraBadgeNS : audioBadgeNS
        }

        public static func trackBadgeColor(kind: FfiTrackKind) -> Color {
            kind == .camera
                ? Color(red: 0.24, green: 0.56, blue: 0.88)
                : Color(red: 0.18, green: 0.68, blue: 0.54)
        }

        // MARK: - Sync Group (Island) Palette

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

        private static let preSyncCameraRGB: (r: CGFloat, g: CGFloat, b: CGFloat) = (0.30, 0.44, 0.64)
        private static let preSyncAudioRGB: (r: CGFloat, g: CGFloat, b: CGFloat) = (0.22, 0.48, 0.44)
        private static let unmatchedBodyRGB: (r: CGFloat, g: CGFloat, b: CGFloat) = (0.68, 0.28, 0.24)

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

        /// Subtle high-contrast waveform color rendered inside each color-coded Sync Group clip bar.
        public static func clipWaveformSIMD(for clip: FfiClip, kind: FfiTrackKind) -> SIMD4<Float> {
            let c = clipBodyRGB(for: clip, kind: kind)
            let r = Float(min(1.0, c.r * 0.55 + 0.45))
            let g = Float(min(1.0, c.g * 0.55 + 0.45))
            let b = Float(min(1.0, c.b * 0.55 + 0.45))
            let alpha: Float = clip.status == .unmatched ? 0.42 : 0.62
            return SIMD4<Float>(r, g, b, alpha)
        }

        // MARK: - Unified Semantic Status Colors (Timeline Stripe, Inspector, Sync Log)

        private static let syncedHighRGB: (r: CGFloat, g: CGFloat, b: CGFloat) = (0.24, 0.86, 0.52)
        private static let syncedMediumRGB: (r: CGFloat, g: CGFloat, b: CGFloat) = (0.34, 0.68, 0.98)
        private static let syncedLowRGB: (r: CGFloat, g: CGFloat, b: CGFloat) = (0.98, 0.80, 0.22)
        private static let lockedRGB: (r: CGFloat, g: CGFloat, b: CGFloat) = (0.72, 0.44, 0.98)
        private static let warningDriftRGB: (r: CGFloat, g: CGFloat, b: CGFloat) = (0.98, 0.60, 0.16)
        private static let errorOfflineRGB: (r: CGFloat, g: CGFloat, b: CGFloat) = (0.96, 0.32, 0.30)
        private static let pendingRGB: (r: CGFloat, g: CGFloat, b: CGFloat) = (0.55, 0.55, 0.55)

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
