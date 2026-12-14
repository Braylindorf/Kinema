// OWNER: App workstream (W7). The app's other windows: Settings, the keyboard-shortcuts reference and the
// export queue.
import AppKit
import KinemaAudio
import KinemaMedia
import KinemaCore
import KinemaEngine
import SwiftUI

struct SettingsView: View {
    @Bindable var settings: AppSettings
    /// The media library whose caches the Media Cache section shows and controls.
    let media: MediaLibrary
    @State private var devices: [AudioOutputDevice] = []
    @State private var usage: MediaCacheUsage?
    @State private var cleared: String?

    var body: some View {
        Form {
            Section("General") {
                Picker("Appearance", selection: $settings.appearance) {
                    ForEach(AppSettings.Appearance.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                Picker("Autosave", selection: $settings.autosaveMinutes) {
                    Text("Off").tag(0)
                    ForEach([1, 2, 5, 10, 15], id: \.self) { Text("Every \($0) minute\($0 == 1 ? "" : "s")").tag($0) }
                }
            }
            Section("Editing") {
                HStack {
                    Text("Still image and title duration")
                    Spacer()
                    TextField("", value: $settings.stillSeconds, format: .number.precision(.fractionLength(0...2))).frame(width: 60)
                    Text("seconds").foregroundStyle(Theme.muted)
                }
                Stepper("Default transition: \(settings.transitionFrames) frames", value: $settings.transitionFrames, in: 1...600)
                Picker("New sequence preset", selection: $settings.defaultSequencePresetID) {
                    ForEach(SequencePreset.all) { Text($0.name).tag($0.id) }
                }
            }
            Section("Playback") {
                Picker("Playback resolution", selection: $settings.playbackQuality) {
                    Text("Full").tag(PlaybackQuality.full)
                    Text("1/2").tag(PlaybackQuality.half)
                    Text("1/4").tag(PlaybackQuality.quarter)
                }
                Picker("Audio output", selection: $settings.audioDeviceUID) {
                    Text("System Default").tag("")
                    ForEach(devices) { device in
                        Text(device.isSystemDefault ? "\(device.name) (current default)" : device.name).tag(device.id)
                    }
                    if !settings.audioDeviceUID.isEmpty, !devices.contains(where: { $0.id == settings.audioDeviceUID }) {
                        Text("Disconnected device (using System Default)").tag(settings.audioDeviceUID)
                    }
                }
            }
            Section("Media Cache") {
                LabeledContent("Location") {
                    HStack(spacing: Theme.space2) {
                        Text(media.cacheLocation.path(percentEncoded: false)).foregroundStyle(Theme.muted).lineLimit(1).truncationMode(.head)
                        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([media.cacheLocation]) }
                    }
                }
                LabeledContent("In use") {
                    Text(usage.map { "\(ByteText.string($0.memoryBytes)) in memory · \(ByteText.string($0.diskBytes)) on disk" } ?? "—")
                        .font(Theme.textValue).foregroundStyle(Theme.muted)
                }
                Picker("Decoded frames in memory", selection: $settings.frameCacheMB) {
                    Text("Automatic").tag(0)
                    ForEach([512, 1024, 2048, 4096], id: \.self) { Text(ByteText.string(Int64($0) << 20)).tag($0) }
                }
                Picker("Disk cache limit", selection: $settings.cacheLimitMB) {
                    Text("No limit").tag(0)
                    ForEach([1024, 2048, 4096, 8192, 16384], id: \.self) { Text(ByteText.string(Int64($0) << 20)).tag($0) }
                }
                HStack {
                    Text(cleared ?? "Conformed sound, waveform peaks and thumbnails are rebuilt when needed; proxies are kept.")
                        .font(Theme.textLabel).foregroundStyle(Theme.muted)
                    Spacer()
                    Button("Clear Cache") {
                        do {
                            try media.clearCaches()
                            cleared = "Cache cleared."
                        } catch {
                            cleared = "\(error)"
                        }
                        usage = media.cacheUsage
                    }
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 540)
        .onAppear {
            devices = AudioDevices.outputs()
            usage = media.cacheUsage
        }
        .onChange(of: settings.frameCacheMB) { _, _ in settings.applyCaches(to: media); usage = media.cacheUsage }
        .onChange(of: settings.cacheLimitMB) { _, _ in settings.applyCaches(to: media); usage = media.cacheUsage }
    }
}

/// Every shortcut in the menu bar, grouped by menu, searchable.
struct ShortcutsView: View {
    let entries: [(String, String, String)]
    @State private var search = ""

    private var filtered: [(String, String, String)] {
        let query = search.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return entries }
        return entries.filter { "\($0.0) \($0.1) \($0.2)".range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
    }

    var body: some View {
        VStack(spacing: 0) {
            SearchField(text: $search, prompt: "Search shortcuts").frame(height: 22).padding(Theme.space3)
            HLine()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    let groups = Dictionary(grouping: filtered, by: { $0.0.components(separatedBy: " ▸ ").first ?? $0.0 })
                    let order = entries.map { $0.0.components(separatedBy: " ▸ ").first ?? $0.0 }.reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
                    ForEach(order.filter { groups[$0] != nil }, id: \.self) { menu in
                        Text(menu).font(Theme.textHeading).padding(.horizontal, Theme.space4).padding(.top, Theme.space3).padding(.bottom, Theme.space1)
                        ForEach(Array(groups[menu]!.enumerated()), id: \.offset) { _, entry in
                            HStack {
                                Text(entry.1).font(Theme.textBody)
                                Spacer()
                                Text(entry.2).font(Theme.textValueBold).foregroundStyle(Theme.muted)
                            }
                            .padding(.horizontal, Theme.space4)
                            .frame(height: Theme.rowHeight - 6)
                        }
                    }
                }
                .padding(.bottom, Theme.space3)
            }
        }
        .frame(width: 440, height: 560)
        .background(Theme.surface)
    }
}

/// The export queue: each job with its progress, and cancel or reveal.
struct ExportQueueView: View {
    let queue: ExportJobs

    var body: some View {
        VStack(spacing: 0) {
            if queue.jobs.isEmpty {
                EmptyState(symbol: "tray", title: "No exports", detail: "Choose File ▸ Export ▸ Media… (⌘M) to export the sequence.")
            } else {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(queue.jobs) { job in
                            HStack(spacing: Theme.space3) {
                                Image(systemName: icon(job.state)).foregroundStyle(job.state.isFailure ? Theme.danger : Theme.muted).frame(width: Theme.space4)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(job.name).font(Theme.textBody).lineLimit(1)
                                    Text(detail(job)).font(Theme.textLabel).foregroundStyle(job.state.isFailure ? Theme.danger : Theme.muted).lineLimit(2)
                                }
                                Spacer()
                                if job.state == .running {
                                    ProgressView(value: job.progress).frame(width: 120).controlSize(.small)
                                }
                                if job.state == .running || job.state == .waiting {
                                    Button("Cancel") { queue.cancel(job.id) }.buttonStyle(KinemaButtonStyle(.secondary))
                                } else if job.state == .finished {
                                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([job.url]) }.buttonStyle(KinemaButtonStyle(.secondary))
                                }
                            }
                            .padding(.horizontal, Theme.space4)
                            .frame(minHeight: 48)
                            HLine()
                        }
                    }
                }
                HStack {
                    Spacer()
                    Button("Clear Finished") { queue.clearFinished() }.buttonStyle(KinemaButtonStyle(.ghost))
                        .disabled(because: queue.jobs.allSatisfy { $0.state.isUnfinished } ? "Nothing has finished yet." : nil)
                }
                .padding(Theme.space3)
            }
        }
        .frame(width: 520, height: 320)
        .background(Theme.surface)
    }

    private func icon(_ state: ExportJobs.State) -> String {
        switch state {
        case .waiting: "clock"
        case .running, .cancelling: "arrow.down.circle"
        case .finished: "checkmark.circle"
        case .failed: "exclamationmark.triangle"
        case .cancelled: "xmark.circle"
        }
    }

    private func detail(_ job: ExportJobs.Job) -> String {
        switch job.state {
        case .waiting: return "Waiting · about \(ByteText.string(job.estimatedBytes))"
        case .running: return "\(Int(job.progress * 100))% · about \(ByteText.string(job.estimatedBytes))"
        case .cancelling: return "Cancelling…"
        case .finished:
            let size = (try? job.url.resourceValues(forKeys: [.fileSizeKey]).fileSize).flatMap { $0 }.map { ByteText.string(Int64($0)) } ?? ""
            return "Done · \(size)"
        case .failed(let message): return message
        case .cancelled: return "Cancelled"
        }
    }
}

extension ExportJobs.State {
    var isFailure: Bool { if case .failed = self { true } else { false } }
}
