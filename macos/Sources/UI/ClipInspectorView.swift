import SwiftUI

/// Read-Only Clip Inspector sidebar presented via macOS 14+ `.inspector(isPresented:)`.
struct ClipInspectorView: View {
    let vm: SyncWorkspaceViewModel

    var body: some View {
        Group {
            if let clip = vm.selectedClip {
                let isOffline = vm.offlineClipIds.contains(clip.id)
                let tint = DesignTokens.Colors.statusColor(for: clip, isOffline: isOffline)

                ScrollView {
                    VStack(alignment: .leading, spacing: DesignTokens.Space.md) {
                        Text(clip.name)
                            .font(DesignTokens.Typography.sheetTitle)
                            .lineLimit(2)

                        if let note = clip.syncNote, !note.isEmpty {
                            Text(note)
                                .font(DesignTokens.Typography.caption.weight(.medium))
                                .padding(.horizontal, DesignTokens.Space.sm)
                                .padding(.vertical, 6)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(tint.opacity(0.16), in: RoundedRectangle(cornerRadius: DesignTokens.Radius.card))
                                .foregroundStyle(tint)
                        }

                        if clip.media.isVfr {
                            Label("Variable Frame Rate (VFR) detected", systemImage: "exclamationmark.triangle.fill")
                                .font(DesignTokens.Typography.caption.weight(.medium))
                                .foregroundStyle(DesignTokens.Colors.warningOrange)
                        }

                        if isOffline {
                            Label("Media Offline — file not found on disk", systemImage: "externaldrive.badge.xmark")
                                .font(DesignTokens.Typography.caption.weight(.medium))
                                .foregroundStyle(DesignTokens.Colors.errorRed)
                        }

                        Divider()

                        VStack(alignment: .leading, spacing: DesignTokens.Space.sm) {
                            metadataRow(
                                "Timeline Offset",
                                FrameRateFormatting.formatTimecode(
                                    seconds: clip.timelineOffsetSeconds,
                                    fps: vm.snapshot.timelineFps
                                )
                            )
                            metadataRow(
                                "Active Duration",
                                FrameRateFormatting.formatShortDuration(clip.activeDurationSeconds)
                            )
                            if clip.sourceInSeconds > 0.001 {
                                metadataRow("Source Trim In", String(format: "%.2fs", clip.sourceInSeconds))
                            }
                            if let fps = clip.media.frameRate {
                                metadataRow("Clip FPS", "\(FrameRateFormatting.label(for: fps)) fps")
                            }
                            if let tc = clip.media.startTimecodeSeconds {
                                metadataRow(
                                    "Source Start TC",
                                    FrameRateFormatting.formatTimecode(
                                        seconds: tc,
                                        fps: clip.media.frameRate ?? vm.snapshot.timelineFps
                                    )
                                )
                            }
                            if let ltc = clip.media.audioLtcSeconds {
                                metadataRow(
                                    "Audio LTC",
                                    FrameRateFormatting.formatTimecode(
                                        seconds: ltc,
                                        fps: vm.snapshot.timelineFps
                                    )
                                )
                            }
                            metadataRow("Audio", "\(clip.media.sampleRate) Hz • \(clip.media.channels) ch")
                            if let dw = clip.driftWarning {
                                metadataRow(
                                    "Clock Drift",
                                    String(format: "%+.1f ppm (~%.2f frames)", dw.ppm, dw.estimatedSlipFrames)
                                )
                            }
                            if let islId = clip.islandId {
                                metadataRow("Sync Group", "Group \(islId + 1)")
                            }
                        }

                        Divider()

                        Text(clip.media.path)
                            .font(DesignTokens.Typography.monoCode)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)

                        Button {
                            vm.revealClipInFinder(clip)
                        } label: {
                            Label("Reveal in Finder", systemImage: "folder")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .accessibilityLabel("Reveal \(clip.name) in Finder")
                    }
                    .padding(DesignTokens.Space.md)
                }
            } else {
                ContentUnavailableView(
                    "No Clip Selected",
                    systemImage: "hand.tap",
                    description: Text("Click any clip on the timeline to inspect sync diagnostics and metadata.")
                )
            }
        }
    }

    private func metadataRow(_ label: String, _ value: String) -> some View {
        LabeledContent(label) {
            Text(value)
                .font(DesignTokens.Typography.monoMetric.weight(.medium))
                .lineLimit(1)
        }
        .font(DesignTokens.Typography.caption)
    }
}
