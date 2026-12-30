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

            if let banner = vm.statusBanner {
                statusBannerBar(banner)
                    .frame(maxWidth: .infinity)
                    .fixedSize(horizontal: false, vertical: true)
                    .layoutPriority(1)
                    .zIndex(14)
            }

            if !vm.snapshot.clips.isEmpty {
                timelineMetadataStrip
                    .frame(maxWidth: .infinity)
                    .fixedSize(horizontal: false, vertical: true)
                    .layoutPriority(1)
                    .zIndex(13)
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
                            }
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
            // Left: Close Timeline + Timeline Title (shrinks gracefully without squeezing buttons)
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
                    Text(vm.windowSubtitle)
                        .font(.system(size: 10.5, weight: .regular).monospacedDigit())
                        .foregroundStyle(DesignTokens.Colors.studioSubtleText)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .frame(minWidth: 40, maxWidth: 210, alignment: .leading)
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
                .help("Import .otio, .fcpxml, .fcpxmld, .xml, or .aaf timeline (⌘I)")

                // Dynamic Synchronize Button: Blue Ready -> Red Stop -> Green Synced Clean / Amber Synced With Issues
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
                } else if vm.derived.hasCompletedSync {
                    let hasIssues = vm.derived.issueCount > 0
                    let title = hasIssues ? "Synced · \(vm.derived.issueCount) \(vm.derived.issueCount == 1 ? "Issue" : "Issues")" : "Synced ✓"
                    let fill = hasIssues ? DesignTokens.Colors.syncedIssuesAccent : DesignTokens.Colors.syncedCleanAccent
                    daVinciButton(
                        title: title,
                        systemImage: hasIssues ? "exclamationmark.triangle.fill" : "checkmark.circle.fill",
                        fill: fill,
                        border: fill.opacity(0.9),
                        bold: true,
                        disabled: vm.snapshot.clips.isEmpty || vm.progress.isImporting
                    ) {
                        vm.runSync()
                    }
                    .help("Re-run full synchronization")
                } else {
                    let canSync = !vm.snapshot.clips.isEmpty && !vm.progress.isImporting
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
                    .help("Synchronize all camera and audio tracks")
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
                        Button(preset.rawValue) {
                            vm.applyHeightPreset(preset)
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
                .help("Track Height")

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

    // MARK: - Compact Timeline Info Strip (Always Visible Below Flat Top Bar)

    private var timelineMetadataStrip: some View {
        HStack(spacing: DesignTokens.Space.sm) {
            let w = vm.snapshot.width ?? 1920
            let h = vm.snapshot.height ?? 1080
            let fps = FrameRateFormatting.label(for: vm.snapshot.timelineFps)
            let df = (vm.snapshot.dropFrame == true) ? " DF" : ""
            let srKhz = String(format: "%g kHz", Double(vm.snapshot.audioSampleRate ?? 48_000) / 1000.0)
            Text("\(vm.snapshot.name) · \(w)×\(h) · \(fps)\(df) fps · \(srKhz) · \(vm.snapshot.clips.count) clips")
                .font(DesignTokens.Typography.monoMetric)
                .foregroundStyle(DesignTokens.Colors.studioSubtleText)
                .lineLimit(1)
                .truncationMode(.middle)

            Spacer(minLength: DesignTokens.Space.sm)

            if !vm.derived.mixedFpsClips.isEmpty {
                metaBadge("Mixed FPS: \(vm.derived.mixedFpsClips.count)", color: DesignTokens.Colors.syncAccent, clip: vm.derived.mixedFpsClips.first)
            }
            if !vm.derived.vfrClips.isEmpty {
                metaBadge("VFR: \(vm.derived.vfrClips.count)", color: DesignTokens.Colors.warningOrange, clip: vm.derived.vfrClips.first)
            }
            if !vm.derived.retimedClips.isEmpty {
                metaBadge("Retimed: \(vm.derived.retimedClips.count)", color: DesignTokens.Colors.warningOrange, clip: vm.derived.retimedClips.first)
            }
            if !vm.offlineClipIds.isEmpty {
                let firstOffline = vm.snapshot.clips.first { vm.offlineClipIds.contains($0.id) }
                metaBadge("Offline: \(vm.offlineClipIds.count)", color: DesignTokens.Colors.errorRed, clip: firstOffline)
            }
        }
        .padding(.horizontal, DesignTokens.Space.md)
        .padding(.vertical, 5)
        .background(DesignTokens.Colors.studioPanelSurface)
        .overlay(alignment: .bottom) {
            Rectangle().fill(DesignTokens.Colors.studioBorder).frame(height: 1)
        }
    }

    private func metaBadge(_ title: String, color: Color, clip: FfiClip?) -> some View {
        Button {
            if let clip {
                vm.selectClip(clip.id, openInspector: true)
            }
        } label: {
            Text(title)
                .font(DesignTokens.Typography.caption.weight(.medium))
                .foregroundStyle(color)
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(color.opacity(0.14), in: RoundedRectangle(cornerRadius: DesignTokens.Radius.badge))
                .overlay(
                    RoundedRectangle(cornerRadius: DesignTokens.Radius.badge)
                        .strokeBorder(color.opacity(0.38), lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
        .disabled(clip == nil)
        .accessibilityLabel(title)
    }

    // MARK: - Post-Sync Group, Issue Jump & Smart Re-Sync Bar

    private var syncGroupJumpBar: some View {
        HStack(spacing: DesignTokens.Space.sm) {
            if !vm.snapshot.islands.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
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
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(tint.opacity(0.14), in: RoundedRectangle(cornerRadius: DesignTokens.Radius.badge))
                                .overlay(
                                    RoundedRectangle(cornerRadius: DesignTokens.Radius.badge)
                                        .strokeBorder(tint.opacity(0.42), lineWidth: 1)
                                )
                            }
                            .buttonStyle(.plain)
                            .help("Jump to \(island.name) (\(FrameRateFormatting.formatTimecode(seconds: island.startSeconds, fps: vm.snapshot.timelineFps, dropFrame: vm.snapshot.dropFrame ?? false)))")
                            .accessibilityLabel("Jump to \(island.name)")
                        }
                    }
                    .padding(.vertical, 1)
                }
            }

            Spacer(minLength: DesignTokens.Space.sm)

            HStack(spacing: 6) {
                resultCountChip("Synced \(vm.derived.syncedClipsCount)", color: DesignTokens.Colors.syncedGreen, clip: nil)
                if !vm.derived.reviewClips.isEmpty {
                    resultCountChip("Review \(vm.derived.reviewClips.count)", color: DesignTokens.Colors.warningOrange, clip: vm.derived.reviewClips.first)
                }
                if !vm.derived.unmatchedClips.isEmpty {
                    resultCountChip("Unmatched \(vm.derived.unmatchedClips.count)", color: DesignTokens.Colors.warningOrange, clip: vm.derived.unmatchedClips.first)
                }
                if !vm.offlineClipIds.isEmpty {
                    let firstOffline = vm.snapshot.clips.first { vm.offlineClipIds.contains($0.id) }
                    resultCountChip("Offline \(vm.offlineClipIds.count)", color: DesignTokens.Colors.errorRed, clip: firstOffline)
                }
                if !vm.derived.driftedClips.isEmpty {
                    resultCountChip("Drift \(vm.derived.driftedClips.count)", color: DesignTokens.Colors.warningOrange, clip: vm.derived.driftedClips.first)
                }
            }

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
                .help("Lock all verified synced clips and re-run Deep Rescue on unmatched clips only")
            }

            if vm.canUndoSync {
                Button {
                    vm.undoLastSync()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.uturn.backward")
                            .font(.system(size: 10, weight: .semibold))
                        Text("Undo Sync")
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
                .help("Restore timeline offsets from before the last synchronization pass")
            }

            if vm.derived.issueCount > 0 {
                Button {
                    vm.jumpToNextIssue()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 10, weight: .semibold))
                        Text("Next Issue")
                            .font(DesignTokens.Typography.caption.weight(.semibold))
                    }
                    .foregroundStyle(DesignTokens.Colors.warningOrange)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(DesignTokens.Colors.warningOrange.opacity(0.15), in: RoundedRectangle(cornerRadius: DesignTokens.Radius.badge))
                    .overlay(
                        RoundedRectangle(cornerRadius: DesignTokens.Radius.badge)
                            .strokeBorder(DesignTokens.Colors.warningOrange.opacity(0.45), lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
                .help("Jump to next clip needing attention and open Clip Inspector")
                .accessibilityLabel("Jump to next issue")
            }
        }
        .padding(.horizontal, DesignTokens.Space.md)
        .padding(.vertical, 5)
        .background(DesignTokens.Colors.studioHeaderSurface)
        .overlay(alignment: .bottom) {
            Rectangle().fill(DesignTokens.Colors.studioBorder).frame(height: 1)
        }
    }

    private func resultCountChip(_ label: String, color: Color, clip: FfiClip?) -> some View {
        Button {
            if let clip {
                vm.selectClip(clip.id, openInspector: true)
            }
        } label: {
            Text(label)
                .font(DesignTokens.Typography.caption.weight(.semibold))
                .foregroundStyle(color)
                .padding(.horizontal, 7)
                .padding(.vertical, 2.5)
                .background(color.opacity(0.14), in: RoundedRectangle(cornerRadius: DesignTokens.Radius.badge))
                .overlay(
                    RoundedRectangle(cornerRadius: DesignTokens.Radius.badge)
                        .strokeBorder(color.opacity(0.35), lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
        .disabled(clip == nil)
        .accessibilityLabel(label)
    }

    // MARK: - Dismissible Status Banner

    private func statusBannerBar(_ message: String) -> some View {
        HStack(spacing: DesignTokens.Space.sm) {
            Text(message)
                .font(DesignTokens.Typography.caption)
                .foregroundStyle(.white)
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
                    .foregroundStyle(DesignTokens.Colors.studioSubtleText)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss Status Banner")
        }
        .padding(.horizontal, DesignTokens.Space.md)
        .padding(.vertical, 6)
        .background(DesignTokens.Colors.syncAccent.opacity(0.18))
        .overlay(alignment: .bottom) {
            Rectangle().fill(DesignTokens.Colors.studioBorder).frame(height: 1)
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
