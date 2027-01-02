import Foundation
import Observation

public enum ExportTargetNle: String, CaseIterable, Identifiable, Sendable {
    case resolve
    case premiere
    case fcp
    case avid

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .resolve: return "DaVinci Resolve"
        case .premiere: return "Premiere Pro"
        case .fcp: return "Final Cut Pro"
        case .avid: return "Avid / Pro Tools"
        }
    }

    public var defaultFormat: ExportFormat {
        switch self {
        case .resolve: return .otio
        case .premiere: return .xmeml
        case .fcp: return .fcpxml
        case .avid: return .aaf
        }
    }
}

public enum ExportFormat: String, CaseIterable, Identifiable, Sendable {
    case auto
    case otio
    case xmeml
    case fcpxml
    case aaf

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .auto: return "Auto — Match imported format"
        case .otio: return "OTIO — OpenTimelineIO (.otio)"
        case .xmeml: return "XML — XMEML v5 (.xml)"
        case .fcpxml: return "FCPXML — Final Cut Pro XML (.fcpxml)"
        case .aaf: return "AAF — Linked-Media AAF (.aaf)"
        }
    }

    public var compatibilityHint: String {
        switch self {
        case .auto: return "Preserves your original imported timeline format and validated version"
        case .otio: return "DaVinci Resolve and OTIO-compatible editors"
        case .xmeml: return "Premiere Pro, DaVinci Resolve, and compatible XML editors"
        case .fcpxml: return "Final Cut Pro (Standard Timeline & Native Multicam) and DaVinci Resolve"
        case .aaf: return "Avid Media Composer, Pro Tools, and DaVinci Resolve"
        }
    }

    public var fileExtension: String {
        switch self {
        case .auto: return "otio"
        case .otio: return "otio"
        case .xmeml: return "xml"
        case .fcpxml: return "fcpxml"
        case .aaf: return "aaf"
        }
    }

    public var concreteFormats: [ExportFormat] {
        switch self {
        case .auto: return [.otio]
        default: return [self]
        }
    }
}

/// Unified Clock Drift choice presented in Export Advanced Options.
/// Guarantees drift correction is never applied twice: `fcpxmlTimeMap` sets
/// `driftExportMode = .off` and `applyDriftCorrection = true` (FCPXML only).
public enum ExportDriftChoice: String, CaseIterable, Identifiable, Sendable {
    case off
    case autoSplitAtSilence
    case autoBakeWav
    case fcpxmlTimeMap

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .off: return "Off — Markers Only (Default)"
        case .autoSplitAtSilence: return "Auto-Split Long Audio at Silence"
        case .autoBakeWav: return "Auto-Bake Drift-Free WAVs (_ConformedAudio/)"
        case .fcpxmlTimeMap: return "FCPXML TimeMap Speed Stretch (Non-Destructive)"
        }
    }
}

/// Storage I/O concurrency mode for media probing and decoding (adaptive NAS / SMB throttling).
public enum StorageIOMode: String, CaseIterable, Identifiable, Sendable {
    case auto
    case localSSD
    case externalHDD
    case nasSMB

    private static let defaultsKey = "com.resolvesync.storageIOMode"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .auto: return "Auto (Detect SSD / HDD / NAS)"
        case .localSSD: return "Local NVMe / SSD (Max Speed)"
        case .externalHDD: return "External USB / HDD (Balanced)"
        case .nasSMB: return "Synology NAS / SMB (Low Contention)"
        }
    }

    public static func load() -> StorageIOMode {
        guard let raw = UserDefaults.standard.string(forKey: defaultsKey),
              let mode = StorageIOMode(rawValue: raw)
        else {
            return .auto
        }
        return mode
    }

    public func save() {
        UserDefaults.standard.set(rawValue, forKey: Self.defaultsKey)
    }
}

/// Isolated export & cleanup configuration state shared between Settings and the Export sheet.
@MainActor
@Observable
public final class ExportConfiguration {
    private static let fcpxmlVersionDefaultsKey = "com.resolvesync.fcpxmlVersion"
    private static let fcpxmlTimelineModeKey = "com.resolvesync.fcpxmlTimelineMode"
    private static let lastSuccessfulFormatKey = "com.resolvesync.lastSuccessfulExportFormat"
    private static let removeCommonGapsKey = "com.resolvesync.removeCommonGaps"
    private static let cutLoneRecorderAudioKey = "com.resolvesync.cutLoneRecorderAudio"
    private static let unmatchedModeKey = "com.resolvesync.unmatchedExportMode"

    public var format: ExportFormat = .auto
    public var detectedSourceFormat: ExportFormat? = nil
    public var detectedIsFcpxmldBundle: Bool = false
    public var detectedSourceVersion: String? = nil
    public var driftChoice: ExportDriftChoice = .off
    public var directoryURL: URL = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
        ?? FileManager.default.homeDirectoryForCurrentUser
    public var fileBaseName: String = "Untitled_synced"

    public var fcpxmlVersion: FfiFcpXmlVersion = ExportConfiguration.loadSavedFcpxmlVersion() {
        didSet {
            UserDefaults.standard.set(
                Self.fcpxmlVersionLabel(fcpxmlVersion),
                forKey: Self.fcpxmlVersionDefaultsKey
            )
        }
    }

    public var fcpxmlTimelineMode: FfiFcpXmlTimelineMode = ExportConfiguration.loadSavedFcpxmlTimelineMode() {
        didSet {
            UserDefaults.standard.set(fcpxmlTimelineMode.rawKey, forKey: Self.fcpxmlTimelineModeKey)
        }
    }

    /// Optional explicit primary camera track ID for Native Multicam / Both export (`nil` = Auto earliest camera).
    public var primaryVideoTrackId: UInt32? = nil
    /// Optional explicit master audio track ID for Native Multicam / Both export (`nil` = Auto all external recorders).
    public var masterAudioTrackId: UInt32? = nil

    // Export cleanup preferences (managed in Settings; safe non-destructive defaults for v0.9.1)
    public var unmatchedExportMode: FfiUnmatchedExportMode = ExportConfiguration.loadSavedUnmatchedMode() {
        didSet {
            UserDefaults.standard.set(unmatchedExportMode.rawKey, forKey: Self.unmatchedModeKey)
        }
    }
    public var removeCommonGaps: Bool = ExportConfiguration.loadSavedBool(
        key: ExportConfiguration.removeCommonGapsKey,
        defaultValue: false
    ) {
        didSet {
            UserDefaults.standard.set(removeCommonGaps, forKey: Self.removeCommonGapsKey)
        }
    }
    public var cutLoneRecorderAudio: Bool = ExportConfiguration.loadSavedBool(
        key: ExportConfiguration.cutLoneRecorderAudioKey,
        defaultValue: false
    ) {
        didSet {
            UserDefaults.standard.set(cutLoneRecorderAudio, forKey: Self.cutLoneRecorderAudioKey)
        }
    }

    public init() {}

    public var resolvedSingleFormat: ExportFormat {
        if format == .auto {
            return detectedSourceFormat ?? Self.loadLastSuccessfulFormat() ?? .fcpxml
        }
        return format
    }

    public var activeExtensionLabel: String {
        let target = resolvedSingleFormat
        if format == .auto && target == .fcpxml && detectedIsFcpxmldBundle {
            return "fcpxmld"
        }
        return target.fileExtension
    }

    public var driftExportMode: FfiDriftExportMode {
        switch driftChoice {
        case .off, .fcpxmlTimeMap: return .off
        case .autoSplitAtSilence: return .autoSplitAtSilence
        case .autoBakeWav: return .autoBakeWav
        }
    }

    public var applyFcpxmlTimeMapDrift: Bool {
        resolvedSingleFormat == .fcpxml && driftChoice == .fcpxmlTimeMap
    }

    public var cleanupOptions: FfiExportCleanupOptions {
        FfiExportCleanupOptions(
            unmatchedMode: unmatchedExportMode,
            removeCommonGaps: removeCommonGaps,
            cutLoneRecorderAudio: cutLoneRecorderAudio,
            driftExportMode: driftExportMode
        )
    }

    public func outputURL(fallbackTimelineName: String, overrideFormat: ExportFormat? = nil) -> URL {
        let cleanBase = fileBaseName
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "/", with: "-")
        let stem = cleanBase.isEmpty ? "\(fallbackTimelineName)_synced" : cleanBase
        let target = overrideFormat ?? resolvedSingleFormat
        let ext = (format == .auto && target == .fcpxml && detectedIsFcpxmldBundle)
            ? "fcpxmld"
            : target.fileExtension
        return directoryURL.appendingPathComponent("\(stem).\(ext)")
    }

    /// Persist last successful format ONLY after an export actually passes validation and finishes.
    public func recordSuccessfulExport(format exportedFormat: ExportFormat) {
        guard exportedFormat != .auto else { return }
        UserDefaults.standard.set(exportedFormat.rawValue, forKey: Self.lastSuccessfulFormatKey)
    }

    public func prefill(
        from sourceURL: URL?,
        timelineName: String,
        importedFormat: FfiImportedTimelineFormat? = nil,
        importedFormatVersion: String? = nil
    ) {
        detectedSourceVersion = importedFormatVersion
        detectedIsFcpxmldBundle = false
        primaryVideoTrackId = nil
        masterAudioTrackId = nil

        if let imported = importedFormat {
            switch imported {
            case .xmeml: detectedSourceFormat = .xmeml
            case .fcpxml: detectedSourceFormat = .fcpxml
            case .fcpxmldBundle:
                detectedSourceFormat = .fcpxml
                detectedIsFcpxmldBundle = true
            case .otio: detectedSourceFormat = .otio
            case .aaf: detectedSourceFormat = .aaf
            case .directMedia: detectedSourceFormat = nil
            }
        } else if let ext = sourceURL?.pathExtension.lowercased() {
            switch ext {
            case "xml": detectedSourceFormat = .xmeml
            case "fcpxml": detectedSourceFormat = .fcpxml
            case "fcpxmld":
                detectedSourceFormat = .fcpxml
                detectedIsFcpxmldBundle = true
            case "otio": detectedSourceFormat = .otio
            case "aaf": detectedSourceFormat = .aaf
            default: detectedSourceFormat = nil
            }
        } else {
            detectedSourceFormat = nil
        }

        if let verStr = importedFormatVersion,
           let parsedVer = Self.parseFcpxmlVersion(verStr),
           detectedSourceFormat == .fcpxml
        {
            fcpxmlVersion = parsedVer
        }

        format = detectedSourceFormat != nil ? .auto : (Self.loadLastSuccessfulFormat() ?? .fcpxml)

        if let src = sourceURL, importedFormat != .directMedia {
            directoryURL = src.deletingLastPathComponent()
            let stem = src.deletingPathExtension().lastPathComponent
            fileBaseName = stem.hasSuffix("_synced") ? stem : "\(stem)_synced"
        } else {
            let safeName = timelineName.trimmingCharacters(in: .whitespacesAndNewlines)
            fileBaseName = safeName.isEmpty
                ? "Timeline_synced"
                : (safeName.hasSuffix("_synced") ? safeName : "\(safeName)_synced")
        }
    }

    public nonisolated static func fcpxmlVersionLabel(_ version: FfiFcpXmlVersion) -> String {
        switch version {
        case .v19: return "1.9"
        case .v110: return "1.10"
        case .v111: return "1.11"
        case .v112: return "1.12"
        case .v113: return "1.13"
        case .v114: return "1.14"
        }
    }

    public static func parseFcpxmlVersion(_ raw: String) -> FfiFcpXmlVersion? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines) {
        case "1.9": return .v19
        case "1.10": return .v110
        case "1.11": return .v111
        case "1.12": return .v112
        case "1.13": return .v113
        case "1.14": return .v114
        default: return nil
        }
    }

    public static func loadSavedFcpxmlVersion() -> FfiFcpXmlVersion {
        guard let raw = UserDefaults.standard.string(forKey: fcpxmlVersionDefaultsKey),
              let parsed = parseFcpxmlVersion(raw)
        else {
            return .v110
        }
        return parsed
    }

    private static func loadSavedFcpxmlTimelineMode() -> FfiFcpXmlTimelineMode {
        guard let raw = UserDefaults.standard.string(forKey: fcpxmlTimelineModeKey) else {
            return .stackedTimeline
        }
        switch raw {
        case "nativeMulticam": return .nativeMulticam
        case "bothTimelineAndMulticam": return .bothTimelineAndMulticam
        default: return .stackedTimeline
        }
    }

    private static func loadLastSuccessfulFormat() -> ExportFormat? {
        guard let raw = UserDefaults.standard.string(forKey: lastSuccessfulFormatKey),
              let fmt = ExportFormat(rawValue: raw),
              fmt != .auto
        else {
            return nil
        }
        return fmt
    }

    private static func loadSavedBool(key: String, defaultValue: Bool) -> Bool {
        if UserDefaults.standard.object(forKey: key) != nil {
            return UserDefaults.standard.bool(forKey: key)
        }
        return defaultValue
    }

    private static func loadSavedUnmatchedMode() -> FfiUnmatchedExportMode {
        guard let raw = UserDefaults.standard.string(forKey: unmatchedModeKey) else {
            return .keepOnTrack
        }
        switch raw {
        case "chronologicalInPlace": return .chronologicalInPlace
        case "separateBRollTrack": return .separateBRollTrack
        case "exclude": return .exclude
        default: return .keepOnTrack
        }
    }
}

private extension FfiFcpXmlTimelineMode {
    var rawKey: String {
        switch self {
        case .stackedTimeline: return "stackedTimeline"
        case .nativeMulticam: return "nativeMulticam"
        case .bothTimelineAndMulticam: return "bothTimelineAndMulticam"
        }
    }
}

private extension FfiUnmatchedExportMode {
    var rawKey: String {
        switch self {
        case .keepOnTrack: return "keepOnTrack"
        case .chronologicalInPlace: return "chronologicalInPlace"
        case .separateBRollTrack: return "separateBRollTrack"
        case .exclude: return "exclude"
        }
    }
}
