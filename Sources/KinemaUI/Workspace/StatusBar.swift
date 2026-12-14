// OWNER: App workstream (W7). The status bar: the one place messages and job progress appear. On the left,
// the last thing that happened (problems in the danger colour, said in words); on the right, the running
// job with its progress and a way to the export queue.
import AppKit
import KinemaCore
import SwiftUI

struct StatusBar: View {
    let session: EditorSession
    let queue: ExportJobs
    let activity: EngineActivity
    var openQueue: () -> Void

    var body: some View {
        HStack(spacing: Theme.space3) {
            if let message = session.statusMessage {
                Text(message)
                    .foregroundStyle(Self.isProblem(message) ? Theme.danger : Theme.muted)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(message)
            }
            Spacer(minLength: Theme.space3)
            if let job = session.jobs.first {
                jobView(title: job.title, progress: job.progress)
            }
            if let conforming = activity.conforming {
                jobView(title: conforming.title, progress: conforming.progress)
            }
            if let export = queue.activeJob {
                jobView(title: "Exporting \(export.name)", progress: export.progress)
                Button("Cancel") { queue.cancel(export.id) }
                    .buttonStyle(KinemaButtonStyle(.ghost)).controlSize(.small)
            }
            if !queue.jobs.isEmpty {
                let waiting = queue.jobs.filter { $0.state == .waiting }.count
                Button(waiting > 0 ? "Queue (\(waiting) waiting)" : "Export Queue", action: openQueue)
                    .buttonStyle(KinemaButtonStyle(.ghost)).controlSize(.small)
            }
        }
        .font(Theme.textLabel)
        .padding(.horizontal, Theme.space3)
        .frame(height: Theme.statusHeight)
        .frame(maxWidth: .infinity)
        .background(Theme.surface)
        .overlay(alignment: .top) { HLine() }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Status")
    }

    private func jobView(title: String, progress: Double) -> some View {
        HStack(spacing: Theme.space2) {
            Text(title).foregroundStyle(Theme.muted).lineLimit(1)
            ProgressView(value: progress).progressViewStyle(.linear).frame(width: 96).controlSize(.small)
            Text("\(Int((progress * 100).rounded()))%").font(Theme.textData).foregroundStyle(Theme.muted).frame(width: 34, alignment: .trailing)
        }
    }

    /// Kinema's problems are sentences about what went wrong; ordinary news starts with what was done.
    static func isProblem(_ message: String) -> Bool {
        let quiet = ["Imported", "Exported", "Exporting", "Copied", "Saved", "Relinked", "Opened", "Export of", "Restored", "Autosaved", "Snapping", "Cleared", "Proxy"]
        return !quiet.contains { message.hasPrefix($0) }
    }
}
