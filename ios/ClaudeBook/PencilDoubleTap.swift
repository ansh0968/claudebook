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
///
/// Every recognized gesture shows a small label ("Undo", "Nothing to undo"), so it's clear it landed.
@MainActor
final class TouchUndoGestures: NSObject, UIGestureRecognizerDelegate {
    enum Action { case undo, redo }

    let undoTap = UITapGestureRecognizer()
    let undoHold = UILongPressGestureRecognizer()
    let redoTap = UITapGestureRecognizer()
    let redoHold = UILongPressGestureRecognizer()
    private let watcher = TouchWatcher.make()
    private weak var canvas: PKCanvasView?
    private var burst: Task<Void, Never>?
    private let pill = GesturePill()

    /// What the last multi-finger touch looked like and what came of it. Shown with the gesture settings,
    /// because how big a finger reads differs between iPads and hands.
    nonisolated static let lastReportKey = "lastMultiFingerTouch"
    private var outcome: String?

    /// Hold this long before the burst starts (Procreate's feel).
    static let holdDelay: TimeInterval = 0.4
    /// First and fastest gap between repeated undos while held.
    static let burstStartInterval: TimeInterval = 0.22
    static let burstMinInterval: TimeInterval = 0.05
    static let burstAcceleration: Double = 0.85
    /// Contact radius, as measured on an iPad: a fingertip tap is about 12-26 pt, a finger pressed flat
    /// 51-64, and a hand resting to write 115-270 (qiita.com/yimajo/items/ce6ae6c2159deb69a781).
    static let maxFingerRadius: CGFloat = 85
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
            hold.allowableMovement = 24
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
    }

    func attach(to canvas: PKCanvasView) {
        self.canvas = canvas
        watcher.onFingersLanded = { [weak self] in self?.outcome = nil }
        watcher.onFingersLifted = { [weak self] summary in
            Task {
                // A tap is only recognized once the fingers have lifted.
                try? await Task.sleep(for: .milliseconds(500))
                UserDefaults.standard.set("\(summary), \(self?.outcome ?? "no gesture")", forKey: Self.lastReportKey)
            }
        }
        for recognizer in [undoTap, undoHold, redoTap, redoHold, watcher] as [UIGestureRecognizer] {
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

    @discardableResult
    private func fire(_ action: Action) -> Bool {
        guard isEnabled(action), let canvas else { return report("turned off", false) }
        guard !watcher.pencilBusy(within: Self.pencilQuietPeriod) else { return report("ignored, Pencil in use", false) }
        guard !watcher.fingerBecamePalm else { return report("ignored, looked like a palm", false) }
        if action == .undo, canvas.drawingPolicy != .pencilOnly {
            // With finger drawing on, the first finger may have left a dot before the second landed.
            Self.removeFreshFingerDots(on: canvas)
        }
        let done = Self.perform(action, on: canvas)
        let label = action == .undo ? (done ? "Undo" : "Nothing to undo") : (done ? "Redo" : "Nothing to redo")
        pill.show(label, over: canvas)
        return report(label, done)
    }

    private func report(_ outcome: String, _ result: Bool) -> Bool {
        // Keep "Undo" when a hold simply runs out of things to undo.
        if self.outcome == nil { self.outcome = outcome }
        return result
    }

    static func perform(_ action: Action, on canvas: PKCanvasView) -> Bool {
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
            burst?.cancel()
            burst = Task { [weak self] in
                var step = 0
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(Self.burstInterval(step: step)))
                    guard !Task.isCancelled, let self else { return }
                    guard self.fire(action) else { break }
                    step += 1
                }
            }
        case .ended, .cancelled, .failed:
            if burst != nil {
                burst?.cancel()
                burst = nil
                canvas?.panGestureRecognizer.isEnabled = true
                canvas?.pinchGestureRecognizer?.isEnabled = true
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

    /// A finger, pressed lightly or flat, rather than a palm or the side of the hand.
    static func isFinger(radius: CGFloat) -> Bool { radius <= maxFingerRadius }

    // MARK: UIGestureRecognizerDelegate

    nonisolated func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        MainActor.assumeIsolated {
            Self.isFinger(radius: touch.majorRadius) && !watcher.pencilBusy(within: Self.pencilQuietPeriod)
        }
    }

    nonisolated func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                                       shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        true
    }
}

/// Watches Pencil and finger touches without ever recognizing, so the undo gestures can tell when the
/// Pencil is writing (or just lifted) and when a "finger" turns out to be a palm settling down.
final class TouchWatcher: UIGestureRecognizer {
    private var pencils = Set<ObjectIdentifier>()
    private var fingers = Set<ObjectIdentifier>()
    private var lastPencil: TimeInterval = 0
    private var mostFingers = 0
    private var largestRadius: CGFloat = 0
    /// A contact that landed finger-sized has since spread to palm size.
    private(set) var fingerBecamePalm = false
    var onFingersLanded: (() -> Void)?
    /// Called with a short description once two or more fingers have all lifted.
    var onFingersLifted: ((String) -> Void)?

    /// Never holds up or cancels touches for anyone else.
    static func make() -> TouchWatcher {
        let watcher = TouchWatcher(target: nil, action: nil)
        watcher.allowedTouchTypes = [UITouch.TouchType.pencil, .direct].map { NSNumber(value: $0.rawValue) }
        watcher.cancelsTouchesInView = false
        watcher.delaysTouchesBegan = false
        watcher.delaysTouchesEnded = false
        return watcher
    }

    func pencilBusy(within quietPeriod: TimeInterval) -> Bool {
        !pencils.isEmpty || ProcessInfo.processInfo.systemUptime - lastPencil < quietPeriod
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        for touch in touches {
            if touch.type == .pencil {
                pencils.insert(ObjectIdentifier(touch))
                lastPencil = ProcessInfo.processInfo.systemUptime
            } else {
                if fingers.isEmpty {
                    mostFingers = 0
                    largestRadius = 0
                    fingerBecamePalm = false
                    onFingersLanded?()
                }
                fingers.insert(ObjectIdentifier(touch))
                mostFingers = max(mostFingers, fingers.count)
                largestRadius = max(largestRadius, touch.majorRadius)
            }
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        for touch in touches {
            if touch.type == .pencil {
                lastPencil = ProcessInfo.processInfo.systemUptime
            } else {
                let wasFinger = TouchUndoGestures.isFinger(radius: largestRadius)
                largestRadius = max(largestRadius, touch.majorRadius)
                if wasFinger, !TouchUndoGestures.isFinger(radius: largestRadius) { fingerBecamePalm = true }
            }
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) { lift(touches) }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) { lift(touches) }

    private func lift(_ touches: Set<UITouch>) {
        let hadFingers = !fingers.isEmpty
        for touch in touches {
            if touch.type == .pencil { lastPencil = ProcessInfo.processInfo.systemUptime }
            pencils.remove(ObjectIdentifier(touch))
            fingers.remove(ObjectIdentifier(touch))
        }
        if hadFingers, fingers.isEmpty, mostFingers >= 2 {
            onFingersLifted?("\(mostFingers) touches, biggest \(Int(largestRadius.rounded())) pt")
        }
        if pencils.isEmpty, fingers.isEmpty { state = .failed }
    }

    /// Sizes are kept until the next finger lands: a tap is judged after the fingers have lifted.
    override func reset() {
        super.reset()
        pencils.removeAll()
        fingers.removeAll()
    }

    override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool { false }
    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }
}

/// The little "Undo" label at the top of the page, like Procreate's.
@MainActor
final class GesturePill {
    private let label = UILabel()
    private var hideTask: Task<Void, Never>?

    init() {
        label.font = .preferredFont(forTextStyle: .footnote)
        label.textColor = .systemBackground
        label.backgroundColor = UIColor.label.withAlphaComponent(0.75)
        label.textAlignment = .center
        label.layer.cornerRadius = 14
        label.clipsToBounds = true
        label.isUserInteractionEnabled = false
        label.accessibilityIdentifier = "gesture.pill"
    }

    func show(_ text: String, over canvas: UIView) {
        guard let host = canvas.superview else { return }
        if label.superview !== host { host.addSubview(label) }
        host.bringSubviewToFront(label)
        label.text = text
        let width = label.intrinsicContentSize.width + 28
        label.frame = CGRect(x: canvas.frame.midX - width / 2, y: canvas.frame.minY + 14, width: width, height: 28)
        label.alpha = 1
        hideTask?.cancel()
        hideTask = Task { [label] in
            try? await Task.sleep(for: .milliseconds(700))
            guard !Task.isCancelled else { return }
            UIView.animate(withDuration: 0.2) { label.alpha = 0 }
        }
    }
}

/// PencilKit's canvas without iPadOS's own three-finger editing gestures (tap for the edit bar, swipe or
/// double-tap to undo), which would compete with three-finger redo.
final class InkCanvasView: PKCanvasView {
    override var editingInteractionConfiguration: UIEditingInteractionConfiguration { .none }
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
