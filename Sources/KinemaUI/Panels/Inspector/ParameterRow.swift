// OWNER: App workstream (W7). One parameter row of the inspector, built generically from its
// `InspectorParameter` (so every effect any workstream ships appears with no extra work): the name (double-
// click resets), the stopwatch, the control for its kind, keyframe navigation, and the keyframe lane when
// it's animated. Edits apply to every selected clip of the row's kind.
import AppKit
import KinemaCore
import SwiftUI
import UniformTypeIdentifiers

/// What a row needs of its clip's timing (to read keyframes, which are in source time, at the playhead).
struct ClipTiming: Equatable {
    var id: UUID
    var start: MediaTime
    var sourceStart: MediaTime
    var speed: Double
    var isReversed: Bool

    init(_ clip: Clip) {
        id = clip.id
        start = clip.start
        sourceStart = clip.sourceStart
        speed = clip.speed
        isReversed = clip.isReversed
    }

    private var clip: Clip {
        var c = Clip(id: id, name: "", content: .adjustment, start: start, duration: MediaTime(ticks: 1), sourceStart: sourceStart)
        c.speed = speed
        c.isReversed = isReversed
        return c
    }

    func sourceTime(at time: MediaTime) -> MediaTime { clip.sourceTime(at: time) }
    func timelineTime(ofSourceTime time: MediaTime) -> MediaTime { clip.timelineTime(ofSourceTime: time) }
}

/// Equatable on what it shows, so a change to one value re-renders one row, and a clip moving in time
/// re-renders only its animated rows.
struct ParameterRow: View, Equatable {
    @Environment(\.inspectorLabelWidth) private var labelWidth
    let param: InspectorParameter
    /// The parameter's value (nil when the clip doesn't carry it).
    /// The row's value, observed by this row alone (nil without an observer: then the snapshot below).
    let cell: ParamCell?
    private let snapshot: (animated: AnimatedValue?, timing: ClipTiming)
    var animated: AnimatedValue? { cell.map { $0.animated } ?? snapshot.animated }
    var timing: ClipTiming { cell.map { $0.timing } ?? snapshot.timing }
    let clipIDs: Set<UUID>
    let time: MediaTime
    let rate: FrameRate
    let editor: ParamEditor
    let observer: SessionObserver?
    /// For the Scale row: whether width and height move together.
    var uniformScale: Binding<Bool>? = nil

    init(param: InspectorParameter, clip: Clip, clipIDs: Set<UUID>, time: MediaTime, rate: FrameRate, editor: ParamEditor,
         observer: SessionObserver?, uniformScale: Binding<Bool>? = nil) {
        self.param = param
        cell = observer?.inspector.cell(for: clip, target: param.target)
        snapshot = (clip.animatedValue(param.target), ClipTiming(clip))
        self.clipIDs = clipIDs
        self.time = time
        self.rate = rate
        self.editor = editor
        self.observer = observer
        self.uniformScale = uniformScale
    }

    nonisolated static func == (a: ParameterRow, b: ParameterRow) -> Bool {
        MainActor.assumeIsolated {
            // Never the cell's value: the row follows that itself (its live controls, or its own body), and
            // reading it here would make the inspector observe every value change.
            guard a.param == b.param, a.cell === b.cell, a.clipIDs == b.clipIDs, a.snapshot.timing.id == b.snapshot.timing.id,
                  a.uniformScale?.wrappedValue == b.uniformScale?.wrappedValue else { return false }
            if a.cell == nil, a.snapshot.animated != b.snapshot.animated || a.snapshot.timing != b.snapshot.timing { return false }
            // A constant value doesn't depend on where the playhead is.
            guard a.isAnimated else { return true }
            return a.time == b.time && a.rate == b.rate
        }
    }

    private var session: EditorSession { editor.session }
    private var clipID: UUID { timing.id }
    private var value: ParamValue {
        animated?.value(at: timing.sourceTime(at: time)) ?? param.spec.defaultValue
    }
    /// Whether the value is animated and where its keyframes are: from the cell's narrow facts, which change
    /// rarely, never from its value (see LiveValueControls.swift).
    private var isAnimated: Bool { cell?.isAnimated ?? snapshot.animated?.isAnimated ?? false }
    private var keyframeTimes: [MediaTime] { cell?.keyframeTimes ?? snapshot.animated?.keyframes.map(\.time) ?? [] }
    private var onKeyframe: Bool { keyframeTimes.contains(timing.sourceTime(at: time)) }
    /// The value as of the inspector's last refresh (not observed): what the live controls show first.
    private var snapshotValue: ParamValue {
        snapshot.animated?.value(at: snapshot.timing.sourceTime(at: time)) ?? param.spec.defaultValue
    }

    var body: some View {
        VStack(spacing: 0) {
            if param.target == .scale, let uniformScale, !uniformScale.wrappedValue {
                scaleRow(component: 0, title: "Scale Width")
                scaleRow(component: 1, title: "Scale Height")
            } else {
                row(title: param.spec.name) { control }
            }
            if isAnimated {
                KeyframeLane(session: session, observer: observer, clipID: clipID, target: param.target)
                    .frame(height: Theme.keyframeLaneHeight)
                    .padding(.leading, labelWidth + Theme.space5)
                    .padding(.trailing, Theme.space2)
                    .padding(.bottom, Theme.space1)
            }
        }
    }

    // MARK: Layout

    private func row<Control: View>(title: String, @ViewBuilder control: () -> Control) -> some View {
        HStack(alignment: param.control == .curve ? .top : .center, spacing: Theme.space1) {
            stopwatch
            Text(title)
                .font(Theme.textBody)
                .foregroundStyle(Theme.fg)
                .lineLimit(1)
                .lineLimit(1).truncationMode(.tail).frame(width: labelWidth, alignment: .leading)
                .contentShape(Rectangle())
                .onTapGesture(count: 2) { reset() }
                .help("Double-click to reset to \(param.format(param.spec.defaultValue))")
            control()
            Spacer(minLength: 0)
            if isAnimated { keyframeNavigation }
        }
        .padding(.horizontal, Theme.space2)
        .frame(maxWidth: .infinity, minHeight: Theme.rowHeight, alignment: .leading)
    }

    @ViewBuilder private var stopwatch: some View {
        if param.canAnimate {
            Button {
                SessionCommands(session).toggleAnimation(param.target, clips: clipIDs)
            } label: {
                Image(systemName: "stopwatch").font(.system(size: Theme.iconSmall))
            }
            .buttonStyle(KinemaIconButtonStyle(isSelected: isAnimated, size: 22))
            .help(isAnimated ? "Stop animating (removes every keyframe)" : "Animate: adds a keyframe at the playhead")
            .accessibilityLabel(isAnimated ? "Stop animating \(param.spec.name)" : "Animate \(param.spec.name)")
        } else {
            Color.clear.frame(width: 22, height: 22)
        }
    }

    private var keyframeNavigation: some View {
        // From the inspector's own facts (reading the session here would re-evaluate on every drag preview).
        let commands = SessionCommands(session)
        let frame = rate.frameIndex(at: time)
        let frames = keyframeTimes.map { rate.frameIndex(at: timing.timelineTime(ofSourceTime: $0)) }
        let previous = frames.filter { $0 < frame }.max()
        let next = frames.filter { $0 > frame }.min()
        return HStack(spacing: 0) {
            Button { commands.goToKeyframe(param.target, of: clipID, next: false) } label: {
                Image(systemName: "chevron.left").font(.system(size: 9, weight: .semibold))
            }
            .buttonStyle(KinemaIconButtonStyle(size: 20))
            .disabled(previous == nil)
            .help(previous == nil ? "There's no keyframe before the playhead." : "Go to previous keyframe")
            Button { commands.toggleKeyframe(param.target, clips: clipIDs) } label: {
                Image(systemName: onKeyframe ? "diamond.fill" : "diamond").font(.system(size: 10))
            }
            .buttonStyle(KinemaIconButtonStyle(isSelected: onKeyframe, size: 20))
            .help(onKeyframe ? "Remove the keyframe at the playhead" : "Add a keyframe at the playhead")
            Button { commands.goToKeyframe(param.target, of: clipID, next: true) } label: {
                Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold))
            }
            .buttonStyle(KinemaIconButtonStyle(size: 20))
            .disabled(next == nil)
            .help(next == nil ? "There's no keyframe after the playhead." : "Go to next keyframe")
        }
    }

    // MARK: Controls by kind

    @ViewBuilder private var control: some View {
        switch param.spec.kind {
        case .slider:
            if param.target == .scale { scaleUniformControl } else { sliderControl }
        case .angle:
            HStack(spacing: Theme.space2) {
                AngleDial(degrees: value.number ?? 0, onBegin: { editor.begin("Rotate") }, onChange: { write(.number($0)) }, onEnd: { editor.end() })
                numberField
            }
        case .point:
            HStack(spacing: Theme.space2) {
                pointField(component: 0)
                pointField(component: 1)
            }
        case .color:
            ColorWellRow(color: value.color ?? .white) { color in
                let target = param.target, ids = clipIDs, at = session.program.currentTime
                editor.burst("Change Color") { SessionCommands.apply(.color(color), for: target, clips: ids, at: at, in: &$0) }
            }
        case .toggle:
            Toggle("", isOn: Binding(get: { value.bool ?? false }, set: { set(.bool($0), name: param.spec.name) }))
                .toggleStyle(.checkbox).labelsHidden()
        case .choice(let options):
            Picker("", selection: Binding(get: { value.choice ?? 0 }, set: { set(.choice($0), name: param.spec.name) })) {
                ForEach(options.indices, id: \.self) { Text(options[$0]).tag($0) }
            }
            .labelsHidden().fixedSize().controlSize(.small)
        case .text:
            TextFieldCommit(text: value.text ?? "", prompt: param.spec.name) { set(.text($0), name: param.spec.name) }
        case .file(let extensions):
            HStack(spacing: Theme.space1) {
                Text((value.text ?? "").isEmpty ? "None" : URL(fileURLWithPath: value.text ?? "").lastPathComponent)
                    .font(Theme.textLabel).foregroundStyle(Theme.muted).lineLimit(1).truncationMode(.middle)
                Button("Choose…") { chooseFile(extensions) }.buttonStyle(KinemaButtonStyle(.secondary)).controlSize(.small)
            }
        case .curve:
            CurveEditor(points: value.curve ?? CurveEditing.identity, onBegin: { editor.begin("Edit Curve") },
                        onChange: { write(.curve($0)) }, onEnd: { editor.end() })
                .padding(.vertical, Theme.space1)
        }
    }

    private var sliderControl: some View {
        HStack(spacing: Theme.space2) {
            if let range = param.range {
                let row = self
                LiveSlider(cell: cell, range: range, read: { row.value.number ?? 0 }, initial: snapshotValue.number ?? 0,
                           accessibilityName: param.spec.name, onBegin: { editor.begin(param.spec.name) },
                           onChange: { row.write(.number($0)) }, onEnd: { editor.end() })
                    .frame(minWidth: 36, maxWidth: 110)
                    .layoutPriority(-1)
            }
            numberField
        }
    }

    /// A live scrubby number for this row's value (or one part of it).
    private func liveField(_ name: String, unit: String = "", editName: String,
                           display: @escaping @MainActor (ParamValue) -> String,
                           scrub: @escaping (ParamValue, Double, Bool, Bool) -> ParamValue,
                           parse: @escaping (String, ParamValue) -> ParamValue?) -> some View {
        let row = self
        return LiveScrubField(cell: cell, read: { row.value }, initial: snapshotValue, format: display, unit: unit, accessibilityName: name,
                              onBegin: { row.editor.begin(editName) },
                              onScrub: { base, distance, fast, fine in row.write(scrub(base, distance, fast, fine)) },
                              onEnd: { row.editor.end() },
                              onType: { text, current in if let parsed = parse(text, current) { row.set(parsed, name: editName) } })
    }

    private var numberField: some View {
        let param = self.param
        return liveField(param.spec.name, unit: param.unit, editName: param.spec.name,
                         display: { param.format(number: $0.number ?? 0) },
                         scrub: { base, distance, fast, fine in param.scrubbed(base, by: distance, fast: fast, fine: fine) },
                         parse: { text, current in param.parse(text, current: current) })
    }

    private func pointField(component: Int) -> some View {
        let param = self.param
        return liveField("\(param.spec.name) \(component == 0 ? "X" : "Y")", editName: param.spec.name,
                         display: { value in
                             let point = value.point ?? (0.5, 0.5)
                             return String(format: "%.1f", component == 0 ? point.x * param.pointScale.x : point.y * param.pointScale.y)
                         },
                         scrub: { base, distance, fast, fine in param.scrubbed(base, by: distance, component: component, fast: fast, fine: fine) },
                         parse: { text, current in param.parse(text, current: current, component: component) })
    }

    // MARK: Scale

    private var scaleUniformControl: some View {
        let param = self.param
        let row = self
        return HStack(spacing: Theme.space2) {
            LiveSlider(cell: cell, range: 0...4, read: { row.value.point?.x ?? 1 }, initial: snapshotValue.point?.x ?? 1,
                       accessibilityName: "Scale", onBegin: { editor.begin("Scale") },
                       onChange: { row.write(.point($0, $0)) }, onEnd: { editor.end() })
                .frame(minWidth: 36, maxWidth: 110).layoutPriority(-1)
            liveField("Scale", unit: "%", editName: "Scale",
                      display: { param.format(number: ($0.point ?? (1, 1)).x) },
                      scrub: { base, distance, fast, fine in
                          let start = base.point?.x ?? 1
                          let next = param.scrubbed(.number(start), by: distance, fast: fast, fine: fine).number ?? start
                          return .point(next, next)
                      },
                      parse: { text, current in
                          param.parse(text, current: .number(current.point?.x ?? 1))?.number.map { .point($0, $0) }
                      })
            if let uniformScale { uniformToggle(uniformScale) }
        }
    }

    private func scaleRow(component: Int, title: String) -> some View {
        let param = self.param
        return row(title: title) {
            HStack(spacing: Theme.space2) {
                liveField(title, unit: "%", editName: title,
                          display: { value in
                              let s = value.point ?? (1, 1)
                              return param.format(number: component == 0 ? s.x : s.y)
                          },
                          scrub: { base, distance, fast, fine in
                              let s = base.point ?? (1, 1)
                              let start = component == 0 ? s.x : s.y
                              let next = param.scrubbed(.number(start), by: distance, fast: fast, fine: fine).number ?? start
                              return component == 0 ? .point(next, s.y) : .point(s.x, next)
                          },
                          parse: { text, current in
                              let s = current.point ?? (1, 1)
                              guard let v = param.parse(text, current: .number(component == 0 ? s.x : s.y))?.number else { return nil }
                              return component == 0 ? .point(v, s.y) : .point(s.x, v)
                          })
                if component == 0, let uniformScale { uniformToggle(uniformScale) }
            }
        }
    }

    private func uniformToggle(_ uniform: Binding<Bool>) -> some View {
        IconButton(symbol: "link", help: uniform.wrappedValue
                   ? "Uniform scale: width and height move together. Click to scale them separately."
                   : "Width and height scale separately. Click to link them.", isSelected: uniform.wrappedValue, size: 22) {
            uniform.wrappedValue.toggle()
        }
    }

    // MARK: Writing

    /// During a drag: preview the value on every selected clip.
    private func write(_ newValue: ParamValue) {
        let target = param.target, ids = clipIDs, at = session.program.currentTime
        let clamped = param.clamp(newValue)
        editor.update { SessionCommands.apply(clamped, for: target, clips: ids, at: at, in: &$0) }
    }

    /// A discrete change: one undo step now.
    private func set(_ newValue: ParamValue, name: String) {
        let target = param.target, ids = clipIDs, at = session.program.currentTime
        let clamped = param.clamp(newValue)
        editor.set("Change \(name)") { SessionCommands.apply(clamped, for: target, clips: ids, at: at, in: &$0) }
    }

    private func reset() { set(param.spec.defaultValue, name: param.spec.name) }

    private func chooseFile(_ extensions: [String]) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = extensions.compactMap { UTType(filenameExtension: $0) }
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        set(.text(url.path), name: param.spec.name)
    }
}

/// A text field that reports its text when Return is pressed or focus leaves.
struct TextFieldCommit: View {
    var text: String
    var prompt: String
    var axis: Axis = .horizontal
    var onCommit: (String) -> Void
    @State private var draft = ""
    @FocusState private var focused: Bool

    var body: some View {
        TextField(prompt, text: $draft, axis: axis)
            .textFieldStyle(.roundedBorder)
            .font(Theme.textBody)
            .focused($focused)
            .onAppear { draft = text }
            .onChange(of: text) { _, new in if !focused { draft = new } }
            .onSubmit { onCommit(draft) }
            .onChange(of: focused) { _, now in if !now, draft != text { onCommit(draft) } }
    }
}
