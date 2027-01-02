import SwiftUI

/// Isolated 28 pt bottom status bar reading `SyncProgressModel` and `WorkspaceDerivedStats`.
///
/// Isolating high-frequency 4 Hz progress reads into this leaf subview prevents sync progress
/// updates from invalidating the main workspace shell, toolbar, or Metal timeline view.
struct BottomStatusBarView: View {
    @Bindable var vm: SyncWorkspaceViewModel
    let progress: SyncProgressModel

    var body: some View {
        HStack(spacing: DesignTokens.Space.md) {
            if progress.isSyncing || progress.isImporting || progress.isExporting {
                if progress.isSyncing {
                    ProgressView(value: progress.progressFraction)
                        .progressViewStyle(.linear)
                        .frame(width: 120)
                        .controlSize(.small)
                } else {
                    ProgressView()
                        .progressViewStyle(.linear)
                        .frame(width: 120)
                        .controlSize(.small)
                }
                Text(progress.isExporting ? "Exporting synced timeline..." : progress.progressText)
                    .font(DesignTokens.Typography.monoMetric)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                if progress.isImporting {
                    Button("Cancel") {
                        vm.cancelImport()
                    }
                    .buttonStyle(.plain)
                    .font(DesignTokens.Typography.caption.weight(.semibold))
                    .foregroundStyle(DesignTokens.Colors.stopRedAccent)
                }
            } else if vm.snapshot.clips.isEmpty {
                Text("Ready — drop a timeline or camera folders")
                    .font(DesignTokens.Typography.caption)
                    .foregroundStyle(.secondary)
            } else {
                HStack(spacing: DesignTokens.Space.sm) {
                    Text("\(vm.snapshot.tracks.count) tracks")
                    Text("•").accessibilityHidden(true)
                    Text("\(vm.snapshot.clips.count) clips")
                    if vm.derived.hasCompletedSync {
                        Text("•").accessibilityHidden(true)
                        Text("\(vm.derived.syncedClipsCount) synced")
                            .foregroundStyle(DesignTokens.Colors.syncedGreen)
                        if !vm.snapshot.islands.isEmpty {
                            Text("•").accessibilityHidden(true)
                            Text("\(vm.snapshot.islands.count) group(s)")
                        }
                    }
                    Text("•").accessibilityHidden(true)
                    Text(vm.derived.formattedTotalMediaSize)
                    if let metrics = vm.lastMetrics {
                        Text("•").accessibilityHidden(true)
                        Text(metrics.totalMs < 1000
                             ? "\(metrics.totalMs) ms"
                             : String(format: "%.1fs", Double(metrics.totalMs) / 1000.0))
                    }
                }
                .font(DesignTokens.Typography.monoMetric)
                .foregroundStyle(.secondary)
            }

            Spacer()

            if !vm.snapshot.clips.isEmpty {
                HStack(spacing: 6) {
                    if !vm.derived.mixedFpsClips.isEmpty {
                        bottomContextBadge("Mixed FPS \(vm.derived.mixedFpsClips.count)", color: DesignTokens.Colors.syncAccent) {
                            if let clip = vm.derived.mixedFpsClips.first {
                                vm.jumpToClip(clip, openInspector: true)
                            }
                        }
                    }
                    if !vm.derived.vfrClips.isEmpty {
                        bottomContextBadge("VFR \(vm.derived.vfrClips.count)", color: DesignTokens.Colors.warningOrange) {
                            if let clip = vm.derived.vfrClips.first {
                                vm.jumpToClip(clip, openInspector: true)
                            }
                        }
                    }
                    if !vm.derived.retimedClips.isEmpty {
                        bottomContextBadge("Retimed \(vm.derived.retimedClips.count)", color: DesignTokens.Colors.warningOrange) {
                            if let clip = vm.derived.retimedClips.first {
                                vm.jumpToClip(clip, openInspector: true)
                            }
                        }
                    }
                    if !vm.offlineClipIds.isEmpty {
                        Button {
                            TimelinePanels.relinkMediaFolder(vm: vm)
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .font(.system(size: 9.5, weight: .semibold))
                                Text("\(vm.offlineClipIds.count) Offline · Relink...")
                                    .font(DesignTokens.Typography.caption.weight(.semibold))
                            }
                            .foregroundStyle(DesignTokens.Colors.errorRed)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(DesignTokens.Colors.errorRed.opacity(0.16), in: RoundedRectangle(cornerRadius: DesignTokens.Radius.badge))
                            .overlay(
                                RoundedRectangle(cornerRadius: DesignTokens.Radius.badge)
                                    .strokeBorder(DesignTokens.Colors.errorRed.opacity(0.45), lineWidth: 1)
                            )
                        }
                        .buttonStyle(.plain)
                        .help("Relink offline media folder")
                    }

                    Button {
                        vm.showSyncLogPopover.toggle()
                    } label: {
                        HStack(spacing: 5) {
                            if vm.derived.issueCount > 0 {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundStyle(DesignTokens.Colors.warningOrange)
                                Text("Sync Log (\(vm.derived.issueCount))")
                                    .foregroundStyle(DesignTokens.Colors.warningOrange)
                            } else {
                                Image(systemName: vm.derived.hasCompletedSync ? "checkmark.circle.fill" : "list.bullet.rectangle")
                                    .foregroundStyle(vm.derived.hasCompletedSync ? DesignTokens.Colors.syncedGreen : .secondary)
                                Text("Sync Log")
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .font(DesignTokens.Typography.caption.weight(.medium))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(vm.derived.issueCount > 0
                        ? "Sync Log, \(vm.derived.issueCount) issues"
                        : "Sync Log")
                    .accessibilityHint("Shows per-clip synchronization status and warnings")
                    .popover(isPresented: $vm.showSyncLogPopover, arrowEdge: .top) {
                        SyncLogPopoverView(vm: vm)
                    }
                }
            }
        }
        .padding(.horizontal, DesignTokens.Space.md)
        .padding(.vertical, 6)
        .background(DesignTokens.Colors.studioHeaderSurface)
        .overlay(alignment: .top) {
            Rectangle()
                .fill(DesignTokens.Colors.studioBorder)
                .frame(height: 1)
        }
    }

    private func bottomContextBadge(_ label: String, color: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label)
                .font(DesignTokens.Typography.caption.weight(.medium))
                .foregroundStyle(color)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(color.opacity(0.13), in: RoundedRectangle(cornerRadius: DesignTokens.Radius.badge))
                .overlay(
                    RoundedRectangle(cornerRadius: DesignTokens.Radius.badge)
                        .strokeBorder(color.opacity(0.35), lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
    }
}
