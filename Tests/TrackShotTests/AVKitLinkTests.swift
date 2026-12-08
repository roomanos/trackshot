import XCTest
import SwiftUI
import AVKit
import AppKit
@testable import TrackShot

/// SwiftUI's `VideoPlayer` comes from the `_AVKit_SwiftUI` overlay, but the view
/// it builds subclasses the Objective-C class `AVPlayerView`, which lives in
/// AVKit.framework. SwiftPM autolinks only the overlay, so without an explicit
/// `.linkedFramework("AVKit")` in Package.swift the class is missing at runtime
/// and the Swift runtime **aborts the whole process** the first time a
/// VideoPlayer is realized:
///
///     failed to demangle superclass of VideoPlayerView
///     from mangled name 'So12AVPlayerViewC': unknown error
///
/// That is what killed the app when the library's Play button opened the
/// preview sheet — and it left no crash report, so nothing but a test like this
/// catches a regression.
final class AVKitLinkTests: XCTestCase {

    /// The Objective-C superclass must exist in the process.
    func testAVPlayerViewClassIsLinked() {
        XCTAssertNotNil(NSClassFromString("AVPlayerView"),
                        "AVKit.framework is not linked — SwiftUI's VideoPlayer will abort the app. "
                        + "Restore linkerSettings: [.linkedFramework(\"AVKit\")] in Package.swift.")
    }

    /// Realizing the SwiftUI view is the operation that actually aborted: host a
    /// real VideoPlayer so the metadata is demanded, not just referenced.
    @MainActor
    func testVideoPlayerViewRealizesWithoutAborting() {
        let host = NSHostingView(rootView:
            VideoPlayer(player: AVPlayer())
                .frame(width: 320, height: 180))
        host.frame = NSRect(x: 0, y: 0, width: 320, height: 180)
        host.layoutSubtreeIfNeeded()
        XCTAssertFalse(host.subviews.isEmpty,
                       "VideoPlayer produced no backing view — AVKit may not be linked")
    }
}
