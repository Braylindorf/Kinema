// OWNER: App workstream (W7). The inspector (Effect Controls). For the selected clips: Motion, Opacity and
// blend mode, Time (speed, reverse), Audio (volume, pan, fades), the title editor for a title, then each
// effect, all from `ParameterSpec`s. For a selected transition: its duration, alignment and parameters.
// With nothing selected: the sequence's settings. Reads only `InspectorFacts`, so a drag elsewhere doesn't
// re-evaluate it per mouse move.
import AppKit
import KinemaAudio
import KinemaCore
import KinemaRender
import SwiftUI
import UniformTypeIdentifiers

struct InspectorView: View {
    @Environment(\.inspectorLabelWidth) private var labelWidth
    let session: EditorSession
    let facts: InspectorFacts
    let observer: SessionObserver
    @Bindable var state: WorkspaceState
    let library: EffectLibrary
    @State private var editor: ParamEditor?
    @State private var uniformScale = true
    @State private var collapsed: Set<String> = []
    @State private var speedBase: Double?
    @State private var panelWidth: CGFloat = 330

    private var headerDetail: String {
        if let transition = facts.transition { return EffectCatalog.transition(for: transition.typeID)?.name ?? "Transition" }
        let clips = facts.videoClipIDs.count + facts.audioClipIDs.count
        if let clip = facts.videoClip ?? facts.audioClip { return clips > 1 && !(facts.videoClipIDs.count == 1 && facts.audioClipIDs.count == 1) ? "\(clips) clips" : clip.name }
        return facts.timelineName
    }

    var body: some View {
        VStack(spacing: 0) {
            PanelHeader {
                PanelTitle(title: "Effect Controls", detail: headerDetail, isFocused: state.focusedPanel == .inspector)
            } trailing: {
                EmptyView()
            }
            content
        }
        .background(Theme.surface)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { panelWidth = $0 }
        .environment(\.inspectorLabelWidth, Theme.inspectorLabelWidth(forPanelWidth: panelWidth))
        .onAppear { if editor == nil { editor = ParamEditor(session: session) } }
        .simultaneousGesture(TapGesture().onEnded { state.focusedPanel = .inspector })
    }

    @ViewBuilder private var content: some View {
        // The structure follows the clips' shapes; values reach their rows through cells.
        let _ = (facts.videoShape, facts.audioShape)
        if let editor {
            if let transition = facts.transition, let track = facts.transitionTrack {
                TransitionInspector(session: session, transition: transition, track: track, rate: facts.settings.frameRate, editor: editor)
            } else if facts.videoShape != nil || facts.audioShape != nil {
                VStack(spacing: 0) {
                    ClipRuler(session: session, range: (facts.videoClip ?? facts.audioClip)?.range, rate: facts.settings.frameRate)
                        .frame(height: 24)
                        .padding(.horizontal, Theme.space2)
                    HLine()
                    ScrollView {
                        VStack(alignment: .leading, spacing: 0) {
                            if let clip = facts.videoClip { videoSections(clip, editor: editor) }
                            if let clip = facts.audioClip { audioSections(clip, editor: editor) }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.bottom, Theme.space4)
                    }
                }
            } else if let id = facts.timelineID {
                SequenceSettingsForm(session: session, timelineID: id, name: facts.timelineName, settings: facts.settings)
            } else {
                EmptyState(symbol: "slider.horizontal.3", title: "Nothing selected",
                           detail: "Select a clip in the timeline to see its motion, opacity, sound and effects here.")
            }
        }
    }

    // MARK: Sections

    @ViewBuilder
    private func videoSections(_ clip: Clip, editor: ParamEditor) -> some View {
        let frame = facts.settings.size
        let source = facts.videoSourceSize
        let ids = facts.videoClipIDs
        section("Motion", resettable: { SessionCommands(session).resetBuiltIn(ParamTarget.motion, on: ids) }) {
            ForEach(InspectorParameter.motion(frame: frame, source: source)) { param in
                ParameterRow(param: param, clip: clip, clipIDs: ids, time: facts.time, rate: facts.settings.frameRate, editor: editor,
                             observer: observer, uniformScale: param.target == .scale ? $uniformScale : nil)
                    .equatable()
            }
        }
        section("Opacity", resettable: { SessionCommands(session).resetBuiltIn([.opacity], on: ids, blendMode: true) }) {
            ParameterRow(param: .opacity, clip: clip, clipIDs: ids, time: facts.time, rate: facts.settings.frameRate, editor: editor, observer: observer)
                .equatable()
            HStack(spacing: Theme.space1) {
                Color.clear.frame(width: 22, height: 1)
                Text("Blend Mode").font(Theme.textBody).lineLimit(1).truncationMode(.tail).frame(width: labelWidth, alignment: .leading)
                // A menu, not a picker: its 18 items are built only when it opens, not on every render.
                Menu(Self.blendName(clip.blendMode)) {
                    ForEach(KinemaCore.BlendMode.allCases, id: \.self) { mode in
                        Button(Self.blendName(mode)) {
                            editor.set("Blend Mode") { timeline in for id in ids { timeline.updateClip(id) { $0.blendMode = mode } } }
                        }
                    }
                }
                .fixedSize().controlSize(.small)
                Spacer()
            }
            .padding(.horizontal, Theme.space2)
            .frame(height: Theme.rowHeight)
        }
        timeSection(clip, editor: editor)
        if case .title(let document) = clip.content {
            section("Text") {
                TitleInspector(session: session, clipID: clip.id, document: document, frame: frame, editor: editor)
            }
        }
        if case .solid(let color) = clip.content {
            section("Color Matte") {
                HStack(spacing: Theme.space1) {
                    Color.clear.frame(width: 22, height: 1)
                    Text("Color").font(Theme.textBody).lineLimit(1).truncationMode(.tail).frame(width: labelWidth, alignment: .leading)
                    ColorWellRow(color: color) { new in
                        editor.burst("Matte Color") { $0.updateClip(clip.id) { $0.content = .solid(new) } }
                    }
                    Spacer()
                }
                .padding(.horizontal, Theme.space2)
                .frame(height: Theme.rowHeight)
            }
        }
        effectSections(clip, ids: ids, editor: editor)
    }

    @ViewBuilder
    private func audioSections(_ clip: Clip, editor: ParamEditor) -> some View {
        let ids = facts.audioClipIDs
        section("Audio", resettable: { SessionCommands(session).resetBuiltIn([.volume, .pan], on: ids) }) {
            ParameterRow(param: .volume, clip: clip, clipIDs: ids, time: facts.time, rate: facts.settings.frameRate, editor: editor, observer: observer)
                .equatable()
            ParameterRow(param: .pan, clip: clip, clipIDs: ids, time: facts.time, rate: facts.settings.frameRate, editor: editor, observer: observer)
                .equatable()
            fadeRow("Fade In", value: clip.fadeIn, clip: clip, ids: ids, editor: editor) { $0.fadeIn = $1 }
            fadeRow("Fade Out", value: clip.fadeOut, clip: clip, ids: ids, editor: editor) { $0.fadeOut = $1 }
        }
        if facts.videoClip == nil { timeSection(clip, editor: editor) }
        effectSections(clip, ids: ids, editor: editor)
    }

    private func timeSection(_ clip: Clip, editor: ParamEditor) -> some View {
        let ids = facts.videoClipIDs.union(facts.audioClipIDs)
        let speedParam = InspectorParameter(target: .opacity, spec: .slider("speed", "Speed", min: 0.01, max: 100, default: 1, unit: "%"), displayFactor: 100)
        return section("Time") {
            HStack(spacing: Theme.space1) {
                Color.clear.frame(width: 22, height: 1)
                Text("Speed").font(Theme.textBody).lineLimit(1).truncationMode(.tail).frame(width: labelWidth, alignment: .leading)
                ScrubField(text: speedParam.format(number: clip.speed), unit: "%", accessibilityName: "Speed",
                           onScrub: { distance, _, fine in
                               // Doubles every 100 points (every 1000 with ⌥).
                               let speed = (speedBase ?? clip.speed) * pow(2, distance / (fine ? 1000 : 100))
                               editor.update { $0.setSpeed(ids, to: speed, reversed: clip.isReversed, ripple: false) }
                           },
                           onBegin: { speedBase = clip.speed; editor.begin("Speed") },
                           onEnd: { speedBase = nil; editor.end() },
                           onType: { text in
                               guard let v = speedParam.parse(text, current: .number(clip.speed))?.number else { return }
                               editor.set("Speed") { $0.setSpeed(ids, to: v, reversed: clip.isReversed, ripple: false) }
                           })
                Toggle("Reverse", isOn: Binding(get: { clip.isReversed }, set: { reverse in
                    editor.set(reverse ? "Reverse" : "Play Forward") { $0.setReversed(ids, reverse) }
                }))
                .toggleStyle(.checkbox).controlSize(.small).fixedSize()
                Spacer(minLength: 0)
                IconButton(symbol: "timer", help: "Speed/Duration… (⌘R)", size: 22) { state.dialog = .speedDuration }
            }
            .padding(.horizontal, Theme.space2)
            .frame(height: Theme.rowHeight)
            HStack(spacing: Theme.space1) {
                Color.clear.frame(width: 22, height: 1)
                Text("Duration").font(Theme.textBody).lineLimit(1).truncationMode(.tail).frame(width: labelWidth, alignment: .leading)
                Text(Timecode.string(for: clip.duration, rate: facts.settings.frameRate)).font(Theme.textValue).foregroundStyle(Theme.muted)
                Spacer()
            }
            .padding(.horizontal, Theme.space2)
            .frame(height: Theme.rowHeight)
        }
    }

    private func fadeRow(_ title: String, value: MediaTime, clip: Clip, ids: Set<UUID>, editor: ParamEditor,
                         assign: @escaping (inout Clip, MediaTime) -> Void) -> some View {
        let rate = facts.settings.frameRate
        return HStack(spacing: Theme.space1) {
            Color.clear.frame(width: 22, height: 1)
            Text(title).font(Theme.textBody).lineLimit(1).truncationMode(.tail).frame(width: labelWidth, alignment: .leading)
            ScrubField(text: Timecode.string(for: value, rate: rate), accessibilityName: title,
                       onScrub: { distance, _, _ in
                           let frames = max(rate.frameIndex(at: value) + Int(distance / 2), 0)
                           let new = min(rate.time(ofFrame: frames), clip.duration)
                           editor.update { timeline in for id in ids { timeline.updateClip(id) { assign(&$0, new) } } }
                       },
                       onBegin: { editor.begin(title) }, onEnd: { editor.end() },
                       onType: { text in
                           guard let frames = TimecodeEntry.frame(from: text, current: rate.frameIndex(at: value), rate: rate) else { return }
                           let new = min(rate.time(ofFrame: frames), clip.duration)
                           editor.set(title) { timeline in for id in ids { timeline.updateClip(id) { assign(&$0, new) } } }
                       })
            Spacer()
        }
        .padding(.horizontal, Theme.space2)
        .frame(height: Theme.rowHeight)
    }

    @ViewBuilder
    private func effectSections(_ clip: Clip, ids: Set<UUID>, editor: ParamEditor) -> some View {
        ForEach(Array(clip.effects.enumerated()), id: \.element.id) { index, effect in
            EffectSection(session: session, clip: clip, effect: effect, index: index, frame: facts.settings.size, time: facts.time,
                          rate: facts.settings.frameRate, editor: editor, observer: observer, library: library,
                          isCollapsed: Binding(get: { collapsed.contains(effect.id.uuidString) },
                                               set: { if $0 { collapsed.insert(effect.id.uuidString) } else { collapsed.remove(effect.id.uuidString) } }))
        }
        if clip.effects.isEmpty {
            Text("Drag effects here from the Effects panel, or double-click one there.")
                .font(Theme.textLabel).foregroundStyle(Theme.muted)
                .padding(.horizontal, Theme.space4).padding(.vertical, Theme.space2)
        }
    }

    private func section<Content: View>(_ title: String, resettable reset: (() -> Void)? = nil, @ViewBuilder content: () -> Content) -> some View {
        let expanded = Binding(get: { !collapsed.contains(title) }, set: { if $0 { collapsed.remove(title) } else { collapsed.insert(title) } })
        return VStack(alignment: .leading, spacing: 0) {
            SectionHeader(title: title, isExpanded: expanded) {
                if let reset {
                    IconButton(symbol: "arrow.counterclockwise", help: "Reset \(title)", size: 22, action: reset)
                }
            }
            if expanded.wrappedValue { content() }
            HLine().padding(.top, Theme.space1)
        }
    }

    static func blendName(_ mode: KinemaCore.BlendMode) -> String {
        switch mode {
        case .colorBurn: "Color Burn"
        case .linearBurn: "Linear Burn"
        case .colorDodge: "Color Dodge"
        case .softLight: "Soft Light"
        case .hardLight: "Hard Light"
        default: mode.rawValue.prefix(1).uppercased() + mode.rawValue.dropFirst()
        }
    }
}

/// One applied effect: enable switch, name, reset and the effect menu, then its parameters by group.
private struct EffectSection: View {
    let session: EditorSession
    let clip: Clip
    let effect: EffectInstance
    let index: Int
    let frame: PixelSize
    let time: MediaTime
    let rate: FrameRate
    let editor: ParamEditor
    let observer: SessionObserver
    let library: EffectLibrary
    @Binding var isCollapsed: Bool
    @State private var dropTargeted = false

    private static let dragType = UTType(exportedAs: "com.bsuite.kinema.effect-instance", conformingTo: .data)

    var body: some View {
        let descriptor = EffectCatalog.descriptor(for: effect.typeID)
        let commands = SessionCommands(session)
        VStack(alignment: .leading, spacing: 0) {
            SectionHeader(title: descriptor?.name ?? "Missing effect (\(effect.typeID))",
                          isExpanded: Binding(get: { !isCollapsed }, set: { isCollapsed = !$0 }), isDimmed: !effect.isEnabled) {
                Button {
                    commands.setEffectEnabled(effect.id, on: clip.id, !effect.isEnabled)
                } label: {
                    Image(systemName: effect.isEnabled ? "checkmark.square.fill" : "square").font(.system(size: Theme.iconMedium))
                }
                .buttonStyle(KinemaIconButtonStyle(isSelected: effect.isEnabled, size: 22))
                .help(effect.isEnabled ? "Turn this effect off" : "Turn this effect on")
                .accessibilityLabel(effect.isEnabled ? "Disable \(descriptor?.name ?? "effect")" : "Enable \(descriptor?.name ?? "effect")")
                IconButton(symbol: "arrow.counterclockwise", help: "Reset to defaults", size: 22,
                           disabledReason: descriptor == nil ? "This effect isn't available." : nil) {
                    commands.resetEffect(effect.id, on: clip.id)
                }
                Menu {
                    Button("Copy") { KinemaClipboard.shared.effects = [effect] }
                    Button("Paste Effect") { commands.pasteEffects(KinemaClipboard.shared.effects ?? []) }
                        .disabled(KinemaClipboard.shared.effects == nil)
                    Button("Save Preset…") { savePreset(descriptor?.name ?? "Preset") }.disabled(descriptor == nil)
                    let factory = AudioEffects.presets(for: effect.typeID)
                    if !factory.isEmpty {
                        Divider()
                        Section("Presets") {
                            ForEach(factory, id: \.self) { preset in
                                Button(preset.name) { commands.applyFactoryPreset(preset, to: effect.id, on: clip.id) }
                            }
                        }
                    }
                    Divider()
                    Button("Move Up") { commands.moveEffect(effect.id, on: clip.id, to: index - 1) }.disabled(index == 0)
                    Button("Move Down") { commands.moveEffect(effect.id, on: clip.id, to: index + 1) }.disabled(index >= clip.effects.count - 1)
                    Divider()
                    Button("Remove", role: .destructive) { commands.removeEffect(effect.id, from: clip.id) }
                } label: {
                    Image(systemName: "ellipsis").font(.system(size: Theme.iconMedium))
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .help("Effect options")
                .accessibilityLabel("Effect options")
            }
            .background(dropTargeted ? Theme.selectedTint : .clear)
            .onDrag {
                KinemaPasteboard.itemProvider(NSPasteboard.PasteboardType(Self.dragType.identifier), data: Data(effect.id.uuidString.utf8))
            }
            .onDrop(of: [Self.dragType], isTargeted: $dropTargeted) { providers in
                guard let provider = providers.first else { return false }
                provider.loadDataRepresentation(forTypeIdentifier: Self.dragType.identifier) { data, _ in
                    guard let data, let text = String(data: data, encoding: .utf8), let id = UUID(uuidString: text) else { return }
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated { SessionCommands(session).moveEffect(id, on: clip.id, to: index) }
                    }
                }
                return true
            }
            if !isCollapsed, let descriptor {
                // Lift, gamma, gain and offset colours draw as wheels (where their group starts) instead of colour wells.
                let wheels = ColorWheelMath.wheelParameters(descriptor)
                let wheelIDs = wheels.count >= 3 ? Set(wheels.map(\.id)) : []
                let params = InspectorParameter.effect(effect, descriptor: descriptor, frame: frame)
                ForEach(Array(params.enumerated()), id: \.element.id) { offset, param in
                    if let group = param.spec.group, offset == 0 || params[offset - 1].spec.group != group {
                        Text(group).font(Theme.textLabel).foregroundStyle(Theme.muted)
                            .padding(.leading, Theme.space6).padding(.top, Theme.space2).padding(.bottom, Theme.space1)
                    }
                    if wheelIDs.contains(param.spec.id) {
                        if param.spec.id == wheels.first?.id {
                            ColorWheelsRow(specs: wheels, effect: effect, clip: clip, time: time, editor: editor, observer: observer)
                                .opacity(effect.isEnabled ? 1 : 0.55)
                        }
                    } else {
                        ParameterRow(param: param, clip: clip, clipIDs: [clip.id], time: time, rate: rate, editor: editor, observer: observer)
                            .equatable()
                            .opacity(effect.isEnabled ? 1 : 0.55)
                    }
                }
            }
            HLine().padding(.top, Theme.space1)
        }
    }

    private func savePreset(_ suggestion: String) {
        let alert = NSAlert()
        alert.messageText = "Save Preset"
        alert.informativeText = "Saves this effect's values. Presets appear in the Effects panel."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        field.stringValue = suggestion
        alert.accessoryView = field
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        library.savePreset(named: field.stringValue, from: effect)
        session.statusMessage = "Saved preset “\(field.stringValue)”"
    }
}
