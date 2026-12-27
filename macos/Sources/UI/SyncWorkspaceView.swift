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

            if vm.derived.hasCompletedSync
                && !vm.progress.isSyncing
                && !vm.snapshot.clips.isEmpty
                && (!vm.snapshot.islands.isEmpty || vm.derived.issueCount > 0)
            {
                syncGroupJumpBar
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
                .inspectorColumnWidth(min: 250, ideal: 280, max: 350)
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
                    .strokeBorder(DesignTokens.Colors.syncAccent, style: StrokeStyle(lineWidth: 2.5, dash: [8, 5]))
                    .background(DesignTokens.Colors.syncAccent.opacity(0.10))
                    .padding(DesignTokens.Space.sm)
                    .allowsHitTesting(false)
            }
        }
        .sheet(isPresented: $vm.showExportSheet) {
            ExportTimelineSheet(vm: vm, exportConfig: vm.exportConfig, progress: vm.progress)
        }
    }

    // MARK: - Post-Sync Group & Issue Jump Pill Bar

    private var syncGroupJumpBar: some View {
        HStack(spacing: DesignTokens.Space.sm) {
            if !vm.snapshot.islands.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 7) {
                        ForEach(vm.snapshot.islands, id: \.id) { island in
                            let tint = DesignTokens.Colors.islandSwiftUIColor(islandId: island.id)
                            Button {
                                vm.jumpToIsland(island)
                            } label: {
                                HStack(spacing: 5) {
                                    Circle()
                                        .fill(tint)
                                        .frame(width: 6, height: 6)
                                    Text(island.name)
                                        .font(DesignTokens.Typography.caption.weight(.semibold))
                                        .foregroundStyle(tint)
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 4)
                                .background(tint.opacity(0.14), in: Capsule())
                                .overlay(
                                    Capsule()
                                        .strokeBorder(tint.opacity(0.38), lineWidth: 1)
                                )
                            }
                            .buttonStyle(.plain)
                            .help("Jump to \(island.name) (\(FrameRateFormatting.formatTimecode(seconds: island.startSeconds, fps: vm.snapshot.timelineFps)))")
                            .accessibilityLabel("Jump to \(island.name)")
                        }
                    }
                    .padding(.vertical, 2)
                }
            }

            Spacer(minLength: DesignTokens.Space.sm)

            if vm.derived.issueCount > 0 {
                Button {
                    vm.jumpToNextIssue()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 10.5, weight: .semibold))
                        Text(issuePillTitle)
                            .font(DesignTokens.Typography.caption.weight(.semibold))
                    }
                    .foregroundStyle(DesignTokens.Colors.warningOrange)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(DesignTokens.Colors.warningOrange.opacity(0.15), in: Capsule())
                    .overlay(
                        Capsule()
                            .strokeBorder(DesignTokens.Colors.warningOrange.opacity(0.42), lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
                .help("Jump to next clip needing attention and open Clip Inspector")
                .accessibilityLabel(issuePillTitle)
            } else {
                HStack(spacing: 5) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 10.5, weight: .semibold))
                    Text("All \(vm.derived.syncedClipsCount) clips locked")
                        .font(DesignTokens.Typography.caption.weight(.semibold))
                }
                .foregroundStyle(DesignTokens.Colors.syncedGreen)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(DesignTokens.Colors.syncedGreen.opacity(0.14), in: Capsule())
                .overlay(
                    Capsule()
                        .strokeBorder(DesignTokens.Colors.syncedGreen.opacity(0.35), lineWidth: 1)
                )
            }
        }
        .padding(.horizontal, DesignTokens.Space.md)
        .padding(.vertical, 6)
        .background(DesignTokens.Colors.studioHeaderSurface)
        .overlay(alignment: .bottom) {
            Divider()
        }
    }

    private var issuePillTitle: String {
        let driftCount = vm.derived.driftedClips.count
        let total = vm.derived.issueCount
        if driftCount > 0 && driftCount == total {
            return driftCount == 1 ? "1 Drift" : "\(driftCount) Drifts"
        }
        if driftCount > 0 {
            return "\(driftCount) Drift • \(total) Issues"
        }
        return total == 1 ? "1 Issue" : "\(total) Issues"
    }

    // MARK: - Native macOS Unified Toolbar (Pro Studio Glass: Icon + Text with Proper Spacing)

    @ToolbarContentBuilder
    private var workspaceToolbarContent: some ToolbarContent {
        if !vm.snapshot.clips.isEmpty {
            ToolbarItem(placement: .navigation) {
                Button {
                    TimelinePanels.closeProject(vm: vm)
                } label: {
                    Image(systemName: "xmark.circle")
                }
                .help("Close Timeline (⌘W)")
                .accessibilityLabel("Close Timeline")
            }
        }

        // Center: The 3 Core Actions — Import -> Synchronize (+ Settings) -> Export...
        ToolbarItem(placement: .principal) {
            HStack(spacing: 10) {
                Button {
                    TimelinePanels.openTimeline(vm: vm)
                } label: {
                    toolbarButtonLabel("Import", systemImage: "square.and.arrow.down")
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
                .disabled(vm.progress.isSyncing || vm.progress.isImporting)
                .help("Import .otio, .fcpxml, .fcpxmld, .xml, or .aaf timeline (⌘I)")
                .accessibilityLabel("Import Timeline")

                if vm.progress.isSyncing {
                    Button {
                        vm.cancelSync()
                    } label: {
                        toolbarButtonLabel("Stop", systemImage: "stop.fill", weight: .semibold)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.regular)
                    .tint(.red)
                    .help("Stop Synchronization")
                    .accessibilityLabel("Stop Synchronization")
                } else {
                    Button {
                        vm.runSync()
                    } label: {
                        toolbarButtonLabel("Synchronize", systemImage: "sparkles", weight: .semibold)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.regular)
                    .tint(DesignTokens.Colors.syncAccent)
                    .disabled(vm.snapshot.clips.isEmpty || vm.progress.isImporting)
                    .help("Synchronize all camera and audio tracks")
                    .accessibilityLabel("Synchronize Timeline")
                }

                if vm.derived.hasCompletedSync && !vm.progress.isSyncing {
                    Button {
                        vm.resetSync()
                    } label: {
                        Image(systemName: "arrow.counterclockwise")
                            .padding(.horizontal, 2)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                    .help("Reset Sync back to pre-sync state")
                    .accessibilityLabel("Reset Sync")
                }

                Button {
                    vm.showSettingsPopover.toggle()
                } label: {
                    toolbarButtonLabel("Settings", systemImage: "gearshape")
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
                .disabled(vm.progress.isSyncing)
                .help("Sync & Cleanup Settings")
                .accessibilityLabel("Synchronization Settings")
                .popover(isPresented: $vm.showSettingsPopover, arrowEdge: .bottom) {
                    SyncSettingsView(vm: vm, exportConfig: vm.exportConfig, isSettingsWindow: false)
                }

                let exportReady = vm.derived.hasCompletedSync && !vm.progress.isSyncing && !vm.snapshot.clips.isEmpty
                if exportReady {
                    Button {
                        vm.showExportSheet = true
                    } label: {
                        toolbarButtonLabel("Export...", systemImage: "square.and.arrow.up", weight: .semibold)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.regular)
                    .tint(DesignTokens.Colors.exportReadyAccent)
                    .disabled(vm.progress.isExporting)
                    .help("Export Synced Timeline (⌘E)")
                    .accessibilityLabel("Export Synced Timeline")
                } else {
                    Button {
                        vm.showExportSheet = true
                    } label: {
                        toolbarButtonLabel("Export...", systemImage: "square.and.arrow.up")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                    .disabled(vm.snapshot.clips.isEmpty || vm.progress.isSyncing || vm.progress.isExporting)
                    .help("Export Synced Timeline (⌘E)")
                    .accessibilityLabel("Export Synced Timeline")
                }
            }
            .padding(.horizontal, 4)
        }

        // Trailing: Spaced Read-Only Navigation (Zoom, Fit, Track Height menu, Inspector)
        ToolbarItem(placement: .primaryAction) {
            HStack(spacing: 8) {
                HStack(spacing: 4) {
                    Button {
                        vm.zoomOut()
                    } label: {
                        Image(systemName: "minus")
                            .font(.system(size: 11, weight: .semibold))
                            .frame(width: 18, height: 18)
                    }
                    .buttonStyle(.borderless)
                    .disabled(vm.snapshot.clips.isEmpty)
                    .help("Zoom Out (⌘-)")
                    .accessibilityLabel("Zoom Out")

                    Slider(value: $vm.normalizedZoom, in: 0.0...1.0)
                        .frame(width: 70)
                        .controlSize(.mini)
                        .disabled(vm.snapshot.clips.isEmpty)
                        .accessibilityLabel("Timeline Zoom")

                    Button {
                        vm.zoomIn()
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 11, weight: .semibold))
                            .frame(width: 18, height: 18)
                    }
                    .buttonStyle(.borderless)
                    .disabled(vm.snapshot.clips.isEmpty)
                    .help("Zoom In (⌘=)")
                    .accessibilityLabel("Zoom In")
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(.quaternary.opacity(0.45), in: Capsule())

                Button {
                    vm.zoomToFitTimeline()
                } label: {
                    toolbarButtonLabel("Fit", systemImage: "arrow.up.left.and.arrow.down.right")
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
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
                    Image(systemName: "rectangle.expand.vertical")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .disabled(vm.snapshot.clips.isEmpty)
                .help("Track Height")
                .accessibilityLabel("Track Height")

                Button {
                    vm.showInspector.toggle()
                } label: {
                    toolbarButtonLabel(
                        "Inspector",
                        systemImage: "sidebar.right",
                        weight: vm.showInspector ? .semibold : .medium
                    )
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
                .tint(vm.showInspector ? DesignTokens.Colors.syncAccent : nil)
                .disabled(vm.snapshot.clips.isEmpty)
                .help("Toggle Clip Inspector (⌥⌘I)")
                .accessibilityLabel("Toggle Clip Inspector")
            }
        }
    }

    private func toolbarButtonLabel(
        _ title: String,
        systemImage: String,
        weight: Font.Weight = .medium
    ) -> some View {
        HStack(spacing: 5) {
            Image(systemName: systemImage)
                .font(.system(size: 12, weight: weight))
            Text(title)
                .font(.system(size: 12.5, weight: weight))
        }
        .padding(.horizontal, 4)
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
        .background(DesignTokens.Colors.syncAccent.opacity(0.14))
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
