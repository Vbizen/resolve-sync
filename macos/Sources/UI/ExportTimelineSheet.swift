import AppKit
import SwiftUI

/// Flat DaVinci Dark Export Sheet with clean format ordering (Auto -> OTIO -> XML -> FCPXML -> AAF),
/// FCPXML 3-mode multicam structure selector, preflight validation, overwrite confirmation,
/// and collapsed Advanced Options (without duplicating Settings cleanup toggles).
struct ExportTimelineSheet: View {
    @Bindable var vm: SyncWorkspaceViewModel
    @Bindable var exportConfig: ExportConfiguration
    let progress: SyncProgressModel

    @Environment(\.dismiss) private var dismiss
    @State private var exportError: String? = nil
    @State private var showAdvanced = false
    @State private var preflightReport: FfiExportValidationReport? = nil
    @State private var showOverwriteAlert = false
    @State private var pendingOverwritePath: String = ""

    private var isFcpxmlActive: Bool {
        exportConfig.resolvedSingleFormat == .fcpxml
    }

    private var isMulticamActive: Bool {
        isFcpxmlActive && (exportConfig.fcpxmlTimelineMode == .nativeMulticam || exportConfig.fcpxmlTimelineMode == .bothTimelineAndMulticam)
    }

    private var cameraTracks: [FfiTrack] {
        vm.snapshot.tracks.filter { $0.kind == .camera }
    }

    private var audioTracks: [FfiTrack] {
        vm.snapshot.tracks.filter { $0.kind == .externalAudio }
    }

    var body: some View {
        VStack(spacing: 0) {
            // Sheet Title Header
            HStack {
                Label("Export Synced Timeline", systemImage: "square.and.arrow.up")
                    .font(DesignTokens.Typography.sheetTitle)
                    .foregroundStyle(.white)
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(progress.isExporting)
            }
            .padding(.horizontal, DesignTokens.Space.xl)
            .padding(.top, DesignTokens.Space.lg)
            .padding(.bottom, DesignTokens.Space.md)
            .background(DesignTokens.Colors.studioHeaderSurface)

            Divider().overlay(DesignTokens.Colors.studioBorder)

            Form {
                Section("Output File") {
                    LabeledContent("Filename") {
                        HStack(spacing: DesignTokens.Space.sm) {
                            TextField("Filename", text: $exportConfig.fileBaseName)
                                .textFieldStyle(.roundedBorder)
                                .accessibilityLabel("Export Filename")
                            Text(".\(exportConfig.activeExtensionLabel)")
                                .font(DesignTokens.Typography.monoCode)
                                .foregroundStyle(.secondary)
                                .frame(width: 68, alignment: .leading)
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
                        if !isFcpxmlActive && exportConfig.driftChoice == .fcpxmlTimeMap {
                            exportConfig.driftChoice = .off
                        }
                        refreshPreflight()
                    }

                    Text(formatGuidanceText)
                        .font(DesignTokens.Typography.caption)
                        .foregroundStyle(.secondary)

                    if isFcpxmlActive {
                        Picker("FCPXML Structure", selection: $exportConfig.fcpxmlTimelineMode) {
                            Text("Standard Synchronized Timeline").tag(FfiFcpXmlTimelineMode.stackedTimeline)
                            Text("Native Multicam Clip (Angle Viewer)").tag(FfiFcpXmlTimelineMode.nativeMulticam)
                            Text("Both Timeline & Multicam").tag(FfiFcpXmlTimelineMode.bothTimelineAndMulticam)
                        }
                        .accessibilityLabel("FCPXML Structure")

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

                        Picker("Clock Drift", selection: $exportConfig.driftChoice) {
                            Text(ExportDriftChoice.off.displayName).tag(ExportDriftChoice.off)
                            Text(ExportDriftChoice.autoSplitAtSilence.displayName).tag(ExportDriftChoice.autoSplitAtSilence)
                            Text(ExportDriftChoice.autoBakeWav.displayName).tag(ExportDriftChoice.autoBakeWav)
                            if isFcpxmlActive {
                                Text(ExportDriftChoice.fcpxmlTimeMap.displayName).tag(ExportDriftChoice.fcpxmlTimeMap)
                            }
                        }
                        .accessibilityLabel("Clock Drift Export Mode")

                        if isMulticamActive {
                            Picker("Primary Camera Angle", selection: $exportConfig.primaryVideoTrackId) {
                                Text("Auto — Earliest Camera").tag(UInt32?.none)
                                ForEach(cameraTracks, id: \.id) { track in
                                    Text(track.name).tag(UInt32?.some(track.id))
                                }
                            }
                            .accessibilityLabel("Primary Camera Angle")

                            Picker("Master Audio Angle", selection: $exportConfig.masterAudioTrackId) {
                                Text("Auto — All External Recorders").tag(UInt32?.none)
                                ForEach(audioTracks, id: \.id) { track in
                                    Text(track.name).tag(UInt32?.some(track.id))
                                }
                                ForEach(cameraTracks, id: \.id) { track in
                                    Text("\(track.name) (Camera Audio)").tag(UInt32?.some(track.id))
                                }
                            }
                            .accessibilityLabel("Master Audio Angle")
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .background(DesignTokens.Colors.timelineCanvasSwiftUI)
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
                .padding(.vertical, DesignTokens.Space.sm)
                .background(DesignTokens.Colors.studioHeaderSurface)
            }

            Divider().overlay(DesignTokens.Colors.studioBorder)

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
                    let targetURL = exportConfig.outputURL(fallbackTimelineName: vm.snapshot.name)
                    if FileManager.default.fileExists(atPath: targetURL.path) {
                        pendingOverwritePath = targetURL.lastPathComponent
                        showOverwriteAlert = true
                    } else {
                        runExport()
                    }
                } label: {
                    Text(exportButtonTitle)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6)
                        .background(
                            (progress.isExporting || preflightReport?.hasErrors == true)
                                ? DesignTokens.Colors.studioElevatedSurface
                                : DesignTokens.Colors.exportReadyAccent,
                            in: RoundedRectangle(cornerRadius: DesignTokens.Radius.card)
                        )
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.defaultAction)
                .disabled(progress.isExporting || (preflightReport?.hasErrors == true))
                .accessibilityLabel("Export as \(exportConfig.format.displayName)")
            }
            .padding(.horizontal, DesignTokens.Space.xl)
            .padding(.vertical, DesignTokens.Space.md)
            .background(DesignTokens.Colors.studioHeaderSurface)
        }
        .background(DesignTokens.Colors.timelineCanvasSwiftUI)
        .frame(width: 580, height: isFcpxmlActive ? 540 : 480)
        .preferredColorScheme(.dark)
        .onAppear {
            refreshPreflight()
        }
        .alert("Replace Existing File?", isPresented: $showOverwriteAlert) {
            Button("Cancel", role: .cancel) {}
            Button("Replace", role: .destructive) {
                runExport()
            }
        } message: {
            Text("\"\(pendingOverwritePath)\" already exists in the selected folder. Replacing it uses safe atomic write so the existing file is preserved if validation fails.")
        }
    }

    private func runExport() {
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
        "Export .\(exportConfig.activeExtensionLabel.uppercased())"
    }

    private func refreshPreflight() {
        let target = exportConfig.resolvedSingleFormat
        preflightReport = vm.validateExportPreflight(format: target)
    }
}
