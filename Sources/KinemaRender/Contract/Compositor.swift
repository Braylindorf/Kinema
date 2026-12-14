// OWNER: lead (contract). The public API and its documented meaning are fixed.
import CoreVideo
import Foundation
import KinemaCore
import Metal

public struct RenderOptions: Hashable, Sendable {
    /// Rendered pixels per timeline pixel: 1 (full), 0.5 (half) or 0.25 (quarter) for playback.
    /// The output frame is the timeline's size times this, rounded to even numbers.
    public var scale: Double
    /// False = a `bgra8` frame (display, 8-bit export). True = an `rgba16Float` frame, for exports
    /// whose codec keeps more than 8 bits (HEVC 10-bit, ProRes).
    public var highPrecision: Bool

    public init(scale: Double = 1, highPrecision: Bool = false) {
        self.scale = scale
        self.highPrecision = highPrecision
    }
}

/// Draws frames: turns a `FrameComposition` and the decoded pictures it needs into one finished picture.
///
/// One compositor serves the whole app. `render` may be called from any thread and calls may overlap
/// (the program monitor playing while the source monitor scrubs and an export runs).
public final class Compositor: @unchecked Sendable {
    // Only the synchronized resource caches contain shared mutable state. Encoding is per call.
    private let device: RenderDevice
    private let outputs = OutputPools()
    private let titles = TitleTextures()

    public init() throws { device = try RenderDevice.shared() }

    /// Compiles the built-in render, effect, transition and viewer pipelines off the caller's actor.
    public func warmUp() async throws {
        try await Task.detached(priority: .userInitiated) { [device] in
            try CompositionEncoder.warmUp(device)
            try StandardEffects.warmUp(device)
            try StandardTransitions.warmUp(device)
            try ViewerDrawing.warmUp(device)
        }.value
    }

    /// Renders `composition`. `sources` holds a decoded frame for each of `composition.mediaRequests`;
    /// a layer whose frame is missing is left out rather than failing the frame.
    ///
    /// The returned frame is new, IOSurface-backed, in Rec. 709, with `time == composition.time`, and
    /// its pixels are complete when this returns (the call suspends, without blocking a thread, until
    /// the GPU has finished).
    public func render(_ composition: FrameComposition, sources: SourceFrames, options: RenderOptions = RenderOptions()) async throws -> VideoFrame {
        try await renderMeasured(composition, sources: sources, options: options, measure: nil)
    }

    @concurrent
    package func renderMeasured(_ composition: FrameComposition, sources: SourceFrames, options: RenderOptions,
                        measure: (@Sendable (Double, Double) -> Void)?) async throws -> VideoFrame {
        try await renderFrame(composition, sources: sources, options: options, videoRange10Bit: nil, measure: measure)
    }

    /// Renders directly into the hardware encoder's video-range Y'CbCr planes.
    @concurrent
    package func renderForEncoding(_ composition: FrameComposition, sources: SourceFrames, options: RenderOptions,
                                   tenBit: Bool) async throws -> VideoFrame {
        try await renderFrame(composition, sources: sources, options: options, videoRange10Bit: tenBit, measure: nil)
    }

    @concurrent
    private func renderFrame(_ composition: FrameComposition, sources: SourceFrames, options: RenderOptions,
                             videoRange10Bit: Bool?, measure: (@Sendable (Double, Double) -> Void)?) async throws -> VideoFrame {
        let start = measure == nil ? 0 : ProcessInfo.processInfo.systemUptime
        let scale = options.scale
        guard scale.isFinite, scale > 0, Double(composition.size.width) * scale <= 16_384,
              Double(composition.size.height) * scale <= 16_384 else {
            throw KinemaError("The requested render size is invalid.")
        }
        let size = composition.size.isEmpty ? PixelSize(width: 2, height: 2) : composition.size.scaled(by: scale)
        guard let command = device.queue.makeCommandBuffer() else {
            throw KinemaError("Couldn't start a GPU command buffer.")
        }
        command.label = "Kinema composite"
        let context = EffectContext(device: device, commandBuffer: command, frameSize: size, renderScale: scale,
                                    time: composition.time)
        let encoder = CompositionEncoder(context: context, sources: sources, titles: titles)
        let buffer: CVPixelBuffer
        if let tenBit = videoRange10Bit {
            buffer = try outputs.make(size: size, format: tenBit ? PixelFormats.yuv10 : PixelFormats.yuv8)
            try encoder.encodeDelivery(composition, into: buffer, tenBit: tenBit)
        } else {
            buffer = try outputs.make(size: size, highPrecision: options.highPrecision)
            let target = try device.texture(for: buffer, format: options.highPrecision ? .rgba16Float : .bgra8Unorm, renderTarget: true)
            try encoder.encode(composition, into: target)
        }
        let cpu = measure == nil ? 0 : ProcessInfo.processInfo.systemUptime - start
        await context.commitAndWait()
        // A texture retains its IOSurface, but Core Video must also see the buffer as in use
        // until completion so another decoder request cannot recycle those storage pages.
        withExtendedLifetime(sources) {}
        guard command.status == .completed else { throw KinemaError("The GPU couldn't finish rendering the picture.") }
        measure?(cpu, command.gpuEndTime - command.gpuStartTime)
        return VideoFrame(pixelBuffer: buffer, time: composition.time)
    }
}
