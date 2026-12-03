import PencilKit
import UIKit

/// Shared UserDefaults persistence for Apple Pencil and touch gestures across all canvases and menus.
/// Every gesture is its own toggle, so each can be switched off independently.
enum PencilSettings {
    /// Squeeze/double-tap on the Apple Pencil's barrel. Off by default so the Pencil keeps its
    /// system action (switching to the eraser); a fresh key so earlier builds' "on" doesn't carry over.
    static let doubleTapUndoKey = "pencilBarrelDoubleTapUndo"
    /// Double-tap the screen with a finger.
    static let fingerDoubleTapUndoKey = "fingerDoubleTapUndo"
    /// Double-tap the screen with the Pencil tip (the two tap dots are removed, then one undo).
    static let pencilTipDoubleTapUndoKey = "pencilTipDoubleTapUndo"
    /// Scribble back and forth over ink to erase it.
    static let scribbleEraseKey = "scribbleToErase"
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

    static var isFingerDoubleTapUndoEnabled: Bool {
        get { flag(fingerDoubleTapUndoKey, default: true) }
        set { set(fingerDoubleTapUndoKey, newValue) }
    }

    static var isPencilTipDoubleTapUndoEnabled: Bool {
        get { flag(pencilTipDoubleTapUndoKey, default: true) }
        set { set(pencilTipDoubleTapUndoKey, newValue) }
    }

    static var isScribbleEraseEnabled: Bool {
        get { flag(scribbleEraseKey, default: true) }
        set { set(scribbleEraseKey, newValue) }
    }
}

/// Double-tapping the screen (finger or Pencil tip) undoes the last change, GoodNotes style.
/// A Pencil-tip double-tap leaves two tiny dots of ink behind; those are undone first so the
/// gesture itself never adds ink.
@MainActor
final class ScreenDoubleTapUndo: NSObject, UIGestureRecognizerDelegate {
    let fingerTap = UITapGestureRecognizer()
    let pencilTap = UITapGestureRecognizer()
    private weak var canvas: PKCanvasView?
    /// Performs the undo on the right canvas; defaults to the attached canvas's undo manager.
    var performUndo: ((PKCanvasView) -> Void)?

    /// Largest tap-dot (in drawing units) that counts as a tap rather than ink.
    static let maxDotSize: CGFloat = 14
    /// Two Pencil taps must land this close together (drawing units) to count, so a colon or "∴" never undoes.
    static let maxPencilTapSpread: CGFloat = 10

    override init() {
        super.init()
        for (recognizer, type) in [(fingerTap, UITouch.TouchType.direct), (pencilTap, .pencil)] {
            recognizer.numberOfTapsRequired = 2
            recognizer.allowedTouchTypes = [NSNumber(value: type.rawValue)]
            recognizer.cancelsTouchesInView = false
            recognizer.delaysTouchesEnded = false
            recognizer.delegate = self
        }
        fingerTap.addTarget(self, action: #selector(fingerDoubleTapped))
        pencilTap.addTarget(self, action: #selector(pencilDoubleTapped))
    }

    func attach(to canvas: PKCanvasView) {
        self.canvas = canvas
        canvas.addGestureRecognizer(fingerTap)
        canvas.addGestureRecognizer(pencilTap)
    }

    @objc private func fingerDoubleTapped() {
        guard PencilSettings.isFingerDoubleTapUndoEnabled, let canvas else { return }
        // With "Apple Pencil only" off a finger draws too, so clear its tap dots the same way.
        undoAfterRemovingTapDots(on: canvas, requireTightPair: false)
    }

    @objc private func pencilDoubleTapped() {
        guard PencilSettings.isPencilTipDoubleTapUndoEnabled, let canvas, canvas.tool is PKInkingTool else { return }
        undoAfterRemovingTapDots(on: canvas, requireTightPair: true)
    }

    private func undoAfterRemovingTapDots(on canvas: PKCanvasView, requireTightPair: Bool) {
        // PencilKit commits the second dot just after the tap is recognized.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self, weak canvas] in
            guard let self, let canvas, let undo = canvas.undoManager else { return }
            let dots = Self.trailingTapDots(in: canvas.drawing.strokes, now: Date())
            if requireTightPair {
                // A real Pencil double-tap leaves two dots on the same spot.
                guard dots.count == 2, dots[0].distance(to: dots[1]) <= Self.maxPencilTapSpread else { return }
            }
            for _ in dots where undo.canUndo { undo.undo() }
            if let performUndo = self.performUndo { performUndo(canvas) } else if undo.canUndo { undo.undo() }
        }
    }

    /// Centers of the last (up to two) strokes that are just-made tap dots.
    static func trailingTapDots(in strokes: [PKStroke], now: Date) -> [CGPoint] {
        var centers: [CGPoint] = []
        for stroke in strokes.reversed() {
            guard centers.count < 2 else { break }
            let box = stroke.renderBounds
            guard !box.isNull, max(box.width, box.height) <= maxDotSize,
                  now.timeIntervalSince(stroke.path.creationDate) < 1.2 else { break }
            centers.append(CGPoint(x: box.midX, y: box.midY))
        }
        return centers
    }

    nonisolated func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                                       shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        true
    }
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
