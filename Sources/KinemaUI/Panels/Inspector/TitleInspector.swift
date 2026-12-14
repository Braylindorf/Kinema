// OWNER: App workstream (W7). The title editor inside the inspector: the layer list (add text, rectangle,
// ellipse; reorder; delete) and the selected layer's text, font, size, weight, colour, alignment, tracking,
// line spacing, stroke, shadow, background, position, size, rotation and opacity.
import AppKit
import KinemaCore
import SwiftUI

struct TitleInspector: View {
    @Environment(\.inspectorLabelWidth) private var labelWidth
    let session: EditorSession
    let clipID: UUID
    let document: TitleDocument
    let frame: PixelSize
    let editor: ParamEditor
    @State private var selectedLayer: UUID?

    private var layer: TitleLayer? {
        document.layers.first { $0.id == selectedLayer } ?? document.layers.last
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.space2) {
            layerList
            if let layer { properties(layer) }
        }
        .padding(.horizontal, Theme.space2)
        .padding(.vertical, Theme.space1)
    }

    // MARK: Layers

    private var layerList: some View {
        VStack(spacing: 0) {
            ForEach(Array(document.layers.enumerated().reversed()), id: \.element.id) { _, item in
                HStack(spacing: Theme.space2) {
                    Image(systemName: symbol(item)).font(.system(size: Theme.iconSmall)).foregroundStyle(Theme.muted).frame(width: Theme.space4)
                    Text(title(item)).font(Theme.textBody).lineLimit(1)
                    Spacer()
                }
                .padding(.horizontal, Theme.space2)
                .frame(height: Theme.rowHeight - 4)
                .background(RoundedRectangle(cornerRadius: Theme.radiusSmall).fill(item.id == layer?.id ? Theme.selectedTint : .clear))
                .contentShape(Rectangle())
                .onTapGesture { selectedLayer = item.id }
                .accessibilityAddTraits(item.id == layer?.id ? [.isSelected, .isButton] : .isButton)
            }
            HStack(spacing: Theme.space1) {
                IconButton(symbol: "textformat", help: "Add text", size: 24) { add(TitleLayer.text("Text")) }
                IconButton(symbol: "rectangle", help: "Add rectangle", size: 24) {
                    var shape = TitleLayer(kind: .rectangle(cornerRadius: 0))
                    shape.size = CurvePoint(x: 0.3, y: 0.15)
                    add(shape)
                }
                IconButton(symbol: "circle", help: "Add ellipse", size: 24) {
                    var shape = TitleLayer(kind: .ellipse)
                    shape.size = CurvePoint(x: 0.2, y: 0.2)
                    add(shape)
                }
                Spacer()
                IconButton(symbol: "arrow.up", help: "Bring forward", size: 24, disabledReason: canMove(1) ? nil : "This layer is already at the front.") { move(1) }
                IconButton(symbol: "arrow.down", help: "Send backward", size: 24, disabledReason: canMove(-1) ? nil : "This layer is already at the back.") { move(-1) }
                IconButton(symbol: "trash", help: "Delete layer", size: 24, disabledReason: document.layers.count > 1 ? nil : "A title keeps at least one layer.") {
                    guard let id = layer?.id else { return }
                    change("Delete Layer") { $0.layers.removeAll { $0.id == id } }
                }
            }
        }
        .background(RoundedRectangle(cornerRadius: Theme.radius).fill(Theme.field))
    }

    private func symbol(_ layer: TitleLayer) -> String {
        switch layer.kind {
        case .text: "textformat"
        case .rectangle: "rectangle"
        case .ellipse: "circle"
        }
    }

    private func title(_ layer: TitleLayer) -> String {
        switch layer.kind {
        case .text(let text): text.split(separator: "\n").first.map(String.init) ?? "Text"
        case .rectangle: "Rectangle"
        case .ellipse: "Ellipse"
        }
    }

    // MARK: Properties

    @ViewBuilder
    private func properties(_ layer: TitleLayer) -> some View {
        let h = Double(frame.height)
        if case .text(let text) = layer.kind {
            TextFieldCommit(text: text, prompt: "Text", axis: .vertical) { new in update("Edit Text") { $0.kind = .text(new) } }
                .lineLimit(1...6)
            line("Font") {
                Menu(layer.fontName.isEmpty ? "System" : layer.fontName) {
                    Button("System") { update("Font") { $0.fontName = "" } }
                    Divider()
                    ForEach(NSFontManager.shared.availableFontFamilies, id: \.self) { family in
                        Button(family) { update("Font") { $0.fontName = family } }
                    }
                }
                .fixedSize().controlSize(.small)
                Toggle("Bold", isOn: Binding(get: { layer.isBold }, set: { v in update("Bold") { $0.isBold = v } }))
                    .toggleStyle(.button).controlSize(.small)
                Toggle("Italic", isOn: Binding(get: { layer.isItalic }, set: { v in update("Italic") { $0.isItalic = v } }))
                    .toggleStyle(.button).controlSize(.small)
            }
            line("Size") {
                number(layer.fontSize * h, unit: "px", name: "Font Size", step: 1) { v in { $0.fontSize = max(v / h, 0.001) } }
            }
            line("Align") {
                Picker("", selection: Binding(get: { layer.alignment }, set: { v in update("Alignment") { $0.alignment = v } })) {
                    Image(systemName: "text.alignleft").tag(KinemaCore.TextAlignment.left)
                    Image(systemName: "text.aligncenter").tag(KinemaCore.TextAlignment.center)
                    Image(systemName: "text.alignright").tag(KinemaCore.TextAlignment.right)
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
            }
            line("Tracking") { number(layer.tracking, unit: "", name: "Tracking", step: 1) { v in { $0.tracking = v } } }
            line("Line Spacing") { number(layer.lineSpacing * 100, unit: "%", name: "Line Spacing", step: 1) { v in { $0.lineSpacing = max(v / 100, 0.1) } } }
            line("Background") {
                ColorWellRow(color: layer.backgroundColor) { c in burst("Background") { $0.backgroundColor = c } }
            }
        }
        line("Fill") { ColorWellRow(color: layer.fill) { c in burst("Fill") { $0.fill = c } } }
        line("Stroke") {
            ColorWellRow(color: layer.strokeColor) { c in burst("Stroke Color") { $0.strokeColor = c } }
            number(layer.strokeWidth * h, unit: "px", name: "Stroke Width", step: 0.5) { v in { $0.strokeWidth = max(v / h, 0) } }
        }
        line("Shadow") {
            ColorWellRow(color: layer.shadowColor) { c in burst("Shadow") { $0.shadowColor = c } }
            number(layer.shadowBlur * h, unit: "px", name: "Shadow Blur", step: 0.5) { v in { $0.shadowBlur = max(v / h, 0) } }
        }
        line("Position") {
            number(layer.position.x * Double(frame.width), unit: "", name: "Position X", step: 1) { v in { $0.position.x = v / Double(frame.width) } }
            number(layer.position.y * h, unit: "", name: "Position Y", step: 1) { v in { $0.position.y = v / h } }
        }
        line(layer.kind.isText ? "Wrap Width" : "Size") {
            number(layer.size.x * Double(frame.width), unit: "", name: "Width", step: 1) { v in { $0.size.x = max(v / Double(frame.width), 0) } }
            if !layer.kind.isText {
                number(layer.size.y * h, unit: "", name: "Height", step: 1) { v in { $0.size.y = max(v / h, 0) } }
            }
        }
        line("Rotation") { number(layer.rotation, unit: "°", name: "Rotation", step: 1) { v in { $0.rotation = v } } }
        line("Opacity") { number(layer.opacity * 100, unit: "%", name: "Opacity", step: 0.5) { v in { $0.opacity = min(max(v / 100, 0), 1) } } }
    }

    private func line<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: Theme.space2) {
            Text(title).font(Theme.textBody).lineLimit(1).truncationMode(.tail).frame(width: labelWidth - Theme.space4, alignment: .leading)
            content()
            Spacer(minLength: 0)
        }
        .frame(minHeight: Theme.rowHeight)
    }

    @State private var scrubBase: Double?

    /// A scrubbable number; `apply` turns the shown value into a change of the layer.
    private func number(_ shown: Double, unit: String, name: String, step: Double,
                        apply: @escaping (Double) -> (inout TitleLayer) -> Void) -> some View {
        ScrubField(text: String(format: "%.1f", shown), unit: unit, accessibilityName: name,
                   onScrub: { distance, fast, fine in
                       let value = (scrubBase ?? shown) + distance * step * (fast ? 10 : 1) * (fine ? 0.1 : 1)
                       editor.update { timeline in Self.updateLayer(timeline: &timeline, clipID: clipID, layerID: layer?.id, apply(value)) }
                   },
                   onBegin: { scrubBase = shown; editor.begin(name) },
                   onEnd: { scrubBase = nil; editor.end() },
                   onType: { text in
                       guard let value = InspectorParameter.number(in: text) else { return }
                       update(name, apply(value))
                   })
    }

    // MARK: Changes

    private func update(_ name: String, _ body: @escaping (inout TitleLayer) -> Void) {
        let layerID = layer?.id, clipID = self.clipID
        editor.set(name) { Self.updateLayer(timeline: &$0, clipID: clipID, layerID: layerID, body) }
    }

    private func burst(_ name: String, _ body: @escaping (inout TitleLayer) -> Void) {
        let layerID = layer?.id, clipID = self.clipID
        editor.burst(name) { Self.updateLayer(timeline: &$0, clipID: clipID, layerID: layerID, body) }
    }

    private func change(_ name: String, _ body: @escaping (inout TitleDocument) -> Void) {
        let clipID = self.clipID
        editor.set(name) { timeline in
            timeline.updateClip(clipID) { clip in
                guard case .title(var document) = clip.content else { return }
                body(&document)
                clip.content = .title(document)
            }
        }
    }

    static func updateLayer(timeline: inout Timeline, clipID: UUID, layerID: UUID?, _ body: (inout TitleLayer) -> Void) {
        timeline.updateClip(clipID) { clip in
            guard case .title(var document) = clip.content,
                  let index = document.layers.firstIndex(where: { $0.id == layerID }) ?? (document.layers.isEmpty ? nil : document.layers.count - 1) else { return }
            body(&document.layers[index])
            clip.content = .title(document)
        }
    }

    private func add(_ new: TitleLayer) {
        change("Add Layer") { $0.layers.append(new) }
        selectedLayer = new.id
    }

    private func canMove(_ direction: Int) -> Bool {
        guard let id = layer?.id, let index = document.layers.firstIndex(where: { $0.id == id }) else { return false }
        return document.layers.indices.contains(index + direction)
    }

    private func move(_ direction: Int) {
        guard let id = layer?.id else { return }
        change(direction > 0 ? "Bring Forward" : "Send Backward") { document in
            guard let index = document.layers.firstIndex(where: { $0.id == id }), document.layers.indices.contains(index + direction) else { return }
            document.layers.swapAt(index, index + direction)
        }
    }
}

extension TitleLayer.Kind {
    var isText: Bool { if case .text = self { true } else { false } }
}

/// The selected transition: its duration, where it sits on the cut, and its parameters.
struct TransitionInspector: View {
    @Environment(\.inspectorLabelWidth) private var labelWidth
    let session: EditorSession
    let transition: ClipTransition
    let track: TrackAddress
    let rate: FrameRate
    let editor: ParamEditor

    private enum Alignment: String, CaseIterable { case center = "Center at Cut", start = "Start at Cut", end = "End at Cut" }

    private var alignment: Alignment {
        if transition.range.start == transition.cut { return .start }
        if transition.range.end == transition.cut { return .end }
        return .center
    }

    var body: some View {
        let descriptor = EffectCatalog.transition(for: transition.typeID)
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                row("Duration") {
                    TextFieldCommit(text: Timecode.string(for: transition.range.duration, rate: rate), prompt: "Duration") { text in
                        guard let duration = TimecodeEntry.duration(from: text, rate: rate) else { return }
                        apply(duration: duration, alignment: alignment)
                    }
                    .frame(width: 110)
                }
                row("Alignment") {
                    Picker("", selection: Binding(get: { alignment }, set: { apply(duration: transition.range.duration, alignment: $0) })) {
                        ForEach(Alignment.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    .labelsHidden().fixedSize().controlSize(.small)
                }
                if let descriptor {
                    ForEach(descriptor.parameters) { spec in
                        let param = InspectorParameter(target: .opacity, spec: spec)
                        row(spec.name) {
                            TextFieldCommit(text: param.format(transition.params[spec.id] ?? spec.defaultValue), prompt: spec.name) { text in
                                guard let value = param.parse(text, current: transition.params[spec.id] ?? spec.defaultValue) else { return }
                                editTransition("Change \(spec.name)") { $0.params[spec.id] = value }
                            }
                            .frame(width: 140)
                        }
                    }
                }
                HStack {
                    Spacer()
                    Button("Remove Transition", role: .destructive) {
                        let id = transition.id
                        editor.set("Remove Transition") { $0.removeTransition(id) }
                        session.selectedTransitionID = nil
                    }
                    .buttonStyle(KinemaButtonStyle(.secondary))
                }
                .padding(Theme.space3)
            }
            .padding(.top, Theme.space2)
        }
    }

    private func row<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: Theme.space2) {
            Text(title).font(Theme.textBody).lineLimit(1).truncationMode(.tail).frame(width: labelWidth, alignment: .leading)
            content()
            Spacer()
        }
        .padding(.horizontal, Theme.space3)
        .frame(minHeight: Theme.rowHeight)
    }

    private func editTransition(_ name: String, _ body: @escaping (inout ClipTransition) -> Void) {
        let id = transition.id, address = track
        editor.set(name) { timeline in
            guard var current = timeline[address], let index = current.transitions.firstIndex(where: { $0.id == id }) else { return }
            body(&current.transitions[index])
            timeline[address] = current
        }
    }

    /// Re-lays the transition: centred on the cut by Core's rules, or starting or ending at the cut,
    /// kept inside the clips beside it.
    private func apply(duration: MediaTime, alignment: Alignment) {
        let cut = transition.cut, address = track, typeID = transition.typeID, params = transition.params, id = transition.id
        editor.set("Transition Duration") { timeline in
            guard let track = timeline[address] else { return }
            let outgoing = track.clips.last { $0.end == cut }
            let incoming = track.clips.first { $0.start == cut }
            switch alignment {
            case .center:
                timeline.removeTransition(id)
                timeline.addTransition(typeID: typeID, at: cut, on: address, duration: duration, params: params)
            case .start, .end:
                let lower = outgoing?.start ?? cut
                let upper = incoming?.end ?? cut
                let range = alignment == .start ? TimeRange(start: cut, end: min(cut + duration, upper))
                                                : TimeRange(start: max(cut - duration, lower), end: cut)
                guard !range.isEmpty, var updated = timeline[address],
                      let index = updated.transitions.firstIndex(where: { $0.id == id }) else { return }
                updated.transitions[index].range = range
                timeline[address] = updated
            }
        }
    }
}

/// With nothing selected: the active sequence's name and format.
struct SequenceSettingsForm: View {
    let session: EditorSession
    let timelineID: UUID
    let name: String
    let settings: TimelineSettings

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.space2) {
                Text("Sequence").font(Theme.textHeading).padding(.bottom, Theme.space1)
                field("Name") {
                    TextFieldCommit(text: name, prompt: "Name") { SessionCommands(session).updateSequenceSettings(timelineID, name: $0, settings: settings) }
                }
                field("Frame Size") {
                    Picker("", selection: Binding(get: { settings.size }, set: { update(size: $0) })) {
                        ForEach(Self.sizes(including: settings.size), id: \.self) { Text($0.uiLabel).tag($0) }
                    }
                    .labelsHidden().fixedSize().controlSize(.small)
                }
                field("Frame Rate") {
                    Picker("", selection: Binding(get: { settings.frameRate }, set: { rate in
                        var new = settings
                        new.frameRate = rate
                        SessionCommands(session).updateSequenceSettings(timelineID, name: name, settings: new)
                    })) {
                        ForEach(FrameRate.common, id: \.self) { Text($0.uiLabel).tag($0) }
                    }
                    .labelsHidden().fixedSize().controlSize(.small)
                }
                field("Audio") {
                    Picker("", selection: Binding(get: { settings.audioSampleRate }, set: { rate in
                        var new = settings
                        new.audioSampleRate = rate
                        SessionCommands(session).updateSequenceSettings(timelineID, name: name, settings: new)
                    })) {
                        ForEach(SequencePreset.audioRates, id: \.self) { Text(String(format: "%.1f kHz", $0 / 1000)).tag($0) }
                    }
                    .labelsHidden().fixedSize().controlSize(.small)
                }
                Text("Select a clip in the timeline to see its motion, opacity, sound and effects.")
                    .font(Theme.textLabel).foregroundStyle(Theme.muted).padding(.top, Theme.space3)
            }
            .padding(Theme.space3)
        }
    }

    private func field<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: Theme.space2) {
            Text(title).font(Theme.textBody).foregroundStyle(Theme.muted).frame(width: 84, alignment: .leading)
            content()
            Spacer(minLength: 0)
        }
    }

    private func update(size: PixelSize) {
        var new = settings
        new.size = size
        SessionCommands(session).updateSequenceSettings(timelineID, name: name, settings: new)
    }

    static func sizes(including size: PixelSize) -> [PixelSize] {
        var sizes = ExportOptions.sizePresets
        if !sizes.contains(size) { sizes.insert(size, at: 0) }
        return sizes
    }
}
