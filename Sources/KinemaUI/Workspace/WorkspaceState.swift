// OWNER: App workstream (W7). The window's arrangement and view choices: the workspace preset, which panels
// show, the left pane's tab, the monitors' zoom and overlays, and which panel has focus. Observable, and
// it changes only when someone changes a view choice (never per frame).
import AppKit
import KinemaCore
import KinemaEngine
import Observation

/// The panels of the main window.
public enum WorkspacePanel: String, CaseIterable, Sendable, Codable {
    case project, effects, source, program, inspector, timeline, scopes, mixer

    public var title: String {
        switch self {
        case .project: "Project"
        case .effects: "Effects"
        case .source: "Source"
        case .program: "Program"
        case .inspector: "Effect Controls"
        case .timeline: "Timeline"
        case .scopes: "Scopes"
        case .mixer: "Mixer"
        }
    }
}

/// The arrangements in Window ▸ Workspaces.
public enum WorkspacePreset: String, CaseIterable, Sendable, Codable {
    case editing, color, audio, effects

    public var title: String {
        switch self {
        case .editing: "Editing"
        case .color: "Color"
        case .audio: "Audio"
        case .effects: "Effects"
        }
    }
}

/// Where each pane sits and how big it is in one preset. Sizes are in points.
public struct WorkspaceLayout: Codable, Hashable, Sendable {
    /// Left column (project/effects or scopes).
    public var leftWidth: Double
    public var leftCollapsed: Bool
    public var sourceCollapsed: Bool
    /// Width of the source monitor as a fraction of the two monitors together.
    public var sourceFraction: Double
    public var inspectorWidth: Double
    public var inspectorCollapsed: Bool
    /// The timeline's height as a fraction of the window's content height.
    public var timelineFraction: Double
    /// The left column's tab.
    public var leftTab: WorkspacePanel

    public static func defaults(for preset: WorkspacePreset) -> WorkspaceLayout {
        switch preset {
        case .editing:
            WorkspaceLayout(leftWidth: 300, leftCollapsed: false, sourceCollapsed: false, sourceFraction: 0.5, inspectorWidth: 330,
                            inspectorCollapsed: false, timelineFraction: 0.42, leftTab: .project)
        case .color:
            WorkspaceLayout(leftWidth: 360, leftCollapsed: false, sourceCollapsed: true, sourceFraction: 0.4, inspectorWidth: 360,
                            inspectorCollapsed: false, timelineFraction: 0.32, leftTab: .scopes)
        case .audio:
            WorkspaceLayout(leftWidth: 330, leftCollapsed: false, sourceCollapsed: false, sourceFraction: 0.5, inspectorWidth: 320,
                            inspectorCollapsed: false, timelineFraction: 0.5, leftTab: .mixer)
        case .effects:
            WorkspaceLayout(leftWidth: 300, leftCollapsed: false, sourceCollapsed: true, sourceFraction: 0.4, inspectorWidth: 380,
                            inspectorCollapsed: false, timelineFraction: 0.4, leftTab: .effects)
        }
    }
}

public enum MonitorZoom: Hashable, Sendable, CaseIterable {
    case fit, p25, p50, p75, p100, p150, p200, p400

    public var title: String {
        switch self {
        case .fit: "Fit"
        case .p25: "25%"
        case .p50: "50%"
        case .p75: "75%"
        case .p100: "100%"
        case .p150: "150%"
        case .p200: "200%"
        case .p400: "400%"
        }
    }

    /// Screen pixels per picture pixel (nil = fit).
    public var scale: Double? {
        switch self {
        case .fit: nil
        case .p25: 0.25
        case .p50: 0.5
        case .p75: 0.75
        case .p100: 1
        case .p150: 1.5
        case .p200: 2
        case .p400: 4
        }
    }
}

@MainActor @Observable
public final class WorkspaceState {
    public var preset: WorkspacePreset = .editing
    /// The left column's tab (Project, Effects, or Scopes in the Color workspace).
    public var leftTab: WorkspacePanel = .project
    public var projectViewIsGrid = false
    public var projectSearch = ""
    /// The bin the project panel shows the contents of in icon view (nil = top level).
    public var gridBinID: UUID?

    /// The panel the keyboard is in. Transport keys drive the source engine when the source monitor
    /// or the project panel has focus, the program engine otherwise.
    public var focusedPanel: WorkspacePanel = .timeline
    /// The monitor that last had focus (what J/K/L drive when focus is in neither).
    public var activeMonitor: MonitorTarget = .program

    public var programZoom: MonitorZoom = .fit
    public var sourceZoom: MonitorZoom = .fit
    public var showsSafeMargins = false
    /// The program monitor's playback performance overlay.
    public var showsPlaybackStatistics = false
    public var showsToolsPalette = true
    public var showsAudioMeters = true
    /// What the scopes panel draws.
    public var scopeKind = 0

    /// Asked by the effects browser's search field to take focus (Edit ▸ Find focuses the project's).
    public var searchFocusRequest = 0
    public var effectsSearch = ""

    /// The sheet open on the main window, if any.
    public var dialog: WorkspaceDialog?

    /// Where remembered layouts are kept (the snapshot runner uses a throwaway suite).
    public var defaults: UserDefaults = .standard

    public init() {}

    /// The engine the transport keys drive now.
    public func transportTarget() -> MonitorTarget {
        switch focusedPanel {
        case .source: .source
        case .program, .timeline, .inspector: .program
        case .project, .effects, .scopes, .mixer: activeMonitor
        }
    }

    // MARK: Remembered layouts

    /// The layout of each preset as the person last left it.
    public func layout(for preset: WorkspacePreset) -> WorkspaceLayout {
        guard let data = defaults.data(forKey: "workspace.layout.\(preset.rawValue)"),
              let layout = try? JSONDecoder().decode(WorkspaceLayout.self, from: data) else { return .defaults(for: preset) }
        return layout
    }

    public func remember(_ layout: WorkspaceLayout, for preset: WorkspacePreset) {
        if let data = try? JSONEncoder().encode(layout) { defaults.set(data, forKey: "workspace.layout.\(preset.rawValue)") }
    }

    public func forgetLayout(for preset: WorkspacePreset) {
        defaults.removeObject(forKey: "workspace.layout.\(preset.rawValue)")
    }
}

/// The sheets the main window shows.
public enum WorkspaceDialog: Hashable, Identifiable, Sendable {
    case export
    case newSequence
    case sequenceSettings(UUID)
    case speedDuration
    case audioGain
    case renameClip(UUID)
    case pasteAttributes
    case colorMatte
    case editMarker(UUID)

    public var id: String {
        switch self {
        case .export: "export"
        case .newSequence: "newSequence"
        case .sequenceSettings(let id): "sequenceSettings.\(id)"
        case .speedDuration: "speed"
        case .audioGain: "gain"
        case .renameClip(let id): "rename.\(id)"
        case .pasteAttributes: "pasteAttributes"
        case .colorMatte: "colorMatte"
        case .editMarker(let id): "marker.\(id)"
        }
    }
}
