// OWNER: App workstream (P2). The inspector's continuously changing controls, in AppKit: the scrubby number
// and the slider. They follow their parameter's `ParamCell` themselves, so a value that changes many times
// a second (a scrub here, a drag in the program monitor, playback through keyframes) redraws one small
// AppKit view and never invalidates SwiftUI: the row's SwiftUI body reads only what changes rarely (whether
// the value is animated, its keyframe times). A drag on the number is handled by the view's own mouse
// events, not by a SwiftUI gesture, which keeps SwiftUI's event handling off the scrub's path too.
import AppKit
import KinemaCore
import Observation
import SwiftUI

// MARK: - Following a cell

/// Calls `changed` on the main actor after `cell`'s value changes, from AppKit, never inside a SwiftUI update
/// (reading the cell inside one would make SwiftUI observe it again).
@MainActor
final class CellFollower {
    private weak var cell: ParamCell?
    private var generation = 0
    var changed: () -> Void = {}

    /// Starts following `cell` (nil stops). Arms on the next turn of the run loop, outside the caller's
    /// update.
    func follow(_ cell: ParamCell?) {
        guard cell !== self.cell else { return }
        self.cell = cell
        generation += 1
        let armed = generation
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.generation == armed else { return }
                self.arm()
                self.changed()
            }
        }
    }

    private func arm() {
        guard let cell else { return }
        let armed = generation
        withObservationTracking {
            _ = cell.animated
            _ = cell.timing
        } onChange: { [weak self] in
            // Fires before the change lands: read it on the next turn.
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.generation == armed else { return }
                    self.arm()
                    self.changed()
                }
            }
        }
    }
}

// MARK: - Scrubby number

/// A number you drag left and right or click to type into, drawn in the scrub colour, with its unit.
@MainActor
final class ScrubNumberView: NSView, NSTextFieldDelegate {
    var text = "" { didSet { if text != oldValue { textChanged() } } }
    var unit = "" { didSet { if unit != oldValue { textChanged() } } }
    var isEnabled = true { didSet { if isEnabled != oldValue { needsDisplay = true; window?.invalidateCursorRects(for: self) } } }
    var accessibilityName = "" {
        didSet {
            setAccessibilityLabel(accessibilityName)
            ControlLocator.shared.register(accessibilityName, view: self)
        }
    }
    /// The value the text shows (what a drag starts from and typing is read against).
    var value: ParamValue = .number(0)

    var onBegin: () -> Void = {}
    /// The drag's total horizontal distance in points from where it began, the value it began at, and
    /// whether ⇧ (faster) or ⌥ (finer) is held.
    var onScrub: (_ base: ParamValue, _ distance: Double, _ fast: Bool, _ fine: Bool) -> Void = { _, _, _, _ in }
    var onEnd: () -> Void = {}
    /// Typed text, and the value it replaces.
    var onType: (_ text: String, _ current: ParamValue) -> Void = { _, _ in }

    private var dragStart: CGPoint?
    private var dragBase: ParamValue?
    private var isDragging = false { didSet { if isDragging != oldValue { needsDisplay = true } } }
    private var editor: NSTextField?

    private static let valueFont = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
    private static let unitFont = NSFont.systemFont(ofSize: 11, weight: .medium)
    private static var widths: [String: CGFloat] = [:]

    override init(frame: NSRect) {
        super.init(frame: frame)
        setAccessibilityElement(true)
        setAccessibilityRole(.incrementor)
        toolTip = "Drag to change, or click to type a value (⇧ faster, ⌥ finer)"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("created in code") }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { isEnabled }
    override var canBecomeKeyView: Bool { isEnabled }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// The width a text of this shape takes: digits are monospaced, so the width changes only when the
    /// number of digits does, and SwiftUI lays the row out again only then.
    private static func width(of string: String, font: NSFont) -> CGFloat {
        guard !string.isEmpty else { return 0 }
        let shape = String(string.map { $0.isNumber ? "0" : $0 }) + "|\(font.pointSize)"
        if let width = widths[shape] { return width }
        let width = ceil((string as NSString).size(withAttributes: [.font: font]).width)
        if widths.count > 512 { widths.removeAll() }
        widths[shape] = width
        return width
    }

    private var contentWidth: CGFloat {
        let valueWidth = Self.width(of: text, font: Self.valueFont)
        let unitWidth = unit.isEmpty ? 0 : 1 + Self.width(of: unit, font: Self.unitFont)
        return valueWidth + unitWidth
    }

    override var intrinsicContentSize: NSSize {
        let width = editor == nil ? contentWidth : max(contentWidth, 44)
        return NSSize(width: width + Theme.space1 * 2, height: 20)
    }

    private var shownWidth: CGFloat = -1

    private func textChanged() {
        setAccessibilityValue(unit.isEmpty ? text : "\(text) \(unit)")
        let width = contentWidth
        if width != shownWidth {
            shownWidth = width
            invalidateIntrinsicContentSize()
        }
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard editor == nil else { return }
        let color = isEnabled ? Theme.NS.accent : Theme.NS.muted
        var attributes: [NSAttributedString.Key: Any] = [.font: Self.valueFont, .foregroundColor: color]
        if isDragging {
            attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue
            attributes[.underlineColor] = color
        }
        let valueSize = (text as NSString).size(withAttributes: attributes)
        let x = Theme.space1
        (text as NSString).draw(at: CGPoint(x: x, y: ((bounds.height - valueSize.height) / 2).rounded()), withAttributes: attributes)
        guard !unit.isEmpty else { return }
        let unitAttributes: [NSAttributedString.Key: Any] = [.font: Self.unitFont, .foregroundColor: Theme.NS.muted]
        let unitSize = (unit as NSString).size(withAttributes: unitAttributes)
        let unitX = x + Self.width(of: text, font: Self.valueFont) + 1
        // Sit the unit on the value's baseline.
        let baseline = ((bounds.height - valueSize.height) / 2).rounded() + Self.valueFont.ascender
        (unit as NSString).draw(at: CGPoint(x: unitX, y: baseline - Self.unitFont.ascender), withAttributes: unitAttributes)
        _ = unitSize
    }

    override func drawFocusRingMask() {
        NSBezierPath(roundedRect: bounds, xRadius: Theme.radiusSmall, yRadius: Theme.radiusSmall).fill()
    }
    override var focusRingMaskBounds: NSRect { bounds }

    override func resetCursorRects() {
        if isEnabled, editor == nil { addCursorRect(bounds, cursor: .resizeLeftRight) }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if !accessibilityName.isEmpty { ControlLocator.shared.register(accessibilityName, view: self) }
    }

    // MARK: Mouse

    override func mouseDown(with event: NSEvent) {
        guard isEnabled, editor == nil else { return super.mouseDown(with: event) }
        dragStart = convert(event.locationInWindow, from: nil)
        dragBase = value
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = dragStart, let base = dragBase else { return }
        let point = convert(event.locationInWindow, from: nil)
        let distance = point.x - start.x
        if !isDragging {
            guard abs(distance) >= 2 else { return }
            isDragging = true
            onBegin()
        }
        let flags = event.modifierFlags
        onScrub(base, Double(distance), flags.contains(.shift), flags.contains(.option))
    }

    override func mouseUp(with event: NSEvent) {
        defer { dragStart = nil; dragBase = nil }
        if isDragging {
            isDragging = false
            onEnd()
        } else if dragStart != nil {
            beginEditing()
        }
    }

    // MARK: Keyboard and accessibility

    override func keyDown(with event: NSEvent) {
        guard isEnabled else { return super.keyDown(with: event) }
        switch event.keyCode {
        case 36, 76, 49: beginEditing()             // Return, Enter, Space
        case 126, 124: step(1, event.modifierFlags)  // Up, Right
        case 125, 123: step(-1, event.modifierFlags) // Down, Left
        default: super.keyDown(with: event)
        }
    }

    private func step(_ direction: Double, _ flags: NSEvent.ModifierFlags = []) {
        onBegin()
        onScrub(value, direction * 10, flags.contains(.shift), flags.contains(.option))
        onEnd()
    }

    override func accessibilityPerformIncrement() -> Bool { step(1); return true }
    override func accessibilityPerformDecrement() -> Bool { step(-1); return true }
    override func accessibilityPerformPress() -> Bool { beginEditing(); return true }

    // MARK: Typing

    private func beginEditing() {
        guard isEnabled, editor == nil else { return }
        let field = NSTextField(string: text)
        field.font = Self.valueFont
        field.isBordered = false
        field.focusRingType = .none
        field.drawsBackground = true
        field.backgroundColor = Theme.NS.stage
        field.delegate = self
        field.setAccessibilityLabel(accessibilityName)
        editor = field
        addSubview(field)
        invalidateIntrinsicContentSize()
        needsLayout = true
        needsDisplay = true
        window?.invalidateCursorRects(for: self)
        window?.makeFirstResponder(field)
        field.currentEditor()?.selectAll(nil)
    }

    override func layout() {
        super.layout()
        editor?.frame = bounds.insetBy(dx: 0, dy: 1)
    }

    private func endEditing(commit: Bool) {
        guard let field = editor else { return }
        editor = nil
        let typed = field.stringValue
        field.delegate = nil
        field.removeFromSuperview()
        invalidateIntrinsicContentSize()
        needsDisplay = true
        window?.invalidateCursorRects(for: self)
        if window?.firstResponder == nil || window?.firstResponder === field.currentEditor() { window?.makeFirstResponder(self) }
        if commit { onType(typed, value) }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if selector == #selector(cancelOperation(_:)) { endEditing(commit: false); window?.makeFirstResponder(self); return true }
        if selector == #selector(insertNewline(_:)) { endEditing(commit: true); window?.makeFirstResponder(self); return true }
        return false
    }

    func controlTextDidEndEditing(_ notification: Notification) { endEditing(commit: true) }
}

/// A scrubby number that shows its parameter's value as the value changes (see the file's note).
struct LiveScrubField: NSViewRepresentable {
    let cell: ParamCell?
    /// The value now (read when the cell changes, from AppKit), and the text for a value.
    let read: @MainActor () -> ParamValue
    /// What to show before the cell is followed (from the inspector's last refresh; not observed).
    let initial: ParamValue
    let format: @MainActor (ParamValue) -> String
    var unit = ""
    let accessibilityName: String
    var isEnabled = true
    var onBegin: () -> Void
    var onScrub: (ParamValue, Double, Bool, Bool) -> Void
    var onEnd: () -> Void
    var onType: (String, ParamValue) -> Void

    final class Coordinator {
        let follower = CellFollower()
        var read: @MainActor () -> ParamValue = { .number(0) }
        var format: @MainActor (ParamValue) -> String = { _ in "" }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> ScrubNumberView {
        let view = ScrubNumberView()
        view.value = initial
        view.text = format(initial)
        let coordinator = context.coordinator
        coordinator.follower.changed = { [weak view, weak coordinator] in
            guard let view, let coordinator else { return }
            let value = coordinator.read()
            view.value = value
            view.text = coordinator.format(value)
        }
        return view
    }

    func updateNSView(_ view: ScrubNumberView, context: Context) {
        let coordinator = context.coordinator
        coordinator.read = read
        coordinator.format = format
        view.unit = unit
        view.accessibilityName = accessibilityName
        view.isEnabled = isEnabled
        view.onBegin = onBegin
        view.onScrub = onScrub
        view.onEnd = onEnd
        view.onType = onType
        if cell == nil {
            view.value = initial
            view.text = format(initial)
        }
        coordinator.follower.follow(cell)
        // The playhead or the formatting may have changed: catch up after this update.
        DispatchQueue.main.async { [weak view] in
            MainActor.assumeIsolated {
                guard let view, cell != nil else { return }
                let value = coordinator.read()
                view.value = value
                view.text = coordinator.format(value)
            }
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView view: ScrubNumberView, context: Context) -> CGSize? {
        view.intrinsicContentSize
    }
}

// MARK: - Slider

/// The inspector's small slider: reports the start and end of a drag, and ignores the cell while dragged.
@MainActor
final class InspectorSlider: NSSlider {
    var onBegin: () -> Void = {}
    var onEnd: () -> Void = {}
    private(set) var isTracking = false

    override func mouseDown(with event: NSEvent) {
        isTracking = true
        onBegin()
        super.mouseDown(with: event) // Tracks until the mouse goes up.
        isTracking = false
        onEnd()
    }
}

struct LiveSlider: NSViewRepresentable {
    let cell: ParamCell?
    let range: ClosedRange<Double>
    let read: @MainActor () -> Double
    let initial: Double
    let accessibilityName: String
    var onBegin: () -> Void
    var onChange: (Double) -> Void
    var onEnd: () -> Void

    final class Coordinator: NSObject {
        let follower = CellFollower()
        var read: @MainActor () -> Double = { 0 }
        var onChange: (Double) -> Void = { _ in }
        @objc func moved(_ sender: NSSlider) { onChange(sender.doubleValue) }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> InspectorSlider {
        let slider = InspectorSlider(value: clamp(initial), minValue: range.lowerBound, maxValue: range.upperBound,
                                     target: context.coordinator, action: #selector(Coordinator.moved(_:)))
        slider.controlSize = .mini
        slider.isContinuous = true
        let coordinator = context.coordinator
        coordinator.follower.changed = { [weak slider, weak coordinator] in
            guard let slider, let coordinator, !slider.isTracking else { return }
            let value = min(max(coordinator.read(), slider.minValue), slider.maxValue)
            if slider.doubleValue != value { slider.doubleValue = value }
        }
        return slider
    }

    private func clamp(_ value: Double) -> Double { min(max(value, range.lowerBound), range.upperBound) }

    func updateNSView(_ slider: InspectorSlider, context: Context) {
        let coordinator = context.coordinator
        coordinator.read = read
        coordinator.onChange = onChange
        if slider.minValue != range.lowerBound { slider.minValue = range.lowerBound }
        if slider.maxValue != range.upperBound { slider.maxValue = range.upperBound }
        slider.onBegin = onBegin
        slider.onEnd = onEnd
        slider.setAccessibilityLabel(accessibilityName)
        if cell == nil, !slider.isTracking { slider.doubleValue = clamp(initial) }
        coordinator.follower.follow(cell)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView slider: InspectorSlider, context: Context) -> CGSize? {
        CGSize(width: min(max(proposal.width ?? 110, 36), 110), height: slider.intrinsicContentSize.height)
    }
}
