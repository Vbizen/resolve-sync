import SwiftUI

/// Clickable Sync Log & Issues diagnostic popover backed by precomputed `vm.derived.issueClips`.
struct SyncLogPopoverView: View {
    @Bindable var vm: SyncWorkspaceViewModel
    @State private var showIssuesOnly = false

    private var displayedClips: [FfiClip] {
        showIssuesOnly ? vm.derived.issueClips : vm.snapshot.clips
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.sm) {
            HStack {
                Text("Sync Log & Diagnostics")
                    .font(DesignTokens.Typography.sheetTitle)
                Spacer()
                Toggle("Issues Only", isOn: $showIssuesOnly)
                    .toggleStyle(.checkbox)
                    .font(DesignTokens.Typography.caption)
            }

            Divider()

            if displayedClips.isEmpty {
                ContentUnavailableView(
                    showIssuesOnly ? "No Issues Detected" : "No Clips Loaded",
                    systemImage: showIssuesOnly ? "checkmark.circle" : "film",
                    description: Text(showIssuesOnly ? "All clips synchronized cleanly." : "Import a timeline to inspect sync diagnostics.")
                )
                .frame(maxWidth: .infinity, minHeight: 110)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: DesignTokens.Space.xs) {
                        ForEach(displayedClips, id: \.id) { clip in
                            let isOffline = vm.offlineClipIds.contains(clip.id)
                            let note = clip.syncNote ?? defaultNote(for: clip, isOffline: isOffline)
                            let dotColor = DesignTokens.Colors.statusColor(for: clip, isOffline: isOffline)

                            Button {
                                vm.jumpToClip(clip, openInspector: true)
                                vm.showSyncLogPopover = false
                            } label: {
                                HStack(spacing: DesignTokens.Space.sm) {
                                    Circle()
                                        .fill(dotColor)
                                        .frame(width: 7, height: 7)
                                        .accessibilityHidden(true)

                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(clip.name)
                                            .font(DesignTokens.Typography.control.weight(.medium))
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                                        Text(note)
                                            .font(DesignTokens.Typography.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }

                                    Spacer()

                                    if clip.media.isVfr {
                                        Text("VFR")
                                            .font(DesignTokens.Typography.badge)
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1)
                                            .background(DesignTokens.Colors.warningOrange.opacity(0.22), in: Capsule())
                                            .foregroundStyle(DesignTokens.Colors.warningOrange)
                                    }

                                    Image(systemName: "chevron.right")
                                        .font(.caption2)
                                        .foregroundStyle(.tertiary)
                                        .accessibilityHidden(true)
                                }
                                .padding(.horizontal, DesignTokens.Space.sm)
                                .padding(.vertical, 6)
                                .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: DesignTokens.Radius.card))
                            }
                            .buttonStyle(.plain)
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel("\(clip.name), \(note)")
                            .accessibilityHint("Jump to clip on timeline and open inspector")
                        }
                    }
                }
                .frame(maxHeight: 330)
            }
        }
        .padding(DesignTokens.Space.md)
        .frame(width: 400)
    }

    private func defaultNote(for clip: FfiClip, isOffline: Bool) -> String {
        if isOffline { return "Media offline" }
        switch clip.status {
        case .pending: return "Pending synchronization"
        case .synced: return "Synced"
        case .locked: return "Locked"
        case .unmatched: return "Unmatched"
        }
    }
}
