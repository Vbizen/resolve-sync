import AppKit
import SwiftUI

/// Native grouped macOS Export Sheet with pre-filled Output Folder & Filename,
/// unified format selector (Auto, XML, FCPXML, OTIO, AAF, All Compatible Formats),
/// preflight validation status, and collapsed advanced options.
struct ExportTimelineSheet: View {
    @Bindable var vm: SyncWorkspaceViewModel
    @Bindable var exportConfig: ExportConfiguration
    let progress: SyncProgressModel

    @Environment(\.dismiss) private var dismiss
    @State private var exportError: String? = nil
    @State private var showAdvanced = false
    @State private var preflightReport: FfiExportValidationReport? = nil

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
                            Text(exportConfig.format == .allCompatible ? ".+" : ".\(exportConfig.activeExtensionLabel)")
                                .font(DesignTokens.Typography.monoCode)
                                .foregroundStyle(.secondary)
                                .frame(width: 62, alignment: .leading)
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

                Section("Format") {
                    Picker("Export Format", selection: $exportConfig.format) {
                        ForEach(ExportFormat.allCases) { fmt in
                            Text(fmt.displayName).tag(fmt)
                        }
                    }
                    .accessibilityLabel("Export Timeline Format")
                    .onChange(of: exportConfig.format) { _, _ in
                        refreshPreflight()
                    }

                    Text(formatGuidanceText)
                        .font(DesignTokens.Typography.caption)
                        .foregroundStyle(.secondary)

                    if exportConfig.resolvedSingleFormat == .fcpxml || exportConfig.format == .allCompatible {
                        Picker("FCPXML Version", selection: $exportConfig.fcpxmlVersion) {
                            Text("v1.9").tag(FfiFcpXmlVersion.v19)
                            Text("v1.10").tag(FfiFcpXmlVersion.v110)
                            Text("v1.11").tag(FfiFcpXmlVersion.v111)
                            Text("v1.12").tag(FfiFcpXmlVersion.v112)
                            Text("v1.13").tag(FfiFcpXmlVersion.v113)
                            Text("v1.14").tag(FfiFcpXmlVersion.v114)
                        }
                        .accessibilityLabel("FCPXML Schema Version")
                    }
                }

                Section("Timeline & Validation") {
                    LabeledContent("Timeline") {
                        Text(timelineSummaryText)
                            .font(DesignTokens.Typography.monoMetric)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    if let report = preflightReport {
                        HStack(spacing: DesignTokens.Space.sm) {
                            Image(systemName: report.hasErrors
                                  ? "xmark.circle.fill"
                                  : (report.warningCount > 0 ? "exclamationmark.triangle.fill" : "checkmark.circle.fill"))
                                .foregroundStyle(report.hasErrors
                                                 ? DesignTokens.Colors.errorRed
                                                 : (report.warningCount > 0 ? DesignTokens.Colors.warningOrange : DesignTokens.Colors.syncedGreen))
                                .accessibilityHidden(true)
                            Text(report.summary)
                                .font(DesignTokens.Typography.caption)
                                .foregroundStyle(report.hasErrors ? DesignTokens.Colors.errorRed : .secondary)
                                .lineLimit(2)
                            Spacer()
                        }
                    }
                }

                Section {
                    DisclosureGroup("Advanced Options", isExpanded: $showAdvanced) {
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

                        Picker("Unmatched Clips", selection: $exportConfig.unmatchedExportMode) {
                            Text("Keep on Original Track").tag(FfiUnmatchedExportMode.keepOnTrack)
                            Text("Chronological on Track").tag(FfiUnmatchedExportMode.chronologicalInPlace)
                            Text("Separate B-Roll Track").tag(FfiUnmatchedExportMode.separateBRollTrack)
                            Text("Exclude from Export").tag(FfiUnmatchedExportMode.exclude)
                        }
                        .accessibilityLabel("Unmatched Clips Placement")

                        Toggle("Remove Common Gaps (> 2s → 1s)", isOn: $exportConfig.removeCommonGaps)
                        Toggle("Cut Lone Recorder Audio (±2s handles)", isOn: $exportConfig.cutLoneRecorderAudio)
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
                        .lineLimit(4)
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
                            let urls = try await vm.performConfiguredExportAsync()
                            dismiss()
                            if !urls.isEmpty {
                                NSWorkspace.shared.activateFileViewerSelecting(urls)
                            }
                        } catch {
                            exportError = error.localizedDescription
                        }
                    }
                } label: {
                    Text(exportButtonTitle)
                        .padding(.horizontal, DesignTokens.Space.sm)
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(progress.isExporting || (preflightReport?.hasErrors == true && exportConfig.format != .allCompatible))
                .accessibilityLabel("Export as \(exportConfig.format.displayName)")
            }
            .padding(.horizontal, DesignTokens.Space.xl)
            .padding(.vertical, DesignTokens.Space.md)
        }
        .frame(width: 560, height: 500)
        .onAppear {
            refreshPreflight()
        }
    }

    private var formatGuidanceText: String {
        if exportConfig.format == .auto {
            let resolved = exportConfig.resolvedSingleFormat
            if let ver = exportConfig.detectedSourceVersion, !ver.isEmpty {
                return "Matched imported \(resolved.displayName) v\(ver) — \(resolved.compatibilityHint)"
            }
            return "Matches \(resolved.displayName) — \(resolved.compatibilityHint)"
        }
        return exportConfig.format.compatibilityHint
    }

    private var timelineSummaryText: String {
        let w = vm.snapshot.width ?? 1920
        let h = vm.snapshot.height ?? 1080
        let fps = FrameRateFormatting.label(for: vm.snapshot.timelineFps)
        let dfTag = (vm.snapshot.dropFrame == true) ? " DF" : ""
        let srKhz = String(format: "%g kHz", Double(vm.snapshot.audioSampleRate ?? 48_000) / 1000.0)
        return "\(w)×\(h) · \(fps)\(dfTag) fps · \(srKhz) · \(vm.snapshot.clips.count) clips"
    }

    private var exportButtonTitle: String {
        if exportConfig.format == .allCompatible {
            return "Export All Formats"
        }
        return "Export .\(exportConfig.activeExtensionLabel.uppercased())"
    }

    private func refreshPreflight() {
        let target = exportConfig.resolvedSingleFormat
        preflightReport = vm.validateExportPreflight(format: target)
    }
}
