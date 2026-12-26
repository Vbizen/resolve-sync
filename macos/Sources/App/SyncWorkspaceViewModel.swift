import AppKit
import AVFoundation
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
/// track heights, mute/solo, zoom, and playhead. Legacy fields remain optional for compatibility.
private struct WorkspaceUIState: Codable {
    var mutedTrackIds: [UInt32] = []
    var soloedTrackIds: [UInt32] = []
    var masterVolume: Float = 1.0
    var videoTrackHeight: Double = 68.0
    var audioTrackHeight: Double = 58.0
    var customTrackHeights: [String: Double] = [:]
    var pixelsPerSecond: Double = 14.0
    var playheadSeconds: Double = 0.0
    var followPlayhead: Bool = true
    var snapToFrames: Bool = true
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

/// Main view model orchestrating the Rust `SyncSession`,
/// native `AVFoundationMediaDecoder`, hybrid `MultiTrackAudioEngine`,
/// lossless Undo/Redo, `.syncproj` persistence, offline media relinking,
/// bundled binary `.aaf` export, and DaVinci Resolve Studio bridge.
@MainActor
@Observable
public final class SyncWorkspaceViewModel {
    private static let recentProjectsDefaultsKey = "com.resolvesync.recentProjects"
    private static let fcpxmlVersionDefaultsKey = "com.resolvesync.fcpxmlVersion"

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

    // Document & Offline Media State
    public private(set) var currentProjectURL: URL? = nil
    public private(set) var hasUnsavedChanges: Bool = false
    public private(set) var recentProjectURLs: [URL] = []
    public private(set) var offlineClipIds: Set<UInt32> = []

    // Auto-FPS Detection State
    public private(set) var isAutoFps: Bool = true
    public private(set) var detectedClipFrameRates: [FfiFrameRate] = []
    private var hasManualFpsOverride: Bool = false
    private var preSyncClipOffsets: [UInt32: Double]? = nil

    // Timeline Layout, Heights & Navigation
    public var videoTrackHeight: CGFloat = TrackHeightPreset.medium.videoHeight
    public var audioTrackHeight: CGFloat = TrackHeightPreset.medium.audioHeight
    public var customTrackHeights: [UInt32: CGFloat] = [:]
    public var timelineVerticalScrollY: CGFloat = 0.0
    public var externalVerticalScrollY: CGFloat? = nil
    public var timelineViewportWidth: CGFloat = 960.0

    public var playheadSeconds: Double = 0.0
    public var pixelsPerSecond: CGFloat = 14.0
    public var selectedClipIds: Set<UInt32> = []
    public var selectedClipId: UInt32? = nil
    public var isPlaying: Bool = false
    public var followPlayhead: Bool = true
    public var snapToFrames: Bool = true
    public var showInspector: Bool = false
    public var showUnmatchedDrawer: Bool = false
    public var showExportSheet: Bool = false
    public var renamingTrackId: UInt32? = nil
    public var renameTrackDraft: String = ""

    // Export Sheet State
    public var exportTargetNle: ExportTargetNle = .resolve
    public var exportFormat: ExportFormat = .otio
    public var unmatchedExportMode: FfiUnmatchedExportMode = .keepOnTrack
    /// Defaults to OFF so DaVinci Resolve never wraps clips in Compound Clips via FCPXML `<timeMap>`.
    public var applyDriftCorrectionOnExport: Bool = false
    public var fcpxmlVersion: FfiFcpXmlVersion = SyncWorkspaceViewModel.loadSavedFcpxmlVersion() {
        didSet {
            UserDefaults.standard.set(Self.fcpxmlVersionLabel(fcpxmlVersion), forKey: Self.fcpxmlVersionDefaultsKey)
        }
    }
    public var syncMode: FfiSyncMode = .normal {
        didSet {
            session.setSyncMode(mode: syncMode)
        }
    }
    public var timecodeSyncPolicy: FfiTimecodeSyncPolicy = .auto {
        didSet {
            session.setTimecodeSyncPolicy(policy: timecodeSyncPolicy)
        }
    }
    public var scrollToRequest: (id: UUID, seconds: Double)?

    public func selectExportTargetNle(_ target: ExportTargetNle) {
        exportTargetNle = target
        exportFormat = target.defaultFormat
        if target == .fcp {
            fcpxmlVersion = .v113
        }
    }

    public let audioEngine = MultiTrackAudioEngine()

    private var session: SyncSession
    private let decoder = AVFoundationMediaDecoder()
    private let resolveBridge = ResolveBridgeService()
    private let aafExporter = AafExportService()
    private let cacheDirectory: String
    private var undoStack: [String] = []
    private var redoStack: [String] = []
    private var pendingImportBatches: [(urls: [URL], defaultKind: FfiTrackKind)] = []
    private var syncTimer: Timer?
    private var syncStartDate: Date?
    private var activeSyncPhaseLabel: String = "Starting sync..."
    private var activeSyncCompleted: UInt32 = 0
    private var activeSyncTotal: UInt32 = 0

    public var canUndo: Bool { !undoStack.isEmpty }
    public var canRedo: Bool { !redoStack.isEmpty }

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
        let base = currentProjectURL?.deletingPathExtension().lastPathComponent ?? snapshot.name
        return hasUnsavedChanges ? "\(base) — Edited" : base
    }

    public var timelineLayoutResult: (rows: [TimelineTrackRow], dividerY: CGFloat?, totalContentHeight: CGFloat) {
        TimelineLayout.computeRows(
            snapshot: snapshot,
            videoHeight: videoTrackHeight,
            audioHeight: audioTrackHeight,
            customHeights: customTrackHeights
        )
    }

    public var dimmedTrackIds: Set<UInt32> {
        var dimmed: Set<UInt32> = []
        for track in snapshot.tracks {
            if audioEngine.isTrackMuted(track.id) {
                dimmed.insert(track.id)
            }
        }
        return dimmed
    }

    public var allCameraScratchMutedOnExport: Bool {
        let cams = snapshot.tracks.filter { $0.kind == .camera }
        return !cams.isEmpty && cams.allSatisfy(\.muteScratchAudioOnExport)
    }

    public var unmatchedClips: [FfiClip] {
        snapshot.clips.filter { $0.status == .unmatched }
    }

    public var selectedClip: FfiClip? {
        guard let cid = selectedClipId else { return nil }
        return snapshot.clips.first(where: { $0.id == cid })
    }

    public var canExport: Bool { true }

    public var hasAmwaAafSdk: Bool {
        session.hasAmwaAafSdk()
    }

    public var frameDurationSeconds: Double {
        Self.frameDurationSeconds(for: snapshot.timelineFps)
    }

    public static func frameDurationSeconds(for fps: FfiFrameRate) -> Double {
        switch fps {
        case .fps23976: return 1001.0 / 24_000.0
        case .fps24: return 1.0 / 24.0
        case .fps25: return 1.0 / 25.0
        case .fps2997: return 1001.0 / 30_000.0
        case .fps30: return 1.0 / 30.0
        case .fps50: return 1.0 / 50.0
        case .fps5994: return 1001.0 / 60_000.0
        case .fps60: return 1.0 / 60.0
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

    public static func fpsNumericValue(_ fps: FfiFrameRate) -> Double {
        switch fps {
        case .fps23976: return 24_000.0 / 1001.0
        case .fps24: return 24.0
        case .fps25: return 25.0
        case .fps2997: return 30_000.0 / 1001.0
        case .fps30: return 30.0
        case .fps50: return 50.0
        case .fps5994: return 60_000.0 / 1001.0
        case .fps60: return 60.0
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

    public var formattedPlayheadTimecode: String {
        TimelineLayout.formatTimecode(seconds: playheadSeconds, fps: snapshot.timelineFps)
    }

    public var timelineDurationSeconds: Double {
        let maxEnd = snapshot.clips
            .map { $0.timelineOffsetSeconds + $0.media.durationSeconds }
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

    public init() {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
        let appCache = caches.appendingPathComponent("com.resolvesync.app/cache", isDirectory: true)
        self.cacheDirectory = appCache.path

        let initialSession = try! SyncSession(name: "Untitled Shoot", fps: .fps23976, cacheDir: appCache.path)
        self.session = initialSession
        self.snapshot = initialSession.snapshot()
        self.recentProjectURLs = Self.loadRecentProjects()

        audioEngine.onPlayheadTick = { [weak self] t in
            guard let self else { return }
            self.playheadSeconds = t
        }

        audioEngine.onPlaybackEnded = { [weak self] in
            guard let self else { return }
            self.isPlaying = false
        }
    }

    // MARK: - Preview Track Controls (Audio Mute / Solo)

    public func toggleTrackMuted(trackId: UInt32) {
        let next = !audioEngine.isTrackMuted(trackId)
        audioEngine.setTrackMuted(trackId, muted: next)
        markEdited()
    }

    public func toggleTrackSoloed(trackId: UInt32) {
        let next = !audioEngine.isTrackSoloed(trackId)
        audioEngine.setTrackSoloed(trackId, soloed: next)
        markEdited()
    }

    public func muteAllTracksExcept(trackId: UInt32) {
        audioEngine.muteAllTracksExcept(trackId, allTrackIds: snapshot.tracks.map(\.id))
        markEdited()
    }

    public func unmuteAllTracks() {
        audioEngine.unmuteAllTracks()
        markEdited()
    }

    // MARK: - Track Height Controls

    public func applyHeightPreset(_ preset: TrackHeightPreset) {
        videoTrackHeight = preset.videoHeight
        audioTrackHeight = preset.audioHeight
        customTrackHeights.removeAll()
        markEdited()
    }

    public func setCustomTrackHeight(_ trackId: UInt32, height: CGFloat) {
        customTrackHeights[trackId] = TimelineLayout.clampHeight(height)
        markEdited()
    }

    public func resetCustomTrackHeights() {
        customTrackHeights.removeAll()
        markEdited()
    }

    // MARK: - Track Editing (Rename, Reorder, Lock All, Delete, Export Mute)

    public func beginRenameTrack(_ trackId: UInt32) {
        guard let track = snapshot.tracks.first(where: { $0.id == trackId }) else { return }
        renamingTrackId = trackId
        renameTrackDraft = track.name
    }

    public func commitRenameTrack() {
        guard let tid = renamingTrackId else { return }
        let trimmed = renameTrackDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        renamingTrackId = nil
        guard !trimmed.isEmpty else { return }
        pushUndoSnapshot()
        try? session.renameTrack(trackId: tid, newName: trimmed)
        snapshot = session.snapshot()
        markEdited()
    }

    public func canMoveTrackVisually(_ trackId: UInt32, up: Bool) -> Bool {
        let rows = timelineLayoutResult.rows
        guard let idx = rows.firstIndex(where: { $0.id == trackId }) else { return false }
        let targetIdx = up ? idx - 1 : idx + 1
        guard targetIdx >= 0 && targetIdx < rows.count else { return false }
        return rows[targetIdx].track.kind == rows[idx].track.kind
    }

    public func moveTrackVisually(_ trackId: UInt32, up: Bool) {
        let rows = timelineLayoutResult.rows
        guard let idx = rows.firstIndex(where: { $0.id == trackId }) else { return }
        let targetIdx = up ? idx - 1 : idx + 1
        guard targetIdx >= 0 && targetIdx < rows.count else { return }
        let otherId = rows[targetIdx].id
        guard rows[targetIdx].track.kind == rows[idx].track.kind else { return }

        pushUndoSnapshot()
        try? session.swapTracks(trackA: trackId, trackB: otherId)

        // Swap per-track UI state (heights, mute, solo) to follow the moved track
        swapTrackUIState(trackId, otherId)
        snapshot = session.snapshot()
        markEdited()
    }

    public func deleteTrack(_ trackId: UInt32) {
        stopPlayback()
        pushUndoSnapshot()
        try? session.deleteTrack(trackId: trackId)
        customTrackHeights.removeValue(forKey: trackId)
        audioEngine.setTrackMuted(trackId, muted: false)
        audioEngine.setTrackSoloed(trackId, soloed: false)
        snapshot = session.snapshot()
        selectedClipIds.removeAll()
        selectedClipId = nil
        reloadMipmapsFromCache()
        recomputeOfflineClips()
        markEdited()
    }

    public func setTrackClipsLocked(_ trackId: UInt32, locked: Bool) {
        pushUndoSnapshot()
        _ = try? session.setTrackClipsLocked(trackId: trackId, locked: locked)
        snapshot = session.snapshot()
        markEdited()
    }

    public func selectAllClipsOnTrack(_ trackId: UInt32) {
        let clips = snapshot.clips.filter { $0.trackId == trackId }
        selectedClipIds = Set(clips.map(\.id))
        selectedClipId = clips.first?.id
    }

    public func jumpToFirstClipOnTrack(_ trackId: UInt32) {
        guard let first = snapshot.clips
            .filter({ $0.trackId == trackId })
            .min(by: { $0.timelineOffsetSeconds < $1.timelineOffsetSeconds })
        else { return }
        jumpToTime(first.timelineOffsetSeconds, selectClipId: first.id)
    }

    public func toggleScratchAudioMuteOnExport(trackId: UInt32) {
        guard let track = snapshot.tracks.first(where: { $0.id == trackId }) else { return }
        pushUndoSnapshot()
        try? session.setTrackMuteScratch(trackId: trackId, muted: !track.muteScratchAudioOnExport)
        snapshot = session.snapshot()
        markEdited()
    }

    public func toggleAllCameraScratchMuteOnExport() {
        let next = !allCameraScratchMutedOnExport
        pushUndoSnapshot()
        session.setAllCameraTracksMuteScratch(muted: next)
        snapshot = session.snapshot()
        markEdited()
    }

    private func swapTrackUIState(_ a: UInt32, _ b: UInt32) {
        let aMuted = audioEngine.isTrackMuted(a)
        let bMuted = audioEngine.isTrackMuted(b)
        audioEngine.setTrackMuted(a, muted: bMuted)
        audioEngine.setTrackMuted(b, muted: aMuted)

        let aSolo = audioEngine.isTrackSoloed(a)
        let bSolo = audioEngine.isTrackSoloed(b)
        audioEngine.setTrackSoloed(a, soloed: bSolo)
        audioEngine.setTrackSoloed(b, soloed: aSolo)

        let hA = customTrackHeights[a]
        let hB = customTrackHeights[b]
        customTrackHeights[a] = hB
        customTrackHeights[b] = hA
    }

    // MARK: - Selection, Multi-Clip Drag, Nudge, Lock & Undo/Redo

    public func updateSelection(clipIds: Set<UInt32>, primary: UInt32?) {
        selectedClipIds = clipIds
        selectedClipId = primary ?? clipIds.first
    }

    public func moveClips(_ updates: [UInt32: Double]) {
        for (cid, offset) in updates {
            try? session.setClipOffset(clipId: cid, offsetSeconds: max(0.0, offset))
        }
        snapshot = session.snapshot()
    }

    public func commitClipsDrag(_ changes: [UInt32: (old: Double, new: Double)]) {
        guard !changes.isEmpty else { return }
        // Temporarily revert to old offsets to record exact pre-drag undo state, then re-apply new offsets
        for (cid, pair) in changes {
            try? session.setClipOffset(clipId: cid, offsetSeconds: pair.old)
        }
        pushUndoSnapshot()
        for (cid, pair) in changes {
            try? session.setClipOffset(clipId: cid, offsetSeconds: pair.new)
        }
        snapshot = session.snapshot()
        markEdited()
    }

    public func nudgeSelectedClips(frames: Int) {
        let targets: Set<UInt32>
        if !selectedClipIds.isEmpty {
            targets = selectedClipIds
        } else if let cid = selectedClipId {
            targets = [cid]
        } else {
            return
        }
        let delta = Double(frames) * frameDurationSeconds
        pushUndoSnapshot()
        for clip in snapshot.clips where targets.contains(clip.id) {
            try? session.setClipOffset(
                clipId: clip.id,
                offsetSeconds: max(0.0, clip.timelineOffsetSeconds + delta)
            )
        }
        snapshot = session.snapshot()
        markEdited()
    }

    public func toggleLockClip(_ clipId: UInt32? = nil) {
        let targetId = clipId ?? selectedClipId
        guard let cid = targetId,
              let clip = snapshot.clips.first(where: { $0.id == cid })
        else { return }
        pushUndoSnapshot()
        try? session.setClipLocked(clipId: cid, locked: !clip.locked)
        snapshot = session.snapshot()
        markEdited()
    }

    public func handleClipContextAction(_ action: TimelineClipContextAction, onRequestBakeWav: (FfiClip) -> Void) {
        switch action {
        case .toggleLock(let cid):
            toggleLockClip(cid)
        case .nudge(let cid, let frames):
            if !selectedClipIds.contains(cid) {
                selectedClipIds = [cid]
                selectedClipId = cid
            }
            nudgeSelectedClips(frames: frames)
        case .jumpToStart(let cid):
            if let clip = snapshot.clips.first(where: { $0.id == cid }) {
                jumpToTime(clip.timelineOffsetSeconds, selectClipId: cid)
            }
        case .jumpToEnd(let cid):
            if let clip = snapshot.clips.first(where: { $0.id == cid }) {
                jumpToTime(clip.timelineOffsetSeconds + clip.media.durationSeconds, selectClipId: cid)
            }
        case .revealInFinder(let cid):
            if let clip = snapshot.clips.first(where: { $0.id == cid }) {
                let url = URL(fileURLWithPath: clip.media.path)
                if FileManager.default.fileExists(atPath: url.path) {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                } else {
                    statusBanner = "File offline: \(url.lastPathComponent) — use Relink Media Folder."
                }
            }
        case .showInfo(let cid):
            selectedClipId = cid
            selectedClipIds = [cid]
            showInspector = true
        case .bakeDriftedWav(let cid):
            if let clip = snapshot.clips.first(where: { $0.id == cid }) {
                onRequestBakeWav(clip)
            }
        }
    }

    private func pushUndoSnapshot() {
        if let json = try? session.serializeProjectJson() {
            undoStack.append(json)
            if undoStack.count > 40 {
                undoStack.removeFirst()
            }
            redoStack.removeAll()
        }
    }

    public func undo() {
        guard let prevJson = undoStack.popLast(),
              let currentJson = try? session.serializeProjectJson()
        else { return }
        redoStack.append(currentJson)
        try? session.restoreProjectJson(json: prevJson)
        snapshot = session.snapshot()
        reloadMipmapsFromCache()
        recomputeOfflineClips()
        markEdited()
    }

    public func redo() {
        guard let nextJson = redoStack.popLast(),
              let currentJson = try? session.serializeProjectJson()
        else { return }
        undoStack.append(currentJson)
        try? session.restoreProjectJson(json: nextJson)
        snapshot = session.snapshot()
        reloadMipmapsFromCache()
        recomputeOfflineClips()
        markEdited()
    }

    // MARK: - Playback, Transport, J/K/L Shuttle & Zoom

    public func togglePlayback() {
        if isPlaying {
            stopPlayback()
        } else {
            startPlayback(rate: 1.0)
        }
    }

    public func startPlayback(rate: Double = 1.0) {
        guard !snapshot.clips.isEmpty else { return }
        let maxEnd = snapshot.clips
            .map { $0.timelineOffsetSeconds + $0.media.durationSeconds }
            .max() ?? 0.0
        if rate > 0 && maxEnd > 0.0 && playheadSeconds >= maxEnd - 0.05 {
            playheadSeconds = 0.0
        }

        let activeSession = session
        audioEngine.play(
            snapshot: snapshot,
            from: playheadSeconds,
            rate: rate,
            cachedPcmLoader: { clipId in
                try? activeSession.loadCachedPcm(clipId: clipId)
            }
        )
        isPlaying = audioEngine.isPlaying
    }

    public func stopPlayback() {
        audioEngine.stop()
        isPlaying = false
    }

    public func shuttleReverse() {
        if !isPlaying {
            startPlayback(rate: -1.0)
        } else if audioEngine.playbackRate > 0 {
            startPlayback(rate: -1.0)
        } else if audioEngine.playbackRate > -1.5 {
            startPlayback(rate: -2.0)
        } else {
            startPlayback(rate: -4.0)
        }
    }

    public func shuttlePause() {
        stopPlayback()
    }

    public func shuttleForward() {
        if !isPlaying {
            startPlayback(rate: 1.0)
        } else if audioEngine.playbackRate < 0 {
            startPlayback(rate: 1.0)
        } else if audioEngine.playbackRate < 1.5 {
            startPlayback(rate: 2.0)
        } else {
            startPlayback(rate: 4.0)
        }
    }

    public func stepFrames(_ count: Int) {
        stopPlayback()
        let next = max(0.0, playheadSeconds + Double(count) * frameDurationSeconds)
        scrub(to: next)
    }

    public func jumpToPreviousClipEdge() {
        let edges = sortedClipEdges()
        let eps = 0.02
        if let prev = edges.last(where: { $0 < playheadSeconds - eps }) {
            jumpToTime(prev)
        } else {
            jumpToTime(0.0)
        }
    }

    public func jumpToNextClipEdge() {
        let edges = sortedClipEdges()
        let eps = 0.02
        if let next = edges.first(where: { $0 > playheadSeconds + eps }) {
            jumpToTime(next)
        }
    }

    private func sortedClipEdges() -> [Double] {
        var vals: [Double] = [0.0]
        vals.reserveCapacity(snapshot.clips.count * 2 + 1)
        for c in snapshot.clips {
            vals.append(c.timelineOffsetSeconds)
            vals.append(c.timelineOffsetSeconds + c.media.durationSeconds)
        }
        vals.sort()
        return vals
    }

    public func scrub(to seconds: Double) {
        let wasPlaying = isPlaying
        let rate = audioEngine.playbackRate
        if wasPlaying { audioEngine.stop() }
        playheadSeconds = max(0.0, seconds)
        if wasPlaying {
            startPlayback(rate: rate)
        }
    }

    public func jumpToTime(_ seconds: Double, selectClipId: UInt32? = nil) {
        if let cid = selectClipId {
            selectedClipId = cid
            selectedClipIds = [cid]
        }
        scrub(to: seconds)
        scrollToRequest = (id: UUID(), seconds: max(0.0, seconds))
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

    // MARK: - Project Settings, Auto-FPS, Reset Sync, New/Close Project & Sample Shoot

    public func setTimelineFps(_ fps: FfiFrameRate, manualOverride: Bool = true) {
        pushUndoSnapshot()
        session.setTimelineFps(fps: fps)
        snapshot = session.snapshot()
        if manualOverride {
            hasManualFpsOverride = true
            isAutoFps = false
        }
        markEdited()
    }

    /// Auto-detect Timeline FPS from imported video clips.
    /// For mixed shoots (e.g. 23.976 main cameras + 59.94 slow-mo gimbal), selects the
    /// dominant base delivery FPS (<= 30 fps) when present, otherwise the most common rate.
    public func autoDetectTimelineFps(force: Bool = false) {
        let videoRates = snapshot.clips.compactMap { $0.media.frameRate }
        guard !videoRates.isEmpty else {
            detectedClipFrameRates = []
            return
        }

        var counts: [FfiFrameRate: Int] = [:]
        for r in videoRates {
            counts[r, default: 0] += 1
        }
        detectedClipFrameRates = counts.keys.sorted {
            Self.fpsNumericValue($0) < Self.fpsNumericValue($1)
        }

        guard force || !hasManualFpsOverride else { return }

        let totalVideo = videoRates.count
        let baseRates = counts.filter { Self.fpsNumericValue($0.key) <= 30.5 }
        let baseTotal = baseRates.values.reduce(0, +)

        let chosen: FfiFrameRate
        if !baseRates.isEmpty && Double(baseTotal) >= Double(totalVideo) * 0.25 {
            chosen = baseRates.max { a, b in
                if a.value != b.value { return a.value < b.value }
                return Self.fpsNumericValue(a.key) > Self.fpsNumericValue(b.key)
            }!.key
        } else {
            chosen = counts.max { a, b in
                if a.value != b.value { return a.value < b.value }
                return Self.fpsNumericValue(a.key) > Self.fpsNumericValue(b.key)
            }!.key
        }

        if snapshot.timelineFps != chosen {
            session.setTimelineFps(fps: chosen)
            snapshot = session.snapshot()
        }
        hasManualFpsOverride = false
        isAutoFps = true
    }

    /// Revert a completed sync back to pre-sync Pending state so the editor can switch
    /// Normal / Bad Audio mode or re-sync cleanly without re-importing media.
    public func resetSync() {
        guard !isSyncing, !snapshot.clips.isEmpty else { return }
        stopPlayback()
        pushUndoSnapshot()
        session.resetSync()
        if let originalOffsets = preSyncClipOffsets {
            for (cid, offset) in originalOffsets {
                try? session.setClipOffset(clipId: cid, offsetSeconds: max(0.0, offset))
            }
        }
        snapshot = session.snapshot()
        lastMetrics = nil
        playheadSeconds = 0.0
        selectedClipIds.removeAll()
        selectedClipId = nil
        audioEngine.clearCachedAudio()
        zoomToFitTimeline()
        progressText = "Ready"
        progressFraction = 0.0
        statusBanner = "Sync reset — ready to re-sync."
        markEdited()
    }

    /// Clear the workspace to a clean empty project without closing the app.
    public func resetToEmptyProject() {
        if isSyncing {
            session.cancelSync()
        }
        stopPlayback()
        pendingImportBatches.removeAll()
        isImporting = false
        isSyncing = false
        stopSyncTimer()
        let fresh = try! SyncSession(name: "Untitled Shoot", fps: .fps23976, cacheDir: cacheDirectory)
        replaceSession(fresh, projectURL: nil)
        hasManualFpsOverride = false
        isAutoFps = true
        detectedClipFrameRates = []
        preSyncClipOffsets = nil
        lastMetrics = nil
        progressText = "Ready"
        progressFraction = 0.0
        statusBanner = nil
        pixelsPerSecond = 14.0
    }

    /// Prompts Save / Don't Save / Cancel only if the current project has unsaved edits.
    /// Returns true if safe to proceed with closing/replacing the project.
    public func confirmDiscardUnsavedChangesIfNeeded(onSaveRequest: () -> Bool) -> Bool {
        guard hasUnsavedChanges && !snapshot.clips.isEmpty else {
            return true
        }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Save changes to \"\(snapshot.name)\" before closing?"
        alert.informativeText = "Your synced timeline and manual adjustments will be lost if you don't save."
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

    public func loadSampleWeddingShoot() {
        stopPlayback()
        do {
            let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
            let sampleDir = caches.appendingPathComponent("com.resolvesync.app/SampleWeddingShoot", isDirectory: true)
            let tracks = try SampleShootGenerator.generate(in: sampleDir)

            let fresh = try SyncSession(name: "Sample Wedding Shoot", fps: .fps23976, cacheDir: cacheDirectory)
            var clipCount = 0
            for tr in tracks {
                let tid = fresh.addTrack(name: tr.name, kind: tr.kind)
                if tr.kind == .camera {
                    try? fresh.setTrackMuteScratch(trackId: tid, muted: true)
                }
                for url in tr.files {
                    _ = try fresh.addClipWithDecoder(trackId: tid, filePath: url.path, decoder: decoder)
                    clipCount += 1
                }
            }
            fresh.layoutTracksChronologically(gapSeconds: 0.5)

            replaceSession(fresh, projectURL: nil)
            zoomToFitTimeline()
            statusBanner = "Loaded Sample Wedding Shoot (\(tracks.count) tracks, \(clipCount) clips) — click Sync!"
        } catch {
            statusBanner = "Failed to generate sample shoot: \(error.localizedDescription)"
        }
    }

    public func refreshResolveStatus() {
        Task {
            do {
                let res = try await resolveBridge.detect()
                if res.ok {
                    let ver = res.version ?? "Studio"
                    let proj = res.projectName ?? "Active Project"
                    resolveStatusText = "Resolve \(ver) • \(proj)"
                } else {
                    resolveStatusText = "Resolve Studio not connected (XML/AAF export always ready)"
                }
            } catch {
                resolveStatusText = "Resolve bridge unavailable"
            }
        }
    }

    public func handleOpenedURL(_ url: URL) {
        let ext = url.pathExtension.lowercased()
        if ext == "syncproj" {
            do {
                try openProject(from: url)
            } catch {
                statusBanner = "Failed to open \(url.lastPathComponent): \(error.localizedDescription)"
            }
        } else {
            importURLs([url])
        }
    }

    public func importURLs(_ urls: [URL], defaultKind: FfiTrackKind = .camera) {
        guard !urls.isEmpty else { return }

        if let projURL = urls.first(where: { $0.pathExtension.lowercased() == "syncproj" }) {
            handleOpenedURL(projURL)
            return
        }

        if let xmlURL = urls.first(where: {
            let ext = $0.pathExtension.lowercased()
            return ext == "fcpxml" || ext == "xml"
        }) {
            importResolveTimeline(from: xmlURL)
            return
        }

        pendingImportBatches.append((urls: urls, defaultKind: defaultKind))
        if !isImporting {
            drainNextImportBatch()
        }
    }

    /// Import a DaVinci Resolve timeline exported as FCPXML (.fcpxml) or FCP7 XML (.xml),
    /// preserving every camera layer (V1..Vn) and external audio track (A1..An) for syncing.
    public func importResolveTimeline(from url: URL) {
        stopPlayback()
        isImporting = true
        progressText = "Importing \(url.lastPathComponent)..."
        statusBanner = "Reading DaVinci Resolve timeline XML..."

        let cacheDir = cacheDirectory
        let activeDecoder = decoder
        let path = url.path
        let fileName = url.lastPathComponent
        let vmRef = WeakViewModelBox(self)

        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let imported = try SyncSession.importFcpxml(fcpxmlPath: path, cacheDir: cacheDir)
                let initialSnap = imported.snapshot()
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        vmRef.value?.progressText = "Probing \(initialSnap.clips.count) clip(s) from \(fileName)..."
                    }
                }
                let refreshed = try imported.refreshImportedClips(decoder: activeDecoder)
                let finalSnap = imported.snapshot()

                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let vm = vmRef.value else { return }
                        vm.replaceSession(imported, projectURL: nil)
                        vm.isImporting = false
                        vm.progressText = "Ready"
                        vm.hasUnsavedChanges = true
                        let missing = max(0, finalSnap.clips.count - Int(refreshed))
                        if missing > 0 {
                            vm.statusBanner = "Imported '\(finalSnap.name)' (\(finalSnap.tracks.count) tracks, \(refreshed)/\(finalSnap.clips.count) clips probed, \(missing) offline/unreadable)."
                        } else {
                            vm.statusBanner = "Imported '\(finalSnap.name)' (\(finalSnap.tracks.count) tracks, \(refreshed) clips) — click Sync!"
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

    private func drainNextImportBatch() {
        guard !pendingImportBatches.isEmpty else {
            isImporting = false
            return
        }
        isImporting = true
        let batch = pendingImportBatches.removeFirst()
        let activeSession = session
        let activeDecoder = decoder
        progressText = "Scanning media folders..."
        statusBanner = "Scanning dropped folders..."
        let vmRef = WeakViewModelBox(self)

        DispatchQueue.global(qos: .userInitiated).async {
            let trackGroups = Self.resolveImportGroups(urls: batch.urls, defaultKind: batch.defaultKind)
            let totalFiles = trackGroups.reduce(0) { $0 + $1.files.count }

            if totalFiles == 0 {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let vm = vmRef.value else { return }
                        vm.progressText = "Ready"
                        vm.statusBanner = "No supported media found (MOV, MP4, M4V, MXF, WAV, MP3, AAC, M4A, AIFF, FLAC)."
                        vm.drainNextImportBatch()
                    }
                }
                return
            }

            var addedCount = 0
            var skippedCount = 0
            var tracksCreated = 0
            var firstError: String? = nil
            var processed = 0

            for group in trackGroups {
                var trackId: UInt32? = nil
                for file in group.files {
                    processed += 1
                    let currentProcessed = processed
                    let fileName = file.lastPathComponent
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            vmRef.value?.progressText = "Importing \(currentProcessed)/\(totalFiles): \(fileName)"
                        }
                    }

                    let tid: UInt32
                    if let existing = trackId {
                        tid = existing
                    } else {
                        do {
                            _ = try activeDecoder.probe(path: file.path)
                            let created = activeSession.addTrack(name: group.name, kind: group.kind)
                            trackId = created
                            tracksCreated += 1
                            tid = created
                        } catch {
                            skippedCount += 1
                            if firstError == nil {
                                firstError = "\(file.lastPathComponent): \(error.localizedDescription)"
                            }
                            continue
                        }
                    }

                    do {
                        _ = try activeSession.addClipWithDecoder(
                            trackId: tid,
                            filePath: file.path,
                            decoder: activeDecoder
                        )
                        addedCount += 1
                    } catch {
                        skippedCount += 1
                        if firstError == nil {
                            firstError = "\(file.lastPathComponent): \(error.localizedDescription)"
                        }
                    }
                }

                let partialSnap = activeSession.snapshot()
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        vmRef.value?.snapshot = partialSnap
                    }
                }
            }

            if addedCount > 0 {
                let currentSnap = activeSession.snapshot()
                let alreadySynced = !currentSnap.islands.isEmpty || currentSnap.clips.contains { clip in
                    switch clip.status {
                    case .synced, .locked, .unmatched: return true
                    case .pending: return false
                    }
                }
                if !alreadySynced {
                    activeSession.layoutTracksChronologically(gapSeconds: 0.5)
                }
                if currentSnap.name == "Untitled Shoot",
                   let firstFolder = batch.urls.first,
                   !firstFolder.lastPathComponent.isEmpty
                {
                    var isDir: ObjCBool = false
                    if FileManager.default.fileExists(atPath: firstFolder.path, isDirectory: &isDir), isDir.boolValue {
                        activeSession.setProjectName(name: firstFolder.deletingPathExtension().lastPathComponent)
                    }
                }
            }

            let finalSnap = activeSession.snapshot()
            let finalAdded = addedCount
            let finalTracks = tracksCreated
            let finalSkipped = skippedCount
            let finalErr = firstError

            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let vm = vmRef.value else { return }
                    vm.snapshot = finalSnap
                    vm.progressText = "Ready"
                    vm.recomputeOfflineClips()
                    vm.autoDetectTimelineFps()
                    if finalAdded > 0 {
                        vm.zoomToFitTimeline()
                        vm.markEdited()
                    }
                    let fpsNote = vm.detectedClipFrameRates.isEmpty
                        ? ""
                        : " • \(Self.fpsLabel(vm.snapshot.timelineFps)) fps"
                    if finalAdded == 0 && finalSkipped > 0 {
                        vm.statusBanner = "Skipped \(finalSkipped) unsupported file(s): \(finalErr ?? "codec not supported by AVFoundation")"
                    } else if finalSkipped > 0 {
                        vm.statusBanner = "Imported \(finalAdded) clip(s) across \(finalTracks) track(s)\(fpsNote) (\(finalSkipped) skipped)."
                    } else {
                        vm.statusBanner = "Imported \(finalAdded) clip(s) across \(finalTracks) track(s)\(fpsNote) — click Sync!"
                    }
                    vm.drainNextImportBatch()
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
        if ms < 1000 {
            return "\(ms) ms"
        }
        return String(format: "%.2fs", Double(ms) / 1000.0)
    }

    public func runSync() {
        guard !isSyncing else { return }
        stopPlayback()
        if !hasCompletedSync {
            preSyncClipOffsets = Dictionary(
                uniqueKeysWithValues: snapshot.clips.map { ($0.id, $0.timelineOffsetSeconds) }
            )
        }
        isSyncing = true
        activeSyncPhaseLabel = "Decoding audio"
        activeSyncCompleted = 0
        activeSyncTotal = UInt32(snapshot.clips.count)
        progressFraction = 0.0
        startSyncTimer()
        updateLiveSyncProgressText()

        let activeSession = session
        let activeMode = syncMode
        activeSession.setSyncMode(mode: activeMode)
        activeSession.setTimecodeSyncPolicy(policy: timecodeSyncPolicy)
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
                    case .fineAligning: label = activeMode == .deepBadAudio ? "Aligning (Deep Bad-Audio)" : "Fine-Aligning (GCC-PHAT)"
                    case .rescuing: label = activeMode == .deepBadAudio ? "Rescuing Bad Audio (4-Band Zero-Phase)" : "Rescuing Difficult Clips"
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

        // Run synchronously on a dedicated GCD OS thread — NEVER on Swift's cooperative pool —
        // so Rust Rayon workers + AVFoundation track loading can never starve or deadlock.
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
                        vm.undoStack.removeAll()
                        vm.redoStack.removeAll()
                        vm.audioEngine.clearCachedAudio()
                        vm.recomputeOfflineClips()
                        vm.zoomToFitTimeline()
                        vm.markEdited()

                        let totalStr = Self.formatDurationMs(metrics.totalMs)
                        let decodeStr = Self.formatDurationMs(metrics.ingestMs)
                        let matchMs = metrics.indexMs + metrics.fineAlignMs + metrics.rescueMs
                        let matchStr = Self.formatDurationMs(matchMs)
                        let cacheNote = metrics.cacheHits > 0 ? " • \(metrics.cacheHits) cached" : ""
                        let modeNote = activeMode == .deepBadAudio ? " • Bad-Audio Rescue" : ""
                        vm.progressText = "Synced \(metrics.syncedClips) clips across \(metrics.islandsFound) group(s) in \(totalStr) (decode \(decodeStr), match \(matchStr)\(cacheNote)\(modeNote))"

                        let lowConfCount = newSnapshot.clips.filter { clip in
                            if case .synced(let confidence, _) = clip.status {
                                return confidence == .low
                            }
                            return false
                        }.count

                        if metrics.driftWarnings > 0 {
                            let suffix = vm.applyDriftCorrectionOnExport
                                ? " (auto-conformed on export)"
                                : ""
                            vm.statusBanner = "⚠️ \(metrics.driftWarnings) clip(s) flagged with clock drift\(suffix)."
                        } else if metrics.unmatchedClips > 0 {
                            vm.statusBanner = "\(metrics.unmatchedClips) unmatched clip(s) placed at track tails."
                        } else if lowConfCount > 0 {
                            vm.statusBanner = "Spot-check \(lowConfCount) amber clip(s) rescued via bad-audio zero-phase mode."
                        } else {
                            vm.statusBanner = nil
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

    // MARK: - Resolve Studio & Interchange Exports

    public func pullFromResolveStudio() {
        Task {
            do {
                let tmp = FileManager.default.temporaryDirectory
                    .appendingPathComponent("resolve_pull_\(UUID().uuidString).fcpxml")
                let res = try await resolveBridge.pullTimeline(to: tmp)
                guard res.ok, let fcpxmlPath = res.fcpxmlPath else {
                    statusBanner = res.error ?? "Failed to pull timeline from Resolve."
                    return
                }
                let imported = try SyncSession.importFcpxml(fcpxmlPath: fcpxmlPath, cacheDir: cacheDirectory)
                let refreshed = try imported.refreshImportedClips(decoder: decoder)
                replaceSession(imported, projectURL: nil)
                hasUnsavedChanges = true
                statusBanner = "Pulled '\(res.timelineName ?? "Timeline")' from Resolve (\(refreshed) clips probed)."
            } catch {
                statusBanner = "Resolve pull failed: \(error.localizedDescription)"
            }
        }
    }

    public func pushToResolveStudio() {
        guard ensureExportAllowed() else { return }
        Task {
            do {
                let tmp = FileManager.default.temporaryDirectory
                    .appendingPathComponent("resolve_push_\(UUID().uuidString).fcpxml")
                try exportFcpxml(to: tmp, mode: .stackedTimeline)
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

    public func exportOtio(to url: URL) throws {
        guard ensureExportAllowed() else { return }
        try session.exportOtioToFile(
            outPath: url.path,
            startTimecodeSeconds: 3600.0,
            includeMarkers: true,
            unmatchedMode: unmatchedExportMode
        )
        statusBanner = "Exported OpenTimelineIO (.otio) to \(url.lastPathComponent)"
    }

    public func exportFcpxml(
        to url: URL,
        version: FfiFcpXmlVersion? = nil,
        mode: FfiFcpXmlTimelineMode = .stackedTimeline
    ) throws {
        guard ensureExportAllowed() else { return }
        let ver = version ?? fcpxmlVersion
        let opts = FfiFcpXmlExportOptions(
            version: ver,
            eventName: "Synced Multicam",
            width: 1920,
            height: 1080,
            startTimecodeSeconds: 3600.0,
            dropFrame: snapshot.timelineFps == .fps2997 || snapshot.timelineFps == .fps5994,
            timelineMode: mode,
            applyDriftCorrection: applyDriftCorrectionOnExport,
            includeIslandMarkers: true,
            includeDriftMarkers: true,
            includeUnmatchedMarkers: true,
            unmatchedMode: unmatchedExportMode
        )
        try session.exportFcpxmlToFile(outPath: url.path, opts: opts)
        let verLabel = Self.fcpxmlVersionLabel(ver)
        let driftSuffix = applyDriftCorrectionOnExport ? " (drift timeMap)" : ""
        statusBanner = "Exported FCPXML v\(verLabel) to \(url.lastPathComponent)\(driftSuffix)"
    }

    public func exportXmeml(to url: URL) throws {
        guard ensureExportAllowed() else { return }
        let dropFrame = snapshot.timelineFps == .fps2997 || snapshot.timelineFps == .fps5994
        try session.exportXmemlToFile(
            outPath: url.path,
            width: 1920,
            height: 1080,
            dropFrame: dropFrame,
            unmatchedMode: unmatchedExportMode
        )
        statusBanner = "Exported FCP7 XML (Stereo-Fixed) to \(url.lastPathComponent)"
    }

    public func conformDriftedWav(clipId: UInt32, to url: URL) throws {
        guard ensureExportAllowed() else { return }
        try session.conformDriftedWavToFile(clipId: clipId, outPath: url.path)
        statusBanner = "Baked drift-corrected WAV to \(url.lastPathComponent)"
    }

    public func exportAafPlan(to url: URL) throws {
        guard ensureExportAllowed() else { return }
        try session.exportAafPlanToFile(
            outPath: url.path,
            includeVideo: true,
            unmatchedMode: unmatchedExportMode
        )
        statusBanner = "Exported Linked-Media AAF Plan to \(url.lastPathComponent)"
    }

    public func exportLinkedAaf(to url: URL) throws {
        guard ensureExportAllowed() else { return }
        if session.hasAmwaAafSdk() {
            try session.exportLinkedAafToFile(
                outPath: url.path,
                includeVideo: true,
                unmatchedMode: unmatchedExportMode
            )
            statusBanner = "Exported Linked-Media AAF to \(url.lastPathComponent)"
            return
        }
        let tmpPlan = FileManager.default.temporaryDirectory
            .appendingPathComponent("resolvesync_aaf_plan_\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tmpPlan) }
        try session.exportAafPlanToFile(
            outPath: tmpPlan.path,
            includeVideo: true,
            unmatchedMode: unmatchedExportMode
        )
        let summary = try aafExporter.exportLinkedAaf(fromPlanFile: tmpPlan, to: url)
        statusBanner = "Exported Linked-Media AAF (.aaf) to \(url.lastPathComponent) (\(summary.tracks) tracks, \(summary.clips) clips)"
    }

    public func reportStatusBanner(_ message: String?) {
        statusBanner = message
    }

    // MARK: - Project Save / Save As / Open / Recent / Relink

    public func saveCurrentProjectIfBound() throws -> Bool {
        guard let url = currentProjectURL else { return false }
        try saveProject(to: url)
        return true
    }

    public func saveProject(to url: URL) throws {
        let uiState = WorkspaceUIState(
            mutedTrackIds: Array(audioEngine.mutedTracks).sorted(),
            soloedTrackIds: Array(audioEngine.soloedTracks).sorted(),
            masterVolume: audioEngine.masterVolume,
            videoTrackHeight: Double(videoTrackHeight),
            audioTrackHeight: Double(audioTrackHeight),
            customTrackHeights: Dictionary(uniqueKeysWithValues: customTrackHeights.map { (String($0.key), Double($0.value)) }),
            pixelsPerSecond: Double(pixelsPerSecond),
            playheadSeconds: playheadSeconds,
            followPlayhead: followPlayhead,
            snapToFrames: snapToFrames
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
        stopPlayback()
        let loaded = try SyncSession.openProject(projectPath: url.path, cacheDir: cacheDirectory)
        replaceSession(loaded, projectURL: url)
        recordRecentProject(url)

        // Restore persisted workspace UI state if present
        if let jsonStr = loaded.getUiStateJson(),
           let data = jsonStr.data(using: .utf8),
           let ui = try? JSONDecoder().decode(WorkspaceUIState.self, from: data)
        {
            audioEngine.restoreMonitorState(
                muted: Set(ui.mutedTrackIds),
                soloed: Set(ui.soloedTrackIds),
                volume: ui.masterVolume
            )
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
            playheadSeconds = max(0.0, ui.playheadSeconds)
            followPlayhead = ui.followPlayhead
            snapToFrames = ui.snapToFrames
        }

        hasUnsavedChanges = false
        if offlineClipIds.isEmpty {
            statusBanner = "Opened \(url.lastPathComponent) (\(snapshot.tracks.count) tracks, \(snapshot.clips.count) clips)"
        } else {
            statusBanner = "Opened \(url.lastPathComponent) — \(offlineClipIds.count) clip(s) offline. Click Relink Media Folder."
        }
    }

    public func relinkMediaFolder(at url: URL) {
        stopPlayback()
        do {
            let count = try session.relinkMediaFolder(folderPath: url.path)
            snapshot = session.snapshot()
            audioEngine.clearCachedAudio()
            reloadMipmapsFromCache()
            recomputeOfflineClips()
            if count > 0 {
                markEdited()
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

    private func replaceSession(_ nextSession: SyncSession, projectURL: URL?) {
        stopPlayback()
        session = nextSession
        snapshot = nextSession.snapshot()
        syncMode = nextSession.getSyncMode()
        timecodeSyncPolicy = nextSession.getTimecodeSyncPolicy()
        currentProjectURL = projectURL
        hasUnsavedChanges = false
        undoStack.removeAll()
        redoStack.removeAll()
        selectedClipIds.removeAll()
        selectedClipId = nil
        customTrackHeights.removeAll()
        audioEngine.unmuteAllTracks()
        audioEngine.clearCachedAudio()
        playheadSeconds = 0.0
        preSyncClipOffsets = nil
        detectedClipFrameRates = Array(Set(snapshot.clips.compactMap { $0.media.frameRate })).sorted {
            Self.fpsNumericValue($0) < Self.fpsNumericValue($1)
        }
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

    private func markEdited() {
        hasUnsavedChanges = true
    }

    private func ensureExportAllowed() -> Bool {
        true
    }

    // MARK: - Recursive Folder Import Scanner

    private struct ImportTrackGroup: Sendable {
        let name: String
        let kind: FfiTrackKind
        let files: [URL]
    }

    nonisolated private static let ignoredFolderNames: Set<String> = [
        "thmbnl", "thm", "sub", "proxy", "proxies", "cache", "clipcache",
        "clipinf", "playlist", "backup", "general", "status", "lrv",
        ".spotlight-v100", ".trashes", "__macosx"
    ]

    nonisolated private static let cameraCardWrapperNames: Set<String> = [
        "private", "dcim", "avchd", "bdmv", "contents", "m4root",
        "clip", "xdroot", "bpav", "stream", "video", "audio", "canonmsc"
    ]

    nonisolated private static func resolveImportGroups(
        urls: [URL],
        defaultKind: FfiTrackKind
    ) -> [ImportTrackGroup] {
        let fm = FileManager.default
        var groups: [ImportTrackGroup] = []
        var looseFiles: [URL] = []

        for url in urls {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { continue }
            if isDir.boolValue {
                groups.append(contentsOf: resolveFolderGroups(in: url, defaultKind: defaultKind, depth: 0))
            } else if isSupportedMediaFile(url) {
                looseFiles.append(url)
            }
        }

        if !looseFiles.isEmpty {
            let sorted = looseFiles.sorted {
                $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
            }
            for file in sorted {
                let kind = inferTrackKind(for: [file], defaultKind: defaultKind)
                groups.append(ImportTrackGroup(
                    name: file.deletingPathExtension().lastPathComponent,
                    kind: kind,
                    files: [file]
                ))
            }
        }

        return groups
    }

    nonisolated private static func resolveFolderGroups(
        in folder: URL,
        defaultKind: FfiTrackKind,
        depth: Int
    ) -> [ImportTrackGroup] {
        let fm = FileManager.default
        guard let children = try? fm.contentsOfDirectory(
            at: folder,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        var directMedia: [URL] = []
        var subdirs: [URL] = []
        for child in children {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: child.path, isDirectory: &isDir) else { continue }
            if isDir.boolValue {
                if !ignoredFolderNames.contains(child.lastPathComponent.lowercased()) {
                    subdirs.append(child)
                }
            } else if isSupportedMediaFile(child) {
                directMedia.append(child)
            }
        }

        directMedia.sort {
            $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
        }
        subdirs.sort {
            $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
        }

        var groups: [ImportTrackGroup] = []

        if !directMedia.isEmpty {
            let kind = inferTrackKind(for: directMedia, defaultKind: defaultKind)
            groups.append(ImportTrackGroup(
                name: folder.lastPathComponent,
                kind: kind,
                files: directMedia
            ))
        }

        if depth == 0 && !subdirs.isEmpty {
            let allSubdirsAreCardWrappers = subdirs.allSatisfy {
                cameraCardWrapperNames.contains($0.lastPathComponent.lowercased())
            }
            if allSubdirsAreCardWrappers {
                let nested = collectMediaRecursively(in: folder)
                if !nested.isEmpty {
                    let kind = inferTrackKind(for: nested, defaultKind: defaultKind)
                    return [ImportTrackGroup(name: folder.lastPathComponent, kind: kind, files: nested)]
                }
                return groups
            }

            for sub in subdirs {
                let nestedFiles = collectMediaRecursively(in: sub)
                if !nestedFiles.isEmpty {
                    let kind = inferTrackKind(for: nestedFiles, defaultKind: defaultKind)
                    groups.append(ImportTrackGroup(
                        name: sub.lastPathComponent,
                        kind: kind,
                        files: nestedFiles
                    ))
                }
            }
            return groups
        }

        if directMedia.isEmpty && !subdirs.isEmpty {
            let nested = collectMediaRecursively(in: folder)
            if !nested.isEmpty {
                let kind = inferTrackKind(for: nested, defaultKind: defaultKind)
                groups.append(ImportTrackGroup(name: folder.lastPathComponent, kind: kind, files: nested))
            }
        }

        return groups
    }

    nonisolated private static func collectMediaRecursively(in folder: URL) -> [URL] {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: folder,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        var found: [URL] = []
        for case let item as URL in enumerator {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: item.path, isDirectory: &isDir) else { continue }
            if isDir.boolValue {
                if ignoredFolderNames.contains(item.lastPathComponent.lowercased()) {
                    enumerator.skipDescendants()
                }
            } else if isSupportedMediaFile(item) {
                found.append(item)
            }
        }
        return found.sorted {
            $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
        }
    }

    nonisolated private static func isSupportedMediaFile(_ url: URL) -> Bool {
        let name = url.lastPathComponent
        if name.hasPrefix("._") || name.hasPrefix(".") {
            return false
        }
        let lowerName = name.lowercased()
        // Auto-skip Sony in-camera sub-proxy clips (e.g. C0012S03.MP4) and proxy suffixes
        if lowerName.hasSuffix("s03.mp4") || lowerName.hasSuffix("_proxy.mp4") || lowerName.hasSuffix("_proxy.mov") {
            return false
        }
        return AVFoundationMediaDecoder.supportedExtensions.contains(url.pathExtension.lowercased())
    }

    nonisolated private static func inferTrackKind(
        for files: [URL],
        defaultKind: FfiTrackKind
    ) -> FfiTrackKind {
        guard !files.isEmpty else { return defaultKind }
        let allAudio = files.allSatisfy {
            AVFoundationMediaDecoder.audioOnlyExtensions.contains($0.pathExtension.lowercased())
        }
        return allAudio ? .externalAudio : .camera
    }
}
