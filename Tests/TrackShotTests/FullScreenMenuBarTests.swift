import XCTest
import AppKit
@testable import TrackShot

/// "Hide menu bar" for full-screen takes: the recording starts just below the
/// menu bar and is cropped exactly like an area take (`CaptureTarget.sourceRect`),
/// so the menu bar's icons, clock and the notch strip stay out of the video.
final class FullScreenMenuBarTests: XCTestCase {

    /// The 16" MacBook Pro this was built on (measured on macOS 26): a notch
    /// with a 32 pt safe area, and a visible frame that reserves 33 pt on top.
    private let macBook = CGRect(x: 0, y: 0, width: 1728, height: 1117)

    func testMenuBarStripIsCutFromTheTop() {
        let r = CaptureTarget.regionBelowMenuBar(
            screenFrame: macBook,
            visibleFrame: CGRect(x: 0, y: 78, width: 1728, height: 1006),
            safeAreaTop: 32, scale: 2)
        XCTAssertEqual(r, CGRect(x: 0, y: 0, width: 1728, height: 1084))
    }

    /// The Dock shrinks the visible frame too — at the bottom or on a side —
    /// and must never be cut: only the top edge counts.
    func testDockIsNeverCut() {
        let dockLeft = CaptureTarget.regionBelowMenuBar(
            screenFrame: macBook,
            visibleFrame: CGRect(x: 80, y: 0, width: 1648, height: 1084),
            safeAreaTop: 32, scale: 2)
        XCTAssertEqual(dockLeft, CGRect(x: 0, y: 0, width: 1728, height: 1084))
    }

    func testNotchStripIsCutEvenWhenTheVisibleFrameReservesNothing() {
        let r = CaptureTarget.regionBelowMenuBar(screenFrame: macBook, visibleFrame: macBook,
                                                 safeAreaTop: 32, scale: 2)
        XCTAssertEqual(r, CGRect(x: 0, y: 0, width: 1728, height: 1085))
    }

    /// Nothing reserved on top (an auto-hiding menu bar on a screen without a
    /// notch): windows reach the top edge, so the screen is recorded whole.
    func testScreenWithNothingReservedOnTopIsRecordedWhole() {
        let r = CaptureTarget.regionBelowMenuBar(screenFrame: macBook, visibleFrame: macBook,
                                                 safeAreaTop: 0, scale: 2)
        XCTAssertEqual(r, macBook)
    }

    /// A second display sits at an offset in the global space.
    func testOffsetDisplayKeepsItsOrigin() {
        let screen = CGRect(x: 1728, y: -200, width: 1920, height: 1200)
        let r = CaptureTarget.regionBelowMenuBar(
            screenFrame: screen,
            visibleFrame: CGRect(x: 1728, y: -200, width: 1920, height: 1175),
            safeAreaTop: 0, scale: 2)
        XCTAssertEqual(r, CGRect(x: 1728, y: -200, width: 1920, height: 1175))
    }

    /// The user's 3440 × 1440 ultrawide runs at 1×: a 25 pt menu bar leaves an
    /// odd 1415 rows, which the even-sized video could only get by resampling
    /// every frame. The strip takes that row, so the crop is exactly the video.
    func testOddPixelHeightOnA1xScreenGivesTheStripOneMoreRow() {
        let ultrawide = CGRect(x: 0, y: 0, width: 3440, height: 1440)
        let r = CaptureTarget.regionBelowMenuBar(
            screenFrame: ultrawide,
            visibleFrame: CGRect(x: 0, y: 0, width: 3440, height: 1415),
            safeAreaTop: 0, scale: 1)
        XCTAssertEqual(r, CGRect(x: 0, y: 0, width: 3440, height: 1414))
        let px = CaptureTarget.evenPixelSize(r.size, scale: 1)
        XCTAssertEqual(CGFloat(px.height), r.height, "crop and video must be the same height — no resampling")
        XCTAssertEqual(CGFloat(px.width), r.width)
    }

    /// The crop handed to SCK is display-local with a top-left origin, so the
    /// take starts 33 pt down from the top of the display, at an even size.
    func testCropStartsBelowTheMenuBar() {
        let region = CGRect(x: 0, y: 0, width: 1728, height: 1084)
        XCTAssertEqual(CaptureTarget.sourceRect(for: region, onScreen: macBook),
                       CGRect(x: 0, y: 33, width: 1728, height: 1084))
        let px = CaptureTarget.evenPixelSize(region.size, scale: 2)
        XCTAssertEqual(px.width, 3456)
        XCTAssertEqual(px.height, 2168)
    }
}
