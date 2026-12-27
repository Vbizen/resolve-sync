import AppKit
import SwiftUI
import UniformTypeIdentifiers

@main
struct ResolveSyncApp: App {
    @State private var vm = SyncWorkspaceViewModel()
    private let updater = UpdaterController()

    var body: some Scene {
        WindowGroup {
            SyncWorkspaceView(vm: vm, updater: updater)
                .frame(minWidth: 960, minHeight: 580)
                .preferredColorScheme(.dark)
                .onOpenURL { url in
                    vm.handleOpenedURL(url)
                }
        }
        .windowStyle(.titleBar)
        .commands {
            CommandGroup(after: .appInfo) {
                Button("Check for Updates...") {
                    updater.checkForUpdates()
                }
            }
            CommandGroup(replacing: .newItem) {
                Button("Import Timeline...") {
                    TimelinePanels.openTimeline(vm: vm)
                }
                .keyboardShortcut("i", modifiers: [.command])

                Button("Pull Timeline from DaVinci Resolve Studio") {
                    vm.pullFromResolveStudio()
                }

                Divider()

                Button("Open Project...") {
                    TimelinePanels.openProject(vm: vm)
                }
                .keyboardShortcut("o", modifiers: [.command])

                Menu("Open Recent") {
                    if vm.recentProjectURLs.isEmpty {
                        Text("No Recent Projects")
                    } else {
                        ForEach(vm.recentProjectURLs, id: \.path) { url in
                            Button(url.lastPathComponent) {
                                do {
                                    try vm.openProject(from: url)
                                } catch {
                                    vm.reportStatusBanner("Failed to open \(url.lastPathComponent): \(error.localizedDescription)")
                                }
                            }
                        }
                        Divider()
                        Button("Clear Menu") {
                            vm.clearRecentProjects()
                        }
                    }
                }

                Divider()

                Button("Save Project") {
                    _ = TimelinePanels.saveProject(vm: vm, forceSaveAs: false)
                }
                .keyboardShortcut("s", modifiers: [.command])
                .disabled(vm.snapshot.clips.isEmpty)

                Button("Save Project As...") {
                    _ = TimelinePanels.saveProject(vm: vm, forceSaveAs: true)
                }
                .keyboardShortcut("s", modifiers: [.command, .shift])
                .disabled(vm.snapshot.clips.isEmpty)

                Button("Relink Media Folder...") {
                    TimelinePanels.relinkMediaFolder(vm: vm)
                }
                .disabled(vm.snapshot.clips.isEmpty)

                Divider()

                Button("Export Synced Timeline...") {
                    vm.showExportSheet = true
                }
                .keyboardShortcut("e", modifiers: [.command])
                .disabled(vm.snapshot.clips.isEmpty)

                Button("Push to DaVinci Resolve Studio") {
                    vm.pushToResolveStudio()
                }
                .disabled(vm.snapshot.clips.isEmpty)

                Divider()

                Button("Close Project") {
                    TimelinePanels.closeProject(vm: vm)
                }
                .keyboardShortcut("w", modifiers: [.command])
                .disabled(vm.snapshot.clips.isEmpty && vm.currentProjectURL == nil)

                Divider()

                Button("Export Diagnostic Report...") {
                    TimelinePanels.exportDiagnostics(vm: vm)
                }
            }

            CommandMenu("View") {
                Button("Fit Timeline to Window") {
                    vm.zoomToFitTimeline()
                }
                .keyboardShortcut("z", modifiers: [.shift])

                Button("Zoom In") {
                    vm.zoomIn()
                }
                .keyboardShortcut("=", modifiers: [.command])

                Button("Zoom Out") {
                    vm.zoomOut()
                }
                .keyboardShortcut("-", modifiers: [.command])

                Divider()

                Menu("Track Height") {
                    ForEach(TrackHeightPreset.allCases, id: \.rawValue) { preset in
                        Button(preset.rawValue) {
                            vm.applyHeightPreset(preset)
                        }
                    }
                }

                Divider()

                Toggle("Clip Inspector", isOn: $vm.showInspector)
                    .keyboardShortcut("i", modifiers: [.command, .option])

                Toggle("Sync Log & Issues", isOn: $vm.showSyncLogPopover)
                    .keyboardShortcut("l", modifiers: [.command, .option])
            }
        }
    }
}

// MARK: - Main Workspace (3-Button Clean Roundtrip Shell)

struct SyncWorkspaceView: View {
    @Bindable var vm: SyncWorkspaceViewModel
    let updater: UpdaterController
    @State private var isDropTargeted = false

    var body: some View {
        VStack(spacing: 0) {
            topToolbar

            if let banner = vm.statusBanner {
                statusBannerBar(banner)
            }

            if vm.snapshot.clips.isEmpty && !vm.isImporting {
                emptyDropWorkspace
            } else {
                timelineWorkspace
            }

            bottomStatusBar
        }
        .background(Color(nsColor: NSColor(calibratedWhite: 0.095, alpha: 1.0)))
        .navigationTitle(vm.windowTitle)
        .onAppear {
            vm.refreshResolveStatus()
        }
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            handleFileDrop(providers)
        }
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2.5, dash: [8, 5]))
                    .background(Color.accentColor.opacity(0.08))
                    .padding(8)
                    .allowsHitTesting(false)
            }
        }
        .sheet(isPresented: $vm.showExportSheet) {
            ExportTimelineSheet(vm: vm)
        }
    }

    // MARK: - Single Clean 3-Button Top Toolbar

    private var topToolbar: some View {
        HStack(spacing: 12) {
            // Left: Timeline title + Close
            HStack(spacing: 6) {
                Image(systemName: "waveform.path.ecg.rectangle")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                Text(vm.snapshot.clips.isEmpty ? "ResolveSync" : vm.snapshot.name)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: 190, alignment: .leading)

                if !vm.snapshot.clips.isEmpty {
                    Text("\(SyncWorkspaceViewModel.fpsLabel(vm.snapshot.timelineFps)) fps")
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.white.opacity(0.07), in: Capsule())

                    Button {
                        TimelinePanels.closeProject(vm: vm)
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Close Timeline (⌘W)")
                }
            }

            Spacer(minLength: 8)

            // Center: The 3 Core Actions — Import -> Synchronize (+ Settings) -> Export
            HStack(spacing: 8) {
                Button {
                    TimelinePanels.openTimeline(vm: vm)
                } label: {
                    Label("Import", systemImage: "square.and.arrow.down")
                        .font(.system(size: 12.5, weight: .medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
                .disabled(vm.isSyncing || vm.isImporting)
                .help("Import .otio, .fcpxml, .fcpxmld, .xml, or .aaf timeline (⌘I)")

                if vm.isSyncing {
                    Button {
                        vm.cancelSync()
                    } label: {
                        Label("Stop", systemImage: "stop.fill")
                            .font(.system(size: 12.5, weight: .semibold))
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .controlSize(.regular)
                } else {
                    Button {
                        vm.runSync()
                    } label: {
                        Label("Synchronize", systemImage: "waveform.badge.magnifyingglass")
                            .font(.system(size: 12.5, weight: .semibold))
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.regular)
                    .disabled(vm.snapshot.clips.isEmpty || vm.isImporting)
                    .help("Synchronize all camera & audio tracks")
                }

                if vm.hasCompletedSync && !vm.isSyncing {
                    Button {
                        vm.resetSync()
                    } label: {
                        Image(systemName: "arrow.counterclockwise")
                            .font(.system(size: 12, weight: .medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                    .help("Reset Sync back to pre-sync state")
                }

                Button {
                    vm.showSettingsPopover.toggle()
                } label: {
                    Image(systemName: "gearshape")
                        .font(.system(size: 12.5, weight: .medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
                .help("Sync & Cleanup Settings")
                .popover(isPresented: $vm.showSettingsPopover, arrowEdge: .bottom) {
                    SyncSettingsPopover(vm: vm)
                }

                Button {
                    vm.showExportSheet = true
                } label: {
                    Label("Export...", systemImage: "square.and.arrow.up")
                        .font(.system(size: 12.5, weight: .medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
                .disabled(vm.snapshot.clips.isEmpty || vm.isSyncing)
                .help("Export Synced Timeline (⌘E)")
            }

            Spacer(minLength: 8)

            // Right: Compact Zoom, Fit, Track Height, Clip Inspector
            HStack(spacing: 6) {
                Button {
                    vm.zoomOut()
                } label: {
                    Image(systemName: "minus.magnifyingglass")
                }
                .buttonStyle(.borderless)
                .disabled(vm.snapshot.clips.isEmpty)
                .help("Zoom Out (⌘-)")

                Slider(value: $vm.normalizedZoom, in: 0.0...1.0)
                    .frame(width: 72)
                    .controlSize(.mini)
                    .disabled(vm.snapshot.clips.isEmpty)

                Button {
                    vm.zoomIn()
                } label: {
                    Image(systemName: "plus.magnifyingglass")
                }
                .buttonStyle(.borderless)
                .disabled(vm.snapshot.clips.isEmpty)
                .help("Zoom In (⌘=)")

                Button {
                    vm.zoomToFitTimeline()
                } label: {
                    Text("Fit")
                        .font(.system(size: 11, weight: .medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(vm.snapshot.clips.isEmpty)
                .help("Fit Timeline to Window (Shift+Z)")

                Menu {
                    ForEach(TrackHeightPreset.allCases, id: \.rawValue) { preset in
                        Button(preset.rawValue) {
                            vm.applyHeightPreset(preset)
                        }
                    }
                } label: {
                    Image(systemName: "rectangle.expand.vertical")
                        .font(.system(size: 12))
                }
                .menuStyle(.borderlessButton)
                .frame(width: 24)
                .disabled(vm.snapshot.clips.isEmpty)
                .help("Track Height")

                Button {
                    vm.showInspector.toggle()
                } label: {
                    Image(systemName: "sidebar.right")
                        .font(.system(size: 13))
                        .foregroundStyle(vm.showInspector ? Color.accentColor : Color.secondary)
                }
                .buttonStyle(.borderless)
                .disabled(vm.snapshot.clips.isEmpty)
                .help("Toggle Clip Inspector (⌥⌘I)")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(Color(nsColor: NSColor(calibratedWhite: 0.13, alpha: 1.0)))
        .overlay(alignment: .bottom) {
            Divider().opacity(0.45)
        }
    }

    // MARK: - Status Banner

    private func statusBannerBar(_ message: String) -> some View {
        HStack(spacing: 8) {
            Text(message)
                .font(.system(size: 11.5))
                .foregroundStyle(.primary.opacity(0.92))
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer()
            if !vm.offlineClipIds.isEmpty {
                Button("Relink Folder...") {
                    TimelinePanels.relinkMediaFolder(vm: vm)
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
            }
            Button {
                vm.reportStatusBanner(nil)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 5)
        .background(Color.accentColor.opacity(0.14))
        .overlay(alignment: .bottom) {
            Divider().opacity(0.35)
        }
    }

    // MARK: - Clean Empty State (Strictly 4-Format Timeline Roundtrip)

    private var emptyDropWorkspace: some View {
        VStack(spacing: 18) {
            Spacer()

            VStack(spacing: 14) {
                Image(systemName: "timeline.selection")
                    .font(.system(size: 42, weight: .light))
                    .foregroundStyle(Color.accentColor)

                Text("Drop a Timeline to Synchronize")
                    .font(.system(size: 19, weight: .semibold))

                Text("Export your stacked camera & recorder timeline from DaVinci Resolve, Premiere Pro, Final Cut Pro, or Avid — drop it here, click Synchronize, and export back cleanly.")
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 460)

                HStack(spacing: 8) {
                    formatBadge(".otio")
                    formatBadge(".fcpxml / .fcpxmld")
                    formatBadge(".xml (FCP7)")
                    formatBadge(".aaf")
                }

                HStack(spacing: 10) {
                    Button {
                        TimelinePanels.openTimeline(vm: vm)
                    } label: {
                        Label("Import Timeline...", systemImage: "square.and.arrow.down")
                            .font(.system(size: 13, weight: .semibold))
                            .padding(.horizontal, 6)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)

                    Button {
                        vm.pullFromResolveStudio()
                    } label: {
                        Label("Pull from Resolve Studio", systemImage: "arrow.triangle.2.circlepath")
                            .font(.system(size: 12.5, weight: .medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                }
                .padding(.top, 4)

                if !vm.recentProjectURLs.isEmpty {
                    HStack(spacing: 8) {
                        Text("Recent:")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                        ForEach(vm.recentProjectURLs.prefix(3), id: \.path) { url in
                            Button(url.deletingPathExtension().lastPathComponent) {
                                try? vm.openProject(from: url)
                            }
                            .buttonStyle(.link)
                            .font(.system(size: 11))
                        }
                    }
                    .padding(.top, 2)
                }
            }
            .padding(32)
            .background(
                RoundedRectangle(cornerRadius: 14)
                    .fill(Color(nsColor: NSColor(calibratedWhite: 0.125, alpha: 1.0)))
                    .overlay(
                        RoundedRectangle(cornerRadius: 14)
                            .strokeBorder(Color.white.opacity(0.09), lineWidth: 1)
                    )
            )

            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func formatBadge(_ label: String) -> some View {
        Text(label)
            .font(.system(size: 11, weight: .medium, design: .monospaced))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Color.white.opacity(0.06), in: Capsule())
    }

    // MARK: - Read-Only Color-Coded Metal Timeline Map + Track Headers + Inspector

    private var timelineWorkspace: some View {
        let layout = vm.timelineLayoutResult

        return HStack(spacing: 0) {
            // Left: Read-Only Track Headers (V1..Vn / A1..An, clip count, duration — NO M/S buttons)
            ReadOnlyTrackHeaderColumn(
                rows: layout.rows,
                dividerY: layout.dividerY,
                totalHeight: layout.totalContentHeight,
                verticalScrollY: vm.timelineVerticalScrollY,
                onToggleScratchMute: { tid in
                    vm.toggleScratchAudioMuteOnExport(trackId: tid)
                },
                onScrollDelta: { dy in
                    let nextY = max(0, vm.timelineVerticalScrollY - dy)
                    vm.timelineVerticalScrollY = nextY
                    vm.externalVerticalScrollY = nextY
                }
            )
            .frame(width: 205)
            .background(Color(nsColor: NSColor(calibratedWhite: 0.115, alpha: 1.0)))
            .overlay(alignment: .trailing) {
                Divider().opacity(0.45)
            }

            // Center: Pure Read-Only Color-Coded Metal Timeline Map
            WaveformTimelineView(
                snapshot: vm.snapshot,
                rows: layout.rows,
                dividerY: layout.dividerY,
                totalContentHeight: layout.totalContentHeight,
                mipmaps: vm.mipmaps,
                offlineClipIds: vm.offlineClipIds,
                pixelsPerSecond: vm.pixelsPerSecond,
                minPixelsPerSecond: vm.minPixelsPerSecond,
                maxPixelsPerSecond: vm.maxPixelsPerSecond,
                selectedClipId: vm.selectedClipId,
                scrollToRequest: vm.scrollToRequest,
                externalVerticalScrollY: vm.externalVerticalScrollY,
                onSelectClip: { cid, openInspector in
                    vm.selectClip(cid, openInspector: openInspector)
                },
                onZoomChange: { nextPps in
                    vm.setZoom(nextPps)
                },
                onVerticalScrollChange: { scrollY in
                    vm.timelineVerticalScrollY = scrollY
                },
                onViewportWidthChange: { width in
                    vm.timelineViewportWidth = width
                },
                onClipContextAction: { action in
                    switch action {
                    case .showInfo(let cid):
                        vm.selectClip(cid, openInspector: true)
                    case .revealInFinder(let cid):
                        if let clip = vm.snapshot.clips.first(where: { $0.id == cid }) {
                            vm.revealClipInFinder(clip)
                        }
                    }
                },
                onZoomToFit: {
                    vm.zoomToFitTimeline()
                }
            )

            // Right: Optional Read-Only Clip Inspector
            if vm.showInspector {
                Divider().opacity(0.45)
                ClipInspectorSidebar(vm: vm)
                    .frame(width: 265)
                    .background(Color(nsColor: NSColor(calibratedWhite: 0.115, alpha: 1.0)))
            }
        }
    }

    // MARK: - Bottom Status Bar + Clickable Sync Log & Issues Popover

    private var bottomStatusBar: some View {
        HStack(spacing: 12) {
            if vm.isSyncing || vm.isImporting {
                ProgressView(value: vm.isSyncing ? vm.progressFraction : nil)
                    .progressViewStyle(.linear)
                    .frame(width: 120)
                    .controlSize(.small)
                Text(vm.progressText)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
            } else if vm.snapshot.clips.isEmpty {
                Text(vm.resolveStatusText)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            } else {
                HStack(spacing: 10) {
                    Text("\(vm.snapshot.tracks.count) tracks")
                    Text("•")
                    Text("\(vm.snapshot.clips.count) clips")
                    if vm.hasCompletedSync {
                        Text("•")
                        Text("\(vm.syncedClipsCount) synced")
                            .foregroundStyle(Color(red: 0.30, green: 0.86, blue: 0.54))
                        if !vm.snapshot.islands.isEmpty {
                            Text("•")
                            Text("\(vm.snapshot.islands.count) group(s)")
                        }
                    }
                    Text("•")
                    Text(vm.formattedTotalMediaSize)
                    if let metrics = vm.lastMetrics {
                        Text("•")
                        Text(metrics.totalMs < 1000
                             ? "\(metrics.totalMs) ms"
                             : String(format: "%.1fs", Double(metrics.totalMs) / 1000.0))
                    }
                }
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.secondary)
            }

            Spacer()

            if !vm.snapshot.clips.isEmpty {
                Button {
                    vm.showSyncLogPopover.toggle()
                } label: {
                    HStack(spacing: 5) {
                        if vm.issueCount > 0 {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                            Text("Sync Log (\(vm.issueCount) \(vm.issueCount == 1 ? "issue" : "issues"))")
                                .foregroundStyle(.orange)
                        } else {
                            Image(systemName: vm.hasCompletedSync ? "checkmark.circle.fill" : "list.bullet.rectangle")
                                .foregroundStyle(vm.hasCompletedSync ? Color(red: 0.30, green: 0.86, blue: 0.54) : .secondary)
                            Text("Sync Log")
                                .foregroundStyle(.secondary)
                        }
                    }
                    .font(.system(size: 11, weight: .medium))
                }
                .buttonStyle(.plain)
                .popover(isPresented: $vm.showSyncLogPopover, arrowEdge: .top) {
                    SyncLogPopoverView(vm: vm)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(Color(nsColor: NSColor(calibratedWhite: 0.125, alpha: 1.0)))
        .overlay(alignment: .top) {
            Divider().opacity(0.45)
        }
    }

    private func handleFileDrop(_ providers: [NSItemProvider]) -> Bool {
        var matched = false
        for provider in providers {
            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                matched = true
                provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                    let resolvedURL: URL?
                    if let data = item as? Data {
                        resolvedURL = URL(dataRepresentation: data, relativeTo: nil)
                    } else if let url = item as? URL {
                        resolvedURL = url
                    } else {
                        resolvedURL = nil
                    }
                    if let url = resolvedURL {
                        Task { @MainActor in
                            vm.importTimelineURLs([url])
                        }
                    }
                }
                break
            }
        }
        return matched
    }
}

// MARK: - Single Compact Sync & Cleanup Settings Popover

private struct SyncSettingsPopover: View {
    @Bindable var vm: SyncWorkspaceViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Synchronization Settings")
                .font(.system(size: 13, weight: .semibold))

            VStack(alignment: .leading, spacing: 6) {
                Text("Audio Sync Mode")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                Picker("Sync Mode", selection: $vm.syncMode) {
                    Text("Normal (Fast)").tag(FfiSyncMode.normal)
                    Text("Bad Audio (Reverb Rescue)").tag(FfiSyncMode.deepBadAudio)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("Timecode / Audio LTC")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                Picker("Timecode Policy", selection: $vm.timecodeSyncPolicy) {
                    Text("Auto (Safe)").tag(FfiTimecodeSyncPolicy.auto)
                    Text("Off (Pure Audio)").tag(FfiTimecodeSyncPolicy.off)
                    Text("Force TC / LTC").tag(FfiTimecodeSyncPolicy.forceTcLtc)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("Clip Order Hint")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                Picker("Clip Order", selection: $vm.clipOrderPolicy) {
                    Text("Auto (Wrong-Clock Safe)").tag(FfiClipOrderPolicy.auto)
                    Text("By Date & Time").tag(FfiClipOrderPolicy.byDateTime)
                    Text("By Filename").tag(FfiClipOrderPolicy.byFilename)
                    Text("Ignore Order").tag(FfiClipOrderPolicy.ignore)
                }
                .labelsHidden()
            }

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                Text("Unsynced Clips Placement")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                Picker("Unsynced Clips", selection: $vm.unmatchedExportMode) {
                    Text("Chronological on Track").tag(FfiUnmatchedExportMode.chronologicalInPlace)
                    Text("Keep at Track Tail").tag(FfiUnmatchedExportMode.keepOnTrack)
                    Text("Separate B-Roll Track").tag(FfiUnmatchedExportMode.separateBRollTrack)
                    Text("Exclude from Export").tag(FfiUnmatchedExportMode.exclude)
                }
                .labelsHidden()
            }

            VStack(alignment: .leading, spacing: 8) {
                Toggle("Remove Common Gaps (> 2s -> 1s)", isOn: $vm.removeCommonGaps)
                    .font(.system(size: 12))
                Toggle("Cut Lone Recorder Audio (±2s handles)", isOn: $vm.cutLoneRecorderAudio)
                    .font(.system(size: 12))
            }
        }
        .padding(16)
        .frame(width: 310)
    }
}

// MARK: - Clean Export Popup Sheet (Output Location + Format + Zero-Compound-Clip Drift Fix)

private struct ExportTimelineSheet: View {
    @Bindable var vm: SyncWorkspaceViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var exportError: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Label("Export Synced Timeline", systemImage: "square.and.arrow.up")
                    .font(.system(size: 15, weight: .semibold))
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }

            // 1. Output Location & Filename right inside the popup
            VStack(alignment: .leading, spacing: 8) {
                Text("Output File")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.secondary)

                HStack(spacing: 8) {
                    TextField("Filename", text: $vm.exportFileBaseName)
                        .textFieldStyle(.roundedBorder)
                    Text(".\(vm.exportFormat.fileExtension)")
                        .font(.system(size: 12, weight: .medium, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .frame(width: 58, alignment: .leading)
                }

                HStack(spacing: 8) {
                    Image(systemName: "folder")
                        .foregroundStyle(.secondary)
                    Text(vm.exportDirectoryURL.path)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Button("Choose Folder...") {
                        let panel = NSOpenPanel()
                        panel.canChooseDirectories = true
                        panel.canChooseFiles = false
                        panel.canCreateDirectories = true
                        panel.directoryURL = vm.exportDirectoryURL
                        if panel.runModal() == .OK, let dir = panel.url {
                            vm.exportDirectoryURL = dir
                        }
                    }
                    .controlSize(.small)
                }
            }
            .padding(12)
            .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))

            // 2. Target Editor + Format Switcher
            VStack(alignment: .leading, spacing: 10) {
                Text("Target Editor & Format")
                    .font(.system(size: 11.5, weight: .semibold))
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

                HStack(spacing: 10) {
                    Picker("Format", selection: $vm.exportFormat) {
                        ForEach(ExportFormat.allCases) { fmt in
                            Text(fmt.displayName).tag(fmt)
                        }
                    }
                    .labelsHidden()

                    if vm.exportFormat == .fcpxml {
                        Picker("Version", selection: $vm.fcpxmlVersion) {
                            Text("v1.9 (Legacy Resolve)").tag(FfiFcpXmlVersion.v19)
                            Text("v1.10 (Universal)").tag(FfiFcpXmlVersion.v110)
                            Text("v1.11").tag(FfiFcpXmlVersion.v111)
                            Text("v1.13 (Latest)").tag(FfiFcpXmlVersion.v113)
                        }
                        .labelsHidden()
                        .frame(width: 170)
                    }
                }
            }

            // 3. Audio Scratch Mute + Zero-Compound-Clip Drift Fix
            VStack(alignment: .leading, spacing: 10) {
                Toggle(isOn: Binding(
                    get: { vm.allCameraScratchMutedOnExport },
                    set: { _ in vm.toggleAllCameraScratchMuteOnExport() }
                )) {
                    Text("Mute Camera Scratch Audio on Export")
                        .font(.system(size: 12.5))
                }

                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Text("Clock Drift Handling (Zero Compound Clips)")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        if !vm.driftedClips.isEmpty {
                            Text("\(vm.driftedClips.count) drifted clip(s)")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(.orange)
                        }
                    }

                    Picker("Clock Drift", selection: $vm.driftExportMode) {
                        Text("Off — Markers Only (Default)").tag(FfiDriftExportMode.off)
                        Text("Auto-Split Long Audio at Silence").tag(FfiDriftExportMode.autoSplitAtSilence)
                        Text("Auto-Bake Drift-Free WAVs (_ConformedAudio/)").tag(FfiDriftExportMode.autoBakeWav)
                    }
                    .labelsHidden()
                }
            }

            if let err = exportError {
                Text(err)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.red)
                    .lineLimit(3)
            }

            Divider()

            HStack {
                Button {
                    vm.pushToResolveStudio()
                    dismiss()
                } label: {
                    Label("Push to Resolve Studio", systemImage: "paperplane")
                }
                .buttonStyle(.bordered)

                Spacer()

                Button {
                    do {
                        let outURL = try vm.performConfiguredExport()
                        exportError = nil
                        dismiss()
                        NSWorkspace.shared.activateFileViewerSelecting([outURL])
                    } catch {
                        exportError = error.localizedDescription
                    }
                } label: {
                    Text("Export .\(vm.exportFormat.fileExtension.uppercased())")
                        .font(.system(size: 13, weight: .semibold))
                        .padding(.horizontal, 8)
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 510)
    }
}

// MARK: - Read-Only Track Header Column (NO M/S playback buttons)

private struct ReadOnlyTrackHeaderColumn: View {
    let rows: [TimelineTrackRow]
    let dividerY: CGFloat?
    let totalHeight: CGFloat
    let verticalScrollY: CGFloat
    let onToggleScratchMute: (UInt32) -> Void
    let onScrollDelta: (CGFloat) -> Void

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.clear

            // Track header rows scrolled in sync with canvas
            ZStack(alignment: .topLeading) {
                ForEach(rows) { row in
                    HStack(spacing: 7) {
                        Text(row.badge)
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(TimelineLayout.trackBadgeColor(kind: row.track.kind), in: RoundedRectangle(cornerRadius: 4))

                        VStack(alignment: .leading, spacing: 2) {
                            Text(row.track.name)
                                .font(.system(size: 11.5, weight: .medium))
                                .lineLimit(1)
                                .truncationMode(.tail)

                            HStack(spacing: 5) {
                                Text("\(row.clipCount) \(row.clipCount == 1 ? "clip" : "clips")")
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                Text("•")
                                    .font(.system(size: 9))
                                    .foregroundStyle(.tertiary)
                                Text(TimelineLayout.formatShortDuration(row.totalDurationSeconds))
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(.secondary)
                            }
                        }

                        Spacer(minLength: 2)

                        if row.track.kind == .camera {
                            Button {
                                onToggleScratchMute(row.id)
                            } label: {
                                Image(systemName: row.track.muteScratchAudioOnExport ? "speaker.slash.fill" : "speaker.wave.2")
                                    .font(.system(size: 11))
                                    .foregroundStyle(row.track.muteScratchAudioOnExport ? .orange : .secondary)
                            }
                            .buttonStyle(.plain)
                            .help(row.track.muteScratchAudioOnExport
                                  ? "Camera scratch audio muted on export (click to unmute)"
                                  : "Mute camera scratch audio on export")
                        }
                    }
                    .padding(.horizontal, 9)
                    .frame(width: 205, height: row.height, alignment: .leading)
                    .background(Color(nsColor: NSColor(calibratedWhite: 0.125, alpha: 1.0)))
                    .overlay(alignment: .bottom) {
                        Divider().opacity(0.35)
                    }
                    .offset(y: row.y - verticalScrollY)
                }

                if let divY = dividerY {
                    Rectangle()
                        .fill(Color(nsColor: NSColor(calibratedWhite: 0.06, alpha: 1.0)))
                        .frame(width: 205, height: 6)
                        .offset(y: divY - 3 - verticalScrollY)
                }
            }
            .clipped()

            // Sticky top-left corner matching ruler height
            HStack {
                Text("TRACKS")
                    .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .padding(.horizontal, 10)
            .frame(width: 205, height: TimelineLayout.rulerHeight)
            .background(Color(nsColor: NSColor(calibratedWhite: 0.145, alpha: 1.0)))
            .overlay(alignment: .bottom) {
                Divider().opacity(0.55)
            }
        }
    }
}

// MARK: - Read-Only Clip Inspector Sidebar

private struct ClipInspectorSidebar: View {
    @Bindable var vm: SyncWorkspaceViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Clip Inspector")
                    .font(.system(size: 12.5, weight: .semibold))
                Spacer()
                Button {
                    vm.showInspector = false
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }

            Divider().opacity(0.45)

            if let clip = vm.selectedClip {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(clip.name)
                            .font(.system(size: 13, weight: .semibold))
                            .lineLimit(2)

                        if let note = clip.syncNote, !note.isEmpty {
                            Text(note)
                                .font(.system(size: 11, weight: .medium))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(statusTint(for: clip).opacity(0.16), in: RoundedRectangle(cornerRadius: 6))
                                .foregroundStyle(statusTint(for: clip))
                        }

                        if clip.media.isVfr {
                            Label("Variable Frame Rate (VFR) detected", systemImage: "exclamationmark.triangle.fill")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(.orange)
                        }

                        if vm.offlineClipIds.contains(clip.id) {
                            Label("Media Offline — file not found on disk", systemImage: "externaldrive.badge.xmark")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(.red)
                        }

                        Divider().opacity(0.35)

                        inspectorRow("Timeline Offset", TimelineLayout.formatTimecode(seconds: clip.timelineOffsetSeconds, fps: vm.snapshot.timelineFps))
                        inspectorRow("Active Duration", TimelineLayout.formatShortDuration(clip.activeDurationSeconds))
                        if clip.sourceInSeconds > 0.001 {
                            inspectorRow("Source Trim In", String(format: "%.2fs", clip.sourceInSeconds))
                        }
                        if let fps = clip.media.frameRate {
                            inspectorRow("Clip FPS", "\(SyncWorkspaceViewModel.fpsLabel(fps)) fps")
                        }
                        if let tc = clip.media.startTimecodeSeconds {
                            inspectorRow("Source Start TC", TimelineLayout.formatTimecode(seconds: tc, fps: clip.media.frameRate ?? vm.snapshot.timelineFps))
                        }
                        if let ltc = clip.media.audioLtcSeconds {
                            inspectorRow("Audio LTC", TimelineLayout.formatTimecode(seconds: ltc, fps: vm.snapshot.timelineFps))
                        }
                        inspectorRow("Audio", "\(clip.media.sampleRate) Hz • \(clip.media.channels) ch")
                        if let dw = clip.driftWarning {
                            inspectorRow("Clock Drift", String(format: "%+.1f ppm (~%.2f frames)", dw.ppm, dw.estimatedSlipFrames))
                        }
                        if let islId = clip.islandId {
                            inspectorRow("Sync Group", "Group \(islId + 1)")
                        }

                        Divider().opacity(0.35)

                        Text(clip.media.path)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)

                        Button {
                            vm.revealClipInFinder(clip)
                        } label: {
                            Label("Reveal in Finder", systemImage: "folder")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
            } else {
                Spacer()
                VStack(spacing: 6) {
                    Image(systemName: "hand.tap")
                        .font(.system(size: 22))
                        .foregroundStyle(.tertiary)
                    Text("Click any clip on the timeline to inspect sync diagnostics & metadata.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                Spacer()
            }
        }
        .padding(12)
    }

    private func inspectorRow(_ key: String, _ value: String) -> some View {
        HStack {
            Text(key)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            Spacer()
            Text(value)
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .lineLimit(1)
        }
    }

    private func statusTint(for clip: FfiClip) -> Color {
        if clip.driftWarning != nil { return .orange }
        switch clip.status {
        case .synced(let conf, _):
            switch conf {
            case .high: return Color(red: 0.30, green: 0.86, blue: 0.54)
            case .medium: return .blue
            case .low: return .yellow
            }
        case .locked: return .purple
        case .unmatched: return .red
        case .pending: return .secondary
        }
    }
}

// MARK: - Clickable Sync Log & Issues Popover

private struct SyncLogPopoverView: View {
    @Bindable var vm: SyncWorkspaceViewModel
    @State private var showIssuesOnly = false

    private var filteredClips: [FfiClip] {
        let base = vm.snapshot.clips
        if !showIssuesOnly { return base }
        return base.filter { clip in
            if clip.status == .unmatched || clip.driftWarning != nil || clip.media.isVfr || vm.offlineClipIds.contains(clip.id) {
                return true
            }
            if case .synced(let conf, _) = clip.status, conf == .low {
                return true
            }
            return false
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Sync Log & Diagnostics")
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                Toggle("Issues Only", isOn: $showIssuesOnly)
                    .toggleStyle(.checkbox)
                    .font(.system(size: 11))
            }

            Divider()

            if filteredClips.isEmpty {
                Text(showIssuesOnly ? "No issues detected — all clips synced cleanly." : "No clips loaded.")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 80, alignment: .center)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(filteredClips, id: \.id) { clip in
                            Button {
                                vm.jumpToClip(clip, openInspector: true)
                                vm.showSyncLogPopover = false
                            } label: {
                                HStack(spacing: 8) {
                                    Circle()
                                        .fill(dotColor(for: clip))
                                        .frame(width: 7, height: 7)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(clip.name)
                                            .font(.system(size: 11.5, weight: .medium))
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                                        Text(clip.syncNote ?? defaultNote(for: clip))
                                            .font(.system(size: 10.5))
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                    Spacer()
                                    if clip.media.isVfr {
                                        Text("VFR")
                                            .font(.system(size: 9, weight: .bold))
                                            .padding(.horizontal, 4)
                                            .padding(.vertical, 1)
                                            .background(Color.orange.opacity(0.22), in: Capsule())
                                            .foregroundStyle(.orange)
                                    }
                                    Image(systemName: "chevron.right")
                                        .font(.system(size: 9))
                                        .foregroundStyle(.tertiary)
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .background(Color.white.opacity(0.03), in: RoundedRectangle(cornerRadius: 6))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .frame(maxHeight: 320)
            }
        }
        .padding(14)
        .frame(width: 390)
    }

    private func dotColor(for clip: FfiClip) -> Color {
        if vm.offlineClipIds.contains(clip.id) || clip.status == .unmatched { return .red }
        if clip.driftWarning != nil { return .orange }
        if case .synced(let conf, _) = clip.status {
            return conf == .low ? .yellow : Color(red: 0.30, green: 0.86, blue: 0.54)
        }
        return .secondary
    }

    private func defaultNote(for clip: FfiClip) -> String {
        if vm.offlineClipIds.contains(clip.id) { return "Media offline" }
        switch clip.status {
        case .pending: return "Pending synchronization"
        case .synced: return "Synced"
        case .locked: return "Locked"
        case .unmatched: return "Unmatched"
        }
    }
}

// MARK: - Native macOS File Dialog Helpers

@MainActor
private enum TimelinePanels {
    static let timelineContentTypes: [UTType] = {
        let exts = ["otio", "fcpxml", "fcpxmld", "xml", "aaf", "syncproj"]
        return exts.compactMap { UTType(filenameExtension: $0) } + [.xml]
    }()

    static func openTimeline(vm: SyncWorkspaceViewModel) {
        let panel = NSOpenPanel()
        panel.title = "Import Timeline"
        panel.message = "Choose a timeline file (.otio, .fcpxml, .fcpxmld, .xml, .aaf) or ResolveSync project (.syncproj)."
        panel.allowedContentTypes = timelineContentTypes
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            vm.importTimelineURLs([url])
        }
    }

    static func openProject(vm: SyncWorkspaceViewModel) {
        let panel = NSOpenPanel()
        panel.title = "Open ResolveSync Project"
        if let syncprojType = UTType(filenameExtension: "syncproj") {
            panel.allowedContentTypes = [syncprojType]
        }
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        if panel.runModal() == .OK, let url = panel.url {
            do {
                try vm.openProject(from: url)
            } catch {
                vm.reportStatusBanner("Failed to open \(url.lastPathComponent): \(error.localizedDescription)")
            }
        }
    }

    @discardableResult
    static func saveProject(vm: SyncWorkspaceViewModel, forceSaveAs: Bool) -> Bool {
        if !forceSaveAs, let saved = try? vm.saveCurrentProjectIfBound(), saved {
            return true
        }
        let panel = NSSavePanel()
        panel.title = "Save ResolveSync Project"
        panel.nameFieldStringValue = "\(vm.snapshot.name).syncproj"
        if let syncprojType = UTType(filenameExtension: "syncproj") {
            panel.allowedContentTypes = [syncprojType]
        }
        guard panel.runModal() == .OK, let url = panel.url else {
            return false
        }
        do {
            try vm.saveProject(to: url)
            return true
        } catch {
            vm.reportStatusBanner("Failed to save project: \(error.localizedDescription)")
            return false
        }
    }

    static func closeProject(vm: SyncWorkspaceViewModel) {
        let ok = vm.confirmDiscardUnsavedChangesIfNeeded {
            saveProject(vm: vm, forceSaveAs: false)
        }
        if ok {
            vm.resetToEmptyProject()
        }
    }

    static func relinkMediaFolder(vm: SyncWorkspaceViewModel) {
        let panel = NSOpenPanel()
        panel.title = "Relink Offline Media Folder"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        if panel.runModal() == .OK, let dir = panel.url {
            vm.relinkMediaFolder(at: dir)
        }
    }

    static func exportDiagnostics(vm: SyncWorkspaceViewModel) {
        let panel = NSSavePanel()
        panel.title = "Export Diagnostic Report"
        panel.nameFieldStringValue = "ResolveSync-Diagnostics.json"
        panel.allowedContentTypes = [.json]
        if panel.runModal() == .OK, let url = panel.url {
            do {
                try DiagnosticExporter.export(from: vm, to: url)
                vm.reportStatusBanner("Exported diagnostic report to \(url.lastPathComponent)")
            } catch {
                vm.reportStatusBanner("Failed to export diagnostics: \(error.localizedDescription)")
            }
        }
    }
}
