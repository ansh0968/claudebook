import PencilKit
import SwiftUI
import UIKit

/// Rough work: quick scribble sheets that belong to one page and slide in from the right edge.
/// They live on this iPad only (Application Support/rough/<pageId>.json), never in the notebook
/// itself, so the page stays clean and Claude's snapshots are unchanged.
struct RoughSheet: Codable, Identifiable, Equatable {
    var id = UUID().uuidString
    var ink = Data()
    var strokes = 0

    var isEmpty: Bool { strokes == 0 }
}

enum RoughStore {
    private static let dir: URL = {
        let url = URL.applicationSupportDirectory.appending(path: "rough", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    private static func url(_ pageId: String) -> URL { dir.appending(path: "\(pageId).json") }

    static func load(_ pageId: String) -> [RoughSheet] {
        guard let data = try? Data(contentsOf: url(pageId)) else { return [] }
        return (try? JSONDecoder().decode([RoughSheet].self, from: data)) ?? []
    }

    /// Empty sheets are dropped; a page with no ink left loses its file.
    static func save(_ sheets: [RoughSheet], pageId: String) {
        let kept = sheets.filter { !$0.isEmpty }
        if kept.isEmpty {
            try? FileManager.default.removeItem(at: url(pageId))
        } else if let data = try? JSONEncoder().encode(kept) {
            try? data.write(to: url(pageId), options: .atomic)
        }
    }

    static func remove(_ pageIds: [String]) {
        for id in pageIds { try? FileManager.default.removeItem(at: url(id)) }
    }
}

/// The drawer's state for whichever page is in the middle of the screen.
@MainActor
final class RoughModel: ObservableObject {
    @Published private(set) var pageId: String?
    @Published private(set) var sheets = [RoughSheet()]
    @Published var selected = 0
    @Published var isOpen = false {
        didSet { if !isOpen { flush() } }
    }
    /// Sheets with ink saved for this page; the peek tab shows while this is above zero.
    @Published private(set) var savedCount = 0
    private var saveTask: Task<Void, Never>?
    private var dirty = false

    var current: RoughSheet { sheets[min(max(0, selected), sheets.count - 1)] }

    func show(pageId: String?) {
        guard pageId != self.pageId else { return }
        flush()
        self.pageId = pageId
        let stored = pageId.map(RoughStore.load) ?? []
        sheets = stored.isEmpty ? [RoughSheet()] : stored
        selected = 0
        savedCount = stored.count
        if pageId == nil { isOpen = false }
    }

    func setInk(_ drawing: PKDrawing, sheetId: String) {
        guard let i = sheets.firstIndex(where: { $0.id == sheetId }) else { return }
        sheets[i].ink = drawing.dataRepresentation()
        sheets[i].strokes = drawing.strokes.count
        dirty = true
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            self?.flush()
        }
    }

    func addSheet() {
        sheets.append(RoughSheet())
        selected = sheets.count - 1
    }

    /// Deleting the only sheet clears this page's rough work and tucks the drawer away.
    func deleteSelected() {
        guard sheets.indices.contains(selected) else { return }
        sheets.remove(at: selected)
        if sheets.isEmpty {
            sheets = [RoughSheet()]
            selected = 0
            isOpen = false
        } else {
            selected = min(selected, sheets.count - 1)
        }
        dirty = true
        flush()
    }

    func flush() {
        saveTask?.cancel()
        saveTask = nil
        guard dirty, let pageId else { return }
        dirty = false
        RoughStore.save(sheets, pageId: pageId)
        savedCount = sheets.filter { !$0.isEmpty }.count
    }

    func drawing(forSheet number: Int) -> PKDrawing {
        let index = number - 1
        guard sheets.indices.contains(index) else { return PKDrawing() }
        return (try? PKDrawing(data: sheets[index].ink)) ?? PKDrawing()
    }
}

/// Maps drag coordinates inside the 500x1600 rough sheet into a validated crop region.
enum RoughLayout {
    static func region(from start: CGPoint, to end: CGPoint) -> PageRegion? {
        guard RoughGeometry.rect.contains(start) else { return nil }
        let drag = CGRect(x: min(start.x, end.x), y: min(start.y, end.y),
                          width: abs(end.x - start.x), height: abs(end.y - start.y))
        let clipped = drag.intersection(RoughGeometry.rect)
        guard !clipped.isNull, clipped.width >= 15, clipped.height >= 15 else { return nil }
        return PageRegion(x: Double(clipped.minX), y: Double(clipped.minY),
                          w: Double(clipped.width), h: Double(clipped.height))
    }
}

/// Docked at the right edge: a panel when open, a little orange tab when tucked away.
@MainActor
struct RoughDrawer: View {
    @ObservedObject var model: RoughModel
    let controller: NotebookCanvasController
    let pageNumber: Int
    var doubts: [Doubt] = []
    @Binding var isSelecting: Bool
    var markingDoubt = false
    var onSelectRegion: ((Int, PageRegion) -> Void)?
    var onSelectionError: (() -> Void)?
    @State private var drag: CGFloat = 0
    @State private var confirmingDelete = false

    private var activeSheetNumber: Int { model.selected + 1 }

    private var openRoughDoubts: [Doubt] {
        doubts.filter { $0.isOpen && $0.isRough }
    }

    private var activeSheetDoubts: [Doubt] {
        openRoughDoubts.filter { $0.rough?.sheetNumber == activeSheetNumber }
    }

    private func drawerWidth(for containerWidth: CGFloat) -> CGFloat {
        let lowerBound: CGFloat = containerWidth - 20 < 430 ? containerWidth - 20 : 430
        let preferred: CGFloat = containerWidth * 0.44
        let clampedLow: CGFloat = preferred > lowerBound ? preferred : lowerBound
        return clampedLow < 500 ? clampedLow : 500
    }

    var body: some View {
        GeometryReader { geo in
            let width = drawerWidth(for: geo.size.width)
            let panelHeight: CGFloat = max(320, geo.size.height - 24)
            ZStack(alignment: .trailing) {
                if model.isOpen {
                    panel(width: width)
                        .frame(height: panelHeight)
                        .offset(x: drag)
                        .padding(.trailing, 10)
                        .transition(.move(edge: .trailing).combined(with: .opacity))
                } else if model.savedCount > 0 {
                    peek
                        .offset(y: -geo.size.height * 0.12)
                        .transition(.move(edge: .trailing).combined(with: .opacity))
                }
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .trailing)
        }
        .animation(Theme.Motion.soft, value: model.isOpen)
        .animation(Theme.Motion.pop, value: model.savedCount > 0)
        .animation(Theme.Motion.pop, value: isSelecting)
        .onChange(of: model.isOpen) { _, open in
            if !open, isSelecting { isSelecting = false }
        }
        .onChange(of: model.pageId) { _, _ in
            if isSelecting { isSelecting = false }
        }
    }

    private var peek: some View {
        Button { model.isOpen = true } label: {
            VStack(spacing: 6) {
                Image(systemName: "pencil.and.scribble").font(.system(size: 17, weight: .semibold))
                Text("\(model.savedCount)").font(Theme.rounded(.caption, weight: .bold))
            }
            .foregroundStyle(.white)
            .frame(width: 38, height: 80)
            .background(Theme.orange, in: UnevenRoundedRectangle(topLeadingRadius: 14, bottomLeadingRadius: 14, style: .continuous))
            .shadow(color: Theme.orange.opacity(0.3), radius: 10, x: -2, y: 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .simultaneousGesture(DragGesture(minimumDistance: 6).onEnded { v in
            if v.translation.width < -20 { model.isOpen = true }
        })
        .accessibilityLabel("Rough work for this page, \(model.savedCount) \(model.savedCount == 1 ? "sheet" : "sheets")")
        .accessibilityHint("Swipe left or tap to open")
        .accessibilityIdentifier("rough.peek")
    }

    private var closeDrag: some Gesture {
        DragGesture(minimumDistance: 8)
            .onChanged { drag = max(0, $0.translation.width) }
            .onEnded { v in
                withAnimation(Theme.Motion.soft) {
                    if v.translation.width > 80 || v.predictedEndTranslation.width > 220 { model.isOpen = false }
                    drag = 0
                }
            }
    }

    @ViewBuilder
    private var statusBanner: some View {
        if isSelecting {
            selectionBanner
        } else if let latest = activeSheetDoubts.last ?? openRoughDoubts.last, let sheet = latest.rough?.sheetNumber {
            markedBanner(sheetNumber: sheet)
        }
    }

    private var canvasBorder: some View {
        let strokeColor: Color = isSelecting ? Theme.orange : Theme.hairline
        let strokeWidth: CGFloat = isSelecting ? 1.5 : 1
        return RoundedRectangle(cornerRadius: 14, style: .continuous)
            .strokeBorder(strokeColor, lineWidth: strokeWidth)
    }

    private func panel(width: CGFloat) -> some View {
        HStack(spacing: 0) {
            // Grab here (or the title) and swipe right to tuck the drawer away.
            Capsule().fill(Theme.secondaryInk.opacity(0.35)).frame(width: 5, height: 46)
                .frame(width: 18).frame(maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(closeDrag)
                .accessibilityHidden(true)
            VStack(spacing: 8) {
                header
                statusBanner
                RoughCanvas(
                    sheet: model.current,
                    sheetNumber: activeSheetNumber,
                    pageNumber: pageNumber,
                    doubts: activeSheetDoubts,
                    isSelecting: isSelecting,
                    controller: controller,
                    onChange: { drawing, id in model.setInk(drawing, sheetId: id) },
                    onSelectRegion: { region in onSelectRegion?(activeSheetNumber, region) },
                    onSelectionError: { onSelectionError?() }
                )
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(canvasBorder)
            }
            .padding(.vertical, 12).padding(.trailing, 12)
        }
        .frame(width: width)
        .background(Theme.background, in: RoundedRectangle(cornerRadius: Theme.Radius.pad, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.pad, style: .continuous).strokeBorder(Theme.orange.opacity(0.3), lineWidth: 1))
        .shadow(color: .black.opacity(0.16), radius: 18, x: -4, y: 6)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("rough.panel")
    }

    private var header: some View {
        HStack(spacing: 6) {
            headerTitle
            Spacer(minLength: 2)
            sheetTabs
            askClaudeButton
            deleteSheetButton
            closeDrawerButton
        }
    }

    private var headerTitle: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text("Rough work").font(Theme.title(.subheadline)).foregroundStyle(Theme.ink)
                .lineLimit(1).fixedSize()
            Text("Page \(pageNumber)").font(Theme.rounded(.caption2, weight: .medium)).foregroundStyle(Theme.secondaryInk)
                .lineLimit(1).fixedSize()
        }
        .contentShape(Rectangle())
        .gesture(closeDrag)
    }

    private var sheetTabs: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 5) {
                ForEach(Array(model.sheets.enumerated()), id: \.element.id) { i, _ in
                    sheetTabButton(index: i)
                }
                addSheetButton
            }
        }
        .fixedSize(horizontal: model.sheets.count <= 2, vertical: false)
    }

    private func sheetTabButton(index i: Int) -> some View {
        let on = i == model.selected
        let fg: Color = on ? Color.white : Theme.ink
        let bg: Color = on ? Theme.orange : Theme.surfaceRaised
        return Button {
            if isSelecting { isSelecting = false }
            model.selected = i
        } label: {
            Text("\(i + 1)")
                .font(Theme.rounded(.footnote, weight: .semibold))
                .frame(minWidth: 28, minHeight: 28)
                .foregroundStyle(fg)
                .background(bg, in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Rough sheet \(i + 1)")
        .accessibilityAddTraits(on ? .isSelected : [])
        .accessibilityIdentifier("rough.sheet.\(i + 1)")
    }

    private var addSheetButton: some View {
        Button {
            if isSelecting { isSelecting = false }
            model.addSheet()
        } label: {
            Image(systemName: "plus").font(.footnote.weight(.bold))
                .frame(width: 28, height: 28)
                .foregroundStyle(Theme.accent)
                .background(Theme.accentSoft, in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Add a rough sheet")
        .accessibilityIdentifier("rough.add")
    }

    private var askClaudeButton: some View {
        let iconName = isSelecting ? "xmark" : "sparkle"
        let titleText = isSelecting ? "Cancel" : "Ask Claude"
        let pillBg: Color = isSelecting ? Theme.secondaryInk : Theme.orange
        let a11yLabel = isSelecting ? "Cancel rough sheet selection" : "Ask Claude about Rough sheet \(activeSheetNumber)"
        return Button {
            model.flush()
            isSelecting.toggle()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: iconName)
                    .font(.caption.weight(.bold))
                Text(titleText)
                    .font(Theme.rounded(.caption, weight: .semibold))
            }
            .padding(.horizontal, 10)
            .frame(minHeight: 30)
            .foregroundStyle(Color.white)
            .background(pillBg, in: Capsule())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .disabled(markingDoubt)
        .accessibilityLabel(a11yLabel)
        .accessibilityIdentifier("rough.askClaude")
    }

    private var deleteSheetButton: some View {
        Button {
            if isSelecting { isSelecting = false }
            // Blank sheets go without asking; ones with ink get a confirmation.
            if model.current.isEmpty { model.deleteSelected() } else { confirmingDelete = true }
        } label: {
            Image(systemName: "trash").font(.footnote.weight(.semibold)).frame(width: 28, height: 28)
        }
        .foregroundStyle(Theme.danger)
        .fixedSize()
        .accessibilityLabel("Delete rough sheet \(activeSheetNumber)")
        .accessibilityIdentifier("rough.delete")
        .confirmationDialog("Delete rough sheet \(activeSheetNumber)?", isPresented: $confirmingDelete, titleVisibility: .visible) {
            Button("Delete sheet", role: .destructive) { model.deleteSelected() }
        } message: {
            Text("This rough work will be gone for good.")
        }
    }

    private var closeDrawerButton: some View {
        Button {
            if isSelecting { isSelecting = false }
            model.isOpen = false
        } label: {
            Image(systemName: "chevron.right.2").font(.footnote.weight(.bold)).frame(width: 28, height: 28)
        }
        .foregroundStyle(Theme.secondaryInk)
        .fixedSize()
        .accessibilityLabel("Hide rough work")
        .accessibilityIdentifier("rough.close")
    }

    private var selectionBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "crop")
                .font(.caption.weight(.bold))
                .foregroundStyle(Theme.accent)
            Text("Drag a crop on Sheet \(activeSheetNumber) or attach all")
                .font(Theme.rounded(.caption, weight: .medium))
                .foregroundStyle(Theme.ink)
                .lineLimit(1)
            Spacer(minLength: 4)
            Button {
                onSelectRegion?(activeSheetNumber, RoughGeometry.fullRegion)
            } label: {
                Text("Full sheet")
                    .font(Theme.rounded(.caption, weight: .semibold))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .foregroundStyle(Theme.accent)
                    .background(Theme.surface, in: Capsule())
                    .overlay(Capsule().strokeBorder(Theme.orange.opacity(0.35), lineWidth: 1))
            }
            .buttonStyle(.plain)
            .disabled(markingDoubt)
            .accessibilityLabel("Attach full Rough sheet \(activeSheetNumber)")
            .accessibilityIdentifier("rough.attachFullSheet")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(Theme.accentSoft, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(Theme.orange.opacity(0.28), lineWidth: 1))
    }

    private func markedBanner(sheetNumber: Int) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "sparkle")
                .font(.caption2.weight(.bold))
                .foregroundStyle(.white)
                .frame(width: 20, height: 20)
                .background(Theme.orange, in: Circle())
            Text("Question marked from Rough sheet \(sheetNumber)")
                .font(Theme.rounded(.caption, weight: .semibold))
                .foregroundStyle(Theme.ink)
                .lineLimit(1)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(Theme.accentSoft, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(Theme.orange.opacity(0.26), lineWidth: 1))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("rough.markedBanner")
    }
}

/// One rough sheet's PencilKit canvas. It borrows the notebook's tool picker while it's on screen.
struct RoughCanvas: UIViewRepresentable {
    let sheet: RoughSheet
    let sheetNumber: Int
    let pageNumber: Int
    let doubts: [Doubt]
    let isSelecting: Bool
    let controller: NotebookCanvasController
    let onChange: (PKDrawing, String) -> Void
    let onSelectRegion: (PageRegion) -> Void
    let onSelectionError: () -> Void

    func makeUIView(context: Context) -> RoughCanvasHost { RoughCanvasHost(controller: controller) }

    func updateUIView(_ view: RoughCanvasHost, context: Context) {
        view.onChange = onChange
        view.onSelectRegion = onSelectRegion
        view.onSelectionError = onSelectionError
        view.show(sheet)
        view.updateDoubts(doubts, pageNumber: pageNumber, sheetNumber: sheetNumber)
        view.setSelecting(isSelecting)
    }

    static func dismantleUIView(_ view: RoughCanvasHost, coordinator: ()) { view.detach() }
}

final class RoughCanvasHost: UIView, PKCanvasViewDelegate {
    /// Sheets are drawn in a fixed space and scaled to the drawer's width, so ink stays put on rotation.
    static let sheetSize = RoughGeometry.size

    let canvas = PKCanvasView()
    let scribbleEraser = ScribbleEraser()
    let pencilDoubleTap = PencilDoubleTapInteraction()
    let screenDoubleTap = ScreenDoubleTapUndo()
    private let canvasUndoManager = UndoManager()
    private let paper = RoughPaperView()
    private let doubtsOverlay = RoughDoubtsOverlayView()
    private var selectionOverlay: RegionSelectionView?
    private weak var controller: NotebookCanvasController?
    private var sheetId: String?
    private var loading = false
    var onChange: ((PKDrawing, String) -> Void)?
    var onSelectRegion: ((PageRegion) -> Void)?
    var onSelectionError: (() -> Void)?

    override var undoManager: UndoManager? { canvasUndoManager }

    var pencilDoubleTapUndo: Bool {
        get { pencilDoubleTap.isEnabled }
        set {
            PencilSettings.isDoubleTapUndoEnabled = newValue
            pencilDoubleTap.isEnabled = newValue
        }
    }

    init(controller: NotebookCanvasController) {
        self.controller = controller
        super.init(frame: .zero)
        backgroundColor = Theme.uiDynamic(light: "#FFFFFF", dark: "#2A2927")
        canvas.backgroundColor = .clear
        canvas.isOpaque = false
        canvas.delegate = self
        canvas.drawingPolicy = controller.canvas.drawingPolicy
        canvas.tool = controller.trackedTool
        canvas.showsHorizontalScrollIndicator = false
        canvas.alwaysBounceVertical = true
        canvas.bouncesZoom = false
        canvas.contentInsetAdjustmentBehavior = .never
        paper.isUserInteractionEnabled = false
        doubtsOverlay.isUserInteractionEnabled = false
        canvas.insertSubview(paper, at: 0)
        canvas.addSubview(doubtsOverlay)
        addSubview(canvas)
        scribbleEraser.attach(to: canvas)
        pencilDoubleTap.onDoubleTap = { [weak self] in
            guard let self else { return }
            if let controller = self.controller {
                controller.performPencilDoubleTapUndo(on: self.canvas)
            } else {
                self.canvas.undoManager?.undo()
            }
        }
        pencilDoubleTap.attach(to: canvas)
        screenDoubleTap.attach(to: canvas)
        canvas.accessibilityIdentifier = "rough.canvas"
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        canvas.frame = bounds
        selectionOverlay?.frame = bounds
        guard bounds.width > 0 else { return }
        let size = Self.sheetSize
        let s = bounds.width / size.width
        if abs(canvas.zoomScale - s) > 0.0001 || canvas.minimumZoomScale != s {
            canvas.maximumZoomScale = max(s, canvas.maximumZoomScale)
            canvas.minimumZoomScale = s
            canvas.maximumZoomScale = s
            canvas.zoomScale = s
        }
        canvas.contentSize = CGSize(width: size.width * s, height: size.height * s)
        for layer in [paper, doubtsOverlay] as [UIView] {
            layer.bounds = CGRect(origin: .zero, size: size)
            layer.transform = CGAffineTransform(scaleX: s, y: s)
            layer.center = CGPoint(x: size.width * s / 2, y: size.height * s / 2)
        }
    }

    func show(_ sheet: RoughSheet) {
        guard sheet.id != sheetId else { return }
        sheetId = sheet.id
        scribbleEraser.reset()
        loading = true
        canvas.drawing = (try? PKDrawing(data: sheet.ink)) ?? PKDrawing()
        loading = false
        canvas.undoManager?.removeAllActions()
        canvas.setContentOffset(.zero, animated: false)
    }

    func applyUserStroke(_ stroke: PKStroke) {
        scribbleEraser.applyUserStroke(stroke)
    }

    func updateDoubts(_ doubts: [Doubt], pageNumber: Int, sheetNumber: Int) {
        doubtsOverlay.update(doubts: doubts, pageNumber: pageNumber, sheetNumber: sheetNumber)
    }

    func setSelecting(_ selecting: Bool) {
        if selecting {
            guard selectionOverlay == nil else { return }
            canvas.setContentOffset(canvas.contentOffset, animated: false)
            let overlay = RegionSelectionView(frame: bounds)
            overlay.accessibilityIdentifier = "rough.selection"
            overlay.accessibilityLabel = "Drag to select part of this rough sheet for Claude"
            overlay.accessibilityHint = "Double tap to attach the visible part of this rough sheet"
            overlay.onAccessibleSelect = { [weak self] in
                guard let self else { return }
                let s = self.canvas.zoomScale
                guard s > 0 else { return }
                let visible = CGRect(x: self.canvas.contentOffset.x / s, y: self.canvas.contentOffset.y / s,
                                     width: self.canvas.bounds.width / s, height: self.canvas.bounds.height / s)
                let selected = visible.intersection(RoughGeometry.rect)
                guard !selected.isNull, selected.width >= 15, selected.height >= 15 else { return }
                self.onSelectRegion?(PageRegion(x: Double(selected.minX), y: Double(selected.minY),
                                                w: Double(selected.width), h: Double(selected.height)))
            }
            overlay.onFinish = { [weak self, weak overlay] start, end in
                guard let self, let overlay else { return }
                let first = self.paper.convert(start, from: overlay)
                let last = self.paper.convert(end, from: overlay)
                guard let region = RoughLayout.region(from: first, to: last) else {
                    self.onSelectionError?()
                    return
                }
                self.onSelectRegion?(region)
            }
            addSubview(overlay)
            selectionOverlay = overlay
        } else if let selectionOverlay {
            selectionOverlay.removeFromSuperview()
            self.selectionOverlay = nil
        }
    }

    func canvasViewDrawingDidChange(_ canvasView: PKCanvasView) {
        guard !loading else { return }
        if scribbleEraser.drawingDidChange() { return }
        if canvasView.undoManager?.isUndoing != true && canvasView.undoManager?.isRedoing != true {
            controller?.noteCanvasInkActivity(activeTool: canvasView.tool)
        }
        guard let sheetId else { return }
        onChange?(canvasView.drawing, sheetId)
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { controller?.roughCanvas = canvas } else { detach() }
    }

    func detach() {
        selectionOverlay?.removeFromSuperview()
        selectionOverlay = nil
        if controller?.roughCanvas === canvas { controller?.roughCanvas = nil }
    }
}

/// Renders dashed crop frames and badges for open rough doubts on the active 500x1600 rough sheet.
final class RoughDoubtsOverlayView: UIView {
    private var doubts: [Doubt] = []
    private var pageNumber = 1
    private var sheetNumber = 1

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = false
        backgroundColor = .clear
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func update(doubts: [Doubt], pageNumber: Int, sheetNumber: Int) {
        guard doubts != self.doubts || pageNumber != self.pageNumber || sheetNumber != self.sheetNumber else { return }
        self.doubts = doubts
        self.pageNumber = pageNumber
        self.sheetNumber = sheetNumber
        setNeedsDisplay()
    }

    override func draw(_ rect: CGRect) {
        guard !doubts.isEmpty, let ctx = UIGraphicsGetCurrentContext() else { return }
        let coral = Theme.claudeOrange
        for doubt in doubts where doubt.isOpen && doubt.rough?.sheetNumber == sheetNumber {
            guard let r = doubt.rough?.region else { continue }
            let cropRect = CGRect(x: r.x, y: r.y, width: r.w, height: r.h).insetBy(dx: 2, dy: 2)
            guard cropRect.width > 4, cropRect.height > 4 else { continue }
            ctx.saveGState()
            let rounded = UIBezierPath(roundedRect: cropRect, cornerRadius: 10)
            ctx.setFillColor(coral.withAlphaComponent(0.06).cgColor)
            ctx.addPath(rounded.cgPath)
            ctx.fillPath()
            ctx.setStrokeColor(coral.withAlphaComponent(0.85).cgColor)
            ctx.setLineWidth(2)
            ctx.setLineDash(phase: 0, lengths: [7, 5])
            ctx.addPath(rounded.cgPath)
            ctx.strokePath()
            ctx.restoreGState()

            let label = "Rough crop attached to Page \(pageNumber) doubt" as NSString
            let font = UIFont.systemFont(ofSize: 12.5, weight: .semibold)
            let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: UIColor.white]
            let textSize = label.size(withAttributes: attrs)
            let pillW = min(bounds.width - 16, textSize.width + 18)
            let pillH = textSize.height + 8
            let pillX = min(max(8, cropRect.minX + 6), bounds.width - 8 - pillW)
            let pillY = cropRect.minY >= pillH + 6 ? cropRect.minY - pillH / 2 : cropRect.minY + 6
            let pillRect = CGRect(x: pillX, y: pillY, width: pillW, height: pillH)
            ctx.saveGState()
            ctx.setFillColor(coral.cgColor)
            ctx.addPath(UIBezierPath(roundedRect: pillRect, cornerRadius: pillH / 2).cgPath)
            ctx.fillPath()
            ctx.restoreGState()
            label.draw(in: pillRect.insetBy(dx: 9, dy: 4), withAttributes: attrs)
        }
    }
}

/// Dot-grid paper for rough work, in sheet coordinates.
final class RoughPaperView: UIView {
    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = false
        backgroundColor = .clear
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (view: RoughPaperView, _: UITraitCollection) in
            view.setNeedsDisplay()
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    nonisolated static func drawDots(in ctx: CGContext, size: CGSize, clip: CGRect? = nil, dotColor: UIColor) {
        ctx.setFillColor(dotColor.cgColor)
        let step: CGFloat = 25, r: CGFloat = 1.6
        var y = step
        while y < size.height {
            if clip == nil || (y + r >= clip!.minY && y - r <= clip!.maxY) {
                var x = step
                while x < size.width {
                    ctx.fillEllipse(in: CGRect(x: x - r, y: y - r, width: r * 2, height: r * 2))
                    x += step
                }
            }
            y += step
        }
    }

    override func draw(_ rect: CGRect) {
        guard let ctx = UIGraphicsGetCurrentContext() else { return }
        let dot = Theme.uiDynamic(light: "#D9D3C4", dark: "#4A4743").resolvedColor(with: traitCollection)
        Self.drawDots(in: ctx, size: bounds.size, clip: rect, dotColor: dot)
    }
}
