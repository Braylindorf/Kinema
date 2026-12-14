import CoreVideo
import Foundation
import KinemaCore
import KinemaEngine
import KinemaRender
import KinemaTestSupport
import Testing

extension IntegratedPicture {
    @Test func effectsAndTransitionsOnDecodedYUV() async throws {
        let directory = try TestMedia.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let services = try EngineServices()
        let urlA = try await ReferenceMedia.shortClip(in: directory, name: "detail-a")
        let urlB = try await ReferenceMedia.shortClip(in: directory, name: "detail-b", seed: 3)
        let a = try await services.media.importAsset(at: urlA)
        let b = try await services.media.importAsset(at: urlB)
        let time = rate.time(ofFrame: 11)
        let pictures = try await (services.media.frame(for: a, at: time, access: .exact),
                                  services.media.frame(for: b, at: time, access: .exact))
        try #require(pictures.0.pixelFormat == PixelFormats.yuv8 && pictures.1.pixelFormat == PixelFormats.yuv8)
        let qa = MediaFrameRequest(assetID: a.id, time: time)
        let qb = MediaFrameRequest(assetID: b.id, time: time)
        let sources = SourceFrames([qa: pictures.0, qb: pictures.1])
        let size = pictures.0.size
        let bottom = CompositionLayer(clipID: UUID(), source: .media(qb), sourceSize: size)
        var top = CompositionLayer(clipID: UUID(), source: .media(qa), sourceSize: size)
        func render(_ items: [CompositionItem]) async throws -> VideoFrame {
            try await services.compositor.render(.init(time: time, size: size, items: items), sources: sources)
        }
        let original = try await render([.layer(top)])
        let second = try await render([.layer(bottom)])
        let originalSamples = try probes(original)
        let secondSamples = try probes(second)
        #expect(originalSamples != secondSamples)
        let lut = directory.appending(path: "color.cube")
        try "LUT_1D_SIZE 2\n0.03 0.06 0.08\n0.62 0.88 0.93\n".write(to: lut, atomically: true, encoding: .utf8)
        var configured = Self.effectControls
        configured["color.lut"] = ["file": .text(lut.path)]
        // Use the actual decoded chroma as the key. The center of the key must reveal the other clip.
        let keyX = size.width / 3
        let keyY = size.height / 2
        let color = try #require(PixelBuffers.pixel(in: original.pixelBuffer, x: keyX, y: keyY))
        configured["key.chroma"] = ["keyColor": .color(.init(red: Double(color.r) / 255, green: Double(color.g) / 255,
                                                       blue: Double(color.b) / 255)), "tolerance": .number(0.15)]
        for effect in StandardEffects.all + ColorEffects.all {
            let id = effect.descriptor.id
            top.effects = [.init(instanceID: UUID(), typeID: id, params: configured[id] ?? [:])]
            let edited = try await render([.layer(bottom), .layer(top)])
            let changed = try probes(edited)
            #expect(changed != originalSamples, "Effect \(id) left all decoded-picture probes unchanged.")
            if id == "key.chroma" {
                let keyed = try #require(PixelBuffers.pixel(in: edited.pixelBuffer, x: keyX, y: keyY))
                let below = try #require(PixelBuffers.pixel(in: second.pixelBuffer, x: keyX, y: keyY))
                #expect(abs(Int(keyed.r) - Int(below.r)) <= 1 && abs(Int(keyed.g) - Int(below.g)) <= 1
                        && abs(Int(keyed.b) - Int(below.b)) <= 1)
                save(edited, "decoded-chroma-key")
            }
        }

        top.effects = []
        for transition in VideoTransitions.descriptors {
            let id = transition.id
            for (progress, expected) in [(0.0, originalSamples), (0.5, []), (1.0, secondSamples)] {
                let blend = CompositionTransition(transitionID: UUID(), typeID: id, progress: progress, from: top, to: bottom)
                let frame = try await render([.transition(blend)])
                let pixels = try probes(frame)
                if progress == 0.5 {
                    #expect(pixels != originalSamples && pixels != secondSamples, "\(id) midpoint")
                    save(frame, "decoded-\(id)")
                } else {
                    #expect(zip(pixels, expected).allSatisfy { abs($0 - $1) <= 1 }, "\(id) endpoint \(progress)")
                }
            }
        }
    }

    @Test func nestedSequenceAdjustmentReverseSpeedAndHold() async throws {
        let directory = try TestMedia.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let services = try EngineServices()
        let url = try TestMedia.makeMovie(in: directory, frameCount: 48)
        let asset = try await services.media.importAsset(at: url)
        var project = Project()
        project.assets = [asset]
        var inner = Timeline(matching: asset, name: "Inner")
        var media = Clip(asset: asset, start: .zero)
        media.duration = rate.time(ofFrame: 16)
        media.speed = 2
        inner.place([PlacedClip(media, on: .video(0))], mode: .overwrite)
        var outer = Timeline(matching: asset, name: "Outer")
        var grade = try #require(VideoEffects.descriptor(for: "color.lumetri")).makeInstance()
        grade.params["saturation"] = .number(0)
        let adjustment = Clip(name: "Grade", content: .adjustment, start: .zero, duration: inner.duration)
        let nested = Clip(name: "Nested", content: .nested(timelineID: inner.id), start: .zero, duration: inner.duration)
        var overlay = Clip(name: "Red overlay", content: .solid(.init(red: 0.85, green: 0.04, blue: 0.08)),
                           start: .zero, duration: inner.duration)
        overlay.transform.position = .point(0.75, 0.65)
        overlay.transform.scale = .point(0.30, 0.30)
        outer.place([PlacedClip(nested, on: .video(0)), PlacedClip(overlay, on: .video(1)),
                     PlacedClip(adjustment, on: .video(2))], mode: .overwrite)
        outer.updateClip(adjustment.id) { $0.effects = [grade] }
        let engine = PlaybackEngine(services: services, usesAudioDevice: false)
        project.timelines = [inner, outer]
        engine.setTimeline(outer, project: project)
        let time = rate.time(ofFrame: 3)
        let forward = try await engine.renderFrame(at: time)
        #expect(TestMedia.frameIndex(in: forward.pixelBuffer) == 6)
        let grey = try #require(PixelBuffers.pixel(in: forward.pixelBuffer, x: 30, y: 100))
        #expect(abs(Int(grey.r) - Int(grey.g)) <= 1 && abs(Int(grey.g) - Int(grey.b)) <= 1)
        let gradedOverlay = try #require(PixelBuffers.pixel(in: forward.pixelBuffer, x: 240, y: 117))
        #expect([gradedOverlay.r, gradedOverlay.g, gradedOverlay.b].allSatisfy { (53...57).contains($0) })
        save(forward, "decoded-nested-adjustment")

        inner.updateClip(media.id) {
            $0.isReversed = true
            $0.sourceStart = rate.time(ofFrame: 32)
        }
        project.timelines[0] = inner
        engine.setTimeline(outer, project: project)
        let reverse = try await engine.renderFrame(at: time)
        // A reversed clip begins at the right edge of source frame 31. At 2×, frame 3 shows 25.
        #expect(TestMedia.frameIndex(in: reverse.pixelBuffer) == 25)
        inner.updateClip(media.id) { $0.frameHold = rate.time(ofFrame: 13) }
        project.timelines[0] = inner
        engine.setTimeline(outer, project: project)
        for index in [1, 10] {
            let frame = try await engine.renderFrame(at: rate.time(ofFrame: index))
            #expect(TestMedia.frameIndex(in: frame.pixelBuffer) == 13)
        }
    }

    @Test func rotatedHDRFootageIsAnUprightSDRPicture() async throws {
        let directory = try TestMedia.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let services = try EngineServices()
        let url = try await ReferenceMedia.shortClip(in: directory, name: "phone-hdr", rotatedHDR: true)
        let asset = try await services.media.importAsset(at: url)
        let time = rate.time(ofFrame: 15)
        let frame = try await services.media.frame(for: asset, at: time, access: .exact)
        try #require(frame.pixelFormat == PixelFormats.yuv10 && frame.color.transfer == .pq && frame.rotationDegrees == 90)
        let timeline = Timeline(previewing: asset)
        var project = Project()
        project.assets = [asset]
        project.timelines = [timeline]
        let engine = PlaybackEngine(services: services, usesAudioDevice: false)
        engine.setTimeline(timeline, project: project)
        let upright = try await engine.renderFrame(at: time)
        #expect(upright.size == PixelSize(width: 180, height: 320))
        #expect(upright.color == .rec709 && upright.rotationDegrees == 0)
        let probes = try probes(upright)
        #expect(Set(probes).count > 40)
        #expect(probes.filter { $0 == 255 }.count < probes.count / 3)
        save(upright, "decoded-rotated-hdr")
    }

    private func probes(_ frame: VideoFrame) throws -> [Int] {
        try stride(from: 4, to: frame.size.height, by: 7).flatMap { y in
            try stride(from: 4, to: frame.size.width, by: 9).flatMap { x in
                let sample = try #require(PixelBuffers.pixel(in: frame.pixelBuffer, x: x, y: y))
                return [Int(sample.r), Int(sample.g), Int(sample.b)]
            }
        }
    }

    private static let effectControls: [String: [String: ParamValue]] = [
        "distort.crop": ["left": .number(25), "feather": .number(8)],
        "distort.cornerpin": ["topRight": .point(0.7, 0.12)],
        "distort.offset": ["center": .point(0.8, 0.4)],
        "distort.transform": ["angle": .number(27), "skew": .number(12)],
        "generate.safemargins": ["color": .color(.white)],
        "matte.track": ["channel": .choice(1), "invert": .bool(true)],
        "color.lumetri": ["temperature": .number(0.35), "exposure": .number(0.35)],
        "color.brightness-contrast": ["contrast": .number(0.6)],
        "color.exposure": ["exposure": .number(1)],
        "color.levels": ["redGamma": .number(1.4)],
        "color.curves": ["master": .curve([.init(x: 0, y: 0), .init(x: 0.5, y: 0.75), .init(x: 1, y: 1)])],
        "color.hsl": ["hue": .number(35)],
        "color.balance": ["shadows": .color(.init(red: 0.4, green: 0.5, blue: 0.6))],
        "color.vibrance": ["vibrance": .number(1)],
        "color.white-balance": ["temperature": .number(0.7)],
        "color.tint": ["black": .color(.init(red: 0, green: 0.1, blue: 0.15)), "amount": .number(0.8)],
        "color.black-white": ["amount": .number(1)],
        "color.channel-mixer": ["greenBlue": .number(0.4)],
        "color.gamma": ["gamma": .number(1.5)],
        "color.three-way": ["liftLevel": .number(0.1)],
        "color.change-to-color": ["amount": .number(1), "tolerance": .number(0.9)],
        "color.look": ["look": .choice(1)],
        "color.broadcast-safe": ["amount": .number(1), "white": .number(0.55)],
        "color.false-color": ["amount": .number(1)],
        "color.zebra": ["amount": .number(1), "threshold": .number(0.5)],
        "key.luma": ["amount": .number(1)],
    ]
}
