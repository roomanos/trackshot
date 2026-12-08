// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "TrackShot",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "TrackShot",
            path: "Sources/TrackShot",
            // MUST stay: SwiftUI's VideoPlayer lives in the _AVKit_SwiftUI
            // overlay, but the view it builds subclasses the Objective-C class
            // AVPlayerView from AVKit.framework. SwiftPM autolinks only the
            // overlay, so without this the class is absent at runtime and the
            // Swift runtime aborts the whole app the moment a VideoPlayer is
            // realized ("failed to demangle superclass of VideoPlayerView") —
            // with no crash report. AVKitLinkTests guards it, and
            // scripts/build_app.sh refuses to package a binary missing it.
            linkerSettings: [.linkedFramework("AVKit")]
        ),
        .testTarget(
            name: "TrackShotTests",
            dependencies: ["TrackShot"],
            path: "Tests/TrackShotTests"
            // Deliberately NO linkerSettings here: the test bundle inherits the
            // app target's frameworks, so linking AVKit again would let
            // AVKitLinkTests pass even after the app target lost the link —
            // masking exactly the regression it exists to catch.
        )
    ]
)
