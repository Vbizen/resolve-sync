import SwiftUI

/// Reusable Synchronization & Cleanup Settings view shared by BOTH the compact toolbar
/// settings popover (`isSettingsWindow == false`) and the native macOS Settings window (`⌘,`).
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
            .frame(width: 480, height: 470)
        } else {
            VStack(alignment: .leading, spacing: DesignTokens.Space.md) {
                Text("Synchronization Settings")
                    .font(DesignTokens.Typography.sheetTitle)

                VStack(alignment: .leading, spacing: 6) {
                    Text("Audio Sync Mode")
                        .font(DesignTokens.Typography.caption)
                        .foregroundStyle(.secondary)
                    Picker("Audio Sync Mode", selection: $vm.syncMode) {
                        Text("Normal (Fast)").tag(FfiSyncMode.normal)
                        Text("Bad Audio (Reverb Rescue)").tag(FfiSyncMode.deepBadAudio)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .accessibilityLabel("Audio Sync Mode")
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("Timecode / Audio LTC")
                        .font(DesignTokens.Typography.caption)
                        .foregroundStyle(.secondary)
                    Picker("Timecode / Audio LTC", selection: $vm.timecodeSyncPolicy) {
                        Text("Auto (Safe)").tag(FfiTimecodeSyncPolicy.auto)
                        Text("Off (Pure Audio)").tag(FfiTimecodeSyncPolicy.off)
                        Text("Force TC / LTC").tag(FfiTimecodeSyncPolicy.forceTcLtc)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .accessibilityLabel("Timecode and Audio LTC Policy")
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("Clip Order Hint")
                        .font(DesignTokens.Typography.caption)
                        .foregroundStyle(.secondary)
                    Picker("Clip Order Hint", selection: $vm.clipOrderPolicy) {
                        Text("Auto (Wrong-Clock Safe)").tag(FfiClipOrderPolicy.auto)
                        Text("By Date & Time").tag(FfiClipOrderPolicy.byDateTime)
                        Text("By Filename").tag(FfiClipOrderPolicy.byFilename)
                        Text("Ignore Order").tag(FfiClipOrderPolicy.ignore)
                    }
                    .labelsHidden()
                    .accessibilityLabel("Clip Order Hint")
                }

                Divider()

                VStack(alignment: .leading, spacing: 6) {
                    Text("Unsynced Clips Placement")
                        .font(DesignTokens.Typography.caption)
                        .foregroundStyle(.secondary)
                    Picker("Unsynced Clips Placement", selection: $exportConfig.unmatchedExportMode) {
                        Text("Keep on Original Track (Default)").tag(FfiUnmatchedExportMode.keepOnTrack)
                        Text("Chronological on Track").tag(FfiUnmatchedExportMode.chronologicalInPlace)
                        Text("Separate B-Roll Track").tag(FfiUnmatchedExportMode.separateBRollTrack)
                        Text("Exclude from Export").tag(FfiUnmatchedExportMode.exclude)
                    }
                    .labelsHidden()
                    .accessibilityLabel("Unsynced Clips Placement")
                }

                VStack(alignment: .leading, spacing: DesignTokens.Space.sm) {
                    Text("Optional Timeline Cleanup")
                        .font(DesignTokens.Typography.caption)
                        .foregroundStyle(.secondary)
                    Toggle("Remove Common Gaps (> 2s → 1s)", isOn: $exportConfig.removeCommonGaps)
                        .font(DesignTokens.Typography.control)
                    Toggle("Cut Lone Recorder Audio (±2s handles)", isOn: $exportConfig.cutLoneRecorderAudio)
                        .font(DesignTokens.Typography.control)
                }

                Divider()

                HStack {
                    Text("Appearance & cache in Settings (⌘,)")
                        .font(DesignTokens.Typography.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
            }
            .disabled(vm.progress.isSyncing)
            .padding(DesignTokens.Space.lg)
            .frame(width: 330)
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
            Picker("Appearance", selection: $vm.appearance) {
                ForEach(AppAppearancePreference.allCases) { pref in
                    Text(pref.displayName).tag(pref)
                }
            }
            .pickerStyle(.segmented)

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
