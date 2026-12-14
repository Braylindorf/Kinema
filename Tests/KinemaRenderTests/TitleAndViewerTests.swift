import AppKit
import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
import KinemaCore
import Synchronization
import Testing
import UniformTypeIdentifiers
@testable import KinemaRender

@Suite struct TitleAndViewerTests {
    @Test func titleRasterMatchesBoundsAndScale() async throws {
        let compositor = try Compositor()
        let size = PixelSize(width: 320, height: 180)
        var title = TitleLayer.text("Kinema\nCore Text")
        title.position = .init(x: 0.61, y: 0.56)
        title.size.x = 0.45
        title.alignment = .right
        title.tracking = 65
        title.lineSpacing = 1.15
        title.fontSize = 0.12
        title.isBold = true
        title.isItalic = true
        title.strokeWidth = 0.005
        title.backgroundColor = .init(red: 0.12, green: 0.33, blue: 0.62, alpha: 0.9)
        title.backgroundPadding = 0.03
        let composition = FrameComposition(time: .zero, size: size, background: .clear, items: [
            .layer(.init(clipID: UUID(), source: .title(.init(layers: [title])), sourceSize: size)),
        ])
        let full = try await compositor.render(composition, sources: .init())
        let half = try await compositor.render(composition, sources: .init(), options: .init(scale: 0.5))
        for frame in [full, half] {
            let bounds = TitleLayout.bounds(of: title, frameSize: frame.size)
                .applying(CGAffineTransform(scaleX: CGFloat(frame.size.width), y: CGFloat(frame.size.height)))
            let data = try RenderFixtures.bytes(frame)
            let width = frame.size.width
            let pixels = (0..<(width * frame.size.height)).filter { data[$0 * 4 + 3] > 12 }
            #expect(pixels.count > 500)
            #expect(pixels.allSatisfy { index in
                bounds.insetBy(dx: -1, dy: -1).contains(CGPoint(x: index % width, y: index / width))
            })
            let right = try #require(pixels.map { $0 % width }.max())
            #expect(abs(CGFloat(right) - bounds.maxX) <= 2)
        }
        let a = try RenderFixtures.channels(full, x: 140, y: 105)
        let b = try RenderFixtures.channels(half, x: 70, y: 52)
        #expect(zip(a, b).allSatisfy { abs($0 - $1) <= 3 })
    }

    @MainActor
    @Test func viewerRecoversDroppedDrawablesAcrossLifecycleChanges() async throws {
        struct Attempt: Sendable {
            let time: MediaTime?
            let size: PixelSize
            let finish: @Sendable (ViewerPresenter.Outcome) -> Void
        }
        let attempts = Mutex<[Attempt]>([])
        let presenter = ViewerPresenter { drawing, _, _, finish in
            attempts.withLock { $0.append(Attempt(time: drawing.frame?.time, size: drawing.size, finish: finish)) }
        }
        var visible = true
        let rect = CGRect(x: 0, y: 0, width: 240, height: 160)
        _ = NSApplication.shared
        let window = NSWindow(contentRect: rect, styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let parent = NSView(frame: rect)
        window.contentView = parent
        let view = ViewerView(frame: rect, presenter: presenter) { _ in visible }
        parent.addSubview(view)
        let pattern = try RenderFixtures.pattern(size: .init(width: 96, height: 64))
        func frame(_ seconds: Double) -> VideoFrame {
            VideoFrame(pixelBuffer: pattern.pixelBuffer, time: .init(seconds: seconds))
        }
        func next(_ seconds: Double, width: Int = 240) async throws -> Attempt {
            let time = MediaTime(seconds: seconds)
            let scaledWidth = Int(CGFloat(width) * window.backingScaleFactor)
            let found = await waitFor {
                attempts.withLock { $0.contains { $0.time == time && $0.size.width == scaledWidth } }
            }
            let match = attempts.withLock { attempts in
                guard let index = attempts.firstIndex(where: { $0.time == time && $0.size.width == scaledWidth }) else { return nil as Attempt? }
                return attempts.remove(at: index)
            }
            guard found, let match else {
                throw KinemaError("Frame at \(seconds) s never reached a \(width)-point drawable.")
            }
            return match
        }

        view.enqueue(frame(1))
        try await next(1).finish(.retry) // The only drawable was skipped. No subsequent frame is sent.
        try await next(1).finish(.presented)
        #expect(view.presentedFrameCount == 1 && view.currentFrame?.time == frame(1).time)

        view.enqueue(frame(2))
        let beforeHide = try await next(2)
        parent.isHidden = true
        beforeHide.finish(.presented) // An old window generation cannot acknowledge this frame.
        view.enqueue(frame(3))
        parent.isHidden = false
        try await next(3).finish(.presented)
        #expect(view.presentedFrameCount == 2 && view.currentFrame?.time == frame(3).time)

        view.removeFromSuperview()
        view.enqueue(frame(4))
        parent.addSubview(view)
        let beforeResize = try await next(4)
        view.setFrameSize(.init(width: 300, height: 160))
        view.layout()
        beforeResize.finish(.retry)
        try await next(4, width: 300).finish(.presented)
        #expect(view.presentedFrameCount == 3 && view.currentFrame?.time == frame(4).time)

        func changeOcclusion(visible newValue: Bool) {
            visible = newValue
            NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        }
        changeOcclusion(visible: false)
        view.enqueue(frame(5))
        // Let the producer's wake reach the main actor while the window still can't draw.
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        #expect(view.presentedFrameCount == 3)
        #expect(attempts.withLock { !$0.contains { $0.time == frame(5).time } })
        changeOcclusion(visible: true)
        try await next(5, width: 300).finish(.presented)
        #expect(view.presentedFrameCount == 4 && view.currentFrame?.time == frame(5).time)
    }

    @MainActor
    @Test func viewerFitsPansCoalescesAndSnapshotsWithoutPresenting() async throws {
        let view = ViewerView(frame: CGRect(x: 0, y: 0, width: 200, height: 180))
        let size = PixelSize(width: 96, height: 64)
        view.setPictureSize(size)
        #expect(abs(view.pictureRect.minY - 23.333333) < 0.001)
        #expect(view.pictureRect.width == 200)
        view.zoom = .scale(4)
        view.panOffset = CGPoint(x: 12, y: -8)
        #expect(view.pictureRect == CGRect(x: 16, y: 18, width: 192, height: 128))
        let compositor = try Compositor()
        let composition = FrameComposition(time: .zero, size: size, background: .clear, items: [
            RenderFixtures.layer(.init(red: 0.85, green: 0.3, blue: 0.10, alpha: 0.5), size: size),
        ])
        let latest = try await compositor.render(composition, sources: .init(), options: .init(highPrecision: true))
        let old = try RenderFixtures.pattern(size: size)
        view.showsTransparency = true
        view.overlays = [.safeMargins, .centerCross, .ruleOfThirds]
        await Task.detached { [sink = view.frameSink] in
            sink.enqueue(old)
            sink.enqueue(latest)
        }.value
        let picture = try await view.snapshotImage()
        let snapshot = try #require(picture)
        #expect(snapshot.width == 400 && snapshot.height == 360)
        #expect(view.presentedFrameCount == 0)
        let buffer = try PixelBuffers.make(from: snapshot)
        let left = try #require(PixelBuffers.pixel(in: buffer, x: 60, y: 90))
        let right = try #require(PixelBuffers.pixel(in: buffer, x: 75, y: 90))
        #expect(left.r > left.b + 45)
        #expect(right.r > right.b + 45)
        #expect(abs(Int(left.r) - Int(right.r)) > 8)
        writeIfRequested(snapshot, name: "viewer")
    }

    @MainActor
    @Test(.enabled(if: ProcessInfo.processInfo.environment["KINEMA_RENDER_LIVE"] == "1"))
    func viewerPresentsInVisibleWindowAndIdles() async throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.finishLaunching()
        let window = NSWindow(contentRect: CGRect(x: 120, y: 120, width: 240, height: 160),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.level = .floating
        let view = ViewerView(frame: CGRect(x: 0, y: 0, width: 240, height: 160))
        window.contentView = view
        defer { window.close() }
        window.orderFrontRegardless()
        guard await waitFor({ window.occlusionState.contains(.visible) }) else {
            print("Live monitor check skipped because the test window is occluded.")
            return
        }
        let size = PixelSize(width: 96, height: 64)
        let pattern = try RenderFixtures.pattern(size: size)
        let first = VideoFrame(pixelBuffer: pattern.pixelBuffer, time: .init(seconds: 1))
        let second = VideoFrame(pixelBuffer: pattern.pixelBuffer, time: .init(seconds: 2))
        view.display(first)
        let firstPresented = await waitFor { view.currentFrame?.time == first.time }
        #expect(firstPresented)
        let count = view.presentedFrameCount
        await Task.detached { [sink = view.frameSink] in sink.enqueue(second) }.value
        let secondPresented = await waitFor { view.currentFrame?.time == second.time }
        #expect(secondPresented && view.presentedFrameCount > count)
        let settled = view.presentedFrameCount
        // Exercise several display intervals after the last actual presentation.
        let idleDeadline = ContinuousClock.now + .milliseconds(80)
        while ContinuousClock.now < idleDeadline {
            pumpWindowEvents()
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(view.presentedFrameCount == settled)
    }

    @MainActor private func pumpWindowEvents() {
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.001))
    }

    @MainActor private func waitFor(_ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition() && ContinuousClock.now < deadline {
            pumpWindowEvents()
            try? await Task.sleep(for: .milliseconds(5))
        }
        return condition()
    }

    @Test func hdrAndStyledTitleProof() async throws {
        let size = PixelSize(width: 960, height: 540)
        let compositor = try Compositor()
        let request = MediaFrameRequest(assetID: UUID(), time: .zero)
        let yuv = try RenderFixtures.yuv(size: size, tenBit: true, fullRange: false,
                                         y: 115, cb: 485, cr: 540, horizontalRamp: 815)
        let source = VideoFrame(pixelBuffer: yuv, time: .zero,
                                color: .init(primaries: .rec2020, transfer: .pq, matrix: .rec2020))
        let media = CompositionLayer(clipID: UUID(), source: .media(request), sourceSize: size)
        let frame = try await compositor.render(.init(time: .zero, size: size, items: [.layer(media)]),
                                                sources: .init([request: source]))
        let dark = try RenderFixtures.channels(frame, x: 15, y: 30)
        let mid = try RenderFixtures.channels(frame, x: 460, y: 30)
        let light = try RenderFixtures.channels(frame, x: 940, y: 30)
        #expect(light[0] > mid[0] && mid[0] > dark[0])
        #expect(light[0] >= 252 && dark[0] < 45)

        var card = TitleLayer(kind: .rectangle(cornerRadius: 0.026))
        card.position = CurvePoint(x: 0.255, y: 0.76)
        card.size = CurvePoint(x: 0.37, y: 0.25)
        card.fill = RGBAColor(red: 0.035, green: 0.065, blue: 0.08, alpha: 0.93)
        card.strokeColor = RGBAColor(red: 0.35, green: 0.66, blue: 0.66, alpha: 0.6)
        card.strokeWidth = 0.002
        card.shadowColor = .init(red: 0, green: 0, blue: 0, alpha: 0.55)
        card.shadowBlur = 0.014
        var title = TitleLayer.text("FIELD NOTES")
        title.position = .init(x: 0.252, y: 0.741)
        title.fontSize = 0.061
        title.isBold = true
        title.tracking = 105
        var subtitle = TitleLayer.text("PQ • REC. 2020")
        subtitle.position = .init(x: 0.252, y: 0.800)
        subtitle.fontSize = 0.035
        subtitle.tracking = 110
        subtitle.fill = .init(red: 0.46, green: 0.84, blue: 0.80)
        var badge = TitleLayer(kind: .ellipse)
        badge.size = .init(x: 0.016, y: 0.0284)
        badge.position = .init(x: 0.91, y: 0.10)
        badge.fill = .init(red: 0.14, green: 0.58, blue: 0.50)
        let document = TitleDocument(layers: [card, title, subtitle, badge])
        let overlay = CompositionLayer(clipID: UUID(), source: .title(document), sourceSize: size)
        let titled = try await compositor.render(.init(time: .zero, size: size, items: [.layer(media), .layer(overlay)]),
                                                 sources: .init([request: source]))
        let badgePixel = try RenderFixtures.channels(titled, x: 874, y: 54)
        #expect(badgePixel[1] > badgePixel[0] + 90)
        if let picture = PixelBuffers.cgImage(from: titled.pixelBuffer),
           let space = CGColorSpace(name: CGColorSpace.itur_709) {
            writeIfRequested(picture.copy(colorSpace: space) ?? picture, name: "hdr-title")
        }
    }

    private func writeIfRequested(_ image: CGImage, name: String) {
        guard let directory = ProcessInfo.processInfo.environment["KINEMA_RENDER_SNAPSHOTS"] else { return }
        let url = URL(fileURLWithPath: directory).appendingPathComponent(name + ".png")
        guard let output = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            Issue.record("Couldn't open \(url.path).")
            return
        }
        CGImageDestinationAddImage(output, image, nil)
        #expect(CGImageDestinationFinalize(output))
    }
}
