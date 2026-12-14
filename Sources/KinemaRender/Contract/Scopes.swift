// OWNER: lead (contract). The Color workstream owns the internals: the body is a blank stand-in.
import Foundation
import KinemaCore

public enum ScopeKind: String, CaseIterable, Sendable {
    /// Luma against horizontal position.
    case waveform
    /// Red, green and blue waveforms side by side.
    case rgbParade
    case vectorscope
    case histogram
}

/// Draws video scopes: a picture of where a frame's pixels sit in brightness and colour.
public final class ScopeRenderer: @unchecked Sendable {
    let engine: ScopeEngine

    public init() throws { engine = try ScopeEngine() }

    /// The scope of `frame` as a new `bgra8` frame `size` pixels large, drawn for a dark panel
    /// (graticule and labels included). Safe to call from any thread; cheap enough to run on every
    /// displayed frame during playback.
    public func render(_ kind: ScopeKind, of frame: VideoFrame, size: PixelSize) async throws -> VideoFrame {
        try await render(kind, of: frame, size: size, options: ScopeOptions())
    }
}
