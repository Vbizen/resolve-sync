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
    case xmeml
    case fcpxml
    case otio
    case aaf
    case allCompatible

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .auto: return "Auto — Match imported format"
        case .xmeml: return "XML — XMEML v5 (.xml)"
        case .fcpxml: return "FCPXML — Final Cut Pro XML (.fcpxml)"
        case .otio: return "OTIO — OpenTimelineIO (.otio)"
        case .aaf: return "AAF — Linked-Media AAF (.aaf)"
        case .allCompatible: return "All Compatible Formats"
        }
    }

    public var compatibilityHint: String {
        switch self {
        case .auto: return "Preserves your original imported timeline format and validated version"
        case .xmeml: return "Premiere Pro, DaVinci Resolve, and compatible XML editors"
        case .fcpxml: return "Final Cut Pro and DaVinci Resolve"
        case .otio: return "DaVinci Resolve and OTIO-compatible editors"
        case .aaf: return "Avid Media Composer, Pro Tools, and DaVinci Resolve"
        case .allCompatible: return "Writes XML, FCPXML, OTIO, and AAF independently"
        }
    }

    public var fileExtension: String {
        switch self {
        case .auto: return "xml"
        case .xmeml: return "xml"
        case .fcpxml: return "fcpxml"
        case .otio: return "otio"
        case .aaf: return "aaf"
        case .allCompatible: return "all"
        }
    }

    public var concreteFormats: [ExportFormat] {
        switch self {
        case .allCompatible: return [.xmeml, .fcpxml, .otio, .aaf]
        case .auto: return [.otio]
        default: return [self]
        }
    }
}

/// Isolated export & cleanup configuration state shared between Settings and the Export sheet.
@MainActor
@Observable
public final class ExportConfiguration {
    private static let fcpxmlVersionDefaultsKey = "com.resolvesync.fcpxmlVersion"
    private static let lastSuccessfulFormatKey = "com.resolvesync.lastSuccessfulExportFormat"
    private static let removeCommonGapsKey = "com.resolvesync.removeCommonGaps"
    private static let cutLoneRecorderAudioKey = "com.resolvesync.cutLoneRecorderAudio"
    private static let unmatchedModeKey = "com.resolvesync.unmatchedExportMode"

    public var format: ExportFormat = .auto
    public var detectedSourceFormat: ExportFormat? = nil
    public var detectedIsFcpxmldBundle: Bool = false
    public var detectedSourceVersion: String? = nil
    public var driftExportMode: FfiDriftExportMode = .off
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

    // Export cleanup preferences (safe non-destructive defaults for v0.9.1; preserve explicit user prefs)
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
            return detectedSourceFormat ?? Self.loadLastSuccessfulFormat() ?? .otio
        }
        return format
    }

    public var activeExtensionLabel: String {
        if format == .allCompatible { return "multi" }
        let target = resolvedSingleFormat
        if format == .auto && target == .fcpxml && detectedIsFcpxmldBundle {
            return "fcpxmld"
        }
        return target.fileExtension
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
        let ext = (format == .auto && overrideFormat == nil && target == .fcpxml && detectedIsFcpxmldBundle)
            ? "fcpxmld"
            : (format == .auto && overrideFormat == .fcpxml && detectedIsFcpxmldBundle ? "fcpxmld" : target.fileExtension)
        return directoryURL.appendingPathComponent("\(stem).\(ext)")
    }

    /// Persist last successful format ONLY after an export actually passes validation and finishes.
    public func recordSuccessfulExport(format exportedFormat: ExportFormat) {
        guard exportedFormat != .auto && exportedFormat != .allCompatible else { return }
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

        format = detectedSourceFormat != nil ? .auto : (Self.loadLastSuccessfulFormat() ?? .otio)

        if let src = sourceURL {
            directoryURL = src.deletingLastPathComponent()
            let stem = src.deletingPathExtension().lastPathComponent
            fileBaseName = stem.hasSuffix("_synced") ? stem : "\(stem)_synced"
        } else {
            let safeName = timelineName.trimmingCharacters(in: .whitespacesAndNewlines)
            fileBaseName = safeName.isEmpty ? "Timeline_synced" : "\(safeName)_synced"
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

    private static func loadLastSuccessfulFormat() -> ExportFormat? {
        guard let raw = UserDefaults.standard.string(forKey: lastSuccessfulFormatKey),
              let fmt = ExportFormat(rawValue: raw),
              fmt != .auto && fmt != .allCompatible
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
