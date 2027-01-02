import AppKit
import MetalKit
import SwiftUI

public enum TimelineClipContextAction: Sendable {
    case showInfo(UInt32)
    case revealInFinder(UInt32)
    case toggleLock(UInt32)
    case removeClip(UInt32)
}

public enum TimelineTrackContextAction: Sendable {
    case rename(trackId: UInt32, currentName: String)
    case addMedia(trackId: UInt32)
    case mergeInto(sourceTrackId: UInt32, targetTrackId: UInt32)
    case toggleLock(trackId: UInt32)
    case removeTrack(trackId: UInt32)
}

/// DaVinci Studio Flat Dark Metal Timeline Map + Synchronized AppKit Track Headers.
///
/// Architecture:
/// - Hosts `ReadOnlyTrackHeaderNSView` (left 208 pt) + `NSScrollView` + stationary viewport-sized
///   `PassThroughMTKView` inside a single `CoordinatedTimelineContainerNSView`.
/// - Vertical scrolling synchronizes Track Headers, Canvas, and Metal waveforms synchronously on
///   AppKit's main runloop (0 SwiftUI re-renders per scroll frame, 0 `MTKView` backing-store resizes).
/// - Diff-guarded `updateNSView` ignores unrelated SwiftUI updates (e.g. 4 Hz sync progress ticks).
public struct WaveformTimelineView: NSViewRepresentable {
    public let snapshot: FfiProjectSnapshot
    public let derived: WorkspaceDerivedStats
    public let mipmaps: [UInt32: FfiWaveformMipmaps]
    public let offlineClipIds: Set<UInt32>
    public let lockedTrackIds: Set<UInt32>
    public let dataRevision: UInt64
    public let selectionRevision: UInt64
    public let isSyncing: Bool
    public let pixelsPerSecond: CGFloat
    public let minPixelsPerSecond: CGFloat
    public let maxPixelsPerSecond: CGFloat
    public let selectedClipId: UInt32?
    public let scrollToRequest: (id: UUID, seconds: Double)?

    public let onSelectClip: (UInt32?, Bool) -> Void
    public let onZoomChange: (CGFloat) -> Void
    public let onViewportWidthChange: (CGFloat) -> Void
    public let onViewportSizeChange: (CGSize) -> Void
    public let onClipContextAction: (TimelineClipContextAction) -> Void
    public let onTrackContextAction: (TimelineTrackContextAction) -> Void
    public let onDropURLsOnTrack: ([URL], UInt32) -> Void
    public let onZoomToFit: () -> Void
    public let onToggleScratchMute: (UInt32) -> Void
    public let onToggleTrackLock: (UInt32) -> Void

    public init(
        snapshot: FfiProjectSnapshot,
        derived: WorkspaceDerivedStats,
        mipmaps: [UInt32: FfiWaveformMipmaps],
        offlineClipIds: Set<UInt32>,
        lockedTrackIds: Set<UInt32> = [],
        dataRevision: UInt64,
        selectionRevision: UInt64,
        isSyncing: Bool,
        pixelsPerSecond: CGFloat,
        minPixelsPerSecond: CGFloat = 0.002,
        maxPixelsPerSecond: CGFloat = 260.0,
        selectedClipId: UInt32?,
        scrollToRequest: (id: UUID, seconds: Double)? = nil,
        onSelectClip: @escaping (UInt32?, Bool) -> Void,
        onZoomChange: @escaping (CGFloat) -> Void,
        onViewportWidthChange: @escaping (CGFloat) -> Void = { _ in },
        onViewportSizeChange: @escaping (CGSize) -> Void = { _ in },
        onClipContextAction: @escaping (TimelineClipContextAction) -> Void = { _ in },
        onTrackContextAction: @escaping (TimelineTrackContextAction) -> Void = { _ in },
        onDropURLsOnTrack: @escaping ([URL], UInt32) -> Void = { _, _ in },
        onZoomToFit: @escaping () -> Void = {},
        onToggleScratchMute: @escaping (UInt32) -> Void = { _ in },
        onToggleTrackLock: @escaping (UInt32) -> Void = { _ in }
    ) {
        self.snapshot = snapshot
        self.derived = derived
        self.mipmaps = mipmaps
        self.offlineClipIds = offlineClipIds
        self.lockedTrackIds = lockedTrackIds
        self.dataRevision = dataRevision
        self.selectionRevision = selectionRevision
        self.isSyncing = isSyncing
        self.pixelsPerSecond = pixelsPerSecond
        self.minPixelsPerSecond = minPixelsPerSecond
        self.maxPixelsPerSecond = maxPixelsPerSecond
        self.selectedClipId = selectedClipId
        self.scrollToRequest = scrollToRequest
        self.onSelectClip = onSelectClip
        self.onZoomChange = onZoomChange
        self.onViewportWidthChange = onViewportWidthChange
        self.onViewportSizeChange = onViewportSizeChange
        self.onClipContextAction = onClipContextAction
        self.onTrackContextAction = onTrackContextAction
        self.onDropURLsOnTrack = onDropURLsOnTrack
        self.onZoomToFit = onZoomToFit
        self.onToggleScratchMute = onToggleScratchMute
        self.onToggleTrackLock = onToggleTrackLock
    }

    public func makeNSView(context: Context) -> CoordinatedTimelineContainerNSView {
        let container = CoordinatedTimelineContainerNSView()
        applyState(to: container, force: true)
        return container
    }

    public func updateNSView(_ container: CoordinatedTimelineContainerNSView, context: Context) {
        applyState(to: container, force: false)
    }

    public func sizeThatFits(
        _ proposal: ProposedViewSize,
        nsView: CoordinatedTimelineContainerNSView,
        context: Context
    ) -> CGSize? {
        CGSize(
            width: max(1, proposal.width ?? 800),
            height: max(1, proposal.height ?? 400)
        )
    }

    private func applyState(to container: CoordinatedTimelineContainerNSView, force: Bool) {
        let canvas = container.canvas
        let header = container.trackHeader

        canvas.minPixelsPerSecond = minPixelsPerSecond
        canvas.maxPixelsPerSecond = maxPixelsPerSecond
        canvas.onSelectClip = onSelectClip
        canvas.onZoomChange = onZoomChange
        canvas.onClipContextAction = onClipContextAction
        canvas.onZoomToFit = onZoomToFit
        header.onToggleScratchMute = onToggleScratchMute
        header.onToggleTrackLock = onToggleTrackLock
        header.onTrackContextAction = onTrackContextAction
        header.onDropURLsOnTrack = onDropURLsOnTrack
        container.onViewportWidthChange = onViewportWidthChange
        container.onViewportSizeChange = onViewportSizeChange

        let dataChanged = force || container.lastDataRevision != dataRevision
        let selectionChanged = force || container.lastSelectionRevision != selectionRevision
        let prevPps = canvas.lastAppliedPps
        let ppsChanged = force || abs(pixelsPerSecond - prevPps) > 0.0001
        let scrollReqChanged = scrollToRequest != nil && scrollToRequest?.id != canvas.lastScrollRequestId
        let syncingChanged = force || header.isSyncing != isSyncing

        guard dataChanged || selectionChanged || ppsChanged || scrollReqChanged || syncingChanged else {
            return
        }

        let scrollView = container.scrollView
        let prevVisible = scrollView.contentView.bounds

        if dataChanged {
            container.lastDataRevision = dataRevision
            canvas.snapshot = snapshot
            canvas.derived = derived
            canvas.mipmaps = mipmaps
            canvas.offlineClipIds = offlineClipIds
            header.rows = derived.rows
            header.dividerY = derived.dividerY
            header.lockedTrackIds = lockedTrackIds
        }

        if selectionChanged {
            container.lastSelectionRevision = selectionRevision
            canvas.selectedClipId = selectedClipId
        }

        if syncingChanged {
            header.isSyncing = isSyncing
        }

        canvas.pixelsPerSecond = pixelsPerSecond

        let visWidth = scrollView.contentView.bounds.width
        let visHeight = scrollView.contentView.bounds.height
        if visWidth > 1 && visHeight > 1 {
            if dataChanged || ppsChanged {
                canvas.resizeToFitTimeline(viewportSize: scrollView.contentView.bounds.size)
            }

            let maxScrollX = max(0, canvas.frame.width - visWidth)
            let currentY = scrollView.contentView.bounds.minY

            if let req = scrollToRequest, scrollReqChanged {
                canvas.lastScrollRequestId = req.id
                canvas.pendingZoomAnchor = nil
                let rawX: CGFloat = req.seconds <= 0.001
                    ? 0.0
                    : TimelineLayout.leftPadding + CGFloat(req.seconds) * pixelsPerSecond - min(120, visWidth * 0.25)
                let targetX = max(0, min(maxScrollX, rawX))
                scrollView.contentView.scroll(to: NSPoint(x: targetX, y: currentY))
                scrollView.reflectScrolledClipView(scrollView.contentView)
            } else if ppsChanged && prevPps > 0.0001 {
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
        }

        canvas.lastAppliedPps = pixelsPerSecond
        header.scrollY = scrollView.contentView.bounds.minY
        container.syncMetalOverlayFrame()

        if dataChanged || syncingChanged {
            header.needsDisplay = true
        }
        if dataChanged || selectionChanged || ppsChanged || scrollReqChanged {
            canvas.needsDisplay = true
        }
        if dataChanged || ppsChanged || scrollReqChanged {
            container.requestMetalRedraw()
        }
    }
}

// MARK: - Pass-Through Stationary Metal Overlay

private final class PassThroughMTKView: MTKView {
    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }
}

// MARK: - Coordinated AppKit Container (Track Headers + ScrollView + Stationary Metal Overlay)

public final class CoordinatedTimelineContainerNSView: NSView, MTKViewDelegate {
    let trackHeader = ReadOnlyTrackHeaderNSView()
    let scrollView = NSScrollView()
    let canvas = ReadOnlyTimelineCanvasNSView()

    var lastDataRevision: UInt64 = UInt64.max
    var lastSelectionRevision: UInt64 = UInt64.max
    var onViewportWidthChange: ((CGFloat) -> Void)?
    var onViewportSizeChange: ((CGSize) -> Void)?

    private let metalRenderer: MetalWaveformRenderer?
    private var metalView: PassThroughMTKView?
    private var scratchBars: [MetalWaveformBarInstance] = []
    private var lastReportedViewportWidth: CGFloat = 0
    private var lastReportedViewportHeight: CGFloat = 0
    nonisolated(unsafe) private var boundsObserver: NSObjectProtocol?
    nonisolated(unsafe) private var clipFrameObserver: NSObjectProtocol?

    public override var isFlipped: Bool { true }

    public override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric)
    }

    public override init(frame frameRect: NSRect) {
        self.metalRenderer = MetalWaveformRenderer()
        super.init(frame: frameRect)
        wantsLayer = true
        clipsToBounds = true
        layer?.masksToBounds = true
        layer?.backgroundColor = DesignTokens.Colors.timelineCanvasNS.cgColor

        trackHeader.clipsToBounds = true
        scrollView.clipsToBounds = true
        scrollView.hasHorizontalScroller = true
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = true
        scrollView.backgroundColor = DesignTokens.Colors.timelineCanvasNS
        scrollView.contentView.postsBoundsChangedNotifications = true
        scrollView.contentView.postsFrameChangedNotifications = true
        scrollView.documentView = canvas

        canvas.usesCpuWaveformFallback = (metalRenderer == nil)
        trackHeader.targetScrollView = scrollView

        addSubview(trackHeader)
        addSubview(scrollView)

        if let renderer = metalRenderer {
            let mtk = PassThroughMTKView(frame: .zero, device: renderer.device)
            mtk.delegate = self
            mtk.isPaused = true
            mtk.enableSetNeedsDisplay = true
            mtk.framebufferOnly = true
            mtk.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
            mtk.wantsLayer = true
            mtk.clipsToBounds = true
            mtk.layer?.masksToBounds = true
            mtk.layer?.isOpaque = false
            mtk.layer?.backgroundColor = NSColor.clear.cgColor
            addSubview(mtk)
            self.metalView = mtk
        }

        boundsObserver = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification,
            object: scrollView.contentView,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleScrollBoundsDidChange()
            }
        }

        clipFrameObserver = NotificationCenter.default.addObserver(
            forName: NSView.frameDidChangeNotification,
            object: scrollView.contentView,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.syncMetalOverlayFrame()
                self?.reportViewportWidthIfNeeded()
                self?.requestMetalRedraw()
            }
        }
    }

    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        if let obs = boundsObserver {
            NotificationCenter.default.removeObserver(obs)
        }
        if let obs = clipFrameObserver {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    public override func layout() {
        super.layout()
        guard bounds.width > 1, bounds.height > 1 else {
            metalView?.isHidden = true
            return
        }
        let headerW = min(TimelineLayout.trackHeaderWidth, bounds.width)
        trackHeader.frame = CGRect(x: 0, y: 0, width: headerW, height: bounds.height)
        scrollView.frame = CGRect(
            x: headerW,
            y: 0,
            width: max(0, bounds.width - headerW),
            height: bounds.height
        )
        if scrollView.contentView.bounds.width > 1 && scrollView.contentView.bounds.height > 1 {
            canvas.resizeToFitTimeline(viewportSize: scrollView.contentView.bounds.size)
        }
        syncMetalOverlayFrame()
        reportViewportWidthIfNeeded()
    }

    func syncMetalOverlayFrame() {
        guard let mtk = metalView else { return }
        let clipRect = convert(scrollView.contentView.bounds, from: scrollView.contentView)
        let waveHeight = clipRect.height - TimelineLayout.rulerHeight
        guard clipRect.width > 1, waveHeight > 2 else {
            mtk.isHidden = true
            return
        }
        let waveFrame = CGRect(
            x: clipRect.minX,
            y: clipRect.minY + TimelineLayout.rulerHeight,
            width: clipRect.width,
            height: waveHeight
        )
        mtk.isHidden = false
        if mtk.frame != waveFrame {
            mtk.frame = waveFrame
        }
    }

    func requestMetalRedraw() {
        guard let mtk = metalView, !mtk.isHidden else { return }
        mtk.needsDisplay = true
    }

    private func handleScrollBoundsDidChange() {
        let vis = scrollView.contentView.bounds
        if abs(trackHeader.scrollY - vis.minY) > 0.25 {
            trackHeader.scrollY = vis.minY
            trackHeader.needsDisplay = true
        }
        canvas.needsDisplay = true
        requestMetalRedraw()
    }

    private func reportViewportWidthIfNeeded() {
        let visSize = scrollView.contentView.bounds.size
        let widthChanged = abs(visSize.width - lastReportedViewportWidth) > 2.0 && visSize.width > 50
        let heightChanged = abs(visSize.height - lastReportedViewportHeight) > 4.0 && visSize.height > 80
        if widthChanged || heightChanged {
            if visSize.width > 50 { lastReportedViewportWidth = visSize.width }
            if visSize.height > 80 { lastReportedViewportHeight = visSize.height }
            let reportedSize = CGSize(
                width: max(lastReportedViewportWidth, visSize.width),
                height: max(lastReportedViewportHeight, visSize.height)
            )
            Task { @MainActor [weak self] in
                if widthChanged {
                    self?.onViewportWidthChange?(reportedSize.width)
                }
                self?.onViewportSizeChange?(reportedSize)
            }
        }
    }

    // MARK: - MTKViewDelegate

    public func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    public func draw(in view: MTKView) {
        guard let renderer = metalRenderer else { return }
        let vis = scrollView.contentView.bounds
        guard vis.width > 1, vis.height > TimelineLayout.rulerHeight + 2 else { return }

        let waveTopY = Double(vis.minY + TimelineLayout.rulerHeight)
        MetalWaveformRenderer.buildVisibleBars(
            into: &scratchBars,
            snapshot: canvas.snapshot,
            rowByTrack: canvas.derived.rowByTrack,
            mipmaps: canvas.mipmaps,
            pixelsPerSecond: Double(canvas.pixelsPerSecond),
            leftPadding: Double(TimelineLayout.leftPadding),
            visibleMinX: Double(vis.minX),
            visibleMaxX: Double(vis.maxX),
            visibleMinY: waveTopY,
            visibleMaxY: Double(vis.maxY)
        )
        renderer.render(into: view, bars: scratchBars, viewportSize: view.bounds.size)
    }
}

// MARK: - Synchronous AppKit Track Header Column (NO M/S playback buttons)

final class ReadOnlyTrackHeaderNSView: NSView, NSViewToolTipOwner {
    var rows: [TimelineTrackRow] = []
    var dividerY: CGFloat? = nil
    var scrollY: CGFloat = 0
    var isSyncing: Bool = false
    var lockedTrackIds: Set<UInt32> = []
    var onToggleScratchMute: ((UInt32) -> Void)?
    var onToggleTrackLock: ((UInt32) -> Void)?
    weak var targetScrollView: NSScrollView?

    private static let truncatingStyle: NSParagraphStyle = {
        let p = NSMutableParagraphStyle()
        p.lineBreakMode = .byTruncatingTail
        return p
    }()

    private static let centeredStyle: NSParagraphStyle = {
        let p = NSMutableParagraphStyle()
        p.alignment = .center
        return p
    }()

    private static let sectionAttrs: [NSAttributedString.Key: Any] = [
        .font: DesignTokens.Typography.trackHeaderSectionFont,
        .foregroundColor: NSColor(calibratedWhite: 0.62, alpha: 1.0),
    ]

    private static let badgeAttrs: [NSAttributedString.Key: Any] = [
        .font: DesignTokens.Typography.trackHeaderBadgeFont,
        .foregroundColor: NSColor(calibratedWhite: 0.94, alpha: 1.0),
        .paragraphStyle: centeredStyle,
    ]

    private static let titleAttrs: [NSAttributedString.Key: Any] = [
        .font: DesignTokens.Typography.trackHeaderTitleFont,
        .foregroundColor: NSColor(calibratedWhite: 0.92, alpha: 1.0),
        .paragraphStyle: truncatingStyle,
    ]

    private static let metaAttrs: [NSAttributedString.Key: Any] = [
        .font: DesignTokens.Typography.trackHeaderMetaFont,
        .foregroundColor: NSColor(calibratedWhite: 0.58, alpha: 1.0),
        .paragraphStyle: truncatingStyle,
    ]

    private static func makeSymbol(_ name: String, accessibility: String, color: NSColor) -> NSImage? {
        let base = NSImage.SymbolConfiguration(pointSize: 11, weight: .medium)
        let palette = NSImage.SymbolConfiguration(paletteColors: [color])
        return NSImage(systemSymbolName: name, accessibilityDescription: accessibility)?
            .withSymbolConfiguration(base.applying(palette))
    }

    private static let speakerMutedImage = makeSymbol(
        "speaker.slash.fill",
        accessibility: "Camera scratch audio muted on export",
        color: NSColor(calibratedRed: 0.96, green: 0.62, blue: 0.20, alpha: 1.0)
    )
    private static let speakerMutedDimImage = makeSymbol(
        "speaker.slash.fill",
        accessibility: "Camera scratch audio muted on export",
        color: NSColor(calibratedRed: 0.96, green: 0.62, blue: 0.20, alpha: 0.45)
    )
    private static let speakerActiveImage = makeSymbol(
        "speaker.wave.2",
        accessibility: "Camera scratch audio enabled on export",
        color: NSColor(calibratedWhite: 0.60, alpha: 0.90)
    )
    private static let speakerActiveDimImage = makeSymbol(
        "speaker.wave.2",
        accessibility: "Camera scratch audio enabled on export",
        color: NSColor(calibratedWhite: 0.60, alpha: 0.35)
    )
    private static let trackLockedImage = makeSymbol(
        "lock.fill",
        accessibility: "Track locked as sync anchor",
        color: NSColor(calibratedRed: 0.88, green: 0.34, blue: 0.38, alpha: 1.0)
    )
    private static let trackUnlockedImage = makeSymbol(
        "lock.open",
        accessibility: "Lock all clips on track as sync anchor",
        color: NSColor(calibratedWhite: 0.48, alpha: 0.85)
    )
    private static let trackLockDimImage = makeSymbol(
        "lock",
        accessibility: "Track lock disabled while syncing",
        color: NSColor(calibratedWhite: 0.45, alpha: 0.35)
    )

    private var tooltipTag: NSView.ToolTipTag?
    var onTrackContextAction: ((TimelineTrackContextAction) -> Void)?
    var onDropURLsOnTrack: (([URL], UInt32) -> Void)?
    private var contextMenuTrackId: UInt32?
    private var dragHoverTrackId: UInt32?

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        registerForDraggedTypes([.fileURL])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        if let tag = tooltipTag {
            removeToolTip(tag)
        }
        tooltipTag = addToolTip(bounds, owner: self, userData: nil)
    }

    override func scrollWheel(with event: NSEvent) {
        targetScrollView?.scrollWheel(with: event)
    }

    override func mouseDown(with event: NSEvent) {
        guard !isSyncing else { return }
        let pt = convert(event.locationInWindow, from: nil)
        guard pt.y > TimelineLayout.rulerHeight else { return }
        if let row = hitTestLockButtonRow(at: pt) {
            onToggleTrackLock?(row.id)
        } else if let row = hitTestMuteButtonRow(at: pt) {
            onToggleScratchMute?(row.id)
        }
    }

    private func hitTestTrackRow(at pt: NSPoint) -> TimelineTrackRow? {
        guard pt.y > TimelineLayout.rulerHeight else { return nil }
        for row in rows {
            let rowRect = CGRect(x: 0, y: row.y - scrollY, width: bounds.width, height: row.height)
            if rowRect.contains(pt) {
                return row
            }
        }
        return nil
    }

    // MARK: - Drag & Drop onto Specific Track Header (e.g. Card 2 -> Cam A)

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        return updateDragHover(sender)
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        return updateDragHover(sender)
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        if dragHoverTrackId != nil {
            dragHoverTrackId = nil
            needsDisplay = true
        }
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let targetId = dragHoverTrackId
        dragHoverTrackId = nil
        needsDisplay = true
        guard !isSyncing, let trackId = targetId else { return false }
        let urls = (sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [
            .urlReadingFileURLsOnly: true
        ]) as? [URL]) ?? []
        guard !urls.isEmpty else { return false }
        onDropURLsOnTrack?(urls, trackId)
        return true
    }

    private func updateDragHover(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard !isSyncing else { return [] }
        let pt = convert(sender.draggingLocation, from: nil)
        let hovered = hitTestTrackRow(at: pt)?.id
        if hovered != dragHoverTrackId {
            dragHoverTrackId = hovered
            needsDisplay = true
        }
        return hovered != nil ? .copy : []
    }

    // MARK: - Track Header Right-Click Context Menu

    override func menu(for event: NSEvent) -> NSMenu? {
        guard !isSyncing else { return nil }
        let pt = convert(event.locationInWindow, from: nil)
        guard let row = hitTestTrackRow(at: pt) else { return nil }
        contextMenuTrackId = row.id

        let menu = NSMenu()

        let renameItem = NSMenuItem(title: "Rename Track...", action: #selector(ctxRenameTrack), keyEquivalent: "")
        renameItem.target = self
        menu.addItem(renameItem)

        let addMediaItem = NSMenuItem(title: "Add Media to Track...", action: #selector(ctxAddMediaToTrack), keyEquivalent: "")
        addMediaItem.target = self
        menu.addItem(addMediaItem)

        let mergeTargets = rows.filter { $0.id != row.id && $0.track.kind == row.track.kind }
        if !mergeTargets.isEmpty {
            let mergeParent = NSMenuItem(title: "Merge into Track", action: nil, keyEquivalent: "")
            let sub = NSMenu()
            for target in mergeTargets {
                let item = NSMenuItem(
                    title: "\(target.badge)  \(target.track.name)",
                    action: #selector(ctxMergeTrack(_:)),
                    keyEquivalent: ""
                )
                item.target = self
                item.representedObject = NSNumber(value: target.id)
                sub.addItem(item)
            }
            mergeParent.submenu = sub
            menu.addItem(mergeParent)
        }

        menu.addItem(.separator())

        let isLocked = lockedTrackIds.contains(row.id)
        let lockItem = NSMenuItem(
            title: isLocked ? "Unlock Track" : "Lock Track as Sync Anchor",
            action: #selector(ctxToggleTrackLock),
            keyEquivalent: ""
        )
        lockItem.target = self
        menu.addItem(lockItem)

        menu.addItem(.separator())

        let removeItem = NSMenuItem(title: "Remove Track", action: #selector(ctxRemoveTrack), keyEquivalent: "")
        removeItem.target = self
        menu.addItem(removeItem)

        return menu
    }

    @objc private func ctxRenameTrack() {
        guard let tid = contextMenuTrackId,
              let row = rows.first(where: { $0.id == tid })
        else { return }
        onTrackContextAction?(.rename(trackId: tid, currentName: row.track.name))
    }

    @objc private func ctxAddMediaToTrack() {
        guard let tid = contextMenuTrackId else { return }
        onTrackContextAction?(.addMedia(trackId: tid))
    }

    @objc private func ctxMergeTrack(_ sender: NSMenuItem) {
        guard let srcTid = contextMenuTrackId,
              let num = sender.representedObject as? NSNumber
        else { return }
        onTrackContextAction?(.mergeInto(sourceTrackId: srcTid, targetTrackId: num.uint32Value))
    }

    @objc private func ctxToggleTrackLock() {
        guard let tid = contextMenuTrackId else { return }
        onTrackContextAction?(.toggleLock(trackId: tid))
    }

    @objc private func ctxRemoveTrack() {
        guard let tid = contextMenuTrackId else { return }
        onTrackContextAction?(.removeTrack(trackId: tid))
    }

    func view(
        _ view: NSView,
        stringForToolTip tag: NSView.ToolTipTag,
        point: NSPoint,
        userData data: UnsafeMutableRawPointer?
    ) -> String {
        guard point.y > TimelineLayout.rulerHeight else { return "" }
        if let row = hitTestLockButtonRow(at: point) {
            return lockedTrackIds.contains(row.id)
                ? "Track locked as sync anchor (click to unlock)"
                : "Lock track clips as sync anchor"
        }
        if let row = hitTestMuteButtonRow(at: point) {
            return row.track.muteScratchAudioOnExport
                ? "Camera scratch audio muted on export (click to unmute)"
                : "Mute camera scratch audio on export"
        }
        return ""
    }

    private func lockButtonRect(for row: TimelineTrackRow) -> CGRect {
        let rowTop = row.y - scrollY
        let btnSize: CGFloat = 20
        let rightOffset: CGFloat = row.track.kind == .camera ? 30 : 8
        return CGRect(
            x: bounds.width - btnSize - rightOffset,
            y: rowTop + (row.height - btnSize) * 0.5,
            width: btnSize,
            height: btnSize
        )
    }

    private func muteButtonRect(for row: TimelineTrackRow) -> CGRect {
        let rowTop = row.y - scrollY
        let btnSize: CGFloat = 20
        return CGRect(
            x: bounds.width - btnSize - 6,
            y: rowTop + (row.height - btnSize) * 0.5,
            width: btnSize,
            height: btnSize
        )
    }

    private func hitTestLockButtonRow(at pt: NSPoint) -> TimelineTrackRow? {
        for row in rows {
            if lockButtonRect(for: row).insetBy(dx: -2, dy: -2).contains(pt) {
                return row
            }
        }
        return nil
    }

    private func hitTestMuteButtonRow(at pt: NSPoint) -> TimelineTrackRow? {
        for row in rows where row.track.kind == .camera {
            if muteButtonRect(for: row).insetBy(dx: -2, dy: -2).contains(pt) {
                return row
            }
        }
        return nil
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }

        ctx.setFillColor(DesignTokens.Colors.timelineHeaderBgNS.cgColor)
        ctx.fill(dirtyRect)

        // Clipped scrollable track header list below ruler
        let contentArea = CGRect(
            x: 0,
            y: TimelineLayout.rulerHeight,
            width: max(0, bounds.width - 1),
            height: max(0, bounds.height - TimelineLayout.rulerHeight)
        )
        ctx.saveGState()
        ctx.clip(to: contentArea)

        for row in rows {
            let rowRect = CGRect(x: 0, y: row.y - scrollY, width: max(0, bounds.width - 1), height: row.height)
            guard rowRect.intersects(dirtyRect) else { continue }

            ctx.setFillColor(DesignTokens.Colors.timelineHeaderRowNS.cgColor)
            ctx.fill(rowRect)
            if dragHoverTrackId == row.id {
                ctx.setFillColor(NSColor(calibratedRed: 0.176, green: 0.482, blue: 0.941, alpha: 0.24).cgColor)
                ctx.fill(rowRect)
                ctx.setStrokeColor(NSColor(calibratedRed: 0.176, green: 0.482, blue: 0.941, alpha: 0.95).cgColor)
                ctx.setLineWidth(2.0)
                ctx.stroke(rowRect.insetBy(dx: 1.0, dy: 1.0))
            }

            // Bottom row divider
            ctx.setStrokeColor(DesignTokens.Colors.timelineLaneSeparatorNS.cgColor)
            ctx.setLineWidth(1.0)
            ctx.move(to: CGPoint(x: 0, y: rowRect.maxY - 0.5))
            ctx.addLine(to: CGPoint(x: rowRect.maxX, y: rowRect.maxY - 0.5))
            ctx.strokePath()

            // DaVinci Resolve-style maroon-red bordered track badge (V1..Vn / A1..Am)
            let badgeW: CGFloat = 28
            let badgeH: CGFloat = 18
            let badgeRect = CGRect(
                x: 8,
                y: rowRect.midY - badgeH * 0.5,
                width: badgeW,
                height: badgeH
            )
            let badgePath = CGPath(roundedRect: badgeRect, cornerWidth: 2.5, cornerHeight: 2.5, transform: nil)
            ctx.setFillColor(DesignTokens.Colors.trackBadgeFillNS.cgColor)
            ctx.addPath(badgePath)
            ctx.fillPath()
            ctx.setStrokeColor(DesignTokens.Colors.trackBadgeBorderNS.cgColor)
            ctx.setLineWidth(1.1)
            ctx.addPath(badgePath)
            ctx.strokePath()
            (row.badge as NSString).draw(
                in: CGRect(x: badgeRect.minX, y: badgeRect.minY + 2.5, width: badgeW, height: 14),
                withAttributes: Self.badgeAttrs
            )

            // Track name + clip count/duration metadata
            let rightReserved: CGFloat = row.track.kind == .camera ? 54 : 32
            let textX = badgeRect.maxX + 8
            let textW = max(10, rowRect.width - textX - rightReserved)
            let titleY = rowRect.midY - 14
            (row.track.name as NSString).draw(
                in: CGRect(x: textX, y: titleY, width: textW, height: 15),
                withAttributes: Self.titleAttrs
            )

            let clipWord = row.clipCount == 1 ? "clip" : "clips"
            let durStr = FrameRateFormatting.formatShortDuration(row.totalDurationSeconds)
            let metaStr = "\(row.clipCount) \(clipWord) • \(durStr)"
            (metaStr as NSString).draw(
                in: CGRect(x: textX, y: titleY + 15, width: textW, height: 13),
                withAttributes: Self.metaAttrs
            )

            // DaVinci-style Track Lock icon (all tracks)
            let isLocked = lockedTrackIds.contains(row.id)
            let lockIcon: NSImage? = isSyncing
                ? Self.trackLockDimImage
                : (isLocked ? Self.trackLockedImage : Self.trackUnlockedImage)
            if let img = lockIcon {
                let btnRect = lockButtonRect(for: row)
                let iconSize = img.size
                let drawRect = CGRect(
                    x: btnRect.midX - iconSize.width * 0.5,
                    y: btnRect.midY - iconSize.height * 0.5,
                    width: iconSize.width,
                    height: iconSize.height
                )
                img.draw(in: drawRect)
            }

            // Per-camera scratch-audio mute-on-export toggle
            if row.track.kind == .camera {
                let isMuted = row.track.muteScratchAudioOnExport
                let icon: NSImage?
                if isMuted {
                    icon = isSyncing ? Self.speakerMutedDimImage : Self.speakerMutedImage
                } else {
                    icon = isSyncing ? Self.speakerActiveDimImage : Self.speakerActiveImage
                }
                if let img = icon {
                    let btnRect = muteButtonRect(for: row)
                    let iconSize = img.size
                    let drawRect = CGRect(
                        x: btnRect.midX - iconSize.width * 0.5,
                        y: btnRect.midY - iconSize.height * 0.5,
                        width: iconSize.width,
                        height: iconSize.height
                    )
                    img.draw(in: drawRect)
                }
            }
        }

        if let divY = dividerY {
            let divBand = CGRect(x: 0, y: divY - 3 - scrollY, width: bounds.width - 1, height: 6)
            ctx.setFillColor(DesignTokens.Colors.timelineDividerBandNS.cgColor)
            ctx.fill(divBand)
        }

        ctx.restoreGState()

        // Sticky top-left corner matching ruler height
        let cornerRect = CGRect(x: 0, y: 0, width: max(0, bounds.width - 1), height: TimelineLayout.rulerHeight)
        ctx.setFillColor(DesignTokens.Colors.timelineRulerNS.cgColor)
        ctx.fill(cornerRect)
        ("TRACKS" as NSString).draw(
            at: CGPoint(x: 10, y: (TimelineLayout.rulerHeight - 12) * 0.5),
            withAttributes: Self.sectionAttrs
        )
        ctx.setStrokeColor(DesignTokens.Colors.timelineRulerBorderNS.cgColor)
        ctx.setLineWidth(1.0)
        ctx.move(to: CGPoint(x: 0, y: TimelineLayout.rulerHeight - 0.5))
        ctx.addLine(to: CGPoint(x: bounds.width, y: TimelineLayout.rulerHeight - 0.5))
        ctx.strokePath()

        // Right column separator
        ctx.setStrokeColor(DesignTokens.Colors.timelineRulerBorderNS.cgColor)
        ctx.move(to: CGPoint(x: bounds.width - 0.5, y: 0))
        ctx.addLine(to: CGPoint(x: bounds.width - 0.5, y: bounds.height))
        ctx.strokePath()
    }
}

// MARK: - Read-Only Color-Coded Timeline Canvas (CoreGraphics Bars + Sticky Ruler)

final class ReadOnlyTimelineCanvasNSView: NSView {
    var snapshot: FfiProjectSnapshot = FfiProjectSnapshot(
        name: "",
        timelineFps: .fps23976,
        tracks: [],
        clips: [],
        islands: [],
        width: nil,
        height: nil,
        startTimecodeSeconds: nil,
        dropFrame: nil,
        audioSampleRate: nil,
        pixelAspectRatio: nil,
        importedFormat: nil,
        importedFormatVersion: nil
    )
    var derived: WorkspaceDerivedStats = WorkspaceDerivedStats.compute(
        snapshot: FfiProjectSnapshot(
            name: "",
            timelineFps: .fps23976,
            tracks: [],
            clips: [],
            islands: [],
            width: nil,
            height: nil,
            startTimecodeSeconds: nil,
            dropFrame: nil,
            audioSampleRate: nil,
            pixelAspectRatio: nil,
            importedFormat: nil,
            importedFormatVersion: nil
        ),
        offlineClipIds: [],
        totalMediaBytes: 0,
        videoTrackHeight: TrackHeightPreset.medium.videoHeight,
        audioTrackHeight: TrackHeightPreset.medium.audioHeight,
        customTrackHeights: [:]
    )
    var mipmaps: [UInt32: FfiWaveformMipmaps] = [:]
    var offlineClipIds: Set<UInt32> = []
    var usesCpuWaveformFallback: Bool = false
    var pixelsPerSecond: CGFloat = 14.0
    var minPixelsPerSecond: CGFloat = 0.002
    var maxPixelsPerSecond: CGFloat = 260.0
    var lastAppliedPps: CGFloat = 14.0
    var pendingZoomAnchor: (seconds: Double, screenOffsetX: CGFloat)? = nil
    var selectedClipId: UInt32? = nil
    var lastScrollRequestId: UUID?

    var onSelectClip: ((UInt32?, Bool) -> Void)?
    var onZoomChange: ((CGFloat) -> Void)?
    var onClipContextAction: ((TimelineClipContextAction) -> Void)?
    var onZoomToFit: (() -> Void)?

    private var contextMenuClipId: UInt32? = nil

    // Cached static text attributes (zero per-frame allocations inside `draw(_:)`)
    private static let truncatingParagraph: NSParagraphStyle = {
        let p = NSMutableParagraphStyle()
        p.lineBreakMode = .byTruncatingTail
        return p
    }()

    private static let rulerLabelAttrs: [NSAttributedString.Key: Any] = [
        .font: DesignTokens.Typography.canvasRulerFont,
        .foregroundColor: DesignTokens.Colors.timelineRulerLabelNS,
    ]

    private static let clipTitleLargeAttrs: [NSAttributedString.Key: Any] = [
        .font: DesignTokens.Typography.canvasClipTitleLarge,
        .foregroundColor: NSColor.white.withAlphaComponent(0.95),
        .paragraphStyle: truncatingParagraph,
    ]

    private static let clipTitleSmallAttrs: [NSAttributedString.Key: Any] = [
        .font: DesignTokens.Typography.canvasClipTitleSmall,
        .foregroundColor: NSColor.white.withAlphaComponent(0.95),
        .paragraphStyle: truncatingParagraph,
    ]

    private static let driftBadgeAttrs: [NSAttributedString.Key: Any] = [
        .font: DesignTokens.Typography.canvasDriftBadgeFont,
        .foregroundColor: NSColor(calibratedRed: 1.0, green: 0.78, blue: 0.34, alpha: 1.0),
    ]

    private static let islandPaletteAttrs: [[NSAttributedString.Key: Any]] = (0..<8).map { idx in
        let grpColor = DesignTokens.Colors.islandNSColor(islandId: UInt32(idx))
        let fg = grpColor.blended(withFraction: 0.45, of: .white) ?? grpColor
        return [
            .font: DesignTokens.Typography.canvasIslandFont,
            .foregroundColor: fg,
            .paragraphStyle: truncatingParagraph,
        ]
    }

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func resizeToFitTimeline(viewportSize: NSSize) {
        let contentWidth = TimelineLayout.leftPadding + CGFloat(derived.timelineDurationSeconds) * pixelsPerSecond + 44.0
        let width = max(viewportSize.width, contentWidth)
        let height = max(max(320, viewportSize.height), derived.totalContentHeight)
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
        ctx.setFillColor(DesignTokens.Colors.timelineCanvasNS.cgColor)
        ctx.fill(dirtyRect)

        // Track lanes
        for row in derived.rows {
            let laneRect = CGRect(x: dirtyRect.minX, y: row.y, width: dirtyRect.width, height: row.height)
            guard laneRect.intersects(dirtyRect) else { continue }
            let baseBg = row.track.kind == .camera
                ? DesignTokens.Colors.timelineCameraLaneNS
                : DesignTokens.Colors.timelineAudioLaneNS
            ctx.setFillColor(baseBg.cgColor)
            ctx.fill(laneRect)

            ctx.setStrokeColor(DesignTokens.Colors.timelineLaneSeparatorNS.cgColor)
            ctx.setLineWidth(1.0)
            ctx.move(to: CGPoint(x: dirtyRect.minX, y: row.y + row.height + 0.5))
            ctx.addLine(to: CGPoint(x: dirtyRect.maxX, y: row.y + row.height + 0.5))
            ctx.strokePath()
        }

        // Video / Audio divider band
        if let divY = derived.dividerY {
            let divBand = CGRect(x: dirtyRect.minX, y: divY - 3, width: dirtyRect.width, height: 6)
            ctx.setFillColor(DesignTokens.Colors.timelineDividerBandNS.cgColor)
            ctx.fill(divBand)
            ctx.setStrokeColor(DesignTokens.Colors.timelineDividerLineNS.cgColor)
            ctx.setLineWidth(1.0)
            ctx.move(to: CGPoint(x: dirtyRect.minX, y: divY))
            ctx.addLine(to: CGPoint(x: dirtyRect.maxX, y: divY))
            ctx.strokePath()
        }

        let rowByTrack = derived.rowByTrack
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
                drawCpuWaveform: usesCpuWaveformFallback
            )
        }

        // Sticky top timecode ruler + color-coded Sync Group banners (NO playhead!)
        drawStickyRulerAndGroups(ctx: ctx, visibleRect: vis)
    }

    private func drawStickyRulerAndGroups(ctx: CGContext, visibleRect vis: NSRect) {
        let rulerTop = vis.minY
        let rulerRect = CGRect(x: vis.minX, y: rulerTop, width: vis.width, height: TimelineLayout.rulerHeight)
        ctx.setFillColor(DesignTokens.Colors.timelineRulerNS.cgColor)
        ctx.fill(rulerRect)

        ctx.setStrokeColor(DesignTokens.Colors.timelineRulerBorderNS.cgColor)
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
                let grpColor = DesignTokens.Colors.islandNSColor(islandId: island.id)
                ctx.setFillColor(grpColor.withAlphaComponent(0.28).cgColor)
                ctx.fill(band)
                ctx.setFillColor(grpColor.withAlphaComponent(0.95).cgColor)
                ctx.fill(CGRect(x: x, y: band.minY, width: w, height: 2))

                let islandAttrs = Self.islandPaletteAttrs[Int(island.id) % Self.islandPaletteAttrs.count]
                (island.name as NSString).draw(
                    in: CGRect(x: x + 4, y: band.minY + 1, width: max(0, w - 8), height: 11),
                    withAttributes: islandAttrs
                )
            }
        }

        guard pixelsPerSecond.isFinite, pixelsPerSecond > 0.0001, vis.width.isFinite, vis.width > 0 else { return }
        let targetSec = 95.0 / Double(max(pixelsPerSecond, 0.002))
        let intervals: [Double] = [0.25, 0.5, 1, 2, 5, 10, 15, 30, 60, 120, 300, 600, 1800, 3600, 7200, 14400]
        let step = intervals.first(where: { $0 >= targetSec }) ?? 14400.0

        let rawStartSec = floor(Double(vis.minX - TimelineLayout.leftPadding) / Double(pixelsPerSecond) / step) * step
        let rawEndSec = Double(vis.maxX - TimelineLayout.leftPadding) / Double(pixelsPerSecond) + step
        guard rawStartSec.isFinite, rawEndSec.isFinite else { return }
        let startSec = max(0.0, rawStartSec)
        let endSec = min(startSec + step * 500.0, rawEndSec)

        ctx.setStrokeColor(DesignTokens.Colors.timelineRulerTickNS.cgColor)
        ctx.setLineWidth(1.0)

        var t = startSec
        while t <= endSec {
            let x = TimelineLayout.leftPadding + CGFloat(t) * pixelsPerSecond
            ctx.move(to: CGPoint(x: x, y: rulerTop + 12))
            ctx.addLine(to: CGPoint(x: x, y: rulerTop + 19))
            ctx.strokePath()

            let label = formatRulerTime(t) as NSString
            label.draw(at: CGPoint(x: x + 4, y: rulerTop + 2), withAttributes: Self.rulerLabelAttrs)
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
        guard rect.minX.isFinite, rect.minY.isFinite, rect.width.isFinite, rect.height.isFinite,
              rect.width > 0.5, rect.height > 0.5
        else { return }
        let isSelected = (selectedClipId == clip.id)
        let isOffline = offlineClipIds.contains(clip.id)

        let bodyColor = DesignTokens.Colors.clipBodyNSColor(
            for: clip,
            kind: row.track.kind,
            isSelected: isSelected
        )
        let topStripeColor: NSColor
        if isOffline || clip.driftWarning != nil || clip.locked || clip.status == .unmatched {
            topStripeColor = DesignTokens.Colors.statusNSColor(for: clip, isOffline: isOffline)
        } else if let isl = clip.islandId {
            topStripeColor = DesignTokens.Colors.islandNSColor(islandId: isl)
        } else {
            topStripeColor = DesignTokens.Colors.statusNSColor(for: clip, isOffline: false)
        }

        let cr = min(DesignTokens.Radius.clip, rect.width * 0.5, rect.height * 0.5)
        let path = CGPath(
            roundedRect: rect,
            cornerWidth: cr,
            cornerHeight: cr,
            transform: nil
        )
        ctx.saveGState()
        ctx.addPath(path)
        ctx.clip()

        // 100% Opaque Solid DaVinci clip bar fill
        ctx.setFillColor(bodyColor.cgColor)
        ctx.fill(rect)

        // Top 2.5 pt Sync Group / Status accent stripe
        let stripeH: CGFloat = 2.5
        ctx.setFillColor(topStripeColor.cgColor)
        ctx.fill(CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: stripeH))

        // DaVinci-style solid dark bottom filename strip
        let titleBarH: CGFloat = row.height >= 48 ? 18 : 13
        let titleStripY = rect.maxY - titleBarH
        let titleStrip = CGRect(x: rect.minX, y: titleStripY, width: rect.width, height: titleBarH)
        ctx.setFillColor(NSColor(calibratedWhite: 0.05, alpha: 0.36).cgColor)
        ctx.fill(titleStrip)
        // Hairline separating waveform area from bottom title strip
        ctx.setFillColor(NSColor(calibratedWhite: 0.0, alpha: 0.32).cgColor)
        ctx.fill(CGRect(x: rect.minX, y: titleStripY, width: rect.width, height: 1.0))

        if drawCpuWaveform, let mm = mipmaps[clip.id], !mm.levels.isEmpty {
            let waveColor: NSColor = row.track.kind == .camera
                ? NSColor(calibratedRed: 0.74, green: 0.84, blue: 0.92, alpha: 0.50)
                : NSColor(calibratedRed: 0.74, green: 0.88, blue: 0.80, alpha: 0.82)
            drawWaveformCpu(
                ctx: ctx,
                clip: clip,
                mipmaps: mm,
                clipRect: rect,
                topInset: stripeH + 1,
                bottomInset: titleBarH + 1,
                dirtyRect: dirtyRect,
                color: waveColor
            )
        }

        if rect.width >= 26 {
            let titleAttrs = row.height >= 48 ? Self.clipTitleLargeAttrs : Self.clipTitleSmallAttrs
            var label = clip.name
            if clip.locked {
                label = "🔒 " + label
            }
            if isOffline {
                label = "⚠ OFFLINE • " + label
            } else if clip.media.isVfr {
                label = "VFR • " + label
            }

            // Right-aligned amber drift pill badge on bottom strip when clip is wide enough
            var reservedRight: CGFloat = 6
            if let dw = clip.driftWarning, rect.width >= 104, row.height >= 44 {
                let badgeText = String(format: "⚠ %+.0f ppm", dw.ppm) as NSString
                let textSize = badgeText.size(withAttributes: Self.driftBadgeAttrs)
                let pillW = ceil(textSize.width) + 10
                let pillH: CGFloat = 13
                let pillX = rect.maxX - pillW - 4
                let pillY = titleStripY + (titleBarH - pillH) * 0.5
                let pillRect = CGRect(x: pillX, y: pillY, width: pillW, height: pillH)
                let pillCr = min(2.5, pillW * 0.5, pillH * 0.5)
                let pillPath = CGPath(roundedRect: pillRect, cornerWidth: pillCr, cornerHeight: pillCr, transform: nil)
                ctx.setFillColor(NSColor(calibratedRed: 0.96, green: 0.62, blue: 0.18, alpha: 0.25).cgColor)
                ctx.addPath(pillPath)
                ctx.fillPath()
                ctx.setStrokeColor(NSColor(calibratedRed: 0.96, green: 0.62, blue: 0.18, alpha: 0.70).cgColor)
                ctx.setLineWidth(0.75)
                ctx.addPath(pillPath)
                ctx.strokePath()
                badgeText.draw(
                    at: CGPoint(x: pillX + 5, y: pillY + 0.5),
                    withAttributes: Self.driftBadgeAttrs
                )
                reservedRight = pillW + 8
            } else if let dw = clip.driftWarning {
                label += String(format: "  ⚡ %+.1f ppm", dw.ppm)
            }

            let textRect = CGRect(
                x: rect.minX + 5,
                y: titleStripY + (row.height >= 48 ? 2.5 : 1.0),
                width: max(0, rect.width - 5 - reservedRight),
                height: titleBarH - 2
            )
            (label as NSString).draw(in: textRect, withAttributes: titleAttrs)
        }

        ctx.restoreGState()

        // Crisp 1px DaVinci dark border (high-contrast bright border on selection)
        ctx.addPath(path)
        let strokeColor: NSColor
        if isSelected {
            strokeColor = NSColor(calibratedRed: 0.95, green: 0.36, blue: 0.32, alpha: 1.0)
        } else if isOffline {
            strokeColor = NSColor(calibratedRed: 0.94, green: 0.34, blue: 0.32, alpha: 0.95)
        } else {
            strokeColor = NSColor(calibratedWhite: 0.06, alpha: 0.95)
        }
        ctx.setStrokeColor(strokeColor.cgColor)
        ctx.setLineWidth(isSelected ? 1.8 : 1.0)
        ctx.strokePath()
    }

    private func drawWaveformCpu(
        ctx: CGContext,
        clip: FfiClip,
        mipmaps: FfiWaveformMipmaps,
        clipRect: CGRect,
        topInset: CGFloat,
        bottomInset: CGFloat,
        dirtyRect: NSRect,
        color: NSColor
    ) {
        guard mipmaps.sampleRate > 0, pixelsPerSecond.isFinite, pixelsPerSecond > 0.0001,
              let level = TimelineLayout.selectMipmapLevel(in: mipmaps, pixelsPerSecond: Double(pixelsPerSecond)),
              level.samplesPerBucket > 0
        else {
            return
        }
        let bucketCount = min(level.mins.count, level.maxs.count)
        guard bucketCount > 0 else { return }

        let waveTop = clipRect.minY + topInset
        let waveHeight = max(6, clipRect.height - topInset - bottomInset)
        let midY = waveTop + waveHeight * 0.5
        let halfH = waveHeight * 0.45

        let visMinX = max(clipRect.minX, dirtyRect.minX)
        let visMaxX = min(clipRect.maxX, dirtyRect.maxX)
        let bucketSec = Double(level.samplesPerBucket) / Double(mipmaps.sampleRate)
        guard bucketSec.isFinite, bucketSec > 0, visMinX.isFinite, visMaxX.isFinite, visMaxX >= visMinX else { return }

        ctx.setStrokeColor(color.cgColor)
        ctx.setLineWidth(1.0)
        ctx.beginPath()

        var x = floor(visMinX)
        while x <= visMaxX {
            let localSec = clip.sourceInSeconds + Double(x - clipRect.minX) / Double(pixelsPerSecond)
            let rawIdx = localSec / bucketSec
            if rawIdx.isFinite, rawIdx >= 0, rawIdx < Double(bucketCount) {
                let bIdx = Int(rawIdx)
                let rawMin = level.mins[bIdx]
                let rawMax = level.maxs[bIdx]
                let lo = CGFloat(rawMin.isFinite ? max(-1.0, min(1.0, rawMin)) : 0.0)
                let hi = CGFloat(rawMax.isFinite ? max(-1.0, min(1.0, rawMax)) : 0.0)
                ctx.move(to: CGPoint(x: x + 0.5, y: midY - hi * halfH))
                ctx.addLine(to: CGPoint(x: x + 0.5, y: midY - lo * halfH))
            }
            x += 1.0
        }
        ctx.strokePath()
    }

    private func rectForClip(_ clip: FfiClip, row: TimelineTrackRow) -> CGRect {
        let safeOff = clip.timelineOffsetSeconds.isFinite ? clip.timelineOffsetSeconds : 0.0
        let safeDur = clip.activeDurationSeconds.isFinite ? max(0.0, clip.activeDurationSeconds) : 0.0
        let x = TimelineLayout.leftPadding + CGFloat(safeOff) * pixelsPerSecond
        let w = max(6, CGFloat(safeDur) * pixelsPerSecond)
        return CGRect(x: x, y: row.y + 1, width: w, height: max(12, row.height - 2))
    }

    private func hitTestClip(at pt: NSPoint) -> FfiClip? {
        let rowByTrack = derived.rowByTrack
        for clip in snapshot.clips.reversed() {
            guard let row = rowByTrack[clip.trackId] else { continue }
            if rectForClip(clip, row: row).contains(pt) {
                return clip
            }
        }
        return nil
    }

    // MARK: - Click Inspection, Delete Key & Context Menu

    override var acceptsFirstResponder: Bool { true }

    override func keyDown(with event: NSEvent) {
        // Delete (51) or Forward Delete (117) removes the selected clip cleanly
        if (event.keyCode == 51 || event.keyCode == 117), let cid = selectedClipId {
            onClipContextAction?(.removeClip(cid))
            return
        }
        super.keyDown(with: event)
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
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

            let lockTitle = clip.locked ? "Unlock Clip" : "Lock Clip as Sync Anchor"
            let lockItem = NSMenuItem(title: lockTitle, action: #selector(ctxToggleLock), keyEquivalent: "")
            lockItem.target = self
            menu.addItem(lockItem)

            menu.addItem(.separator())

            let revealItem = NSMenuItem(title: "Reveal in Finder", action: #selector(ctxRevealInFinder), keyEquivalent: "")
            revealItem.target = self
            menu.addItem(revealItem)

            menu.addItem(.separator())

            let removeItem = NSMenuItem(title: "Remove Clip", action: #selector(ctxRemoveClip), keyEquivalent: "")
            removeItem.target = self
            menu.addItem(removeItem)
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

    @objc private func ctxToggleLock() {
        guard let cid = contextMenuClipId else { return }
        onClipContextAction?(.toggleLock(cid))
    }

    @objc private func ctxRevealInFinder() {
        guard let cid = contextMenuClipId else { return }
        onClipContextAction?(.revealInFinder(cid))
    }

    @objc private func ctxRemoveClip() {
        guard let cid = contextMenuClipId else { return }
        onClipContextAction?(.removeClip(cid))
    }

    @objc private func ctxZoomToFit() {
        onZoomToFit?()
    }

    private func formatRulerTime(_ sec: Double) -> String {
        guard sec.isFinite else { return "00:00" }
        let clamped = max(0.0, min(864_000.0, sec))
        let total = Int(clamped.rounded())
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%02d:%02d", m, s)
    }
}
