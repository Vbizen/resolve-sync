import SwiftUI

/// Read-Only Clip Inspector sidebar presented via macOS 14+ `.inspector(isPresented:)`.
///
/// Features a live mini waveform preview drawn from the clip's cached mipmaps,
/// color-coded Sync Group pill, semantic sync status card, and technical metadata.
struct ClipInspectorView: View {
    let vm: SyncWorkspaceViewModel
    @State private var showTiming = true
    @State private var showAudio = true
    @State private var showDiagnostics = false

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

                        // Sync Status Summary Card + Anchor Lock Toggle
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text("Sync Status")
                                    .font(DesignTokens.Typography.caption)
                                    .foregroundStyle(DesignTokens.Colors.studioSubtleText)
                                Spacer()
                                Text(syncStatusTitle(for: clip, isOffline: isOffline))
                                    .font(DesignTokens.Typography.caption.weight(.semibold))
                                    .foregroundStyle(statusTint)
                            }

                            if let note = clip.syncNote, !note.isEmpty {
                                Text(note)
                                    .font(DesignTokens.Typography.caption)
                                    .foregroundStyle(DesignTokens.Colors.studioSubtleText)
                                    .fixedSize(horizontal: false, vertical: true)
                            }

                            HStack {
                                Button {
                                    vm.toggleClipLock(clipId: clip.id)
                                } label: {
                                    Label(
                                        clip.locked ? "Locked as Sync Anchor" : "Lock as Sync Anchor",
                                        systemImage: clip.locked ? "lock.fill" : "lock.open"
                                    )
                                    .font(DesignTokens.Typography.caption.weight(.medium))
                                    .foregroundStyle(clip.locked ? .white : DesignTokens.Colors.studioSubtleText)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                                    .background(
                                        clip.locked
                                            ? DesignTokens.Colors.lockedViolet.opacity(0.35)
                                            : DesignTokens.Colors.studioElevatedSurface,
                                        in: RoundedRectangle(cornerRadius: DesignTokens.Radius.badge)
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: DesignTokens.Radius.badge)
                                            .strokeBorder(
                                                clip.locked ? DesignTokens.Colors.lockedViolet : DesignTokens.Colors.studioBorder,
                                                lineWidth: 1
                                            )
                                    )
                                }
                                .buttonStyle(.plain)
                                .disabled(vm.progress.isSyncing)
                                .help("Locked clips keep their exact timeline position when re-syncing")
                                Spacer()
                            }
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(DesignTokens.Colors.studioElevatedSurface, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.card))
                        .overlay(
                            RoundedRectangle(cornerRadius: DesignTokens.Radius.card)
                                .strokeBorder(statusTint.opacity(0.55), lineWidth: 1)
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

                        if clip.needsReview, let reason = clip.reviewReason, !reason.isEmpty {
                            Label("Needs review: \(reason)", systemImage: "exclamationmark.circle.fill")
                                .font(DesignTokens.Typography.caption.weight(.medium))
                                .foregroundStyle(DesignTokens.Colors.warningOrange)
                        }

                        Divider()

                        // 1. Synchronization & Group Summary (visible by default)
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
                                "Timeline Pos",
                                FrameRateFormatting.formatTimecode(
                                    seconds: clip.timelineOffsetSeconds,
                                    fps: vm.snapshot.timelineFps,
                                    dropFrame: vm.snapshot.dropFrame ?? false
                                )
                            )
                            metadataRow(
                                "Duration",
                                FrameRateFormatting.formatShortDuration(clip.activeDurationSeconds)
                            )
                            if clip.sourceInSeconds > 0.001 {
                                metadataRow("Source Trim In", String(format: "%.3fs", clip.sourceInSeconds))
                            }
                        }

                        Divider()

                        // 2. Timing & Frame Rates
                        DisclosureGroup("Timing & Frame Rates", isExpanded: $showTiming) {
                            VStack(alignment: .leading, spacing: DesignTokens.Space.sm) {
                                if let srcFps = clip.media.frameRate {
                                    metadataRow("Source FPS", "\(FrameRateFormatting.label(for: srcFps)) fps")
                                }
                                metadataRow("Timeline FPS", "\(FrameRateFormatting.label(for: vm.snapshot.timelineFps)) fps")
                                if let speed = clip.playbackSpeedPercent {
                                    metadataRow("Playback Speed", String(format: "%.2f%%", speed))
                                }
                                if clip.retimingKind != .normal {
                                    metadataRow("Timing Mode", retimingLabel(clip.retimingKind))
                                }
                                if let tc = clip.media.startTimecodeSeconds {
                                    metadataRow(
                                        "Source Start TC",
                                        FrameRateFormatting.formatTimecode(
                                            seconds: tc,
                                            fps: clip.media.frameRate ?? vm.snapshot.timelineFps,
                                            dropFrame: false
                                        )
                                    )
                                }
                            }
                            .padding(.top, 4)
                        }
                        .font(DesignTokens.Typography.caption.weight(.semibold))

                        // 3. Audio Channels
                        DisclosureGroup("Audio Channels", isExpanded: $showAudio) {
                            VStack(alignment: .leading, spacing: DesignTokens.Space.sm) {
                                metadataRow("Sample Rate", "\(clip.media.sampleRate) Hz")
                                metadataRow("Channels", "\(clip.media.channels) ch")
                                if let ltc = clip.media.audioLtcSeconds {
                                    metadataRow(
                                        "Audio LTC",
                                        FrameRateFormatting.formatTimecode(
                                            seconds: ltc,
                                            fps: vm.snapshot.timelineFps,
                                            dropFrame: vm.snapshot.dropFrame ?? false
                                        )
                                    )
                                }
                            }
                            .padding(.top, 4)
                        }
                        .font(DesignTokens.Typography.caption.weight(.semibold))

                        // 4. Diagnostics (collapsed by default)
                        DisclosureGroup("Diagnostics", isExpanded: $showDiagnostics) {
                            VStack(alignment: .leading, spacing: DesignTokens.Space.sm) {
                                if let dw = clip.driftWarning {
                                    metadataRow(
                                        "Clock Drift",
                                        String(format: "%+.1f ppm (~%.2f fr)", dw.ppm, dw.estimatedSlipFrames)
                                    )
                                }
                                if let origOff = clip.originalTimelineOffsetSeconds {
                                    metadataRow("Imported Pos", String(format: "%.3fs", origOff))
                                }
                                metadataRow("Compound Clips", "0")
                            }
                            .padding(.top, 4)
                        }
                        .font(DesignTokens.Typography.caption.weight(.semibold))

                        Divider()

                        // 5. Original Media Location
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
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(DesignTokens.Colors.studioPanelSurface)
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

    private func retimingLabel(_ kind: FfiRetimingKind) -> String {
        switch kind {
        case .normal: return "Normal"
        case .mixedRateNormalSpeed: return "Mixed FPS (100%)"
        case .rateConformed: return "Rate Conformed"
        case .interpreted: return "Interpreted"
        case .constantSpeed: return "Constant Speed"
        case .variableSpeedRamp: return "Speed Ramp"
        case .reverse: return "Reverse"
        case .freezeFrame: return "Freeze Frame"
        case .variableFrameRate: return "Variable FPS"
        case .highSpeedNoAudio: return "High Speed (No Audio)"
        case .unknown: return "Unknown"
        }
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
