import AVFoundation
import Foundation
import Observation
import SwiftUI

private final class ProgressForwarder: ForeignProgressListener, @unchecked Sendable {
    private let handler: @Sendable (FfiSyncProgress) -> Void

    init(handler: @escaping @Sendable (FfiSyncProgress) -> Void) {
        self.handler = handler
    }

    func onProgress(progress: FfiSyncProgress) {
        handler(progress)
    }
}

private enum TimelineEditAction {
    case moveClip(clipId: UInt32, oldOffset: Double, newOffset: Double)
    case lockClip(clipId: UInt32, oldLocked: Bool, newLocked: Bool)
}

/// Main view model orchestrating the Rust `SyncSession`, `LicenseManager`,
/// native `AVFoundationMediaDecoder`, multi-track `AVAudioEngine`, active-track
/// lip-sync video preview, Undo/Redo, and DaVinci Resolve Studio bridge.
@MainActor
@Observable
public final class SyncWorkspaceViewModel {
    public private(set) var snapshot: FfiProjectSnapshot
    public private(set) var mipmaps: [UInt32: FfiWaveformMipmaps] = [:]
    public private(set) var entitlement: FfiEntitlementState = .trialActive(daysRemaining: 14, trialEndsUnix: 0)
    public private(set) var isSyncing: Bool = false
    public private(set) var progressText: String = "Ready"
    public private(set) var progressFraction: Double = 0.0
    public private(set) var lastMetrics: FfiSyncMetrics?
    public private(set) var statusBanner: String?
    public private(set) var resolveStatusText: String = "Resolve: Checking..."

    public var playheadSeconds: Double = 0.0
    public var pixelsPerSecond: CGFloat = 14.0
    public var selectedClipId: UInt32?
    public var isPlaying: Bool = false
    public var showLicenseSheet: Bool = false
    public var showUnmatchedDrawer: Bool = false
    public var applyDriftCorrectionOnExport: Bool = true
    public var pushAsMulticamClip: Bool = false
    public var scrollToRequest: (id: UUID, seconds: Double)?

    public let audioEngine = MultiTrackAudioEngine()
    public let videoController = LipSyncVideoController()

    private var session: SyncSession
    private let licenseManager: LicenseManager?
    private let decoder = AVFoundationMediaDecoder()
    private let resolveBridge = ResolveBridgeService()
    private let cacheDirectory: String
    private var undoStack: [TimelineEditAction] = []
    private var redoStack: [TimelineEditAction] = []

    public var canUndo: Bool { !undoStack.isEmpty }
    public var canRedo: Bool { !redoStack.isEmpty }

    public var unmatchedClips: [FfiClip] {
        snapshot.clips.filter { $0.status == .unmatched }
    }

    public var canExport: Bool {
        switch entitlement {
        case .licensed, .trialActive: return true
        case .trialExpired: return false
        }
    }

    public var hasAmwaAafSdk: Bool {
        session.hasAmwaAafSdk()
    }

    public var frameDurationSeconds: Double {
        switch snapshot.timelineFps {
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

    public init() {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
        let appCache = caches.appendingPathComponent("com.resolvesync.app/cache", isDirectory: true)
        self.cacheDirectory = appCache.path

        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let licPath = appSupport
            .appendingPathComponent("com.resolvesync.app", isDirectory: true)
            .appendingPathComponent("license.json")
        self.licenseManager = try? LicenseManager.openDefault(statePath: licPath.path)
        if let evaluated = try? self.licenseManager?.evaluate() {
            self.entitlement = evaluated
        }

        let initialSession = try! SyncSession(name: "Untitled Shoot", fps: .fps23976, cacheDir: appCache.path)
        self.session = initialSession
        self.snapshot = initialSession.snapshot()

        audioEngine.onPlayheadTick = { [weak self] t in
            guard let self else { return }
            self.playheadSeconds = t
            self.videoController.syncPreview(
                snapshot: self.snapshot,
                playheadSeconds: t,
                preferredClipId: self.selectedClipId,
                isPlaying: self.isPlaying
            )
        }

        audioEngine.onPlaybackEnded = { [weak self] in
            guard let self else { return }
            self.isPlaying = false
            self.videoController.syncPreview(
                snapshot: self.snapshot,
                playheadSeconds: self.playheadSeconds,
                preferredClipId: self.selectedClipId,
                isPlaying: false
            )
        }
    }

    public func setTimelineFps(_ fps: FfiFrameRate) {
        session.setTimelineFps(fps: fps)
        snapshot = session.snapshot()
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
                for file in tr.files {
                    _ = try fresh.addClipWithDecoder(trackId: tid, filePath: file.path, decoder: decoder)
                    clipCount += 1
                }
            }
            self.session = fresh
            self.snapshot = fresh.snapshot()
            self.mipmaps = [:]
            self.undoStack.removeAll()
            self.redoStack.removeAll()
            self.selectedClipId = nil
            self.playheadSeconds = 0
            self.pixelsPerSecond = 28.0
            self.statusBanner = "Loaded Sample Wedding Shoot (\(clipCount) clips) — click Sync to test!"
        } catch {
            self.statusBanner = "Failed to generate sample shoot: \(error.localizedDescription)"
        }
    }

    public func activateLicenseKey(_ key: String) throws {
        guard let lm = licenseManager else { return }
        entitlement = try lm.activateKey(key: key)
        statusBanner = "Perpetual license activated offline."
    }

    public func deactivateLicense() {
        if let next = try? licenseManager?.deactivate() {
            entitlement = next
            statusBanner = "License removed from this Mac."
        }
    }

    public func jumpToTime(_ seconds: Double, selectClipId: UInt32? = nil) {
        if let cid = selectClipId {
            selectedClipId = cid
        }
        scrub(to: seconds)
        scrollToRequest = (UUID(), seconds)
    }

    public func refreshResolveStatus() {
        Task {
            do {
                let info = try await resolveBridge.detect()
                if info.ok, let proj = info.projectName {
                    let tier = (info.isStudio ?? false) ? "Studio" : "Free"
                    resolveStatusText = "Resolve \(tier) \(info.version ?? "") — \(proj)"
                } else {
                    resolveStatusText = "Resolve Studio not connected (FCPXML/AAF export always available)"
                }
            } catch {
                resolveStatusText = "Resolve bridge unavailable"
            }
        }
    }

    public func importURLs(_ urls: [URL], defaultKind: FfiTrackKind = .camera) {
        let fm = FileManager.default
        var addedCount = 0

        for url in urls {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { continue }

            if isDir.boolValue {
                let files = collectSupportedMedia(in: url)
                guard !files.isEmpty else { continue }
                let inferredKind: FfiTrackKind = files.allSatisfy {
                    ["wav", "mp3", "aac", "m4a", "aif", "aiff", "caf"].contains($0.pathExtension.lowercased())
                } ? .externalAudio : defaultKind

                let tid = session.addTrack(name: url.lastPathComponent, kind: inferredKind)
                for file in files {
                    if (try? session.addClipWithDecoder(trackId: tid, filePath: file.path, decoder: decoder)) != nil {
                        addedCount += 1
                    }
                }
            } else if AVFoundationMediaDecoder.supportedExtensions.contains(url.pathExtension.lowercased()) {
                let isAudioOnly = ["wav", "mp3", "aac", "m4a", "aif", "aiff", "caf"]
                    .contains(url.pathExtension.lowercased())
                let tid = session.addTrack(
                    name: url.deletingPathExtension().lastPathComponent,
                    kind: isAudioOnly ? .externalAudio : defaultKind
                )
                if (try? session.addClipWithDecoder(trackId: tid, filePath: url.path, decoder: decoder)) != nil {
                    addedCount += 1
                }
            }
        }

        snapshot = session.snapshot()
        statusBanner = "Imported \(addedCount) media clip(s)."
    }

    public func runSync() {
        guard !isSyncing else { return }
        stopPlayback()
        isSyncing = true
        progressText = "Starting sync..."
        progressFraction = 0.0

        let activeSession = session
        let activeDecoder = decoder
        let listener = ProgressForwarder { [weak self] prog in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let label: String
                switch prog.phase {
                case .ingesting: label = "Decoding & Fingerprinting"
                case .indexing: label = "Matching Acoustic Landmarks"
                case .fineAligning: label = "Fine-Aligning (GCC-PHAT)"
                case .rescuing: label = "Rescuing Difficult Clips"
                case .solving: label = "Solving Global Timeline"
                case .complete: label = "Complete"
                }
                self.progressText = "\(label) (\(prog.completed)/\(prog.total))"
                self.progressFraction = prog.total > 0 ? Double(prog.completed) / Double(prog.total) : 0
            }
        }

        Task.detached(priority: .userInitiated) {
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

                await MainActor.run {
                    self.snapshot = newSnapshot
                    self.mipmaps = finalMipmaps
                    self.lastMetrics = metrics
                    self.isSyncing = false
                    self.progressFraction = 1.0
                    self.undoStack.removeAll()
                    self.redoStack.removeAll()
                    self.progressText = "Synced \(metrics.syncedClips) clips across \(metrics.islandsFound) group(s) in \(metrics.totalMs) ms"
                    if metrics.driftWarnings > 0 {
                        let suffix = self.applyDriftCorrectionOnExport
                            ? " (auto-conformed on export)"
                            : ""
                        self.statusBanner = "⚠️ \(metrics.driftWarnings) clip(s) flagged with clock drift\(suffix)."
                    } else if metrics.unmatchedClips > 0 {
                        self.statusBanner = "\(metrics.unmatchedClips) unmatched clip(s) placed at track tails."
                    } else {
                        self.statusBanner = nil
                    }
                }
            } catch {
                await MainActor.run {
                    self.isSyncing = false
                    self.progressText = "Sync stopped: \(error.localizedDescription)"
                }
            }
        }
    }

    public func cancelSync() {
        session.cancelSync()
    }

    public func togglePlayback() {
        if isPlaying {
            stopPlayback()
        } else {
            guard !snapshot.clips.isEmpty else { return }
            let maxEnd = snapshot.clips
                .map { $0.timelineOffsetSeconds + $0.media.durationSeconds }
                .max() ?? 0.0
            if maxEnd > 0.0 && playheadSeconds >= maxEnd - 0.05 {
                playheadSeconds = 0.0
            }
            audioEngine.play(snapshot: snapshot, from: playheadSeconds)
            isPlaying = audioEngine.isPlaying
            videoController.syncPreview(
                snapshot: snapshot,
                playheadSeconds: playheadSeconds,
                preferredClipId: selectedClipId,
                isPlaying: isPlaying
            )
        }
    }

    public func stopPlayback() {
        audioEngine.stop()
        isPlaying = false
        videoController.syncPreview(
            snapshot: snapshot,
            playheadSeconds: playheadSeconds,
            preferredClipId: selectedClipId,
            isPlaying: false
        )
    }

    public func scrub(to seconds: Double) {
        let wasPlaying = isPlaying
        if wasPlaying { audioEngine.stop() }
        playheadSeconds = max(0.0, seconds)
        videoController.syncPreview(
            snapshot: snapshot,
            playheadSeconds: playheadSeconds,
            preferredClipId: selectedClipId,
            isPlaying: wasPlaying
        )
        if wasPlaying {
            audioEngine.play(snapshot: snapshot, from: playheadSeconds)
        }
    }

    public func moveClip(_ clipId: UInt32, to offsetSeconds: Double) {
        try? session.setClipOffset(clipId: clipId, offsetSeconds: offsetSeconds)
        snapshot = session.snapshot()
    }

    public func commitClipDrag(_ clipId: UInt32, from oldOffset: Double, to newOffset: Double) {
        undoStack.append(.moveClip(clipId: clipId, oldOffset: oldOffset, newOffset: newOffset))
        redoStack.removeAll()
    }

    public func nudgeSelectedClip(deltaSeconds: Double) {
        guard let cid = selectedClipId,
              let clip = snapshot.clips.first(where: { $0.id == cid })
        else { return }
        let oldOffset = clip.timelineOffsetSeconds
        let newOffset = max(0.0, oldOffset + deltaSeconds)
        moveClip(cid, to: newOffset)
        undoStack.append(.moveClip(clipId: cid, oldOffset: oldOffset, newOffset: newOffset))
        redoStack.removeAll()
    }

    public func toggleLockSelectedClip() {
        guard let cid = selectedClipId,
              let clip = snapshot.clips.first(where: { $0.id == cid })
        else { return }
        let oldLocked = clip.locked
        let newLocked = !oldLocked
        try? session.setClipLocked(clipId: cid, locked: newLocked)
        snapshot = session.snapshot()
        undoStack.append(.lockClip(clipId: cid, oldLocked: oldLocked, newLocked: newLocked))
        redoStack.removeAll()
    }

    public func undo() {
        guard let action = undoStack.popLast() else { return }
        switch action {
        case .moveClip(let clipId, let oldOffset, _):
            try? session.setClipOffset(clipId: clipId, offsetSeconds: oldOffset)
        case .lockClip(let clipId, let oldLocked, _):
            try? session.setClipLocked(clipId: clipId, locked: oldLocked)
        }
        redoStack.append(action)
        snapshot = session.snapshot()
    }

    public func redo() {
        guard let action = redoStack.popLast() else { return }
        switch action {
        case .moveClip(let clipId, _, let newOffset):
            try? session.setClipOffset(clipId: clipId, offsetSeconds: newOffset)
        case .lockClip(let clipId, _, let newLocked):
            try? session.setClipLocked(clipId: clipId, locked: newLocked)
        }
        undoStack.append(action)
        snapshot = session.snapshot()
    }

    public func toggleScratchAudioMuteOnExport(trackId: UInt32) {
        guard let track = snapshot.tracks.first(where: { $0.id == trackId }) else { return }
        try? session.setTrackMuteScratch(trackId: trackId, muted: !track.muteScratchAudioOnExport)
        snapshot = session.snapshot()
    }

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
                self.session = imported
                self.snapshot = imported.snapshot()
                self.mipmaps = [:]
                self.undoStack.removeAll()
                self.redoStack.removeAll()
                self.statusBanner = "Pulled '\(res.timelineName ?? "Timeline")' from Resolve (\(refreshed) clips probed)."
            } catch {
                statusBanner = "Resolve pull failed: \(error.localizedDescription)"
            }
        }
    }

    public func pushToResolveStudio() {
        guard ensureExportAllowed() else { return }
        let mode: FfiFcpXmlTimelineMode = pushAsMulticamClip ? .nativeMulticam : .stackedTimeline
        Task {
            do {
                let tmp = FileManager.default.temporaryDirectory
                    .appendingPathComponent("resolve_push_\(UUID().uuidString).fcpxml")
                try exportFcpxml(to: tmp, mode: mode)
                let suffix = pushAsMulticamClip ? "(Multicam)" : "(Synced)"
                let name = "\(snapshot.name) \(suffix)"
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

    public func exportFcpxml(to url: URL, mode: FfiFcpXmlTimelineMode = .stackedTimeline) throws {
        guard ensureExportAllowed() else { return }
        let opts = FfiFcpXmlExportOptions(
            eventName: "Synced Multicam",
            width: 1920,
            height: 1080,
            startTimecodeSeconds: 3600.0,
            dropFrame: snapshot.timelineFps == .fps2997 || snapshot.timelineFps == .fps5994,
            timelineMode: mode,
            applyDriftCorrection: applyDriftCorrectionOnExport,
            includeIslandMarkers: true,
            includeDriftMarkers: true,
            includeUnmatchedMarkers: true
        )
        try session.exportFcpxmlToFile(outPath: url.path, opts: opts)
        let kindLabel = mode == .nativeMulticam ? "Native Multicam FCPXML" : "FCPXML"
        let driftSuffix = applyDriftCorrectionOnExport ? " (drift auto-conformed)" : ""
        statusBanner = "Exported \(kindLabel) to \(url.lastPathComponent)\(driftSuffix)"
    }

    public func conformDriftedWav(clipId: UInt32, to url: URL) throws {
        guard ensureExportAllowed() else { return }
        try session.conformDriftedWavToFile(clipId: clipId, outPath: url.path)
        statusBanner = "Baked drift-corrected WAV to \(url.lastPathComponent)"
    }

    public func exportAafPlan(to url: URL) throws {
        guard ensureExportAllowed() else { return }
        try session.exportAafPlanToFile(outPath: url.path, includeVideo: true)
        statusBanner = "Exported Linked-Media AAF Plan to \(url.lastPathComponent)"
    }

    public func exportLinkedAaf(to url: URL) throws {
        guard ensureExportAllowed() else { return }
        try session.exportLinkedAafToFile(outPath: url.path, includeVideo: true)
        statusBanner = "Exported Linked-Media AAF to \(url.lastPathComponent)"
    }

    public func saveProject(to url: URL) throws {
        try session.saveProject(projectPath: url.path)
        statusBanner = "Saved \(url.lastPathComponent)"
    }

    public func openProject(from url: URL) throws {
        let loaded = try SyncSession.openProject(projectPath: url.path, cacheDir: cacheDirectory)
        self.session = loaded
        self.snapshot = loaded.snapshot()
        self.undoStack.removeAll()
        self.redoStack.removeAll()
        var loadedMipmaps: [UInt32: FfiWaveformMipmaps] = [:]
        for clip in snapshot.clips {
            if let mm = try? loaded.loadWaveformMipmaps(clipId: clip.id) {
                loadedMipmaps[clip.id] = mm
            }
        }
        self.mipmaps = loadedMipmaps
        statusBanner = "Opened \(url.lastPathComponent)"
    }

    private func ensureExportAllowed() -> Bool {
        if let evaluated = try? licenseManager?.evaluate() {
            entitlement = evaluated
        }
        if !canExport {
            showLicenseSheet = true
            statusBanner = "Trial expired — activate a perpetual license key to export."
            return false
        }
        return true
    }

    private func collectSupportedMedia(in folder: URL) -> [URL] {
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: folder,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        return items
            .filter { AVFoundationMediaDecoder.supportedExtensions.contains($0.pathExtension.lowercased()) }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }
}
