import XCTest
import AppKit
@testable import TrackShot

/// Where the recording HUD's timer + Stop pill goes.
///
/// The capture filter keeps TrackShot's windows out of the video, but a window
/// or area take should never *depend* on that: whenever the screen has room the
/// pill sits outside the recorded region and its red ring. The bug that pinned
/// this down was an area covering everything but the menu bar and the Dock —
/// with no room above or below inside the visible frame, the pill dropped into
/// the bottom of the area, and the take it was recorded into showed it.
final class RecordingHUDPlacementTests: XCTestCase {

    // A 16" MacBook Pro: 1728 × 1117 pt, menu bar on top, Dock at the bottom.
    private let screen = CGRect(x: 0, y: 0, width: 1728, height: 1117)
    private let visible = CGRect(x: 0, y: 75, width: 1728, height: 1010)
    private let pill = CGSize(width: 236, height: 64)

    private func place(_ region: CGRect, wholeScreen: Bool = false) -> CGRect {
        CGRect(origin: RecordingHUD.controlOrigin(for: region, wholeScreen: wholeScreen,
                                                  controlSize: pill,
                                                  screenFrame: screen, visibleFrame: visible),
               size: pill)
    }

    /// The red ring is drawn 3 pt outside a window/area region.
    private func assertClearOfRegion(_ control: CGRect, _ region: CGRect,
                                     file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(control.intersects(region.insetBy(dx: -3, dy: -3)),
                       "pill \(control) overlaps the recorded region \(region)", file: file, line: line)
        XCTAssertTrue(screen.contains(control),
                      "pill \(control) is not fully on screen", file: file, line: line)
    }

    /// The exact area from the bug report (read back from the user's defaults):
    /// everything between the Dock and the menu bar. The Dock strip still has
    /// room for the pill, and that beats covering the take.
    func testAreaFillingTheVisibleScreenKeepsThePillOutOfTheArea() {
        let region = CGRect(x: 0.15625, y: 75.2265625, width: 1727.84375, height: 1011.3046875)
        assertClearOfRegion(place(region), region)
    }

    func testPillSitsCentredJustBelowAnAreaWithRoom() {
        let region = CGRect(x: 400, y: 400, width: 800, height: 500)
        let c = place(region)
        assertClearOfRegion(c, region)
        XCTAssertEqual(c.midX, region.midX, accuracy: 0.5)
        XCTAssertEqual(c.maxY, region.minY - 14, accuracy: 0.5)
    }

    func testPillGoesAboveAnAreaHuggingTheBottomOfTheVisibleFrame() {
        let region = CGRect(x: 400, y: 80, width: 800, height: 500)
        let c = place(region)
        assertClearOfRegion(c, region)
        XCTAssertEqual(c.minY, region.maxY + 14, accuracy: 0.5)
    }

    /// A tall, narrow area (a phone-shaped take) spans the whole height: no
    /// strip above or below is free, but the side of the screen is.
    func testFullHeightNarrowAreaPutsThePillBesideIt() {
        let region = CGRect(x: 100, y: 0, width: 400, height: 1117)
        assertClearOfRegion(place(region), region)
    }

    /// An area over the Dock, reaching up to just under the menu bar: the gap
    /// on top is taller than the pill yet mostly menu bar, and the pill would
    /// hang in it — on a notched MacBook, with the timer behind the notch. It
    /// must stay below the menu bar instead.
    func testPillNeverHangsIntoTheMenuBar() {
        let region = CGRect(x: 0, y: 0, width: 1728, height: 1044)
        let c = place(region)
        XCTAssertLessThanOrEqual(c.maxY, visible.maxY, "pill \(c) reaches into the menu bar")
        XCTAssertTrue(screen.contains(c))
    }

    func testFullScreenTakeKeepsThePillBottomCentre() {
        let c = place(screen, wholeScreen: true)
        XCTAssertEqual(c.midX, screen.midX, accuracy: 0.5)
        XCTAssertEqual(c.minY, screen.minY + 40, accuracy: 0.5)
    }

    /// An area the size of the whole screen leaves nowhere outside it; the pill
    /// still has to be reachable, so it stays on the visible part of the screen
    /// (and the capture filter keeps it out of the video).
    func testAreaCoveringTheWholeScreenFallsBackToTheVisibleBottom() {
        let c = place(screen)
        XCTAssertTrue(visible.contains(c), "pill \(c) is outside the visible frame \(visible)")
    }

    func testPillIsNeverPushedOffTheSideOfTheScreen() {
        let region = CGRect(x: 1640, y: 500, width: 88, height: 88)
        let c = place(region)
        assertClearOfRegion(c, region)
        XCTAssertLessThanOrEqual(c.maxX, visible.maxX - 8 + 0.5)
    }
}
