// OWNER: Timeline workstream. Fixtures for the timeline tests: headless sessions (no sound device), a
// panel hosted in a window that is never shown, synthetic mouse and key events, and sequences of any size.
import AppKit
import Foundation
import KinemaCore
import KinemaEngine
import KinemaTestSupport
@testable import KinemaUI

@MainActor
enum TL {
    static let rate = FrameRate.fps30

    static func frames(_ n: Int, _ rate: FrameRate = TL.rate) -> MediaTime { rate.time(ofFrame: n) }

    /// A session with no sound device.
    static func session(_ project: Project = Project()) throws -> EditorSession {
        EditorSession(project: project, services: try EngineServices(), usesAudioDevice: false)
    }

    /// An asset that isn't a real file but whose URL exists (so it doesn't draw as offline).
    static func fakeAsset(name: String, seconds: Double = 60, video: Bool = true, audio: Bool = true) -> MediaAsset {
        let info = MediaInfo(duration: MediaTime(seconds: seconds),
                             video: video ? VideoStreamInfo(encodedSize: PixelSize(width: 1920, height: 1080), displaySize: PixelSize(width: 1920, height: 1080), frameRate: .fps30) : nil,
                             audio: audio ? AudioStreamInfo(sampleRate: 48_000, channelCount: 2) : nil)
        return MediaAsset(name: name, url: FileManager.default.temporaryDirectory, kind: video ? .video : .audio, info: info)
    }

    /// A project with one timeline: `perTrack` clips on each of `video` video and `audio` audio tracks,
    /// each `length` frames with `gap` frames between, video and audio linked pairwise on matching indices.
    static func project(video: Int = 3, audio: Int = 3, perTrack: Int = 4, length: Int = 30, gap: Int = 0,
                        assets: [MediaAsset]? = nil) -> Project {
        var project = Project()
        let pool = assets ?? [fakeAsset(name: "Interview A"), fakeAsset(name: "B-roll street"), fakeAsset(name: "Drone")]
        project.assets = pool
        var timeline = Timeline(name: "Sequence 1", settings: TimelineSettings(frameRate: rate), videoTrackCount: video, audioTrackCount: audio)
        for trackIndex in 0..<max(video, audio) {
            for index in 0..<perTrack {
                let asset = pool[(index + trackIndex) % pool.count]
                let start = frames(index * (length + gap))
                let link = UUID()
                var base = Clip(name: "\(asset.name) \(index + 1)", content: .media(assetID: asset.id), start: start,
                                duration: frames(length), sourceStart: frames(10), sourceLimit: asset.sourceLimit)
                base.linkID = trackIndex < video && trackIndex < audio ? link : nil
                if trackIndex < video {
                    var clip = base
                    clip.id = UUID()
                    timeline.videoTracks[trackIndex].clips.append(clip)
                }
                if trackIndex < audio {
                    var clip = base
                    clip.id = UUID()
                    timeline.audioTracks[trackIndex].clips.append(clip)
                }
            }
        }
        project.timelines = [timeline]
        return project
    }

    /// A panel of `size` in a window that is never put on screen, drawing its clip area off screen.
    static func panel(_ session: EditorSession, size: CGSize = CGSize(width: 1200, height: 420),
                      appearance: NSAppearance.Name = .darkAqua) -> (TimelinePanelView, NSWindow) {
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: appearance)
        let panel = TimelinePanelView(session: session)
        panel.clipView.rendersOffscreen = true
        panel.clipboard = KinemaClipboard()
        panel.frame = NSRect(origin: .zero, size: size)
        window.contentView = panel
        panel.layoutSubtreeIfNeeded()
        panel.projectDidChange(session.project)
        return (panel, window)
    }

    /// Sets a known zoom and scroll: `pps` points per second from time zero.
    static func setView(_ panel: TimelinePanelView, pps: Double, start: MediaTime = .zero) {
        panel.pointsPerSecond = pps
        panel.startTime = start
        panel.viewStateDidChange()
    }

    // MARK: Events (points are clip-area coordinates)

    static func mouse(_ type: NSEvent.EventType, _ panel: TimelinePanelView, _ point: CGPoint, _ modifiers: NSEvent.ModifierFlags = [],
                      clicks: Int = 1, in view: NSView? = nil) -> NSEvent {
        let target = view ?? panel.inputView
        let location = target.convert(point, to: nil)
        return NSEvent.mouseEvent(with: type, location: location, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime,
                                  windowNumber: panel.window?.windowNumber ?? 0, context: nil, eventNumber: 0, clickCount: clicks, pressure: 1)!
    }

    static func click(_ panel: TimelinePanelView, _ point: CGPoint, _ modifiers: NSEvent.ModifierFlags = [], clicks: Int = 1) {
        panel.inputView.mouseDown(with: mouse(.leftMouseDown, panel, point, modifiers, clicks: clicks))
        panel.inputView.mouseUp(with: mouse(.leftMouseUp, panel, point, modifiers, clicks: clicks))
    }

    /// Presses at `from`, moves in `steps` to `to`, releases (unless `release` is false).
    static func drag(_ panel: TimelinePanelView, from: CGPoint, to: CGPoint, _ modifiers: NSEvent.ModifierFlags = [], steps: Int = 6, release: Bool = true) {
        let view = panel.inputView
        view.mouseDown(with: mouse(.leftMouseDown, panel, from, modifiers))
        for step in 1...steps {
            let t = CGFloat(step) / CGFloat(steps)
            let p = CGPoint(x: from.x + (to.x - from.x) * t, y: from.y + (to.y - from.y) * t)
            view.mouseDragged(with: mouse(.leftMouseDragged, panel, p, modifiers))
        }
        if release { view.mouseUp(with: mouse(.leftMouseUp, panel, to, modifiers)) }
    }

    static func key(_ panel: TimelinePanelView, _ characters: String, _ modifiers: NSEvent.ModifierFlags = [], keyCode: UInt16 = 0) {
        let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime,
                                     windowNumber: panel.window?.windowNumber ?? 0, context: nil, characters: characters,
                                     charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode)!
        panel.inputView.keyDown(with: event)
    }

    static func escape(_ panel: TimelinePanelView) { key(panel, "\u{1B}", keyCode: 53) }

    // MARK: Geometry helpers

    /// The middle of a clip's body (below the name strip) in clip-area coordinates.
    static func centre(of clipID: UUID, _ panel: TimelinePanelView) -> CGPoint {
        let timeline = panel.timeline!
        let found = timeline.locate(clipID)!
        let clip = timeline.clip(clipID)!
        let rect = panel.layoutModel.clipRect(start: clip.start, end: clip.end, on: found.address)
        return CGPoint(x: rect.midX, y: rect.minY + rect.height * 0.75)
    }

    static func edge(_ edge: TrimEdge, of clipID: UUID, _ panel: TimelinePanelView, inset: CGFloat = 2) -> CGPoint {
        let timeline = panel.timeline!
        let found = timeline.locate(clipID)!
        let clip = timeline.clip(clipID)!
        let rect = panel.layoutModel.clipRect(start: clip.start, end: clip.end, on: found.address)
        return CGPoint(x: edge == .head ? rect.minX + inset : rect.maxX - inset, y: rect.minY + rect.height * 0.3)
    }

    static func x(_ time: MediaTime, _ panel: TimelinePanelView) -> CGFloat { panel.layoutModel.x(for: time) }

    /// Pixel (BGRA premultiplied → RGB 0…255) of an image at a point in points.
    static func pixel(_ image: CGImage, _ point: CGPoint, scale: CGFloat) -> (r: Int, g: Int, b: Int) {
        let x = Int(point.x * scale)
        let y = Int(point.y * scale)
        var data = [UInt8](repeating: 0, count: 4)
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let context = CGContext(data: &data, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: space,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.draw(image, in: CGRect(x: -x, y: -(image.height - 1 - y), width: image.width, height: image.height))
        return (Int(data[0]), Int(data[1]), Int(data[2]))
    }

    static func rgb(_ color: NSColor, _ appearance: NSAppearance.Name) -> (r: Int, g: Int, b: Int) {
        var result = (r: 0, g: 0, b: 0)
        NSAppearance(named: appearance)!.performAsCurrentDrawingAppearance {
            let c = color.usingColorSpace(.sRGB)!
            result = (Int((c.redComponent * 255).rounded()), Int((c.greenComponent * 255).rounded()), Int((c.blueComponent * 255).rounded()))
        }
        return result
    }

    static func close(_ a: (r: Int, g: Int, b: Int), _ b: (r: Int, g: Int, b: Int), tolerance: Int = 6) -> Bool {
        abs(a.r - b.r) <= tolerance && abs(a.g - b.g) <= tolerance && abs(a.b - b.b) <= tolerance
    }

    /// Writes a PNG when `KINEMA_TIMELINE_SNAPSHOTS` names a directory (for looking at the panel).
    static func saveIfAsked(_ image: CGImage, name: String) {
        guard let directory = ProcessInfo.processInfo.environment["KINEMA_TIMELINE_SNAPSHOTS"] else { return }
        let url = URL(fileURLWithPath: directory).appendingPathComponent(name + ".png")
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(destination, image, nil)
        CGImageDestinationFinalize(destination)
    }
}
