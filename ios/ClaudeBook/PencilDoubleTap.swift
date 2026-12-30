import PencilKit
import UIKit
import UIKit.UIGestureRecognizerSubclass

/// Shared UserDefaults persistence for Apple Pencil and touch gestures across all canvases and menus.
/// Every gesture is its own toggle, so each can be switched off independently.
enum PencilSettings {
    /// Squeeze/double-tap on the Apple Pencil's barrel. Off by default so the Pencil keeps its
    /// system action (switching to the eraser); a fresh key so earlier builds' "on" doesn't carry over.
    static let doubleTapUndoKey = "pencilBarrelDoubleTapUndo"
    /// Procreate-style: tap two fingers to undo, hold two fingers to keep undoing.
    static let twoFingerUndoKey = "twoFingerUndo"
    /// Procreate-style: tap three fingers to redo, hold three fingers to keep redoing.
    static let threeFingerRedoKey = "threeFingerRedo"
    /// Scribble back and forth over ink to erase it. Off by default (a fresh key, so it starts off on
    /// iPads where an earlier build had it on): erasing by accident while writing is worse than not having it.
    static let scribbleEraseKey = "scribbleToErase.v2"
    static let didChangeNotification = Notification.Name("PencilSettingsDidChange")

    private static func flag(_ key: String, default value: Bool) -> Bool {
        UserDefaults.standard.object(forKey: key) as? Bool ?? value
    }

    private static func set(_ key: String, _ value: Bool) {
        UserDefaults.standard.set(value, forKey: key)
        NotificationCenter.default.post(name: didChangeNotification, object: nil)
    }

    static var isDoubleTapUndoEnabled: Bool {
        get { flag(doubleTapUndoKey, default: false) }
        set { set(doubleTapUndoKey, newValue) }
    }

    static var isTwoFingerUndoEnabled: Bool {
        get { flag(twoFingerUndoKey, default: true) }
        set { set(twoFingerUndoKey, newValue) }
    }

    static var isThreeFingerRedoEnabled: Bool {
        get { flag(threeFingerRedoKey, default: true) }
        set { set(threeFingerRedoKey, newValue) }
    }

    static var isScribbleEraseEnabled: Bool {
        get { flag(scribbleEraseKey, default: false) }
        set { set(scribbleEraseKey, newValue) }
    }
}

/// Procreate-style touch undo: tap two fingers to undo, tap three to redo. Keep the fingers down and
/// it keeps going, faster and faster, until they lift.
///
/// Older builds undid on a double-tap of the screen, which a resting palm could trigger mid-sentence
/// (and which also wiped any dots written in the last second). These gestures ignore palm-sized
/// contacts and anything that starts while, or just after, the Pencil is on the glass.
@MainActor
final class TouchUndoGestures: NSObject, UIGestureRecognizerDelegate {
    enum Action { case undo, redo }

    let undoTap = UITapGestureRecognizer()
    let undoHold = UILongPressGestureRecognizer()
    let redoTap = UITapGestureRecognizer()
    let redoHold = UILongPressGestureRecognizer()
    private let pencilWatcher = PencilActivityWatcher.make()
    /// On iPads that sense a hovering Pencil, a hand coming down to write is ignored before the tip lands.
    private let hover = UIHoverGestureRecognizer()
    private weak var canvas: PKCanvasView?
    private var burst: Task<Void, Never>?
    private let haptics = UISelectionFeedbackGenerator()

    /// Performs the action on the canvas; returns false when there was nothing to undo/redo.
    /// Defaults to the canvas's own undo manager.
    var perform: ((Action, PKCanvasView) -> Bool)?
    /// Called once when a burst ends, so callers can save straight away.
    var onBurstEnded: (() -> Void)?

    /// Hold this long before the burst starts (Procreate's feel).
    static let holdDelay: TimeInterval = 0.4
    /// First and fastest gap between repeated undos while held.
    static let burstStartInterval: TimeInterval = 0.22
    static let burstMinInterval: TimeInterval = 0.05
    static let burstAcceleration: Double = 0.85
    /// Fingertips are roughly 5-15 pt in radius; a palm or the side of the hand is much bigger.
    static let maxFingerRadius: CGFloat = 30
    /// Finger gestures that start this soon after the Pencil lifts are taken as the palm, not a gesture.
    static let pencilQuietPeriod: TimeInterval = 0.25

    /// Gap before burst step `n` (0-based, after the first immediate step).
    static func burstInterval(step n: Int) -> TimeInterval {
        max(burstMinInterval, burstStartInterval * pow(burstAcceleration, Double(n)))
    }

    override init() {
        super.init()
        for (tap, hold, fingers) in [(undoTap, undoHold, 2), (redoTap, redoHold, 3)] {
            tap.numberOfTouchesRequired = fingers
            tap.numberOfTapsRequired = 1
            hold.numberOfTouchesRequired = fingers
            hold.minimumPressDuration = Self.holdDelay
            hold.allowableMovement = 16
            for recognizer in [tap, hold] as [UIGestureRecognizer] {
                recognizer.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
                recognizer.cancelsTouchesInView = false
                recognizer.delaysTouchesEnded = false
                recognizer.delegate = self
            }
            // A tap only counts once a hold is ruled out (i.e. the fingers lifted quickly).
            tap.require(toFail: hold)
        }
        // Three fingers landing a moment apart must never also undo.
        undoTap.require(toFail: redoTap)
        undoTap.addTarget(self, action: #selector(undoTapped))
        redoTap.addTarget(self, action: #selector(redoTapped))
        undoHold.addTarget(self, action: #selector(undoHeld(_:)))
        redoHold.addTarget(self, action: #selector(redoHeld(_:)))
        hover.addTarget(self, action: #selector(hovered(_:)))
        hover.cancelsTouchesInView = false
        hover.delegate = self
    }

    func attach(to canvas: PKCanvasView) {
        self.canvas = canvas
        for recognizer in [undoTap, undoHold, redoTap, redoHold, pencilWatcher, hover] as [UIGestureRecognizer] {
            canvas.addGestureRecognizer(recognizer)
        }
    }

    private func isEnabled(_ action: Action) -> Bool {
        action == .undo ? PencilSettings.isTwoFingerUndoEnabled : PencilSettings.isThreeFingerRedoEnabled
    }

    @objc private func undoTapped() { fire(.undo) }
    @objc private func redoTapped() { fire(.redo) }
    @objc private func undoHeld(_ gesture: UILongPressGestureRecognizer) { held(gesture, .undo) }
    @objc private func redoHeld(_ gesture: UILongPressGestureRecognizer) { held(gesture, .redo) }

    @objc private func hovered(_ gesture: UIHoverGestureRecognizer) {
        // A trackpad pointer hovers at height 0; only a Pencil above the glass counts.
        if gesture.zOffset > 0, gesture.state == .began || gesture.state == .changed { pencilWatcher.noteActivity() }
    }

    @discardableResult
    private func fire(_ action: Action) -> Bool {
        guard isEnabled(action), let canvas, !pencilWatcher.isBusy(quietPeriod: Self.pencilQuietPeriod) else { return false }
        if action == .undo, canvas.drawingPolicy != .pencilOnly {
            // With finger drawing on, the first finger may have left a dot before the second landed.
            Self.removeFreshFingerDots(on: canvas)
        }
        if let perform { return perform(action, canvas) }
        return Self.defaultPerform(action, on: canvas)
    }

    static func defaultPerform(_ action: Action, on canvas: PKCanvasView) -> Bool {
        guard let undo = canvas.undoManager else { return false }
        switch action {
        case .undo:
            guard undo.canUndo else { return false }
            undo.undo()
        case .redo:
            guard undo.canRedo else { return false }
            undo.redo()
        }
        return true
    }

    private func held(_ gesture: UILongPressGestureRecognizer, _ action: Action) {
        switch gesture.state {
        case .began:
            guard fire(action) else { return }
            // Hold still while it rewinds: the page shouldn't drift or zoom under the fingers.
            canvas?.panGestureRecognizer.isEnabled = false
            canvas?.pinchGestureRecognizer?.isEnabled = false
            haptics.prepare()
            haptics.selectionChanged()
            burst?.cancel()
            burst = Task { [weak self] in
                var step = 0
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(Self.burstInterval(step: step)))
                    guard !Task.isCancelled, let self else { return }
                    guard self.fire(action) else { break }
                    self.haptics.selectionChanged()
                    step += 1
                }
            }
        case .ended, .cancelled, .failed:
            if burst != nil {
                burst?.cancel()
                burst = nil
                canvas?.panGestureRecognizer.isEnabled = true
                canvas?.pinchGestureRecognizer?.isEnabled = true
                onBurstEnded?()
            }
        default:
            break
        }
    }

    /// Tiny strokes made in the last half second (finger-drawing mode only), undone before the real undo.
    private static func removeFreshFingerDots(on canvas: PKCanvasView) {
        guard let undo = canvas.undoManager else { return }
        let dots = freshDots(in: canvas.drawing.strokes, now: Date())
        for _ in 0..<dots where undo.canUndo { undo.undo() }
    }

    /// How many of the last (up to two) strokes are just-made dots.
    static func freshDots(in strokes: [PKStroke], now: Date, maxSize: CGFloat = 14, maxAge: TimeInterval = 0.6) -> Int {
        var count = 0
        for stroke in strokes.reversed() {
            guard count < 2 else { break }
            let box = stroke.renderBounds
            guard !box.isNull, max(box.width, box.height) <= maxSize,
                  now.timeIntervalSince(stroke.path.creationDate) < maxAge else { break }
            count += 1
        }
        return count
    }

    // MARK: UIGestureRecognizerDelegate

    nonisolated func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        MainActor.assumeIsolated {
            guard gestureRecognizer !== pencilWatcher, gestureRecognizer !== hover else { return true }
            // Palms and the side of the hand are big; fingertips are small.
            return touch.majorRadius <= Self.maxFingerRadius
                && !pencilWatcher.isBusy(quietPeriod: Self.pencilQuietPeriod)
        }
    }

    nonisolated func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                                       shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        true
    }
}

/// Watches Pencil touches without ever recognizing, so finger gestures can tell when the Pencil is
/// writing (or just lifted) and ignore the palm resting beside it.
final class PencilActivityWatcher: UIGestureRecognizer {
    private var activeTouches = 0
    private var lastActivity: TimeInterval = 0

    /// Pencil only, and never holds up or cancels touches for anyone else.
    static func make() -> PencilActivityWatcher {
        let watcher = PencilActivityWatcher(target: nil, action: nil)
        watcher.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.pencil.rawValue)]
        watcher.cancelsTouchesInView = false
        watcher.delaysTouchesBegan = false
        watcher.delaysTouchesEnded = false
        return watcher
    }

    func noteActivity() {
        lastActivity = ProcessInfo.processInfo.systemUptime
    }

    func isBusy(quietPeriod: TimeInterval) -> Bool {
        activeTouches > 0 || ProcessInfo.processInfo.systemUptime - lastActivity < quietPeriod
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        activeTouches += touches.count
        lastActivity = ProcessInfo.processInfo.systemUptime
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        lastActivity = ProcessInfo.processInfo.systemUptime
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        lift(touches)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        lift(touches)
    }

    private func lift(_ touches: Set<UITouch>) {
        activeTouches = max(0, activeTouches - touches.count)
        lastActivity = ProcessInfo.processInfo.systemUptime
        if activeTouches == 0 { state = .failed }
    }

    override func reset() {
        super.reset()
        activeTouches = 0
    }

    override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool { false }
    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }
}

/// Attaches a `UIPencilInteraction` to a `PKCanvasView` so Apple Pencil barrel double-taps trigger Undo
/// when enabled, and falls back to `PKToolPicker`'s system behavior when disabled.
@MainActor
final class PencilDoubleTapInteraction: NSObject, UIPencilInteractionDelegate {
    let interaction = UIPencilInteraction()
    private weak var canvas: PKCanvasView?
    var onDoubleTap: (() -> Void)?

    var isEnabled: Bool {
        get { interaction.isEnabled }
        set { interaction.isEnabled = newValue }
    }

    override init() {
        super.init()
        interaction.delegate = self
        interaction.isEnabled = PencilSettings.isDoubleTapUndoEnabled
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(defaultsDidChange),
            name: PencilSettings.didChangeNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(defaultsDidChange),
            name: UserDefaults.didChangeNotification,
            object: nil
        )
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    func attach(to canvas: PKCanvasView) {
        self.canvas = canvas
        interaction.isEnabled = PencilSettings.isDoubleTapUndoEnabled
        if !(canvas.interactions.contains { $0 === interaction }) {
            canvas.addInteraction(interaction)
        }
    }

    @objc private nonisolated func defaultsDidChange() {
        if Thread.isMainThread {
            MainActor.assumeIsolated { self.syncWithDefaults() }
        } else {
            DispatchQueue.main.async { [weak self] in self?.syncWithDefaults() }
        }
    }

    private func syncWithDefaults() {
        let enabled = PencilSettings.isDoubleTapUndoEnabled
        if interaction.isEnabled != enabled {
            interaction.isEnabled = enabled
        }
    }

    func handleTap() {
        guard interaction.isEnabled else { return }
        if let onDoubleTap {
            onDoubleTap()
        } else {
            canvas?.undoManager?.undo()
        }
    }

    // MARK: UIPencilInteractionDelegate

    func pencilInteractionDidTap(_ interaction: UIPencilInteraction) {
        handleTap()
    }

    @available(iOS 17.5, *)
    func pencilInteraction(_ interaction: UIPencilInteraction, didReceiveTap tap: UIPencilInteraction.Tap) {
        handleTap()
    }
}
