import AppKit
import MetalKit
import SwiftUI

public enum TimelineClipContextAction: Sendable {
    case toggleLock(UInt32)
    case nudge(UInt32, frames: Int)
    case jumpToStart(UInt32)
    case jumpToEnd(UInt32)
    case revealInFinder(UInt32)
    case showInfo(UInt32)
    case bakeDriftedWav(UInt32)
}

/// High-FPS DaVinci Resolve-style multi-track mipmapped waveform timeline canvas powered by `MetalWaveformRenderer`.
///
/// Features:
/// - True Resolve vertical stacking (`Vn..V1` above V/A divider, `A1..Am` below) with variable per-track heights
/// - Sticky timecode ruler with Sync Group bands and red Resolve playhead handle
/// - Resolve per-track clip colors + 3 pt top status stripe + dimmed disabled tracks
/// - Shift/Cmd multi-select, marquee drag selection, multi-clip frame-snapped drag, Undo-coalesced commits
/// - Native right-click context menus on clips and lanes, Follow Playhead auto-scroll, and vertical scroll sync
public struct WaveformTimelineView: NSViewRepresentable {
    public let snapshot: FfiProjectSnapshot
    public let rows: [TimelineTrackRow]
    public let dividerY: CGFloat?
    public let totalContentHeight: CGFloat
    public let mipmaps: [UInt32: FfiWaveformMipmaps]
    public let dimmedTrackIds: Set<UInt32>
    public let offlineClipIds: Set<UInt32>
    public let playheadSeconds: Double
    public let isPlaying: Bool
    public let followPlayhead: Bool
    public let snapToFrames: Bool
    public let frameDurationSeconds: Double
    public let pixelsPerSecond: CGFloat
    public let minPixelsPerSecond: CGFloat
    public let maxPixelsPerSecond: CGFloat
    public let selectedClipIds: Set<UInt32>
    public let scrollToRequest: (id: UUID, seconds: Double)?
    public let externalVerticalScrollY: CGFloat?

    public let onScrub: (Double) -> Void
    public let onSelectionChange: (Set<UInt32>, UInt32?) -> Void
    public let onDragClips: ([UInt32: Double]) -> Void
    public let onCommitClipsDrag: ([UInt32: (old: Double, new: Double)]) -> Void
    public let onZoomChange: (CGFloat) -> Void
    public let onVerticalScrollChange: (CGFloat) -> Void
    public let onViewportWidthChange: (CGFloat) -> Void
    public let onClipContextAction: (TimelineClipContextAction) -> Void
    public let onZoomToFit: () -> Void

    public init(
        snapshot: FfiProjectSnapshot,
        rows: [TimelineTrackRow],
        dividerY: CGFloat?,
        totalContentHeight: CGFloat,
        mipmaps: [UInt32: FfiWaveformMipmaps],
        dimmedTrackIds: Set<UInt32>,
        offlineClipIds: Set<UInt32>,
        playheadSeconds: Double,
        isPlaying: Bool,
        followPlayhead: Bool,
        snapToFrames: Bool,
        frameDurationSeconds: Double,
        pixelsPerSecond: CGFloat,
        minPixelsPerSecond: CGFloat = 0.002,
        maxPixelsPerSecond: CGFloat = 260.0,
        selectedClipIds: Set<UInt32>,
        scrollToRequest: (id: UUID, seconds: Double)? = nil,
        externalVerticalScrollY: CGFloat? = nil,
        onScrub: @escaping (Double) -> Void,
        onSelectionChange: @escaping (Set<UInt32>, UInt32?) -> Void,
        onDragClips: @escaping ([UInt32: Double]) -> Void,
        onCommitClipsDrag: @escaping ([UInt32: (old: Double, new: Double)]) -> Void,
        onZoomChange: @escaping (CGFloat) -> Void,
        onVerticalScrollChange: @escaping (CGFloat) -> Void = { _ in },
        onViewportWidthChange: @escaping (CGFloat) -> Void = { _ in },
        onClipContextAction: @escaping (TimelineClipContextAction) -> Void = { _ in },
        onZoomToFit: @escaping () -> Void = {}
    ) {
        self.snapshot = snapshot
        self.rows = rows
        self.dividerY = dividerY
        self.totalContentHeight = totalContentHeight
        self.mipmaps = mipmaps
        self.dimmedTrackIds = dimmedTrackIds
        self.offlineClipIds = offlineClipIds
        self.playheadSeconds = playheadSeconds
        self.isPlaying = isPlaying
        self.followPlayhead = followPlayhead
        self.snapToFrames = snapToFrames
        self.frameDurationSeconds = frameDurationSeconds
        self.pixelsPerSecond = pixelsPerSecond
        self.minPixelsPerSecond = minPixelsPerSecond
        self.maxPixelsPerSecond = maxPixelsPerSecond
        self.selectedClipIds = selectedClipIds
        self.scrollToRequest = scrollToRequest
        self.externalVerticalScrollY = externalVerticalScrollY
        self.onScrub = onScrub
        self.onSelectionChange = onSelectionChange
        self.onDragClips = onDragClips
        self.onCommitClipsDrag = onCommitClipsDrag
        self.onZoomChange = onZoomChange
        self.onVerticalScrollChange = onVerticalScrollChange
        self.onViewportWidthChange = onViewportWidthChange
        self.onClipContextAction = onClipContextAction
        self.onZoomToFit = onZoomToFit
    }

    public func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasHorizontalScroller = true
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = true
        scroll.backgroundColor = NSColor(calibratedWhite: 0.095, alpha: 1.0)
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
        let prevPps = canvas.lastAppliedPps
        let prevVisible = scrollView.contentView.bounds
        let ppsChanged = abs(pixelsPerSecond - prevPps) > 0.0001

        canvas.snapshot = snapshot
        canvas.rows = rows
        canvas.dividerY = dividerY
        canvas.totalContentHeight = totalContentHeight
        canvas.mipmaps = mipmaps
        canvas.dimmedTrackIds = dimmedTrackIds
        canvas.offlineClipIds = offlineClipIds
        canvas.playheadSeconds = playheadSeconds
        canvas.isPlaying = isPlaying
        canvas.followPlayhead = followPlayhead
        canvas.snapToFrames = snapToFrames
        canvas.frameDurationSeconds = frameDurationSeconds
        canvas.pixelsPerSecond = pixelsPerSecond
        canvas.minPixelsPerSecond = minPixelsPerSecond
        canvas.maxPixelsPerSecond = maxPixelsPerSecond
        canvas.selectedClipIds = selectedClipIds
        canvas.onScrub = onScrub
        canvas.onSelectionChange = onSelectionChange
        canvas.onDragClips = onDragClips
        canvas.onCommitClipsDrag = onCommitClipsDrag
        canvas.onZoomChange = onZoomChange
        canvas.onVerticalScrollChange = onVerticalScrollChange
        canvas.onViewportWidthChange = onViewportWidthChange
        canvas.onClipContextAction = onClipContextAction
        canvas.onZoomToFit = onZoomToFit

        canvas.resizeToFitTimeline(viewportSize: scrollView.contentView.bounds.size)

        let visWidth = scrollView.contentView.bounds.width
        if abs(visWidth - canvas.lastReportedViewportWidth) > 2.0 && visWidth > 50 {
            canvas.lastReportedViewportWidth = visWidth
            DispatchQueue.main.async {
                onViewportWidthChange(visWidth)
            }
        }

        let maxScrollX = max(0, canvas.frame.width - visWidth)
        let currentY = scrollView.contentView.bounds.minY

        if let req = scrollToRequest, req.id != canvas.lastScrollRequestId {
            canvas.lastScrollRequestId = req.id
            canvas.pendingZoomAnchor = nil
            let rawX: CGFloat = req.seconds <= 0.001
                ? 0.0
                : TimelineLayout.leftPadding + CGFloat(req.seconds) * pixelsPerSecond - min(120, visWidth * 0.25)
            let targetX = max(0, min(maxScrollX, rawX))
            scrollView.contentView.scroll(to: NSPoint(x: targetX, y: currentY))
            scrollView.reflectScrolledClipView(scrollView.contentView)
        } else if ppsChanged && prevPps > 0.0001 {
            // Keep the cursor (on pinch/Option-scroll) or playhead anchored in place while zooming!
            let anchorSec: Double
            let screenOffsetX: CGFloat
            if let anchor = canvas.pendingZoomAnchor {
                anchorSec = anchor.seconds
                screenOffsetX = anchor.screenOffsetX
                canvas.pendingZoomAnchor = nil
            } else {
                anchorSec = playheadSeconds
                let oldPlayheadX = TimelineLayout.leftPadding + CGFloat(playheadSeconds) * prevPps
                let prevOffset = oldPlayheadX - prevVisible.minX
                if prevOffset >= 0 && prevOffset <= prevVisible.width {
                    screenOffsetX = prevOffset
                } else {
                    screenOffsetX = visWidth * 0.35
                }
            }
            let newAnchorX = TimelineLayout.leftPadding + CGFloat(anchorSec) * pixelsPerSecond
            let targetX = max(0, min(maxScrollX, newAnchorX - screenOffsetX))
            scrollView.contentView.scroll(to: NSPoint(x: targetX, y: currentY))
            scrollView.reflectScrolledClipView(scrollView.contentView)
        } else if followPlayhead && isPlaying {
            let px = TimelineLayout.leftPadding + CGFloat(playheadSeconds) * pixelsPerSecond
            let vis = scrollView.contentView.bounds
            if px > vis.maxX - 48 || px < vis.minX + 12 {
                let targetX = max(0, min(maxScrollX, px - vis.width * 0.20))
                scrollView.contentView.scroll(to: NSPoint(x: targetX, y: vis.minY))
                scrollView.reflectScrolledClipView(scrollView.contentView)
            }
        } else if scrollView.contentView.bounds.minX > maxScrollX + 1.0 {
            scrollView.contentView.scroll(to: NSPoint(x: maxScrollX, y: currentY))
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }

        canvas.lastAppliedPps = pixelsPerSecond

        if let extY = externalVerticalScrollY {
            let curY = scrollView.contentView.bounds.minY
            let maxScrollY = max(0, canvas.frame.height - scrollView.contentView.bounds.height)
            let clampedY = max(0, min(maxScrollY, extY))
            if abs(clampedY - curY) > 1.5 {
                scrollView.contentView.scroll(to: NSPoint(x: scrollView.contentView.bounds.minX, y: clampedY))
                scrollView.reflectScrolledClipView(scrollView.contentView)
            }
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
    var rows: [TimelineTrackRow] = []
    var dividerY: CGFloat? = nil
    var totalContentHeight: CGFloat = 320
    var mipmaps: [UInt32: FfiWaveformMipmaps] = [:]
    var dimmedTrackIds: Set<UInt32> = []
    var offlineClipIds: Set<UInt32> = []
    var playheadSeconds: Double = 0
    var isPlaying: Bool = false
    var followPlayhead: Bool = true
    var snapToFrames: Bool = true
    var frameDurationSeconds: Double = 1001.0 / 24_000.0
    var pixelsPerSecond: CGFloat = 14.0
    var minPixelsPerSecond: CGFloat = 0.002
    var maxPixelsPerSecond: CGFloat = 260.0
    var lastAppliedPps: CGFloat = 14.0
    var pendingZoomAnchor: (seconds: Double, screenOffsetX: CGFloat)? = nil
    var selectedClipIds: Set<UInt32> = []
    var lastScrollRequestId: UUID?
    var lastReportedViewportWidth: CGFloat = 0

    var onScrub: ((Double) -> Void)?
    var onSelectionChange: ((Set<UInt32>, UInt32?) -> Void)?
    var onDragClips: (([UInt32: Double]) -> Void)?
    var onCommitClipsDrag: (([UInt32: (old: Double, new: Double)]) -> Void)?
    var onZoomChange: ((CGFloat) -> Void)?
    var onVerticalScrollChange: ((CGFloat) -> Void)?
    var onViewportWidthChange: ((CGFloat) -> Void)?
    var onClipContextAction: ((TimelineClipContextAction) -> Void)?
    var onZoomToFit: (() -> Void)?

    private var dragMode: DragMode = .none
    private var dragStartPoint: NSPoint = .zero
    private var dragInitialOffsets: [UInt32: Double] = [:]
    private var dragCurrentOffsets: [UInt32: Double] = [:]
    private var marqueeRect: CGRect? = nil

    private enum DragMode {
        case none
        case scrubbing
        case movingClips
        case pendingMarqueeOrScrub
        case marquee
    }

    private let metalRenderer: MetalWaveformRenderer?
    private var metalView: PassThroughMTKView?
    private weak var observedScrollView: NSScrollView?
    nonisolated(unsafe) private var boundsObserver: NSObjectProtocol?
    private var lastReportedScrollY: CGFloat = -1
    private var contextMenuClipId: UInt32? = nil
    private var contextMenuClickSeconds: Double = 0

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
                guard let self, let sv = self.observedScrollView else { return }
                let scrollY = sv.contentView.bounds.minY
                if abs(scrollY - self.lastReportedScrollY) > 0.5 {
                    self.lastReportedScrollY = scrollY
                    self.onVerticalScrollChange?(scrollY)
                }
                self.syncMetalOverlay()
                self.needsDisplay = true
            }
        }
    }

    func syncMetalOverlay() {
        guard let mtk = metalView else { return }
        let vis = visibleRect
        guard vis.width > 1 && vis.height > TimelineLayout.rulerHeight + 2 else {
            mtk.isHidden = true
            return
        }
        // Keep the Metal overlay below the sticky top ruler so waveforms never draw over the ruler!
        let waveFrame = CGRect(
            x: vis.minX,
            y: vis.minY + TimelineLayout.rulerHeight,
            width: vis.width,
            height: max(1, vis.height - TimelineLayout.rulerHeight)
        )
        mtk.isHidden = false
        if mtk.frame != waveFrame {
            mtk.frame = waveFrame
        }
        mtk.needsDisplay = true
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        guard let renderer = metalRenderer else { return }
        let vis = visibleRect
        guard vis.width > 1 && vis.height > TimelineLayout.rulerHeight + 2 else { return }
        let waveTopY = vis.minY + TimelineLayout.rulerHeight
        let bars = MetalWaveformRenderer.buildVisibleBars(
            snapshot: snapshot,
            rows: rows,
            mipmaps: mipmaps,
            dimmedTrackIds: dimmedTrackIds,
            pixelsPerSecond: Double(pixelsPerSecond),
            leftPadding: Double(TimelineLayout.leftPadding),
            visibleMinX: Double(vis.minX),
            visibleMaxX: Double(vis.maxX),
            visibleMinY: Double(waveTopY),
            visibleMaxY: Double(vis.maxY)
        )
        renderer.render(into: view, bars: bars, viewportSize: view.bounds.size)
    }

    func resizeToFitTimeline(viewportSize: NSSize) {
        let maxEnd = snapshot.clips
            .map { $0.timelineOffsetSeconds + $0.media.durationSeconds }
            .max() ?? 60.0
        let contentWidth = TimelineLayout.leftPadding + CGFloat(max(10.0, maxEnd)) * pixelsPerSecond + 44.0
        let width = max(viewportSize.width, contentWidth)
        let height = max(max(320, viewportSize.height), totalContentHeight)
        if abs(frame.size.width - width) > 0.5 || abs(frame.size.height - height) > 0.5 {
            setFrameSize(NSSize(width: width, height: height))
        }
    }

    private func recordCursorZoomAnchor(for event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        let vis = visibleRect
        let sec = max(0.0, Double(pt.x - TimelineLayout.leftPadding) / Double(max(pixelsPerSecond, 0.0001)))
        pendingZoomAnchor = (seconds: sec, screenOffsetX: pt.x - vis.minX)
    }

    override func magnify(with event: NSEvent) {
        recordCursorZoomAnchor(for: event)
        let factor = max(0.5, min(2.0, 1.0 + event.magnification))
        let nextZoom = max(minPixelsPerSecond, min(maxPixelsPerSecond, pixelsPerSecond * factor))
        onZoomChange?(nextZoom)
    }

    override func scrollWheel(with event: NSEvent) {
        if event.modifierFlags.contains(.option) || event.modifierFlags.contains(.command) {
            recordCursorZoomAnchor(for: event)
            let delta = event.scrollingDeltaY
            let factor = max(0.75, min(1.35, 1.0 + delta * 0.015))
            let nextZoom = max(minPixelsPerSecond, min(maxPixelsPerSecond, pixelsPerSecond * factor))
            onZoomChange?(nextZoom)
        } else {
            super.scrollWheel(with: event)
        }
    }

    // MARK: - Drawing

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let vis = visibleRect

        // Deep Resolve Edit-page dark canvas background
        ctx.setFillColor(NSColor(calibratedWhite: 0.095, alpha: 1.0).cgColor)
        ctx.fill(dirtyRect)

        // Track lanes
        for row in rows {
            let laneRect = CGRect(x: dirtyRect.minX, y: row.y, width: dirtyRect.width, height: row.height)
            guard laneRect.intersects(dirtyRect) else { continue }
            let isDimmed = dimmedTrackIds.contains(row.id)
            let baseBg: NSColor
            if row.track.kind == .camera {
                baseBg = NSColor(calibratedWhite: isDimmed ? 0.105 : 0.128, alpha: 1.0)
            } else {
                baseBg = NSColor(calibratedRed: 0.105, green: 0.128, blue: 0.138, alpha: isDimmed ? 0.72 : 1.0)
            }
            ctx.setFillColor(baseBg.cgColor)
            ctx.fill(laneRect)

            // Crisp hairline bottom border
            ctx.setStrokeColor(NSColor(calibratedWhite: 0.17, alpha: 0.85).cgColor)
            ctx.setLineWidth(1.0)
            ctx.move(to: CGPoint(x: dirtyRect.minX, y: row.y + row.height + 0.5))
            ctx.addLine(to: CGPoint(x: dirtyRect.maxX, y: row.y + row.height + 0.5))
            ctx.strokePath()
        }

        // DaVinci Resolve Video/Audio section divider
        if let divY = dividerY {
            let divBand = CGRect(x: dirtyRect.minX, y: divY - 3, width: dirtyRect.width, height: 6)
            ctx.setFillColor(NSColor(calibratedWhite: 0.06, alpha: 1.0).cgColor)
            ctx.fill(divBand)
            ctx.setStrokeColor(NSColor(calibratedWhite: 0.24, alpha: 1.0).cgColor)
            ctx.setLineWidth(1.0)
            ctx.move(to: CGPoint(x: dirtyRect.minX, y: divY))
            ctx.addLine(to: CGPoint(x: dirtyRect.maxX, y: divY))
            ctx.strokePath()
        }

        var rowByTrack: [UInt32: TimelineTrackRow] = [:]
        for r in rows { rowByTrack[r.id] = r }

        let useCpuWaveformFallback = (metalRenderer == nil)
        for clip in snapshot.clips {
            guard let row = rowByTrack[clip.trackId] else { continue }
            let rect = rectForClip(clip, row: row)
            guard rect.intersects(dirtyRect) else { continue }
            drawClip(
                ctx: ctx,
                clip: clip,
                row: row,
                rect: rect,
                dirtyRect: dirtyRect,
                drawCpuWaveform: useCpuWaveformFallback
            )
        }

        // Marquee selection box
        if let mRect = marqueeRect {
            ctx.setFillColor(NSColor.systemBlue.withAlphaComponent(0.16).cgColor)
            ctx.fill(mRect)
            ctx.setStrokeColor(NSColor.systemBlue.withAlphaComponent(0.85).cgColor)
            ctx.setLineWidth(1.0)
            ctx.stroke(mRect)
        }

        // Sticky top timecode ruler + Sync Group bands
        drawStickyRulerAndIslands(ctx: ctx, visibleRect: vis)

        // Resolve Red Playhead Line + Handle Cap
        let px = TimelineLayout.leftPadding + CGFloat(playheadSeconds) * pixelsPerSecond
        if px >= vis.minX - 10 && px <= vis.maxX + 10 {
            let capTop = vis.minY + 1
            let capH: CGFloat = 13
            let capW: CGFloat = 11

            ctx.setStrokeColor(NSColor(calibratedRed: 0.94, green: 0.25, blue: 0.22, alpha: 1.0).cgColor)
            ctx.setLineWidth(1.5)
            ctx.move(to: CGPoint(x: px, y: capTop + capH))
            ctx.addLine(to: CGPoint(x: px, y: max(bounds.height, vis.maxY)))
            ctx.strokePath()

            let head = CGMutablePath()
            head.move(to: CGPoint(x: px - capW * 0.5, y: capTop))
            head.addLine(to: CGPoint(x: px + capW * 0.5, y: capTop))
            head.addLine(to: CGPoint(x: px + capW * 0.5, y: capTop + capH - 4))
            head.addLine(to: CGPoint(x: px, y: capTop + capH))
            head.addLine(to: CGPoint(x: px - capW * 0.5, y: capTop + capH - 4))
            head.closeSubpath()
            ctx.addPath(head)
            ctx.setFillColor(NSColor(calibratedRed: 0.94, green: 0.25, blue: 0.22, alpha: 1.0).cgColor)
            ctx.fillPath()
        }
    }

    private func drawStickyRulerAndIslands(ctx: CGContext, visibleRect vis: NSRect) {
        let rulerTop = vis.minY
        let rulerRect = CGRect(x: vis.minX, y: rulerTop, width: vis.width, height: TimelineLayout.rulerHeight)
        ctx.setFillColor(NSColor(calibratedWhite: 0.145, alpha: 0.98).cgColor)
        ctx.fill(rulerRect)

        // Bottom hairline on ruler
        ctx.setStrokeColor(NSColor(calibratedWhite: 0.24, alpha: 1.0).cgColor)
        ctx.setLineWidth(1.0)
        ctx.move(to: CGPoint(x: vis.minX, y: rulerTop + TimelineLayout.rulerHeight - 0.5))
        ctx.addLine(to: CGPoint(x: vis.maxX, y: rulerTop + TimelineLayout.rulerHeight - 0.5))
        ctx.strokePath()

        // Sync Group (Island) bands along bottom strip of ruler
        let islandAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 9.0, weight: .semibold),
            .foregroundColor: NSColor(calibratedRed: 0.45, green: 0.88, blue: 0.82, alpha: 1.0),
        ]
        for island in snapshot.islands {
            let x = TimelineLayout.leftPadding + CGFloat(island.startSeconds) * pixelsPerSecond
            let w = max(24, CGFloat(island.durationSeconds) * pixelsPerSecond)
            let band = CGRect(x: x, y: rulerTop + TimelineLayout.rulerHeight - 12, width: w, height: 11)
            if band.intersects(rulerRect) {
                ctx.setFillColor(NSColor.systemTeal.withAlphaComponent(0.18).cgColor)
                ctx.fill(band)
                (island.name as NSString).draw(
                    in: CGRect(x: x + 4, y: band.minY, width: max(0, w - 8), height: 11),
                    withAttributes: islandAttrs
                )
            }
        }

        let targetSec = 95.0 / Double(max(pixelsPerSecond, 0.002))
        let intervals: [Double] = [0.25, 0.5, 1, 2, 5, 10, 15, 30, 60, 120, 300, 600, 1800, 3600, 7200, 14400]
        let step = intervals.first(where: { $0 >= targetSec }) ?? 14400.0

        let startSec = max(0.0, floor(Double(vis.minX - TimelineLayout.leftPadding) / Double(pixelsPerSecond) / step) * step)
        let endSec = Double(vis.maxX - TimelineLayout.leftPadding) / Double(pixelsPerSecond) + step

        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .medium),
            .foregroundColor: NSColor(calibratedWhite: 0.68, alpha: 1.0),
        ]

        ctx.setStrokeColor(NSColor(calibratedWhite: 0.34, alpha: 1.0).cgColor)
        ctx.setLineWidth(1.0)

        var t = startSec
        while t <= endSec {
            let x = TimelineLayout.leftPadding + CGFloat(t) * pixelsPerSecond
            ctx.move(to: CGPoint(x: x, y: rulerTop + 12))
            ctx.addLine(to: CGPoint(x: x, y: rulerTop + 19))
            ctx.strokePath()

            let label = formatRulerTime(t) as NSString
            label.draw(at: CGPoint(x: x + 4, y: rulerTop + 2), withAttributes: attrs)
            t += step
        }
    }

    private func drawClip(
        ctx: CGContext,
        clip: FfiClip,
        row: TimelineTrackRow,
        rect: CGRect,
        dirtyRect: NSRect,
        drawCpuWaveform: Bool
    ) {
        let isSelected = selectedClipIds.contains(clip.id)
        let isDimmed = dimmedTrackIds.contains(row.id)
        let isOffline = offlineClipIds.contains(clip.id)

        let trackColor = clip.status == .unmatched
            ? NSColor(calibratedRed: 0.55, green: 0.16, blue: 0.16, alpha: 1.0)
            : TimelineLayout.trackNSColor(kind: row.track.kind, colorIndex: row.colorIndex)
        let statusStripe = TimelineLayout.statusStripeNSColor(for: clip)

        let bodyAlpha: CGFloat = isDimmed ? 0.16 : (isSelected ? 0.44 : 0.28)
        let borderAlpha: CGFloat = isDimmed ? 0.35 : (isSelected ? 1.0 : 0.72)

        let path = CGPath(roundedRect: rect, cornerWidth: 3.5, cornerHeight: 3.5, transform: nil)
        ctx.saveGState()
        ctx.addPath(path)
        ctx.clip()

        // Clip body
        ctx.setFillColor(trackColor.withAlphaComponent(bodyAlpha).cgColor)
        ctx.fill(rect)

        // Subtle dark title strip at top of clip (Resolve-style)
        let titleBarH: CGFloat = row.height >= 48 ? 17 : 13
        let titleStrip = CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: titleBarH)
        ctx.setFillColor(NSColor(calibratedWhite: 0.06, alpha: isDimmed ? 0.35 : 0.48).cgColor)
        ctx.fill(titleStrip)

        // 3 pt status accent stripe at very top edge (Green synced / Orange drift / Purple locked / Red unmatched)
        let stripeRect = CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: 2.5)
        ctx.setFillColor(statusStripe.withAlphaComponent(isDimmed ? 0.40 : 0.95).cgColor)
        ctx.fill(stripeRect)

        if drawCpuWaveform, let mm = mipmaps[clip.id], !mm.levels.isEmpty {
            drawWaveformCpu(
                ctx: ctx,
                mipmaps: mm,
                clipRect: rect,
                titleBarHeight: titleBarH,
                dirtyRect: dirtyRect,
                color: trackColor.blended(withFraction: 0.42, of: .white) ?? trackColor,
                dimmed: isDimmed
            )
        }

        // Clip title + icons
        if rect.width >= 26 {
            let fontSize: CGFloat = row.height >= 48 ? 10.0 : 9.0
            let titleAttrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: fontSize, weight: .medium),
                .foregroundColor: NSColor.white.withAlphaComponent(isDimmed ? 0.45 : 0.94),
            ]
            var label = clip.name
            if isOffline {
                label = "⚠ OFFLINE • " + label
            } else if clip.locked {
                label = "🔒 " + label
            }
            if let dw = clip.driftWarning {
                label += String(format: "  ⚡ %+.1f ppm", dw.ppm)
            }
            let textRect = CGRect(
                x: rect.minX + 5,
                y: rect.minY + 2.5,
                width: max(0, rect.width - 10),
                height: titleBarH - 2
            )
            (label as NSString).draw(in: textRect, withAttributes: titleAttrs)
        }

        ctx.restoreGState()

        // Crisp Resolve selection highlight or subtle track border
        ctx.addPath(path)
        let strokeColor = isSelected
            ? NSColor(calibratedRed: 0.98, green: 0.32, blue: 0.28, alpha: 1.0)
            : trackColor.withAlphaComponent(borderAlpha)
        ctx.setStrokeColor(strokeColor.cgColor)
        ctx.setLineWidth(isSelected ? 1.8 : 0.9)
        ctx.strokePath()
    }

    private func drawWaveformCpu(
        ctx: CGContext,
        mipmaps: FfiWaveformMipmaps,
        clipRect: CGRect,
        titleBarHeight: CGFloat,
        dirtyRect: NSRect,
        color: NSColor,
        dimmed: Bool
    ) {
        let samplesPerPixel = Double(mipmaps.sampleRate) / Double(max(pixelsPerSecond, 0.002))
        let level = mipmaps.levels.last(where: { Double($0.samplesPerBucket) <= samplesPerPixel })
            ?? mipmaps.levels[0]

        let bucketCount = min(level.mins.count, level.maxs.count)
        guard bucketCount > 0 else { return }

        let waveTop = clipRect.minY + titleBarHeight + 2
        let waveHeight = max(6, clipRect.height - titleBarHeight - 5)
        let midY = waveTop + waveHeight * 0.5
        let halfH = waveHeight * 0.46

        let visMinX = max(clipRect.minX, dirtyRect.minX)
        let visMaxX = min(clipRect.maxX, dirtyRect.maxX)
        let bucketSec = Double(level.samplesPerBucket) / Double(mipmaps.sampleRate)

        ctx.setStrokeColor(color.withAlphaComponent(dimmed ? 0.25 : 0.78).cgColor)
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

    private func rectForClip(_ clip: FfiClip, row: TimelineTrackRow) -> CGRect {
        let x = TimelineLayout.leftPadding + CGFloat(clip.timelineOffsetSeconds) * pixelsPerSecond
        let w = max(6, CGFloat(clip.media.durationSeconds) * pixelsPerSecond)
        return CGRect(x: x, y: row.y + 2, width: w, height: max(12, row.height - 4))
    }

    private func hitTestClip(at pt: NSPoint) -> FfiClip? {
        var rowByTrack: [UInt32: TimelineTrackRow] = [:]
        for r in rows { rowByTrack[r.id] = r }
        for clip in snapshot.clips.reversed() {
            guard let row = rowByTrack[clip.trackId] else { continue }
            if rectForClip(clip, row: row).contains(pt) {
                return clip
            }
        }
        return nil
    }

    // MARK: - Mouse Input (Select, Multi-Select, Marquee, Snap Drag, Scrub)

    override func mouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        let vis = visibleRect
        dragStartPoint = pt

        // Clicking sticky ruler ALWAYS scrubs playhead
        if pt.y <= vis.minY + TimelineLayout.rulerHeight {
            dragMode = .scrubbing
            let sec = max(0.0, Double(pt.x - TimelineLayout.leftPadding) / Double(pixelsPerSecond))
            onScrub?(sec)
            return
        }

        if let clip = hitTestClip(at: pt) {
            let isAdditive = event.modifierFlags.contains(.shift) || event.modifierFlags.contains(.command)
            var nextSel = selectedClipIds
            if isAdditive {
                if nextSel.contains(clip.id) {
                    nextSel.remove(clip.id)
                } else {
                    nextSel.insert(clip.id)
                }
                onSelectionChange?(nextSel, nextSel.contains(clip.id) ? clip.id : nextSel.first)
                dragMode = .none
                return
            } else {
                if !nextSel.contains(clip.id) {
                    nextSel = [clip.id]
                    onSelectionChange?(nextSel, clip.id)
                } else {
                    onSelectionChange?(nextSel, clip.id)
                }
            }

            // Prepare multi-clip drag for all selected clips
            dragMode = .movingClips
            dragInitialOffsets.removeAll()
            dragCurrentOffsets.removeAll()
            for c in snapshot.clips where nextSel.contains(c.id) {
                dragInitialOffsets[c.id] = c.timelineOffsetSeconds
                dragCurrentOffsets[c.id] = c.timelineOffsetSeconds
            }
            return
        }

        // Empty lane area: click scrubs playhead, drag creates marquee selection box
        dragMode = .pendingMarqueeOrScrub
        marqueeRect = nil
    }

    override func mouseDragged(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)

        switch dragMode {
        case .scrubbing:
            let sec = max(0.0, Double(pt.x - TimelineLayout.leftPadding) / Double(pixelsPerSecond))
            onScrub?(sec)

        case .movingClips:
            var deltaSec = Double(pt.x - dragStartPoint.x) / Double(pixelsPerSecond)
            if snapToFrames && frameDurationSeconds > 0 {
                deltaSec = (deltaSec / frameDurationSeconds).rounded() * frameDurationSeconds
            }
            var updates: [UInt32: Double] = [:]
            for (cid, orig) in dragInitialOffsets {
                let next = max(0.0, orig + deltaSec)
                updates[cid] = next
                dragCurrentOffsets[cid] = next
            }
            onDragClips?(updates)

        case .pendingMarqueeOrScrub:
            let dist = hypot(pt.x - dragStartPoint.x, pt.y - dragStartPoint.y)
            if dist >= 5.0 {
                dragMode = .marquee
                updateMarquee(to: pt)
            }

        case .marquee:
            updateMarquee(to: pt)

        case .none:
            break
        }
    }

    override func mouseUp(with event: NSEvent) {
        switch dragMode {
        case .movingClips:
            var changes: [UInt32: (old: Double, new: Double)] = [:]
            for (cid, orig) in dragInitialOffsets {
                if let curr = dragCurrentOffsets[cid], abs(curr - orig) > 1e-6 {
                    changes[cid] = (old: orig, new: curr)
                }
            }
            if !changes.isEmpty {
                onCommitClipsDrag?(changes)
            }
        case .pendingMarqueeOrScrub:
            // Pure click on empty canvas: clear selection & jump playhead
            onSelectionChange?([], nil)
            let sec = max(0.0, Double(dragStartPoint.x - TimelineLayout.leftPadding) / Double(pixelsPerSecond))
            onScrub?(sec)
        case .marquee:
            marqueeRect = nil
            needsDisplay = true
        case .scrubbing, .none:
            break
        }
        dragMode = .none
    }

    private func updateMarquee(to pt: NSPoint) {
        let rect = CGRect(
            x: min(dragStartPoint.x, pt.x),
            y: min(dragStartPoint.y, pt.y),
            width: abs(pt.x - dragStartPoint.x),
            height: abs(pt.y - dragStartPoint.y)
        )
        marqueeRect = rect

        var rowByTrack: [UInt32: TimelineTrackRow] = [:]
        for r in rows { rowByTrack[r.id] = r }

        var hitIds: Set<UInt32> = []
        var primary: UInt32? = nil
        for clip in snapshot.clips {
            guard let row = rowByTrack[clip.trackId] else { continue }
            if rectForClip(clip, row: row).intersects(rect) {
                hitIds.insert(clip.id)
                if primary == nil { primary = clip.id }
            }
        }
        onSelectionChange?(hitIds, primary)
        needsDisplay = true
    }

    // MARK: - Right-Click Context Menus (Clips & Timeline Lanes)

    override func menu(for event: NSEvent) -> NSMenu? {
        let pt = convert(event.locationInWindow, from: nil)
        let menu = NSMenu()
        contextMenuClickSeconds = max(0.0, Double(pt.x - TimelineLayout.leftPadding) / Double(pixelsPerSecond))

        if let clip = hitTestClip(at: pt) {
            contextMenuClipId = clip.id
            if !selectedClipIds.contains(clip.id) {
                onSelectionChange?([clip.id], clip.id)
            }

            let titleItem = NSMenuItem(title: clip.name, action: nil, keyEquivalent: "")
            titleItem.isEnabled = false
            menu.addItem(titleItem)
            menu.addItem(.separator())

            let lockItem = NSMenuItem(
                title: clip.locked ? "Unlock Clip" : "Lock Clip (Anchor for Re-Sync)",
                action: #selector(handleContextToggleLock),
                keyEquivalent: ""
            )
            lockItem.target = self
            menu.addItem(lockItem)

            let nudgeSubmenu = NSMenu()
            for (label, frames) in [("Left -5 Frames", -5), ("Left -1 Frame", -1), ("Right +1 Frame", 1), ("Right +5 Frames", 5)] {
                let item = NSMenuItem(title: label, action: #selector(handleContextNudge(_:)), keyEquivalent: "")
                item.tag = frames
                item.target = self
                nudgeSubmenu.addItem(item)
            }
            let nudgeRoot = NSMenuItem(title: "Nudge Clip", action: nil, keyEquivalent: "")
            nudgeRoot.submenu = nudgeSubmenu
            menu.addItem(nudgeRoot)

            menu.addItem(.separator())

            let jumpStart = NSMenuItem(title: "Jump Playhead to Clip Start", action: #selector(handleContextJumpStart), keyEquivalent: "")
            jumpStart.target = self
            menu.addItem(jumpStart)

            let jumpEnd = NSMenuItem(title: "Jump Playhead to Clip End", action: #selector(handleContextJumpEnd), keyEquivalent: "")
            jumpEnd.target = self
            menu.addItem(jumpEnd)

            menu.addItem(.separator())

            let infoItem = NSMenuItem(title: "Show Clip Info in Inspector", action: #selector(handleContextShowInfo), keyEquivalent: "")
            infoItem.target = self
            menu.addItem(infoItem)

            let revealItem = NSMenuItem(title: "Reveal Source File in Finder", action: #selector(handleContextRevealFinder), keyEquivalent: "")
            revealItem.target = self
            menu.addItem(revealItem)

            if clip.driftWarning != nil && clip.media.path.lowercased().hasSuffix(".wav") {
                menu.addItem(.separator())
                let conformItem = NSMenuItem(title: "Bake Drift-Corrected WAV...", action: #selector(handleContextBakeWav), keyEquivalent: "")
                conformItem.target = self
                menu.addItem(conformItem)
            }

            return menu
        }

        // Empty canvas area menu
        let jumpHere = NSMenuItem(title: "Move Playhead Here", action: #selector(handleContextJumpHere), keyEquivalent: "")
        jumpHere.target = self
        menu.addItem(jumpHere)

        let zoomFit = NSMenuItem(title: "Zoom to Fit Timeline", action: #selector(handleContextZoomFit), keyEquivalent: "")
        zoomFit.target = self
        menu.addItem(zoomFit)
        return menu
    }

    @objc private func handleContextToggleLock() {
        guard let cid = contextMenuClipId else { return }
        onClipContextAction?(.toggleLock(cid))
    }

    @objc private func handleContextNudge(_ sender: NSMenuItem) {
        guard let cid = contextMenuClipId else { return }
        onClipContextAction?(.nudge(cid, frames: sender.tag))
    }

    @objc private func handleContextJumpStart() {
        guard let cid = contextMenuClipId else { return }
        onClipContextAction?(.jumpToStart(cid))
    }

    @objc private func handleContextJumpEnd() {
        guard let cid = contextMenuClipId else { return }
        onClipContextAction?(.jumpToEnd(cid))
    }

    @objc private func handleContextShowInfo() {
        guard let cid = contextMenuClipId else { return }
        onClipContextAction?(.showInfo(cid))
    }

    @objc private func handleContextRevealFinder() {
        guard let cid = contextMenuClipId else { return }
        onClipContextAction?(.revealInFinder(cid))
    }

    @objc private func handleContextBakeWav() {
        guard let cid = contextMenuClipId else { return }
        onClipContextAction?(.bakeDriftedWav(cid))
    }

    @objc private func handleContextJumpHere() {
        onScrub?(contextMenuClickSeconds)
    }

    @objc private func handleContextZoomFit() {
        onZoomToFit?()
    }

    private func formatRulerTime(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded()))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        return h > 0 ? String(format: "%02d:%02d:%02d", h, m, s) : String(format: "%02d:%02d", m, s)
    }
}
