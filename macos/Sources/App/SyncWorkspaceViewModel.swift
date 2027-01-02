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
private struct WorkspaceUIState: Codable, Sendable {
    var videoTrackHeight: Double = 64.0
    var audioTrackHeight: Double = 54.0
    var customTrackHeights: [String: Double] = [:]
    var pixelsPerSecond: Double = 14.0
}

private struct PostLoadMetadata: Sendable {
    let mipmaps: [UInt32: FfiWaveformMipmaps]
    let offlineClipIds: Set<UInt32>
    let totalMediaBytes: UInt64
}

/// Precomputed layout and diagnostic statistics rebuilt ONLY when the project snapshot,
/// offline set, media byte total, or track heights change — never inside SwiftUI `body`.
public struct WorkspaceDerivedStats: Sendable {
    public let rows: [TimelineTrackRow]
    public let rowByTrack: [UInt32: TimelineTrackRow]
    public let dividerY: CGFloat?
    public let totalContentHeight: CGFloat
    public let timelineDurationSeconds: Double
    public let syncedClipsCount: Int
    public let syncedClips: [FfiClip]
    public let unmatchedClips: [FfiClip]
    public let driftedClips: [FfiClip]
    public let vfrClips: [FfiClip]
    public let mixedFpsClips: [FfiClip]
    public let retimedClips: [FfiClip]
    public let reviewClips: [FfiClip]
    public let lowConfidenceClips: [FfiClip]
    public let issueClips: [FfiClip]
    public let issueCount: Int
    public let allCameraScratchMutedOnExport: Bool
    public let hasCompletedSync: Bool
    public let hasPendingClips: Bool
    public let totalMediaBytes: UInt64
    public let formattedTotalMediaSize: String

    public static func compute(
        snapshot: FfiProjectSnapshot,
        offlineClipIds: Set<UInt32>,
        totalMediaBytes: UInt64,
        videoTrackHeight: CGFloat,
        audioTrackHeight: CGFloat,
        customTrackHeights: [UInt32: CGFloat]
    ) -> WorkspaceDerivedStats {
        let layout = TimelineLayout.computeRows(
            snapshot: snapshot,
            videoHeight: videoTrackHeight,
            audioHeight: audioTrackHeight,
            customHeights: customTrackHeights
        )
        let rowByTrack = TimelineLayout.computeRowLookup(layout.rows)

        var maxEnd: Double = 0.0
        var synced: [FfiClip] = []
        var hasCompleted = !snapshot.islands.isEmpty
        var hasPending = false
        var unmatched: [FfiClip] = []
        var drifted: [FfiClip] = []
        var vfr: [FfiClip] = []
        var mixedFps: [FfiClip] = []
        var retimed: [FfiClip] = []
        var review: [FfiClip] = []
        var lowConf: [FfiClip] = []
        var issues: [FfiClip] = []

        for clip in snapshot.clips {
            let end = clip.timelineOffsetSeconds + clip.activeDurationSeconds
            if end > maxEnd { maxEnd = end }

            var isIssue = false
            if offlineClipIds.contains(clip.id) {
                isIssue = true
            }
            if clip.driftWarning != nil {
                drifted.append(clip)
                isIssue = true
            }
            if clip.media.isVfr {
                vfr.append(clip)
                isIssue = true
            }
            if let srcFps = clip.media.frameRate, srcFps != snapshot.timelineFps {
                mixedFps.append(clip)
            }
            if clip.retimingKind != .normal && clip.retimingKind != .mixedRateNormalSpeed {
                retimed.append(clip)
            }
            if clip.needsReview {
                review.append(clip)
                isIssue = true
            }

            switch clip.status {
            case .synced(let conf, _):
                synced.append(clip)
                hasCompleted = true
                if conf == .low {
                    lowConf.append(clip)
                    isIssue = true
                }
            case .locked:
                synced.append(clip)
                hasCompleted = true
            case .unmatched:
                hasCompleted = true
                unmatched.append(clip)
                isIssue = true
            case .pending:
                hasPending = true
            }

            if isIssue {
                issues.append(clip)
            }
        }

        synced.sort { $0.timelineOffsetSeconds < $1.timelineOffsetSeconds }

        let cameraTracks = snapshot.tracks.filter { $0.kind == .camera }
        let allMuted = !cameraTracks.isEmpty && cameraTracks.allSatisfy(\.muteScratchAudioOnExport)

        let formattedSize: String
        if totalMediaBytes > 0 {
            formattedSize = ByteCountFormatter.string(
                fromByteCount: Int64(min(totalMediaBytes, UInt64(Int64.max))),
                countStyle: .file
            )
        } else {
            formattedSize = "—"
        }

        return WorkspaceDerivedStats(
            rows: layout.rows,
            rowByTrack: rowByTrack,
            dividerY: layout.dividerY,
            totalContentHeight: layout.totalContentHeight,
            timelineDurationSeconds: max(10.0, maxEnd),
            syncedClipsCount: synced.count,
            syncedClips: synced,
            unmatchedClips: unmatched,
            driftedClips: drifted,
            vfrClips: vfr,
            mixedFpsClips: mixedFps,
            retimedClips: retimed,
            reviewClips: review,
            lowConfidenceClips: lowConf,
            issueClips: issues,
            issueCount: issues.count,
            allCameraScratchMutedOnExport: allMuted,
            hasCompletedSync: hasCompleted,
            hasPendingClips: hasPending,
            totalMediaBytes: totalMediaBytes,
            formattedTotalMediaSize: formattedSize
        )
    }
}

/// Main view model for ResolveSync (Pure 4-Format Roundtrip Edition):
/// Strictly `.otio`, `.fcpxml`/`.fcpxmld`, stereo-fixed `.xml`, and linked-media `.aaf`,
/// instant `< 100 ms` timeline open, 5-layer pure-audio sync engine, read-only color-coded
/// Metal timeline map, zero-Compound-Clip drift fixes, `.syncproj` save/open, and Resolve Studio bridge.
@MainActor
@Observable
public final class SyncWorkspaceViewModel {
    private static let diskCacheCapBytes: UInt64 = 2 * 1024 * 1024 * 1024 // 2 GB

    public static let supportedTimelineExtensions: Set<String> = [
        "otio", "fcpxml", "fcpxmld", "xml", "aaf", "syncproj"
    ]

    // Isolated high-frequency progress & export stores
    public let progress = SyncProgressModel()
    public let exportConfig = ExportConfiguration()

    public var appearance: AppAppearancePreference = AppAppearancePreference.load() {
        didSet { appearance.save() }
    }

    public var storageIOMode: StorageIOMode = StorageIOMode.load() {
        didSet {
            storageIOMode.save()
            decoder.setStorageIOMode(storageIOMode)
        }
    }

    public private(set) var snapshot: FfiProjectSnapshot
    public private(set) var mipmaps: [UInt32: FfiWaveformMipmaps] = [:]
    public private(set) var derived: WorkspaceDerivedStats
    public private(set) var lastMetrics: FfiSyncMetrics?
    public private(set) var statusBanner: String? {
        didSet {
            scheduleToastAutoDismissIfNeeded()
        }
    }
    public private(set) var resolveStatusText: String = "Resolve Studio: Ready (File menu)"
    public private(set) var isCheckingResolve: Bool = false
    public private(set) var isResolveBridgeBusy: Bool = false
    public private(set) var diskCacheSizeText: String = "Calculating..."
    public private(set) var hasRecoverableAutosave: Bool = false
    public private(set) var canUndoSync: Bool = false
    public private(set) var lastExportValidationSummary: String? = nil

    // Monotonic diff revisions so WaveformTimelineView skips unrelated SwiftUI invalidations
    public private(set) var timelineDataRevision: UInt64 = 0
    public private(set) var selectionRevision: UInt64 = 0

    // Document, Source Timeline & Offline Media State
    public private(set) var currentProjectURL: URL? = nil
    public private(set) var sourceTimelineURL: URL? = nil
    public private(set) var hasUnsavedChanges: Bool = false
    public private(set) var recentProjectURLs: [URL] = []
    public private(set) var offlineClipIds: Set<UInt32> = []
    public private(set) var lockedTrackIds: Set<UInt32> = []
    @ObservationIgnored private var cachedTotalMediaBytes: UInt64 = 0
    @ObservationIgnored private var preSyncClipOffsets: [UInt32: Double]? = nil
    @ObservationIgnored private var undoSyncProjectJson: String? = nil
    @ObservationIgnored private var importGeneration: UInt64 = 0
    @ObservationIgnored private var toastDismissTask: Task<Void, Never>? = nil

    // Timeline Layout & Navigation (vertical scroll is owned natively in AppKit)
    public var trackHeightPreset: TrackHeightPreset = .fillWindow
    public var videoTrackHeight: CGFloat = TrackHeightPreset.fillWindow.videoHeight
    public var audioTrackHeight: CGFloat = TrackHeightPreset.fillWindow.audioHeight
    public var customTrackHeights: [UInt32: CGFloat] = [:]
    @ObservationIgnored public var timelineViewportWidth: CGFloat = 960.0
    @ObservationIgnored public var timelineViewportHeight: CGFloat = 560.0
    public var pixelsPerSecond: CGFloat = 14.0
    public var selectedClipId: UInt32? = nil
    public var scrollToRequest: (id: UUID, seconds: Double)?

    // UI Popovers & Sheets
    public var showInspector: Bool = false
    public var showSettingsPopover: Bool = false
    public var showExportSheet: Bool = false
    public var showSyncLogPopover: Bool = false

    // Sync Settings
    public var syncMode: FfiSyncMode = .normal {
        didSet { session.setSyncMode(mode: syncMode) }
    }
    public var timecodeSyncPolicy: FfiTimecodeSyncPolicy = .auto {
        didSet { session.setTimecodeSyncPolicy(policy: timecodeSyncPolicy) }
    }
    public var clipOrderPolicy: FfiClipOrderPolicy = .auto {
        didSet { session.setClipOrderPolicy(policy: clipOrderPolicy) }
    }

    @ObservationIgnored private var session: SyncSession
    @ObservationIgnored private let decoder = AVFoundationMediaDecoder()
    @ObservationIgnored private let resolveBridge = ResolveBridgeService()
    @ObservationIgnored private let aafService = AafExportService()
    @ObservationIgnored private let cacheDirectory: String?
    @ObservationIgnored private let recoveryFileURL: URL

    public func recentDecoderFailures() -> [String] {
        decoder.recentDecoderFailures()
    }

    public var statusBannerIsError: Bool {
        guard let msg = statusBanner?.lowercased() else { return false }
        return msg.contains("failed") || msg.contains("error") || msg.contains("blocked") || msg.contains("offline")
    }

    private func scheduleToastAutoDismissIfNeeded() {
        toastDismissTask?.cancel()
        toastDismissTask = nil
        guard let msg = statusBanner, !msg.isEmpty, !statusBannerIsError else { return }
        let captured = msg
        toastDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 4_500_000_000)
            guard !Task.isCancelled, let self, self.statusBanner == captured else { return }
            self.statusBanner = nil
        }
    }

    // MARK: - Computed Properties

    public var windowTitle: String {
        let base = currentProjectURL?.deletingPathExtension().lastPathComponent
            ?? sourceTimelineURL?.deletingPathExtension().lastPathComponent
            ?? snapshot.name
        return hasUnsavedChanges ? "\(base) — Edited" : base
    }

    public var windowSubtitle: String {
        guard !snapshot.clips.isEmpty else { return "" }
        let w = snapshot.width ?? 1920
        let h = snapshot.height ?? 1080
        let fps = FrameRateFormatting.label(for: snapshot.timelineFps)
        let df = (snapshot.dropFrame == true) ? " DF" : ""
        let srKhz = String(format: "%g kHz", Double(snapshot.audioSampleRate ?? 48_000) / 1000.0)
        if derived.hasCompletedSync {
            return "\(w)×\(h) · \(fps)\(df) fps · \(srKhz) · \(derived.syncedClipsCount)/\(snapshot.clips.count) synced"
        }
        return "\(w)×\(h) · \(fps)\(df) fps · \(srKhz) · \(snapshot.clips.count) clips"
    }

    public var selectedClip: FfiClip? {
        guard let cid = selectedClipId else { return nil }
        return snapshot.clips.first(where: { $0.id == cid })
    }

    public var hasAmwaAafSdk: Bool {
        session.hasAmwaAafSdk()
    }

    /// Dynamic minimum zoom so even 6–12 hour multicam shoots fit cleanly inside the viewport.
    public var minPixelsPerSecond: CGFloat {
        let usable = max(200.0, timelineViewportWidth - TimelineLayout.leftPadding - 44.0)
        let fitPps = usable / CGFloat(derived.timelineDurationSeconds)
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
        FrameRateFormatting.label(for: fps)
    }

    // MARK: - Init & Deferred Startup

    public init() {
        let cachesURL = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let appCachePath = cachesURL
            .appendingPathComponent("com.resolvesync.app/cache", isDirectory: true)
            .path
        self.cacheDirectory = appCachePath

        let appSupportURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        self.recoveryFileURL = appSupportURL
            .appendingPathComponent("ResolveSync/Recovery", isDirectory: true)
            .appendingPathComponent("autosave.syncproj")

        let initialSession = Self.makeEmptySession(cacheDir: appCachePath)
        let initialSnapshot = initialSession.snapshot()
        self.session = initialSession
        self.snapshot = initialSnapshot
        self.derived = WorkspaceDerivedStats.compute(
            snapshot: initialSnapshot,
            offlineClipIds: [],
            totalMediaBytes: 0,
            videoTrackHeight: TrackHeightPreset.medium.videoHeight,
            audioTrackHeight: TrackHeightPreset.medium.audioHeight,
            customTrackHeights: [:]
        )
        // Instant UserDefaults read — never stalls launch on unmounted RAID/NAS volumes
        self.recentProjectURLs = RecentProjectsStore.loadUnchecked()
        self.decoder.setStorageIOMode(self.storageIOMode)
    }

    private static func makeEmptySession(cacheDir: String?) -> SyncSession {
        if let dir = cacheDir,
           let s = try? SyncSession(name: "Untitled Timeline", fps: .fps23976, cacheDir: dir)
        {
            return s
        }
        if let fallback = try? SyncSession(name: "Untitled Timeline", fps: .fps23976, cacheDir: nil) {
            return fallback
        }
        preconditionFailure("Unable to initialize in-memory SyncSession")
    }

    /// Runs lightweight startup housekeeping off `@MainActor` after the first frame renders.
    /// Does NOT eagerly spawn Python for DaVinci Resolve detection on launch.
    public func performDeferredStartupTasks() async {
        let validated = await RecentProjectsStore.validateExisting(recentProjectURLs)
        if validated.map(\.path) != recentProjectURLs.map(\.path) {
            recentProjectURLs = validated
        }
        let recURL = recoveryFileURL
        let hasRecovery = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let exists = FileManager.default.fileExists(atPath: recURL.path)
                continuation.resume(returning: exists)
            }
        }
        if hasRecovery && snapshot.clips.isEmpty {
            hasRecoverableAutosave = true
        }
        await refreshDiskCacheSizeAsync()
    }

    private func rebuildDerivedStats() {
        derived = WorkspaceDerivedStats.compute(
            snapshot: snapshot,
            offlineClipIds: offlineClipIds,
            totalMediaBytes: cachedTotalMediaBytes,
            videoTrackHeight: videoTrackHeight,
            audioTrackHeight: audioTrackHeight,
            customTrackHeights: customTrackHeights
        )
        var lockedTracks: Set<UInt32> = []
        let clipsByTrack = Dictionary(grouping: snapshot.clips, by: \.trackId)
        for track in snapshot.tracks {
            if let trackClips = clipsByTrack[track.id], !trackClips.isEmpty,
               trackClips.allSatisfy(\.locked)
            {
                lockedTracks.insert(track.id)
            }
        }
        lockedTrackIds = lockedTracks
        timelineDataRevision &+= 1
    }

    // MARK: - Track & Clip Anchor Locking

    public func toggleTrackLock(trackId: UInt32) {
        guard !progress.isSyncing else { return }
        let nextLocked = !lockedTrackIds.contains(trackId)
        _ = try? session.setTrackClipsLocked(trackId: trackId, locked: nextLocked)
        snapshot = session.snapshot()
        rebuildDerivedStats()
        hasUnsavedChanges = true
        scheduleBackgroundAutosave()
        if let trackName = snapshot.tracks.first(where: { $0.id == trackId })?.name {
            statusBanner = nextLocked
                ? "Locked track '\(trackName)' as sync anchor."
                : "Unlocked track '\(trackName)'."
        }
    }

    public func toggleClipLock(clipId: UInt32) {
        guard !progress.isSyncing,
              let clip = snapshot.clips.first(where: { $0.id == clipId })
        else { return }
        let nextLocked = !clip.locked
        try? session.setClipLocked(clipId: clipId, locked: nextLocked)
        snapshot = session.snapshot()
        rebuildDerivedStats()
        hasUnsavedChanges = true
        scheduleBackgroundAutosave()
        statusBanner = nextLocked
            ? "Locked '\(clip.name)' as sync anchor."
            : "Unlocked '\(clip.name)'."
    }

    // MARK: - Direct-Media Track & Clip Hygiene + Editable Timeline Properties

    @ObservationIgnored private var userCustomizedTimelineMetadata = false

    public var isDirectMediaProject: Bool {
        snapshot.importedFormat == .directMedia && !snapshot.clips.isEmpty
    }

    public func renameTrack(trackId: UInt32, newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !progress.isSyncing, !trimmed.isEmpty else { return }
        do {
            try session.renameTrack(trackId: trackId, newName: trimmed)
            snapshot = session.snapshot()
            rebuildDerivedStats()
            hasUnsavedChanges = true
            scheduleBackgroundAutosave()
            statusBanner = "Renamed track to '\(trimmed)'."
        } catch {
            statusBanner = "Unable to rename track: \(error.localizedDescription)"
        }
    }

    public func mergeTrack(sourceTrackId: UInt32, into targetTrackId: UInt32) {
        guard !progress.isSyncing, sourceTrackId != targetTrackId else { return }
        let srcName = snapshot.tracks.first(where: { $0.id == sourceTrackId })?.name ?? "Track \(sourceTrackId + 1)"
        let dstName = snapshot.tracks.first(where: { $0.id == targetTrackId })?.name ?? "Track \(targetTrackId + 1)"
        if let beforeJson = try? session.serializeProjectJson() {
            undoSyncProjectJson = beforeJson
            canUndoSync = true
        }
        do {
            try session.mergeTracks(sourceTrackId: sourceTrackId, targetTrackId: targetTrackId)
            snapshot = session.snapshot()
            if trackHeightPreset == .fillWindow {
                applyFillWindowHeights()
            }
            rebuildDerivedStats()
            hasUnsavedChanges = true
            scheduleBackgroundAutosave()
            statusBanner = "Merged '\(srcName)' into '\(dstName)'."
        } catch {
            statusBanner = "Unable to merge tracks: \(error.localizedDescription)"
        }
    }

    public func removeTrack(trackId: UInt32) {
        guard !progress.isSyncing else { return }
        let trackName = snapshot.tracks.first(where: { $0.id == trackId })?.name ?? "Track \(trackId + 1)"
        if let beforeJson = try? session.serializeProjectJson() {
            undoSyncProjectJson = beforeJson
            canUndoSync = true
        }
        do {
            try session.deleteTrack(trackId: trackId)
            if let sel = selectedClipId, !session.snapshot().clips.contains(where: { $0.id == sel }) {
                selectedClipId = nil
            }
            snapshot = session.snapshot()
            if snapshot.clips.isEmpty {
                userCustomizedTimelineMetadata = false
            }
            if trackHeightPreset == .fillWindow {
                applyFillWindowHeights()
            }
            rebuildDerivedStats()
            hasUnsavedChanges = !snapshot.clips.isEmpty
            scheduleBackgroundAutosave()
            statusBanner = "Removed track '\(trackName)'."
        } catch {
            statusBanner = "Unable to remove track: \(error.localizedDescription)"
        }
    }

    public func removeClip(clipId: UInt32) {
        guard !progress.isSyncing,
              let clip = snapshot.clips.first(where: { $0.id == clipId })
        else { return }
        if let beforeJson = try? session.serializeProjectJson() {
            undoSyncProjectJson = beforeJson
            canUndoSync = true
        }
        do {
            try session.removeClip(clipId: clipId)
            if selectedClipId == clipId {
                selectedClipId = nil
            }
            snapshot = session.snapshot()
            if snapshot.clips.isEmpty {
                userCustomizedTimelineMetadata = false
            }
            rebuildDerivedStats()
            hasUnsavedChanges = !snapshot.clips.isEmpty
            scheduleBackgroundAutosave()
            statusBanner = "Removed '\(clip.name)'."
        } catch {
            statusBanner = "Unable to remove clip: \(error.localizedDescription)"
        }
    }

    public func updateTimelineMetadata(
        width: UInt32,
        height: UInt32,
        fps: FfiFrameRate,
        dropFrame: Bool,
        startTimecodeSeconds: Double
    ) {
        guard !progress.isSyncing else { return }
        userCustomizedTimelineMetadata = true
        session.setTimelineMetadata(
            width: width,
            height: height,
            fps: fps,
            dropFrame: dropFrame,
            startTimecodeSeconds: startTimecodeSeconds
        )
        snapshot = session.snapshot()
        rebuildDerivedStats()
        hasUnsavedChanges = true
        scheduleBackgroundAutosave()
        let fpsText = FrameRateFormatting.label(for: fps)
        let dfText = dropFrame ? " DF" : ""
        statusBanner = "Updated timeline to \(width)×\(height) · \(fpsText)\(dfText) fps."
    }

    // MARK: - Background Atomic Autosave & Crash Recovery

    private func scheduleBackgroundAutosave() {
        guard !snapshot.clips.isEmpty else { return }
        let activeSession = session
        let recURL = recoveryFileURL
        DispatchQueue.global(qos: .utility).async {
            try? FileManager.default.createDirectory(
                at: recURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try? activeSession.saveProject(projectPath: recURL.path)
        }
    }

    private func clearAutosaveRecovery() {
        hasRecoverableAutosave = false
        let recURL = recoveryFileURL
        DispatchQueue.global(qos: .utility).async {
            try? FileManager.default.removeItem(at: recURL)
        }
    }

    public func restoreRecoveredAutosave() {
        let recURL = recoveryFileURL
        hasRecoverableAutosave = false
        guard FileManager.default.fileExists(atPath: recURL.path) else { return }
        openProjectAsync(from: recURL)
        statusBanner = "Restored recovered session — use File → Save Project As to save permanently."
    }

    public func discardRecoveredAutosave() {
        clearAutosaveRecovery()
    }

    // MARK: - Read-Only Navigation, Selection & Track Height

    public func updateTimelineViewportSize(_ size: CGSize) {
        if size.width > 50 {
            timelineViewportWidth = size.width
        }
        let heightChanged = size.height > 80 && abs(size.height - timelineViewportHeight) > 4.0
        if size.height > 80 {
            timelineViewportHeight = size.height
        }
        if heightChanged && trackHeightPreset == .fillWindow && !snapshot.tracks.isEmpty {
            applyFillWindowHeights()
            rebuildDerivedStats()
        }
    }

    private func applyFillWindowHeights() {
        let videoCount = snapshot.tracks.filter { $0.kind == .camera }.count
        let audioCount = snapshot.tracks.filter { $0.kind == .externalAudio }.count
        let computed = TimelineLayout.computeFillHeights(
            videoTrackCount: videoCount,
            audioTrackCount: audioCount,
            viewportHeight: timelineViewportHeight
        )
        videoTrackHeight = computed.video
        audioTrackHeight = computed.audio
    }

    public func applyHeightPreset(_ preset: TrackHeightPreset) {
        trackHeightPreset = preset
        customTrackHeights.removeAll()
        if preset == .fillWindow {
            applyFillWindowHeights()
        } else {
            videoTrackHeight = preset.videoHeight
            audioTrackHeight = preset.audioHeight
        }
        rebuildDerivedStats()
    }

    public func setCustomTrackHeight(_ trackId: UInt32, height: CGFloat) {
        customTrackHeights[trackId] = TimelineLayout.clampHeight(height)
        rebuildDerivedStats()
    }

    public func selectClip(_ clipId: UInt32?, openInspector: Bool = false) {
        if selectedClipId != clipId {
            selectedClipId = clipId
            selectionRevision &+= 1
        }
        if openInspector && clipId != nil {
            showInspector = true
        }
    }

    public func jumpToClip(_ clip: FfiClip, openInspector: Bool = false) {
        if selectedClipId != clip.id {
            selectedClipId = clip.id
            selectionRevision &+= 1
        }
        scrollToRequest = (id: UUID(), seconds: max(0.0, clip.timelineOffsetSeconds))
        if openInspector {
            showInspector = true
        }
    }

    /// Smoothly scrolls the timeline to the start of a Sync Group (Island).
    public func jumpToIsland(_ island: FfiSyncIsland) {
        scrollToRequest = (id: UUID(), seconds: max(0.0, island.startSeconds))
    }

    /// Cycles to the next clip in `derived.issueClips` (drift, low confidence, offline, unmatched),
    /// scrolling directly to it and opening the Clip Inspector.
    public func jumpToNextIssue() {
        let issues = derived.issueClips
        guard !issues.isEmpty else { return }
        if let cur = selectedClipId,
           let idx = issues.firstIndex(where: { $0.id == cur })
        {
            let next = issues[(idx + 1) % issues.count]
            jumpToClip(next, openInspector: true)
        } else {
            jumpToClip(issues[0], openInspector: true)
        }
    }

    public func trackKind(for clip: FfiClip) -> FfiTrackKind {
        snapshot.tracks.first(where: { $0.id == clip.trackId })?.kind ?? .externalAudio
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
        guard !progress.isSyncing else { return }
        let next = !derived.allCameraScratchMutedOnExport
        session.setAllCameraTracksMuteScratch(muted: next)
        snapshot = session.snapshot()
        rebuildDerivedStats()
        hasUnsavedChanges = true
    }

    public func toggleScratchAudioMuteOnExport(trackId: UInt32) {
        guard !progress.isSyncing else { return }
        guard let track = snapshot.tracks.first(where: { $0.id == trackId }) else { return }
        try? session.setTrackMuteScratch(trackId: trackId, muted: !track.muteScratchAudioOnExport)
        snapshot = session.snapshot()
        rebuildDerivedStats()
        hasUnsavedChanges = true
    }

    public func zoomToFitTimeline() {
        let usableWidth = max(200.0, timelineViewportWidth - TimelineLayout.leftPadding - 44.0)
        let targetPps = usableWidth / CGFloat(derived.timelineDurationSeconds)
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
        guard !progress.isSyncing, !snapshot.clips.isEmpty else { return }
        session.resetSync()
        if let originalOffsets = preSyncClipOffsets {
            for (cid, offset) in originalOffsets {
                try? session.setClipOffset(clipId: cid, offsetSeconds: max(0.0, offset))
            }
        }
        snapshot = session.snapshot()
        lastMetrics = nil
        if selectedClipId != nil {
            selectedClipId = nil
            selectionRevision &+= 1
        }
        rebuildDerivedStats()
        zoomToFitTimeline()
        progress.reset()
        statusBanner = "Sync reset — ready to synchronize again."
        hasUnsavedChanges = true
    }

    public func resetToEmptyProject() {
        if progress.isSyncing {
            session.cancelSync()
        }
        importGeneration &+= 1
        progress.reset()
        let fresh = Self.makeEmptySession(cacheDir: cacheDirectory)
        let emptyMeta = PostLoadMetadata(mipmaps: [:], offlineClipIds: [], totalMediaBytes: 0)
        replaceSession(fresh, snapshot: fresh.snapshot(), metadata: emptyMeta, projectURL: nil, sourceURL: nil)
        preSyncClipOffsets = nil
        undoSyncProjectJson = nil
        canUndoSync = false
        lastMetrics = nil
        statusBanner = nil
        pixelsPerSecond = 14.0
        clearAutosaveRecovery()
    }

    // MARK: - Unified Import (Timelines + Direct Camera Folders & Loose Media Files)

    public func handleOpenedURL(_ url: URL) {
        importDroppedOrPickedURLs([url])
    }

    public func importTimelineURLs(_ urls: [URL]) {
        importDroppedOrPickedURLs(urls)
    }

    public func importDroppedOrPickedURLs(_ urls: [URL], targetTrackId: UInt32? = nil) {
        guard !urls.isEmpty else { return }
        guard !progress.isSyncing, !progress.isImporting else {
            statusBanner = "Wait for the current operation to finish before importing."
            return
        }

        let targetTrack = targetTrackId.flatMap { tid in snapshot.tracks.first(where: { $0.id == tid }) }
        let targetTrackName = targetTrack?.name
        let targetTrackKind = targetTrack?.kind
        let hasExistingClips = !snapshot.clips.isEmpty
        let wasEmpty = snapshot.clips.isEmpty
        let preserveManual = userCustomizedTimelineMetadata
        let activeSession = session
        let activeDecoder = decoder
        let vmRef = WeakViewModelBox(self)

        importGeneration &+= 1
        let gen = importGeneration
        progress.isImporting = true
        progress.progressText = "Scanning files..."
        statusBanner = nil

        DispatchQueue.global(qos: .userInitiated).async {
            let plan = MediaIntakePlanner.plan(
                urls: urls,
                targetTrackId: targetTrackId,
                targetTrackName: targetTrackName,
                targetTrackKind: targetTrackKind
            )

            // 1) ResolveSync .syncproj project file
            if let projURL = plan.projectURLs.first, plan.trackBatches.isEmpty {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let vm = vmRef.value, vm.importGeneration == gen else { return }
                        vm.progress.isImporting = false
                        vm.progress.progressText = "Ready"
                        vm.openProjectAsync(from: projURL)
                    }
                }
                return
            }

            // 2) Timeline XML / FCPXML / OTIO / AAF
            if let timelineURL = plan.timelineURLs.first, plan.trackBatches.isEmpty {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let vm = vmRef.value, vm.importGeneration == gen else { return }
                        vm.progress.isImporting = false
                        vm.progress.progressText = "Ready"
                        if hasExistingClips {
                            TimelinePanels.confirmReplaceWithTimeline(vm: vm, url: timelineURL)
                        } else {
                            vm.importTimeline(from: timelineURL)
                        }
                    }
                }
                return
            }

            // 3) Direct Media / Camera Folders / Loose Files
            guard !plan.trackBatches.isEmpty else {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let vm = vmRef.value, vm.importGeneration == gen else { return }
                        vm.progress.isImporting = false
                        vm.progress.progressText = "Ready"
                        vm.statusBanner = "No supported timeline or media files found in selection."
                    }
                }
                return
            }

            let listener = ProgressForwarder { prog in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let vm = vmRef.value, vm.importGeneration == gen, vm.progress.isImporting else { return }
                        vm.progress.progressText = "Probing media (\(prog.completed)/\(prog.total))..."
                    }
                }
            }

            do {
                if wasEmpty, let suggested = plan.suggestedProjectName, !suggested.isEmpty {
                    activeSession.setProjectName(name: suggested)
                }

                let report = try activeSession.batchImportMediaTracks(
                    batches: plan.trackBatches,
                    decoder: activeDecoder,
                    progress: listener,
                    preserveManualTimelineSettings: preserveManual
                )

                let finalSnap = activeSession.snapshot()
                let meta = Self.collectPostLoadMetadata(session: activeSession, snapshot: finalSnap)
                let firstDirURL: URL? = urls.first.map { u in
                    var isDir: ObjCBool = false
                    if urls.count == 1,
                       FileManager.default.fileExists(atPath: u.path, isDirectory: &isDir),
                       isDir.boolValue
                    {
                        return u
                    }
                    return u.deletingLastPathComponent()
                }

                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let vm = vmRef.value, vm.importGeneration == gen else { return }
                        vm.snapshot = finalSnap
                        vm.mipmaps = meta.mipmaps
                        vm.offlineClipIds = meta.offlineClipIds
                        vm.cachedTotalMediaBytes = meta.totalMediaBytes
                        vm.progress.isImporting = false
                        vm.progress.progressText = "Ready"
                        vm.hasUnsavedChanges = !finalSnap.clips.isEmpty
                        vm.hasRecoverableAutosave = false

                        if wasEmpty {
                            vm.userCustomizedTimelineMetadata = false
                            vm.currentProjectURL = nil
                            vm.undoSyncProjectJson = nil
                            vm.canUndoSync = false
                            vm.exportConfig.prefill(
                                from: nil,
                                timelineName: finalSnap.name,
                                importedFormat: finalSnap.importedFormat,
                                importedFormatVersion: nil
                            )
                            if let dir = firstDirURL, FileManager.default.isWritableFile(atPath: dir.path) {
                                vm.exportConfig.directoryURL = dir
                            }
                        }

                        if vm.trackHeightPreset == .fillWindow {
                            vm.applyFillWindowHeights()
                        }
                        vm.rebuildDerivedStats()
                        if wasEmpty {
                            vm.zoomToFitTimeline()
                        }
                        vm.scheduleBackgroundAutosave()

                        var notes: [String] = []
                        if report.skippedDuplicates > 0 {
                            notes.append("\(report.skippedDuplicates) duplicate(s) skipped")
                        }
                        if plan.skippedJunkCount > 0 {
                            notes.append("\(plan.skippedJunkCount) proxy/non-media skipped")
                        }
                        if report.failedFiles > 0 {
                            notes.append("\(report.failedFiles) unreadable")
                        }
                        let noteStr = notes.isEmpty ? "" : " (\(notes.joined(separator: ", ")))"

                        if report.addedClips == 0 {
                            vm.statusBanner = report.skippedDuplicates > 0
                                ? "All \(report.skippedDuplicates) file(s) are already in this workspace."
                                : "No playable media files could be added\(noteStr)."
                        } else if let tName = targetTrackName {
                            vm.statusBanner = "Added \(report.addedClips) clip(s) to '\(tName)'\(noteStr)."
                        } else {
                            let trackWord = finalSnap.tracks.count == 1 ? "track" : "tracks"
                            vm.statusBanner = "Added \(report.addedClips) clip(s) across \(finalSnap.tracks.count) \(trackWord)\(noteStr) — click Synchronize."
                        }
                    }
                }
            } catch {
                let message = error.localizedDescription
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let vm = vmRef.value, vm.importGeneration == gen else { return }
                        vm.progress.isImporting = false
                        vm.progress.progressText = "Ready"
                        vm.statusBanner = "Media import stopped: \(message)"
                    }
                }
            }
        }
    }

    /// Instant (< 100 ms) timeline import for `.otio`, `.fcpxml`, `.fcpxmld`, `.xml`, and `.aaf`.
    /// Runs parsing, mipmap cache lookup, and offline/file-size checks completely off `@MainActor`.
    public func importTimeline(from url: URL) {
        if progress.isSyncing {
            session.cancelSync()
        }
        importGeneration &+= 1
        let gen = importGeneration

        progress.isImporting = true
        let fileName = url.lastPathComponent
        let ext = url.pathExtension.lowercased()
        progress.progressText = "Opening \(fileName)..."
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
                let meta = Self.collectPostLoadMetadata(session: imported, snapshot: finalSnap)

                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let vm = vmRef.value, vm.importGeneration == gen else { return }
                        vm.userCustomizedTimelineMetadata = false
                        vm.replaceSession(imported, snapshot: finalSnap, metadata: meta, projectURL: nil, sourceURL: url)
                        vm.undoSyncProjectJson = nil
                        vm.canUndoSync = false
                        vm.hasRecoverableAutosave = false
                        vm.progress.isImporting = false
                        vm.progress.progressText = "Ready"
                        vm.hasUnsavedChanges = true
                        vm.scheduleBackgroundAutosave()
                        let offlineCount = meta.offlineClipIds.count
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
                        guard let vm = vmRef.value, vm.importGeneration == gen else { return }
                        vm.progress.isImporting = false
                        vm.progress.progressText = "Ready"
                        vm.statusBanner = "Failed to import \(fileName): \(message)"
                    }
                }
            }
        }
    }

    // MARK: - Sync Execution & Smart Incremental / Re-Sync

    private static func formatDurationMs(_ ms: UInt64) -> String {
        if ms < 1000 { return "\(ms) ms" }
        return String(format: "%.2fs", Double(ms) / 1000.0)
    }

    public func runSync() {
        // Auto-Incremental Sync: if clips were already synced and new camera/audio clips were
        // dropped afterwards, lock existing verified clips as anchors and sync only the new clips!
        if derived.hasCompletedSync && session.hasPendingClips() {
            if let beforeJson = try? session.serializeProjectJson() {
                undoSyncProjectJson = beforeJson
                canUndoSync = true
            }
            let locked = session.lockVerifiedClips()
            if locked > 0 {
                snapshot = session.snapshot()
                rebuildDerivedStats()
                runSyncInternal(
                    overrideMode: nil,
                    bannerOverridePrefix: "Incremental Sync (kept \(locked) locked)"
                )
                return
            }
        }
        runSyncInternal(overrideMode: nil, bannerOverridePrefix: nil)
    }

    /// Smart Re-Sync: locks all verified synchronized clips so their exact positions are preserved,
    /// then retries unmatched clips using Deep Bad Audio / 4-Band Reverb Rescue.
    public func retryUnmatchedClips() {
        guard !progress.isSyncing, !progress.isImporting, !derived.unmatchedClips.isEmpty else { return }
        if let beforeJson = try? session.serializeProjectJson() {
            undoSyncProjectJson = beforeJson
            canUndoSync = true
        }
        let locked = session.lockVerifiedClips()
        snapshot = session.snapshot()
        rebuildDerivedStats()
        runSyncInternal(
            overrideMode: .deepBadAudio,
            bannerOverridePrefix: "Smart Re-Sync (kept \(locked) locked)"
        )
    }

    /// Restores the timeline snapshot from immediately before the last synchronization pass.
    public func undoLastSync() {
        guard !progress.isSyncing, let json = undoSyncProjectJson else { return }
        do {
            try session.restoreProjectJson(json: json)
            snapshot = session.snapshot()
            undoSyncProjectJson = nil
            canUndoSync = false
            rebuildDerivedStats()
            zoomToFitTimeline()
            scheduleBackgroundAutosave()
            statusBanner = "Restored previous synchronization state."
        } catch {
            statusBanner = "Unable to undo sync: \(error.localizedDescription)"
        }
    }

    private func runSyncInternal(overrideMode: FfiSyncMode?, bannerOverridePrefix: String?) {
        guard !progress.isSyncing, !progress.isImporting, !snapshot.clips.isEmpty else { return }
        if !derived.hasCompletedSync {
            preSyncClipOffsets = Dictionary(
                uniqueKeysWithValues: snapshot.clips.map { ($0.id, $0.timelineOffsetSeconds) }
            )
        }
        if overrideMode == nil, let beforeJson = try? session.serializeProjectJson() {
            undoSyncProjectJson = beforeJson
            canUndoSync = true
        }

        progress.beginSync(totalClips: UInt32(snapshot.clips.count))

        let activeSession = session
        let activeMode = overrideMode ?? syncMode
        let savedUserMode = syncMode
        activeSession.setSyncMode(mode: activeMode)
        activeSession.setTimecodeSyncPolicy(policy: timecodeSyncPolicy)
        activeSession.setClipOrderPolicy(policy: clipOrderPolicy)
        let activeDecoder = decoder
        let vmRef = WeakViewModelBox(self)

        let listener = ProgressForwarder { prog in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let vm = vmRef.value, vm.progress.isSyncing else { return }
                    let label: String
                    switch prog.phase {
                    case .ingesting: label = "Decoding & Fingerprinting"
                    case .indexing: label = "Matching Acoustic Landmarks"
                    case .fineAligning:
                        label = activeMode == .deepBadAudio
                            ? "Aligning (Bad Audio Rescue)"
                            : "Fine-Aligning (GCC-PHAT)"
                    case .rescuing: label = "4-Band Reverb & Onset Rescue"
                    case .solving: label = "Solving Global Timeline"
                    case .complete: label = "Complete"
                    }
                    vm.progress.updateSyncPhase(label: label, completed: prog.completed, total: prog.total)
                }
            }
        }

        // Dedicated GCD OS thread (never Swift cooperative pool) so Rayon + AVFoundation never deadlock.
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let metrics = try activeSession.runSync(decoder: activeDecoder, progress: listener)
                if overrideMode != nil {
                    activeSession.setSyncMode(mode: savedUserMode)
                }
                let newSnapshot = activeSession.snapshot()
                let meta = Self.collectPostLoadMetadata(session: activeSession, snapshot: newSnapshot)

                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let vm = vmRef.value else { return }
                        vm.snapshot = newSnapshot
                        vm.mipmaps = meta.mipmaps
                        vm.offlineClipIds = meta.offlineClipIds
                        vm.cachedTotalMediaBytes = meta.totalMediaBytes
                        vm.lastMetrics = metrics
                        vm.rebuildDerivedStats()
                        vm.zoomToFitTimeline()
                        vm.hasUnsavedChanges = true
                        vm.scheduleBackgroundAutosave()

                        let totalStr = Self.formatDurationMs(metrics.totalMs)
                        let cacheNote = metrics.cacheHits > 0 ? " • \(metrics.cacheHits) cached" : ""
                        let prefix = bannerOverridePrefix.map { "\($0) — " } ?? ""
                        vm.progress.finishSync(
                            summary: "\(prefix)Synced \(metrics.syncedClips)/\(newSnapshot.clips.count) clips across \(metrics.islandsFound) group(s) in \(totalStr)\(cacheNote)"
                        )

                        if metrics.driftWarnings > 0 {
                            vm.statusBanner = "⚠️ \(metrics.driftWarnings) clip(s) flagged with clock drift — see Issues log or choose Drift Fix on Export."
                        } else if metrics.unmatchedClips > 0 {
                            vm.statusBanner = "\(metrics.unmatchedClips) unmatched clip(s) — click Retry Unmatched or open Sync Log."
                        } else if !vm.derived.lowConfidenceClips.isEmpty {
                            vm.statusBanner = "Spot-check \(vm.derived.lowConfidenceClips.count) clip(s) rescued via 4-Band Reverb Rescue."
                        } else {
                            vm.statusBanner = "All \(metrics.syncedClips) clips locked cleanly — click Export."
                        }

                        // Background 2 GB disk cache cap so cached PCM/mipmaps never grow unbounded
                        vm.pruneDiskCacheInBackground(session: activeSession)
                    }
                }
            } catch {
                if overrideMode != nil {
                    activeSession.setSyncMode(mode: savedUserMode)
                }
                let message = error.localizedDescription
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let vm = vmRef.value else { return }
                        vm.progress.stopSync(message: "Sync stopped: \(message)")
                    }
                }
            }
        }
    }

    public func cancelSync() {
        session.cancelSync()
    }

    public func cancelImport() {
        guard progress.isImporting else { return }
        importGeneration &+= 1
        session.cancelSync()
        progress.isImporting = false
        progress.progressText = "Ready"
        statusBanner = "Media import cancelled."
    }

    // MARK: - Disk Cache Management (2 GB Cap + User-Triggered Clear)

    private func pruneDiskCacheInBackground(session activeSession: SyncSession) {
        let vmRef = WeakViewModelBox(self)
        let cap = Self.diskCacheCapBytes
        DispatchQueue.global(qos: .utility).async {
            _ = try? activeSession.pruneCache(maxBytes: cap)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let vm = vmRef.value else { return }
                    Task {
                        await vm.refreshDiskCacheSizeAsync()
                    }
                }
            }
        }
    }

    public func refreshDiskCacheSizeAsync() async {
        guard let dir = cacheDirectory else {
            diskCacheSizeText = "Disabled"
            return
        }
        let bytes = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: Self.calculateDirectoryBytes(at: dir))
            }
        }
        if bytes == 0 {
            diskCacheSizeText = "Empty"
        } else {
            diskCacheSizeText = ByteCountFormatter.string(
                fromByteCount: Int64(min(bytes, UInt64(Int64.max))),
                countStyle: .file
            )
        }
    }

    public func clearDiskCacheAsync() async {
        let activeSession = session
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .utility).async {
                _ = try? activeSession.pruneCache(maxBytes: 0)
                continuation.resume()
            }
        }
        await refreshDiskCacheSizeAsync()
        statusBanner = "Cleared ResolveSync audio & waveform disk cache."
    }

    // MARK: - Resolve Studio Bridge & Non-Blocking 4-Format Exports

    public func refreshResolveStatus() {
        guard !isCheckingResolve else { return }
        isCheckingResolve = true
        resolveStatusText = "Resolve Studio: Checking..."
        Task {
            defer { isCheckingResolve = false }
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
        guard !isResolveBridgeBusy, !progress.isSyncing else { return }
        isResolveBridgeBusy = true
        progress.isImporting = true
        progress.progressText = "Pulling timeline from Resolve Studio..."
        let cacheDir = cacheDirectory

        Task {
            defer {
                isResolveBridgeBusy = false
                progress.isImporting = false
                if !progress.isSyncing {
                    progress.progressText = "Ready"
                }
            }
            let tmp = FileManager.default.temporaryDirectory
                .appendingPathComponent("resolve_pull_\(UUID().uuidString).fcpxml")
            defer { try? FileManager.default.removeItem(at: tmp) }

            do {
                let res = try await resolveBridge.pullTimeline(to: tmp)
                guard res.ok, let fcpxmlPath = res.fcpxmlPath else {
                    statusBanner = res.error ?? "Failed to pull timeline from Resolve Studio."
                    return
                }

                let (imported, snap, meta) = try await withCheckedThrowingContinuation {
                    (continuation: CheckedContinuation<(SyncSession, FfiProjectSnapshot, PostLoadMetadata), Error>) in
                    DispatchQueue.global(qos: .userInitiated).async {
                        do {
                            let s = try SyncSession.importTimeline(timelinePath: fcpxmlPath, cacheDir: cacheDir)
                            let sn = s.snapshot()
                            let md = Self.collectPostLoadMetadata(session: s, snapshot: sn)
                            continuation.resume(returning: (s, sn, md))
                        } catch {
                            continuation.resume(throwing: error)
                        }
                    }
                }

                replaceSession(imported, snapshot: snap, metadata: meta, projectURL: nil, sourceURL: nil)
                hasUnsavedChanges = true
                statusBanner = "Pulled '\(res.timelineName ?? "Timeline")' from Resolve Studio (\(snap.clips.count) clips)."
            } catch {
                statusBanner = "Resolve pull failed: \(error.localizedDescription)"
            }
        }
    }

    public func pushToResolveStudio() {
        guard !isResolveBridgeBusy, !progress.isSyncing, !snapshot.clips.isEmpty else { return }
        isResolveBridgeBusy = true
        progress.isExporting = true
        let activeSession = session
        let ver = exportConfig.fcpxmlVersion
        let cleanup = exportConfig.cleanupOptions
        let currentSnap = snapshot
        let timelineName = "\(currentSnap.name) (Synced)"

        Task {
            defer {
                isResolveBridgeBusy = false
                progress.isExporting = false
            }
            let tmp = FileManager.default.temporaryDirectory
                .appendingPathComponent("resolve_push_\(UUID().uuidString).fcpxml")
            defer { try? FileManager.default.removeItem(at: tmp) }

            do {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    DispatchQueue.global(qos: .userInitiated).async {
                        do {
                            try Self.writeFcpxml(
                                session: activeSession,
                                to: tmp,
                                version: ver,
                                timelineMode: .stackedTimeline,
                                applyDriftCorrection: false,
                                primaryVideoTrackId: nil,
                                masterAudioTrackId: nil,
                                snapshot: currentSnap,
                                cleanup: cleanup
                            )
                            continuation.resume()
                        } catch {
                            continuation.resume(throwing: error)
                        }
                    }
                }
                let res = try await resolveBridge.pushTimeline(fcpxmlURL: tmp, timelineName: timelineName)
                if res.ok {
                    statusBanner = "Pushed '\(res.timelineName ?? timelineName)' to Resolve Studio (\(res.videoTracks ?? 0)V / \(res.audioTracks ?? 0)A)."
                } else {
                    statusBanner = res.error ?? "Resolve rejected synced timeline import."
                }
            } catch {
                statusBanner = "Resolve push failed: \(error.localizedDescription)"
            }
        }
    }

    public func validateExportPreflight(format: ExportFormat) -> FfiExportValidationReport {
        let key: String
        switch format {
        case .xmeml: key = "xmeml"
        case .fcpxml: key = "fcpxml"
        case .otio: key = "otio"
        case .aaf: key = "aaf"
        case .auto: key = "otio"
        }
        let report = session.validateExportPreflight(format: key)
        lastExportValidationSummary = "\(key.uppercased()): \(report.summary)"
        return report
    }

    /// Exports directly to `exportConfig.outputURL` off `@MainActor` so long WAV-baking
    /// or AAF conversions never freeze the UI. Returns all successfully written URLs.
    public func performConfiguredExportAsync() async throws -> [URL] {
        let targetFormat = exportConfig.resolvedSingleFormat
        let ver = exportConfig.fcpxmlVersion
        let tlMode = exportConfig.fcpxmlTimelineMode
        let applyTimeMapDrift = exportConfig.applyFcpxmlTimeMapDrift
        let primaryCamId = exportConfig.primaryVideoTrackId
        let masterAudId = exportConfig.masterAudioTrackId
        let cleanup = exportConfig.cleanupOptions
        let currentSnap = snapshot
        let activeSession = session
        let aafSvc = aafService
        let dest = exportConfig.outputURL(fallbackTimelineName: currentSnap.name, overrideFormat: targetFormat)

        progress.isExporting = true
        defer { progress.isExporting = false }

        let (exportedURLs, succeededFormats, bannerMsg, validationNote, firstError): ([URL], [ExportFormat], String, String, Error?) =
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    var okURLs: [URL] = []
                    var okFormats: [ExportFormat] = []
                    var firstErr: Error? = nil

                    let width = currentSnap.width ?? 1920
                    let height = currentSnap.height ?? 1080
                    let startTc = currentSnap.startTimecodeSeconds ?? 3600.0
                    let dropFrame = currentSnap.dropFrame ?? false

                    do {
                        try FileManager.default.createDirectory(
                            at: dest.deletingLastPathComponent(),
                            withIntermediateDirectories: true
                        )
                        switch targetFormat {
                        case .otio:
                            try activeSession.exportOtioToFile(
                                outPath: dest.path,
                                startTimecodeSeconds: startTc,
                                includeMarkers: true,
                                cleanup: cleanup
                            )
                        case .fcpxml:
                            try Self.writeFcpxml(
                                session: activeSession,
                                to: dest,
                                version: ver,
                                timelineMode: tlMode,
                                applyDriftCorrection: applyTimeMapDrift,
                                primaryVideoTrackId: primaryCamId,
                                masterAudioTrackId: masterAudId,
                                snapshot: currentSnap,
                                cleanup: cleanup
                            )
                        case .xmeml:
                            try activeSession.exportXmemlToFile(
                                outPath: dest.path,
                                width: width,
                                height: height,
                                startTimecodeSeconds: startTc,
                                dropFrame: dropFrame,
                                cleanup: cleanup
                            )
                        case .aaf:
                            if activeSession.hasAmwaAafSdk() {
                                try activeSession.exportLinkedAafToFile(
                                    outPath: dest.path,
                                    includeVideo: true,
                                    cleanup: cleanup
                                )
                            } else {
                                let tmpPlan = FileManager.default.temporaryDirectory
                                    .appendingPathComponent("resolvesync_aaf_plan_\(UUID().uuidString).json")
                                defer { try? FileManager.default.removeItem(at: tmpPlan) }
                                try activeSession.exportAafPlanToFile(
                                    outPath: tmpPlan.path,
                                    includeVideo: true,
                                    cleanup: cleanup
                                )
                                _ = try aafSvc.exportLinkedAaf(fromPlanFile: tmpPlan, to: dest)
                            }
                        case .auto:
                            break
                        }
                        okURLs.append(dest)
                        okFormats.append(targetFormat)
                    } catch {
                        firstErr = error
                    }

                    let msg: String
                    let valNote: String
                    if let okDest = okURLs.first, firstErr == nil {
                        if targetFormat == .fcpxml {
                            let modeLabel: String
                            switch tlMode {
                            case .stackedTimeline: modeLabel = "Timeline"
                            case .nativeMulticam: modeLabel = "Native Multicam"
                            case .bothTimelineAndMulticam: modeLabel = "Timeline + Multicam"
                            }
                            msg = "Exported \(okDest.lastPathComponent) (FCPXML v\(ExportConfiguration.fcpxmlVersionLabel(ver)) · \(modeLabel))"
                            valNote = "FCPXML v\(ExportConfiguration.fcpxmlVersionLabel(ver)) (\(modeLabel)): PASSED"
                        } else {
                            msg = "Exported \(okDest.lastPathComponent)"
                            valNote = "\(targetFormat.fileExtension.uppercased()): PASSED"
                        }
                    } else {
                        let reason = firstErr?.localizedDescription ?? "Unknown export error"
                        msg = "Export failed — \(reason)"
                        valNote = "\(targetFormat.fileExtension.uppercased()): FAILED (\(AVFoundationMediaDecoder.redactPaths(in: reason)))"
                    }
                    continuation.resume(returning: (okURLs, okFormats, msg, valNote, firstErr))
                }
            }

        lastExportValidationSummary = validationNote
        // Save export format preference ONLY after a successful validated export.
        if let firstOk = succeededFormats.first {
            exportConfig.recordSuccessfulExport(format: firstOk)
        }
        statusBanner = bannerMsg
        if exportedURLs.isEmpty, let err = firstError {
            throw err
        }
        return exportedURLs
    }

    private nonisolated static func writeFcpxml(
        session: SyncSession,
        to url: URL,
        version: FfiFcpXmlVersion,
        timelineMode: FfiFcpXmlTimelineMode,
        applyDriftCorrection: Bool,
        primaryVideoTrackId: UInt32?,
        masterAudioTrackId: UInt32?,
        snapshot: FfiProjectSnapshot,
        cleanup: FfiExportCleanupOptions
    ) throws {
        let opts = FfiFcpXmlExportOptions(
            version: version,
            eventName: snapshot.name.isEmpty ? "Synced Multicam" : snapshot.name,
            width: snapshot.width ?? 1920,
            height: snapshot.height ?? 1080,
            startTimecodeSeconds: snapshot.startTimecodeSeconds ?? 3600.0,
            dropFrame: snapshot.dropFrame ?? false,
            timelineMode: timelineMode,
            applyDriftCorrection: applyDriftCorrection,
            includeIslandMarkers: true,
            includeDriftMarkers: true,
            includeUnmatchedMarkers: true,
            cleanup: cleanup,
            primaryVideoTrackId: primaryVideoTrackId,
            masterAudioTrackId: masterAudioTrackId
        )
        try session.exportFcpxmlToFile(outPath: url.path, opts: opts)
    }

    public func reportStatusBanner(_ message: String?) {
        statusBanner = message
    }

    // MARK: - Non-Blocking Project Save / Open / Recent / Relink

    public func saveCurrentProjectIfBoundAsync() async -> Bool {
        guard let url = currentProjectURL else { return false }
        return await saveProjectAsync(to: url)
    }

    @discardableResult
    public func saveProjectAsync(to url: URL) async -> Bool {
        let uiState = WorkspaceUIState(
            videoTrackHeight: Double(videoTrackHeight),
            audioTrackHeight: Double(audioTrackHeight),
            customTrackHeights: Dictionary(uniqueKeysWithValues: customTrackHeights.map { (String($0.key), Double($0.value)) }),
            pixelsPerSecond: Double(pixelsPerSecond)
        )
        let activeSession = session
        let stem = url.deletingPathExtension().lastPathComponent

        do {
            let updatedSnap = try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<FfiProjectSnapshot, Error>) in
                DispatchQueue.global(qos: .userInitiated).async {
                    do {
                        if let encoded = try? JSONEncoder().encode(uiState),
                           let jsonStr = String(data: encoded, encoding: .utf8)
                        {
                            activeSession.setUiStateJson(json: jsonStr)
                        }
                        if !stem.isEmpty {
                            activeSession.setProjectName(name: stem)
                        }
                        try activeSession.saveProject(projectPath: url.path)
                        continuation.resume(returning: activeSession.snapshot())
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
            snapshot = updatedSnap
            rebuildDerivedStats()
            currentProjectURL = url
            hasUnsavedChanges = false
            clearAutosaveRecovery()
            recentProjectURLs = RecentProjectsStore.record(url, current: recentProjectURLs)
            statusBanner = "Saved \(url.lastPathComponent)"
            return true
        } catch {
            statusBanner = "Failed to save project: \(error.localizedDescription)"
            return false
        }
    }

    public func openProjectAsync(from url: URL) {
        if progress.isSyncing {
            session.cancelSync()
        }
        importGeneration &+= 1
        let gen = importGeneration
        progress.isImporting = true
        progress.progressText = "Opening \(url.lastPathComponent)..."
        let cacheDir = cacheDirectory
        let vmRef = WeakViewModelBox(self)

        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let loaded = try SyncSession.openProject(projectPath: url.path, cacheDir: cacheDir)
                let snap = loaded.snapshot()
                let meta = Self.collectPostLoadMetadata(session: loaded, snapshot: snap)
                let uiStateJson = loaded.getUiStateJson()

                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let vm = vmRef.value, vm.importGeneration == gen else { return }
                        vm.replaceSession(loaded, snapshot: snap, metadata: meta, projectURL: url, sourceURL: nil)
                        vm.recentProjectURLs = RecentProjectsStore.record(url, current: vm.recentProjectURLs)

                        if let jsonStr = uiStateJson,
                           let data = jsonStr.data(using: .utf8),
                           let ui = try? JSONDecoder().decode(WorkspaceUIState.self, from: data)
                        {
                            vm.videoTrackHeight = TimelineLayout.clampHeight(CGFloat(ui.videoTrackHeight))
                            vm.audioTrackHeight = TimelineLayout.clampHeight(CGFloat(ui.audioTrackHeight))
                            var restoredHeights: [UInt32: CGFloat] = [:]
                            for (k, v) in ui.customTrackHeights {
                                if let tid = UInt32(k) {
                                    restoredHeights[tid] = TimelineLayout.clampHeight(CGFloat(v))
                                }
                            }
                            vm.customTrackHeights = restoredHeights
                            vm.rebuildDerivedStats()
                            vm.pixelsPerSecond = max(
                                vm.minPixelsPerSecond,
                                min(vm.maxPixelsPerSecond, CGFloat(ui.pixelsPerSecond))
                            )
                        }

                        vm.progress.isImporting = false
                        vm.progress.progressText = "Ready"
                        vm.hasUnsavedChanges = false
                        if meta.offlineClipIds.isEmpty {
                            vm.statusBanner = "Opened \(url.lastPathComponent) (\(snap.tracks.count) tracks, \(snap.clips.count) clips)"
                        } else {
                            vm.statusBanner = "Opened \(url.lastPathComponent) — \(meta.offlineClipIds.count) clip(s) offline. Use File → Relink Media Folder."
                        }
                    }
                }
            } catch {
                let msg = error.localizedDescription
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let vm = vmRef.value, vm.importGeneration == gen else { return }
                        vm.progress.isImporting = false
                        vm.progress.progressText = "Ready"
                        vm.statusBanner = "Failed to open \(url.lastPathComponent): \(msg)"
                    }
                }
            }
        }
    }

    public func relinkMediaFolderAsync(at url: URL) {
        guard !progress.isSyncing else { return }
        let activeSession = session
        let vmRef = WeakViewModelBox(self)
        progress.isImporting = true
        progress.progressText = "Relinking media from \(url.lastPathComponent)..."

        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let count = try activeSession.relinkMediaFolder(folderPath: url.path)
                let snap = activeSession.snapshot()
                let meta = Self.collectPostLoadMetadata(session: activeSession, snapshot: snap)

                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let vm = vmRef.value else { return }
                        vm.progress.isImporting = false
                        vm.progress.progressText = "Ready"
                        vm.snapshot = snap
                        vm.mipmaps = meta.mipmaps
                        vm.offlineClipIds = meta.offlineClipIds
                        vm.cachedTotalMediaBytes = meta.totalMediaBytes
                        vm.rebuildDerivedStats()
                        if count > 0 {
                            vm.hasUnsavedChanges = true
                            vm.statusBanner = "Relinked \(count) offline clip(s) from \(url.lastPathComponent)."
                        } else {
                            vm.statusBanner = "No matching offline filenames found in \(url.lastPathComponent)."
                        }
                    }
                }
            } catch {
                let msg = error.localizedDescription
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let vm = vmRef.value else { return }
                        vm.progress.isImporting = false
                        vm.progress.progressText = "Ready"
                        vm.statusBanner = "Relink failed: \(msg)"
                    }
                }
            }
        }
    }

    public func clearRecentProjects() {
        recentProjectURLs = []
        RecentProjectsStore.clear()
    }

    // MARK: - Internal Helpers

    private func replaceSession(
        _ nextSession: SyncSession,
        snapshot nextSnapshot: FfiProjectSnapshot,
        metadata: PostLoadMetadata,
        projectURL: URL?,
        sourceURL: URL?
    ) {
        session = nextSession
        snapshot = nextSnapshot
        mipmaps = metadata.mipmaps
        offlineClipIds = metadata.offlineClipIds
        cachedTotalMediaBytes = metadata.totalMediaBytes

        syncMode = nextSession.getSyncMode()
        timecodeSyncPolicy = nextSession.getTimecodeSyncPolicy()
        clipOrderPolicy = nextSession.getClipOrderPolicy()
        currentProjectURL = projectURL
        sourceTimelineURL = sourceURL
        hasUnsavedChanges = false
        if selectedClipId != nil {
            selectedClipId = nil
            selectionRevision &+= 1
        }
        customTrackHeights.removeAll()
        preSyncClipOffsets = nil
        exportConfig.prefill(
            from: sourceURL ?? projectURL,
            timelineName: nextSnapshot.name,
            importedFormat: nextSnapshot.importedFormat,
            importedFormatVersion: nextSnapshot.importedFormatVersion
        )
        if trackHeightPreset == .fillWindow && !nextSnapshot.tracks.isEmpty {
            applyFillWindowHeights()
        }
        rebuildDerivedStats()
        if !nextSnapshot.clips.isEmpty {
            zoomToFitTimeline()
        }
    }

    /// Loads cached waveform mipmaps (deduplicated by `contentHash`), checks offline files
    /// (deduplicated by path), and sums media file sizes off `@MainActor`.
    private nonisolated static func collectPostLoadMetadata(
        session: SyncSession,
        snapshot: FfiProjectSnapshot
    ) -> PostLoadMetadata {
        var mipmapsByHash: [String: FfiWaveformMipmaps] = [:]
        var loadedMipmaps: [UInt32: FfiWaveformMipmaps] = [:]
        loadedMipmaps.reserveCapacity(snapshot.clips.count)

        var offline: Set<UInt32> = []
        var pathExistsCache: [String: Bool] = [:]
        var seenMediaPaths: Set<String> = []
        var totalBytes: UInt64 = 0
        let fm = FileManager.default

        for clip in snapshot.clips {
            let hash = clip.contentHash
            if !hash.isEmpty {
                if let cached = mipmapsByHash[hash] {
                    loadedMipmaps[clip.id] = cached
                } else if let mm = try? session.loadWaveformMipmaps(clipId: clip.id) {
                    mipmapsByHash[hash] = mm
                    loadedMipmaps[clip.id] = mm
                }
            } else if let mm = try? session.loadWaveformMipmaps(clipId: clip.id) {
                loadedMipmaps[clip.id] = mm
            }

            let path = clip.media.path
            let exists: Bool
            if let cached = pathExistsCache[path] {
                exists = cached
            } else {
                let ok = fm.fileExists(atPath: path)
                pathExistsCache[path] = ok
                exists = ok
            }
            if !exists {
                offline.insert(clip.id)
            }

            if seenMediaPaths.insert(path).inserted {
                if clip.media.fileSize > 0 {
                    totalBytes &+= clip.media.fileSize
                } else if exists,
                          let attrs = try? fm.attributesOfItem(atPath: path),
                          let sz = (attrs[.size] as? NSNumber)?.uint64Value
                {
                    totalBytes &+= sz
                }
            }
        }

        return PostLoadMetadata(
            mipmaps: loadedMipmaps,
            offlineClipIds: offline,
            totalMediaBytes: totalBytes
        )
    }

    private nonisolated static func calculateDirectoryBytes(at path: String) -> UInt64 {
        let fm = FileManager.default
        let rootURL = URL(fileURLWithPath: path, isDirectory: true)
        guard let enumerator = fm.enumerator(
            at: rootURL,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return 0
        }
        var total: UInt64 = 0
        for case let fileURL as URL in enumerator {
            guard let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true,
                  let sz = values.fileSize,
                  sz > 0
            else {
                continue
            }
            total &+= UInt64(sz)
        }
        return total
    }
}
