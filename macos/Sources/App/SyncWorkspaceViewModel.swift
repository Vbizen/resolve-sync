import AppKit
import Foundation
import Observation
import SwiftUI

private final class ProgressForwarder: ForeignProgressListener, @unchecked Sendable {
    private let handler: @Sendable (FfiSyncProgress) -> Void
    private let lock = NSLock()
    private var lastPhase: FfiSyncPhase?
    private var lastEmitUptime: TimeInterval = 0

    init(handler: @escaping @Sendable (FfiSyncProgress) -> Void) {
        self.handler = handler
    }

    func onProgress(progress: FfiSyncProgress) {
        let now = ProcessInfo.processInfo.systemUptime
        let shouldEmit: Bool
        lock.lock()
        let phaseChanged = lastPhase != progress.phase
        let isTerminal = progress.completed >= progress.total
        if phaseChanged || isTerminal || (now - lastEmitUptime) >= 0.05 {
            lastPhase = progress.phase
            lastEmitUptime = now
            shouldEmit = true
        } else {
            shouldEmit = false
        }
        lock.unlock()

        if shouldEmit {
            handler(progress)
        }
    }
}

private final class WeakViewModelBox: @unchecked Sendable {
    weak var value: SyncWorkspaceViewModel?
    init(_ value: SyncWorkspaceViewModel) {
        self.value = value
    }
}

/// Serializable desktop UI state saved inside `.syncproj` files so reopening restores
/// track heights and zoom level cleanly. Legacy fields remain optional for backwards compatibility.
private struct WorkspaceUIState: Codable {
    var videoTrackHeight: Double = 64.0
    var audioTrackHeight: Double = 54.0
    var customTrackHeights: [String: Double] = [:]
    var pixelsPerSecond: Double = 14.0
}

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

/// Main view model for ResolveSync v0.7.0 (Pure Roundtrip Edition):
/// Strictly 4-format timeline roundtrip (`.otio`, `.fcpxml`/`.fcpxmld`, `.xml`, `.aaf`),
/// instant `< 100 ms` timeline open, 5-layer pure-audio sync engine, read-only color-coded
/// Metal timeline map, zero-Compound-Clip drift fixes, `.syncproj` save/open, and Resolve Studio bridge.
@MainActor
@Observable
public final class SyncWorkspaceViewModel {
    private static let recentProjectsDefaultsKey = "com.resolvesync.recentProjects"
    private static let fcpxmlVersionDefaultsKey = "com.resolvesync.fcpxmlVersion"

    public static let supportedTimelineExtensions: Set<String> = [
        "otio", "fcpxml", "fcpxmld", "xml", "aaf", "syncproj"
    ]

    public private(set) var snapshot: FfiProjectSnapshot
    public private(set) var mipmaps: [UInt32: FfiWaveformMipmaps] = [:]
    public private(set) var isSyncing: Bool = false
    public private(set) var isImporting: Bool = false
    public private(set) var progressText: String = "Ready"
    public private(set) var progressFraction: Double = 0.0
    public private(set) var syncElapsedSeconds: Double = 0.0
    public private(set) var lastMetrics: FfiSyncMetrics?
    public private(set) var statusBanner: String?
    public private(set) var resolveStatusText: String = "Resolve: Checking..."

    // Document, Source Timeline & Offline Media State
    public private(set) var currentProjectURL: URL? = nil
    public private(set) var sourceTimelineURL: URL? = nil
    public private(set) var hasUnsavedChanges: Bool = false
    public private(set) var recentProjectURLs: [URL] = []
    public private(set) var offlineClipIds: Set<UInt32> = []
    private var preSyncClipOffsets: [UInt32: Double]? = nil

    // Read-Only Timeline Map Layout & Navigation
    public var videoTrackHeight: CGFloat = TrackHeightPreset.medium.videoHeight
    public var audioTrackHeight: CGFloat = TrackHeightPreset.medium.audioHeight
    public var customTrackHeights: [UInt32: CGFloat] = [:]
    public var timelineVerticalScrollY: CGFloat = 0.0
    public var externalVerticalScrollY: CGFloat? = nil
    public var timelineViewportWidth: CGFloat = 960.0
    public var pixelsPerSecond: CGFloat = 14.0
    public var selectedClipId: UInt32? = nil
    public var scrollToRequest: (id: UUID, seconds: Double)?

    // UI Popovers & Sheets
    public var showInspector: Bool = false
    public var showSettingsPopover: Bool = false
    public var showExportSheet: Bool = false
    public var showSyncLogPopover: Bool = false

    // Sync Settings (Single Compact Settings Popover)
    public var syncMode: FfiSyncMode = .normal {
        didSet { session.setSyncMode(mode: syncMode) }
    }
    public var timecodeSyncPolicy: FfiTimecodeSyncPolicy = .auto {
        didSet { session.setTimecodeSyncPolicy(policy: timecodeSyncPolicy) }
    }
    public var clipOrderPolicy: FfiClipOrderPolicy = .auto {
        didSet { session.setClipOrderPolicy(policy: clipOrderPolicy) }
    }
    public var unmatchedExportMode: FfiUnmatchedExportMode = .chronologicalInPlace
    public var removeCommonGaps: Bool = true
    public var cutLoneRecorderAudio: Bool = false

    // Export Sheet State (Output Location + Format + Zero-Compound-Clip Drift Fix)
    public var exportTargetNle: ExportTargetNle = .resolve
    public var exportFormat: ExportFormat = .otio
    public var driftExportMode: FfiDriftExportMode = .off
    public var exportDirectoryURL: URL = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
        ?? FileManager.default.homeDirectoryForCurrentUser
    public var exportFileBaseName: String = "Untitled_synced"
    public var fcpxmlVersion: FfiFcpXmlVersion = SyncWorkspaceViewModel.loadSavedFcpxmlVersion() {
        didSet {
            UserDefaults.standard.set(Self.fcpxmlVersionLabel(fcpxmlVersion), forKey: Self.fcpxmlVersionDefaultsKey)
        }
    }

    private var session: SyncSession
    private let decoder = AVFoundationMediaDecoder()
    private let resolveBridge = ResolveBridgeService()
    private let aafService = AafExportService()
    private let cacheDirectory: String
    private var syncTimer: Timer?
    private var syncStartDate: Date?
    private var activeSyncPhaseLabel: String = "Starting sync..."
    private var activeSyncCompleted: UInt32 = 0
    private var activeSyncTotal: UInt32 = 0

    // MARK: - Computed Properties

    public var hasCompletedSync: Bool {
        if !snapshot.islands.isEmpty { return true }
        return snapshot.clips.contains { clip in
            switch clip.status {
            case .synced, .locked, .unmatched: return true
            case .pending: return false
            }
        }
    }

    public var windowTitle: String {
        let base = currentProjectURL?.deletingPathExtension().lastPathComponent
            ?? sourceTimelineURL?.deletingPathExtension().lastPathComponent
            ?? snapshot.name
        return hasUnsavedChanges ? "\(base) — Edited" : base
    }

    public var exportOutputURL: URL {
        let cleanBase = exportFileBaseName
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "/", with: "-")
        let stem = cleanBase.isEmpty ? "\(snapshot.name)_synced" : cleanBase
        return exportDirectoryURL.appendingPathComponent("\(stem).\(exportFormat.fileExtension)")
    }

    public var currentExportCleanupOptions: FfiExportCleanupOptions {
        FfiExportCleanupOptions(
            unmatchedMode: unmatchedExportMode,
            removeCommonGaps: removeCommonGaps,
            cutLoneRecorderAudio: cutLoneRecorderAudio,
            driftExportMode: driftExportMode
        )
    }

    public var timelineLayoutResult: (rows: [TimelineTrackRow], dividerY: CGFloat?, totalContentHeight: CGFloat) {
        TimelineLayout.computeRows(
            snapshot: snapshot,
            videoHeight: videoTrackHeight,
            audioHeight: audioTrackHeight,
            customHeights: customTrackHeights
        )
    }

    public var allCameraScratchMutedOnExport: Bool {
        let cams = snapshot.tracks.filter { $0.kind == .camera }
        return !cams.isEmpty && cams.allSatisfy(\.muteScratchAudioOnExport)
    }

    public var syncedClipsCount: Int {
        snapshot.clips.filter { clip in
            switch clip.status {
            case .synced, .locked: return true
            case .pending, .unmatched: return false
            }
        }.count
    }

    public var unmatchedClips: [FfiClip] {
        snapshot.clips.filter { $0.status == .unmatched }
    }

    public var driftedClips: [FfiClip] {
        snapshot.clips.filter { $0.driftWarning != nil }
    }

    public var vfrClips: [FfiClip] {
        snapshot.clips.filter { $0.media.isVfr }
    }

    public var lowConfidenceClips: [FfiClip] {
        snapshot.clips.filter { clip in
            if case .synced(let conf, _) = clip.status {
                return conf == .low
            }
            return false
        }
    }

    public var issueCount: Int {
        var ids = Set<UInt32>()
        for c in unmatchedClips { ids.insert(c.id) }
        for c in driftedClips { ids.insert(c.id) }
        for c in vfrClips { ids.insert(c.id) }
        for c in lowConfidenceClips { ids.insert(c.id) }
        for id in offlineClipIds { ids.insert(id) }
        return ids.count
    }

    public var selectedClip: FfiClip? {
        guard let cid = selectedClipId else { return nil }
        return snapshot.clips.first(where: { $0.id == cid })
    }

    public var totalMediaBytes: UInt64 {
        var seen = Set<String>()
        var total: UInt64 = 0
        for clip in snapshot.clips {
            if seen.insert(clip.media.path).inserted {
                if clip.media.fileSize > 0 {
                    total += clip.media.fileSize
                } else if let attrs = try? FileManager.default.attributesOfItem(atPath: clip.media.path),
                          let sz = attrs[.size] as? UInt64
                {
                    total += sz
                }
            }
        }
        return total
    }

    public var formattedTotalMediaSize: String {
        let bytes = totalMediaBytes
        guard bytes > 0 else { return "—" }
        return ByteCountFormatter.string(fromByteCount: Int64(min(bytes, UInt64(Int64.max))), countStyle: .file)
    }

    public var hasAmwaAafSdk: Bool {
        session.hasAmwaAafSdk()
    }

    public var timelineDurationSeconds: Double {
        let maxEnd = snapshot.clips
            .map { $0.timelineOffsetSeconds + $0.activeDurationSeconds }
            .max() ?? 60.0
        return max(10.0, maxEnd)
    }

    /// Dynamic minimum zoom so even 6–12 hour multicam shoots fit cleanly inside the viewport.
    public var minPixelsPerSecond: CGFloat {
        let usable = max(200.0, timelineViewportWidth - TimelineLayout.leftPadding - 44.0)
        let fitPps = usable / CGFloat(timelineDurationSeconds)
        return max(0.002, min(0.25, fitPps * 0.65))
    }

    public var maxPixelsPerSecond: CGFloat { 260.0 }

    /// Logarithmic 0...1 zoom position for a smooth, uniform timeline zoom slider.
    public var normalizedZoom: Double {
        get {
            let lo = log(Double(minPixelsPerSecond))
            let hi = log(Double(maxPixelsPerSecond))
            guard hi > lo else { return 0.5 }
            let cur = log(Double(max(minPixelsPerSecond, min(maxPixelsPerSecond, pixelsPerSecond))))
            return max(0.0, min(1.0, (cur - lo) / (hi - lo)))
        }
        set {
            let lo = log(Double(minPixelsPerSecond))
            let hi = log(Double(maxPixelsPerSecond))
            let clamped = max(0.0, min(1.0, newValue))
            pixelsPerSecond = CGFloat(exp(lo + clamped * (hi - lo)))
        }
    }

    public static func fpsLabel(_ fps: FfiFrameRate) -> String {
        switch fps {
        case .fps23976: return "23.976"
        case .fps24: return "24"
        case .fps25: return "25"
        case .fps2997: return "29.97"
        case .fps30: return "30"
        case .fps50: return "50"
        case .fps5994: return "59.94"
        case .fps60: return "60"
        }
    }

    public static func fcpxmlVersionLabel(_ version: FfiFcpXmlVersion) -> String {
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

    // MARK: - Init

    public init() {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
        let appCache = caches.appendingPathComponent("com.resolvesync.app/cache", isDirectory: true)
        self.cacheDirectory = appCache.path

        let initialSession = try! SyncSession(name: "Untitled Timeline", fps: .fps23976, cacheDir: appCache.path)
        self.session = initialSession
        self.snapshot = initialSession.snapshot()
        self.recentProjectURLs = Self.loadRecentProjects()
    }

    // MARK: - Export Target & Output Path Helpers

    public func selectExportTargetNle(_ target: ExportTargetNle) {
        exportTargetNle = target
        exportFormat = target.defaultFormat
        if target == .fcp {
            fcpxmlVersion = .v113
        }
    }

    private func prefillExportDestination(from sourceURL: URL?) {
        if let src = sourceURL {
            exportDirectoryURL = src.deletingLastPathComponent()
            let stem = src.deletingPathExtension().lastPathComponent
            exportFileBaseName = stem.hasSuffix("_synced") ? stem : "\(stem)_synced"
            // Match input format nicely as default unless user explicitly switched later
            switch src.pathExtension.lowercased() {
            case "otio":
                exportTargetNle = .resolve
                exportFormat = .otio
            case "fcpxml", "fcpxmld":
                exportTargetNle = .resolve
                exportFormat = .fcpxml
            case "xml":
                exportTargetNle = .premiere
                exportFormat = .xmeml
            case "aaf":
                exportTargetNle = .avid
                exportFormat = .aaf
            default:
                break
            }
        } else {
            let safeName = snapshot.name.trimmingCharacters(in: .whitespacesAndNewlines)
            exportFileBaseName = safeName.isEmpty ? "Timeline_synced" : "\(safeName)_synced"
        }
    }

    // MARK: - Read-Only Navigation, Selection & Track Height

    public func applyHeightPreset(_ preset: TrackHeightPreset) {
        videoTrackHeight = preset.videoHeight
        audioTrackHeight = preset.audioHeight
        customTrackHeights.removeAll()
    }

    public func setCustomTrackHeight(_ trackId: UInt32, height: CGFloat) {
        customTrackHeights[trackId] = TimelineLayout.clampHeight(height)
    }

    public func selectClip(_ clipId: UInt32?, openInspector: Bool = false) {
        selectedClipId = clipId
        if openInspector && clipId != nil {
            showInspector = true
        }
    }

    public func jumpToClip(_ clip: FfiClip, openInspector: Bool = false) {
        selectedClipId = clip.id
        scrollToRequest = (id: UUID(), seconds: max(0.0, clip.timelineOffsetSeconds))
        if openInspector {
            showInspector = true
        }
    }

    public func revealClipInFinder(_ clip: FfiClip) {
        let url = URL(fileURLWithPath: clip.media.path)
        if FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            statusBanner = "File offline: \(url.lastPathComponent) — use File → Relink Media Folder."
        }
    }

    public func toggleAllCameraScratchMuteOnExport() {
        let next = !allCameraScratchMutedOnExport
        session.setAllCameraTracksMuteScratch(muted: next)
        snapshot = session.snapshot()
        hasUnsavedChanges = true
    }

    public func toggleScratchAudioMuteOnExport(trackId: UInt32) {
        guard let track = snapshot.tracks.first(where: { $0.id == trackId }) else { return }
        try? session.setTrackMuteScratch(trackId: trackId, muted: !track.muteScratchAudioOnExport)
        snapshot = session.snapshot()
        hasUnsavedChanges = true
    }

    public func zoomToFitTimeline() {
        let usableWidth = max(200.0, timelineViewportWidth - TimelineLayout.leftPadding - 44.0)
        let targetPps = usableWidth / CGFloat(timelineDurationSeconds)
        pixelsPerSecond = max(minPixelsPerSecond, min(maxPixelsPerSecond, targetPps))
        scrollToRequest = (id: UUID(), seconds: 0.0)
    }

    public func zoomIn() {
        pixelsPerSecond = min(maxPixelsPerSecond, pixelsPerSecond * 1.35)
    }

    public func zoomOut() {
        pixelsPerSecond = max(minPixelsPerSecond, pixelsPerSecond / 1.35)
    }

    public func setZoom(_ nextPps: CGFloat) {
        pixelsPerSecond = max(minPixelsPerSecond, min(maxPixelsPerSecond, nextPps))
    }

    // MARK: - Reset Sync & Close Project

    public func resetSync() {
        guard !isSyncing, !snapshot.clips.isEmpty else { return }
        session.resetSync()
        if let originalOffsets = preSyncClipOffsets {
            for (cid, offset) in originalOffsets {
                try? session.setClipOffset(clipId: cid, offsetSeconds: max(0.0, offset))
            }
        }
        snapshot = session.snapshot()
        lastMetrics = nil
        selectedClipId = nil
        zoomToFitTimeline()
        progressText = "Ready"
        progressFraction = 0.0
        statusBanner = "Sync reset — ready to synchronize again."
        hasUnsavedChanges = true
    }

    public func resetToEmptyProject() {
        if isSyncing {
            session.cancelSync()
        }
        isImporting = false
        isSyncing = false
        stopSyncTimer()
        let fresh = try! SyncSession(name: "Untitled Timeline", fps: .fps23976, cacheDir: cacheDirectory)
        replaceSession(fresh, projectURL: nil, sourceURL: nil)
        preSyncClipOffsets = nil
        lastMetrics = nil
        progressText = "Ready"
        progressFraction = 0.0
        statusBanner = nil
        pixelsPerSecond = 14.0
    }

    public func confirmDiscardUnsavedChangesIfNeeded(onSaveRequest: () -> Bool) -> Bool {
        guard hasUnsavedChanges && !snapshot.clips.isEmpty else {
            return true
        }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Save project \"\(snapshot.name)\" before closing?"
        alert.informativeText = "Your synced timeline state will be cleared if you don't save a .syncproj file."
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Don't Save")
        alert.addButton(withTitle: "Cancel")

        switch alert.runModal() {
        case .alertFirstButtonReturn:
            return onSaveRequest()
        case .alertSecondButtonReturn:
            return true
        default:
            return false
        }
    }

    // MARK: - Instant 4-Format Timeline Import (.otio, .fcpxml/.fcpxmld, .xml, .aaf, .syncproj)

    public func handleOpenedURL(_ url: URL) {
        importTimelineURLs([url])
    }

    public func importTimelineURLs(_ urls: [URL]) {
        guard let url = urls.first(where: {
            Self.supportedTimelineExtensions.contains($0.pathExtension.lowercased())
        }) else {
            statusBanner = "Drop or import a timeline file (.otio, .fcpxml, .fcpxmld, .xml, .aaf, or .syncproj)."
            return
        }

        let ext = url.pathExtension.lowercased()
        if ext == "syncproj" {
            do {
                try openProject(from: url)
            } catch {
                statusBanner = "Failed to open \(url.lastPathComponent): \(error.localizedDescription)"
            }
            return
        }

        importTimeline(from: url)
    }

    /// Instant (< 100 ms) timeline import for `.otio`, `.fcpxml`, `.fcpxmld`, `.xml`, and `.aaf`.
    /// Never blocks on full disk probing — original XML/OTIO/AAF timecodes & layout appear immediately,
    /// while media hashing and audio decoding happen lazily during `Synchronize`.
    public func importTimeline(from url: URL) {
        if isSyncing {
            session.cancelSync()
        }
        isImporting = true
        let fileName = url.lastPathComponent
        let ext = url.pathExtension.lowercased()
        progressText = "Opening \(fileName)..."
        statusBanner = nil

        let cacheDir = cacheDirectory
        let aafSvc = aafService
        let vmRef = WeakViewModelBox(self)

        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let imported: SyncSession
                if ext == "aaf" {
                    let planJson = try aafSvc.importAafPlanJson(from: url)
                    imported = try SyncSession.importAafJson(aafPlanJson: planJson, cacheDir: cacheDir)
                } else {
                    imported = try SyncSession.importTimeline(timelinePath: url.path, cacheDir: cacheDir)
                }
                let finalSnap = imported.snapshot()

                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let vm = vmRef.value else { return }
                        vm.replaceSession(imported, projectURL: nil, sourceURL: url)
                        vm.isImporting = false
                        vm.progressText = "Ready"
                        vm.hasUnsavedChanges = true
                        let offlineCount = vm.offlineClipIds.count
                        if offlineCount > 0 {
                            vm.statusBanner = "Opened '\(finalSnap.name)' (\(finalSnap.tracks.count) tracks, \(finalSnap.clips.count) clips, \(offlineCount) offline) — use File → Relink Media Folder if drives moved."
                        } else {
                            vm.statusBanner = "Opened '\(finalSnap.name)' (\(finalSnap.tracks.count) tracks, \(finalSnap.clips.count) clips) — click Synchronize."
                        }
                    }
                }
            } catch {
                let message = error.localizedDescription
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let vm = vmRef.value else { return }
                        vm.isImporting = false
                        vm.progressText = "Ready"
                        vm.statusBanner = "Failed to import \(fileName): \(message)"
                    }
                }
            }
        }
    }

    // MARK: - Sync Execution

    private func startSyncTimer() {
        syncTimer?.invalidate()
        syncStartDate = Date()
        syncElapsedSeconds = 0.0
        let vmRef = WeakViewModelBox(self)
        let timer = Timer(timeInterval: 0.25, repeats: true) { _ in
            MainActor.assumeIsolated {
                guard let vm = vmRef.value, vm.isSyncing, let start = vm.syncStartDate else { return }
                vm.syncElapsedSeconds = Date().timeIntervalSince(start)
                vm.updateLiveSyncProgressText()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        syncTimer = timer
    }

    private func stopSyncTimer() {
        syncTimer?.invalidate()
        syncTimer = nil
        syncStartDate = nil
    }

    private func updateLiveSyncProgressText() {
        let elapsedStr = String(format: "%.1fs", syncElapsedSeconds)
        if activeSyncTotal > 0 {
            progressText = "\(activeSyncPhaseLabel) (\(activeSyncCompleted)/\(activeSyncTotal)) • \(elapsedStr)"
        } else {
            progressText = "\(activeSyncPhaseLabel) • \(elapsedStr)"
        }
    }

    private static func formatDurationMs(_ ms: UInt64) -> String {
        if ms < 1000 { return "\(ms) ms" }
        return String(format: "%.2fs", Double(ms) / 1000.0)
    }

    public func runSync() {
        guard !isSyncing, !snapshot.clips.isEmpty else { return }
        if !hasCompletedSync {
            preSyncClipOffsets = Dictionary(
                uniqueKeysWithValues: snapshot.clips.map { ($0.id, $0.timelineOffsetSeconds) }
            )
        }
        isSyncing = true
        activeSyncPhaseLabel = "Decoding & fingerprinting"
        activeSyncCompleted = 0
        activeSyncTotal = UInt32(snapshot.clips.count)
        progressFraction = 0.0
        startSyncTimer()
        updateLiveSyncProgressText()

        let activeSession = session
        let activeMode = syncMode
        activeSession.setSyncMode(mode: activeMode)
        activeSession.setTimecodeSyncPolicy(policy: timecodeSyncPolicy)
        activeSession.setClipOrderPolicy(policy: clipOrderPolicy)
        let activeDecoder = decoder
        let vmRef = WeakViewModelBox(self)
        let listener = ProgressForwarder { prog in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let vm = vmRef.value, vm.isSyncing else { return }
                    let label: String
                    switch prog.phase {
                    case .ingesting: label = "Decoding & Fingerprinting"
                    case .indexing: label = "Matching Acoustic Landmarks"
                    case .fineAligning: label = activeMode == .deepBadAudio ? "Aligning (Bad Audio Mode)" : "Fine-Aligning (GCC-PHAT)"
                    case .rescuing: label = "4-Band Reverb & Onset Rescue"
                    case .solving: label = "Solving Global Timeline"
                    case .complete: label = "Complete"
                    }
                    vm.activeSyncPhaseLabel = label
                    vm.activeSyncCompleted = prog.completed
                    vm.activeSyncTotal = prog.total
                    vm.progressFraction = prog.total > 0 ? Double(prog.completed) / Double(prog.total) : 0
                    vm.updateLiveSyncProgressText()
                }
            }
        }

        // Dedicated GCD OS thread (never Swift cooperative pool) so Rayon + AVFoundation never deadlock.
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let metrics = try activeSession.runSync(decoder: activeDecoder, progress: listener)
                let newSnapshot = activeSession.snapshot()
                var loadedMipmaps: [UInt32: FfiWaveformMipmaps] = [:]
                for clip in newSnapshot.clips {
                    if let mm = try? activeSession.loadWaveformMipmaps(clipId: clip.id) {
                        loadedMipmaps[clip.id] = mm
                    }
                }
                let finalMipmaps = loadedMipmaps

                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let vm = vmRef.value else { return }
                        vm.stopSyncTimer()
                        vm.snapshot = newSnapshot
                        vm.mipmaps = finalMipmaps
                        vm.lastMetrics = metrics
                        vm.isSyncing = false
                        vm.progressFraction = 1.0
                        vm.recomputeOfflineClips()
                        vm.zoomToFitTimeline()
                        vm.hasUnsavedChanges = true

                        let totalStr = Self.formatDurationMs(metrics.totalMs)
                        let cacheNote = metrics.cacheHits > 0 ? " • \(metrics.cacheHits) cached" : ""
                        vm.progressText = "Synced \(metrics.syncedClips)/\(newSnapshot.clips.count) clips across \(metrics.islandsFound) group(s) in \(totalStr)\(cacheNote)"

                        if metrics.driftWarnings > 0 {
                            vm.statusBanner = "⚠️ \(metrics.driftWarnings) clip(s) flagged with clock drift — see Issues log or choose Drift Fix on Export."
                        } else if metrics.unmatchedClips > 0 {
                            vm.statusBanner = "\(metrics.unmatchedClips) unmatched clip(s) — open Issues log to inspect reasons."
                        } else if !vm.lowConfidenceClips.isEmpty {
                            vm.statusBanner = "Spot-check \(vm.lowConfidenceClips.count) clip(s) rescued via 4-Band Reverb Rescue."
                        } else {
                            vm.statusBanner = "All \(metrics.syncedClips) clips locked cleanly — click Export."
                        }
                    }
                }
            } catch {
                let message = error.localizedDescription
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let vm = vmRef.value else { return }
                        vm.stopSyncTimer()
                        vm.isSyncing = false
                        vm.progressText = "Sync stopped: \(message)"
                    }
                }
            }
        }
    }

    public func cancelSync() {
        session.cancelSync()
    }

    // MARK: - Resolve Studio Bridge & 4-Format Exports

    public func refreshResolveStatus() {
        Task {
            do {
                let res = try await resolveBridge.detect()
                if res.ok {
                    let ver = res.version ?? "Studio"
                    let proj = res.projectName ?? "Active Project"
                    resolveStatusText = "Resolve \(ver) • \(proj)"
                } else {
                    resolveStatusText = "Resolve Studio not connected"
                }
            } catch {
                resolveStatusText = "Resolve Studio not connected"
            }
        }
    }

    public func pullFromResolveStudio() {
        Task {
            do {
                let tmp = FileManager.default.temporaryDirectory
                    .appendingPathComponent("resolve_pull_\(UUID().uuidString).fcpxml")
                let res = try await resolveBridge.pullTimeline(to: tmp)
                guard res.ok, let fcpxmlPath = res.fcpxmlPath else {
                    statusBanner = res.error ?? "Failed to pull timeline from Resolve Studio."
                    return
                }
                let imported = try SyncSession.importTimeline(timelinePath: fcpxmlPath, cacheDir: cacheDirectory)
                replaceSession(imported, projectURL: nil, sourceURL: nil)
                hasUnsavedChanges = true
                statusBanner = "Pulled '\(res.timelineName ?? "Timeline")' from Resolve Studio (\(snapshot.clips.count) clips)."
            } catch {
                statusBanner = "Resolve pull failed: \(error.localizedDescription)"
            }
        }
    }

    public func pushToResolveStudio() {
        Task {
            do {
                let tmp = FileManager.default.temporaryDirectory
                    .appendingPathComponent("resolve_push_\(UUID().uuidString).fcpxml")
                try exportFcpxml(to: tmp)
                let name = "\(snapshot.name) (Synced)"
                let res = try await resolveBridge.pushTimeline(fcpxmlURL: tmp, timelineName: name)
                if res.ok {
                    statusBanner = "Pushed '\(res.timelineName ?? name)' to Resolve Studio (\(res.videoTracks ?? 0)V / \(res.audioTracks ?? 0)A)."
                } else {
                    statusBanner = res.error ?? "Resolve rejected synced timeline import."
                }
            } catch {
                statusBanner = "Resolve push failed: \(error.localizedDescription)"
            }
        }
    }

    /// Exports directly to `exportOutputURL` using the Export Sheet's chosen format & cleanup options.
    public func performConfiguredExport() throws -> URL {
        let dest = exportOutputURL
        try FileManager.default.createDirectory(
            at: dest.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        switch exportFormat {
        case .otio:
            try exportOtio(to: dest)
        case .fcpxml:
            try exportFcpxml(to: dest)
        case .xmeml:
            try exportXmeml(to: dest)
        case .aaf:
            try exportLinkedAaf(to: dest)
        }
        return dest
    }

    public func exportOtio(to url: URL) throws {
        try session.exportOtioToFile(
            outPath: url.path,
            startTimecodeSeconds: 3600.0,
            includeMarkers: true,
            cleanup: currentExportCleanupOptions
        )
        statusBanner = "Exported \(url.lastPathComponent) (OpenTimelineIO)"
    }

    public func exportFcpxml(to url: URL, version: FfiFcpXmlVersion? = nil) throws {
        let ver = version ?? fcpxmlVersion
        let opts = FfiFcpXmlExportOptions(
            version: ver,
            eventName: "Synced Multicam",
            width: 1920,
            height: 1080,
            startTimecodeSeconds: 3600.0,
            dropFrame: snapshot.timelineFps == .fps2997 || snapshot.timelineFps == .fps5994,
            timelineMode: .stackedTimeline,
            applyDriftCorrection: false,
            includeIslandMarkers: true,
            includeDriftMarkers: true,
            includeUnmatchedMarkers: true,
            cleanup: currentExportCleanupOptions
        )
        try session.exportFcpxmlToFile(outPath: url.path, opts: opts)
        statusBanner = "Exported \(url.lastPathComponent) (FCPXML v\(Self.fcpxmlVersionLabel(ver)))"
    }

    public func exportXmeml(to url: URL) throws {
        let dropFrame = snapshot.timelineFps == .fps2997 || snapshot.timelineFps == .fps5994
        try session.exportXmemlToFile(
            outPath: url.path,
            width: 1920,
            height: 1080,
            dropFrame: dropFrame,
            cleanup: currentExportCleanupOptions
        )
        statusBanner = "Exported \(url.lastPathComponent) (FCP7 XML Stereo-Fixed)"
    }

    public func exportLinkedAaf(to url: URL) throws {
        if session.hasAmwaAafSdk() {
            try session.exportLinkedAafToFile(
                outPath: url.path,
                includeVideo: true,
                cleanup: currentExportCleanupOptions
            )
            statusBanner = "Exported \(url.lastPathComponent) (Linked-Media AAF)"
            return
        }
        let tmpPlan = FileManager.default.temporaryDirectory
            .appendingPathComponent("resolvesync_aaf_plan_\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tmpPlan) }
        try session.exportAafPlanToFile(
            outPath: tmpPlan.path,
            includeVideo: true,
            cleanup: currentExportCleanupOptions
        )
        let summary = try aafService.exportLinkedAaf(fromPlanFile: tmpPlan, to: url)
        statusBanner = "Exported \(url.lastPathComponent) (\(summary.tracks) tracks, \(summary.clips) clips)"
    }

    public func reportStatusBanner(_ message: String?) {
        statusBanner = message
    }

    // MARK: - Project Save / Open / Recent / Relink

    public func saveCurrentProjectIfBound() throws -> Bool {
        guard let url = currentProjectURL else { return false }
        try saveProject(to: url)
        return true
    }

    public func saveProject(to url: URL) throws {
        let uiState = WorkspaceUIState(
            videoTrackHeight: Double(videoTrackHeight),
            audioTrackHeight: Double(audioTrackHeight),
            customTrackHeights: Dictionary(uniqueKeysWithValues: customTrackHeights.map { (String($0.key), Double($0.value)) }),
            pixelsPerSecond: Double(pixelsPerSecond)
        )
        if let encoded = try? JSONEncoder().encode(uiState),
           let jsonStr = String(data: encoded, encoding: .utf8)
        {
            session.setUiStateJson(json: jsonStr)
        }
        let stem = url.deletingPathExtension().lastPathComponent
        if !stem.isEmpty {
            session.setProjectName(name: stem)
            snapshot = session.snapshot()
        }
        try session.saveProject(projectPath: url.path)
        currentProjectURL = url
        hasUnsavedChanges = false
        recordRecentProject(url)
        statusBanner = "Saved \(url.lastPathComponent)"
    }

    public func openProject(from url: URL) throws {
        let loaded = try SyncSession.openProject(projectPath: url.path, cacheDir: cacheDirectory)
        replaceSession(loaded, projectURL: url, sourceURL: nil)
        recordRecentProject(url)

        if let jsonStr = loaded.getUiStateJson(),
           let data = jsonStr.data(using: .utf8),
           let ui = try? JSONDecoder().decode(WorkspaceUIState.self, from: data)
        {
            videoTrackHeight = TimelineLayout.clampHeight(CGFloat(ui.videoTrackHeight))
            audioTrackHeight = TimelineLayout.clampHeight(CGFloat(ui.audioTrackHeight))
            var restoredHeights: [UInt32: CGFloat] = [:]
            for (k, v) in ui.customTrackHeights {
                if let tid = UInt32(k) {
                    restoredHeights[tid] = TimelineLayout.clampHeight(CGFloat(v))
                }
            }
            customTrackHeights = restoredHeights
            pixelsPerSecond = max(minPixelsPerSecond, min(maxPixelsPerSecond, CGFloat(ui.pixelsPerSecond)))
        }

        hasUnsavedChanges = false
        if offlineClipIds.isEmpty {
            statusBanner = "Opened \(url.lastPathComponent) (\(snapshot.tracks.count) tracks, \(snapshot.clips.count) clips)"
        } else {
            statusBanner = "Opened \(url.lastPathComponent) — \(offlineClipIds.count) clip(s) offline. Use File → Relink Media Folder."
        }
    }

    public func relinkMediaFolder(at url: URL) {
        do {
            let count = try session.relinkMediaFolder(folderPath: url.path)
            snapshot = session.snapshot()
            reloadMipmapsFromCache()
            recomputeOfflineClips()
            if count > 0 {
                hasUnsavedChanges = true
                statusBanner = "Relinked \(count) offline clip(s) from \(url.lastPathComponent)."
            } else {
                statusBanner = "No matching offline filenames found in \(url.lastPathComponent)."
            }
        } catch {
            statusBanner = "Relink failed: \(error.localizedDescription)"
        }
    }

    public func clearRecentProjects() {
        recentProjectURLs = []
        UserDefaults.standard.removeObject(forKey: Self.recentProjectsDefaultsKey)
    }

    private func recordRecentProject(_ url: URL) {
        var list = recentProjectURLs.filter { $0.path != url.path }
        list.insert(url, at: 0)
        if list.count > 10 {
            list = Array(list.prefix(10))
        }
        recentProjectURLs = list
        UserDefaults.standard.set(list.map(\.path), forKey: Self.recentProjectsDefaultsKey)
    }

    private static func loadRecentProjects() -> [URL] {
        let paths = UserDefaults.standard.stringArray(forKey: recentProjectsDefaultsKey) ?? []
        return paths.compactMap { path in
            FileManager.default.fileExists(atPath: path) ? URL(fileURLWithPath: path) : nil
        }
    }

    private func replaceSession(_ nextSession: SyncSession, projectURL: URL?, sourceURL: URL?) {
        session = nextSession
        snapshot = nextSession.snapshot()
        syncMode = nextSession.getSyncMode()
        timecodeSyncPolicy = nextSession.getTimecodeSyncPolicy()
        clipOrderPolicy = nextSession.getClipOrderPolicy()
        currentProjectURL = projectURL
        sourceTimelineURL = sourceURL
        hasUnsavedChanges = false
        selectedClipId = nil
        customTrackHeights.removeAll()
        preSyncClipOffsets = nil
        prefillExportDestination(from: sourceURL ?? projectURL)
        reloadMipmapsFromCache()
        recomputeOfflineClips()
        if !snapshot.clips.isEmpty {
            zoomToFitTimeline()
        }
    }

    private func reloadMipmapsFromCache() {
        var loaded: [UInt32: FfiWaveformMipmaps] = [:]
        for clip in snapshot.clips {
            if let mm = try? session.loadWaveformMipmaps(clipId: clip.id) {
                loaded[clip.id] = mm
            }
        }
        mipmaps = loaded
    }

    private func recomputeOfflineClips() {
        var missing: Set<UInt32> = []
        var pathCache: [String: Bool] = [:]
        for clip in snapshot.clips {
            let p = clip.media.path
            let exists: Bool
            if let cached = pathCache[p] {
                exists = cached
            } else {
                let ok = FileManager.default.fileExists(atPath: p)
                pathCache[p] = ok
                exists = ok
            }
            if !exists {
                missing.insert(clip.id)
            }
        }
        offlineClipIds = missing
    }
}
