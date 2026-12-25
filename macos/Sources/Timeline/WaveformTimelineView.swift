import AppKit
import MetalKit
import SwiftUI

/// High-FPS multi-track mipmapped waveform timeline canvas powered by `MetalWaveformRenderer`.
///
/// Uses a viewport-sized transparent `MTKView` GPU overlay (never exceeding Metal's texture size
/// cap even on 12-hour wedding timelines) with automatic `CGContext` fallback if no Metal device
/// is available. Supports trackpad pinch-to-zoom, Option+Scroll mouse zoom, Sync Island ruler
/// bands, confidence colors, drift warning badges, playhead scrubbing, and Undo-coalesced dragging.
public struct WaveformTimelineView: NSViewRepresentable {
    public let snapshot: FfiProjectSnapshot
    public let mipmaps: [UInt32: FfiWaveformMipmaps]
    public let playheadSeconds: Double
    public let pixelsPerSecond: CGFloat
    public let selectedClipId: UInt32?
    public let scrollToRequest: (id: UUID, seconds: Double)?
    public let onScrub: (Double) -> Void
    public let onSelectClip: (UInt32?) -> Void
    public let onDragClip: (UInt32, Double) -> Void
    public let onCommitClipDrag: (UInt32, Double, Double) -> Void
    public let onZoomChange: (CGFloat) -> Void

    public init(
        snapshot: FfiProjectSnapshot,
        mipmaps: [UInt32: FfiWaveformMipmaps],
        playheadSeconds: Double,
        pixelsPerSecond: CGFloat,
        selectedClipId: UInt32?,
        scrollToRequest: (id: UUID, seconds: Double)? = nil,
        onScrub: @escaping (Double) -> Void,
        onSelectClip: @escaping (UInt32?) -> Void,
        onDragClip: @escaping (UInt32, Double) -> Void,
        onCommitClipDrag: @escaping (UInt32, Double, Double) -> Void = { _, _, _ in },
        onZoomChange: @escaping (CGFloat) -> Void = { _ in }
    ) {
        self.snapshot = snapshot
        self.mipmaps = mipmaps
        self.playheadSeconds = playheadSeconds
        self.pixelsPerSecond = pixelsPerSecond
        self.selectedClipId = selectedClipId
        self.scrollToRequest = scrollToRequest
        self.onScrub = onScrub
        self.onSelectClip = onSelectClip
        self.onDragClip = onDragClip
        self.onCommitClipDrag = onCommitClipDrag
        self.onZoomChange = onZoomChange
    }

    public func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasHorizontalScroller = true
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = true
        scroll.backgroundColor = NSColor(calibratedWhite: 0.11, alpha: 1.0)
        scroll.contentView.postsBoundsChangedNotifications = true

        let canvas = TimelineCanvasNSView()
        scroll.documentView = canvas
        canvas.attachScrollObserver(scrollView: scroll)
        updateCanvas(canvas, in: scroll)
        return scroll
    }

    public func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let canvas = scrollView.documentView as? TimelineCanvasNSView else { return }
        updateCanvas(canvas, in: scrollView)
    }

    private func updateCanvas(_ canvas: TimelineCanvasNSView, in scrollView: NSScrollView) {
        canvas.snapshot = snapshot
        canvas.mipmaps = mipmaps
        canvas.playheadSeconds = playheadSeconds
        canvas.pixelsPerSecond = pixelsPerSecond
        canvas.selectedClipId = selectedClipId
        canvas.onScrub = onScrub
        canvas.onSelectClip = onSelectClip
        canvas.onDragClip = onDragClip
        canvas.onCommitClipDrag = onCommitClipDrag
        canvas.onZoomChange = onZoomChange
        canvas.resizeToFitTimeline()

        if let req = scrollToRequest, req.id != canvas.lastScrollRequestId {
            canvas.lastScrollRequestId = req.id
            let targetX = max(0, canvas.leftPadding + CGFloat(req.seconds) * pixelsPerSecond - 120)
            scrollView.contentView.scroll(to: NSPoint(x: targetX, y: scrollView.contentView.bounds.minY))
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }

        canvas.syncMetalOverlay()
        canvas.needsDisplay = true
    }
}

/// Non-interactive transparent MTKView layered inside `TimelineCanvasNSView` to render
/// GPU-instanced mipmapped waveforms at 120 fps without intercepting mouse events.
private final class PassThroughMTKView: MTKView {
    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }
}

final class TimelineCanvasNSView: NSView, MTKViewDelegate {
    var snapshot: FfiProjectSnapshot = FfiProjectSnapshot(
        name: "",
        timelineFps: .fps23976,
        tracks: [],
        clips: [],
        islands: []
    )
    var mipmaps: [UInt32: FfiWaveformMipmaps] = [:]
    var playheadSeconds: Double = 0
    var pixelsPerSecond: CGFloat = 12.0
    var selectedClipId: UInt32?
    var lastScrollRequestId: UUID?
    var onScrub: ((Double) -> Void)?
    var onSelectClip: ((UInt32?) -> Void)?
    var onDragClip: ((UInt32, Double) -> Void)?
    var onCommitClipDrag: ((UInt32, Double, Double) -> Void)?
    var onZoomChange: ((CGFloat) -> Void)?

    let rulerHeight: CGFloat = 34
    let trackHeight: CGFloat = 68
    let trackSpacing: CGFloat = 6
    let leftPadding: CGFloat = 12

    private var draggingClipId: UInt32?
    private var dragStartX: CGFloat = 0
    private var dragOriginalOffset: Double = 0
    private var dragCurrentOffset: Double = 0

    private let metalRenderer: MetalWaveformRenderer?
    private var metalView: PassThroughMTKView?
    private weak var observedScrollView: NSScrollView?
    nonisolated(unsafe) private var boundsObserver: NSObjectProtocol?

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        self.metalRenderer = MetalWaveformRenderer()
        super.init(frame: frameRect)
        wantsLayer = true
        if let renderer = metalRenderer {
            let mtk = PassThroughMTKView(frame: .zero, device: renderer.device)
            mtk.delegate = self
            mtk.isPaused = true
            mtk.enableSetNeedsDisplay = true
            mtk.framebufferOnly = true
            mtk.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
            mtk.wantsLayer = true
            mtk.layer?.isOpaque = false
            mtk.layer?.backgroundColor = NSColor.clear.cgColor
            addSubview(mtk)
            self.metalView = mtk
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        if let obs = boundsObserver {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    func attachScrollObserver(scrollView: NSScrollView) {
        self.observedScrollView = scrollView
        if let obs = boundsObserver {
            NotificationCenter.default.removeObserver(obs)
        }
        boundsObserver = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification,
            object: scrollView.contentView,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.syncMetalOverlay()
            }
        }
    }

    func syncMetalOverlay() {
        guard let mtk = metalView else { return }
        let vis = visibleRect
        guard vis.width > 1 && vis.height > 1 else {
            mtk.isHidden = true
            return
        }
        mtk.isHidden = false
        if mtk.frame != vis {
            mtk.frame = vis
        }
        mtk.needsDisplay = true
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        guard let renderer = metalRenderer else { return }
        let vis = visibleRect
        guard vis.width > 1 && vis.height > 1 else { return }
        let bars = MetalWaveformRenderer.buildVisibleBars(
            snapshot: snapshot,
            mipmaps: mipmaps,
            pixelsPerSecond: Double(pixelsPerSecond),
            leftPadding: Double(leftPadding),
            rulerHeight: Double(rulerHeight),
            trackHeight: Double(trackHeight),
            trackSpacing: Double(trackSpacing),
            visibleMinX: Double(vis.minX),
            visibleMaxX: Double(vis.maxX),
            visibleMinY: Double(vis.minY)
        )
        renderer.render(into: view, bars: bars, viewportSize: vis.size)
    }

    func resizeToFitTimeline() {
        let maxEnd = snapshot.clips
            .map { $0.timelineOffsetSeconds + $0.media.durationSeconds }
            .max() ?? 60.0
        let width = max(900, leftPadding + CGFloat(maxEnd + 30.0) * pixelsPerSecond)
        let height = max(320, rulerHeight + CGFloat(snapshot.tracks.count) * (trackHeight + trackSpacing) + 32)
        if frame.size.width != width || frame.size.height != height {
            setFrameSize(NSSize(width: width, height: height))
        }
    }

    override func magnify(with event: NSEvent) {
        let factor = max(0.5, min(2.0, 1.0 + event.magnification))
        let nextZoom = max(0.5, min(240.0, pixelsPerSecond * factor))
        onZoomChange?(nextZoom)
    }

    override func scrollWheel(with event: NSEvent) {
        if event.modifierFlags.contains(.option) {
            let delta = event.scrollingDeltaY
            let factor = max(0.75, min(1.35, 1.0 + delta * 0.015))
            let nextZoom = max(0.5, min(240.0, pixelsPerSecond * factor))
            onZoomChange?(nextZoom)
        } else {
            super.scrollWheel(with: event)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }

        ctx.setFillColor(NSColor(calibratedWhite: 0.11, alpha: 1.0).cgColor)
        ctx.fill(dirtyRect)

        drawRulerAndIslands(ctx: ctx, dirtyRect: dirtyRect)

        for (idx, track) in snapshot.tracks.enumerated() {
            let y = yForTrackIndex(idx)
            let laneRect = CGRect(x: dirtyRect.minX, y: y, width: dirtyRect.width, height: trackHeight)
            if laneRect.intersects(dirtyRect) {
                let bg = track.kind == .camera
                    ? NSColor(calibratedWhite: 0.145, alpha: 1.0)
                    : NSColor(calibratedRed: 0.12, green: 0.15, blue: 0.17, alpha: 1.0)
                ctx.setFillColor(bg.cgColor)
                ctx.fill(laneRect)
            }
        }

        let trackRow: [UInt32: Int] = Dictionary(
            uniqueKeysWithValues: snapshot.tracks.enumerated().map { ($1.id, $0) }
        )

        let useCpuWaveformFallback = (metalRenderer == nil)
        for clip in snapshot.clips {
            guard let row = trackRow[clip.trackId] else { continue }
            let rect = rectForClip(clip, row: row)
            guard rect.intersects(dirtyRect) else { continue }
            drawClip(
                ctx: ctx,
                clip: clip,
                rect: rect,
                dirtyRect: dirtyRect,
                drawCpuWaveform: useCpuWaveformFallback
            )
        }

        // Playhead line
        let px = leftPadding + CGFloat(playheadSeconds) * pixelsPerSecond
        if px >= dirtyRect.minX - 2 && px <= dirtyRect.maxX + 2 {
            ctx.setStrokeColor(NSColor.systemRed.cgColor)
            ctx.setLineWidth(1.5)
            ctx.move(to: CGPoint(x: px, y: 0))
            ctx.addLine(to: CGPoint(x: px, y: bounds.height))
            ctx.strokePath()
        }
    }

    private func drawRulerAndIslands(ctx: CGContext, dirtyRect: NSRect) {
        let rulerRect = CGRect(x: dirtyRect.minX, y: 0, width: dirtyRect.width, height: rulerHeight)
        ctx.setFillColor(NSColor(calibratedWhite: 0.16, alpha: 1.0).cgColor)
        ctx.fill(rulerRect)

        let islandAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 9.5, weight: .semibold),
            .foregroundColor: NSColor.systemTeal,
        ]
        for island in snapshot.islands {
            let x = leftPadding + CGFloat(island.startSeconds) * pixelsPerSecond
            let w = max(24, CGFloat(island.durationSeconds) * pixelsPerSecond)
            let band = CGRect(x: x, y: rulerHeight - 13, width: w, height: 12)
            if band.intersects(dirtyRect) {
                ctx.setFillColor(NSColor.systemTeal.withAlphaComponent(0.18).cgColor)
                ctx.fill(band)
                (island.name as NSString).draw(
                    in: CGRect(x: x + 4, y: rulerHeight - 13, width: max(0, w - 8), height: 12),
                    withAttributes: islandAttrs
                )
            }
        }

        let targetSec = 90.0 / Double(max(pixelsPerSecond, 0.05))
        let intervals: [Double] = [0.1, 0.5, 1, 2, 5, 10, 15, 30, 60, 120, 300, 600, 1800, 3600]
        let step = intervals.first(where: { $0 >= targetSec }) ?? 3600.0

        let startSec = max(0.0, floor(Double(dirtyRect.minX - leftPadding) / Double(pixelsPerSecond) / step) * step)
        let endSec = Double(dirtyRect.maxX - leftPadding) / Double(pixelsPerSecond) + step

        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .medium),
            .foregroundColor: NSColor(calibratedWhite: 0.72, alpha: 1.0),
        ]

        ctx.setStrokeColor(NSColor(calibratedWhite: 0.35, alpha: 1.0).cgColor)
        ctx.setLineWidth(1.0)

        var t = startSec
        while t <= endSec {
            let x = leftPadding + CGFloat(t) * pixelsPerSecond
            ctx.move(to: CGPoint(x: x, y: 12))
            ctx.addLine(to: CGPoint(x: x, y: 20))
            ctx.strokePath()

            let label = formatTime(t) as NSString
            label.draw(at: CGPoint(x: x + 4, y: 3), withAttributes: attrs)
            t += step
        }
    }

    private func drawClip(
        ctx: CGContext,
        clip: FfiClip,
        rect: CGRect,
        dirtyRect: NSRect,
        drawCpuWaveform: Bool
    ) {
        let accent = accentColor(for: clip)
        let fillColor = accent.withAlphaComponent(clip.id == selectedClipId ? 0.34 : 0.20)

        let path = CGPath(roundedRect: rect, cornerWidth: 4, cornerHeight: 4, transform: nil)
        ctx.addPath(path)
        ctx.setFillColor(fillColor.cgColor)
        ctx.fillPath()

        ctx.addPath(path)
        ctx.setStrokeColor(accent.cgColor)
        ctx.setLineWidth(clip.id == selectedClipId ? 2.0 : 1.0)
        ctx.strokePath()

        if drawCpuWaveform, let mm = mipmaps[clip.id], !mm.levels.isEmpty {
            drawWaveformCpu(ctx: ctx, mipmaps: mm, clipRect: rect, dirtyRect: dirtyRect, color: accent)
        }

        let titleAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 10.5, weight: .semibold),
            .foregroundColor: NSColor.white,
        ]
        var label = clip.name
        if clip.locked {
            label = "🔒 " + label
        }
        if let dw = clip.driftWarning {
            label += String(format: "  ⚠️ %+.1f ppm (~%.1ff)", dw.ppm, dw.estimatedSlipFrames)
        }
        let textRect = CGRect(x: rect.minX + 5, y: rect.minY + 3, width: max(0, rect.width - 10), height: 15)
        (label as NSString).draw(in: textRect, withAttributes: titleAttrs)
    }

    private func drawWaveformCpu(
        ctx: CGContext,
        mipmaps: FfiWaveformMipmaps,
        clipRect: CGRect,
        dirtyRect: NSRect,
        color: NSColor
    ) {
        let samplesPerPixel = Double(mipmaps.sampleRate) / Double(max(pixelsPerSecond, 0.05))
        let level = mipmaps.levels.last(where: { Double($0.samplesPerBucket) <= samplesPerPixel })
            ?? mipmaps.levels[0]

        let bucketCount = min(level.mins.count, level.maxs.count)
        guard bucketCount > 0 else { return }

        let waveTop = clipRect.minY + 18
        let waveHeight = max(8, clipRect.height - 22)
        let midY = waveTop + waveHeight * 0.5
        let halfH = waveHeight * 0.48

        let visMinX = max(clipRect.minX, dirtyRect.minX)
        let visMaxX = min(clipRect.maxX, dirtyRect.maxX)
        let bucketSec = Double(level.samplesPerBucket) / Double(mipmaps.sampleRate)

        ctx.setStrokeColor(color.withAlphaComponent(0.75).cgColor)
        ctx.setLineWidth(1.0)
        ctx.beginPath()

        var x = floor(visMinX)
        while x <= visMaxX {
            let localSec = Double(x - clipRect.minX) / Double(pixelsPerSecond)
            let bIdx = Int(localSec / bucketSec)
            if bIdx >= 0 && bIdx < bucketCount {
                let lo = CGFloat(level.mins[bIdx])
                let hi = CGFloat(level.maxs[bIdx])
                ctx.move(to: CGPoint(x: x + 0.5, y: midY - hi * halfH))
                ctx.addLine(to: CGPoint(x: x + 0.5, y: midY - lo * halfH))
            }
            x += 1.0
        }
        ctx.strokePath()
    }

    private func accentColor(for clip: FfiClip) -> NSColor {
        if clip.locked { return .systemPurple }
        if clip.driftWarning != nil { return .systemOrange }
        switch clip.status {
        case .synced(let confidence, _):
            switch confidence {
            case .high: return .systemGreen
            case .medium: return .systemBlue
            case .low: return .systemYellow
            }
        case .locked: return .systemPurple
        case .unmatched: return .systemRed
        case .pending: return .systemGray
        }
    }

    private func yForTrackIndex(_ idx: Int) -> CGFloat {
        rulerHeight + 6 + CGFloat(idx) * (trackHeight + trackSpacing)
    }

    private func rectForClip(_ clip: FfiClip, row: Int) -> CGRect {
        let x = leftPadding + CGFloat(clip.timelineOffsetSeconds) * pixelsPerSecond
        let w = max(6, CGFloat(clip.media.durationSeconds) * pixelsPerSecond)
        let y = yForTrackIndex(row) + 2
        return CGRect(x: x, y: y, width: w, height: trackHeight - 4)
    }

    override func mouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        if pt.y <= rulerHeight {
            let sec = max(0.0, Double(pt.x - leftPadding) / Double(pixelsPerSecond))
            onScrub?(sec)
            return
        }

        let trackRow: [UInt32: Int] = Dictionary(
            uniqueKeysWithValues: snapshot.tracks.enumerated().map { ($1.id, $0) }
        )

        for clip in snapshot.clips.reversed() {
            guard let row = trackRow[clip.trackId] else { continue }
            if rectForClip(clip, row: row).contains(pt) {
                onSelectClip?(clip.id)
                draggingClipId = clip.id
                dragStartX = pt.x
                dragOriginalOffset = clip.timelineOffsetSeconds
                dragCurrentOffset = clip.timelineOffsetSeconds
                return
            }
        }

        onSelectClip?(nil)
        let sec = max(0.0, Double(pt.x - leftPadding) / Double(pixelsPerSecond))
        onScrub?(sec)
    }

    override func mouseDragged(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        if let clipId = draggingClipId {
            let deltaSec = Double(pt.x - dragStartX) / Double(pixelsPerSecond)
            let next = max(0.0, dragOriginalOffset + deltaSec)
            dragCurrentOffset = next
            onDragClip?(clipId, next)
        } else {
            let sec = max(0.0, Double(pt.x - leftPadding) / Double(pixelsPerSecond))
            onScrub?(sec)
        }
    }

    override func mouseUp(with event: NSEvent) {
        if let clipId = draggingClipId, abs(dragCurrentOffset - dragOriginalOffset) > 1e-6 {
            onCommitClipDrag?(clipId, dragOriginalOffset, dragCurrentOffset)
        }
        draggingClipId = nil
    }

    private func formatTime(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded()))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%02d:%02d", m, s)
    }
}
