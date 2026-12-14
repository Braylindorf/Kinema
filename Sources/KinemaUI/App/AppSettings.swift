// OWNER: App workstream (W7). The Settings window's values, kept in the person's defaults.
import AppKit
import KinemaAudio
import KinemaCore
import KinemaEngine
import KinemaMedia
import Observation

@MainActor @Observable
public final class AppSettings {
    public static let shared = AppSettings()

    public enum Appearance: String, CaseIterable, Sendable {
        case system, dark, light
        public var title: String { self == .system ? "Match System" : rawValue.capitalized }
    }

    public var appearance: Appearance { didSet { store(appearance.rawValue, "appearance"); apply() } }
    /// Seconds a still image, title or matte lasts when placed.
    public var stillSeconds: Double { didSet { store(stillSeconds, "stillSeconds") } }
    /// Frames of a default transition (⌘D) at the sequence's rate.
    public var transitionFrames: Int { didSet { store(transitionFrames, "transitionFrames") } }
    public var defaultSequencePresetID: String { didSet { store(defaultSequencePresetID, "sequencePreset") } }
    public var playbackQuality: PlaybackQuality { didSet { store(playbackQuality.rawValue, "playbackQuality") } }
    /// The output device's unique id (empty = the system default). Applied to `AudioDevices` at once.
    public var audioDeviceUID: String { didSet { store(audioDeviceUID, "audioDevice"); applyAudioDevice() } }
    /// The most the media library keeps on disk, in megabytes (0 = no limit).
    public var cacheLimitMB: Int { didSet { store(cacheLimitMB, "cacheLimitMB") } }
    /// The most decoded frames may hold in memory, in megabytes (0 = chosen from physical memory).
    public var frameCacheMB: Int { didSet { store(frameCacheMB, "frameCacheMB") } }
    /// Minutes between autosaves (0 = off).
    public var autosaveMinutes: Int { didSet { store(autosaveMinutes, "autosaveMinutes") } }
    /// Playback reads a clip's proxy when it has one (View ▸ Use Proxies). Export always reads the original.
    public var usesProxies: Bool { didSet { store(usesProxies, "usesProxies") } }

    @ObservationIgnored private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        appearance = Appearance(rawValue: defaults.string(forKey: "settings.appearance") ?? "") ?? .dark
        stillSeconds = defaults.object(forKey: "settings.stillSeconds") as? Double ?? 5
        transitionFrames = defaults.object(forKey: "settings.transitionFrames") as? Int ?? 30
        defaultSequencePresetID = defaults.string(forKey: "settings.sequencePreset") ?? SequencePreset.defaultID
        playbackQuality = PlaybackQuality(rawValue: defaults.object(forKey: "settings.playbackQuality") as? Double ?? 1) ?? .full
        audioDeviceUID = defaults.string(forKey: "settings.audioDevice") ?? ""
        cacheLimitMB = defaults.object(forKey: "settings.cacheLimitMB") as? Int ?? 8192
        frameCacheMB = defaults.object(forKey: "settings.frameCacheMB") as? Int ?? 0
        autosaveMinutes = defaults.object(forKey: "settings.autosaveMinutes") as? Int ?? 5
        usesProxies = defaults.object(forKey: "settings.usesProxies") as? Bool ?? true
    }

    public var stillDuration: MediaTime { MediaTime(seconds: max(stillSeconds, 0.1)) }

    public func transitionDuration(at rate: FrameRate) -> MediaTime { rate.time(ofFrame: max(transitionFrames, 1)) }

    public var defaultSequencePreset: SequencePreset {
        SequencePreset.preset(defaultSequencePresetID) ?? SequencePreset.preset(SequencePreset.defaultID)!
    }

    /// Points `AudioDevices` at the chosen output (empty follows the system default).
    public func applyAudioDevice() {
        AudioDevices.preferredOutputUID = audioDeviceUID.isEmpty ? nil : audioDeviceUID
    }

    /// Gives the media library the cache budgets chosen here.
    public func applyCaches(to media: MediaLibrary) {
        media.setFrameCacheBudget(bytes: frameCacheMB > 0 ? Int64(frameCacheMB) << 20 : nil)
        media.setDiskCacheBudget(bytes: cacheLimitMB > 0 ? Int64(cacheLimitMB) << 20 : nil)
        media.useProxies = usesProxies
    }

    /// Applies the appearance to the app. Dark is the default: a video editor lives in dark rooms.
    public func apply() {
        switch appearance {
        case .system: NSApp?.appearance = nil
        case .dark: NSApp?.appearance = NSAppearance(named: .darkAqua)
        case .light: NSApp?.appearance = NSAppearance(named: .aqua)
        }
    }

    private func store(_ value: Any, _ key: String) { defaults.set(value, forKey: "settings.\(key)") }
}
