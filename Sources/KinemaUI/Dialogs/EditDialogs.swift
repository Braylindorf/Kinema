// OWNER: App workstream (W7). The smaller sheets: New Sequence (presets), Speed/Duration, Audio Gain,
// Rename, Paste Attributes, Color Matte and Marker.
import AppKit
import KinemaCore
import SwiftUI

struct NewSequenceDialog: View {
    let session: EditorSession
    var close: () -> Void
    @State private var presetID = AppSettings.shared.defaultSequencePresetID
    @State private var name = ""
    @State private var videoTracks = 3
    @State private var audioTracks = 3
    @State private var audioRate = 48_000.0

    private var preset: SequencePreset { SequencePreset.preset(presetID) ?? SequencePreset.preset(SequencePreset.defaultID)! }

    var body: some View {
        DialogFrame(title: "New Sequence", primary: "Create", disabledReason: name.trimmingCharacters(in: .whitespaces).isEmpty ? "Give the sequence a name." : nil,
                    width: 520, onCancel: close, onPrimary: create) {
            HStack(alignment: .top, spacing: Theme.space4) {
                List(selection: $presetID) {
                    ForEach(Dictionary(grouping: SequencePreset.all, by: \.group).keys.sorted(by: >), id: \.self) { group in
                        Section(group) {
                            ForEach(SequencePreset.all.filter { $0.group == group }) { preset in
                                Text(preset.name).font(Theme.textBody).tag(preset.id)
                            }
                        }
                    }
                }
                .listStyle(.sidebar)
                .frame(width: 220, height: 280)
                VStack(alignment: .leading, spacing: Theme.space3) {
                    FormRow(label: "Name", labelWidth: 80) { TextField("Name", text: $name).frame(width: 150) }
                    FormRow(label: "Frame size", labelWidth: 80) { Text(preset.settings.size.uiLabel).font(Theme.textValue) }
                    FormRow(label: "Frame rate", labelWidth: 80) { Text(preset.settings.frameRate.uiLabel).font(Theme.textValue) }
                    FormRow(label: "Audio", labelWidth: 80) {
                        Picker("", selection: $audioRate) {
                            ForEach(SequencePreset.audioRates, id: \.self) { Text(String(format: "%.1f kHz", $0 / 1000)).tag($0) }
                        }
                        .labelsHidden().frame(width: 110)
                    }
                    FormRow(label: "Video tracks", labelWidth: 80) { Stepper("\(videoTracks)", value: $videoTracks, in: 1...32) }
                    FormRow(label: "Audio tracks", labelWidth: 80) { Stepper("\(audioTracks)", value: $audioTracks, in: 1...32) }
                }
            }
        }
        .onAppear { name = "Sequence \(String(format: "%02d", session.project.timelines.count + 1))" }
    }

    private func create() {
        var settings = preset.settings
        settings.audioSampleRate = audioRate
        session.addTimeline(Timeline(name: name.trimmingCharacters(in: .whitespaces), settings: settings,
                                     videoTrackCount: videoTracks, audioTrackCount: audioTracks))
        close()
    }
}

struct SpeedDurationDialog: View {
    let session: EditorSession
    var close: () -> Void
    @State private var percent = 100.0
    @State private var durationText = ""
    @State private var reversed = false
    @State private var ripple = false
    @State private var linked = true

    private var clips: [Clip] { SessionCommands(session).selectedClips }
    private var rate: FrameRate { session.timeline?.frameRate ?? .fps30 }

    var body: some View {
        DialogFrame(title: "Clip Speed / Duration", primary: "OK", disabledReason: clips.isEmpty ? "Select a clip in the timeline first." : nil,
                    onCancel: close, onPrimary: apply) {
            VStack(alignment: .leading, spacing: Theme.space3) {
                FormRow(label: "Speed") {
                    TextField("Speed", value: $percent, format: .number.precision(.fractionLength(0...2))).frame(width: 80)
                        .onChange(of: percent) { _, _ in if linked { syncDuration() } }
                    Text("%").foregroundStyle(Theme.muted)
                    Toggle(isOn: $linked) { Image(systemName: "link") }.toggleStyle(.button).help("Speed and duration change together")
                }
                FormRow(label: "Duration") {
                    TextField("Duration", text: $durationText).frame(width: 110).font(Theme.textValue)
                        .onSubmit { syncSpeed() }
                }
                FormRow(label: "") {
                    VStack(alignment: .leading, spacing: Theme.space1) {
                        Toggle("Reverse speed", isOn: $reversed)
                        Toggle("Ripple edit, shifting trailing clips", isOn: $ripple)
                    }
                    .toggleStyle(.checkbox)
                }
            }
        }
        .onAppear {
            if let first = clips.first {
                percent = (first.speed * 100 * 100).rounded() / 100
                reversed = first.isReversed
                durationText = Timecode.string(for: first.duration, rate: rate)
            }
        }
    }

    private func syncDuration() {
        guard let first = clips.first, percent > 0 else { return }
        let duration = first.sourceRange.duration.scaled(by: 100 / percent)
        durationText = Timecode.string(for: rate.round(duration), rate: rate)
    }

    private func syncSpeed() {
        guard let first = clips.first, let duration = TimecodeEntry.duration(from: durationText, rate: rate) else { return }
        percent = (Double(first.sourceRange.duration.ticks) / Double(duration.ticks) * 100 * 100).rounded() / 100
    }

    private func apply() {
        syncSpeed()
        SessionCommands(session).setSpeed(max(percent, 1) / 100, reversed: reversed, ripple: ripple)
        close()
    }
}

struct AudioGainDialog: View {
    let session: EditorSession
    var close: () -> Void
    @State private var mode = 1
    @State private var db = 0.0

    var body: some View {
        DialogFrame(title: "Audio Gain", primary: "OK", onCancel: close, onPrimary: {
            SessionCommands(session).audioGain(db, absolute: mode == 0)
            close()
        }) {
            Picker("", selection: $mode) {
                Text("Set gain to").tag(0)
                Text("Adjust gain by").tag(1)
            }
            .pickerStyle(.radioGroup).labelsHidden()
            HStack {
                TextField("dB", value: $db, format: .number.precision(.fractionLength(0...1))).frame(width: 80)
                Text("dB").foregroundStyle(Theme.muted)
            }
            .padding(.leading, Theme.space5)
        }
    }
}

struct RenameClipDialog: View {
    let session: EditorSession
    let clipID: UUID
    var close: () -> Void
    @State private var name = ""

    var body: some View {
        DialogFrame(title: "Rename Clip", primary: "Rename", disabledReason: name.trimmingCharacters(in: .whitespaces).isEmpty ? "Type a name." : nil,
                    width: 360, onCancel: close, onPrimary: {
                        SessionCommands(session).rename(clip: clipID, to: name)
                        close()
                    }) {
            TextField("Name", text: $name)
        }
        .onAppear { name = session.timeline?.clip(clipID)?.name ?? "" }
    }
}

struct PasteAttributesDialog: View {
    let session: EditorSession
    var close: () -> Void
    @State private var options = PasteAttributeOptions()

    private var source: Clip? { KinemaClipboard.shared.clips.flatMap { board in board.items.first { $0.kind == .video }?.clip ?? board.items.first?.clip } }

    var body: some View {
        DialogFrame(title: "Paste Attributes", primary: "OK", disabledReason: source == nil ? "Copy a clip first." : nil, width: 380, onCancel: close, onPrimary: {
            SessionCommands(session).pasteAttributes(options)
            close()
        }) {
            if let source { Text("From “\(source.name)”").font(Theme.textBody).foregroundStyle(Theme.muted) }
            VStack(alignment: .leading, spacing: Theme.space1) {
                Toggle("Motion", isOn: $options.motion)
                Toggle("Opacity and blend mode", isOn: $options.opacity)
                Toggle("Speed", isOn: $options.speed)
                Toggle("Volume", isOn: $options.volume)
                Toggle("Pan", isOn: $options.pan)
                Toggle("Audio fades", isOn: $options.fades)
                if let effects = source?.effects, !effects.isEmpty {
                    Text("Effects").font(Theme.textHeading).padding(.top, Theme.space2)
                    ForEach(Array(effects.enumerated()), id: \.offset) { index, effect in
                        Toggle(EffectCatalog.descriptor(for: effect.typeID)?.name ?? effect.typeID, isOn: Binding(
                            get: { options.effects.contains(index) },
                            set: { if $0 { options.effects.insert(index) } else { options.effects.remove(index) } }))
                    }
                    Toggle("Replace existing effects", isOn: $options.replacesEffects)
                }
            }
            .toggleStyle(.checkbox)
        }
        .onAppear { options.effects = Set((source?.effects ?? []).indices) }
    }
}

struct ColorMatteDialog: View {
    let session: EditorSession
    var close: () -> Void
    @State private var color = RGBAColor(red: 0.12, green: 0.12, blue: 0.14)

    var body: some View {
        DialogFrame(title: "New Color Matte", primary: "Create", width: 360, onCancel: close, onPrimary: {
            SessionCommands(session).newColorMatte(color, duration: AppSettings.shared.stillDuration)
            close()
        }) {
            FormRow(label: "Color", labelWidth: 60) { ColorWellRow(color: color) { color = $0 } }
            Text("The matte goes on the first free video track at the playhead.").font(Theme.textLabel).foregroundStyle(Theme.muted)
        }
    }
}

struct MarkerDialog: View {
    let session: EditorSession
    let markerID: UUID
    var close: () -> Void
    @State private var name = ""
    @State private var comment = ""
    @State private var color = LabelColor.green

    var body: some View {
        DialogFrame(title: "Marker", primary: "OK", width: 380, onCancel: close, onPrimary: {
            let (name, comment, color) = (self.name, self.comment, self.color)
            SessionCommands(session).updateMarker(markerID) { marker in
                marker.name = name
                marker.comment = comment
                marker.color = color
            }
            close()
        }) {
            FormRow(label: "Name", labelWidth: 70) { TextField("Name", text: $name) }
            FormRow(label: "Comment", labelWidth: 70) { TextField("Comment", text: $comment, axis: .vertical).lineLimit(2...4) }
            FormRow(label: "Color", labelWidth: 70) {
                Picker("", selection: $color) {
                    ForEach(LabelColor.allCases, id: \.self) { Text($0.rawValue.capitalized).tag($0) }
                }
                .labelsHidden().frame(width: 140)
            }
        }
        .onAppear {
            if let marker = session.timeline?.markers.first(where: { $0.id == markerID }) {
                name = marker.name
                comment = marker.comment
                color = marker.color
            }
        }
    }
}
