// OWNER: App workstream (W7). Export Media (⌘M): a preset, format and codec, size, frame rate, bit rate,
// audio, range and destination, with a preview frame and the estimated file size. Export adds the job to
// the queue (progress in the status bar) and closes.
import AppKit
import KinemaCore
import KinemaEngine
import SwiftUI
import UniformTypeIdentifiers

struct ExportDialog: View {
    let session: EditorSession
    let queue: ExportJobs
    let preview: CGImage?
    var close: () -> Void

    @State private var options = ExportOptions()
    @State private var presetID = ExportPreset.builtIn[0].id
    @State private var name = ""
    @State private var folder = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask).first
        ?? FileManager.default.homeDirectoryForCurrentUser
    @State private var customWidth = 1920
    @State private var customHeight = 1080
    @State private var automaticBitRate = true

    private var timeline: Timeline? { session.timeline }

    var body: some View {
        DialogFrame(title: "Export Media", primary: "Export", disabledReason: problem, width: 760, onCancel: close, onPrimary: export) {
            if let timeline {
                HStack(alignment: .top, spacing: Theme.space5) {
                    summary(timeline)
                    form(timeline)
                }
            }
        }
        .onAppear {
            name = timeline?.name ?? "Export"
            if let timeline {
                customWidth = timeline.settings.size.width
                customHeight = timeline.settings.size.height
                if timeline.inPoint != nil, timeline.outPoint != nil { options.range = .inToOut }
            }
        }
    }

    private var problem: String? {
        guard let timeline else { return "Open a sequence first." }
        if options.timeRange(for: timeline) == nil {
            return options.range == .inToOut ? "Mark an In and an Out point, or choose Entire Sequence." : "The sequence is empty."
        }
        if name.trimmingCharacters(in: .whitespaces).isEmpty { return "Give the file a name." }
        return nil
    }

    // MARK: Summary

    private func summary(_ timeline: Timeline) -> some View {
        let size = options.outputSize(for: timeline)
        let range = options.timeRange(for: timeline)
        return VStack(alignment: .leading, spacing: Theme.space3) {
            ZStack {
                RoundedRectangle(cornerRadius: Theme.radiusSmall).fill(Color(nsColor: Theme.NS.viewerStage))
                if let preview {
                    Image(decorative: preview, scale: 1).resizable().aspectRatio(contentMode: .fit)
                } else {
                    Image(systemName: "film").font(.system(size: 28, weight: .light)).foregroundStyle(Theme.muted)
                }
            }
            .aspectRatio(16 / 9, contentMode: .fit)
            .frame(width: 260)
            VStack(alignment: .leading, spacing: Theme.space1) {
                summaryLine("Output", options.includeVideo ? "\(size.uiLabel), \((options.frameRate ?? timeline.frameRate).uiLabel)" : "Sound only")
                summaryLine("Codec", options.includeVideo ? options.videoCodec.uiLabel : options.audioCodec.uiLabel)
                summaryLine("Duration", range.map { Timecode.string(for: $0.duration, rate: timeline.frameRate) } ?? "—")
                summaryLine("Estimated size", range == nil ? "—" : ByteText.string(options.estimatedBytes(for: timeline)))
            }
        }
        .frame(width: 260)
    }

    private func summaryLine(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label).font(Theme.textLabel).foregroundStyle(Theme.muted)
            Spacer()
            Text(value).font(Theme.textBody).foregroundStyle(Theme.fg).lineLimit(1)
        }
    }

    // MARK: Form

    private func form(_ timeline: Timeline) -> some View {
        VStack(alignment: .leading, spacing: Theme.space4) {
            FormRow(label: "Preset") {
                Picker("", selection: Binding(get: { presetID }, set: { id in
                    presetID = id
                    if let preset = ExportPreset.builtIn.first(where: { $0.id == id }) {
                        let range = options.range
                        options = ExportOptions(preset: preset)
                        options.range = range
                        automaticBitRate = options.videoMegabits == nil
                    }
                })) {
                    ForEach(ExportPreset.builtIn) { Text($0.name).tag($0.id) }
                }
                .labelsHidden().fixedSize()
            }
            FormSection(title: "Video") {
                FormRow(label: "Export video") { Toggle("", isOn: $options.includeVideo).labelsHidden().onChange(of: options.includeVideo) { _, _ in options.normalize() } }
                FormRow(label: "Format") {
                    Picker("", selection: Binding(get: { options.container }, set: { options.container = $0; options.normalize() })) {
                        ForEach(ContainerFormat.allCases, id: \.self) { Text($0.uiLabel).tag($0) }
                    }
                    .labelsHidden().fixedSize()
                }
                FormRow(label: "Codec") {
                    Picker("", selection: $options.videoCodec) {
                        ForEach(ExportOptions.codecs(for: options.container), id: \.self) { Text($0.uiLabel).tag($0) }
                    }
                    .labelsHidden().fixedSize().disabled(!options.includeVideo)
                }
                FormRow(label: "Frame size") {
                    Picker("", selection: Binding(get: { sizeTag }, set: { setSize($0) })) {
                        Text("Match Sequence (\(timeline.settings.size.uiLabel))").tag("match")
                        ForEach(ExportOptions.sizePresets, id: \.self) { Text($0.uiLabel).tag("\($0.width)x\($0.height)") }
                        Text("Custom").tag("custom")
                    }
                    .labelsHidden().fixedSize().disabled(!options.includeVideo)
                    if case .custom = options.size {
                        TextField("W", value: $customWidth, format: .number).frame(width: 56).onSubmit { setSize("custom") }
                        Text("×").foregroundStyle(Theme.muted)
                        TextField("H", value: $customHeight, format: .number).frame(width: 56).onSubmit { setSize("custom") }
                    }
                }
                FormRow(label: "Frame rate") {
                    Picker("", selection: $options.frameRate) {
                        Text("Match Sequence (\(timeline.frameRate.uiLabel))").tag(FrameRate?.none)
                        ForEach(FrameRate.common, id: \.self) { Text($0.uiLabel).tag(FrameRate?.some($0)) }
                    }
                    .labelsHidden().fixedSize().disabled(!options.includeVideo)
                }
                if options.usesBitRate {
                    FormRow(label: "Bit rate") {
                        Toggle("Automatic", isOn: Binding(get: { automaticBitRate }, set: { auto in
                            automaticBitRate = auto
                            options.videoMegabits = auto ? nil : (options.videoMegabits ?? (options.videoBitsPerSecond(for: timeline) / 1e6).rounded())
                        }))
                        .toggleStyle(.checkbox)
                        if !automaticBitRate {
                            Slider(value: Binding(get: { options.videoMegabits ?? 16 }, set: { options.videoMegabits = $0.rounded() }), in: 1...200)
                                .frame(width: 120)
                            Text("\(Int(options.videoMegabits ?? 16)) Mb/s").font(Theme.textValue).foregroundStyle(Theme.muted)
                        } else {
                            Text(String(format: "%.0f Mb/s", options.videoBitsPerSecond(for: timeline) / 1e6)).font(Theme.textValue).foregroundStyle(Theme.muted)
                        }
                    }
                    .disabled(!options.includeVideo)
                }
            }
            FormSection(title: "Audio") {
                FormRow(label: "Export audio") { Toggle("", isOn: $options.includeAudio).labelsHidden().onChange(of: options.includeAudio) { _, _ in options.normalize() } }
                FormRow(label: "Codec") {
                    Picker("", selection: $options.audioCodec) {
                        ForEach(ExportOptions.audioCodecs(for: options.container), id: \.self) { Text($0.uiLabel).tag($0) }
                    }
                    .labelsHidden().fixedSize().disabled(!options.includeAudio)
                    if options.audioCodec == .aac {
                        Picker("", selection: $options.audioBitRate) {
                            ForEach(ExportOptions.audioBitRates, id: \.self) { Text("\($0 / 1000) kb/s").tag($0) }
                        }
                        .labelsHidden().fixedSize().disabled(!options.includeAudio)
                    }
                }
            }
            FormSection(title: "Range and destination") {
                FormRow(label: "Range") {
                    Picker("", selection: $options.range) {
                        Text("Entire Sequence").tag(ExportOptions.RangeChoice.entireSequence)
                        Text("In to Out").tag(ExportOptions.RangeChoice.inToOut)
                    }
                    .pickerStyle(.segmented).labelsHidden().fixedSize()
                }
                FormRow(label: "Name") {
                    TextField("Name", text: $name).frame(width: 200)
                    Text(".\(options.fileExtension)").foregroundStyle(Theme.muted)
                }
                FormRow(label: "Save in") {
                    Text(folder.path(percentEncoded: false)).font(Theme.textLabel).foregroundStyle(Theme.muted).lineLimit(1).truncationMode(.head)
                        .frame(maxWidth: 200, alignment: .leading)
                    Button("Choose…") { chooseFolder() }.buttonStyle(KinemaButtonStyle(.secondary))
                }
            }
        }
    }

    private var sizeTag: String {
        switch options.size {
        case .matchSequence: "match"
        case .preset(let size): "\(size.width)x\(size.height)"
        case .custom: "custom"
        }
    }

    private func setSize(_ tag: String) {
        switch tag {
        case "match": options.size = .matchSequence
        case "custom": options.size = .custom(PixelSize(width: max(customWidth, 16), height: max(customHeight, 16)))
        default:
            if let size = ExportOptions.sizePresets.first(where: { "\($0.width)x\($0.height)" == tag }) { options.size = .preset(size) }
        }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = folder
        if panel.runModal() == .OK, let url = panel.url { folder = url }
    }

    private func export() {
        guard let timeline, problem == nil else { return }
        let base = name.trimmingCharacters(in: .whitespaces)
        var url = folder.appendingPathComponent(base).appendingPathExtension(options.fileExtension)
        var counter = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = folder.appendingPathComponent("\(base) \(counter)").appendingPathExtension(options.fileExtension)
            counter += 1
        }
        let (queue, project, range, settings, bytes) = (queue, session.project, options.timeRange(for: timeline), options.settings(for: timeline),
                                                        options.estimatedBytes(for: timeline))
        Task { await queue.add(timeline: timeline, project: project, range: range, settings: settings, to: url, estimatedBytes: bytes) }
        session.statusMessage = "Exporting \(url.lastPathComponent)"
        close()
    }
}
