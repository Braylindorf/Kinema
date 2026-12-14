// OWNER: App workstream (W7). The inspector's controls: scrubby numbers (drag the number, click to type),
// the angle dial, the curve editor, and the editor object that turns drags into one undo step each and
// bursts of discrete changes (a colour panel, typing) into one step after a pause.
import AppKit
import KinemaCore
import SwiftUI

/// Edits values of the active timeline through the session: drags preview through an interactive edit,
/// bursts coalesce into one undo step.
@MainActor
final class ParamEditor {
    let session: EditorSession
    private var change: InteractiveChange?
    private var name = "Change Value"
    private var settle: DispatchWorkItem?

    init(session: EditorSession) { self.session = session }

    /// Starts a drag (or reuses the burst in progress).
    func begin(_ name: String = "Change Value") {
        settle?.cancel()
        if change == nil { change = InteractiveChange(session) }
        self.name = name
    }

    func update(_ body: (inout Timeline) -> Void) {
        if change == nil { begin(name) }
        change?.update(body)
    }

    func end() {
        settle?.cancel()
        change?.commit(name)
        change = nil
    }

    /// A discrete change that may come in a burst: applied now, recorded as one step once the burst
    /// pauses for `delay` seconds.
    func burst(_ name: String, delay: Double = 0.5, _ body: @escaping (inout Timeline) -> Void) {
        begin(name)
        change?.update(body)
        let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.end() } }
        settle = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// One discrete change, recorded at once.
    func set(_ name: String, _ body: (inout Timeline) -> Void) {
        end()
        session.editTimeline(name, body)
    }
}

/// A number you can drag left and right, or click to type into, shown in the scrub colour: the AppKit
/// `ScrubNumberView` (LiveValueControls.swift) given its text by SwiftUI. Values that change many times a
/// second use `LiveScrubField`, which follows its parameter itself.
struct ScrubField: NSViewRepresentable {
    var text: String
    var unit: String = ""
    var accessibilityName: String
    var isEnabled = true
    /// Called with the drag's total horizontal distance in points, and whether ⇧ (fast) or ⌥ (fine) is held.
    var onScrub: (Double, Bool, Bool) -> Void
    var onBegin: () -> Void = {}
    var onEnd: () -> Void = {}
    var onType: (String) -> Void

    func makeNSView(context: Context) -> ScrubNumberView { ScrubNumberView() }

    func updateNSView(_ view: ScrubNumberView, context: Context) {
        view.text = text
        view.unit = unit
        view.accessibilityName = accessibilityName
        view.isEnabled = isEnabled
        let onScrub = onScrub, onType = onType
        view.onBegin = onBegin
        view.onScrub = { _, distance, fast, fine in onScrub(distance, fast, fine) }
        view.onEnd = onEnd
        view.onType = { text, _ in onType(text) }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView view: ScrubNumberView, context: Context) -> CGSize? {
        view.intrinsicContentSize
    }
}

/// A small dial for angles: drag around it to turn.
struct AngleDial: View {
    var degrees: Double
    var onBegin: () -> Void
    var onChange: (Double) -> Void
    var onEnd: () -> Void
    @State private var startAngle: Double?
    @State private var startValue = 0.0

    var body: some View {
        GeometryReader { geometry in
            let size = min(geometry.size.width, geometry.size.height)
            let center = CGPoint(x: geometry.size.width / 2, y: geometry.size.height / 2)
            ZStack {
                Circle().strokeBorder(Theme.lineStrong, lineWidth: 1).background(Circle().fill(Theme.field))
                Path { path in
                    let r = degrees * .pi / 180
                    path.move(to: center)
                    // 0° points up; clockwise is positive (y down).
                    path.addLine(to: CGPoint(x: center.x + sin(r) * size / 2 * 0.8, y: center.y - cos(r) * size / 2 * 0.8))
                }
                .stroke(Theme.scrubValue, style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
            }
            .contentShape(Circle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                let angle = atan2(value.location.x - center.x, center.y - value.location.y) * 180 / .pi
                if startAngle == nil { startAngle = angle; startValue = degrees; onBegin() }
                var delta = angle - (startAngle ?? angle)
                if delta > 180 { delta -= 360 } else if delta < -180 { delta += 360 }
                var next = startValue + delta
                if NSEvent.modifierFlags.contains(.shift) { next = (next / 15).rounded() * 15 }
                onChange(next)
            }.onEnded { _ in
                startAngle = nil
                onEnd()
            })
        }
        .frame(width: 22, height: 22)
        .accessibilityHidden(true)
    }
}

/// A tone curve: drag points, click to add one, double-click a point to remove it.
struct CurveEditor: View {
    var points: [CurvePoint]
    var onBegin: () -> Void
    var onChange: ([CurvePoint]) -> Void
    var onEnd: () -> Void
    @State private var dragIndex: Int?
    @State private var working: [CurvePoint] = []

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let shown = dragIndex == nil ? (points.isEmpty ? CurveEditing.identity : points) : working
            ZStack {
                RoundedRectangle(cornerRadius: Theme.radiusSmall).fill(Theme.field)
                Path { path in
                    for i in 1..<4 {
                        let x = size.width * CGFloat(i) / 4, y = size.height * CGFloat(i) / 4
                        path.move(to: CGPoint(x: x, y: 0)); path.addLine(to: CGPoint(x: x, y: size.height))
                        path.move(to: CGPoint(x: 0, y: y)); path.addLine(to: CGPoint(x: size.width, y: y))
                    }
                }
                .stroke(Theme.line, lineWidth: 1)
                Path { path in
                    path.move(to: CGPoint(x: 0, y: size.height)); path.addLine(to: CGPoint(x: size.width, y: 0))
                }
                .stroke(Theme.line, style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
                Path { path in
                    let steps = 64
                    for step in 0...steps {
                        let x = Double(step) / Double(steps)
                        let p = CGPoint(x: x * size.width, y: (1 - CurveEditing.evaluate(shown, at: x)) * size.height)
                        if step == 0 { path.move(to: p) } else { path.addLine(to: p) }
                    }
                }
                .stroke(Theme.fg, lineWidth: 1.5)
                ForEach(shown.indices, id: \.self) { index in
                    Circle().fill(dragIndex == index ? Theme.accent : Theme.surface)
                        .overlay(Circle().strokeBorder(Theme.fg, lineWidth: 1.5))
                        .frame(width: 9, height: 9)
                        .position(x: shown[index].x * size.width, y: (1 - shown[index].y) * size.height)
                        .onTapGesture(count: 2) {
                            onBegin()
                            onChange(CurveEditing.removing(index, from: shown))
                            onEnd()
                        }
                }
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                let p = CurvePoint(x: min(max(value.location.x / size.width, 0), 1), y: min(max(1 - value.location.y / size.height, 0), 1))
                if dragIndex == nil {
                    var base = points.isEmpty ? CurveEditing.identity : points
                    let near = base.indices.min { hypot(base[$0].x - p.x, base[$0].y - p.y) < hypot(base[$1].x - p.x, base[$1].y - p.y) }
                    if let near, hypot((base[near].x - p.x) * size.width, (base[near].y - p.y) * size.height) < 10 {
                        dragIndex = near
                    } else {
                        guard base.count < CurvePoint.maximumCount else { return }
                        let added = CurveEditing.adding(p.x, y: p.y, to: base)
                        base = added.0
                        dragIndex = added.1
                    }
                    working = base
                    onBegin()
                }
                if let index = dragIndex {
                    working = CurveEditing.moving(index, to: p, in: working)
                    onChange(working)
                }
            }.onEnded { _ in
                guard dragIndex != nil else { return }
                dragIndex = nil
                onEnd()
            })
        }
        .aspectRatio(1, contentMode: .fit)
        .frame(minWidth: 96, maxWidth: 220)
        .accessibilityLabel("Curve with \(points.count) points")
        .help(points.count >= CurvePoint.maximumCount
              ? "This curve is full. Double-click an interior point to remove it."
              : "Drag to add or move a point. Double-click an interior point to remove it.")
    }
}

/// The system colour well with an eyedropper beside it.
struct ColorWellRow: View {
    var color: RGBAColor
    var onChange: (RGBAColor) -> Void

    var body: some View {
        HStack(spacing: Theme.space1) {
            ColorPicker("", selection: Binding(
                get: { Color(.sRGB, red: color.red, green: color.green, blue: color.blue, opacity: color.alpha) },
                set: { onChange(Self.rgba($0)) }), supportsOpacity: true)
                .labelsHidden()
                .frame(width: 36)
            IconButton(symbol: "eyedropper", help: "Pick a colour from the screen", size: 24) {
                NSColorSampler().show { picked in
                    guard let picked else { return }
                    MainActor.assumeIsolated { onChange(Self.rgba(Color(nsColor: picked))) }
                }
            }
            Text(InspectorParameter.hex(color)).font(Theme.textData).foregroundStyle(Theme.muted)
        }
    }

    static func rgba(_ color: Color) -> RGBAColor {
        let ns = NSColor(color).usingColorSpace(.sRGB) ?? .black
        return RGBAColor(red: Double(ns.redComponent), green: Double(ns.greenComponent), blue: Double(ns.blueComponent), alpha: Double(ns.alphaComponent))
    }
}
