import AppKit
import MetalKit
import SwiftUI

public enum TimelineClipContextAction: Sendable {
    case showInfo(UInt32)
    case revealInFinder(UInt32)
}

/// Pure Read-Only Color-Coded Metal Timeline Map for ResolveSync v0.7.0.
///
/// Design:
/// - Vivid distinct color per Sync Group (Island) with subtle GPU Metal waveforms inside every clip
/// - Zero playhead, zero scrubbing, zero clip dragging, zero editing clutter
/// - Click clip to inspect metadata & sync diagnostics; double-click opens Inspector
/// - Smooth cursor-anchored trackpad pinch / Option+scroll zoom, horizontal/vertical scroll, and Fit (`Shift+Z`)
public struct WaveformTimelineView: NSViewRepresentable {
    public let snapshot: FfiProjectSnapshot
    public let rows: [TimelineTrackRow]
    public let dividerY: CGFloat?
    public let totalContentHeight: CGFloat
    public let mipmaps: [UInt32: FfiWaveformMipmaps]
    public let offlineClipIds: Set<UInt32>
    public let pixelsPerSecond: CGFloat
    public let minPixelsPerSecond: CGFloat
    public let maxPixelsPerSecond: CGFloat
    public let selectedClipId: UInt32?
    public let scrollToRequest: (id: UUID, seconds: Double)?
    public let externalVerticalScrollY: CGFloat?

    public let onSelectClip: (UInt32?, Bool) -> Void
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
        offlineClipIds: Set<UInt32>,
        pixelsPerSecond: CGFloat,
        minPixelsPerSecond: CGFloat = 0.002,
        maxPixelsPerSecond: CGFloat = 260.0,
        selectedClipId: UInt32?,
        scrollToRequest: (id: UUID, seconds: Double)? = nil,
        externalVerticalScrollY: CGFloat? = nil,
        onSelectClip: @escaping (UInt32?, Bool) -> Void,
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
        self.offlineClipIds = offlineClipIds
        self.pixelsPerSecond = pixelsPerSecond
        self.minPixelsPerSecond = minPixelsPerSecond
        self.maxPixelsPerSecond = maxPixelsPerSecond
        self.selectedClipId = selectedClipId
        self.scrollToRequest = scrollToRequest
        self.externalVerticalScrollY = externalVerticalScrollY
        self.onSelectClip = onSelectClip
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

        let canvas = ReadOnlyTimelineCanvasNSView()
        scroll.documentView = canvas
        canvas.attachScrollObserver(scrollView: scroll)
        updateCanvas(canvas, in: scroll)
        return scroll
    }

    public func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let canvas = scrollView.documentView as? ReadOnlyTimelineCanvasNSView else { return }
        updateCanvas(canvas, in: scrollView)
    }

    private func updateCanvas(_ canvas: ReadOnlyTimelineCanvasNSView, in scrollView: NSScrollView) {
        let prevPps = canvas.lastAppliedPps
        let prevVisible = scrollView.contentView.bounds
        let ppsChanged = abs(pixelsPerSecond - prevPps) > 0.0001

        canvas.snapshot = snapshot
        canvas.rows = rows
        canvas.dividerY = dividerY
        canvas.totalContentHeight = totalContentHeight
        canvas.mipmaps = mipmaps
        canvas.offlineClipIds = offlineClipIds
        canvas.pixelsPerSecond = pixelsPerSecond
        canvas.minPixelsPerSecond = minPixelsPerSecond
        canvas.maxPixelsPerSecond = maxPixelsPerSecond
        canvas.selectedClipId = selectedClipId
        canvas.onSelectClip = onSelectClip
        canvas.onZoomChange = onZoomChange
        canvas.onVerticalScrollChange = onVerticalScrollChange
        canvas.onViewportWidthChange = onViewportWidthChange
        canvas.onClipContextAction = onClipContextAction
        canvas.onZoomToFit = onZoomToFit

        canvas.resizeToFitTimeline(viewportSize: scrollView.contentView.bounds.size)

        let visWidth = scrollView.contentView.bounds.width
        if abs(visWidth - canvas.lastReportedViewportWidth) > 2.0 && visWidth > 50 {
            canvas.lastReportedViewportWidth = visWidth
            let callback = onViewportWidthChange
            Task { @MainActor in
                callback(visWidth)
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
            // Keep cursor (or viewport center) anchored while zooming
            let anchorSec: Double
            let screenOffsetX: CGFloat
            if let anchor = canvas.pendingZoomAnchor {
                anchorSec = anchor.seconds
                screenOffsetX = anchor.screenOffsetX
                canvas.pendingZoomAnchor = nil
            } else {
                let centerX = prevVisible.midX
                anchorSec = max(0.0, Double(centerX - TimelineLayout.leftPadding) / Double(prevPps))
                screenOffsetX = visWidth * 0.5
            }
            let newAnchorX = TimelineLayout.leftPadding + CGFloat(anchorSec) * pixelsPerSecond
            let targetX = max(0, min(maxScrollX, newAnchorX - screenOffsetX))
            scrollView.contentView.scroll(to: NSPoint(x: targetX, y: currentY))
            scrollView.reflectScrolledClipView(scrollView.contentView)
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

private final class PassThroughMTKView: MTKView {
    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }
}

final class ReadOnlyTimelineCanvasNSView: NSView, MTKViewDelegate {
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
    var offlineClipIds: Set<UInt32> = []
    var pixelsPerSecond: CGFloat = 14.0
    var minPixelsPerSecond: CGFloat = 0.002
    var maxPixelsPerSecond: CGFloat = 260.0
    var lastAppliedPps: CGFloat = 14.0
    var pendingZoomAnchor: (seconds: Double, screenOffsetX: CGFloat)? = nil
    var selectedClipId: UInt32? = nil
    var lastScrollRequestId: UUID?
    var lastReportedViewportWidth: CGFloat = 0

    var onSelectClip: ((UInt32?, Bool) -> Void)?
    var onZoomChange: ((CGFloat) -> Void)?
    var onVerticalScrollChange: ((CGFloat) -> Void)?
    var onViewportWidthChange: ((CGFloat) -> Void)?
    var onClipContextAction: ((TimelineClipContextAction) -> Void)?
    var onZoomToFit: (() -> Void)?

    private let metalRenderer: MetalWaveformRenderer?
    private var metalView: PassThroughMTKView?
    private weak var observedScrollView: NSScrollView?
    nonisolated(unsafe) private var boundsObserver: NSObjectProtocol?
    private var lastReportedScrollY: CGFloat = -1
    private var contextMenuClipId: UInt32? = nil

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
            .map { $0.timelineOffsetSeconds + $0.activeDurationSeconds }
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

    // MARK: - Drawing (Read-Only Color-Coded Sync Group Map)

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let vis = visibleRect

        // Dark studio canvas background
        ctx.setFillColor(NSColor(calibratedWhite: 0.095, alpha: 1.0).cgColor)
        ctx.fill(dirtyRect)

        // Track lanes
        for row in rows {
            let laneRect = CGRect(x: dirtyRect.minX, y: row.y, width: dirtyRect.width, height: row.height)
            guard laneRect.intersects(dirtyRect) else { continue }
            let baseBg: NSColor = row.track.kind == .camera
                ? NSColor(calibratedWhite: 0.125, alpha: 1.0)
                : NSColor(calibratedRed: 0.105, green: 0.125, blue: 0.136, alpha: 1.0)
            ctx.setFillColor(baseBg.cgColor)
            ctx.fill(laneRect)

            ctx.setStrokeColor(NSColor(calibratedWhite: 0.17, alpha: 0.85).cgColor)
            ctx.setLineWidth(1.0)
            ctx.move(to: CGPoint(x: dirtyRect.minX, y: row.y + row.height + 0.5))
            ctx.addLine(to: CGPoint(x: dirtyRect.maxX, y: row.y + row.height + 0.5))
            ctx.strokePath()
        }

        // Video / Audio divider band
        if let divY = dividerY {
            let divBand = CGRect(x: dirtyRect.minX, y: divY - 3, width: dirtyRect.width, height: 6)
            ctx.setFillColor(NSColor(calibratedWhite: 0.06, alpha: 1.0).cgColor)
            ctx.fill(divBand)
            ctx.setStrokeColor(NSColor(calibratedWhite: 0.25, alpha: 1.0).cgColor)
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

        // Sticky top timecode ruler + color-coded Sync Group banners (NO playhead!)
        drawStickyRulerAndGroups(ctx: ctx, visibleRect: vis)
    }

    private func drawStickyRulerAndGroups(ctx: CGContext, visibleRect vis: NSRect) {
        let rulerTop = vis.minY
        let rulerRect = CGRect(x: vis.minX, y: rulerTop, width: vis.width, height: TimelineLayout.rulerHeight)
        ctx.setFillColor(NSColor(calibratedWhite: 0.145, alpha: 0.98).cgColor)
        ctx.fill(rulerRect)

        ctx.setStrokeColor(NSColor(calibratedWhite: 0.24, alpha: 1.0).cgColor)
        ctx.setLineWidth(1.0)
        ctx.move(to: CGPoint(x: vis.minX, y: rulerTop + TimelineLayout.rulerHeight - 0.5))
        ctx.addLine(to: CGPoint(x: vis.maxX, y: rulerTop + TimelineLayout.rulerHeight - 0.5))
        ctx.strokePath()

        // Color-coded Sync Group bands matching each island's clip bars
        for island in snapshot.islands {
            let x = TimelineLayout.leftPadding + CGFloat(island.startSeconds) * pixelsPerSecond
            let w = max(28, CGFloat(island.durationSeconds) * pixelsPerSecond)
            let band = CGRect(x: x, y: rulerTop + TimelineLayout.rulerHeight - 13, width: w, height: 12)
            if band.intersects(rulerRect) {
                let grpColor = TimelineLayout.islandNSColor(islandId: island.id)
                ctx.setFillColor(grpColor.withAlphaComponent(0.28).cgColor)
                ctx.fill(band)
                ctx.setFillColor(grpColor.withAlphaComponent(0.95).cgColor)
                ctx.fill(CGRect(x: x, y: band.minY, width: w, height: 2))

                let islandAttrs: [NSAttributedString.Key: Any] = [
                    .font: NSFont.systemFont(ofSize: 9.0, weight: .semibold),
                    .foregroundColor: grpColor.blended(withFraction: 0.45, of: .white) ?? grpColor,
                ]
                (island.name as NSString).draw(
                    in: CGRect(x: x + 4, y: band.minY + 1, width: max(0, w - 8), height: 11),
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
        let isSelected = (selectedClipId == clip.id)
        let isOffline = offlineClipIds.contains(clip.id)

        let bodyColor = TimelineLayout.clipBodyNSColor(for: clip, kind: row.track.kind)
        let statusStripe = TimelineLayout.statusStripeNSColor(for: clip)

        let bodyAlpha: CGFloat = isSelected ? 0.52 : (clip.status == .unmatched ? 0.24 : 0.36)
        let borderAlpha: CGFloat = isSelected ? 1.0 : 0.80

        let path = CGPath(roundedRect: rect, cornerWidth: 4.0, cornerHeight: 4.0, transform: nil)
        ctx.saveGState()
        ctx.addPath(path)
        ctx.clip()

        // Vivid Sync Group color-coded clip bar
        ctx.setFillColor(bodyColor.withAlphaComponent(bodyAlpha).cgColor)
        ctx.fill(rect)

        // Subtle dark header strip for crisp readability
        let titleBarH: CGFloat = row.height >= 48 ? 17 : 13
        let titleStrip = CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: titleBarH)
        ctx.setFillColor(NSColor(calibratedWhite: 0.05, alpha: 0.44).cgColor)
        ctx.fill(titleStrip)

        // Top 2.5 pt status stripe (Green locked / Orange drift / Yellow low-conf / Red unmatched)
        let stripeRect = CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: 2.5)
        ctx.setFillColor(statusStripe.withAlphaComponent(0.95).cgColor)
        ctx.fill(stripeRect)

        if drawCpuWaveform, let mm = mipmaps[clip.id], !mm.levels.isEmpty {
            drawWaveformCpu(
                ctx: ctx,
                clip: clip,
                mipmaps: mm,
                clipRect: rect,
                titleBarHeight: titleBarH,
                dirtyRect: dirtyRect,
                color: bodyColor.blended(withFraction: 0.45, of: .white) ?? bodyColor
            )
        }

        if rect.width >= 26 {
            let fontSize: CGFloat = row.height >= 48 ? 10.0 : 9.0
            let titleAttrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: fontSize, weight: .medium),
                .foregroundColor: NSColor.white.withAlphaComponent(0.95),
            ]
            var label = clip.name
            if isOffline {
                label = "⚠ OFFLINE • " + label
            } else if clip.media.isVfr {
                label = "VFR • " + label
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

        ctx.addPath(path)
        let strokeColor = isSelected
            ? NSColor.white
            : bodyColor.withAlphaComponent(borderAlpha)
        ctx.setStrokeColor(strokeColor.cgColor)
        ctx.setLineWidth(isSelected ? 1.8 : 0.9)
        ctx.strokePath()
    }

    private func drawWaveformCpu(
        ctx: CGContext,
        clip: FfiClip,
        mipmaps: FfiWaveformMipmaps,
        clipRect: CGRect,
        titleBarHeight: CGFloat,
        dirtyRect: NSRect,
        color: NSColor
    ) {
        let samplesPerPixel = Double(mipmaps.sampleRate) / Double(max(pixelsPerSecond, 0.002))
        let level = mipmaps.levels.last(where: { Double($0.samplesPerBucket) <= samplesPerPixel })
            ?? mipmaps.levels[0]
        let bucketCount = min(level.mins.count, level.maxs.count)
        guard bucketCount > 0 else { return }

        let waveTop = clipRect.minY + titleBarHeight + 2
        let waveHeight = max(6, clipRect.height - titleBarHeight - 5)
        let midY = waveTop + waveHeight * 0.5
        let halfH = waveHeight * 0.44

        let visMinX = max(clipRect.minX, dirtyRect.minX)
        let visMaxX = min(clipRect.maxX, dirtyRect.maxX)
        let bucketSec = Double(level.samplesPerBucket) / Double(mipmaps.sampleRate)

        ctx.setStrokeColor(color.withAlphaComponent(clip.status == .unmatched ? 0.35 : 0.58).cgColor)
        ctx.setLineWidth(1.0)
        ctx.beginPath()

        var x = floor(visMinX)
        while x <= visMaxX {
            let localSec = clip.sourceInSeconds + Double(x - clipRect.minX) / Double(pixelsPerSecond)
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
        let w = max(6, CGFloat(clip.activeDurationSeconds) * pixelsPerSecond)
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

    // MARK: - Read-Only Click Inspection & Context Menu

    override func mouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        let vis = visibleRect
        if pt.y <= vis.minY + TimelineLayout.rulerHeight {
            return
        }
        if let clip = hitTestClip(at: pt) {
            let openInspector = event.clickCount >= 2
            onSelectClip?(clip.id, openInspector)
        } else {
            onSelectClip?(nil, false)
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let pt = convert(event.locationInWindow, from: nil)
        let menu = NSMenu()
        if let clip = hitTestClip(at: pt) {
            contextMenuClipId = clip.id
            onSelectClip?(clip.id, false)

            let infoItem = NSMenuItem(title: "Show Clip Details", action: #selector(ctxShowInfo), keyEquivalent: "")
            infoItem.target = self
            menu.addItem(infoItem)

            let revealItem = NSMenuItem(title: "Reveal in Finder", action: #selector(ctxRevealInFinder), keyEquivalent: "")
            revealItem.target = self
            menu.addItem(revealItem)
        } else {
            let fitItem = NSMenuItem(title: "Fit Timeline to Window", action: #selector(ctxZoomToFit), keyEquivalent: "")
            fitItem.target = self
            menu.addItem(fitItem)
        }
        return menu
    }

    @objc private func ctxShowInfo() {
        guard let cid = contextMenuClipId else { return }
        onClipContextAction?(.showInfo(cid))
    }

    @objc private func ctxRevealInFinder() {
        guard let cid = contextMenuClipId else { return }
        onClipContextAction?(.revealInFinder(cid))
    }

    @objc private func ctxZoomToFit() {
        onZoomToFit?()
    }

    private func formatRulerTime(_ sec: Double) -> String {
        let total = max(0, Int(sec.rounded()))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%02d:%02d", m, s)
    }
}
