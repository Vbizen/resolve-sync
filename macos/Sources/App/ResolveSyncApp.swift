import AppKit
import SwiftUI
import UniformTypeIdentifiers

private extension UTType {
    static let syncproj = UTType(exportedAs: "com.resolvesync.project", conformingTo: .json)
}

@main
struct ResolveSyncApp: App {
    @State private var vm = SyncWorkspaceViewModel()
    private let updater = UpdaterController()

    var body: some Scene {
        WindowGroup {
            MainWorkspaceView(vm: vm)
                .frame(minWidth: 1020, minHeight: 560)
                .navigationTitle(vm.windowTitle)
                .onAppear {
                    vm.refreshResolveStatus()
                }
                .onOpenURL { url in
                    vm.handleOpenedURL(url)
                }
                .sheet(isPresented: Binding(
                    get: { vm.renamingTrackId != nil },
                    set: { if !$0 { vm.renamingTrackId = nil } }
                )) {
                    RenameTrackSheet(vm: vm)
                }
                .sheet(isPresented: $vm.showExportSheet) {
                    NleExportSheet(vm: vm)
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
                Divider()
                Button("ResolveSync on GitHub...") {
                    if let url = URL(string: "https://github.com/Vbizen/resolve-sync") {
                        NSWorkspace.shared.open(url)
                    }
                }
            }
            CommandGroup(replacing: .newItem) {
                Button("New Project") {
                    handleCloseOrNewProject(vm: vm)
                }
                .keyboardShortcut("n", modifiers: [.command])

                Button("Close Project") {
                    handleCloseOrNewProject(vm: vm)
                }
                .keyboardShortcut("w", modifiers: [.command])
                .disabled(vm.snapshot.clips.isEmpty && vm.currentProjectURL == nil)

                Divider()

                Button("Open Project (.syncproj)...") {
                    if vm.confirmDiscardUnsavedChangesIfNeeded(onSaveRequest: { handleQuickSaveWithResult(vm: vm) }) {
                        presentOpenProjectPanel(vm: vm)
                    }
                }
                .keyboardShortcut("o", modifiers: [.command])

                Menu("Open Recent") {
                    if vm.recentProjectURLs.isEmpty {
                        Text("No Recent Projects")
                    } else {
                        ForEach(vm.recentProjectURLs, id: \.path) { url in
                            Button(url.lastPathComponent) {
                                if vm.confirmDiscardUnsavedChangesIfNeeded(onSaveRequest: { handleQuickSaveWithResult(vm: vm) }) {
                                    vm.handleOpenedURL(url)
                                }
                            }
                        }
                        Divider()
                        Button("Clear Recent Projects") {
                            vm.clearRecentProjects()
                        }
                    }
                }

                Button("Save Project") {
                    handleQuickSave(vm: vm)
                }
                .keyboardShortcut("s", modifiers: [.command])

                Button("Save Project As...") {
                    presentSaveProjectPanel(vm: vm)
                }
                .keyboardShortcut("s", modifiers: [.command, .shift])

                Button("Relink Media Folder...") {
                    presentRelinkMediaPanel(vm: vm)
                }
                .disabled(vm.snapshot.clips.isEmpty)

                Divider()

                Button("Import Camera / Audio Folders...") {
                    presentImportPanel(vm: vm)
                }
                .keyboardShortcut("i", modifiers: [.command])

                Button("Import Resolve XML / FCPXML...") {
                    presentImportResolveXmlPanel(vm: vm)
                }
                .keyboardShortcut("i", modifiers: [.command, .shift])

                Button("Load Sample Wedding Shoot") {
                    if vm.confirmDiscardUnsavedChangesIfNeeded(onSaveRequest: { handleQuickSaveWithResult(vm: vm) }) {
                        vm.loadSampleWeddingShoot()
                    }
                }

                Divider()

                Button("Export Timeline...") {
                    vm.showExportSheet = true
                }
                .keyboardShortcut("e", modifiers: [.command])
                .disabled(vm.snapshot.clips.isEmpty)

                Button("Quick Export OpenTimelineIO (.otio)...") {
                    presentExportOtioPanel(vm: vm)
                }
                .disabled(vm.snapshot.clips.isEmpty)

                Button("Quick Export FCPXML (.fcpxml)...") {
                    presentExportFcpxmlPanel(vm: vm)
                }
                .disabled(vm.snapshot.clips.isEmpty)

                Button("Quick Export Linked-Media AAF (.aaf)...") {
                    presentExportAafPanel(vm: vm)
                }
                .keyboardShortcut("e", modifiers: [.command, .shift])
                .disabled(vm.snapshot.clips.isEmpty)

                Button("Quick Export FCP7 XML (.xml)...") {
                    presentExportXmemlPanel(vm: vm)
                }
                .keyboardShortcut("e", modifiers: [.command, .option])
                .disabled(vm.snapshot.clips.isEmpty)
            }
            CommandGroup(replacing: .undoRedo) {
                Button("Undo") { vm.undo() }
                    .keyboardShortcut("z", modifiers: [.command])
                    .disabled(!vm.canUndo)

                Button("Redo") { vm.redo() }
                    .keyboardShortcut("z", modifiers: [.command, .shift])
                    .disabled(!vm.canRedo)
            }
            CommandMenu("Timeline") {
                Button(vm.isPlaying ? "Pause Playback" : "Play Timeline") {
                    vm.togglePlayback()
                }
                .disabled(vm.snapshot.clips.isEmpty)

                Button("Sync All Clips") { vm.runSync() }
                    .keyboardShortcut("r", modifiers: [.command])
                    .disabled(vm.isSyncing || vm.snapshot.clips.isEmpty)

                Button("Reset Sync") { vm.resetSync() }
                    .disabled(vm.isSyncing || !vm.hasCompletedSync)

                Toggle("Deep Bad-Audio Rescue Mode", isOn: Binding(
                    get: { vm.syncMode == .deepBadAudio },
                    set: { vm.syncMode = $0 ? .deepBadAudio : .normal }
                ))
                .disabled(vm.isSyncing)

                Divider()

                Button("Zoom to Fit Timeline") { vm.zoomToFitTimeline() }
                    .keyboardShortcut("z", modifiers: [.shift])
                Button("Zoom In") { vm.zoomIn() }
                    .keyboardShortcut("=", modifiers: [.command])
                Button("Zoom Out") { vm.zoomOut() }
                    .keyboardShortcut("-", modifiers: [.command])

                Divider()

                Button("Lock / Unlock Selected Clip") { vm.toggleLockClip() }
                    .keyboardShortcut("l", modifiers: [.command])
                    .disabled(vm.selectedClipId == nil)

                Button("Nudge Selected Left (-1 Frame)") { vm.nudgeSelectedClips(frames: -1) }
                    .keyboardShortcut(.leftArrow, modifiers: [.option])
                    .disabled(vm.selectedClipIds.isEmpty && vm.selectedClipId == nil)

                Button("Nudge Selected Right (+1 Frame)") { vm.nudgeSelectedClips(frames: 1) }
                    .keyboardShortcut(.rightArrow, modifiers: [.option])
                    .disabled(vm.selectedClipIds.isEmpty && vm.selectedClipId == nil)

                Divider()

                Button("Toggle Clip Inspector") { vm.showInspector.toggle() }
                    .keyboardShortcut("i", modifiers: [.command, .option])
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

private let allFcpxmlVersions: [(FfiFcpXmlVersion, String)] = [
    (.v113, "v1.13 — Latest (Resolve 20 / 21)"),
    (.v111, "v1.11 — DaVinci Resolve 19 / 20 / 21"),
    (.v110, "v1.10 — Universal Default (Resolve 18–21)"),
    (.v19, "v1.9 — Legacy Compatibility"),
]

struct MainWorkspaceView: View {
    @Bindable var vm: SyncWorkspaceViewModel
    @State private var keyMonitor: Any?
    @State private var showHeightPopover: Bool = false
    @State private var showSyncOptionsPopover: Bool = false
    @State private var isDropTargeted: Bool = false

    var body: some View {
        let layout = vm.timelineLayoutResult

        VStack(spacing: 0) {
            minimalTopBar
            if !vm.offlineClipIds.isEmpty {
                offlineMediaBanner
            }
            Divider()

            // Full-window pure-sync workspace: Unified Transport + Track Headers + Metal Waveform Timeline
            VStack(spacing: 0) {
                unifiedTimelineToolbar
                Divider()

                HStack(spacing: 0) {
                    trackHeaderColumn(rows: layout.rows, dividerY: layout.dividerY)
                        .frame(width: 236)

                    Divider()

                    ZStack {
                        WaveformTimelineView(
                            snapshot: vm.snapshot,
                            rows: layout.rows,
                            dividerY: layout.dividerY,
                            totalContentHeight: layout.totalContentHeight,
                            mipmaps: vm.mipmaps,
                            dimmedTrackIds: vm.dimmedTrackIds,
                            offlineClipIds: vm.offlineClipIds,
                            playheadSeconds: vm.playheadSeconds,
                            isPlaying: vm.isPlaying,
                            followPlayhead: vm.followPlayhead,
                            snapToFrames: vm.snapToFrames,
                            frameDurationSeconds: vm.frameDurationSeconds,
                            pixelsPerSecond: vm.pixelsPerSecond,
                            minPixelsPerSecond: vm.minPixelsPerSecond,
                            maxPixelsPerSecond: vm.maxPixelsPerSecond,
                            selectedClipIds: vm.selectedClipIds,
                            scrollToRequest: vm.scrollToRequest,
                            externalVerticalScrollY: vm.externalVerticalScrollY,
                            onScrub: { vm.scrub(to: $0) },
                            onSelectionChange: { ids, primary in
                                vm.updateSelection(clipIds: ids, primary: primary)
                            },
                            onDragClips: { vm.moveClips($0) },
                            onCommitClipsDrag: { vm.commitClipsDrag($0) },
                            onZoomChange: { vm.setZoom($0) },
                            onVerticalScrollChange: { y in
                                vm.timelineVerticalScrollY = y
                                vm.externalVerticalScrollY = nil
                            },
                            onViewportWidthChange: { w in
                                vm.timelineViewportWidth = w
                            },
                            onClipContextAction: { action in
                                vm.handleClipContextAction(action) { clip in
                                    presentConformWavPanel(vm: vm, clip: clip)
                                }
                            },
                            onZoomToFit: { vm.zoomToFitTimeline() }
                        )

                        if vm.snapshot.clips.isEmpty {
                            emptyOnboardingOverlay
                        }

                        if isDropTargeted {
                            RoundedRectangle(cornerRadius: 10)
                                .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2.5, dash: [8, 5]))
                                .background(Color.accentColor.opacity(0.08))
                                .padding(8)
                                .overlay {
                                    VStack(spacing: 6) {
                                        Image(systemName: "folder.badge.plus")
                                            .font(.title)
                                            .foregroundStyle(Color.accentColor)
                                        Text("Drop Camera / Audio Folders or Resolve XML")
                                            .font(.headline)
                                        Text("Each folder automatically becomes its own track")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    .padding(16)
                                    .background(.ultraThinMaterial)
                                    .clipShape(RoundedRectangle(cornerRadius: 10))
                                }
                                .allowsHitTesting(false)
                        }
                    }
                    .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
                        handleDrop(providers: providers)
                    }

                    if vm.showInspector {
                        Divider()
                        collapsibleInspectorPanel
                            .frame(width: 270)
                    } else if vm.showUnmatchedDrawer && !vm.unmatchedClips.isEmpty {
                        Divider()
                        unmatchedDrawer
                            .frame(width: 250)
                    }
                }
            }

            Divider()
            statusFooter
        }
        .preferredColorScheme(.dark)
        .onAppear {
            installKeyboardMonitor()
        }
        .onDisappear {
            if let monitor = keyMonitor {
                NSEvent.removeMonitor(monitor)
                keyMonitor = nil
            }
        }
    }

    // MARK: - Keyboard Shortcuts (Space, J/K/L, Arrows, Shift+Z)

    private func installKeyboardMonitor() {
        guard keyMonitor == nil else { return }
        let viewModel = vm
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let handled: Bool = MainActor.assumeIsolated {
                if viewModel.renamingTrackId != nil || viewModel.showExportSheet {
                    return false
                }
                if let responder = NSApp.keyWindow?.firstResponder,
                   responder is NSTextView || responder is NSTextField
                {
                    return false
                }
                if viewModel.snapshot.clips.isEmpty {
                    return false
                }

                let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])

                // Shift+Z: Zoom to Fit Timeline
                if event.keyCode == 6 && mods == [.shift] {
                    viewModel.zoomToFitTimeline()
                    return true
                }

                // Option + Left/Right: Nudge selected clip(s) ±1 frame
                if mods == [.option] {
                    if event.keyCode == 123 {
                        viewModel.nudgeSelectedClips(frames: -1)
                        return true
                    }
                    if event.keyCode == 124 {
                        viewModel.nudgeSelectedClips(frames: 1)
                        return true
                    }
                }

                guard mods.isEmpty else { return false }

                switch event.keyCode {
                case 49: // Space
                    viewModel.togglePlayback()
                    return true
                case 38: // J (Shuttle reverse)
                    viewModel.shuttleReverse()
                    return true
                case 40: // K (Pause)
                    viewModel.shuttlePause()
                    return true
                case 37: // L (Shuttle forward)
                    viewModel.shuttleForward()
                    return true
                case 123: // Left Arrow (-1 frame)
                    viewModel.stepFrames(-1)
                    return true
                case 124: // Right Arrow (+1 frame)
                    viewModel.stepFrames(1)
                    return true
                case 126: // Up Arrow (Previous clip edge)
                    viewModel.jumpToPreviousClipEdge()
                    return true
                case 125: // Down Arrow (Next clip edge)
                    viewModel.jumpToNextClipEdge()
                    return true
                default:
                    return false
                }
            }
            return handled ? nil : event
        }
    }

    // MARK: - Minimal Top Bar (Import → Sync / Reset → Export)

    private var minimalTopBar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "waveform.path.ecg")
                    .foregroundStyle(.blue)
                Text(vm.snapshot.name)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                if vm.hasUnsavedChanges {
                    Circle()
                        .fill(Color.orange)
                        .frame(width: 6, height: 6)
                        .help("Unsaved changes (⌘S to save)")
                }
                if !vm.snapshot.clips.isEmpty || vm.currentProjectURL != nil {
                    Button(action: { handleCloseOrNewProject(vm: vm) }) {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Close Project / Start New Shoot (⌘W)")
                }
            }

            Divider().frame(height: 16)

            Menu {
                Button("Camera & Audio Folders... (⌘I)") {
                    presentImportPanel(vm: vm)
                }
                Button("Resolve XML / FCPXML... (⇧⌘I)") {
                    presentImportResolveXmlPanel(vm: vm)
                }
                Button("Pull Timeline from Resolve Studio") {
                    vm.pullFromResolveStudio()
                }
                Divider()
                Button("Load Sample Wedding Shoot") {
                    if vm.confirmDiscardUnsavedChangesIfNeeded(onSaveRequest: { handleQuickSaveWithResult(vm: vm) }) {
                        vm.loadSampleWeddingShoot()
                    }
                }
            } label: {
                Label("Import", systemImage: "square.and.arrow.down")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()

            if vm.isSyncing {
                Button(role: .destructive, action: { vm.cancelSync() }) {
                    Label("Cancel", systemImage: "xmark.circle")
                }
                .controlSize(.small)
                ProgressView()
                    .controlSize(.small)
                if vm.progressFraction > 0.0 {
                    ProgressView(value: vm.progressFraction)
                        .frame(width: 100)
                }
                Text(vm.progressText)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            } else {
                Button(action: { vm.runSync() }) {
                    Label(vm.hasCompletedSync ? "Re-Sync" : "Sync", systemImage: "waveform.path.ecg")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(vm.snapshot.clips.isEmpty || vm.isImporting)

                Picker("Sync Mode", selection: $vm.syncMode) {
                    Text("Normal").tag(FfiSyncMode.normal)
                    Text("Bad Audio").tag(FfiSyncMode.deepBadAudio)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .controlSize(.small)
                .frame(width: 148)
                .help("Normal: fast sample-accurate sync. Bad Audio: speech-window AGC + 4-band zero-phase rescue for heavy reverb, wind, or distant camera mics.")

                Button(action: { showSyncOptionsPopover.toggle() }) {
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: 11, weight: .semibold))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("Sync Options: Hybrid Timecode & Audio LTC")
                .popover(isPresented: $showSyncOptionsPopover, arrowEdge: .bottom) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Sync Options")
                            .font(.caption.bold())
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Timecode / Audio LTC Hybrid Sync")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                            Picker("Timecode / Audio LTC", selection: $vm.timecodeSyncPolicy) {
                                Text("Auto (Recommended)").tag(FfiTimecodeSyncPolicy.auto)
                                Text("Off (Audio Only)").tag(FfiTimecodeSyncPolicy.off)
                                Text("Force TC / LTC").tag(FfiTimecodeSyncPolicy.forceTcLtc)
                            }
                            .labelsHidden()
                            .pickerStyle(.radioGroup)
                            .controlSize(.small)
                        }
                        Text("Auto uses Audio LTC (Tentacle, Deity, RØDE Wireless PRO) & audio-confirmed jammed timecode non-destructively without overwriting camera conform TC.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(12)
                    .frame(width: 280)
                }

                if vm.hasCompletedSync {
                    Button(action: { vm.resetSync() }) {
                        Label("Reset Sync", systemImage: "arrow.counterclockwise")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("Revert clips back to pre-sync order so you can change mode and re-sync cleanly")
                }
            }

            Spacer()

            Button(action: { vm.showExportSheet = true }) {
                Label("Export...", systemImage: "square.and.arrow.up")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(vm.snapshot.clips.isEmpty)
            .help("Export to DaVinci Resolve (.otio / .fcpxml), Premiere Pro (.xml), Final Cut Pro, or Avid / Pro Tools (.aaf) (⌘E)")

            Button(action: {
                vm.showInspector.toggle()
                if vm.showInspector { vm.showUnmatchedDrawer = false }
            }) {
                Image(systemName: "sidebar.right")
            }
            .buttonStyle(.bordered)
            .tint(vm.showInspector ? .blue : nil)
            .controlSize(.small)
            .help("Toggle Clip Inspector (⌥⌘I)")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color(nsColor: NSColor(calibratedWhite: 0.12, alpha: 1.0)))
    }

    private var offlineMediaBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "externaldrive.badge.exclamationmark")
                .foregroundStyle(.orange)
            Text("\(vm.offlineClipIds.count) clip(s) offline — drive moved or unplugged.")
                .font(.caption.weight(.medium))
            Spacer()
            Button("Relink Media Folder...") {
                presentRelinkMediaPanel(vm: vm)
            }
            .buttonStyle(.borderedProminent)
            .tint(.orange)
            .controlSize(.mini)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .background(Color.orange.opacity(0.16))
    }

    // MARK: - Unified DaVinci Resolve Timeline Transport, Auto-FPS, Meter, Height & Zoom Bar

    private var unifiedTimelineToolbar: some View {
        HStack(spacing: 10) {
            // Left: Timecode, Auto-FPS menu, Sync Groups, Unmatched pill
            Text(vm.formattedPlayheadTimecode)
                .font(.system(size: 13, weight: .semibold, design: .monospaced))
                .foregroundStyle(vm.isPlaying ? Color(red: 0.98, green: 0.35, blue: 0.30) : .primary)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Color(nsColor: NSColor(calibratedWhite: 0.08, alpha: 1.0)))
                .clipShape(RoundedRectangle(cornerRadius: 4))

            Menu {
                Button {
                    vm.autoDetectTimelineFps(force: true)
                } label: {
                    if vm.isAutoFps {
                        Label("Auto-Detect from Clips", systemImage: "checkmark")
                    } else {
                        Text("Auto-Detect from Clips")
                    }
                }
                .disabled(vm.detectedClipFrameRates.isEmpty)

                if vm.detectedClipFrameRates.count > 1 {
                    let list = vm.detectedClipFrameRates.map { SyncWorkspaceViewModel.fpsLabel($0) }.joined(separator: ", ")
                    Text("Detected in shoot: \(list) fps")
                        .font(.caption)
                }

                Divider()

                ForEach(allFrameRates, id: \.0) { fps, label in
                    Button {
                        vm.setTimelineFps(fps, manualOverride: true)
                    } label: {
                        if !vm.isAutoFps && vm.snapshot.timelineFps == fps {
                            Label("\(label) fps", systemImage: "checkmark")
                        } else {
                            Text("\(label) fps")
                        }
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Text("\(SyncWorkspaceViewModel.fpsLabel(vm.snapshot.timelineFps)) fps")
                        .font(.caption.monospacedDigit())
                    if vm.isAutoFps && !vm.detectedClipFrameRates.isEmpty {
                        Text(vm.detectedClipFrameRates.count > 1 ? "AUTO·MIX" : "AUTO")
                            .font(.system(size: 8.5, weight: .bold))
                            .foregroundStyle(.green)
                            .padding(.horizontal, 3)
                            .padding(.vertical, 0.5)
                            .background(Color.green.opacity(0.16))
                            .clipShape(RoundedRectangle(cornerRadius: 2.5))
                    }
                }
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("Export Timeline Frame Rate — auto-detected from your camera clips (click to override)")

            if !vm.snapshot.islands.isEmpty {
                Menu {
                    ForEach(vm.snapshot.islands, id: \.id) { island in
                        Button("\(island.name) (\(island.clipIds.count) clips)") {
                            vm.jumpToTime(island.startSeconds)
                        }
                    }
                } label: {
                    Label("Groups (\(vm.snapshot.islands.count))", systemImage: "rectangle.3.group")
                        .font(.caption)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }

            if !vm.unmatchedClips.isEmpty {
                Button(action: {
                    vm.showUnmatchedDrawer.toggle()
                    if vm.showUnmatchedDrawer { vm.showInspector = false }
                }) {
                    Label("\(vm.unmatchedClips.count)", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption.bold())
                        .foregroundStyle(.red)
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .help("Show unmatched clips")
            }

            Spacer(minLength: 8)

            // Center: Transport Controls + J/K/L Speed Badge + Stereo Meter + Master Volume
            HStack(spacing: 4) {
                Button(action: { vm.jumpToTime(0.0) }) {
                    Image(systemName: "backward.end.fill")
                }
                .help("Jump to Start")

                Button(action: { vm.jumpToPreviousClipEdge() }) {
                    Image(systemName: "backward.frame.fill")
                }
                .help("Previous Clip Edge (↑)")

                Button(action: { vm.stepFrames(-1) }) {
                    Image(systemName: "chevron.left")
                }
                .help("Step Back 1 Frame (←)")

                Button(action: { vm.togglePlayback() }) {
                    Image(systemName: vm.isPlaying ? "pause.fill" : "play.fill")
                        .frame(width: 16)
                }
                .buttonStyle(.borderedProminent)
                .tint(vm.isPlaying ? .red : .accentColor)
                .help("Play / Pause Audio (Space • J/K/L Shuttle)")

                Button(action: { vm.stepFrames(1) }) {
                    Image(systemName: "chevron.right")
                }
                .help("Step Forward 1 Frame (→)")

                Button(action: { vm.jumpToNextClipEdge() }) {
                    Image(systemName: "forward.frame.fill")
                }
                .help("Next Clip Edge (↓)")

                if vm.isPlaying && abs(vm.audioEngine.playbackRate - 1.0) > 0.05 {
                    Text(String(format: "%+.0f×", vm.audioEngine.playbackRate))
                        .font(.caption2.bold().monospacedDigit())
                        .foregroundStyle(.orange)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 2)
                        .background(Color.orange.opacity(0.18))
                        .clipShape(RoundedRectangle(cornerRadius: 3))
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(vm.snapshot.clips.isEmpty)

            Divider().frame(height: 16)

            // Live Stereo Audio Level Meter + Master Volume
            HStack(spacing: 6) {
                StereoLevelMeterView(left: vm.audioEngine.meterLeft, right: vm.audioEngine.meterRight)
                    .frame(width: 44, height: 14)

                Image(systemName: vm.audioEngine.masterVolume <= 0.01 ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    .font(.caption2)
                    .foregroundStyle(.secondary)

                Slider(
                    value: Binding(
                        get: { Double(vm.audioEngine.masterVolume) },
                        set: { vm.audioEngine.masterVolume = Float($0) }
                    ),
                    in: 0.0...1.0
                )
                .frame(width: 58)
                .controlSize(.mini)
                .help("Master Preview Volume")
            }

            Spacer(minLength: 8)

            // Right: Follow Playhead, Frame Snap, Track Height Popover, Zoom to Fit, Logarithmic Zoom Slider
            HStack(spacing: 5) {
                Button(action: { vm.followPlayhead.toggle() }) {
                    Image(systemName: "arrow.right.to.line")
                }
                .buttonStyle(.bordered)
                .tint(vm.followPlayhead ? .blue : nil)
                .controlSize(.small)
                .help("Auto-Scroll / Follow Playhead")

                Button(action: { vm.snapToFrames.toggle() }) {
                    Image(systemName: "magnet")
                }
                .buttonStyle(.bordered)
                .tint(vm.snapToFrames ? .blue : nil)
                .controlSize(.small)
                .help("Snap Clip Drags to Frames")

                Button(action: { showHeightPopover.toggle() }) {
                    Image(systemName: "rectangle.expand.vertical")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("Track Layer Height Controls")
                .popover(isPresented: $showHeightPopover, arrowEdge: .bottom) {
                    trackHeightPopover
                }

                Divider().frame(height: 16)

                Button(action: { vm.zoomToFitTimeline() }) {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("Zoom to Fit Timeline (⇧Z)")

                Button(action: { vm.zoomOut() }) {
                    Image(systemName: "minus")
                }
                .buttonStyle(.borderless)
                .controlSize(.small)
                .help("Zoom Out (⌘-)")

                Slider(value: $vm.normalizedZoom, in: 0.0...1.0)
                    .frame(width: 96)
                    .controlSize(.mini)
                    .help("Timeline Zoom (also supports Trackpad Pinch & ⌥/⌘+Scroll)")

                Button(action: { vm.zoomIn() }) {
                    Image(systemName: "plus")
                }
                .buttonStyle(.borderless)
                .controlSize(.small)
                .help("Zoom In (⌘+)")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Color(nsColor: NSColor(calibratedWhite: 0.135, alpha: 1.0)))
    }

    private var trackHeightPopover: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Layer Height")
                .font(.caption.bold())
                .foregroundStyle(.secondary)

            HStack(spacing: 6) {
                ForEach(TrackHeightPreset.allCases, id: \.self) { preset in
                    Button(preset.rawValue) {
                        vm.applyHeightPreset(preset)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Label("Video Layers", systemImage: "video.fill")
                        .font(.caption)
                    Spacer()
                    Text("\(Int(vm.videoTrackHeight)) pt")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Slider(
                    value: Binding(
                        get: { vm.videoTrackHeight },
                        set: {
                            vm.videoTrackHeight = $0
                            for tr in vm.snapshot.tracks where tr.kind == .camera {
                                vm.customTrackHeights.removeValue(forKey: tr.id)
                            }
                        }
                    ),
                    in: TimelineLayout.minTrackHeight...TimelineLayout.maxTrackHeight
                )
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Label("Audio Layers", systemImage: "waveform")
                        .font(.caption)
                    Spacer()
                    Text("\(Int(vm.audioTrackHeight)) pt")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Slider(
                    value: Binding(
                        get: { vm.audioTrackHeight },
                        set: {
                            vm.audioTrackHeight = $0
                            for tr in vm.snapshot.tracks where tr.kind == .externalAudio {
                                vm.customTrackHeights.removeValue(forKey: tr.id)
                            }
                        }
                    ),
                    in: TimelineLayout.minTrackHeight...TimelineLayout.maxTrackHeight
                )
            }

            if !vm.customTrackHeights.isEmpty {
                Button("Reset Individual Layer Heights") {
                    vm.resetCustomTrackHeights()
                }
                .buttonStyle(.link)
                .font(.caption)
            }
        }
        .padding(14)
        .frame(width: 245)
    }

    // MARK: - Zone 3A: Scroll-Locked Resolve Track Header Column

    private func trackHeaderColumn(rows: [TimelineTrackRow], dividerY: CGFloat?) -> some View {
        VStack(spacing: 0) {
            // Exact 32 pt top header aligned with the sticky timeline ruler
            HStack {
                Text("Tracks (\(vm.snapshot.tracks.count))")
                    .font(.caption.bold())
                    .foregroundStyle(.secondary)
                Spacer()
                Text("\(vm.snapshot.clips.count) clips")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 10)
            .frame(height: TimelineLayout.rulerHeight)
            .background(Color(nsColor: NSColor(calibratedWhite: 0.145, alpha: 1.0)))

            Divider()

            GeometryReader { _ in
                ZStack(alignment: .topLeading) {
                    Color(nsColor: NSColor(calibratedWhite: 0.105, alpha: 1.0))

                    // V/A section divider line matching TimelineCanvasNSView exactly
                    if let divY = dividerY {
                        Rectangle()
                            .fill(Color(nsColor: NSColor(calibratedWhite: 0.24, alpha: 1.0)))
                            .frame(height: 2)
                            .offset(y: (divY - TimelineLayout.rulerHeight) - vm.timelineVerticalScrollY)
                    }

                    ForEach(rows) { row in
                        TrackHeaderRowView(vm: vm, row: row)
                            .frame(height: row.height)
                            .offset(y: (row.y - TimelineLayout.rulerHeight) - vm.timelineVerticalScrollY)
                    }
                }
                .clipped()
            }
        }
        .background(Color(nsColor: NSColor(calibratedWhite: 0.105, alpha: 1.0)))
    }

    // MARK: - Collapsible Clip Inspector & Unmatched Drawer

    private var collapsibleInspectorPanel: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Clip Inspector")
                    .font(.caption.bold())
                Spacer()
                Button(action: { vm.showInspector = false }) {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.plain)
            }
            .padding(10)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if let clip = vm.selectedClip {
                        let track = vm.snapshot.tracks.first(where: { $0.id == clip.trackId })
                        let isOffline = vm.offlineClipIds.contains(clip.id)

                        VStack(alignment: .leading, spacing: 4) {
                            Text(clip.name)
                                .font(.subheadline.bold())
                                .lineLimit(2)
                            if let track = track {
                                Text(track.name)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            if vm.selectedClipIds.count > 1 {
                                Text("\(vm.selectedClipIds.count) clips selected")
                                    .font(.caption2.bold())
                                    .foregroundStyle(.blue)
                            }
                        }

                        if isOffline {
                            Label("Source file offline on disk", systemImage: "exclamationmark.triangle.fill")
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }

                        // Quick Clip Controls
                        HStack(spacing: 6) {
                            Button("-1f") { vm.nudgeSelectedClips(frames: -1) }
                            Button("+1f") { vm.nudgeSelectedClips(frames: 1) }
                            Button(clip.locked ? "Unlock" : "Lock") { vm.toggleLockClip(clip.id) }
                                .tint(clip.locked ? .purple : nil)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                        Divider()

                        // Metadata Table
                        VStack(alignment: .leading, spacing: 6) {
                            inspectorRow("Timeline Start", TimelineLayout.formatTimecode(seconds: clip.timelineOffsetSeconds, fps: vm.snapshot.timelineFps))
                            if let srcTc = clip.media.startTimecodeSeconds {
                                inspectorRow("Source Start TC", TimelineLayout.formatTimecode(seconds: srcTc, fps: clip.media.frameRate ?? vm.snapshot.timelineFps))
                            } else {
                                inspectorRow("Source Start TC", "00:00:00:00 (none)")
                            }
                            if let ltcSec = clip.media.audioLtcSeconds {
                                HStack {
                                    Text("Audio LTC")
                                        .font(.caption)
                                        .foregroundStyle(.cyan)
                                    Spacer()
                                    Text(TimelineLayout.formatTimecode(seconds: ltcSec, fps: clip.media.frameRate ?? vm.snapshot.timelineFps))
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.cyan)
                                        .lineLimit(1)
                                }
                            }
                            if let clipFps = clip.media.frameRate {
                                inspectorRow("Clip FPS", "\(SyncWorkspaceViewModel.fpsLabel(clipFps)) fps\(clip.media.isVfr ? " (VFR)" : "")")
                            }
                            if clip.media.isVfr {
                                Label("Variable Frame Rate (VFR) detected — transcode to CFR (ProRes/DNxHR) if long takes drift in your NLE.", systemImage: "exclamationmark.triangle.fill")
                                    .font(.caption2)
                                    .foregroundStyle(.orange)
                                    .padding(6)
                                    .background(Color.orange.opacity(0.12))
                                    .clipShape(RoundedRectangle(cornerRadius: 6))
                            }
                            inspectorRow("Offset (sec)", String(format: "%.4f s", clip.timelineOffsetSeconds))
                            inspectorRow("Duration", String(format: "%.2f s", clip.media.durationSeconds))
                            inspectorRow("Audio Format", "\(clip.media.sampleRate / 1000) kHz • \(clip.media.channels) ch")
                            inspectorRow("Sync Status", syncStatusLabel(clip.status))
                            inspectorRow("File Size", ByteCountFormatter.string(fromByteCount: Int64(clip.media.fileSize), countStyle: .file))
                        }

                        if let dw = clip.driftWarning {
                            Divider()
                            VStack(alignment: .leading, spacing: 6) {
                                Text(String(format: "⚠️ Clock Drift: %+.1f ppm (~%.1f ms / %.2f frames)", dw.ppm, dw.estimatedSlipMs, dw.estimatedSlipFrames))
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

                        Divider()

                        Button("Reveal in Finder") {
                            let url = URL(fileURLWithPath: clip.media.path)
                            if FileManager.default.fileExists(atPath: url.path) {
                                NSWorkspace.shared.activateFileViewerSelecting([url])
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(isOffline)
                    } else {
                        Text("Click any clip on the timeline (or right-click → Show Clip Info) to inspect sync confidence, offset, audio format, and drift.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(12)
            }
        }
        .background(Color(nsColor: NSColor(calibratedWhite: 0.11, alpha: 1.0)))
    }

    private func inspectorRow(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            Text(value)
                .font(.caption.monospacedDigit())
                .lineLimit(1)
        }
    }

    private func syncStatusLabel(_ status: FfiSyncStatus) -> String {
        switch status {
        case .synced(let conf, let z):
            let tag: String
            switch conf {
            case .high: tag = "High"
            case .medium: tag = "Medium"
            case .low: tag = "Low"
            }
            return z > 0 ? "\(tag) (Z=\(String(format: "%.1f", z)))" : tag
        case .locked: return "Locked Anchor"
        case .unmatched: return "Unmatched"
        case .pending: return "Pending Sync"
        }
    }

    private var unmatchedDrawer: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Unmatched (\(vm.unmatchedClips.count))")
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
        .background(Color(nsColor: NSColor(calibratedWhite: 0.11, alpha: 1.0)))
    }

    // MARK: - Onboarding Overlay & Footer

    private var emptyOnboardingOverlay: some View {
        VStack(spacing: 12) {
            Image(systemName: "waveform.path.ecg.rectangle")
                .font(.system(size: 38))
                .foregroundStyle(.secondary)
            Text("Drop Camera & Audio Folders, Resolve XML, or a `.syncproj`")
                .font(.headline)
            Text("Drop each camera or recorder folder onto the timeline — every folder lands on its own track in chronological order with auto-detected FPS. Sync in seconds, verify waveforms & audio, and export XML or AAF to DaVinci Resolve.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 460)
            HStack(spacing: 10) {
                Button("Import Camera / Audio Folders...") {
                    presentImportPanel(vm: vm)
                }
                .buttonStyle(.borderedProminent)

                Button("Import Resolve XML...") {
                    presentImportResolveXmlPanel(vm: vm)
                }
                .buttonStyle(.bordered)

                Button("Load Sample Shoot") {
                    vm.loadSampleWeddingShoot()
                }
                .buttonStyle(.bordered)
            }
        }
        .padding(24)
        .background(.ultraThinMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }

    private var statusFooter: some View {
        HStack {
            Text(vm.progressText)
                .font(.caption)
            if let banner = vm.statusBanner {
                Text("•  \(banner)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            Text(vm.resolveStatusText)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .background(Color(nsColor: NSColor(calibratedWhite: 0.10, alpha: 1.0)))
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

// MARK: - Track Header Row (Resolve Badge, Clip Count Pill, M / S, Drag-Resize & Context Menu)

private struct TrackHeaderRowView: View {
    @Bindable var vm: SyncWorkspaceViewModel
    let row: TimelineTrackRow
    @State private var dragStartHeight: CGFloat? = nil

    var body: some View {
        let track = row.track
        let isMuted = vm.audioEngine.isTrackMuted(track.id)
        let isSoloed = vm.audioEngine.isTrackSoloed(track.id)
        let isDimmed = vm.dimmedTrackIds.contains(track.id)
        let accent = TimelineLayout.trackSwiftUIColor(kind: track.kind, colorIndex: row.colorIndex)

        ZStack(alignment: .bottom) {
            HStack(spacing: 6) {
                // Resolve-style vertical track color bar
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(accent.opacity(isDimmed ? 0.35 : 0.95))
                    .frame(width: 4)
                    .padding(.vertical, 4)

                // Track Badge (V1 / A1)
                Text(row.badge)
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(isDimmed ? Color.secondary : Color.white)
                    .frame(width: 26, height: 18)
                    .background(accent.opacity(isDimmed ? 0.20 : 0.45))
                    .clipShape(RoundedRectangle(cornerRadius: 3))

                // Track Name + Clip Count Pill
                VStack(alignment: .leading, spacing: 2) {
                    Text(track.name)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(isDimmed ? .secondary : .primary)
                        .lineLimit(1)

                    clipCountPill
                }

                Spacer(minLength: 2)

                // Audio Audition Controls: M (Mute) + S (Solo)
                HStack(spacing: 3) {
                    Button("M") {
                        vm.toggleTrackMuted(trackId: track.id)
                    }
                    .font(.system(size: 9.5, weight: .bold))
                    .buttonStyle(.borderedProminent)
                    .tint(isMuted ? .red : Color(nsColor: NSColor(calibratedWhite: 0.24, alpha: 1.0)))
                    .controlSize(.mini)
                    .help(isMuted ? "Unmute Track Audio" : "Mute Track Audio")

                    Button("S") {
                        vm.toggleTrackSoloed(trackId: track.id)
                    }
                    .font(.system(size: 9.5, weight: .bold))
                    .buttonStyle(.borderedProminent)
                    .tint(isSoloed ? .yellow : Color(nsColor: NSColor(calibratedWhite: 0.24, alpha: 1.0)))
                    .foregroundStyle(isSoloed ? .black : .white)
                    .controlSize(.mini)
                    .help(isSoloed ? "Unsolo Track Audio" : "Solo Track Audio")
                }
            }
            .padding(.horizontal, 6)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: NSColor(calibratedWhite: isDimmed ? 0.115 : 0.145, alpha: 1.0)))
            .overlay(
                Rectangle()
                    .fill(Color(nsColor: NSColor(calibratedWhite: 0.20, alpha: 0.9)))
                    .frame(height: 1),
                alignment: .bottom
            )

            // Individual track bottom-border drag-resize handle
            Rectangle()
                .fill(Color.clear)
                .frame(height: 6)
                .contentShape(Rectangle())
                .onHover { hovering in
                    if hovering {
                        NSCursor.resizeUpDown.push()
                    } else {
                        NSCursor.pop()
                    }
                }
                .gesture(
                    DragGesture(minimumDistance: 1)
                        .onChanged { value in
                            if dragStartHeight == nil {
                                dragStartHeight = row.height
                            }
                            let base = dragStartHeight ?? row.height
                            vm.setCustomTrackHeight(track.id, height: base + value.translation.height)
                        }
                        .onEnded { _ in
                            dragStartHeight = nil
                        }
                )
        }
        .contextMenu {
            Button("Rename Track...") {
                vm.beginRenameTrack(track.id)
            }

            Divider()

            Button(isMuted ? "Unmute Audio" : "Mute Audio") {
                vm.toggleTrackMuted(trackId: track.id)
            }
            Button(isSoloed ? "Unsolo Track" : "Solo Track") {
                vm.toggleTrackSoloed(trackId: track.id)
            }
            Button("Mute All Other Tracks") {
                vm.muteAllTracksExcept(trackId: track.id)
            }
            Button("Unmute & Unsolo All Tracks") {
                vm.unmuteAllTracks()
            }

            Divider()

            Button("Lock All Clips on Track") {
                vm.setTrackClipsLocked(track.id, locked: true)
            }
            Button("Unlock All Clips on Track") {
                vm.setTrackClipsLocked(track.id, locked: false)
            }

            Divider()

            Button("Move Track Up") {
                vm.moveTrackVisually(track.id, up: true)
            }
            .disabled(!vm.canMoveTrackVisually(track.id, up: true))

            Button("Move Track Down") {
                vm.moveTrackVisually(track.id, up: false)
            }
            .disabled(!vm.canMoveTrackVisually(track.id, up: false))

            Divider()

            Button("Select All Clips on Track") {
                vm.selectAllClipsOnTrack(track.id)
            }
            .disabled(row.clipCount == 0)

            Button("Jump to First Clip") {
                vm.jumpToFirstClipOnTrack(track.id)
            }
            .disabled(row.clipCount == 0)

            if track.kind == .camera {
                Divider()
                Button(track.muteScratchAudioOnExport ? "Include Camera Scratch Audio on Export" : "Mute Camera Scratch Audio on Export") {
                    vm.toggleScratchAudioMuteOnExport(trackId: track.id)
                }
            }

            Divider()

            Button("Delete Track", role: .destructive) {
                vm.deleteTrack(track.id)
            }
        }
    }

    @ViewBuilder
    private var clipCountPill: some View {
        let label = row.unmatchedCount > 0
            ? "\(row.syncedCount)/\(row.clipCount) synced"
            : "\(row.clipCount) \(row.clipCount == 1 ? "clip" : "clips")"
        let isWarn = row.unmatchedCount > 0

        Text(label)
            .font(.system(size: 9.5, weight: .medium).monospacedDigit())
            .foregroundStyle(isWarn ? Color.orange : Color.secondary)
            .padding(.horizontal, 4)
            .padding(.vertical, 0.5)
            .background(isWarn ? Color.orange.opacity(0.16) : Color.white.opacity(0.06))
            .clipShape(RoundedRectangle(cornerRadius: 3))
    }
}

// MARK: - Real-Time Stereo dB Level Meter

private struct StereoLevelMeterView: View {
    let left: Float
    let right: Float

    var body: some View {
        VStack(spacing: 2) {
            meterBar(level: CGFloat(left))
            meterBar(level: CGFloat(right))
        }
    }

    private func meterBar(level: CGFloat) -> some View {
        GeometryReader { geo in
            let clamped = max(0, min(1, level))
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(Color.white.opacity(0.10))
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(
                        LinearGradient(
                            colors: [.green, .yellow, .red],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                    )
                    .frame(width: geo.size.width * clamped)
            }
        }
    }
}

// MARK: - Rename Track Sheet

private struct RenameTrackSheet: View {
    @Bindable var vm: SyncWorkspaceViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Rename Track")
                .font(.headline)
            TextField("Track Name", text: $vm.renameTrackDraft)
                .textFieldStyle(.roundedBorder)
                .onSubmit { vm.commitRenameTrack() }
            HStack {
                Spacer()
                Button("Cancel") { vm.renamingTrackId = nil }
                    .keyboardShortcut(.cancelAction)
                Button("Rename") { vm.commitRenameTrack() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(vm.renameTrackDraft.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(18)
        .frame(width: 320)
    }
}

// MARK: - Clean NLE Export Sheet (Resolve .otio / FCPXML / Premiere Stereo XML / Avid AAF)

private struct NleExportSheet: View {
    @Bindable var vm: SyncWorkspaceViewModel

    private var formatHint: String {
        switch vm.exportFormat {
        case .otio:
            return "Native OpenTimelineIO (.otio) for DaVinci Resolve Free & Studio (17–21). Direct media linking, exact embedded SMPTE timecodes, and zero Compound Clips."
        case .fcpxml:
            return "FCPXML v\(SyncWorkspaceViewModel.fcpxmlVersionLabel(vm.fcpxmlVersion)) with Camera 1 on V1 primary storyline for DaVinci Resolve & Final Cut Pro."
        case .xmeml:
            return "Final Cut Pro 7 XML (.xml) with stereo-fixed audio tracks for Adobe Premiere Pro & DaVinci Resolve."
        case .aaf:
            return "Linked-Media AAF (.aaf) referencing original camera & recorder files on disk for Avid Media Composer, Pro Tools, and Resolve."
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Export Synced Timeline")
                        .font(.headline)
                    Text("\(vm.snapshot.name) • \(vm.snapshot.tracks.count) tracks • \(vm.snapshot.clips.count) clips • \(SyncWorkspaceViewModel.fpsLabel(vm.snapshot.timelineFps)) fps")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            // 1. Target NLE Preset Tabs
            VStack(alignment: .leading, spacing: 6) {
                Text("Target Editor")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Picker("Target Editor", selection: Binding(
                    get: { vm.exportTargetNle },
                    set: { vm.selectExportTargetNle($0) }
                )) {
                    ForEach(ExportTargetNle.allCases) { target in
                        Text(target.displayName).tag(target)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
            }

            // 2. Output Format + optional FCPXML version
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Format")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Picker("Format", selection: $vm.exportFormat) {
                        ForEach(ExportFormat.allCases) { fmt in
                            Text(fmt.displayName).tag(fmt)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 240)
                }

                if vm.exportFormat == .fcpxml {
                    HStack {
                        Text("FCPXML Version")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Picker("FCPXML Version", selection: $vm.fcpxmlVersion) {
                            ForEach(allFcpxmlVersions, id: \.0) { ver, title in
                                Text(title).tag(ver)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 240)
                    }
                }

                Text(formatHint)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.white.opacity(0.05))
                    .clipShape(RoundedRectangle(cornerRadius: 6))
            }

            Divider()

            // 3. Unmatched B-Roll & Audio Options
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Unmatched B-Roll")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Picker("Unmatched B-Roll", selection: $vm.unmatchedExportMode) {
                        Text("Keep on Camera Tracks (Tail)").tag(FfiUnmatchedExportMode.keepOnTrack)
                        Text("Group into B-Roll Track").tag(FfiUnmatchedExportMode.separateBRollTrack)
                        Text("Exclude Unmatched").tag(FfiUnmatchedExportMode.exclude)
                    }
                    .labelsHidden()
                    .frame(width: 240)
                }

                Toggle("Mute Camera Scratch Audio on Export", isOn: Binding(
                    get: { vm.allCameraScratchMutedOnExport },
                    set: { _ in vm.toggleAllCameraScratchMuteOnExport() }
                ))
                .font(.caption)

                if vm.exportFormat == .fcpxml {
                    VStack(alignment: .leading, spacing: 2) {
                        Toggle("Auto-Correct Clock Drift (<timeMap>)", isOn: $vm.applyDriftCorrectionOnExport)
                            .font(.caption)
                        Text("Off by default so DaVinci Resolve never wraps drifted clips in Compound Clips.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .padding(.leading, 20)
                    }
                }
            }

            Divider()

            // 4. Actions
            HStack {
                if vm.exportTargetNle == .resolve {
                    Button("Push to Resolve Studio") {
                        vm.showExportSheet = false
                        vm.pushToResolveStudio()
                    }
                    .buttonStyle(.bordered)
                }
                Spacer()
                Button("Cancel") {
                    vm.showExportSheet = false
                }
                .keyboardShortcut(.cancelAction)

                Button("Export \(vm.exportFormat.fileExtension.uppercased())...") {
                    let chosen = vm.exportFormat
                    vm.showExportSheet = false
                    Task { @MainActor in
                        switch chosen {
                        case .otio: presentExportOtioPanel(vm: vm)
                        case .fcpxml: presentExportFcpxmlPanel(vm: vm)
                        case .xmeml: presentExportXmemlPanel(vm: vm)
                        case .aaf: presentExportAafPanel(vm: vm)
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 490)
    }
}

// MARK: - Native macOS File Dialogs

@MainActor
private func presentExportOtioPanel(vm: SyncWorkspaceViewModel) {
    let panel = NSSavePanel()
    panel.allowedContentTypes = [UTType(filenameExtension: "otio") ?? .json]
    panel.nameFieldStringValue = "\(vm.snapshot.name)_synced.otio"
    if panel.runModal() == .OK, let url = panel.url {
        do {
            try vm.exportOtio(to: url)
        } catch {
            vm.reportStatusBanner("OpenTimelineIO export failed: \(error.localizedDescription)")
        }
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
    panel.allowedContentTypes = [UTType.xml, UTType(filenameExtension: "fcpxml") ?? .xml]
    panel.prompt = "Import Timeline XML"
    panel.message = "Select a DaVinci Resolve exported timeline (.xml or .fcpxml)"
    if panel.runModal() == .OK, let url = panel.url {
        vm.importResolveTimeline(from: url)
    }
}

@MainActor
private func presentRelinkMediaPanel(vm: SyncWorkspaceViewModel) {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.allowsMultipleSelection = false
    panel.prompt = "Relink Folder"
    panel.message = "Select the root shoot folder or drive containing your footage"
    if panel.runModal() == .OK, let url = panel.url {
        vm.relinkMediaFolder(at: url)
    }
}

@MainActor
private func presentExportFcpxmlPanel(vm: SyncWorkspaceViewModel) {
    let panel = NSSavePanel()
    panel.allowedContentTypes = [UTType(filenameExtension: "fcpxml") ?? .xml]
    panel.nameFieldStringValue = "\(vm.snapshot.name)_synced.fcpxml"

    let label = NSTextField(labelWithString: "FCPXML Version:")
    label.font = .systemFont(ofSize: 12, weight: .medium)
    let popup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 260, height: 24), pullsDown: false)
    for (_, title) in allFcpxmlVersions {
        popup.addItem(withTitle: title)
    }
    if let idx = allFcpxmlVersions.firstIndex(where: { $0.0 == vm.fcpxmlVersion }) {
        popup.selectItem(at: idx)
    }

    let accessory = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 36))
    label.frame = NSRect(x: 12, y: 9, width: 108, height: 18)
    popup.frame = NSRect(x: 124, y: 6, width: 264, height: 24)
    accessory.addSubview(label)
    accessory.addSubview(popup)
    panel.accessoryView = accessory

    if panel.runModal() == .OK, let url = panel.url {
        let selectedIdx = popup.indexOfSelectedItem
        if selectedIdx >= 0 && selectedIdx < allFcpxmlVersions.count {
            vm.fcpxmlVersion = allFcpxmlVersions[selectedIdx].0
        }
        do {
            try vm.exportFcpxml(to: url, version: vm.fcpxmlVersion, mode: .stackedTimeline)
        } catch {
            vm.reportStatusBanner("FCPXML export failed: \(error.localizedDescription)")
        }
    }
}

@MainActor
private func presentExportXmemlPanel(vm: SyncWorkspaceViewModel) {
    let panel = NSSavePanel()
    panel.allowedContentTypes = [.xml]
    panel.nameFieldStringValue = "\(vm.snapshot.name)_synced.xml"
    if panel.runModal() == .OK, let url = panel.url {
        do {
            try vm.exportXmeml(to: url)
        } catch {
            vm.reportStatusBanner("FCP7 XML export failed: \(error.localizedDescription)")
        }
    }
}

@MainActor
private func presentConformWavPanel(vm: SyncWorkspaceViewModel, clip: FfiClip) {
    let panel = NSSavePanel()
    panel.allowedContentTypes = [.wav]
    let stem = URL(fileURLWithPath: clip.media.path).deletingPathExtension().lastPathComponent
    panel.nameFieldStringValue = "\(stem)_drift_conformed.wav"
    if panel.runModal() == .OK, let url = panel.url {
        try? vm.conformDriftedWav(clipId: clip.id, to: url)
    }
}

@MainActor
private func presentExportAafPanel(vm: SyncWorkspaceViewModel) {
    let panel = NSSavePanel()
    panel.allowedContentTypes = [UTType(filenameExtension: "aaf") ?? .data]
    panel.nameFieldStringValue = "\(vm.snapshot.name)_synced.aaf"
    if panel.runModal() == .OK, let url = panel.url {
        do {
            try vm.exportLinkedAaf(to: url)
        } catch {
            vm.reportStatusBanner("AAF export failed: \(error.localizedDescription)")
        }
    }
}

@MainActor
private func handleCloseOrNewProject(vm: SyncWorkspaceViewModel) {
    guard vm.confirmDiscardUnsavedChangesIfNeeded(onSaveRequest: { handleQuickSaveWithResult(vm: vm) }) else {
        return
    }
    vm.resetToEmptyProject()
}

@MainActor
private func handleQuickSave(vm: SyncWorkspaceViewModel) {
    _ = handleQuickSaveWithResult(vm: vm)
}

@MainActor
@discardableResult
private func handleQuickSaveWithResult(vm: SyncWorkspaceViewModel) -> Bool {
    if (try? vm.saveCurrentProjectIfBound()) == true {
        return true
    }
    return presentSaveProjectPanelWithResult(vm: vm)
}

@MainActor
private func presentSaveProjectPanel(vm: SyncWorkspaceViewModel) {
    _ = presentSaveProjectPanelWithResult(vm: vm)
}

@MainActor
private func presentSaveProjectPanelWithResult(vm: SyncWorkspaceViewModel) -> Bool {
    let panel = NSSavePanel()
    panel.allowedContentTypes = [.syncproj]
    panel.nameFieldStringValue = "\(vm.snapshot.name).syncproj"
    if panel.runModal() == .OK, let url = panel.url {
        do {
            try vm.saveProject(to: url)
            return true
        } catch {
            vm.reportStatusBanner("Save failed: \(error.localizedDescription)")
            return false
        }
    }
    return false
}

@MainActor
private func presentOpenProjectPanel(vm: SyncWorkspaceViewModel) {
    let panel = NSOpenPanel()
    panel.allowedContentTypes = [.syncproj, .json]
    panel.allowsMultipleSelection = false
    if panel.runModal() == .OK, let url = panel.url {
        try? vm.openProject(from: url)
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
