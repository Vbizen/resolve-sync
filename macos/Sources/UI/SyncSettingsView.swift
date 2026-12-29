import SwiftUI

/// Reusable DaVinci Dark Studio Synchronization & Cleanup Settings view shared by BOTH
/// the wider 420pt toolbar settings popover (`isSettingsWindow == false`) and macOS Settings (`⌘,`).
struct SyncSettingsView: View {
    @Bindable var vm: SyncWorkspaceViewModel
    @Bindable var exportConfig: ExportConfiguration
    let isSettingsWindow: Bool

    var body: some View {
        if isSettingsWindow {
            Form {
                syncEngineSection
                cleanupSection
                workspaceSection
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .background(DesignTokens.Colors.timelineCanvasSwiftUI)
            .frame(width: 500, height: 490)
            .preferredColorScheme(.dark)
        } else {
            VStack(alignment: .leading, spacing: DesignTokens.Space.md) {
                HStack {
                    Label("Synchronization Settings", systemImage: "slider.horizontal.3")
                        .font(DesignTokens.Typography.sheetTitle)
                        .foregroundStyle(.white)
                    Spacer()
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("Audio Sync Mode")
                        .font(DesignTokens.Typography.caption)
                        .foregroundStyle(DesignTokens.Colors.studioSubtleText)
                    Picker("Audio Sync Mode", selection: $vm.syncMode) {
                        Text("Normal (Fast)").tag(FfiSyncMode.normal)
                        Text("Bad Audio (Reverb Rescue)").tag(FfiSyncMode.deepBadAudio)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(maxWidth: .infinity)
                    .accessibilityLabel("Audio Sync Mode")
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("Timecode / Audio LTC")
                        .font(DesignTokens.Typography.caption)
                        .foregroundStyle(DesignTokens.Colors.studioSubtleText)
                    Picker("Timecode / Audio LTC", selection: $vm.timecodeSyncPolicy) {
                        Text("Auto (Safe)").tag(FfiTimecodeSyncPolicy.auto)
                        Text("Off (Pure Audio)").tag(FfiTimecodeSyncPolicy.off)
                        Text("Force TC / LTC").tag(FfiTimecodeSyncPolicy.forceTcLtc)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(maxWidth: .infinity)
                    .accessibilityLabel("Timecode and Audio LTC Policy")
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("Clip Order Hint")
                        .font(DesignTokens.Typography.caption)
                        .foregroundStyle(DesignTokens.Colors.studioSubtleText)
                    Picker("Clip Order Hint", selection: $vm.clipOrderPolicy) {
                        Text("Auto (Wrong-Clock Safe)").tag(FfiClipOrderPolicy.auto)
                        Text("By Date & Time").tag(FfiClipOrderPolicy.byDateTime)
                        Text("By Filename").tag(FfiClipOrderPolicy.byFilename)
                        Text("Ignore Order").tag(FfiClipOrderPolicy.ignore)
                    }
                    .labelsHidden()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityLabel("Clip Order Hint")
                }

                Divider().overlay(DesignTokens.Colors.studioBorder)

                VStack(alignment: .leading, spacing: 6) {
                    Text("Unsynced Clips Placement")
                        .font(DesignTokens.Typography.caption)
                        .foregroundStyle(DesignTokens.Colors.studioSubtleText)
                    Picker("Unsynced Clips Placement", selection: $exportConfig.unmatchedExportMode) {
                        Text("Keep on Original Track (Default)").tag(FfiUnmatchedExportMode.keepOnTrack)
                        Text("Chronological on Track").tag(FfiUnmatchedExportMode.chronologicalInPlace)
                        Text("Separate B-Roll Track").tag(FfiUnmatchedExportMode.separateBRollTrack)
                        Text("Exclude from Export").tag(FfiUnmatchedExportMode.exclude)
                    }
                    .labelsHidden()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityLabel("Unsynced Clips Placement")
                }

                VStack(alignment: .leading, spacing: DesignTokens.Space.sm) {
                    Text("Optional Timeline Cleanup")
                        .font(DesignTokens.Typography.caption)
                        .foregroundStyle(DesignTokens.Colors.studioSubtleText)
                    Toggle("Remove Common Gaps (> 2s → 1s)", isOn: $exportConfig.removeCommonGaps)
                        .font(DesignTokens.Typography.control)
                    Toggle("Cut Lone Recorder Audio (±2s handles)", isOn: $exportConfig.cutLoneRecorderAudio)
                        .font(DesignTokens.Typography.control)
                }

                Divider().overlay(DesignTokens.Colors.studioBorder)

                VStack(alignment: .leading, spacing: 6) {
                    Text("Storage I/O Concurrency (SSD / HDD / NAS)")
                        .font(DesignTokens.Typography.caption)
                        .foregroundStyle(DesignTokens.Colors.studioSubtleText)
                    Picker("Storage I/O Concurrency", selection: $vm.storageIOMode) {
                        ForEach(StorageIOMode.allCases) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityLabel("Storage I/O Concurrency")
                }

                HStack {
                    Text("Cache & Resolve Studio in Settings (⌘,)")
                        .font(DesignTokens.Typography.caption)
                        .foregroundStyle(DesignTokens.Colors.studioSubtleText)
                    Spacer()
                }
            }
            .disabled(vm.progress.isSyncing)
            .padding(DesignTokens.Space.lg)
            .frame(width: 420)
            .background(DesignTokens.Colors.studioPanelSurface)
            .preferredColorScheme(.dark)
        }
    }

    // MARK: - Grouped Form Sections (macOS Settings Window)

    private var syncEngineSection: some View {
        Section("Audio Synchronization") {
            Picker("Audio Sync Mode", selection: $vm.syncMode) {
                Text("Normal (Fast)").tag(FfiSyncMode.normal)
                Text("Bad Audio (Reverb Rescue)").tag(FfiSyncMode.deepBadAudio)
            }
            .pickerStyle(.segmented)

            Picker("Timecode / Audio LTC", selection: $vm.timecodeSyncPolicy) {
                Text("Auto (Safe)").tag(FfiTimecodeSyncPolicy.auto)
                Text("Off (Pure Audio)").tag(FfiTimecodeSyncPolicy.off)
                Text("Force TC / LTC").tag(FfiTimecodeSyncPolicy.forceTcLtc)
            }
            .pickerStyle(.segmented)

            Picker("Clip Order Hint", selection: $vm.clipOrderPolicy) {
                Text("Auto (Wrong-Clock Safe)").tag(FfiClipOrderPolicy.auto)
                Text("By Date & Time").tag(FfiClipOrderPolicy.byDateTime)
                Text("By Filename").tag(FfiClipOrderPolicy.byFilename)
                Text("Ignore Order").tag(FfiClipOrderPolicy.ignore)
            }
        }
        .disabled(vm.progress.isSyncing)
    }

    private var cleanupSection: some View {
        Section("Optional Export Timeline Cleanup") {
            Picker("Unsynced Clips", selection: $exportConfig.unmatchedExportMode) {
                Text("Keep on Original Track (Default)").tag(FfiUnmatchedExportMode.keepOnTrack)
                Text("Chronological on Track").tag(FfiUnmatchedExportMode.chronologicalInPlace)
                Text("Separate B-Roll Track").tag(FfiUnmatchedExportMode.separateBRollTrack)
                Text("Exclude from Export").tag(FfiUnmatchedExportMode.exclude)
            }

            Toggle("Remove Common Gaps (> 2s → 1s)", isOn: $exportConfig.removeCommonGaps)
            Toggle("Cut Lone Recorder Audio (±2s handles)", isOn: $exportConfig.cutLoneRecorderAudio)
        }
    }

    private var workspaceSection: some View {
        Section("Workspace & Storage") {
            Picker("Storage I/O", selection: $vm.storageIOMode) {
                ForEach(StorageIOMode.allCases) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }

            LabeledContent("DaVinci Resolve Studio") {
                HStack(spacing: DesignTokens.Space.sm) {
                    Text(vm.resolveStatusText)
                        .font(DesignTokens.Typography.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Button("Check") {
                        vm.refreshResolveStatus()
                    }
                    .controlSize(.small)
                    .disabled(vm.isCheckingResolve)
                    .accessibilityLabel("Check DaVinci Resolve Studio Connection")
                }
            }

            LabeledContent("Audio & Waveform Cache") {
                HStack(spacing: DesignTokens.Space.sm) {
                    Text(vm.diskCacheSizeText)
                        .font(DesignTokens.Typography.monoMetric)
                        .foregroundStyle(.secondary)
                    Button("Clear Cache") {
                        Task {
                            await vm.clearDiskCacheAsync()
                        }
                    }
                    .controlSize(.small)
                    .disabled(vm.progress.isSyncing)
                    .accessibilityLabel("Clear Audio and Waveform Disk Cache")
                }
            }
        }
    }
}
