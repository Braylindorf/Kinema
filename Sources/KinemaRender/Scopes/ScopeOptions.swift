import KinemaCore

/// Display controls shared by the four video scopes.
public struct ScopeOptions: Sendable, Hashable {
    /// Trace intensity multiplier. A value of one uses the normal exposure.
    public var brightness: Float
    /// Visible histogram and waveform channels. The automatic setting uses luma for the
    /// waveform and all four channels for the histogram. RGB parade always has three lanes.
    public var channels: Channels
    /// Scale markings drawn underneath the trace.
    public var graticule: Graticule

    public enum Channels: Sendable, Hashable { case automatic, luma, rgb, all }
    public enum Graticule: Sendable, Hashable { case full, lines, none }

    public init(brightness: Float = 1, channels: Channels = .automatic, graticule: Graticule = .full) {
        self.brightness = brightness
        self.channels = channels
        self.graticule = graticule
    }
}

extension ScopeRenderer {
    /// Draws a scope with the supplied trace and graticule settings.
    public func render(
        _ kind: ScopeKind, of frame: VideoFrame, size: PixelSize, options: ScopeOptions
    ) async throws -> VideoFrame {
        try await engine.render(kind, frame: frame, size: size, options: options)
    }
}
