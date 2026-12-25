import AppKit
import AVKit
import SwiftUI
import UniformTypeIdentifiers

@main
struct ResolveSyncApp: App {
    @State private var vm = SyncWorkspaceViewModel()
    private let updater = UpdaterController()

    var body: some Scene {
        WindowGroup {
            MainWorkspaceView(vm: vm)
                .frame(minWidth: 1120, minHeight: 720)
                .onAppear {
                    vm.refreshResolveStatus()
                }
                .sheet(isPresented: $vm.showLicenseSheet) {
                    LicenseSheetView(vm: vm)
                }
        }
        .commands {
            CommandGroup(after: .appInfo) {
                Button("Check for Updates...") {
                    updater.checkForUpdates()
                }
                Button("Export Diagnostic Report...") {
                    presentExportDiagnosticsPanel(vm: vm)
                }
            }
            CommandGroup(after: .newItem) {
                Button("Load Sample Wedding Shoot") {
                    vm.loadSampleWeddingShoot()
                }

                Divider()

                Button("Open Project (.syncproj)...") {
                    presentOpenProjectPanel(vm: vm)
                }
                .keyboardShortcut("o", modifiers: [.command])

                Button("Save Project (.syncproj)...") {
                    presentSaveProjectPanel(vm: vm)
                }
                .keyboardShortcut("s", modifiers: [.command])

                Divider()

                Button("Import Camera / Audio Folders...") {
                    presentImportPanel(vm: vm)
                }
                .keyboardShortcut("i", modifiers: [.command])

                Button("Import Resolve XML / FCPXML...") {
                    presentImportResolveXmlPanel(vm: vm)
                }
                .keyboardShortcut("i", modifiers: [.command, .shift])

                Divider()

                Button("Export Stacked Timeline (FCPXML)...") {
                    presentExportFcpxmlPanel(vm: vm, mode: .stackedTimeline)
                }
                .keyboardShortcut("e", modifiers: [.command])

                Button("Export Native Multicam Clip (FCPXML)...") {
                    presentExportFcpxmlPanel(vm: vm, mode: .nativeMulticam)
                }
                .keyboardShortcut("e", modifiers: [.command, .option])

                Button("Export FCP7 XML (Syncaila-style .xml)...") {
                    presentExportXmemlPanel(vm: vm)
                }

                Button("Export Linked-Media AAF...") {
                    presentExportAafPanel(vm: vm)
                }
                .keyboardShortcut("e", modifiers: [.command, .shift])
            }
            CommandGroup(replacing: .undoRedo) {
                Button("Undo Clip Edit") { vm.undo() }
                    .keyboardShortcut("z", modifiers: [.command])
                    .disabled(!vm.canUndo)

                Button("Redo Clip Edit") { vm.redo() }
                    .keyboardShortcut("z", modifiers: [.command, .shift])
                    .disabled(!vm.canRedo)
            }
            CommandMenu("Sync") {
                Button(vm.isPlaying ? "Pause Playback" : "Play Timeline") {
                    vm.togglePlayback()
                }
                .disabled(vm.snapshot.clips.isEmpty)

                Divider()

                Button("Sync All Clips") { vm.runSync() }
                    .keyboardShortcut("r", modifiers: [.command])
                    .disabled(vm.isSyncing)

                Button("Lock / Unlock Selected Clip") { vm.toggleLockSelectedClip() }
                    .keyboardShortcut("l", modifiers: [.command])
                    .disabled(vm.selectedClipId == nil)

                Divider()

                Button("Nudge Left (-1 Frame)") { vm.nudgeSelectedClip(deltaSeconds: -vm.frameDurationSeconds) }
                    .keyboardShortcut(.leftArrow, modifiers: [.option])
                    .disabled(vm.selectedClipId == nil)
                Button("Nudge Right (+1 Frame)") { vm.nudgeSelectedClip(deltaSeconds: vm.frameDurationSeconds) }
                    .keyboardShortcut(.rightArrow, modifiers: [.option])
                    .disabled(vm.selectedClipId == nil)

                Divider()

                Button("Manage License...") { vm.showLicenseSheet = true }
            }
        }
    }
}

private let allFrameRates: [(FfiFrameRate, String)] = [
    (.fps23976, "23.976"),
    (.fps24, "24"),
    (.fps25, "25"),
    (.fps2997, "29.97"),
    (.fps30, "30"),
    (.fps50, "50"),
    (.fps5994, "59.94"),
    (.fps60, "60"),
]

struct MainWorkspaceView: View {
    @Bindable var vm: SyncWorkspaceViewModel
    @State private var keyMonitor: Any?

    var body: some View {
        VStack(spacing: 0) {
            toolbarHeader
            if !vm.snapshot.islands.isEmpty || !vm.unmatchedClips.isEmpty {
                Divider()
                islandNavigationBar
            }
            Divider()

            HSplitView {
                trackHeaderSidebar
                    .frame(minWidth: 220, idealWidth: 250, maxWidth: 320)

                VSplitView {
                    topPreviewPane
                        .frame(minHeight: 180, idealHeight: 230)

                    ZStack {
                        WaveformTimelineView(
                            snapshot: vm.snapshot,
                            mipmaps: vm.mipmaps,
                            playheadSeconds: vm.playheadSeconds,
                            pixelsPerSecond: vm.pixelsPerSecond,
                            selectedClipId: vm.selectedClipId,
                            scrollToRequest: vm.scrollToRequest,
                            onScrub: { vm.scrub(to: $0) },
                            onSelectClip: { vm.selectedClipId = $0 },
                            onDragClip: { vm.moveClip($0, to: $1) },
                            onCommitClipDrag: { vm.commitClipDrag($0, from: $1, to: $2) },
                            onZoomChange: { vm.pixelsPerSecond = $0 }
                        )

                        if vm.snapshot.clips.isEmpty {
                            emptyOnboardingOverlay
                        }
                    }
                    .onDrop(of: [.fileURL], isTargeted: nil) { providers in
                        handleDrop(providers: providers)
                    }
                }

                if vm.showUnmatchedDrawer {
                    unmatchedDrawer
                        .frame(minWidth: 220, idealWidth: 250, maxWidth: 300)
                }
            }

            Divider()
            statusFooter
        }
        .preferredColorScheme(.dark)
        .onAppear {
            guard keyMonitor == nil else { return }
            let viewModel = vm
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                guard event.keyCode == 49 else { return event }
                let disallowed: NSEvent.ModifierFlags = [.command, .option, .control]
                guard event.modifierFlags.intersection(disallowed).isEmpty else { return event }
                let handled: Bool = MainActor.assumeIsolated {
                    if viewModel.showLicenseSheet { return false }
                    if NSApp.keyWindow?.firstResponder is NSTextView { return false }
                    if viewModel.snapshot.clips.isEmpty { return false }
                    viewModel.togglePlayback()
                    return true
                }
                return handled ? nil : event
            }
        }
        .onDisappear {
            if let monitor = keyMonitor {
                NSEvent.removeMonitor(monitor)
                keyMonitor = nil
            }
        }
    }

    private var emptyOnboardingOverlay: some View {
        VStack(spacing: 12) {
            Image(systemName: "waveform.path.ecg.rectangle")
                .font(.system(size: 40))
                .foregroundStyle(.secondary)
            Text("Drop Camera Folders or a Resolve XML / FCPXML Here")
                .font(.headline)
            Text("Import an exported DaVinci Resolve timeline (.fcpxml / .xml), drop your shoot folders, pull from Resolve Studio, or test our sample wedding shoot.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)
            HStack(spacing: 10) {
                Button("Import Resolve XML...") {
                    presentImportResolveXmlPanel(vm: vm)
                }
                .buttonStyle(.bordered)

                Button("Add Media Folders...") {
                    presentImportPanel(vm: vm)
                }
                .buttonStyle(.bordered)

                Button("Load Sample Wedding Shoot") {
                    vm.loadSampleWeddingShoot()
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(24)
        .background(.ultraThinMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }

    private var toolbarHeader: some View {
        HStack(spacing: 10) {
            Button(action: { presentImportResolveXmlPanel(vm: vm) }) {
                Label("Import XML", systemImage: "doc.badge.plus")
            }

            Button(action: { presentImportPanel(vm: vm) }) {
                Label("Add Folders", systemImage: "folder.badge.plus")
            }

            Button(action: { vm.pullFromResolveStudio() }) {
                Label("Pull Resolve", systemImage: "arrow.down.doc")
            }

            Divider().frame(height: 18)

            if vm.isSyncing {
                Button(role: .destructive, action: { vm.cancelSync() }) {
                    Label("Cancel", systemImage: "xmark.circle")
                }
                ProgressView()
                    .controlSize(.small)
                if vm.progressFraction > 0.0 {
                    ProgressView(value: vm.progressFraction)
                        .frame(width: 110)
                }
                Text(vm.progressText)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            } else {
                Button(action: { vm.runSync() }) {
                    Label("Sync", systemImage: "waveform.path.ecg")
                }
                .buttonStyle(.borderedProminent)
                .disabled(vm.snapshot.clips.isEmpty || vm.isImporting)
            }

            Picker("FPS", selection: Binding(
                get: { vm.snapshot.timelineFps },
                set: { vm.setTimelineFps($0) }
            )) {
                ForEach(allFrameRates, id: \.0) { fps, label in
                    Text("\(label) fps").tag(fps)
                }
            }
            .labelsHidden()
            .frame(width: 96)

            Spacer()

            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                Slider(value: $vm.pixelsPerSecond, in: 0.5...200.0)
                    .frame(width: 105)
            }

            Menu {
                Button("Export Stacked Timeline (FCPXML v1.10)...") {
                    presentExportFcpxmlPanel(vm: vm, mode: .stackedTimeline)
                }
                Button("Export Native Multicam Clip (FCPXML v1.10)...") {
                    presentExportFcpxmlPanel(vm: vm, mode: .nativeMulticam)
                }
                Button("Export FCP7 XML (Syncaila-style .xml)...") {
                    presentExportXmemlPanel(vm: vm)
                }
                Button("Export Linked-Media AAF...") {
                    presentExportAafPanel(vm: vm)
                }
                Divider()
                Toggle("Auto-Correct Clock Drift on Export", isOn: $vm.applyDriftCorrectionOnExport)
                Toggle("Push to Resolve as Native Multicam Clip", isOn: $vm.pushAsMulticamClip)
                Divider()
                Button("Save Project (.syncproj)...") {
                    presentSaveProjectPanel(vm: vm)
                }
            } label: {
                Label("Export", systemImage: "square.and.arrow.up")
            }

            Button(action: { vm.pushToResolveStudio() }) {
                Label("Push Resolve", systemImage: "paperplane.fill")
            }

            licenseBadgeButton
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    @ViewBuilder
    private var licenseBadgeButton: some View {
        Button(action: { vm.showLicenseSheet = true }) {
            switch vm.entitlement {
            case .licensed:
                Label("Pro", systemImage: "checkmark.seal.fill")
                    .foregroundStyle(.green)
            case .trialActive(let days, _):
                Label("Trial: \(days)d", systemImage: "clock")
                    .foregroundStyle(.blue)
            case .trialExpired:
                Label("Activate", systemImage: "key.fill")
                    .foregroundStyle(.orange)
            }
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
    }

    private var islandNavigationBar: some View {
        HStack(spacing: 8) {
            Text("Sync Groups:")
                .font(.caption.bold())
                .foregroundStyle(.secondary)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(vm.snapshot.islands, id: \.id) { island in
                        Button("\(island.name) (\(island.clipIds.count))") {
                            vm.jumpToTime(island.startSeconds)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                }
            }

            Spacer()

            if !vm.unmatchedClips.isEmpty {
                Button(action: { vm.showUnmatchedDrawer.toggle() }) {
                    Label("Unmatched (\(vm.unmatchedClips.count))", systemImage: "exclamationmark.circle.fill")
                        .foregroundStyle(.red)
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .background(Color(nsColor: NSColor(calibratedWhite: 0.13, alpha: 1.0)))
    }

    private var unmatchedDrawer: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Unmatched Clips (\(vm.unmatchedClips.count))")
                    .font(.caption.bold())
                    .foregroundStyle(.red)
                Spacer()
                Button(action: { vm.showUnmatchedDrawer = false }) {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.plain)
            }
            .padding(10)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(vm.unmatchedClips, id: \.id) { clip in
                        Button(action: {
                            vm.jumpToTime(clip.timelineOffsetSeconds, selectClipId: clip.id)
                        }) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(clip.name)
                                    .font(.caption.bold())
                                    .lineLimit(1)
                                Text(String(format: "Tail @ %.1fs • %.1fs dur", clip.timelineOffsetSeconds, clip.media.durationSeconds))
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(8)
                            .background(Color.red.opacity(0.12))
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(8)
            }
        }
    }

    private var topPreviewPane: some View {
        HStack(spacing: 16) {
            VideoPlayer(player: vm.videoController.player)
                .aspectRatio(16 / 9, contentMode: .fit)
                .background(Color.black)
                .clipShape(RoundedRectangle(cornerRadius: 6))

            VStack(alignment: .leading, spacing: 10) {
                Text("Lip-Sync & Clip Inspector")
                    .font(.headline)

                HStack(spacing: 8) {
                    Button(action: { vm.togglePlayback() }) {
                        Label(vm.isPlaying ? "Pause" : "Play", systemImage: vm.isPlaying ? "pause.fill" : "play.fill")
                    }
                    .disabled(vm.snapshot.clips.isEmpty)

                    Button("-1f") { vm.nudgeSelectedClip(deltaSeconds: -vm.frameDurationSeconds) }
                        .disabled(vm.selectedClipId == nil)
                    Button("+1f") { vm.nudgeSelectedClip(deltaSeconds: vm.frameDurationSeconds) }
                        .disabled(vm.selectedClipId == nil)
                    Button("Lock") { vm.toggleLockSelectedClip() }
                        .disabled(vm.selectedClipId == nil)
                }

                if let cid = vm.selectedClipId,
                   let clip = vm.snapshot.clips.first(where: { $0.id == cid })
                {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(clip.name).font(.subheadline.bold())
                        Text(String(format: "Offset: %.4fs  |  Duration: %.2fs", clip.timelineOffsetSeconds, clip.media.durationSeconds))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                        if let dw = clip.driftWarning {
                            Text(String(format: "⚠️ Clock drift: %+.1f ppm (~%.1f ms / %.2f frames)", dw.ppm, dw.estimatedSlipMs, dw.estimatedSlipFrames))
                                .font(.caption)
                                .foregroundStyle(.orange)
                            if clip.media.path.lowercased().hasSuffix(".wav") {
                                Button("Bake Drift-Corrected WAV...") {
                                    presentConformWavPanel(vm: vm, clip: clip)
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                        }
                    }
                } else {
                    Text("Click a clip to inspect, lock, or nudge — Option+Scroll or pinch to zoom.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .frame(maxWidth: 340, alignment: .leading)
        }
        .padding(12)
        .background(Color(nsColor: NSColor(calibratedWhite: 0.09, alpha: 1.0)))
    }

    private var trackHeaderSidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Tracks (\(vm.snapshot.tracks.count))")
                .font(.caption.bold())
                .foregroundStyle(.secondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 8)

            Divider()

            ScrollView {
                VStack(spacing: 6) {
                    ForEach(vm.snapshot.tracks, id: \.id) { track in
                        let isMuted = vm.audioEngine.isTrackMuted(track.id)
                        let isSoloed = vm.audioEngine.isTrackSoloed(track.id)
                        HStack(spacing: 6) {
                            Image(systemName: track.kind == .camera ? "video.fill" : "waveform")
                                .foregroundStyle(track.kind == .camera ? .blue : .teal)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(track.name)
                                    .font(.caption.bold())
                                    .lineLimit(1)
                                if track.kind == .camera {
                                    Toggle("Mute Export", isOn: Binding(
                                        get: { track.muteScratchAudioOnExport },
                                        set: { _ in vm.toggleScratchAudioMuteOnExport(trackId: track.id) }
                                    ))
                                    .toggleStyle(.checkbox)
                                    .font(.caption2)
                                }
                            }
                            Spacer()
                            if isMuted {
                                Button("M") {
                                    vm.audioEngine.setTrackMuted(track.id, muted: false)
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(.red)
                                .controlSize(.mini)
                            } else {
                                Button("M") {
                                    vm.audioEngine.setTrackMuted(track.id, muted: true)
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                            }

                            if isSoloed {
                                Button("S") {
                                    vm.audioEngine.setTrackSoloed(track.id, soloed: false)
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(.yellow)
                                .controlSize(.mini)
                            } else {
                                Button("S") {
                                    vm.audioEngine.setTrackSoloed(track.id, soloed: true)
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                            }
                        }
                        .padding(.horizontal, 8)
                        .frame(height: 68)
                        .background(Color(nsColor: NSColor(calibratedWhite: 0.14, alpha: 1.0)))
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                    }
                }
                .padding(6)
            }
        }
    }

    private var statusFooter: some View {
        HStack {
            Text(vm.progressText)
                .font(.caption)
            if let banner = vm.statusBanner {
                Text("•  \(banner)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Text(vm.resolveStatusText)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    private func handleDrop(providers: [NSItemProvider]) -> Bool {
        let viewModel = vm
        let fileURLType = UTType.fileURL.identifier
        var accepted = false
        for provider in providers where provider.hasItemConformingToTypeIdentifier(fileURLType) {
            accepted = true
            provider.loadItem(forTypeIdentifier: fileURLType, options: nil) { item, _ in
                let resolvedURL: URL?
                if let data = item as? Data {
                    resolvedURL = URL(dataRepresentation: data, relativeTo: nil)
                } else if let url = item as? URL {
                    resolvedURL = url
                } else if let nsurl = item as? NSURL {
                    resolvedURL = nsurl as URL
                } else if let str = item as? String {
                    resolvedURL = URL(string: str)
                } else {
                    resolvedURL = nil
                }
                guard let url = resolvedURL else { return }
                Task { @MainActor in
                    viewModel.importURLs([url])
                }
            }
        }
        return accepted
    }
}

@MainActor
private func presentImportPanel(vm: SyncWorkspaceViewModel) {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = true
    panel.allowsMultipleSelection = true
    panel.prompt = "Import Media"
    if panel.runModal() == .OK { vm.importURLs(panel.urls) }
}

@MainActor
private func presentImportResolveXmlPanel(vm: SyncWorkspaceViewModel) {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = false
    panel.canChooseFiles = true
    panel.allowsMultipleSelection = false
    panel.prompt = "Import Timeline XML"
    var types: [UTType] = [.xml]
    if let fcpxml = UTType(filenameExtension: "fcpxml") {
        types.insert(fcpxml, at: 0)
    }
    panel.allowedContentTypes = types
    if panel.runModal() == .OK, let url = panel.url {
        vm.importResolveTimeline(from: url)
    }
}

@MainActor
private func presentOpenProjectPanel(vm: SyncWorkspaceViewModel) {
    let panel = NSOpenPanel()
    panel.allowedContentTypes = [UTType(filenameExtension: "syncproj") ?? .json]
    if panel.runModal() == .OK, let url = panel.url {
        try? vm.openProject(from: url)
    }
}

@MainActor
private func presentSaveProjectPanel(vm: SyncWorkspaceViewModel) {
    let panel = NSSavePanel()
    panel.allowedContentTypes = [UTType(filenameExtension: "syncproj") ?? .json]
    panel.nameFieldStringValue = "\(vm.snapshot.name).syncproj"
    if panel.runModal() == .OK, let url = panel.url {
        try? vm.saveProject(to: url)
    }
}

@MainActor
private func presentExportFcpxmlPanel(
    vm: SyncWorkspaceViewModel,
    mode: FfiFcpXmlTimelineMode = .stackedTimeline
) {
    let panel = NSSavePanel()
    panel.allowedContentTypes = [UTType(filenameExtension: "fcpxml") ?? .xml]
    let suffix = mode == .nativeMulticam ? "Multicam" : "Synced"
    panel.nameFieldStringValue = "\(vm.snapshot.name)_\(suffix).fcpxml"
    if panel.runModal() == .OK, let url = panel.url {
        try? vm.exportFcpxml(to: url, mode: mode)
    }
}

@MainActor
private func presentExportXmemlPanel(vm: SyncWorkspaceViewModel) {
    let panel = NSSavePanel()
    panel.allowedContentTypes = [.xml]
    panel.nameFieldStringValue = "\(vm.snapshot.name)_Synced.xml"
    if panel.runModal() == .OK, let url = panel.url {
        try? vm.exportXmeml(to: url)
    }
}

@MainActor
private func presentConformWavPanel(vm: SyncWorkspaceViewModel, clip: FfiClip) {
    let panel = NSSavePanel()
    panel.allowedContentTypes = [.wav]
    let stem = URL(fileURLWithPath: clip.name).deletingPathExtension().lastPathComponent
    panel.nameFieldStringValue = "\(stem)_DriftCorrected.wav"
    if panel.runModal() == .OK, let url = panel.url {
        try? vm.conformDriftedWav(clipId: clip.id, to: url)
    }
}

@MainActor
private func presentExportAafPanel(vm: SyncWorkspaceViewModel) {
    let panel = NSSavePanel()
    if vm.hasAmwaAafSdk {
        panel.allowedContentTypes = [UTType(filenameExtension: "aaf") ?? .data]
        panel.nameFieldStringValue = "\(vm.snapshot.name)_Synced.aaf"
        if panel.runModal() == .OK, let url = panel.url {
            try? vm.exportLinkedAaf(to: url)
        }
    } else {
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "\(vm.snapshot.name)_LinkedAAF.aaf.json"
        if panel.runModal() == .OK, let url = panel.url {
            try? vm.exportAafPlan(to: url)
        }
    }
}

@MainActor
private func presentExportDiagnosticsPanel(vm: SyncWorkspaceViewModel) {
    let panel = NSSavePanel()
    panel.allowedContentTypes = [.json]
    panel.nameFieldStringValue = "ResolveSync_Diagnostics.json"
    if panel.runModal() == .OK, let url = panel.url {
        try? DiagnosticExporter.export(from: vm, to: url)
    }
}
