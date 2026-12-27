import SwiftUI

/// Read-Only Clip Inspector sidebar presented via macOS 14+ `.inspector(isPresented:)`.
///
/// Features a live mini waveform preview drawn from the clip's cached mipmaps,
/// color-coded Sync Group pill, semantic sync status card, and technical metadata.
struct ClipInspectorView: View {
    let vm: SyncWorkspaceViewModel

    var body: some View {
        Group {
            if let clip = vm.selectedClip {
                let isOffline = vm.offlineClipIds.contains(clip.id)
                let statusTint = DesignTokens.Colors.statusColor(for: clip, isOffline: isOffline)
                let kind = vm.trackKind(for: clip)
                let waveColor = inspectorWaveColor(for: clip, kind: kind)

                ScrollView {
                    VStack(alignment: .leading, spacing: DesignTokens.Space.md) {
                        // Clip Title
                        Text(clip.name)
                            .font(DesignTokens.Typography.sheetTitle)
                            .lineLimit(2)
                            .textSelection(.enabled)

                        // Live Mini Waveform Preview Card (from cached mipmaps)
                        ClipWaveformPreviewCard(
                            clip: clip,
                            mipmaps: vm.mipmaps[clip.id],
                            accentColor: waveColor
                        )

                        // Sync Status Summary Card
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text("Sync Status")
                                    .font(DesignTokens.Typography.caption)
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Text(syncStatusTitle(for: clip, isOffline: isOffline))
                                    .font(DesignTokens.Typography.caption.weight(.semibold))
                                    .foregroundStyle(statusTint)
                            }

                            if let note = clip.syncNote, !note.isEmpty {
                                Text(note)
                                    .font(DesignTokens.Typography.caption)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(statusTint.opacity(0.12), in: RoundedRectangle(cornerRadius: DesignTokens.Radius.card))
                        .overlay(
                            RoundedRectangle(cornerRadius: DesignTokens.Radius.card)
                                .strokeBorder(statusTint.opacity(0.32), lineWidth: 1)
                        )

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

                        // Structured Technical Metadata
                        VStack(alignment: .leading, spacing: DesignTokens.Space.sm) {
                            if let islId = clip.islandId {
                                let grpTint = DesignTokens.Colors.islandSwiftUIColor(islandId: islId)
                                LabeledContent("Sync Group") {
                                    Text("Group \(islId + 1)")
                                        .font(DesignTokens.Typography.caption.weight(.semibold))
                                        .foregroundStyle(grpTint)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 2)
                                        .background(grpTint.opacity(0.16), in: Capsule())
                                        .overlay(
                                            Capsule()
                                                .strokeBorder(grpTint.opacity(0.40), lineWidth: 1)
                                        )
                                }
                                .font(DesignTokens.Typography.caption)
                            }

                            metadataRow(
                                "Offset",
                                FrameRateFormatting.formatTimecode(
                                    seconds: clip.timelineOffsetSeconds,
                                    fps: vm.snapshot.timelineFps
                                )
                            )
                            metadataRow(
                                "Duration",
                                FrameRateFormatting.formatShortDuration(clip.activeDurationSeconds)
                            )
                            if clip.sourceInSeconds > 0.001 {
                                metadataRow("Source Trim In", String(format: "%.2fs", clip.sourceInSeconds))
                            }
                            metadataRow("Compound Clips", "0 Compound Clips")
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
                                    String(format: "%+.1f ppm (~%.2f fr)", dw.ppm, dw.estimatedSlipFrames)
                                )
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
                        .controlSize(.regular)
                        .accessibilityLabel("Reveal \(clip.name) in Finder")
                    }
                    .padding(DesignTokens.Space.md)
                }
            } else {
                ContentUnavailableView(
                    "No Clip Selected",
                    systemImage: "hand.tap",
                    description: Text("Click any clip on the timeline to inspect sync diagnostics, waveform, and metadata.")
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

    private func syncStatusTitle(for clip: FfiClip, isOffline: Bool) -> String {
        if isOffline { return "Offline" }
        if let dw = clip.driftWarning {
            return String(format: "Drift %+.1f ppm", dw.ppm)
        }
        switch clip.status {
        case .synced(let conf, _):
            switch conf {
            case .high: return "Locked Cleanly"
            case .medium: return "Synced (Medium)"
            case .low: return "4-Band Rescue"
            }
        case .locked:
            return "Anchor / Locked"
        case .unmatched:
            return "Unmatched"
        case .pending:
            return "Pending Sync"
        }
    }

    private func inspectorWaveColor(for clip: FfiClip, kind: FfiTrackKind) -> Color {
        let rgb = DesignTokens.Colors.clipBodyRGB(for: clip, kind: kind)
        return Color(
            red: min(1.0, rgb.r * 0.55 + 0.45),
            green: min(1.0, rgb.g * 0.55 + 0.45),
            blue: min(1.0, rgb.b * 0.55 + 0.45)
        )
    }
}

/// Compact live waveform preview card rendered from the selected clip's cached `FfiWaveformMipmaps`.
private struct ClipWaveformPreviewCard: View {
    let clip: FfiClip
    let mipmaps: FfiWaveformMipmaps?
    let accentColor: Color

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: DesignTokens.Radius.card)
                .fill(DesignTokens.Colors.timelineCanvasSwiftUI)
                .overlay(
                    RoundedRectangle(cornerRadius: DesignTokens.Radius.card)
                        .strokeBorder(Color.white.opacity(0.09), lineWidth: 1)
                )

            if let mm = mipmaps, let level = mm.levels.last, !level.mins.isEmpty, !level.maxs.isEmpty {
                Canvas { context, size in
                    let count = min(level.mins.count, level.maxs.count)
                    guard count > 0, size.width > 4, size.height > 4 else { return }

                    let midY = size.height * 0.5
                    let halfH = size.height * 0.42
                    let bucketSec = Double(level.samplesPerBucket) / Double(max(mm.sampleRate, 1))
                    let startIdx = max(0, min(count - 1, Int(clip.sourceInSeconds / max(bucketSec, 1e-6))))
                    let activeBuckets = max(1, Int(clip.activeDurationSeconds / max(bucketSec, 1e-6)))
                    let endIdx = min(count, startIdx + activeBuckets)
                    let span = max(1, endIdx - startIdx)

                    // Subtle center baseline
                    var baseline = Path()
                    baseline.move(to: CGPoint(x: 6, y: midY))
                    baseline.addLine(to: CGPoint(x: size.width - 6, y: midY))
                    context.stroke(baseline, with: .color(.white.opacity(0.08)), lineWidth: 0.75)

                    let usableW = size.width - 12
                    let barCount = max(24, min(140, Int(usableW / 2.0)))
                    var path = Path()
                    for i in 0..<barCount {
                        let frac0 = Double(i) / Double(barCount)
                        let frac1 = Double(i + 1) / Double(barCount)
                        let b0 = startIdx + Int(frac0 * Double(span))
                        let b1 = max(b0 + 1, min(endIdx, startIdx + Int(frac1 * Double(span))))

                        var lo: Float = 0
                        var hi: Float = 0
                        for b in b0..<b1 {
                            lo = min(lo, level.mins[b])
                            hi = max(hi, level.maxs[b])
                        }
                        let x = 6 + CGFloat(i) * (usableW / CGFloat(barCount)) + 0.5
                        let yTop = midY - CGFloat(max(0.03, hi)) * halfH
                        let yBot = midY - CGFloat(min(-0.03, lo)) * halfH
                        path.move(to: CGPoint(x: x, y: yTop))
                        path.addLine(to: CGPoint(x: x, y: yBot))
                    }
                    context.stroke(path, with: .color(accentColor.opacity(0.88)), lineWidth: 1.35)
                }
            } else {
                HStack(spacing: 6) {
                    Image(systemName: "waveform")
                        .foregroundStyle(.secondary)
                    Text("Waveform renders after Synchronize")
                        .font(DesignTokens.Typography.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .frame(height: 68)
        .accessibilityHidden(true)
    }
}
