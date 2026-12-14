// swift-tools-version: 6.2
import PackageDescription

// Kinema — an Apple silicon–native video editor.
// Module graph (arrows = "depends on"):
//   KinemaApp → KinemaUI → KinemaEngine → { KinemaRender, KinemaAudio, KinemaMedia } → KinemaCore
// KinemaRender, KinemaAudio and KinemaMedia are siblings: none of them imports another.
// PrismColor is the suite's first-party video color engine.
let prismCore = Target.Dependency.product(name: "PrismColorCore", package: "PrismColor")
let prismMetal = Target.Dependency.product(name: "PrismColorMetal", package: "PrismColor")
let prismVideo = Target.Dependency.product(name: "PrismColorVideo", package: "PrismColor")

let all: [Target.Dependency] = ["KinemaCore", "KinemaMedia", "KinemaRender", "KinemaAudio", "KinemaEngine"]

let package = Package(
    name: "Kinema",
    platforms: [.macOS(.v26)],
    products: [
        .executable(name: "Kinema", targets: ["KinemaApp"]),
    ],
    dependencies: [
        .package(url: "https://github.com/Braylindorf/PrismColor", exact: "1.0.0"),
    ],
    targets: [
        .target(name: "KinemaCore", dependencies: [prismCore]),
        .target(name: "KinemaMedia", dependencies: ["KinemaCore", prismCore, prismVideo]),
        // Metal shader sources live in Swift string literals and are compiled at launch,
        // so the app needs no resource bundle.
        .target(name: "KinemaRender", dependencies: ["KinemaCore", prismCore, prismMetal, prismVideo]),
        .target(name: "KinemaAudio", dependencies: ["KinemaCore"]),
        .target(name: "KinemaEngine", dependencies: ["KinemaCore", "KinemaMedia", "KinemaRender", "KinemaAudio"]),
        .target(
            name: "KinemaUI",
            dependencies: all,
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        .executableTarget(
            name: "KinemaApp",
            dependencies: ["KinemaUI"],
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        // Synthetic movies, stills and tones for tests (written with AVFoundation directly, so it
        // depends on no workstream's code). Never linked into the app.
        .target(name: "KinemaTestSupport", dependencies: ["KinemaCore"]),

        .testTarget(name: "KinemaCoreTests", dependencies: ["KinemaCore"]),
        .testTarget(name: "KinemaMediaTests", dependencies: ["KinemaCore", "KinemaMedia", "KinemaTestSupport"]),
        .testTarget(name: "KinemaRenderTests", dependencies: ["KinemaCore", "KinemaRender", "KinemaTestSupport", prismCore, prismVideo]),
        .testTarget(name: "KinemaAudioTests", dependencies: ["KinemaCore", "KinemaAudio", "KinemaTestSupport"]),
        .testTarget(name: "KinemaEngineTests", dependencies: all + ["KinemaTestSupport"]),
        .testTarget(name: "KinemaUITests", dependencies: all + ["KinemaUI", "KinemaTestSupport"]),
        // End-to-end: import, edit, play, export through the public API of every module.
        .testTarget(name: "KinemaIntegrationTests", dependencies: all + ["KinemaUI", "KinemaTestSupport"]),
    ]
)
