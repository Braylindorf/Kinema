// OWNER: lead (contract). The public API is fixed. The pipeline lives in the Engine workstream.
import Foundation
import KinemaCore

/// Renders a timeline to a movie file.
public enum Exporter {
    /// Exports `range` of `timeline` (nil = In to Out when both are set, else the whole timeline) to `url`.
    ///
    /// Always renders from the original media at full quality, whatever the playback resolution or
    /// proxies in use. Reports progress through `context` and stops promptly when it is cancelled,
    /// deleting the partial file and throwing `CancellationError`.
    public static func export(timeline: Timeline, project: Project, range: TimeRange? = nil, settings: ExportSettings,
                              to url: URL, services: EngineServices, context: WorkContext = WorkContext()) async throws {
        let pipeline = FramePipeline(services)
        // Explicit priority avoids inheriting main-actor isolation or a caller's interactive QoS.
        let job = Task.detached(priority: .userInitiated) {
            try await write(timeline: timeline, project: project, range: range, settings: settings,
                            to: url, pipeline: pipeline, media: services.media, context: context)
        }
        try await withTaskCancellationHandler {
            try await job.value
        } onCancel: {
            job.cancel()
        }
    }
}
