import SwiftUI

/// Clean centered drop target for ResolveSync's strict 4-format timeline roundtrip workflow.
struct EmptyTimelineDropView: View {
    let vm: SyncWorkspaceViewModel

    var body: some View {
        VStack(spacing: DesignTokens.Space.lg) {
            Spacer()

            VStack(spacing: DesignTokens.Space.md) {
                Image(systemName: "timeline.selection")
                    .font(.system(size: 40, weight: .light))
                    .foregroundStyle(DesignTokens.Colors.syncAccent)
                    .accessibilityHidden(true)

                Text("Drop a timeline to begin")
                    .font(DesignTokens.Typography.title)

                Text("XML, FCPXML, OTIO or AAF")
                    .font(DesignTokens.Typography.control)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 460)

                HStack(spacing: DesignTokens.Space.sm) {
                    formatBadge(".xml")
                    formatBadge(".fcpxml / .fcpxmld")
                    formatBadge(".otio")
                    formatBadge(".aaf")
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Supported formats: XML, FCPXML, OpenTimelineIO, and Linked-Media AAF")

                HStack(spacing: DesignTokens.Space.sm) {
                    Button {
                        TimelinePanels.openTimeline(vm: vm)
                    } label: {
                        Label("Import Timeline...", systemImage: "square.and.arrow.down")
                            .padding(.horizontal, DesignTokens.Space.xs)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(DesignTokens.Colors.syncAccent)
                    .controlSize(.large)
                    .accessibilityLabel("Import Timeline")
                    .accessibilityHint("Choose a timeline file in OTIO, FCPXML, XML, AAF, or ResolveSync project format")

                    Button {
                        vm.pullFromResolveStudio()
                    } label: {
                        Label("Pull from Resolve Studio", systemImage: "arrow.triangle.2.circlepath")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                    .disabled(vm.isResolveBridgeBusy)
                    .accessibilityLabel("Pull from DaVinci Resolve Studio")
                    .accessibilityHint("Imports the active timeline directly from a running DaVinci Resolve Studio session")
                }
                .padding(.top, DesignTokens.Space.xs)

                if !vm.recentProjectURLs.isEmpty {
                    HStack(spacing: DesignTokens.Space.sm) {
                        Text("Recent:")
                            .font(DesignTokens.Typography.caption)
                            .foregroundStyle(.secondary)
                        ForEach(vm.recentProjectURLs.prefix(3), id: \.path) { url in
                            Button(url.deletingPathExtension().lastPathComponent) {
                                vm.openProjectAsync(from: url)
                            }
                            .buttonStyle(.link)
                            .font(DesignTokens.Typography.caption)
                            .accessibilityLabel("Open recent project \(url.deletingPathExtension().lastPathComponent)")
                        }
                    }
                    .padding(.top, DesignTokens.Space.xs)
                }
            }
            .padding(DesignTokens.Space.xxl + DesignTokens.Space.sm)
            .background(
                RoundedRectangle(cornerRadius: DesignTokens.Radius.panel)
                    .fill(DesignTokens.Colors.studioPanelSurface)
                    .overlay(
                        RoundedRectangle(cornerRadius: DesignTokens.Radius.panel)
                            .strokeBorder(DesignTokens.Colors.studioBorder, lineWidth: 1)
                    )
            )

            Spacer()
        }
        .padding(DesignTokens.Space.xl)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(DesignTokens.Colors.timelineCanvasSwiftUI)
    }

    private func formatBadge(_ label: String) -> some View {
        Text(label)
            .font(DesignTokens.Typography.monoCode)
            .foregroundStyle(DesignTokens.Colors.studioSubtleText)
            .padding(.horizontal, DesignTokens.Space.sm)
            .padding(.vertical, 3)
            .background(
                DesignTokens.Colors.studioElevatedSurface,
                in: RoundedRectangle(cornerRadius: DesignTokens.Radius.badge)
            )
            .overlay(
                RoundedRectangle(cornerRadius: DesignTokens.Radius.badge)
                    .strokeBorder(DesignTokens.Colors.studioBorder, lineWidth: 1)
            )
    }
}
