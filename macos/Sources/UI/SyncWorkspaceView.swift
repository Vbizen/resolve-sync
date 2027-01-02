import SwiftUI
import UniformTypeIdentifiers

/// Main DaVinci Resolve Flat Dark Studio workspace shell.
///
/// Uses a custom 44pt flat dark charcoal top bar (zero Apple Liquid Glass, zero titlebar overlap),
/// separate solid dynamic workflow buttons (`Import` → dynamic `Synchronize` → `Export...`),
/// visible timeline metadata strip, post-sync Smart Re-Sync (`Retry Unmatched` / `Undo Sync`),
/// crash-recovery banner, flat dark Inspector panel, and 120 Hz Metal `WaveformTimelineView`.
struct SyncWorkspaceView: View {
    @Bindable var vm: SyncWorkspaceViewModel
    let updater: UpdaterController
    @State private var isDropTargeted = false
    @State private var showTimelineSettingsPopover = false
    @State private var showGroupsPopover = false
    @State private var activeIslandId: UInt32?
    @State private var showSyncedPopover = false
    @State private var showUnmatchedPopover = false
    @State private var showDriftPopover = false
    @State private var showReviewPopover = false

    var body: some View {
        VStack(spacing: 0) {
            daVinciTopBar
                .frame(maxWidth: .infinity)
                .fixedSize(horizontal: false, vertical: true)
                .layoutPriority(2)
                .zIndex(20)

            if vm.hasRecoverableAutosave {
                crashRecoveryBanner
                    .frame(maxWidth: .infinity)
                    .fixedSize(horizontal: false, vertical: true)
                    .layoutPriority(1)
                    .zIndex(15)
            }

            if vm.derived.hasCompletedSync
                && !vm.progress.isSyncing
                && !vm.snapshot.clips.isEmpty
                && (!vm.snapshot.islands.isEmpty || vm.derived.issueCount > 0 || vm.canUndoSync)
            {
                syncGroupJumpBar
                    .frame(maxWidth: .infinity)
                    .fixedSize(horizontal: false, vertical: true)
                    .layoutPriority(1)
                    .zIndex(12)
            }

            HStack(spacing: 0) {
                if vm.snapshot.clips.isEmpty && !vm.progress.isImporting {
                    EmptyTimelineDropView(vm: vm)
                        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
                } else {
                    WaveformTimelineView(
                        snapshot: vm.snapshot,
                        derived: vm.derived,
                        mipmaps: vm.mipmaps,
                        offlineClipIds: vm.offlineClipIds,
                        lockedTrackIds: vm.lockedTrackIds,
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
                        onViewportSizeChange: { size in
                            vm.updateTimelineViewportSize(size)
                        },
                        onClipContextAction: { action in
                            switch action {
                            case .showInfo(let cid):
                                vm.selectClip(cid, openInspector: true)
                            case .revealInFinder(let cid):
                                if let clip = vm.snapshot.clips.first(where: { $0.id == cid }) {
                                    vm.revealClipInFinder(clip)
                                }
                            case .toggleLock(let cid):
                                vm.toggleClipLock(clipId: cid)
                            case .removeClip(let cid):
                                vm.removeClip(clipId: cid)
                            }
                        },
                        onTrackContextAction: { action in
                            switch action {
                            case .rename(let tid, let currentName):
                                TimelinePanels.promptRenameTrack(vm: vm, trackId: tid, currentName: currentName)
                            case .addMedia(let tid):
                                TimelinePanels.addMediaToTrack(vm: vm, trackId: tid)
                            case .mergeInto(let srcTid, let dstTid):
                                vm.mergeTrack(sourceTrackId: srcTid, into: dstTid)
                            case .toggleLock(let tid):
                                vm.toggleTrackLock(trackId: tid)
                            case .removeTrack(let tid):
                                vm.removeTrack(trackId: tid)
                            }
                        },
                        onDropURLsOnTrack: { urls, tid in
                            vm.importDroppedOrPickedURLs(urls, targetTrackId: tid)
                        },
                        onZoomToFit: {
                            vm.zoomToFitTimeline()
                        },
                        onToggleScratchMute: { tid in
                            vm.toggleScratchAudioMuteOnExport(trackId: tid)
                        },
                        onToggleTrackLock: { tid in
                            vm.toggleTrackLock(trackId: tid)
                        }
                    )
                    .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
                    .clipped()
                }

                if vm.showInspector {
                    Rectangle()
                        .fill(DesignTokens.Colors.studioBorder)
                        .frame(width: 1)
                    ClipInspectorView(vm: vm)
                        .frame(width: 290)
                        .frame(maxHeight: .infinity)
                        .background(DesignTokens.Colors.studioPanelSurface)
                        .clipped()
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
            .clipped()
            .layoutPriority(0)
            .zIndex(1)
            .overlay(alignment: .bottomTrailing) {
                if let banner = vm.statusBanner {
                    floatingStatusToast(banner)
                        .padding(.trailing, vm.showInspector ? 304 : 14)
                        .padding(.bottom, 12)
                        .transition(.opacity)
                }
            }

            BottomStatusBarView(vm: vm, progress: vm.progress)
                .frame(maxWidth: .infinity)
                .fixedSize(horizontal: false, vertical: true)
                .layoutPriority(2)
                .zIndex(20)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(DesignTokens.Colors.timelineCanvasSwiftUI)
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

    // MARK: - DaVinci Resolve Flat Dark 44pt Top Bar (Zero Apple Glass)

    private var daVinciTopBar: some View {
        HStack(spacing: 10) {
            // Left: Close Timeline + Timeline Title & Technical Subtitle (no separate metadata bar!)
            HStack(spacing: 8) {
                if !vm.snapshot.clips.isEmpty {
                    Button {
                        TimelinePanels.closeProject(vm: vm)
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(DesignTokens.Colors.studioSubtleText)
                            .frame(width: 22, height: 22)
                            .background(DesignTokens.Colors.studioElevatedSurface, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.badge))
                            .overlay(
                                RoundedRectangle(cornerRadius: DesignTokens.Radius.badge)
                                    .strokeBorder(DesignTokens.Colors.studioBorder, lineWidth: 1)
                            )
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
                    .help("Close Timeline (⌘W)")
                    .accessibilityLabel("Close Timeline")
                }

                VStack(alignment: .leading, spacing: 1) {
                    Text(vm.windowTitle)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if !vm.windowSubtitle.isEmpty {
                        if vm.isDirectMediaProject {
                            Button {
                                showTimelineSettingsPopover.toggle()
                            } label: {
                                HStack(spacing: 3) {
                                    Text(vm.windowSubtitle)
                                        .font(.system(size: 10.0, weight: .regular).monospacedDigit())
                                        .foregroundStyle(DesignTokens.Colors.studioSubtleText)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                    Image(systemName: "chevron.down")
                                        .font(.system(size: 7.5, weight: .bold))
                                        .foregroundStyle(DesignTokens.Colors.studioSubtleText)
                                }
                            }
                            .buttonStyle(.plain)
                            .disabled(vm.progress.isSyncing)
                            .help("Edit Timeline FPS, Resolution, Drop-Frame, and Start Timecode")
                            .popover(isPresented: $showTimelineSettingsPopover, arrowEdge: .bottom) {
                                DirectMediaTimelinePopover(vm: vm)
                            }
                        } else {
                            Text(vm.windowSubtitle)
                                .font(.system(size: 10.0, weight: .regular).monospacedDigit())
                                .foregroundStyle(DesignTokens.Colors.studioSubtleText)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                }
                .frame(minWidth: 48, maxWidth: 275, alignment: .leading)
            }
            .layoutPriority(-1)

            Spacer(minLength: 6)

            // Center: Distinct Separate Dynamic Solid Workflow Buttons
            HStack(spacing: 8) {
                daVinciButton(
                    title: "Import",
                    systemImage: "square.and.arrow.down",
                    fill: DesignTokens.Colors.studioElevatedSurface,
                    border: DesignTokens.Colors.studioBorder,
                    disabled: vm.progress.isSyncing || vm.progress.isImporting
                ) {
                    TimelinePanels.openTimeline(vm: vm)
                }
                .help("Import timeline (.otio, .fcpxml, .xml, .aaf) or camera folders & media files (⌘I)")

                // Dynamic Synchronize Button: Blue Ready -> Red Stop -> Calm Green Synced ✓
                if vm.progress.isSyncing {
                    daVinciButton(
                        title: "Stop",
                        systemImage: "stop.fill",
                        fill: DesignTokens.Colors.stopRedAccent,
                        border: DesignTokens.Colors.stopRedAccent.opacity(0.9),
                        bold: true,
                        disabled: false
                    ) {
                        vm.cancelSync()
                    }
                    .help("Stop Synchronization")
                } else if vm.derived.hasCompletedSync && !vm.derived.hasPendingClips {
                    daVinciButton(
                        title: "Synced ✓",
                        systemImage: "checkmark.circle.fill",
                        fill: DesignTokens.Colors.syncedCleanAccent,
                        border: DesignTokens.Colors.syncedCleanAccent.opacity(0.9),
                        bold: true,
                        disabled: vm.snapshot.clips.isEmpty || vm.progress.isImporting
                    ) {
                        vm.runSync()
                    }
                    .help("Re-run full synchronization")
                } else {
                    let canSync = !vm.snapshot.clips.isEmpty && !vm.progress.isImporting
                    let incrementalHint = vm.derived.hasCompletedSync && vm.derived.hasPendingClips
                    daVinciButton(
                        title: "Synchronize",
                        systemImage: "waveform.path.ecg",
                        fill: canSync ? DesignTokens.Colors.syncAccent : DesignTokens.Colors.studioElevatedSurface,
                        border: canSync ? DesignTokens.Colors.syncAccent.opacity(0.9) : DesignTokens.Colors.studioBorder,
                        bold: true,
                        disabled: !canSync
                    ) {
                        vm.runSync()
                    }
                    .help(incrementalHint
                        ? "Sync newly added clips while keeping verified clips locked"
                        : "Synchronize all camera and audio tracks")
                }

                if vm.derived.hasCompletedSync && !vm.progress.isSyncing {
                    daVinciIconButton(
                        systemImage: "arrow.counterclockwise",
                        active: false,
                        disabled: false
                    ) {
                        vm.resetSync()
                    }
                    .help("Reset Sync back to pre-sync state")
                    .accessibilityLabel("Reset Sync")
                }

                daVinciButton(
                    title: "Settings",
                    systemImage: "gearshape",
                    fill: vm.showSettingsPopover ? DesignTokens.Colors.syncAccent.opacity(0.35) : DesignTokens.Colors.studioElevatedSurface,
                    border: vm.showSettingsPopover ? DesignTokens.Colors.syncAccent : DesignTokens.Colors.studioBorder,
                    disabled: vm.progress.isSyncing
                ) {
                    vm.showSettingsPopover.toggle()
                }
                .help("Sync, Cleanup & Storage Settings")
                .popover(isPresented: $vm.showSettingsPopover, arrowEdge: .bottom) {
                    SyncSettingsView(vm: vm, exportConfig: vm.exportConfig, isSettingsWindow: false)
                }

                let exportReady = vm.derived.hasCompletedSync && !vm.progress.isSyncing && !vm.snapshot.clips.isEmpty
                let exportDisabled = vm.snapshot.clips.isEmpty || vm.progress.isSyncing || vm.progress.isExporting
                daVinciButton(
                    title: "Export...",
                    systemImage: "square.and.arrow.up",
                    fill: exportReady ? DesignTokens.Colors.exportReadyAccent : DesignTokens.Colors.studioElevatedSurface,
                    border: exportReady ? DesignTokens.Colors.exportReadyAccent.opacity(0.9) : DesignTokens.Colors.studioBorder,
                    bold: exportReady,
                    disabled: exportDisabled
                ) {
                    vm.showExportSheet = true
                }
                .help("Export Synced Timeline (⌘E)")
            }

            Spacer(minLength: 8)

            // Right: Timeline Zoom, Fit, Track Height, Inspector
            HStack(spacing: 6) {
                HStack(spacing: 4) {
                    Button {
                        vm.zoomOut()
                    } label: {
                        Image(systemName: "minus")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(.white.opacity(vm.snapshot.clips.isEmpty ? 0.35 : 0.85))
                            .frame(width: 18, height: 18)
                    }
                    .buttonStyle(.plain)
                    .disabled(vm.snapshot.clips.isEmpty)
                    .help("Zoom Out (⌘-)")

                    Slider(value: $vm.normalizedZoom, in: 0.0...1.0)
                        .frame(width: 68)
                        .controlSize(.mini)
                        .disabled(vm.snapshot.clips.isEmpty)
                        .accessibilityLabel("Timeline Zoom")

                    Button {
                        vm.zoomIn()
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(.white.opacity(vm.snapshot.clips.isEmpty ? 0.35 : 0.85))
                            .frame(width: 18, height: 18)
                    }
                    .buttonStyle(.plain)
                    .disabled(vm.snapshot.clips.isEmpty)
                    .help("Zoom In (⌘=)")
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(DesignTokens.Colors.studioElevatedSurface, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.card))
                .overlay(
                    RoundedRectangle(cornerRadius: DesignTokens.Radius.card)
                        .strokeBorder(DesignTokens.Colors.studioBorder, lineWidth: 1)
                )

                daVinciButton(
                    title: "Fit",
                    systemImage: "arrow.up.left.and.arrow.down.right",
                    fill: DesignTokens.Colors.studioElevatedSurface,
                    border: DesignTokens.Colors.studioBorder,
                    compact: true,
                    disabled: vm.snapshot.clips.isEmpty
                ) {
                    vm.zoomToFitTimeline()
                }
                .help("Fit Timeline to Window (Shift+Z)")

                Menu {
                    ForEach(TrackHeightPreset.allCases, id: \.rawValue) { preset in
                        Button {
                            vm.applyHeightPreset(preset)
                        } label: {
                            if vm.trackHeightPreset == preset {
                                Label(preset.rawValue, systemImage: "checkmark")
                            } else {
                                Text(preset.rawValue)
                            }
                        }
                    }
                } label: {
                    Image(systemName: "rectangle.expand.vertical")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.white.opacity(vm.snapshot.clips.isEmpty ? 0.35 : 0.88))
                        .frame(width: 26, height: 26)
                        .background(DesignTokens.Colors.studioElevatedSurface, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.card))
                        .overlay(
                            RoundedRectangle(cornerRadius: DesignTokens.Radius.card)
                                .strokeBorder(DesignTokens.Colors.studioBorder, lineWidth: 1)
                        )
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .disabled(vm.snapshot.clips.isEmpty)
                .help("Track Height (\(vm.trackHeightPreset.rawValue))")

                daVinciButton(
                    title: "Inspector",
                    systemImage: "sidebar.right",
                    fill: vm.showInspector ? DesignTokens.Colors.syncAccent.opacity(0.35) : DesignTokens.Colors.studioElevatedSurface,
                    border: vm.showInspector ? DesignTokens.Colors.syncAccent : DesignTokens.Colors.studioBorder,
                    compact: true,
                    disabled: vm.snapshot.clips.isEmpty
                ) {
                    vm.showInspector.toggle()
                }
                .help("Toggle Clip Inspector (⌥⌘I)")
            }
        }
        .padding(.horizontal, DesignTokens.Space.md)
        .frame(height: 44)
        .background(DesignTokens.Colors.studioHeaderSurface)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(DesignTokens.Colors.studioBorder)
                .frame(height: 1)
        }
    }

    private func daVinciButton(
        title: String,
        systemImage: String,
        fill: Color,
        border: Color,
        bold: Bool = false,
        compact: Bool = false,
        disabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: systemImage)
                    .font(.system(size: compact ? 11 : 11.5, weight: bold ? .semibold : .medium))
                Text(title)
                    .font(.system(size: compact ? 11.5 : 12, weight: bold ? .semibold : .medium))
                    .lineLimit(1)
            }
            .foregroundStyle(.white.opacity(disabled ? 0.38 : 0.96))
            .padding(.horizontal, compact ? 8 : 11)
            .frame(height: 26)
            .background(fill.opacity(disabled ? 0.55 : 1.0), in: RoundedRectangle(cornerRadius: DesignTokens.Radius.card))
            .overlay(
                RoundedRectangle(cornerRadius: DesignTokens.Radius.card)
                    .strokeBorder(border.opacity(disabled ? 0.45 : 1.0), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .fixedSize(horizontal: true, vertical: false)
        .disabled(disabled)
    }

    private func daVinciIconButton(
        systemImage: String,
        active: Bool,
        disabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.white.opacity(disabled ? 0.38 : 0.92))
                .frame(width: 26, height: 26)
                .background(
                    (active ? DesignTokens.Colors.syncAccent.opacity(0.35) : DesignTokens.Colors.studioElevatedSurface),
                    in: RoundedRectangle(cornerRadius: DesignTokens.Radius.card)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: DesignTokens.Radius.card)
                        .strokeBorder(active ? DesignTokens.Colors.syncAccent : DesignTokens.Colors.studioBorder, lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
        .disabled(disabled)
    }

    // MARK: - Crash Recovery Banner

    private var crashRecoveryBanner: some View {
        HStack(spacing: DesignTokens.Space.sm) {
            Image(systemName: "arrow.clockwise.circle.fill")
                .foregroundStyle(DesignTokens.Colors.warningOrange)
            Text("Recovered an unsaved ResolveSync session from your previous workspace.")
                .font(DesignTokens.Typography.caption.weight(.medium))
                .foregroundStyle(.white)
            Spacer()
            Button("Restore") {
                vm.restoreRecoveredAutosave()
            }
            .buttonStyle(.borderedProminent)
            .tint(DesignTokens.Colors.syncAccent)
            .controlSize(.small)
            Button("Discard") {
                vm.discardRecoveredAutosave()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(.horizontal, DesignTokens.Space.md)
        .padding(.vertical, 6)
        .background(DesignTokens.Colors.warningOrange.opacity(0.18))
        .overlay(alignment: .bottom) {
            Rectangle().fill(DesignTokens.Colors.studioBorder).frame(height: 1)
        }
    }

    // MARK: - Compact Single-Row Post-Sync Bar (Unified Pill Popovers for Groups / Unmatched / Drift / Review)

    private var syncGroupJumpBar: some View {
        HStack(spacing: 6) {
            if !vm.snapshot.islands.isEmpty {
                Button {
                    showGroupsPopover.toggle()
                } label: {
                    HStack(spacing: 4) {
                        Text("Groups \(vm.snapshot.islands.count)")
                        Image(systemName: "chevron.down")
                            .font(.system(size: 8, weight: .bold))
                    }
                    .font(DesignTokens.Typography.caption.weight(.semibold).monospacedDigit())
                    .foregroundStyle(DesignTokens.Colors.syncAccent)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2.5)
                    .background(DesignTokens.Colors.syncAccent.opacity(0.14), in: RoundedRectangle(cornerRadius: DesignTokens.Radius.badge))
                    .overlay(
                        RoundedRectangle(cornerRadius: DesignTokens.Radius.badge)
                            .strokeBorder(DesignTokens.Colors.syncAccent.opacity(0.38), lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
                .help("Browse all \(vm.snapshot.islands.count) synchronized recording groups and jump to any group")
                .popover(isPresented: $showGroupsPopover, arrowEdge: .bottom) {
                    SyncGroupsListPopover(
                        vm: vm,
                        islands: vm.snapshot.islands,
                        activeIslandId: $activeIslandId
                    )
                }
            }

            if !vm.derived.syncedClips.isEmpty {
                Button {
                    showSyncedPopover.toggle()
                } label: {
                    HStack(spacing: 4) {
                        Text("Synced \(vm.derived.syncedClipsCount)")
                        Image(systemName: "chevron.down")
                            .font(.system(size: 8, weight: .bold))
                    }
                    .font(DesignTokens.Typography.caption.weight(.semibold).monospacedDigit())
                    .foregroundStyle(DesignTokens.Colors.syncedGreen)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2.5)
                    .background(DesignTokens.Colors.syncedGreen.opacity(0.14), in: RoundedRectangle(cornerRadius: DesignTokens.Radius.badge))
                    .overlay(
                        RoundedRectangle(cornerRadius: DesignTokens.Radius.badge)
                            .strokeBorder(DesignTokens.Colors.syncedGreen.opacity(0.38), lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
                .help("Browse all \(vm.derived.syncedClipsCount) synchronized clips and jump to any clip")
                .popover(isPresented: $showSyncedPopover, arrowEdge: .bottom) {
                    ClipCategoryListPopover(
                        vm: vm,
                        title: "Synced Clips",
                        clips: vm.derived.syncedClips,
                        accent: DesignTokens.Colors.syncedGreen,
                        mode: .synced
                    )
                }
            }

                if !vm.derived.unmatchedClips.isEmpty {
                    Button {
                        showUnmatchedPopover.toggle()
                    } label: {
                        HStack(spacing: 4) {
                            Text("Unmatched \(vm.derived.unmatchedClips.count)")
                            Image(systemName: "chevron.down")
                                .font(.system(size: 8, weight: .bold))
                        }
                        .font(DesignTokens.Typography.caption.weight(.semibold).monospacedDigit())
                        .foregroundStyle(DesignTokens.Colors.warningOrange)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2.5)
                        .background(DesignTokens.Colors.warningOrange.opacity(0.14), in: RoundedRectangle(cornerRadius: DesignTokens.Radius.badge))
                        .overlay(
                            RoundedRectangle(cornerRadius: DesignTokens.Radius.badge)
                                .strokeBorder(DesignTokens.Colors.warningOrange.opacity(0.38), lineWidth: 1)
                        )
                    }
                    .buttonStyle(.plain)
                    .help("Browse all \(vm.derived.unmatchedClips.count) unmatched clips and jump to any clip")
                    .popover(isPresented: $showUnmatchedPopover, arrowEdge: .bottom) {
                        ClipCategoryListPopover(
                            vm: vm,
                            title: "Unmatched Clips",
                            clips: vm.derived.unmatchedClips,
                            accent: DesignTokens.Colors.warningOrange,
                            mode: .unmatched
                        )
                    }
                }

                if !vm.derived.driftedClips.isEmpty {
                    let sortedDrifted = vm.derived.driftedClips.sorted { a, b in
                        abs(a.driftWarning?.estimatedSlipFrames ?? 0) > abs(b.driftWarning?.estimatedSlipFrames ?? 0)
                    }
                    Button {
                        showDriftPopover.toggle()
                    } label: {
                        HStack(spacing: 4) {
                            Text("Drift \(vm.derived.driftedClips.count)")
                            Image(systemName: "chevron.down")
                                .font(.system(size: 8, weight: .bold))
                        }
                        .font(DesignTokens.Typography.caption.weight(.semibold).monospacedDigit())
                        .foregroundStyle(DesignTokens.Colors.warningOrange)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2.5)
                        .background(DesignTokens.Colors.warningOrange.opacity(0.14), in: RoundedRectangle(cornerRadius: DesignTokens.Radius.badge))
                        .overlay(
                            RoundedRectangle(cornerRadius: DesignTokens.Radius.badge)
                                .strokeBorder(DesignTokens.Colors.warningOrange.opacity(0.38), lineWidth: 1)
                        )
                    }
                    .buttonStyle(.plain)
                    .help("Browse all \(vm.derived.driftedClips.count) clips with clock drift (sorted worst first)")
                    .popover(isPresented: $showDriftPopover, arrowEdge: .bottom) {
                        ClipCategoryListPopover(
                            vm: vm,
                            title: "Clock Drift Warnings (Worst First)",
                            clips: sortedDrifted,
                            accent: DesignTokens.Colors.warningOrange,
                            mode: .drift
                        )
                    }
                }

                if !vm.derived.reviewClips.isEmpty {
                    Button {
                        showReviewPopover.toggle()
                    } label: {
                        HStack(spacing: 4) {
                            Text("Review \(vm.derived.reviewClips.count)")
                            Image(systemName: "chevron.down")
                                .font(.system(size: 8, weight: .bold))
                        }
                        .font(DesignTokens.Typography.caption.weight(.semibold).monospacedDigit())
                        .foregroundStyle(DesignTokens.Colors.syncAccent)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2.5)
                        .background(DesignTokens.Colors.syncAccent.opacity(0.14), in: RoundedRectangle(cornerRadius: DesignTokens.Radius.badge))
                        .overlay(
                            RoundedRectangle(cornerRadius: DesignTokens.Radius.badge)
                                .strokeBorder(DesignTokens.Colors.syncAccent.opacity(0.38), lineWidth: 1)
                        )
                    }
                    .buttonStyle(.plain)
                    .help("Browse clips flagged for review")
                    .popover(isPresented: $showReviewPopover, arrowEdge: .bottom) {
                        ClipCategoryListPopover(
                            vm: vm,
                            title: "Needs Review",
                            clips: vm.derived.reviewClips,
                            accent: DesignTokens.Colors.syncAccent,
                            mode: .review
                        )
                    }
                }

            Spacer(minLength: DesignTokens.Space.sm)

            if !vm.derived.unmatchedClips.isEmpty {
                Button {
                    vm.retryUnmatchedClips()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .font(.system(size: 10, weight: .semibold))
                        Text("Retry Unmatched")
                            .font(DesignTokens.Typography.caption.weight(.semibold))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(DesignTokens.Colors.syncAccent, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.badge))
                }
                .buttonStyle(.plain)
                .fixedSize()
                .help("Lock all verified synced clips and re-run Deep Rescue on unmatched clips only")
            }

            if vm.canUndoSync {
                Button {
                    vm.undoLastSync()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.uturn.backward")
                            .font(.system(size: 10, weight: .semibold))
                        Text("Undo")
                            .font(DesignTokens.Typography.caption.weight(.medium))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(DesignTokens.Colors.studioElevatedSurface, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.badge))
                    .overlay(
                        RoundedRectangle(cornerRadius: DesignTokens.Radius.badge)
                            .strokeBorder(DesignTokens.Colors.studioBorder, lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
                .fixedSize()
                .help("Restore timeline offsets from before the last synchronization pass")
            }
        }
        .padding(.horizontal, DesignTokens.Space.md)
        .padding(.vertical, 4)
        .background(DesignTokens.Colors.studioPanelSurface)
        .overlay(alignment: .bottom) {
            Rectangle().fill(DesignTokens.Colors.studioBorder).frame(height: 1)
        }
    }

    // MARK: - Non-Intrusive Bottom-Right Floating Status Toast

    private func floatingStatusToast(_ message: String) -> some View {
        let isError = vm.statusBannerIsError
        let accent = isError ? DesignTokens.Colors.errorRed : DesignTokens.Colors.syncAccent
        return HStack(spacing: 8) {
            Image(systemName: isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(isError ? DesignTokens.Colors.errorRed : DesignTokens.Colors.syncedGreen)

            Text(message)
                .font(DesignTokens.Typography.caption)
                .foregroundStyle(.white)
                .lineLimit(2)
                .truncationMode(.tail)

            Button {
                vm.reportStatusBanner(nil)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(DesignTokens.Colors.studioSubtleText)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss Notice")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(maxWidth: 460, alignment: .leading)
        .background(DesignTokens.Colors.studioPanelSurface, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.panel))
        .overlay(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.panel)
                .strokeBorder(accent.opacity(isError ? 0.65 : 0.40), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.45), radius: 8, y: 3)
    }

    // MARK: - Multi-Item File & Folder Drop Handling

    private func handleFileDrop(_ providers: [NSItemProvider]) -> Bool {
        let matching = providers.filter {
            $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
        }
        guard !matching.isEmpty else { return false }
        let viewModel = vm
        Self.loadAllDroppedFileURLs(from: matching) { urls in
            if !urls.isEmpty {
                viewModel.importDroppedOrPickedURLs(urls)
            }
        }
        return true
    }

    /// Loads ALL dropped file/folder URLs from a `nonisolated` context so Swift 6 does not infer
    /// `@MainActor` isolation on `NSItemProvider.loadItem`'s background XPC completion blocks.
    private nonisolated static func loadAllDroppedFileURLs(
        from providers: [NSItemProvider],
        onURLs: @escaping @MainActor @Sendable ([URL]) -> Void
    ) {
        final class URLCollector: @unchecked Sendable {
            private let lock = NSLock()
            private var urls: [URL] = []
            func append(_ url: URL) {
                lock.lock()
                urls.append(url)
                lock.unlock()
            }
            func snapshot() -> [URL] {
                lock.lock()
                let copy = urls
                lock.unlock()
                return copy
            }
        }

        let collector = URLCollector()
        let group = DispatchGroup()
        for provider in providers {
            group.enter()
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                if let data = item as? Data,
                   let url = URL(dataRepresentation: data, relativeTo: nil)
                {
                    collector.append(url)
                } else if let url = item as? URL {
                    collector.append(url)
                }
                group.leave()
            }
        }
        group.notify(queue: .main) {
            let gathered = collector.snapshot()
            Task { @MainActor in
                onURLs(gathered)
            }
        }
    }
}

// MARK: - Flat Dark Direct-Media Timeline Settings Popover (FPS / Resolution / Start TC)

private struct DirectMediaTimelinePopover: View {
    @Bindable var vm: SyncWorkspaceViewModel
    @Environment(\.dismiss) private var dismiss

    @State private var selectedFps: FfiFrameRate
    @State private var dropFrame: Bool
    @State private var widthText: String
    @State private var heightText: String
    @State private var startTcPreset: Double

    private static let resolutionPresets: [(label: String, w: UInt32, h: UInt32)] = [
        ("1920×1080 (HD)", 1920, 1080),
        ("3840×2160 (4K UHD)", 3840, 2160),
        ("4096×2160 (4K DCI)", 4096, 2160),
        ("1080×1920 (Vertical HD)", 1080, 1920),
        ("2160×3840 (Vertical 4K)", 2160, 3840),
    ]

    private static let baseFrameRates: [FfiFrameRate] = [
        .fps23976, .fps24, .fps25, .fps2997, .fps30, .fps48, .fps50, .fps5994, .fps60, .fps100, .fps11988, .fps120,
    ]

    private var frameRateOptions: [FfiFrameRate] {
        Self.baseFrameRates.contains(selectedFps)
            ? Self.baseFrameRates
            : Self.baseFrameRates + [selectedFps]
    }

    init(vm: SyncWorkspaceViewModel) {
        self.vm = vm
        _selectedFps = State(initialValue: vm.snapshot.timelineFps)
        _dropFrame = State(initialValue: vm.snapshot.dropFrame ?? false)
        _widthText = State(initialValue: String(vm.snapshot.width ?? 1920))
        _heightText = State(initialValue: String(vm.snapshot.height ?? 1080))
        _startTcPreset = State(initialValue: vm.snapshot.startTimecodeSeconds ?? 3600.0)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Timeline Properties")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)

            VStack(alignment: .leading, spacing: 5) {
                Text("Frame Rate")
                    .font(DesignTokens.Typography.caption.weight(.medium))
                    .foregroundStyle(DesignTokens.Colors.studioSubtleText)
                Picker("Frame Rate", selection: $selectedFps) {
                    ForEach(frameRateOptions, id: \.self) { rate in
                        Text("\(FrameRateFormatting.label(for: rate)) fps").tag(rate)
                    }
                }
                .labelsHidden()
                .frame(maxWidth: .infinity, alignment: .leading)
                .onChange(of: selectedFps) { _, next in
                    if !FrameRateFormatting.isDropFrameCapable(next) {
                        dropFrame = false
                    }
                }
            }

            if FrameRateFormatting.isDropFrameCapable(selectedFps) {
                Toggle("Drop-Frame Timecode (DF)", isOn: $dropFrame)
                    .font(DesignTokens.Typography.caption)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("Resolution")
                    .font(DesignTokens.Typography.caption.weight(.medium))
                    .foregroundStyle(DesignTokens.Colors.studioSubtleText)

                HStack(spacing: 6) {
                    TextField("Width", text: $widthText)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 72)
                        .font(DesignTokens.Typography.monoMetric)
                    Text("×")
                        .foregroundStyle(DesignTokens.Colors.studioSubtleText)
                    TextField("Height", text: $heightText)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 72)
                        .font(DesignTokens.Typography.monoMetric)
                    Spacer(minLength: 4)
                    Menu("Presets") {
                        ForEach(Self.resolutionPresets, id: \.label) { preset in
                            Button(preset.label) {
                                widthText = String(preset.w)
                                heightText = String(preset.h)
                            }
                        }
                    }
                    .controlSize(.small)
                    .fixedSize()
                }
            }

            VStack(alignment: .leading, spacing: 5) {
                Text("Start Timecode")
                    .font(DesignTokens.Typography.caption.weight(.medium))
                    .foregroundStyle(DesignTokens.Colors.studioSubtleText)
                Picker("Start Timecode", selection: $startTcPreset) {
                    Text("01:00:00:00").tag(3600.0)
                    Text("00:00:00:00").tag(0.0)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(maxWidth: .infinity)
                Text("01:00:00:00 (Broadcast default) or 00:00:00:00 (Zero start)")
                    .font(.system(size: 10))
                    .foregroundStyle(DesignTokens.Colors.studioSubtleText)
                    .lineLimit(1)
            }

            HStack {
                Spacer()
                Button("Cancel") {
                    dismiss()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button("Apply") {
                    let w = UInt32(widthText.trimmingCharacters(in: .whitespaces)) ?? (vm.snapshot.width ?? 1920)
                    let h = UInt32(heightText.trimmingCharacters(in: .whitespaces)) ?? (vm.snapshot.height ?? 1080)
                    vm.updateTimelineMetadata(
                        width: max(16, w),
                        height: max(16, h),
                        fps: selectedFps,
                        dropFrame: FrameRateFormatting.isDropFrameCapable(selectedFps) ? dropFrame : false,
                        startTimecodeSeconds: startTcPreset
                    )
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .tint(DesignTokens.Colors.syncAccent)
                .controlSize(.small)
            }
            .padding(.top, 4)
        }
        .padding(16)
        .frame(width: 340, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .background(DesignTokens.Colors.studioPanelSurface)
        .preferredColorScheme(.dark)
    }
}

// MARK: - Full-List Popover for Sync Groups (Matches ClipCategoryListPopover Style)

private struct SyncGroupsListPopover: View {
    @Bindable var vm: SyncWorkspaceViewModel
    let islands: [FfiSyncIsland]
    @Binding var activeIslandId: UInt32?

    private var currentIndex: Int? {
        guard let active = activeIslandId else { return nil }
        return islands.firstIndex(where: { $0.id == active })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text("Sync Groups (\(islands.count))")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.white)
                Spacer()
                if !islands.isEmpty {
                    HStack(spacing: 4) {
                        Button {
                            step(delta: -1)
                        } label: {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(width: 22, height: 20)
                                .background(DesignTokens.Colors.studioElevatedSurface, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.badge))
                        }
                        .buttonStyle(.plain)
                        .help("Previous group")

                        Text(currentIndex.map { "\($0 + 1)/\(islands.count)" } ?? "—/\(islands.count)")
                            .font(DesignTokens.Typography.monoMetric)
                            .foregroundStyle(DesignTokens.Colors.studioSubtleText)
                            .frame(minWidth: 38, alignment: .center)

                        Button {
                            step(delta: 1)
                        } label: {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(width: 22, height: 20)
                                .background(DesignTokens.Colors.studioElevatedSurface, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.badge))
                        }
                        .buttonStyle(.plain)
                        .help("Next group")
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(DesignTokens.Colors.studioHeaderSurface)

            Rectangle()
                .fill(DesignTokens.Colors.studioBorder)
                .frame(height: 1)

            ScrollView {
                LazyVStack(spacing: 1) {
                    ForEach(islands, id: \.id) { island in
                        let isSelected = activeIslandId == island.id
                        let tc = FrameRateFormatting.formatTimecode(
                            seconds: island.startSeconds,
                            fps: vm.snapshot.timelineFps,
                            dropFrame: vm.snapshot.dropFrame ?? false
                        )
                        Button {
                            activeIslandId = island.id
                            vm.jumpToIsland(island)
                        } label: {
                            HStack(spacing: 8) {
                                Circle()
                                    .fill(DesignTokens.Colors.islandSwiftUIColor(islandId: island.id))
                                    .frame(width: 6, height: 6)

                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(island.name)
                                            .font(.system(size: 11.5, weight: .medium))
                                            .foregroundStyle(.white)
                                            .lineLimit(1)
                                            .truncationMode(.tail)
                                        Spacer(minLength: 4)
                                        Text(FrameRateFormatting.formatShortDuration(island.durationSeconds))
                                            .font(DesignTokens.Typography.monoMetric)
                                            .foregroundStyle(DesignTokens.Colors.studioSubtleText)
                                    }

                                    HStack(spacing: 6) {
                                        Text(tc)
                                            .font(.system(size: 10, weight: .medium).monospacedDigit())
                                            .foregroundStyle(DesignTokens.Colors.studioSubtleText)
                                        Text("·")
                                            .foregroundStyle(DesignTokens.Colors.studioSubtleText)
                                        Text("\(island.clipIds.count) \(island.clipIds.count == 1 ? "clip" : "clips")")
                                            .font(.system(size: 10, weight: .regular).monospacedDigit())
                                            .foregroundStyle(DesignTokens.Colors.studioSubtleText)
                                    }
                                }
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(isSelected ? DesignTokens.Colors.syncAccent.opacity(0.22) : DesignTokens.Colors.studioPanelSurface)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .background(DesignTokens.Colors.studioPanelSurface)
        }
        .frame(width: 390, height: min(380, max(150, CGFloat(islands.count) * 44 + 44)))
        .background(DesignTokens.Colors.studioPanelSurface)
        .preferredColorScheme(.dark)
    }

    private func step(delta: Int) {
        guard !islands.isEmpty else { return }
        let nextIdx: Int
        if let cur = currentIndex {
            nextIdx = (cur + delta + islands.count) % islands.count
        } else {
            nextIdx = delta >= 0 ? 0 : islands.count - 1
        }
        let target = islands[nextIdx]
        activeIslandId = target.id
        vm.jumpToIsland(target)
    }
}

// MARK: - Full-List Popover for Synced / Unmatched / Drift / Review Clips

private struct ClipCategoryListPopover: View {
    enum Mode {
        case synced
        case unmatched
        case drift
        case review
    }

    @Bindable var vm: SyncWorkspaceViewModel
    let title: String
    let clips: [FfiClip]
    let accent: Color
    let mode: Mode

    private var trackNameById: [UInt32: String] {
        Dictionary(uniqueKeysWithValues: vm.snapshot.tracks.map { ($0.id, $0.name) })
    }

    private var currentIndex: Int? {
        guard let sel = vm.selectedClipId else { return nil }
        return clips.firstIndex(where: { $0.id == sel })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text("\(title) (\(clips.count))")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.white)
                Spacer()
                if !clips.isEmpty {
                    HStack(spacing: 4) {
                        Button {
                            step(delta: -1)
                        } label: {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(width: 22, height: 20)
                                .background(DesignTokens.Colors.studioElevatedSurface, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.badge))
                        }
                        .buttonStyle(.plain)
                        .help("Previous clip")

                        Text(currentIndex.map { "\($0 + 1)/\(clips.count)" } ?? "—/\(clips.count)")
                            .font(DesignTokens.Typography.monoMetric)
                            .foregroundStyle(DesignTokens.Colors.studioSubtleText)
                            .frame(minWidth: 38, alignment: .center)

                        Button {
                            step(delta: 1)
                        } label: {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(width: 22, height: 20)
                                .background(DesignTokens.Colors.studioElevatedSurface, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.badge))
                        }
                        .buttonStyle(.plain)
                        .help("Next clip")
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(DesignTokens.Colors.studioHeaderSurface)

            Rectangle()
                .fill(DesignTokens.Colors.studioBorder)
                .frame(height: 1)

            ScrollView {
                LazyVStack(spacing: 1) {
                    ForEach(clips, id: \.id) { clip in
                        let isSelected = vm.selectedClipId == clip.id
                        let trackName = trackNameById[clip.trackId] ?? "Track \(clip.trackId + 1)"
                        Button {
                            vm.jumpToClip(clip, openInspector: true)
                        } label: {
                            HStack(spacing: 8) {
                                Circle()
                                    .fill(accent)
                                    .frame(width: 6, height: 6)

                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(clip.name)
                                            .font(.system(size: 11.5, weight: .medium))
                                            .foregroundStyle(.white)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                        Spacer(minLength: 4)
                                        Text(FrameRateFormatting.formatShortDuration(clip.activeDurationSeconds))
                                            .font(DesignTokens.Typography.monoMetric)
                                            .foregroundStyle(DesignTokens.Colors.studioSubtleText)
                                    }

                                    HStack(spacing: 6) {
                                        Text(trackName)
                                            .font(.system(size: 10, weight: .medium))
                                            .foregroundStyle(DesignTokens.Colors.studioSubtleText)
                                        Text("·")
                                            .foregroundStyle(DesignTokens.Colors.studioSubtleText)
                                        Text(detailLine(for: clip))
                                            .font(.system(size: 10, weight: .regular).monospacedDigit())
                                            .foregroundStyle(mode == .drift ? accent : DesignTokens.Colors.studioSubtleText)
                                            .lineLimit(1)
                                            .truncationMode(.tail)
                                    }
                                }
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(isSelected ? DesignTokens.Colors.syncAccent.opacity(0.22) : DesignTokens.Colors.studioPanelSurface)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .background(DesignTokens.Colors.studioPanelSurface)
        }
        .frame(width: 390, height: min(380, max(150, CGFloat(clips.count) * 44 + 44)))
        .background(DesignTokens.Colors.studioPanelSurface)
        .preferredColorScheme(.dark)
    }

    private func detailLine(for clip: FfiClip) -> String {
        switch mode {
        case .synced:
            let tc = FrameRateFormatting.formatTimecode(
                seconds: clip.timelineOffsetSeconds,
                fps: vm.snapshot.timelineFps,
                dropFrame: vm.snapshot.dropFrame ?? false
            )
            switch clip.status {
            case .locked:
                return "\(tc) · Locked Anchor"
            case .synced(let conf, _):
                switch conf {
                case .high: return "\(tc) · Synced cleanly"
                case .medium: return "\(tc) · Synced (Medium)"
                case .low: return "\(tc) · 4-Band Rescue"
                }
            default:
                return tc
            }
        case .drift:
            if let dw = clip.driftWarning {
                return String(format: "%+.2f frames (%+.1f ppm)", dw.estimatedSlipFrames, dw.ppm)
            }
            return "Clock drift detected"
        case .unmatched:
            if let reason = clip.reviewReason, !reason.isEmpty {
                return reason
            }
            if let note = clip.syncNote, !note.isEmpty {
                return note
            }
            return clip.media.channels == 0 ? "No audio track" : "No confident audio match"
        case .review:
            return clip.reviewReason ?? clip.syncNote ?? "Needs manual check"
        }
    }

    private func step(delta: Int) {
        guard !clips.isEmpty else { return }
        let nextIdx: Int
        if let cur = currentIndex {
            nextIdx = (cur + delta + clips.count) % clips.count
        } else {
            nextIdx = delta >= 0 ? 0 : clips.count - 1
        }
        vm.jumpToClip(clips[nextIdx], openInspector: true)
    }
}

