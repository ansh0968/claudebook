import PencilKit
import SwiftUI
import UIKit

/// Where each page sits in the continuous scroll, in page units (one unit is one server coordinate).
enum NotebookLayout {
    static let gap: CGFloat = 28
    static let pitch = PageGeometry.height + gap

    static func offset(_ i: Int) -> CGFloat { CGFloat(i) * pitch }

    static func height(pages: Int) -> CGFloat { max(PageGeometry.height, CGFloat(pages) * pitch - gap) }

    /// The page under a y position; the gap after a page counts as that page.
    static func index(forY y: CGFloat, count: Int) -> Int {
        min(max(0, count - 1), max(0, Int(floor(y / pitch))))
    }

    /// The page a stroke belongs to: whichever page its middle is nearest, so ink in a gap is split down the middle.
    static func page(forStrokeAt y: CGFloat, count: Int) -> Int {
        index(forY: y + gap / 2, count: count)
    }

    /// The viewport's center determines the active page, so keep a search match at that center.
    static func centeredTop(for region: PageRegion, onPage index: Int, viewportHeight: CGFloat, insetTop: CGFloat) -> CGFloat {
        let center = min(PageGeometry.height - 1, max(0, CGFloat(region.y + region.h / 2)))
        return offset(index) + center - viewportHeight / 2 + insetTop
    }

    /// A selection belongs to the page where the drag began. Clip at its edges, including page gaps.
    static func region(from start: CGPoint, to end: CGPoint, count: Int) -> (Int, PageRegion)? {
        guard count > 0, PageGeometry.rect.contains(CGPoint(x: start.x, y: start.y.truncatingRemainder(dividingBy: pitch))), start.y >= 0 else { return nil }
        let index = Int(floor(start.y / pitch))
        guard index < count else { return nil }
        let page = CGRect(x: 0, y: offset(index), width: PageGeometry.width, height: PageGeometry.height)
        let drag = CGRect(x: min(start.x, end.x), y: min(start.y, end.y),
                          width: abs(end.x - start.x), height: abs(end.y - start.y))
        let clipped = drag.intersection(page)
        guard !clipped.isNull, clipped.width >= 15, clipped.height >= 15 else { return nil }
        return (index, PageRegion(x: Double(clipped.minX), y: Double(clipped.minY - page.minY),
                                  w: Double(clipped.width), h: Double(clipped.height)))
    }
}

/// Lets only its controls take touches; PencilKit still receives ink and scroll gestures elsewhere.
final class ControlOverlay: UIView {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard !isHidden, alpha > 0.01, isUserInteractionEnabled, bounds.contains(point) else { return nil }
        for child in subviews.reversed() {
            let target = child.hitTest(convert(point, to: child), with: event)
            if let target { return target }
        }
        return nil
    }

    /// Subviews with this tag are accessibility containers (the hint pad) rather than single elements.
    static let containerTag = 7_341

    func refreshAccessibilityElements() {
        isAccessibilityElement = false
        accessibilityElements = isHidden ? [] : subviews.filter {
            ($0.isAccessibilityElement || $0.tag == Self.containerTag) && !$0.isHidden && $0.alpha > 0.01 && $0.frame.intersects(bounds)
        }
    }
}

final class RegionSelectionView: UIView {
    var onFinish: ((CGPoint, CGPoint) -> Void)?
    var onAccessibleSelect: (() -> Void)?
    private var start: CGPoint?
    private var end: CGPoint?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isMultipleTouchEnabled = false
        accessibilityLabel = "Drag to select a question for Claude"
        accessibilityIdentifier = "doubt.selection"
        isAccessibilityElement = true
        accessibilityTraits = .button
        accessibilityHint = "Double tap to mark the visible part of the current page"
    }
    required init?(coder: NSCoder) { fatalError() }

    override func accessibilityActivate() -> Bool {
        guard let onAccessibleSelect else { return false }
        onAccessibleSelect()
        return true
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let point = touches.first?.location(in: self) else { return }
        start = point; end = point; setNeedsDisplay()
    }
    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        end = touches.first?.location(in: self); setNeedsDisplay()
    }
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let start, let end = touches.first?.location(in: self) else { return }
        self.start = nil; self.end = nil; setNeedsDisplay()
        onFinish?(start, end)
    }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        start = nil; end = nil; setNeedsDisplay()
    }
    override func draw(_ rect: CGRect) {
        guard let start, let end, let ctx = UIGraphicsGetCurrentContext() else { return }
        let selected = CGRect(x: min(start.x, end.x), y: min(start.y, end.y),
                              width: abs(end.x - start.x), height: abs(end.y - start.y))
        ctx.setFillColor(Theme.claudeOrange.withAlphaComponent(0.12).cgColor)
        ctx.fill(selected)
        ctx.setStrokeColor(Theme.claudeOrange.cgColor)
        ctx.setLineWidth(2)
        ctx.setLineDash(phase: 0, lengths: [7, 5])
        ctx.stroke(selected)
    }
}

/// The whole notebook as one vertical scroll, like GoodNotes or Notes.
///
/// One PKCanvasView spans every page and is itself the zooming scroll view, so PencilKit keeps ink crisp
/// at any zoom. Its drawing coordinates are notebook coordinates: page i occupies y = offset(i) ..< offset(i) + 1414.
/// Each page's ink is stored separately in that page's own coordinates (what the server and Claude use),
/// and split back out of the canvas after every edit. Paper sits under the ink and Claude's layer over it,
/// as tiled views that exist only for pages near the screen.
final class NotebookCanvasController: UIViewController, PKCanvasViewDelegate, PKToolPickerObserver {
    let canvas = InkCanvasView()
    let toolPicker = PKToolPicker()
    private let paperContainer = UIView()
    private let claudeContainer = UIView()
    private let hintOverlay = ControlOverlay()
    private lazy var webBlocks = WebBlockOverlay(owner: self)
    private var hintButtons: [String: UIButton] = [:]
    /// Each hint chip's tap target in overlay coordinates, by "pageId:itemId".
    private var hintChips: [String: CGRect] = [:]
    private var hintPad: (key: String, host: UIHostingController<HintPad>)?
    private let padDismissTap = UITapGestureRecognizer()
    /// When this iPad last changed Claude's layer itself, so the editor doesn't announce it as Claude writing.
    var lastLocalLayerChange = Date.distantPast
    private var selectionOverlay: RegionSelectionView?
    private let footer = UILabel()
    /// Hold-to-snap shapes and their edit handles.
    let shapes = ShapeSnapper()
    let scribbleEraser = ScribbleEraser()
    let pencilDoubleTap = PencilDoubleTapInteraction()
    let touchUndo = TouchUndoGestures()
    private let canvasUndoManager = UndoManager()

    override var undoManager: UndoManager? { canvasUndoManager }

    private(set) var notebookId: String?
    private(set) var pages: [Page] = []
    private(set) var currentIndex = 0
    /// Ink per page id, in page coordinates.
    private var drawings: [String: PKDrawing] = [:]
    private var fingerprints: [String: Int] = [:]
    private var onScreen: [String: (paper: PaperView, claude: ClaudeLayerView)] = [:]
    private var commitTask: Task<Void, Never>?
    private var canvasSettledTask: Task<Void, Never>?
    private var usingCanvasTool = false
    /// A save came due while the Pencil was down; do it once the stroke ends.
    private var commitAfterStroke = false
    private var deferredNotebook: Notebook?
    private var deferredDeletedPageIds: Set<String> = []
    private var deferredRevealPageId: String?
    private var deferredPageCommand: (() -> Void)?
    private var restoringPageIds: Set<String> = []
    private var deferredBackups: [String: PKDrawing] = [:]
    private var uploadTask: Task<Void, Never>?
    private var uploading = false
    private var uploadsPaused = false
    private var unsavedDrawingIds = Set<String>()
    private var viewTask: Task<Void, Never>?
    private var viewReportingEnabled = false
    private var wantsToolPicker = true
    private var loading = false
    private var lastWidth: CGFloat = 0
    private var pendingScroll: CGFloat?
    private var pendingRegion: (pageIndex: Int, region: PageRegion)?
    private var pullArmed = false
    private(set) var dark = false
    private(set) var invertPDFs = true

    var onSyncState: ((String) -> Void)?
    var onPageChange: ((Int) -> Void)?
    var onToolPickerVisibilityChange: ((Bool) -> Void)?
    var onPullToAdd: (() -> Void)?
    var onDoubtRegion: ((String, PageRegion) -> Void)?
    var onDoubtsChange: ((String, [Doubt]) -> Void)?
    var onHintError: ((String) -> Void)?
    var onSelectionError: (() -> Void)?
    var backupDrawingLoader: (@Sendable (String) async throws -> Data?)?

    /// True while RoughDrawer's crop selection overlay is active, hiding the PencilKit tool picker.
    var externalSelectionActive = false {
        didSet {
            guard oldValue != externalSelectionActive else { return }
            applyToolPickerVisibility()
        }
    }

    private static let footerInset: CGFloat = 140
    private static let pullDistance: CGFloat = 70
    private static let inkCommitDelay: Duration = .milliseconds(350)
    /// Saving splits the whole notebook's ink into pages, so wait for a real pause in writing.
    private static let saveDelay: Duration = .milliseconds(600)
    private static let doubleTapToolGuardWindow: TimeInterval = 0.08

    private(set) var trackedTool: PKTool = PKInkingTool(.pen, color: .black, width: 3)
    private var toolBeforeLastChange: PKTool?
    private var lastToolChangeUptime: TimeInterval?
    private var lastDoubleTapUptime: TimeInterval?
    private var toolAtLastDoubleTap: PKTool?
    private var restoringTool = false

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = Theme.desk

        canvas.translatesAutoresizingMaskIntoConstraints = false
        canvas.backgroundColor = .clear
        canvas.isOpaque = false
        canvas.drawingPolicy = .pencilOnly
        canvas.delegate = self
        let initialTool = PKInkingTool(.pen, color: .black, width: 3)
        trackedTool = initialTool
        canvas.tool = initialTool
        canvas.showsHorizontalScrollIndicator = false
        canvas.contentInsetAdjustmentBehavior = .never
        canvas.alwaysBounceVertical = true
        canvas.bouncesZoom = true
        view.addSubview(canvas)
        NSLayoutConstraint.activate([
            canvas.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            canvas.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            canvas.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            canvas.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])

        // Paper and Claude's tiled ink live in notebook coordinates and never take touches.
        for container in [paperContainer, claudeContainer] {
            container.backgroundColor = .clear
            container.isUserInteractionEnabled = false
        }
        canvas.insertSubview(paperContainer, at: 0)
        canvas.addSubview(claudeContainer)

        // PencilKit owns its accessibility tree. Keep real hint controls beside the canvas so both
        // VoiceOver and touch can reach them, converting their positions into viewport coordinates.
        hintOverlay.translatesAutoresizingMaskIntoConstraints = false
        hintOverlay.backgroundColor = .clear
        hintOverlay.clipsToBounds = true
        view.addSubview(hintOverlay)
        NSLayoutConstraint.activate([
            hintOverlay.topAnchor.constraint(equalTo: canvas.topAnchor),
            hintOverlay.bottomAnchor.constraint(equalTo: canvas.bottomAnchor),
            hintOverlay.leadingAnchor.constraint(equalTo: canvas.leadingAnchor),
            hintOverlay.trailingAnchor.constraint(equalTo: canvas.trailingAnchor),
        ])
        shapes.attach(to: canvas, in: view)
        shapes.onDragEnded = { [weak self] in self?.canvasInputEnded() }
        scribbleEraser.shouldSuppress = { [weak self] in self?.shapes.hasActiveOrPendingSnap == true }
        scribbleEraser.attach(to: canvas)
        pencilDoubleTap.onDoubleTap = { [weak self] in self?.performPencilDoubleTapUndo() }
        pencilDoubleTap.attach(to: canvas)
        touchUndo.attach(to: canvas)
        canvas.drawingGestureRecognizer.addTarget(self, action: #selector(canvasDrawingGestureChanged(_:)))

        webBlocks.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(webBlocks)
        NSLayoutConstraint.activate([webBlocks.topAnchor.constraint(equalTo: canvas.topAnchor), webBlocks.bottomAnchor.constraint(equalTo: canvas.bottomAnchor), webBlocks.leadingAnchor.constraint(equalTo: canvas.leadingAnchor), webBlocks.trailingAnchor.constraint(equalTo: canvas.trailingAnchor)])

        // A tap anywhere on the page puts an open hint pad away again. Off unless a pad is showing.
        padDismissTap.addTarget(self, action: #selector(dismissHintPadFromTap))
        padDismissTap.cancelsTouchesInView = false
        padDismissTap.delegate = self
        padDismissTap.isEnabled = false
        canvas.addGestureRecognizer(padDismissTap)

        footer.text = "Pull up to add a page"
        footer.font = .preferredFont(forTextStyle: .footnote)
        footer.textColor = .secondaryLabel
        footer.textAlignment = .center
        canvas.addSubview(footer)

        toolPicker.addObserver(canvas)
        toolPicker.addObserver(self)
        syncToolToCanvasesAndPicker(initialTool)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        applyToolPickerVisibility()
        updateHintButtons()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        webBlocks.suspend()
    }

    func toggleToolPicker() {
        wantsToolPicker = !toolPicker.isVisible
        applyToolPickerVisibility()
    }

    /// The rough-work drawer's canvas while it's on screen. The PencilKit palette and the
    /// Pencil-only setting follow it, and the notebook canvas gets the palette back when it goes.
    weak var roughCanvas: PKCanvasView? {
        didSet {
            guard oldValue !== roughCanvas else { return }
            if let oldValue { toolPicker.removeObserver(oldValue) }
            if let rough = roughCanvas {
                rough.drawingPolicy = canvas.drawingPolicy
                rough.tool = trackedTool
                toolPicker.addObserver(rough)
            }
            applyToolPickerVisibility()
        }
    }

    private func applyToolPickerVisibility() {
        let selecting = selectionOverlay != nil || externalSelectionActive
        let visible = wantsToolPicker && !selecting
        let target: PKCanvasView = roughCanvas ?? canvas
        let wasRestoring = restoringTool
        restoringTool = true
        defer { restoringTool = wasRestoring }
        toolPicker.selectedTool = trackedTool
        toolPicker.setVisible(visible, forFirstResponder: target)
        if !selecting { target.becomeFirstResponder() }
        canvas.tool = trackedTool
        roughCanvas?.tool = trackedTool
        onToolPickerVisibilityChange?(toolPicker.isVisible)
    }

    func toolPickerVisibilityDidChange(_ toolPicker: PKToolPicker) {
        onToolPickerVisibilityChange?(toolPicker.isVisible)
    }

    private static func toolsMatch(_ a: PKTool, _ b: PKTool) -> Bool {
        if let ia = a as? PKInkingTool, let ib = b as? PKInkingTool {
            return ia == ib
        }
        if let ea = a as? PKEraserTool, let eb = b as? PKEraserTool {
            return ea == eb
        }
        if let la = a as? PKLassoTool, let lb = b as? PKLassoTool {
            return la == lb
        }
        return false
    }

    private func syncToolToCanvasesAndPicker(_ tool: PKTool) {
        let wasRestoring = restoringTool
        restoringTool = true
        defer { restoringTool = wasRestoring }
        toolPicker.selectedTool = tool
        canvas.tool = tool
        roughCanvas?.tool = tool
    }

    func toolPickerSelectedToolDidChange(_ toolPicker: PKToolPicker) {
        handleToolPickerSelectedToolChange(toolPicker.selectedTool)
    }

    func handleToolPickerSelectedToolChange(_ newTool: PKTool) {
        guard !restoringTool else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if pencilDoubleTapUndo,
           let tapTime = lastDoubleTapUptime,
           now - tapTime <= Self.doubleTapToolGuardWindow {
            restoreSelectedTool(toolAtLastDoubleTap ?? trackedTool)
            return
        }
        if !Self.toolsMatch(newTool, trackedTool) {
            toolBeforeLastChange = trackedTool
            lastToolChangeUptime = now
        }
        trackedTool = newTool
        syncToolToCanvasesAndPicker(newTool)
    }

    func restoreSelectedTool(_ tool: PKTool) {
        trackedTool = tool
        toolBeforeLastChange = nil
        lastToolChangeUptime = nil
        toolAtLastDoubleTap = tool
        syncToolToCanvasesAndPicker(tool)
    }

    func noteCanvasInkActivity(activeTool: PKTool? = nil) {
        if let activeTool { trackedTool = activeTool }
        toolBeforeLastChange = nil
        lastToolChangeUptime = nil
    }

    func performPencilDoubleTapUndo(on targetOverride: PKCanvasView? = nil) {
        guard pencilDoubleTapUndo else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if let changeTime = lastToolChangeUptime,
           now - changeTime <= Self.doubleTapToolGuardWindow,
           let previous = toolBeforeLastChange {
            restoreSelectedTool(previous)
        } else {
            toolAtLastDoubleTap = trackedTool
        }
        lastDoubleTapUptime = now
        let target = targetOverride ?? roughCanvas ?? canvas
        target.undoManager?.undo()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        updateHintButtons()
        let width = canvas.bounds.width
        guard width > 0, width != lastWidth else { return }
        // Fit the page to the width; allow zooming in 5x from there. Keep the same spot on screen on rotation.
        let fit = width / PageGeometry.width
        let top = lastWidth > 0 ? topY : nil
        let relative = lastWidth > 0 ? canvas.zoomScale / (lastWidth / PageGeometry.width) : 1
        lastWidth = width
        canvas.minimumZoomScale = fit
        canvas.maximumZoomScale = fit * 5
        canvas.zoomScale = fit * max(1, relative)
        layoutContent()
        if let top { scroll(toY: top, animated: false) }
        applyPendingScroll()
    }

    // MARK: Layout

    /// The notebook y (page units) at the top of the screen.
    private var topY: CGFloat { (canvas.contentOffset.y + canvas.adjustedContentInset.top) / canvas.zoomScale }

    private func layoutContent() {
        let s = canvas.zoomScale
        let size = CGSize(width: PageGeometry.width * s, height: NotebookLayout.height(pages: pages.count) * s)
        canvas.contentSize = size
        // Center horizontally when zoomed out past the width (e.g. during a pinch bounce).
        let side = max(0, (canvas.bounds.width - size.width) / 2)
        canvas.contentInset = UIEdgeInsets(top: 16, left: side, bottom: Self.footerInset, right: side)
        paperContainer.frame = CGRect(origin: .zero, size: size)
        claudeContainer.frame = CGRect(origin: .zero, size: size)
        footer.frame = CGRect(x: 0, y: size.height + 36, width: size.width, height: 24)
        shapes.layoutContent(size: size)
        updateVisiblePages()
    }

    /// Only pages on or next to the screen get paper and Claude views; the rest are released.
    private func updateVisiblePages() {
        guard !pages.isEmpty, canvas.zoomScale > 0 else { return }
        let s = canvas.zoomScale
        let top = canvas.contentOffset.y / s, bottom = (canvas.contentOffset.y + canvas.bounds.height) / s
        let first = max(0, NotebookLayout.index(forY: top, count: pages.count) - 1)
        let last = min(pages.count - 1, NotebookLayout.index(forY: bottom, count: pages.count) + 1)
        var keep = Set<String>()
        for i in first...last {
            let page = pages[i]
            keep.insert(page.id)
            let views = onScreen[page.id] ?? makeViews(for: page)
            for v in [views.paper, views.claude] as [UIView] {
                v.bounds = PageGeometry.rect
                v.transform = CGAffineTransform(scaleX: s, y: s)
                v.center = CGPoint(x: PageGeometry.width / 2 * s, y: (NotebookLayout.offset(i) + PageGeometry.height / 2) * s)
            }
        }
        for (id, views) in onScreen where !keep.contains(id) {
            views.paper.removeFromSuperview()
            views.claude.removeFromSuperview()
            onScreen[id] = nil
        }
        updateHintButtons()
        shapes.layoutOverlay()
    }

    private func makeViews(for page: Page) -> (paper: PaperView, claude: ClaudeLayerView) {
        let paper = PaperView(frame: PageGeometry.rect)
        paper.style = style(for: page)
        let claude = ClaudeLayerView(frame: PageGeometry.rect)
        claude.update(items: page.claudeLayer, dark: page.usesDarkInkPalette(appDark: dark), doubts: page.doubts ?? [])
        paperContainer.addSubview(paper)
        claudeContainer.addSubview(claude)
        let views = (paper: paper, claude: claude)
        onScreen[page.id] = views
        if let ref = page.pdf, PDFCache.cached(ref) == nil {
            let id = page.id
            Task {
                guard let pdf = await PDFCache.page(ref), let v = self.onScreen[id] else { return }
                var style = v.paper.style
                style.pdf = pdf
                v.paper.style = style
            }
        }
        return views
    }

    private func style(for page: Page) -> PaperStyle {
        PaperStyle(background: page.background, paper: page.paper, pdf: page.pdf.flatMap { PDFCache.cached($0) }, dark: dark, invertPDF: invertPDFs)
    }

    private func clampedOffsetY(_ y: CGFloat) -> CGFloat {
        let inset = canvas.adjustedContentInset
        let maxY = max(-inset.top, canvas.contentSize.height + inset.bottom - canvas.bounds.height)
        return min(max(y, -inset.top), maxY)
    }

    /// Scroll so notebook y (page units) is at the top of the screen.
    func scroll(toY y: CGFloat, animated: Bool) {
        pendingRegion = nil
        guard lastWidth > 0, !pages.isEmpty else { pendingScroll = y; return }
        let offset = clampedOffsetY(y * canvas.zoomScale - canvas.adjustedContentInset.top)
        canvas.setContentOffset(CGPoint(x: canvas.contentOffset.x, y: offset), animated: animated)
        updateVisiblePages()
        updateCurrentPage()
    }

    func scrollTo(page i: Int, animated: Bool) {
        scroll(toY: NotebookLayout.offset(i), animated: animated)
    }

    func scrollToRegion(pageIndex: Int, region: PageRegion) {
        guard pages.indices.contains(pageIndex) else { return }
        guard lastWidth > 0, canvas.zoomScale > 0 else {
            pendingRegion = (pageIndex, region)
            pendingScroll = nil
            return
        }
        let scale = canvas.zoomScale
        let top = NotebookLayout.centeredTop(for: region, onPage: pageIndex,
                                             viewportHeight: canvas.bounds.height / scale,
                                             insetTop: canvas.adjustedContentInset.top / scale)
        scroll(toY: top, animated: false)
    }

    private func applyPendingScroll() {
        if let pendingRegion, lastWidth > 0, !pages.isEmpty {
            self.pendingRegion = nil
            scrollToRegion(pageIndex: pendingRegion.pageIndex, region: pendingRegion.region)
            updateCurrentPage(force: true)
            return
        }
        guard let y = pendingScroll, lastWidth > 0, !pages.isEmpty else { return }
        pendingScroll = nil
        scroll(toY: y, animated: false)
        updateCurrentPage(force: true)
    }

    // MARK: Scrolling and zooming

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        updateVisiblePages()
        updateCurrentPage()
        if scrollView.isDragging {
            pullArmed = bottomOverscroll > Self.pullDistance
            footer.text = pullArmed ? "Release to add a page" : "Pull up to add a page"
        }
    }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        layoutContent()
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        guard pullArmed else { return }
        pullArmed = false
        footer.text = "Adding a page…"
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        onPullToAdd?()
    }

    /// Called once the page that a pull asked for is in (or failed to arrive).
    func endPullToAdd() {
        footer.text = "Pull up to add a page"
    }

    /// A page the user just added: fade it in and glide down to it. Whatever was on screen stays put
    /// until the glide starts, because setNotebook anchors the view before this runs.
    func reveal(pageId: String) {
        guard let i = pages.firstIndex(where: { $0.id == pageId }) else {
            if deferredNotebook?.pages.contains(where: { $0.id == pageId }) == true {
                deferredRevealPageId = pageId
            }
            return
        }
        if let views = onScreen[pageId] {
            views.paper.alpha = 0
            views.claude.alpha = 0
            UIView.animate(withDuration: 0.35, delay: 0.05, options: [.curveEaseOut, .allowUserInteraction]) {
                views.paper.alpha = 1
                views.claude.alpha = 1
            }
        }
        scrollTo(page: i, animated: true)
    }

    /// How far the user has dragged past the end of the last page's footer.
    private var bottomOverscroll: CGFloat {
        let inset = canvas.adjustedContentInset
        let maxY = max(-inset.top, canvas.contentSize.height + inset.bottom - canvas.bounds.height)
        return canvas.contentOffset.y - maxY
    }

    /// The page in the middle of the screen is "the page", for the title and for Claude.
    private func updateCurrentPage(force: Bool = false) {
        guard !pages.isEmpty, canvas.zoomScale > 0 else { return }
        let mid = (canvas.contentOffset.y + canvas.bounds.height / 2) / canvas.zoomScale
        let i = NotebookLayout.index(forY: mid, count: pages.count)
        guard i != currentIndex || force else { return }
        currentIndex = i
        // Async: this can run inside a layout pass that SwiftUI started, where changing its state is not allowed.
        DispatchQueue.main.async { self.onPageChange?(i) }
        reportView()
    }

    func setViewReportingEnabled(_ enabled: Bool) {
        viewReportingEnabled = enabled
        if enabled { reportView(immediate: true) }
        else { viewTask?.cancel() }
    }

    /// A new selection replaces pending work. Retry the same report until it is superseded or acknowledged.
    func reportView(immediate: Bool = false) {
        viewTask?.cancel()
        guard let nb = notebookId, pages.indices.contains(currentIndex) else { return }
        let pageId = pages[currentIndex].id
        UserDefaults.standard.set(currentIndex, forKey: "lastPage.\(nb)")
        guard viewReportingEnabled, !PendingPageCreations.contains(pageId) else { return }
        guard let report = try? ClientSequence.next() else { return }
        viewTask = Task {
            if !immediate { try? await Task.sleep(for: .milliseconds(400)) }
            var delay = 1
            while !Task.isCancelled {
                do {
                    guard let api = API.current else { return }
                    try await api.setView(notebookId: nb, pageId: pageId, report: report)
                    return
                } catch let error as APIError where (400..<500).contains(error.status) && error.status != 408 && error.status != 429 {
                    // An invalid or removed target should be resolved by the next notebook refresh.
                    return
                } catch {
                    guard !Task.isCancelled else { return }
                    try? await Task.sleep(for: .seconds(delay))
                    delay = min(delay * 2, 20)
                }
            }
        }
    }

    // MARK: Settings from the editor

    var pencilOnly: Bool {
        get { canvas.drawingPolicy == .pencilOnly }
        set {
            canvas.drawingPolicy = newValue ? .pencilOnly : .anyInput
            roughCanvas?.drawingPolicy = canvas.drawingPolicy
        }
    }

    var snapShapes: Bool {
        get { shapes.enabled }
        set {
            shapes.enabled = newValue
            if !newValue { shapes.endEditing() }
        }
    }

    var pencilDoubleTapUndo: Bool {
        get { pencilDoubleTap.isEnabled }
        set {
            PencilSettings.isDoubleTapUndoEnabled = newValue
            pencilDoubleTap.isEnabled = newValue
        }
    }

    var showClaude: Bool {
        get { !claudeContainer.isHidden }
        set {
            claudeContainer.isHidden = !newValue
            hintOverlay.isHidden = !newValue
            hintOverlay.refreshAccessibilityElements()
            updateHintButtons()
        }
    }

    func setAppearance(dark: Bool, invertPDFs: Bool) {
        guard dark != self.dark || invertPDFs != self.invertPDFs else { return }
        self.dark = dark
        self.invertPDFs = invertPDFs
        toolPicker.overrideUserInterfaceStyle = dark ? .dark : .light
        for (id, views) in onScreen {
            guard let page = pages.first(where: { $0.id == id }) else { continue }
            var style = views.paper.style
            style.dark = dark
            style.invertPDF = invertPDFs
            views.paper.style = style
            views.claude.update(items: page.claudeLayer, dark: page.usesDarkInkPalette(appDark: dark), doubts: page.doubts ?? [])
        }
        updateHintButtons()
    }

    // MARK: Notebook content

    /// Show a notebook, or refresh the one on screen. If only Claude's layers changed, the ink is left alone.
    func setNotebook(_ notebook: Notebook) {
        let first = notebookId != notebook.id
        let sameLayout = !first && notebook.pages.map(\.id) == pages.map(\.id)
        if shouldDeferCanvasChanges && (!sameLayout || deferredNotebook != nil) {
            deferredNotebook = notebook
            return
        }
        if sameLayout {
            let changedPaper = notebook.pages.filter { next in pages.contains { $0.id == next.id && ($0.background != next.background || $0.paper != next.paper) } }.map(\.id)
            pages = notebook.pages
            PendingUploads.mark(pages.filter { changedPaper.contains($0.id) && canRefreshPaperSnapshot($0) }.map(\.id))
            if !changedPaper.isEmpty { scheduleUpload(delay: 0.2) }
            for (id, views) in onScreen {
                if let page = pages.first(where: { $0.id == id }) { views.paper.style = style(for: page); views.claude.update(items: page.claudeLayer, dark: page.usesDarkInkPalette(appDark: dark), doubts: page.doubts ?? []) }
            }
            updateHintButtons()
            restoreBackups()
            if let page = currentPage { onDoubtsChange?(page.id, page.doubts ?? []) }
            return
        }

        // Pages were added (or this is the first load). Capture ink under the old layout, then re-lay it out.
        commitNow()
        let anchor = pages.indices.contains(currentIndex) ? pages[NotebookLayout.index(forY: topY, count: pages.count)].id : nil
        let anchorDelta = anchor.flatMap { id in pages.firstIndex { $0.id == id } }.map { topY - NotebookLayout.offset($0) }
        notebookId = notebook.id
        pages = notebook.pages
        let retained = Set(pages.map(\.id))
        drawings = drawings.filter { retained.contains($0.key) }
        fingerprints = fingerprints.filter { retained.contains($0.key) }
        for page in pages where drawings[page.id] == nil {
            let drawing = LocalDrawings.load(page.id) ?? PKDrawing()
            drawings[page.id] = drawing
            fingerprints[page.id] = Self.fingerprint(drawing.strokes, dy: 0)
        }
        rebuildCanvasDrawing()
        // Pages still in the notebook keep their views (layout just moves them), so nothing on screen
        // flickers while it's redrawn. Gone pages, and everything when switching notebooks, are dropped.
        for (id, views) in onScreen {
            if !first, let page = pages.first(where: { $0.id == id }) {
                views.claude.update(items: page.claudeLayer, dark: dark, doubts: page.doubts ?? [])
                continue
            }
            views.paper.removeFromSuperview()
            views.claude.removeFromSuperview()
            onScreen[id] = nil
        }
        if first {
            for button in hintButtons.values { button.removeFromSuperview() }
            hintButtons = [:]
        }
        layoutContent()

        if first {
            let saved = UserDefaults.standard.integer(forKey: "lastPage.\(notebook.id)")
            currentIndex = max(0, min(saved, pages.count - 1))
            pendingScroll = NotebookLayout.offset(currentIndex)
            applyPendingScroll()
            if !pendingIds.isEmpty { scheduleUpload(delay: 1) }
        } else if let anchor, let anchorDelta, let i = pages.firstIndex(where: { $0.id == anchor }) {
            // Keep whatever was on screen in place, even if pages were inserted above it.
            scroll(toY: NotebookLayout.offset(i) + anchorDelta, animated: false)
            updateCurrentPage(force: true)
        } else {
            currentIndex = min(currentIndex, max(0, pages.count - 1))
            if !pages.isEmpty { scrollTo(page: currentIndex, animated: false); updateCurrentPage(force: true) }
        }
        // Newly duplicated/moved pages can have a server backup too.
        restoreBackups()
        footer.text = "Pull up to add a page"
        if let page = currentPage { onDoubtsChange?(page.id, page.doubts ?? []) }
    }

    func knowsPage(_ pageId: String) -> Bool {
        pages.contains(where: { $0.id == pageId })
            || deferredNotebook?.pages.contains(where: { $0.id == pageId }) == true
    }

    /// Claude drew on a page: refresh just that page's layer.
    func reloadClaudeLayer(pageId: String) {
        guard knowsPage(pageId) else { return }
        Task {
            guard let items = try? await API.current?.claudeItems(pageId: pageId) else { return }
            if let deferredIndex = self.deferredNotebook?.pages.firstIndex(where: { $0.id == pageId }) {
                self.deferredNotebook?.pages[deferredIndex].claudeLayer = items
            }
            guard let i = self.pages.firstIndex(where: { $0.id == pageId }) else { return }
            self.pages[i].claudeLayer = items
            self.onScreen[pageId]?.claude.update(items: items, dark: self.pages[i].usesDarkInkPalette(appDark: self.dark), doubts: self.pages[i].doubts ?? [])
            self.updateHintButtons()
        }
    }

    func reloadDoubts(pageId: String) {
        guard knowsPage(pageId) else { return }
        Task {
            guard let doubts = try? await API.current?.doubts(pageId: pageId) else { return }
            if let deferredIndex = self.deferredNotebook?.pages.firstIndex(where: { $0.id == pageId }) {
                self.deferredNotebook?.pages[deferredIndex].doubts = doubts
            }
            guard let i = self.pages.firstIndex(where: { $0.id == pageId }) else { return }
            self.pages[i].doubts = doubts
            self.onScreen[pageId]?.claude.update(items: self.pages[i].claudeLayer, dark: self.pages[i].usesDarkInkPalette(appDark: self.dark), doubts: doubts)
            self.onDoubtsChange?(pageId, doubts)
        }
    }

    func addDoubt(_ doubt: Doubt) {
        guard let index = pages.firstIndex(where: { $0.id == doubt.pageId }) else { return }
        var doubts = pages[index].doubts ?? []
        doubts.removeAll { $0.id == doubt.id }
        doubts.append(doubt)
        pages[index].doubts = doubts
        if let deferredIndex = deferredNotebook?.pages.firstIndex(where: { $0.id == doubt.pageId }) {
            deferredNotebook?.pages[deferredIndex].doubts = doubts
        }
        onScreen[doubt.pageId]?.claude.update(items: pages[index].claudeLayer, dark: pages[index].usesDarkInkPalette(appDark: dark), doubts: doubts)
        onDoubtsChange?(doubt.pageId, doubts)
    }

    /// Selection points live in screen coordinates. Convert through the scroll view so zoom and offsets
    /// produce the same 1000 x 1414 page region that Claude sees.
    func beginDoubtSelection() {
        guard selectionOverlay == nil, !pages.isEmpty else { return }
        shapes.endEditing()
        flush()
        canvas.setContentOffset(canvas.contentOffset, animated: false)
        let overlay = RegionSelectionView(frame: canvas.frame)
        overlay.onAccessibleSelect = { [weak self] in
            guard let self, let page = self.currentPage else { return }
            let s = self.canvas.zoomScale
            guard s > 0 else { return }
            let visible = CGRect(x: self.canvas.contentOffset.x / s, y: self.canvas.contentOffset.y / s,
                                 width: self.canvas.bounds.width / s, height: self.canvas.bounds.height / s)
            let pageRect = CGRect(x: 0, y: NotebookLayout.offset(self.currentIndex), width: PageGeometry.width, height: PageGeometry.height)
            let selected = visible.intersection(pageRect)
            guard !selected.isNull, selected.width >= 15, selected.height >= 15 else { return }
            self.cancelDoubtSelection()
            self.onDoubtRegion?(page.id, PageRegion(x: Double(selected.minX), y: Double(selected.minY - pageRect.minY),
                                                  w: Double(selected.width), h: Double(selected.height)))
        }
        overlay.onFinish = { [weak self, weak overlay] start, end in
            guard let self, let overlay else { return }
            let a = self.paperContainer.convert(start, from: overlay)
            let b = self.paperContainer.convert(end, from: overlay)
            let scale = self.canvas.zoomScale
            guard scale > 0 else { return }
            let first = CGPoint(x: a.x / scale, y: a.y / scale)
            let last = CGPoint(x: b.x / scale, y: b.y / scale)
            guard let (pageIndex, region) = NotebookLayout.region(from: first, to: last, count: self.pages.count) else {
                self.onSelectionError?()
                return
            }
            self.cancelDoubtSelection()
            self.onDoubtRegion?(self.pages[pageIndex].id, region)
        }
        overlay.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(overlay)
        NSLayoutConstraint.activate([
            overlay.topAnchor.constraint(equalTo: canvas.topAnchor),
            overlay.bottomAnchor.constraint(equalTo: canvas.bottomAnchor),
            overlay.leadingAnchor.constraint(equalTo: canvas.leadingAnchor),
            overlay.trailingAnchor.constraint(equalTo: canvas.trailingAnchor),
        ])
        selectionOverlay = overlay
        applyToolPickerVisibility()
    }

    func cancelDoubtSelection() {
        guard selectionOverlay != nil else { return }
        selectionOverlay?.removeFromSuperview()
        selectionOverlay = nil
        applyToolPickerVisibility()
    }

    private func updateHintButtons() {
        guard canvas.zoomScale > 0 else { return }
        let visible = pages.enumerated().filter { onScreen[$0.element.id] != nil }
        var wanted = Set<String>()
        for (index, page) in visible {
            // Opened hints keep their chip too: tapping again brings the pad back.
            for item in page.claudeLayer where item.type == "hint" {
                guard let pageChip = HintChip.frame(item) else { continue }
                let key = "\(page.id):\(item.id)"
                wanted.insert(key)
                let button: UIButton
                if let existing = hintButtons[key] { button = existing } else {
                    button = UIButton(type: .system)
                    button.isAccessibilityElement = true
                    button.accessibilityTraits = .button
                    button.accessibilityIdentifier = "hint.\(item.id)"
                    let pageId = page.id, itemId = item.id
                    button.addAction(UIAction { [weak self] _ in self?.toggleHintPad(pageId: pageId, itemId: itemId) }, for: .touchUpInside)
                    hintOverlay.addSubview(button)
                    hintButtons[key] = button
                }
                button.accessibilityLabel = item.label ?? "Hint"
                button.accessibilityHint = item.revealed == true ? "Shows Claude's hint again" : "Shows Claude's hidden hint"
                let s = canvas.zoomScale
                // The tiled layer draws the chip in page units. Its transparent target grows to 44pt.
                let scaled = CGRect(x: pageChip.minX * s, y: (NotebookLayout.offset(index) + pageChip.minY) * s,
                                    width: pageChip.width * s, height: pageChip.height * s)
                let chip = claudeContainer.convert(scaled, to: hintOverlay)
                hintChips[key] = chip
                button.frame = chip.insetBy(dx: -max(0, (44 - chip.width) / 2), dy: -max(0, (44 - chip.height) / 2))
                button.isHidden = !button.frame.intersects(hintOverlay.bounds)
            }
        }
        for key in hintButtons.keys.filter({ !wanted.contains($0) }) {
            hintButtons[key]?.removeFromSuperview()
            hintButtons[key] = nil
            hintChips[key] = nil
        }
        positionHintPad()
        hintOverlay.refreshAccessibilityElements()
        webBlocks.update(pages: pages, canvas: canvas, content: claudeContainer, enabled: !hintOverlay.isHidden)
    }

    private func applyHint(_ item: ClaudeItem, pageId: String) {
        guard let pageIndex = pages.firstIndex(where: { $0.id == pageId }),
              let itemIndex = pages[pageIndex].claudeLayer.firstIndex(where: { $0.id == item.id }) else { return }
        pages[pageIndex].claudeLayer[itemIndex] = item
        if let deferredPage = deferredNotebook?.pages.firstIndex(where: { $0.id == pageId }),
           let deferredItem = deferredNotebook?.pages[deferredPage].claudeLayer.firstIndex(where: { $0.id == item.id }) {
            deferredNotebook?.pages[deferredPage].claudeLayer[deferredItem] = item
        }
        onScreen[pageId]?.claude.update(items: pages[pageIndex].claudeLayer, dark: pages[pageIndex].usesDarkInkPalette(appDark: dark), doubts: pages[pageIndex].doubts ?? [])
        updateHintButtons()
    }

    // MARK: Hint pad

    private func hintItem(pageId: String, itemId: String) -> ClaudeItem? {
        pages.first { $0.id == pageId }?.claudeLayer.first { $0.id == itemId && $0.type == "hint" }
    }

    /// Tap a chip: its pad pops out of it. Tap the same chip again, the page, or the pad's X, and it tucks away.
    private func toggleHintPad(pageId: String, itemId: String) {
        let key = "\(pageId):\(itemId)"
        if hintPad?.key == key { closeHintPad(); return }
        closeHintPad(animated: false)
        guard let item = hintItem(pageId: pageId, itemId: itemId) else { return }
        let host = UIHostingController(rootView: padView(for: item, width: padWidth))
        host.view.backgroundColor = .clear
        host.view.tag = ControlOverlay.containerTag
        addChild(host)
        hintOverlay.addSubview(host.view)
        host.didMove(toParent: self)
        hintPad = (key, host)
        padDismissTap.isEnabled = true
        positionHintPad()
        UIImpactFeedbackGenerator(style: .soft).impactOccurred()

        let v = host.view!
        if let chip = hintChips[key], !UIAccessibility.isReduceMotionEnabled {
            v.transform = CGAffineTransform(translationX: (chip.midX - v.center.x) * 0.7, y: (chip.midY - v.center.y) * 0.7).scaledBy(x: 0.25, y: 0.25)
        }
        v.alpha = 0
        UIView.animate(withDuration: 0.5, delay: 0, usingSpringWithDamping: 0.72, initialSpringVelocity: 0.3, options: [.allowUserInteraction]) {
            v.transform = .identity
            v.alpha = 1
        }
        hintOverlay.refreshAccessibilityElements()
        UIAccessibility.post(notification: .layoutChanged, argument: v)

        // Record the peek so Claude knows; the pad already shows the text the app has.
        guard item.revealed != true, let api = API.current else { return }
        lastLocalLayerChange = Date()
        Task {
            do {
                let revealed = try await api.revealHint(pageId: pageId, itemId: itemId)
                self.applyHint(revealed, pageId: pageId)
                if let pad = self.hintPad, pad.key == key { pad.host.rootView = self.padView(for: revealed, width: self.padWidth) }
            } catch { self.onHintError?(error.localizedDescription) }
        }
    }

    /// For CI screenshots: open the first hint on screen.
    func openFirstHintPad() {
        guard let key = hintButtons.keys.sorted().first, let pageId = key.split(separator: ":").first, let itemId = key.split(separator: ":").last else { return }
        toggleHintPad(pageId: String(pageId), itemId: String(itemId))
    }

    private var padWidth: CGFloat { min(380, max(220, hintOverlay.bounds.width - 32)) }

    private func padView(for item: ClaudeItem, width: CGFloat) -> HintPad {
        HintPad(label: item.label ?? "Hint", text: item.text, tint: Color(uiColor: ClaudeRenderer.adapt(UIColor(hex: item.color ?? ClaudeRenderer.defaultColor), dark: dark)),
                textHeight: HintPad.measure(item.text, width: width - HintPad.padding * 2)) { [weak self] in self?.closeHintPad() }
    }

    /// Keeps the open pad beside its chip as the page scrolls, inside the screen, below the chip when it fits
    /// and above it otherwise. A chip that scrolls away takes its pad with it.
    private func positionHintPad() {
        guard let pad = hintPad else { return }
        guard let chip = hintChips[pad.key], chip.intersects(hintOverlay.bounds.insetBy(dx: 0, dy: 8)) else {
            closeHintPad()
            return
        }
        let bounds = hintOverlay.bounds
        let width = padWidth
        let height = min(pad.host.sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude)).height, bounds.height - 24)
        var y = chip.maxY + 10
        if y + height > bounds.maxY - 12 { y = chip.minY - 10 - height }
        y = min(max(12, y), bounds.maxY - 12 - height)
        let x = min(max(16, chip.midX - width / 2), bounds.maxX - 16 - width)
        pad.host.view.bounds = CGRect(x: 0, y: 0, width: width, height: height)
        pad.host.view.center = CGPoint(x: x + width / 2, y: y + height / 2)
    }

    private func closeHintPad(animated: Bool = true) {
        guard let pad = hintPad else { return }
        hintPad = nil
        padDismissTap.isEnabled = false
        let v = pad.host.view!
        let finish = {
            pad.host.willMove(toParent: nil)
            v.removeFromSuperview()
            pad.host.removeFromParent()
            self.hintOverlay.refreshAccessibilityElements()
        }
        guard animated, v.window != nil else { finish(); return }
        let chip = hintChips[pad.key]
        UIView.animate(withDuration: 0.22, delay: 0, options: [.curveEaseIn]) {
            v.alpha = 0
            if let chip, !UIAccessibility.isReduceMotionEnabled {
                v.transform = CGAffineTransform(translationX: (chip.midX - v.center.x) * 0.7, y: (chip.midY - v.center.y) * 0.7).scaledBy(x: 0.3, y: 0.3)
            }
        } completion: { _ in finish() }
    }

    @objc private func dismissHintPadFromTap() { closeHintPad() }

    var currentPage: Page? { pages.indices.contains(currentIndex) ? pages[currentIndex] : nil }

    private func rebuildCanvasDrawing() {
        var combined = PKDrawing()
        for (i, page) in pages.enumerated() {
            guard let drawing = drawings[page.id], !drawing.strokes.isEmpty else { continue }
            combined.append(drawing.transformed(using: CGAffineTransform(translationX: 0, y: NotebookLayout.offset(i))))
        }
        shapes.reset()
        scribbleEraser.reset()
        loading = true
        canvas.drawing = combined
        loading = false
        canvas.undoManager?.removeAllActions()
    }

    /// Fresh install or new device: pull each page's ink backup from the server.
    /// Rebuild paper-baked snapshots only after the local ink is known, including after an offline change.
    private func canRefreshPaperSnapshot(_ page: Page) -> Bool {
        // An empty local file may be a placeholder for a legacy snapshot with no raw ink backup.
        // Only replace that snapshot when we have actual strokes or the server confirms it is empty.
        LocalDrawings.exists(page.id) && (drawings[page.id]?.strokes.isEmpty == false || page.strokeCount == 0 || page.snapshotVersion == 0)
    }

    private func refreshPaperSnapshots() {
        let stale = pages.filter { $0.paperSnapshotStale == true && canRefreshPaperSnapshot($0) }.map(\.id)
        if !stale.isEmpty { PendingUploads.mark(stale, replacing: false); scheduleUpload(delay: 0.5) }
    }

    private func restoreBackups() {
        refreshPaperSnapshots()
        let missing = pages.map(\.id).filter { id in
            !restoringPageIds.contains(id) && deferredBackups[id] == nil
                && !LocalDrawings.isDeleted(id) && !LocalDrawings.exists(id)
                && !PendingPageCreations.contains(id)
                && PendingUploads.revision(id) == nil
        }
        guard !missing.isEmpty else { return }
        let loadDrawing: @Sendable (String) async throws -> Data?
        if let backupDrawingLoader {
            loadDrawing = backupDrawingLoader
        } else if let api = API.current {
            loadDrawing = { try await api.drawing(pageId: $0) }
        } else {
            return
        }
        restoringPageIds.formUnion(missing)
        Task {
            let results = await withTaskGroup(of: (String, Data?, Bool).self) { group -> [(String, Data?, Bool)] in
                for id in missing {
                    group.addTask {
                        do {
                            return (id, try await loadDrawing(id), true)
                        } catch {
                            return (id, nil, false)
                        }
                    }
                }
                var out: [(String, Data?, Bool)] = []
                for await result in group { out.append(result) }
                return out
            }
            restoringPageIds.subtract(missing)
            for (id, data, reached) in results {
                guard reached, pages.contains(where: { $0.id == id }) else { continue }
                // Cache an empty drawing when the server confirms there is no vector backup.
                if let data { deferredBackups[id] = try? PKDrawing(data: data) }
                else { deferredBackups[id] = PKDrawing() }
            }
            applyDeferredCanvasChanges()
        }
    }

    /// UI tests can't address PencilKit's canvas, so give them a see-through spot over the page to press.
    func addTouchTarget() {
        let target = UIView(frame: CGRect(x: view.bounds.midX - 200, y: view.bounds.midY - 200, width: 400, height: 400))
        target.isUserInteractionEnabled = false
        target.isAccessibilityElement = true
        target.accessibilityIdentifier = "canvas.touchTarget"
        view.addSubview(target)
    }

    /// Used by the CI smoke test: known strokes so we can check coordinates survive the round trip. A circle
    /// and a line on page 1, and a zigzag near the top of page 2 to check ink is split between pages.
    func addTestStroke() {
        func stroke(_ pts: [CGPoint]) -> PKStroke {
            let points = pts.enumerated().map { i, p in
                PKStrokePoint(location: p, timeOffset: Double(i) * 0.01, size: CGSize(width: 5, height: 5),
                              opacity: 1, force: 1, azimuth: 0, altitude: .pi / 2)
            }
            return PKStroke(ink: PKInk(.pen, color: .systemBlue), path: PKStrokePath(controlPoints: points, creationDate: Date()))
        }
        var strokes = [
            stroke((0...48).map { i in
                let a = Double(i) / 48 * 2 * .pi
                return CGPoint(x: 500 + 150 * cos(a), y: 700 + 150 * sin(a))
            }),
            stroke((0...20).map { CGPoint(x: 100 + Double($0) * 40, y: 1300) }),
        ]
        if pages.count > 1 {
            let top = NotebookLayout.offset(1)
            strokes.append(stroke((0...8).map { CGPoint(x: 150 + CGFloat($0) * 90, y: top + ($0 % 2 == 0 ? 160 : 260)) }))
        }
        canvas.drawing = PKDrawing(strokes: canvas.drawing.strokes + strokes)
    }

    /// Used by the CI smoke test, which can't hold a pencil: wobbly shapes on the left of the page, and the same
    /// strokes snapped on the right. The last one keeps its handles showing.
    func addTestShapes() {
        guard pages.indices.contains(currentIndex) else { return }
        let top = NotebookLayout.offset(currentIndex)
        func outline(_ v: [CGPoint], closed: Bool) -> [CGPoint] {
            let path = closed ? v + [v[0]] : v
            var out: [CGPoint] = []
            for (a, b) in zip(path, path.dropFirst()) {
                for j in 0..<24 { out.append(a + (b - a) * (CGFloat(j) / 24)) }
            }
            return out + [path[path.count - 1]]
        }
        func oval(_ c: CGPoint, _ rx: CGFloat, _ ry: CGFloat, _ turn: CGFloat) -> [CGPoint] {
            (0...104).map { i -> CGPoint in
                let t: CGFloat = 0.4 + 2 * CGFloat.pi * CGFloat(i) / 100
                let v = CGPoint(x: rx * cos(t), y: ry * sin(t))
                return c + Geo.rotate(v, by: turn)
            }
        }
        func bow(_ a: CGPoint, _ b: CGPoint, _ lift: CGFloat) -> [CGPoint] {
            (0...40).map { i -> CGPoint in
                let t = CGFloat(i) / 40
                let along: CGPoint = a + (b - a) * t
                let rise: CGFloat = -lift * 4 * t * (1 - t)
                return CGPoint(x: along.x, y: along.y + rise)
            }
        }
        func headed(_ shaft: [CGPoint], _ length: CGFloat, half: Bool = false) -> [CGPoint] {
            let tip = shaft[shaft.count - 1], dir = (tip - shaft[shaft.count - 4]).normalized
            let b1 = tip + Geo.rotate(dir * -length, by: 0.5), b2 = tip + Geo.rotate(dir * -length, by: -0.5)
            return shaft + outline(half ? [tip, b1] : [tip, b1, tip, b2], closed: false)
        }
        var hexagon: [CGPoint] = []
        for k in 0..<6 {
            let a = CGFloat(k) * .pi / 3 + 0.06
            hexagon.append(CGPoint(x: 150 + 82 * cos(a), y: 640 + 82 * sin(a)))
        }
        var spring: [CGPoint] = [CGPoint(x: 280, y: 1250)]
        for k in 1...6 { spring.append(CGPoint(x: 280 + CGFloat(k) * 28, y: k % 2 == 0 ? 1250 : 1210)) }
        spring.append(CGPoint(x: 460, y: 1230))
        var drawn: [[CGPoint]] = []
        drawn.append(oval(CGPoint(x: 150, y: 180), 85, 85, 0))
        drawn.append(oval(CGPoint(x: 360, y: 180), 95, 55, 0.15))
        drawn.append(outline([CGPoint(x: 60, y: 320), CGPoint(x: 250, y: 326), CGPoint(x: 247, y: 462), CGPoint(x: 57, y: 455)], closed: true))
        drawn.append(outline([CGPoint(x: 300, y: 470), CGPoint(x: 380, y: 322), CGPoint(x: 460, y: 468)], closed: true))
        drawn.append(outline(hexagon, closed: true))
        drawn.append(headed(outline([CGPoint(x: 290, y: 740), CGPoint(x: 455, y: 580)], closed: false), 28))
        drawn.append(headed(bow(CGPoint(x: 280, y: 1080), CGPoint(x: 450, y: 1080), 70), 20, half: true))
        drawn.append(outline([CGPoint(x: 60, y: 1050), CGPoint(x: 60, y: 1340), CGPoint(x: 240, y: 1338)], closed: false))
        drawn.append(outline(spring, closed: false))
        drawn.append(headed(bow(CGPoint(x: 60, y: 940), CGPoint(x: 450, y: 900), 110), 26))
        var wobbly: [[CGPoint]] = []
        for (n, points) in drawn.enumerated() {
            let seed = CGFloat(n)
            var shaken: [CGPoint] = []
            for (i, p) in points.enumerated() {
                let t = CGFloat(i)
                let dx: CGFloat = 2.4 * sin(t * 0.37 + seed) + 1.2 * sin(t * 1.3 + 2 * seed)
                let dy: CGFloat = 2.4 * cos(t * 0.29 + seed) + 1.2 * sin(t * 1.7 + seed)
                shaken.append(CGPoint(x: p.x + dx, y: p.y + top + dy))
            }
            wobbly.append(shaken)
        }
        let raw = wobbly.map { points -> PKStroke in
            let ink = points.enumerated().map { i, p in
                PKStrokePoint(location: p, timeOffset: Double(i) * 0.01, size: CGSize(width: 4, height: 4),
                              opacity: 1, force: 1, azimuth: 0, altitude: .pi / 2)
            }
            return PKStroke(ink: PKInk(.pen, color: .systemGray), path: PKStrokePath(controlPoints: ink, creationDate: Date()))
        }
        canvas.drawing = PKDrawing(strokes: canvas.drawing.strokes + raw)
        for points in wobbly { shapes.snapForTesting(points.map { CGPoint(x: $0.x + 500, y: $0.y) }) }
    }

    // MARK: Saving and syncing

    private var shouldDeferCanvasChanges: Bool {
        let gesture = canvas.drawingGestureRecognizer.state
        return usingCanvasTool || shapes.isDragging || canvasSettledTask != nil
            || gesture == .began || gesture == .changed
    }

    func performPageCommand(_ command: @escaping () -> Void) {
        if shouldDeferCanvasChanges {
            deferredPageCommand = command
        } else {
            deferredPageCommand = nil
            command()
        }
    }

    func cancelDeferredPageCommand() {
        deferredPageCommand = nil
    }

    private func canvasInputEnded() {
        // PencilKit may publish the final stroke just after its end callback.
        canvasSettledTask?.cancel()
        canvasSettledTask = Task { [weak self] in
            try? await Task.sleep(for: Self.inkCommitDelay)
            guard !Task.isCancelled, let self else { return }
            self.canvasSettledTask = nil
            self.applyDeferredCanvasChanges()
        }
    }

    private func applyDeferredCanvasChanges() {
        guard !shouldDeferCanvasChanges else { return }
        defer {
            if let command = deferredPageCommand {
                deferredPageCommand = nil
                commitNow()
                command()
            }
        }
        let deleted = deferredDeletedPageIds
        deferredDeletedPageIds.removeAll()
        if var notebook = deferredNotebook {
            deferredNotebook = nil
            notebook.pages.removeAll { deleted.contains($0.id) }
            setNotebook(notebook)
        } else if !deleted.isEmpty {
            discardPages(Array(deleted))
        }
        if let id = deferredRevealPageId {
            deferredRevealPageId = nil
            reveal(pageId: id)
        }
        guard !deferredBackups.isEmpty else { return }
        let backups = deferredBackups
        deferredBackups.removeAll()
        commitNow()
        var needsRebuild = false
        for (id, drawing) in backups {
            // A local edit or erasure made while the request was in flight takes precedence.
            guard pages.contains(where: { $0.id == id }), !LocalDrawings.exists(id),
                  !unsavedDrawingIds.contains(id), PendingUploads.revision(id) == nil,
                  drawings[id]?.strokes.isEmpty != false,
                  LocalDrawings.save(drawing, pageId: id) else { continue }
            drawings[id] = drawing
            fingerprints[id] = Self.fingerprint(drawing.strokes, dy: 0)
            if !drawing.strokes.isEmpty { needsRebuild = true }
        }
        if needsRebuild { rebuildCanvasDrawing() }
        refreshPaperSnapshots()
    }

    func canvasViewDidBeginUsingTool(_ canvasView: PKCanvasView) {
        usingCanvasTool = true
        noteCanvasInkActivity(activeTool: canvasView.tool)
        closeHintPad()
    }

    func canvasViewDidEndUsingTool(_ canvasView: PKCanvasView) {
        usingCanvasTool = false
        canvasInputEnded()
        scheduleDeferredCommit()
    }

    @objc private func canvasDrawingGestureChanged(_ gesture: UIGestureRecognizer) {
        guard usingCanvasTool, gesture.state == .cancelled || gesture.state == .failed else { return }
        usingCanvasTool = false
        canvasInputEnded()
        scheduleDeferredCommit()
    }

    /// Never save mid-stroke: that work ran on the main thread and made the ink stutter.
    private func scheduleCommit() {
        commitTask?.cancel()
        commitTask = Task {
            try? await Task.sleep(for: Self.saveDelay)
            guard !Task.isCancelled else { return }
            if self.usingCanvasTool {
                self.commitAfterStroke = true
                return
            }
            self.commitNow()
        }
    }

    private func scheduleDeferredCommit() {
        guard commitAfterStroke else { return }
        commitAfterStroke = false
        scheduleCommit()
    }

    func canvasViewDrawingDidChange(_ canvasView: PKCanvasView) {
        guard !loading, !pages.isEmpty else { return }
        shapes.drawingDidChange()
        if scribbleEraser.drawingDidChange() { return }
        if canvasView.undoManager?.isUndoing != true && canvasView.undoManager?.isRedoing != true {
            noteCanvasInkActivity(activeTool: canvasView.tool)
        }
        // A dragged shape is lifted out of the ink until it's dropped; that drop saves it.
        guard !shapes.isDragging else { return }
        if canvasSettledTask != nil { canvasInputEnded() }
        onSyncState?("unsynced")
        scheduleCommit()
    }

    /// Split the canvas back into pages; save and queue an upload for each page whose ink changed.
    private func commitNow() {
        commitTask?.cancel()
        commitTask = nil
        commitAfterStroke = false
        guard !pages.isEmpty else { return }
        var buckets = Array(repeating: [PKStroke](), count: pages.count)
        var boxes = Array(repeating: [CGRect](), count: pages.count)
        for stroke in shapes.strokesForSaving(canvas.drawing.strokes) {
            // renderBounds is computed on every call; work it out once per stroke.
            let box = stroke.renderBounds
            let i = NotebookLayout.page(forStrokeAt: box.midY, count: pages.count)
            buckets[i].append(stroke)
            boxes[i].append(box)
        }
        var changed = false
        for (i, page) in pages.enumerated() where !LocalDrawings.isDeleted(page.id) {
            let dy = NotebookLayout.offset(i)
            let fp = Self.fingerprint(buckets[i], boxes: boxes[i], dy: dy)
            guard fp != fingerprints[page.id] || unsavedDrawingIds.contains(page.id) else { continue }
            let drawing = PKDrawing(strokes: buckets[i]).transformed(using: CGAffineTransform(translationX: 0, y: -dy))
            drawings[page.id] = drawing
            // Persist the retry marker before the drawing. A crash between writes can
            // repeat the previous saved revision, but cannot strand newly saved ink.
            guard PendingUploads.mark([page.id]), LocalDrawings.save(drawing, pageId: page.id) else {
                unsavedDrawingIds.insert(page.id)
                continue
            }
            fingerprints[page.id] = fp
            unsavedDrawingIds.remove(page.id)
            changed = true
        }
        if changed { scheduleUpload(delay: 1.5) }
        if pages.contains(where: { unsavedDrawingIds.contains($0.id) }) {
            onSyncState?("offline")
        } else if pendingIds.isEmpty && !pages.contains(where: { PendingPageCreations.contains($0.id) }) {
            onSyncState?("synced")
        }
    }

    /// Cheap change detector for a page's strokes. Positions are rounded so moving ink between notebook and
    /// page coordinates doesn't register as an edit.
    private static func fingerprint(_ strokes: [PKStroke], boxes: [CGRect]? = nil, dy: CGFloat) -> Int {
        var h = Hasher()
        func q(_ v: CGFloat) -> Int { Int((v * 64).rounded()) }
        h.combine(strokes.count)
        for (index, s) in strokes.enumerated() {
            let b = boxes?[index] ?? s.renderBounds
            h.combine(q(b.minX)); h.combine(q(b.minY - dy)); h.combine(q(b.width)); h.combine(q(b.height))
            h.combine(s.path.count)
            h.combine(s.path.creationDate)
            h.combine(s.ink.inkType.rawValue)
            h.combine(s.ink.color)
            if let mask = s.mask {
                var elements = 0
                mask.cgPath.applyWithBlock { _ in elements += 1 }
                h.combine(elements)
                h.combine(q(mask.bounds.width)); h.combine(q(mask.bounds.height))
            }
        }
        return h.finalize()
    }

    /// Queued page uploads that belong to this notebook.
    private var pendingIds: Set<String> {
        let ids = Set(pages.map(\.id))
        return PendingUploads.all.filter { ids.contains($0) }
    }

    private var readyUploadIds: Set<String> {
        pendingIds.filter { !PendingPageCreations.contains($0) && !unsavedDrawingIds.contains($0) }
    }

    /// Capture current ink, cancel queued work and wait out any request already in
    /// flight. Explicit deletion may discard unsynced ink, so it does not upload.
    func pauseUploads() async {
        uploadsPaused = true
        commitNow()
        let active = uploadTask
        if !uploading { active?.cancel(); uploadTask = nil }
        await active?.value
    }

    /// Duplicating a page must use its latest saved handwriting, not an older backup.
    func flushAndWait() async throws {
        await pauseUploads()
        uploadsPaused = false
        resumePendingUploads()
        await uploadTask?.value
        if !pendingIds.isEmpty || pages.contains(where: { unsavedDrawingIds.contains($0.id) || PendingPageCreations.contains($0.id) }) {
            throw NSError(domain: "ClaudeBook", code: 1, userInfo: [NSLocalizedDescriptionKey: "Couldn't save the latest handwriting. Check your connection and try again."])
        }
    }

    /// Called after confirmed deletion, before the editor's final disappearance flush.
    func discardPages(_ ids: [String]) {
        let removed = Set(ids)
        if shouldDeferCanvasChanges {
            deferredDeletedPageIds.formUnion(removed)
            return
        }
        guard pages.contains(where: { removed.contains($0.id) }) else { return }
        commitNow()
        viewTask?.cancel()
        pages.removeAll { removed.contains($0.id) }
        for id in ids {
            drawings.removeValue(forKey: id); fingerprints.removeValue(forKey: id)
            if let views = onScreen.removeValue(forKey: id) {
                views.paper.removeFromSuperview(); views.claude.removeFromSuperview()
            }
        }
        currentIndex = min(currentIndex, max(0, pages.count - 1))
        rebuildCanvasDrawing()
        layoutContent()
        updateHintButtons()
        updateCurrentPage(force: true)
        if !pendingIds.isEmpty { scheduleUpload(delay: 0.2) }
    }

    func applyUserStroke(_ stroke: PKStroke) {
        scribbleEraser.applyUserStroke(stroke)
    }

    /// Upload right away (used when leaving the notebook or the app going to background).
    func flush() {
        uploadsPaused = false
        commitNow()
        resumePendingUploads()
    }

    /// Flush any in-progress canvas strokes into per-page coordinates and return the live drawings.
    func currentDrawings() -> [String: PKDrawing] {
        commitNow()
        return drawings
    }

    func resumePendingUploads() {
        if !readyUploadIds.isEmpty {
            scheduleUpload(delay: 0)
        } else if pages.contains(where: { unsavedDrawingIds.contains($0.id) }) {
            onSyncState?("offline")
        } else {
            onSyncState?(pendingIds.isEmpty && !pages.contains(where: { PendingPageCreations.contains($0.id) }) ? "synced" : "unsynced")
        }
    }

    private func scheduleUpload(delay: Double, retry: Bool = false) {
        guard !uploadsPaused, !uploading else { return }
        uploadTask?.cancel()
        if !retry { onSyncState?("unsynced") }
        uploadTask = Task {
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            guard !Task.isCancelled else { return }
            await self.uploadPending()
        }
    }

    private func uploadPending() async {
        guard let api = API.current else {
            uploadTask = nil
            if !readyUploadIds.isEmpty { onSyncState?("offline") }
            return
        }
        uploading = true
        onSyncState?("syncing")
        var failed = false
        var waiting = false
        defer {
            uploading = false
            uploadTask = nil
            if !Task.isCancelled && !uploadsPaused {
                let pendingPages = pages.contains { PendingPageCreations.contains($0.id) }
                let localError = pages.contains { unsavedDrawingIds.contains($0.id) }
                let hasPendingWork = !pendingIds.isEmpty || pendingPages
                onSyncState?(failed || localError ? "offline" : hasPendingWork ? "unsynced" : "synced")
                if !readyUploadIds.isEmpty { scheduleUpload(delay: failed || waiting ? 20 : 0.5, retry: true) }
            }
        }
        for id in readyUploadIds {
            guard !Task.isCancelled, !uploadsPaused else { return }
            guard let revision = PendingUploads.revision(id), let page = pages.first(where: { $0.id == id }) else { continue }
            guard let drawing = LocalDrawings.load(id) else { failed = true; continue }
            guard PendingUploads.begin(id) else { waiting = true; continue }
            defer { PendingUploads.end(id) }
            do {
                // Resolve the PDF here, not earlier: it may still have been downloading then.
                var pdf: CGPDFPage? = nil
                if let ref = page.pdf { pdf = await PDFCache.page(ref) }
                let vectorOnly = page.pdf != nil && pdf == nil
                let boxes = vectorOnly ? [] : await PageSnapshot.recognizeText(drawing: drawing)
                guard !Task.isCancelled, !uploadsPaused else { return }
                guard PendingUploads.revision(id) == revision, !unsavedDrawingIds.contains(id) else { continue }
                if vectorOnly {
                    // Back up the raw drawing now. Leave the paired revision pending until
                    // the PDF can be rendered, so the assistant keeps the previous snapshot.
                    waiting = true
                    if !revision.vectorBackedUp {
                        let data = await Task.detached(priority: .utility) { drawing.dataRepresentation() }.value
                        try await api.uploadDrawing(pageId: id, data: data, strokeCount: drawing.strokes.count,
                                                    order: ClientSequence.next())
                        PendingUploads.acknowledge(id, revision: revision, vectorOnly: true)
                    }
                } else {
                    // Rendering and PNG-encoding a 2000 x 2828 snapshot took long enough on the main thread to
                    // freeze the ink for a moment, right as the next word started. Do it in the background.
                    let background = page.background, paper = page.paper, pdfPage = pdf
                    let (png, data) = await Task.detached(priority: .utility) {
                        (PageSnapshot.png(drawing: drawing, background: background, paper: paper, pdf: pdfPage), drawing.dataRepresentation())
                    }.value
                    guard !Task.isCancelled, !uploadsPaused else { return }
                    guard PendingUploads.revision(id) == revision else { continue }
                    try await api.uploadInk(pageId: id, png: png, drawing: data,
                                            textBoxes: boxes, strokeCount: drawing.strokes.count, order: ClientSequence.next())
                    PendingUploads.acknowledge(id, revision: revision, vectorOnly: false)
                }
            } catch {
                // HTTP errors leave ink queued. Only a confirmed server deletion
                // can remove the local drawing and its retry record.
                failed = true
            }
        }
    }
}

/// SwiftUI wrapper. The controller is owned by the editor so toolbar buttons can talk to it.
struct NotebookCanvas: UIViewControllerRepresentable {
    let controller: NotebookCanvasController
    var dark: Bool
    var invertPDFs: Bool

    func makeUIViewController(context: Context) -> NotebookCanvasController { controller }

    func updateUIViewController(_ vc: NotebookCanvasController, context: Context) {
        vc.setAppearance(dark: dark, invertPDFs: invertPDFs)
    }
}

extension NotebookCanvasController: UIGestureRecognizerDelegate {
    /// The hint pad's dismiss tap only watches; scrolling, zooming and drawing carry on as normal.
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
}
