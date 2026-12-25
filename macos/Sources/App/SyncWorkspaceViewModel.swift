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
    public private(set) var isImporting: Bool = false
    public private(set) var progressText: String = "Ready"
    public private(set) var progressFraction: Double = 0.0
    public private(set) var syncElapsedSeconds: Double = 0.0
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
    private var pendingImportBatches: [(urls: [URL], defaultKind: FfiTrackKind)] = []
    private var syncTimer: Timer?
    private var syncStartDate: Date?
    private var activeSyncPhaseLabel: String = "Starting sync..."
    private var activeSyncCompleted: UInt32 = 0
    private var activeSyncTotal: UInt32 = 0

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
        guard !urls.isEmpty else { return }

        // If the user drops or picks a DaVinci Resolve timeline XML (.fcpxml or FCP7 .xml),
        // load it directly via our Syncaila-style Resolve XML roundtrip importer!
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
                        vm.session = imported
                        vm.snapshot = finalSnap
                        vm.mipmaps = [:]
                        vm.undoStack.removeAll()
                        vm.redoStack.removeAll()
                        vm.selectedClipId = nil
                        vm.playheadSeconds = 0.0
                        vm.isImporting = false
                        vm.progressText = "Ready"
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

                    // Create track lazily on first readable clip or reuse existing track for this folder
                    let tid: UInt32
                    if let existing = trackId {
                        tid = existing
                    } else {
                        // Quick check before creating track so unreadable-only folders don't leave empty tracks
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
                    if finalAdded == 0 && finalSkipped > 0 {
                        vm.statusBanner = "Skipped \(finalSkipped) unsupported file(s): \(finalErr ?? "codec not supported by AVFoundation")"
                    } else if finalSkipped > 0 {
                        vm.statusBanner = "Imported \(finalAdded) clip(s) across \(finalTracks) track(s) (\(finalSkipped) skipped)."
                    } else {
                        vm.statusBanner = "Imported \(finalAdded) clip(s) across \(finalTracks) track(s)."
                    }
                    vm.drainNextImportBatch()
                }
            }
        }
    }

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
        isSyncing = true
        activeSyncPhaseLabel = "Decoding audio"
        activeSyncCompleted = 0
        activeSyncTotal = UInt32(snapshot.clips.count)
        progressFraction = 0.0
        startSyncTimer()
        updateLiveSyncProgressText()

        let activeSession = session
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
                    case .fineAligning: label = "Fine-Aligning (GCC-PHAT)"
                    case .rescuing: label = "Rescuing Difficult Clips"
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

                        let totalStr = Self.formatDurationMs(metrics.totalMs)
                        let decodeStr = Self.formatDurationMs(metrics.ingestMs)
                        let matchMs = metrics.indexMs + metrics.fineAlignMs + metrics.rescueMs
                        let matchStr = Self.formatDurationMs(matchMs)
                        let cacheNote = metrics.cacheHits > 0 ? " • \(metrics.cacheHits) cached" : ""
                        vm.progressText = "Synced \(metrics.syncedClips) clips across \(metrics.islandsFound) group(s) in \(totalStr) (decode \(decodeStr), match \(matchStr)\(cacheNote))"

                        if metrics.driftWarnings > 0 {
                            let suffix = vm.applyDriftCorrectionOnExport
                                ? " (auto-conformed on export)"
                                : ""
                            vm.statusBanner = "⚠️ \(metrics.driftWarnings) clip(s) flagged with clock drift\(suffix)."
                        } else if metrics.unmatchedClips > 0 {
                            vm.statusBanner = "\(metrics.unmatchedClips) unmatched clip(s) placed at track tails."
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

    public func exportXmeml(to url: URL) throws {
        guard ensureExportAllowed() else { return }
        let dropFrame = snapshot.timelineFps == .fps2997 || snapshot.timelineFps == .fps5994
        try session.exportXmemlToFile(outPath: url.path, width: 1920, height: 1080, dropFrame: dropFrame)
        statusBanner = "Exported FCP7 XML to \(url.lastPathComponent)"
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

    private struct ImportTrackGroup: Sendable {
        let name: String
        let kind: FfiTrackKind
        let files: [URL]
    }

    nonisolated private static let ignoredFolderNames: Set<String> = [
        "thmbnl", "sub", "proxy", "proxies", "cache", "clipcache",
        ".spotlight-v100", ".trashes", "__macosx"
    ]

    nonisolated private static let cameraCardWrapperNames: Set<String> = [
        "private", "dcim", "avchd", "bdmv", "contents", "m4root",
        "clip", "xdroot", "bpav", "stream", "video", "audio"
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
        guard depth < 6 else {
            let all = collectSupportedMediaRecursive(in: folder)
            guard !all.isEmpty else { return [] }
            return [ImportTrackGroup(
                name: folder.lastPathComponent,
                kind: inferTrackKind(for: all, defaultKind: defaultKind),
                files: all
            )]
        }

        let fm = FileManager.default
        guard let children = try? fm.contentsOfDirectory(
            at: folder,
            includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        var directFiles: [URL] = []
        var subdirs: [URL] = []

        for child in children {
            if child.lastPathComponent.hasPrefix("._") { continue }
            let values = try? child.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey])
            if values?.isDirectory == true {
                if !ignoredFolderNames.contains(child.lastPathComponent.lowercased()) {
                    subdirs.append(child)
                }
            } else if isSupportedMediaFile(child) {
                directFiles.append(child)
            }
        }

        directFiles.sort {
            $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
        }
        subdirs.sort {
            $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
        }

        // Gather recursive media for each immediate subdirectory
        var nonEmptySubdirs: [(url: URL, files: [URL])] = []
        for sub in subdirs {
            let subFiles = collectSupportedMediaRecursive(in: sub)
            if !subFiles.isEmpty {
                nonEmptySubdirs.append((url: sub, files: subFiles))
            }
        }

        // Case 1: Parent shoot folder containing 2+ camera/recorder subfolders (e.g., Shoot/Cam1..4)
        // -> Create one dedicated track per camera subfolder!
        if directFiles.isEmpty && nonEmptySubdirs.count >= 2 {
            return nonEmptySubdirs.map { entry in
                ImportTrackGroup(
                    name: entry.url.lastPathComponent,
                    kind: inferTrackKind(for: entry.files, defaultKind: defaultKind),
                    files: entry.files
                )
            }
        }

        // Case 2: Single media-bearing subfolder (either a camera card like PRIVATE/M4ROOT/CLIP,
        // or a wrapper directory containing multiple camera folders one level deeper)
        if directFiles.isEmpty && nonEmptySubdirs.count == 1 {
            let only = nonEmptySubdirs[0]
            if !cameraCardWrapperNames.contains(only.url.lastPathComponent.lowercased()) {
                let unwrapped = resolveFolderGroups(in: only.url, defaultKind: defaultKind, depth: depth + 1)
                if unwrapped.count >= 2 {
                    return unwrapped
                }
            }
            return [ImportTrackGroup(
                name: folder.lastPathComponent,
                kind: inferTrackKind(for: only.files, defaultKind: defaultKind),
                files: only.files
            )]
        }

        // Case 3: Folder has direct media files (and possibly additional camera/audio subfolders)
        var result: [ImportTrackGroup] = []
        if !directFiles.isEmpty {
            result.append(ImportTrackGroup(
                name: folder.lastPathComponent,
                kind: inferTrackKind(for: directFiles, defaultKind: defaultKind),
                files: directFiles
            ))
        }
        for entry in nonEmptySubdirs {
            result.append(ImportTrackGroup(
                name: entry.url.lastPathComponent,
                kind: inferTrackKind(for: entry.files, defaultKind: defaultKind),
                files: entry.files
            ))
        }
        return result
    }

    nonisolated private static func collectSupportedMediaRecursive(in folder: URL) -> [URL] {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: folder,
            includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else {
            return []
        }

        var collected: [URL] = []
        for case let itemURL as URL in enumerator {
            let name = itemURL.lastPathComponent
            if name.hasPrefix("._") { continue }
            let values = try? itemURL.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey])
            if values?.isDirectory == true {
                if ignoredFolderNames.contains(name.lowercased()) {
                    enumerator.skipDescendants()
                }
                continue
            }
            if isSupportedMediaFile(itemURL) {
                collected.append(itemURL)
            }
        }

        return collected.sorted {
            $0.path.localizedStandardCompare($1.path) == .orderedAscending
        }
    }

    nonisolated private static func isSupportedMediaFile(_ url: URL) -> Bool {
        guard !url.lastPathComponent.hasPrefix("._") else { return false }
        return AVFoundationMediaDecoder.supportedExtensions.contains(url.pathExtension.lowercased())
    }

    nonisolated private static func inferTrackKind(
        for files: [URL],
        defaultKind: FfiTrackKind
    ) -> FfiTrackKind {
        let allAudio = !files.isEmpty && files.allSatisfy {
            AVFoundationMediaDecoder.audioOnlyExtensions.contains($0.pathExtension.lowercased())
        }
        return allAudio ? .externalAudio : defaultKind
    }
}
