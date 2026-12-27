import SwiftUI
import UniformTypeIdentifiers

/// Main workspace shell using native macOS unified toolbar, native `.inspector`,
/// isolated `BottomStatusBarView`, and 120 Hz `WaveformTimelineView`.
///
/// Strict 3-button workflow preserved:
/// `Import` (⌘I) → `Synchronize` / `Stop` [+ `Reset`] + `⚙️` Settings → `Export...` (⌘E).
struct SyncWorkspaceView: View {
    @Bindable var vm: SyncWorkspaceViewModel
    let updater: UpdaterController
    @State private var isDropTargeted = false

    var body: some View {
        VStack(spacing: 0) {
            if let banner = vm.statusBanner {
                statusBannerBar(banner)
            }

            if vm.snapshot.clips.isEmpty && !vm.progress.isImporting {
                EmptyTimelineDropView(vm: vm)
            } else {
                WaveformTimelineView(
                    snapshot: vm.snapshot,
                    derived: vm.derived,
                    mipmaps: vm.mipmaps,
                    offlineClipIds: vm.offlineClipIds,
                    dataRevision: vm.timelineDataRevision,
                    selectionRevision: vm.selectionRevision,
                    isSyncing: vm.progress.isSyncing,
                    pixelsPerSecond: vm.pixelsPerSecond,
                    minPixelsPerSecond: vm.minPixelsPerSecond,
                    maxPixelsPerSecond: vm.maxPixelsPerSecond,
                    selectedClipId: vm.selectedClipId,
                    scrollToRequest: vm.scrollToRequest,
                    onSelectClip: { cid, openInspector in
                        vm.selectClip(cid, openInspector: openInspector)
                    },
                    onZoomChange: { nextPps in
                        vm.setZoom(nextPps)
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
                    },
                    onToggleScratchMute: { tid in
                        vm.toggleScratchAudioMuteOnExport(trackId: tid)
                    }
                )
            }

            BottomStatusBarView(vm: vm, progress: vm.progress)
        }
        .background(DesignTokens.Colors.timelineCanvasSwiftUI)
        .navigationTitle(vm.windowTitle)
        .navigationSubtitle(vm.windowSubtitle)
        .toolbar {
            workspaceToolbarContent
        }
        .inspector(isPresented: $vm.showInspector) {
            ClipInspectorView(vm: vm)
                .inspectorColumnWidth(min: 240, ideal: 270, max: 340)
        }
        .task {
            await vm.performDeferredStartupTasks()
        }
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            handleFileDrop(providers)
        }
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: DesignTokens.Radius.panel)
                    .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2.5, dash: [8, 5]))
                    .background(Color.accentColor.opacity(0.08))
                    .padding(DesignTokens.Space.sm)
                    .allowsHitTesting(false)
            }
        }
        .sheet(isPresented: $vm.showExportSheet) {
            ExportTimelineSheet(vm: vm, exportConfig: vm.exportConfig, progress: vm.progress)
        }
    }

    // MARK: - Native macOS Unified Toolbar (Strict 3-Button Core Workflow)

    @ToolbarContentBuilder
    private var workspaceToolbarContent: some ToolbarContent {
        if !vm.snapshot.clips.isEmpty {
            ToolbarItem(placement: .navigation) {
                Button {
                    TimelinePanels.closeProject(vm: vm)
                } label: {
                    Label("Close Timeline", systemImage: "xmark.circle")
                }
                .help("Close Timeline (⌘W)")
                .accessibilityLabel("Close Timeline")
            }
        }

        // Center: The 3 Core Actions — Import -> Synchronize (+ Settings) -> Export
        ToolbarItem(placement: .principal) {
            HStack(spacing: DesignTokens.Space.sm) {
                Button {
                    TimelinePanels.openTimeline(vm: vm)
                } label: {
                    Label("Import", systemImage: "square.and.arrow.down")
                }
                .buttonStyle(.bordered)
                .disabled(vm.progress.isSyncing || vm.progress.isImporting)
                .help("Import .otio, .fcpxml, .fcpxmld, .xml, or .aaf timeline (⌘I)")
                .accessibilityLabel("Import Timeline")

                if vm.progress.isSyncing {
                    Button {
                        vm.cancelSync()
                    } label: {
                        Label("Stop", systemImage: "stop.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .help("Stop Synchronization")
                    .accessibilityLabel("Stop Synchronization")
                } else {
                    Button {
                        vm.runSync()
                    } label: {
                        Label("Synchronize", systemImage: "waveform.badge.magnifyingglass")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(vm.snapshot.clips.isEmpty || vm.progress.isImporting)
                    .help("Synchronize all camera and audio tracks")
                    .accessibilityLabel("Synchronize Timeline")
                }

                if vm.derived.hasCompletedSync && !vm.progress.isSyncing {
                    Button {
                        vm.resetSync()
                    } label: {
                        Image(systemName: "arrow.counterclockwise")
                    }
                    .buttonStyle(.bordered)
                    .help("Reset Sync back to pre-sync state")
                    .accessibilityLabel("Reset Sync")
                }

                Button {
                    vm.showSettingsPopover.toggle()
                } label: {
                    Image(systemName: "gearshape")
                }
                .buttonStyle(.bordered)
                .disabled(vm.progress.isSyncing)
                .help("Sync & Cleanup Settings")
                .accessibilityLabel("Synchronization Settings")
                .popover(isPresented: $vm.showSettingsPopover, arrowEdge: .bottom) {
                    SyncSettingsView(vm: vm, exportConfig: vm.exportConfig, isSettingsWindow: false)
                }

                Button {
                    vm.showExportSheet = true
                } label: {
                    Label("Export...", systemImage: "square.and.arrow.up")
                }
                .buttonStyle(.bordered)
                .disabled(vm.snapshot.clips.isEmpty || vm.progress.isSyncing || vm.progress.isExporting)
                .help("Export Synced Timeline (⌘E)")
                .accessibilityLabel("Export Synced Timeline")
            }
        }

        // Trailing: Compact Read-Only Navigation (Zoom, Fit, Track Height, Clip Inspector)
        ToolbarItemGroup(placement: .primaryAction) {
            HStack(spacing: 4) {
                Button {
                    vm.zoomOut()
                } label: {
                    Image(systemName: "minus.magnifyingglass")
                }
                .buttonStyle(.borderless)
                .disabled(vm.snapshot.clips.isEmpty)
                .help("Zoom Out (⌘-)")
                .accessibilityLabel("Zoom Out")

                Slider(value: $vm.normalizedZoom, in: 0.0...1.0)
                    .frame(width: 72)
                    .controlSize(.mini)
                    .disabled(vm.snapshot.clips.isEmpty)
                    .accessibilityLabel("Timeline Zoom")

                Button {
                    vm.zoomIn()
                } label: {
                    Image(systemName: "plus.magnifyingglass")
                }
                .buttonStyle(.borderless)
                .disabled(vm.snapshot.clips.isEmpty)
                .help("Zoom In (⌘=)")
                .accessibilityLabel("Zoom In")
            }

            Button("Fit") {
                vm.zoomToFitTimeline()
            }
            .disabled(vm.snapshot.clips.isEmpty)
            .help("Fit Timeline to Window (Shift+Z)")
            .accessibilityLabel("Fit Timeline to Window")

            Menu {
                ForEach(TrackHeightPreset.allCases, id: \.rawValue) { preset in
                    Button(preset.rawValue) {
                        vm.applyHeightPreset(preset)
                    }
                }
            } label: {
                Label("Track Height", systemImage: "rectangle.expand.vertical")
            }
            .disabled(vm.snapshot.clips.isEmpty)
            .help("Track Height")
            .accessibilityLabel("Track Height")

            Button {
                vm.showInspector.toggle()
            } label: {
                Label("Clip Inspector", systemImage: "sidebar.right")
            }
            .disabled(vm.snapshot.clips.isEmpty)
            .help("Toggle Clip Inspector (⌥⌘I)")
            .accessibilityLabel("Toggle Clip Inspector")
        }
    }

    // MARK: - Dismissible Status Banner

    private func statusBannerBar(_ message: String) -> some View {
        HStack(spacing: DesignTokens.Space.sm) {
            Text(message)
                .font(DesignTokens.Typography.caption)
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer()
            if !vm.offlineClipIds.isEmpty {
                Button("Relink Folder...") {
                    TimelinePanels.relinkMediaFolder(vm: vm)
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .accessibilityLabel("Relink Offline Media Folder")
            }
            Button {
                vm.reportStatusBanner(nil)
            } label: {
                Image(systemName: "xmark")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss Status Banner")
        }
        .padding(.horizontal, DesignTokens.Space.md)
        .padding(.vertical, 6)
        .background(Color.accentColor.opacity(0.14))
        .overlay(alignment: .bottom) {
            Divider()
        }
    }

    // MARK: - File Drop Handling

    private func handleFileDrop(_ providers: [NSItemProvider]) -> Bool {
        let viewModel = vm
        var matched = false
        for provider in providers {
            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                matched = true
                Self.loadDroppedFileURL(from: provider) { url in
                    viewModel.importTimelineURLs([url])
                }
                break
            }
        }
        return matched
    }

    /// Loads a dropped file URL from a `nonisolated` context so Swift 6 does not infer `@MainActor`
    /// isolation on `NSItemProvider.loadItem`'s background XPC completion block.
    private nonisolated static func loadDroppedFileURL(
        from provider: NSItemProvider,
        onURL: @escaping @MainActor @Sendable (URL) -> Void
    ) {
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
                    onURL(url)
                }
            }
        }
    }
}
