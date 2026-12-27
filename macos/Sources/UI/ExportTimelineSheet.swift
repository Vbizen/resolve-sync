import AppKit
import SwiftUI

/// Native grouped macOS Export Sheet with pre-filled Output Folder & Filename,
/// 4-format selector (`.otio`, `.fcpxml`, `.xml`, `.aaf`), Zero-Compound-Clip Clock Drift
/// handling, and non-blocking background export progress.
struct ExportTimelineSheet: View {
    @Bindable var vm: SyncWorkspaceViewModel
    @Bindable var exportConfig: ExportConfiguration
    let progress: SyncProgressModel

    @Environment(\.dismiss) private var dismiss
    @State private var exportError: String? = nil

    var body: some View {
        VStack(spacing: 0) {
            // Sheet Title Header
            HStack {
                Label("Export Synced Timeline", systemImage: "square.and.arrow.up")
                    .font(DesignTokens.Typography.sheetTitle)
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(progress.isExporting)
            }
            .padding(.horizontal, DesignTokens.Space.xl)
            .padding(.top, DesignTokens.Space.lg)
            .padding(.bottom, DesignTokens.Space.md)

            Divider()

            Form {
                Section("Output File") {
                    LabeledContent("Filename") {
                        HStack(spacing: DesignTokens.Space.sm) {
                            TextField("Filename", text: $exportConfig.fileBaseName)
                                .textFieldStyle(.roundedBorder)
                                .accessibilityLabel("Export Filename")
                            Text(".\(exportConfig.format.fileExtension)")
                                .font(DesignTokens.Typography.monoCode)
                                .foregroundStyle(.secondary)
                                .frame(width: 58, alignment: .leading)
                        }
                    }

                    LabeledContent("Folder") {
                        HStack(spacing: DesignTokens.Space.sm) {
                            Image(systemName: "folder")
                                .foregroundStyle(.secondary)
                                .accessibilityHidden(true)
                            Text(exportConfig.directoryURL.path)
                                .font(DesignTokens.Typography.monoCode)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer()
                            Button("Choose...") {
                                TimelinePanels.chooseExportFolder(initialDirectory: exportConfig.directoryURL) { dir in
                                    exportConfig.directoryURL = dir
                                }
                            }
                            .controlSize(.small)
                            .accessibilityLabel("Choose Export Output Folder")
                        }
                    }
                }

                Section("Target Editor & Format") {
                    Picker("Target Editor", selection: Binding(
                        get: { exportConfig.targetNle },
                        set: { exportConfig.selectTargetNle($0) }
                    )) {
                        ForEach(ExportTargetNle.allCases) { target in
                            Text(target.displayName).tag(target)
                        }
                    }
                    .pickerStyle(.segmented)
                    .accessibilityLabel("Target Video Editor")

                    Picker("Format", selection: $exportConfig.format) {
                        ForEach(ExportFormat.allCases) { fmt in
                            Text(fmt.displayName).tag(fmt)
                        }
                    }
                    .accessibilityLabel("Export Timeline Format")

                    if exportConfig.format == .fcpxml {
                        Picker("FCPXML Version", selection: $exportConfig.fcpxmlVersion) {
                            Text("v1.9 (Legacy Resolve)").tag(FfiFcpXmlVersion.v19)
                            Text("v1.10 (Universal)").tag(FfiFcpXmlVersion.v110)
                            Text("v1.11").tag(FfiFcpXmlVersion.v111)
                            Text("v1.13 (Latest)").tag(FfiFcpXmlVersion.v113)
                        }
                        .accessibilityLabel("FCPXML Schema Version")
                    }
                }

                Section {
                    Toggle("Mute Camera Scratch Audio on Export", isOn: Binding(
                        get: { vm.derived.allCameraScratchMutedOnExport },
                        set: { _ in vm.toggleAllCameraScratchMuteOnExport() }
                    ))

                    Picker("Clock Drift", selection: $exportConfig.driftExportMode) {
                        Text("Off — Markers Only (Default)").tag(FfiDriftExportMode.off)
                        Text("Auto-Split Long Audio at Silence").tag(FfiDriftExportMode.autoSplitAtSilence)
                        Text("Auto-Bake Drift-Free WAVs (_ConformedAudio/)").tag(FfiDriftExportMode.autoBakeWav)
                    }
                    .accessibilityLabel("Clock Drift Export Mode")
                } header: {
                    HStack {
                        Text("Audio & Clock Drift (Zero Compound Clips)")
                        Spacer()
                        if !vm.derived.driftedClips.isEmpty {
                            Text("\(vm.derived.driftedClips.count) drifted")
                                .font(DesignTokens.Typography.caption)
                                .foregroundStyle(DesignTokens.Colors.warningOrange)
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .disabled(progress.isExporting)

            if let err = exportError {
                HStack(spacing: DesignTokens.Space.sm) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(DesignTokens.Colors.errorRed)
                        .accessibilityHidden(true)
                    Text(err)
                        .font(DesignTokens.Typography.caption)
                        .foregroundStyle(DesignTokens.Colors.errorRed)
                        .lineLimit(3)
                    Spacer()
                }
                .padding(.horizontal, DesignTokens.Space.xl)
                .padding(.bottom, DesignTokens.Space.sm)
            }

            Divider()

            // Footer Actions
            HStack(spacing: DesignTokens.Space.md) {
                Button {
                    vm.pushToResolveStudio()
                    dismiss()
                } label: {
                    Label("Push to Resolve Studio", systemImage: "paperplane")
                }
                .buttonStyle(.bordered)
                .disabled(progress.isExporting || vm.isResolveBridgeBusy)
                .accessibilityLabel("Push Synced Timeline to DaVinci Resolve Studio")

                Spacer()

                if progress.isExporting {
                    HStack(spacing: DesignTokens.Space.sm) {
                        ProgressView()
                            .controlSize(.small)
                        Text("Exporting...")
                            .font(DesignTokens.Typography.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Button {
                    exportError = nil
                    Task {
                        do {
                            let outURL = try await vm.performConfiguredExportAsync()
                            dismiss()
                            NSWorkspace.shared.activateFileViewerSelecting([outURL])
                        } catch {
                            exportError = error.localizedDescription
                        }
                    }
                } label: {
                    Text("Export .\(exportConfig.format.fileExtension.uppercased())")
                        .padding(.horizontal, DesignTokens.Space.sm)
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(progress.isExporting)
                .accessibilityLabel("Export as \(exportConfig.format.displayName)")
            }
            .padding(.horizontal, DesignTokens.Space.xl)
            .padding(.vertical, DesignTokens.Space.md)
        }
        .frame(width: 540, height: 470)
    }
}
