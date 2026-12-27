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
    case otio
    case fcpxml
    case xmeml
    case aaf

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .otio: return "OpenTimelineIO (.otio)"
        case .fcpxml: return "FCPXML (.fcpxml)"
        case .xmeml: return "FCP7 XML (.xml)"
        case .aaf: return "Linked-Media AAF (.aaf)"
        }
    }

    public var fileExtension: String {
        switch self {
        case .otio: return "otio"
        case .fcpxml: return "fcpxml"
        case .xmeml: return "xml"
        case .aaf: return "aaf"
        }
    }
}

/// Isolated export & cleanup configuration state shared between Settings and the Export sheet.
@MainActor
@Observable
public final class ExportConfiguration {
    private static let fcpxmlVersionDefaultsKey = "com.resolvesync.fcpxmlVersion"

    public var targetNle: ExportTargetNle = .resolve
    public var format: ExportFormat = .otio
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

    // Export cleanup preferences (configured in Settings)
    public var unmatchedExportMode: FfiUnmatchedExportMode = .chronologicalInPlace
    public var removeCommonGaps: Bool = true
    public var cutLoneRecorderAudio: Bool = false

    public init() {}

    public var cleanupOptions: FfiExportCleanupOptions {
        FfiExportCleanupOptions(
            unmatchedMode: unmatchedExportMode,
            removeCommonGaps: removeCommonGaps,
            cutLoneRecorderAudio: cutLoneRecorderAudio,
            driftExportMode: driftExportMode
        )
    }

    public func outputURL(fallbackTimelineName: String) -> URL {
        let cleanBase = fileBaseName
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "/", with: "-")
        let stem = cleanBase.isEmpty ? "\(fallbackTimelineName)_synced" : cleanBase
        return directoryURL.appendingPathComponent("\(stem).\(format.fileExtension)")
    }

    public func selectTargetNle(_ target: ExportTargetNle) {
        targetNle = target
        format = target.defaultFormat
        if target == .fcp {
            fcpxmlVersion = .v113
        }
    }

    public func prefill(from sourceURL: URL?, timelineName: String) {
        if let src = sourceURL {
            directoryURL = src.deletingLastPathComponent()
            let stem = src.deletingPathExtension().lastPathComponent
            fileBaseName = stem.hasSuffix("_synced") ? stem : "\(stem)_synced"
            switch src.pathExtension.lowercased() {
            case "otio":
                targetNle = .resolve
                format = .otio
            case "fcpxml", "fcpxmld":
                targetNle = .resolve
                format = .fcpxml
            case "xml":
                targetNle = .premiere
                format = .xmeml
            case "aaf":
                targetNle = .avid
                format = .aaf
            default:
                break
            }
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
        case .v113: return "1.13"
        }
    }

    public static func loadSavedFcpxmlVersion() -> FfiFcpXmlVersion {
        switch UserDefaults.standard.string(forKey: fcpxmlVersionDefaultsKey) {
        case "1.9": return .v19
        case "1.10": return .v110
        case "1.11": return .v111
        case "1.13": return .v113
        default: return .v110
        }
    }
}
