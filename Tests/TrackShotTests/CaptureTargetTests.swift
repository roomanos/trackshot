import XCTest
import AppKit
@testable import TrackShot

/// The geometry behind "record this screen / this window / this area".
///
/// Three coordinate systems meet in the record-time picker and they disagree
/// about where y starts: AppKit screen points (bottom-left origin), the window
/// server (top-left origin), and ScreenCaptureKit's crop rectangle (top-left,
/// display-local). Every conversion lives in `CaptureTarget`, and this is what
/// pins them down — a flip here silently records the wrong part of the screen.
final class CaptureTargetTests: XCTestCase {

    // MARK: Window-server bounds → AppKit points

    func testWindowNearTopOfPrimaryScreenMapsToHighY() {
        // A 1200 pt tall primary screen; a window whose top edge is 100 pt from
        // the top of the screen sits at AppKit y = 1200 - (100 + 300) = 800.
        let r = CaptureTarget.appKitRect(
            fromWindowServer: CGRect(x: 40, y: 100, width: 500, height: 300),
            primaryHeight: 1200)
        XCTAssertEqual(r, CGRect(x: 40, y: 800, width: 500, height: 300))
    }

    func testWindowServerConversionRoundTrips() {
        let original = CGRect(x: -300, y: 220, width: 640, height: 480)   // window on a screen to the left
        let appKit = CaptureTarget.appKitRect(fromWindowServer: original, primaryHeight: 1080)
        let back = CaptureTarget.appKitRect(fromWindowServer: appKit, primaryHeight: 1080)
        XCTAssertEqual(back, original)
    }

    // MARK: Area → SCK crop rectangle

    /// The crop rect is display-local with y measured from the **top**, so an
    /// area hugging the top of the screen must come out at y ≈ 0.
    func testAreaAtTopOfScreenCropsAtZero() {
        let screen = CGRect(x: 0, y: 0, width: 1920, height: 1200)
        let area = CGRect(x: 100, y: 1000, width: 400, height: 200)   // AppKit: top strip
        XCTAssertEqual(CaptureTarget.sourceRect(for: area, onScreen: screen),
                       CGRect(x: 100, y: 0, width: 400, height: 200))
    }

    func testAreaAtBottomOfScreenCropsAtBottom() {
        let screen = CGRect(x: 0, y: 0, width: 1920, height: 1200)
        let area = CGRect(x: 0, y: 0, width: 300, height: 300)        // AppKit: bottom-left
        XCTAssertEqual(CaptureTarget.sourceRect(for: area, onScreen: screen),
                       CGRect(x: 0, y: 900, width: 300, height: 300))
    }

    /// A second display sits at an offset in the global space; the crop must be
    /// relative to *that* display, not to the desktop.
    func testAreaOnSecondaryDisplayIsDisplayLocal() {
        let screen = CGRect(x: 1920, y: -200, width: 1920, height: 1080)
        let area = CGRect(x: 2000, y: 700, width: 200, height: 100)
        XCTAssertEqual(CaptureTarget.sourceRect(for: area, onScreen: screen),
                       CGRect(x: 80, y: 80, width: 200, height: 100))
    }

    // MARK: Dragging out an area

    func testDragUpAndLeftStillProducesAPositiveRect() {
        let r = CaptureTarget.normalizedRect(from: CGPoint(x: 500, y: 400),
                                             to: CGPoint(x: 200, y: 100))
        XCTAssertEqual(r, CGRect(x: 200, y: 100, width: 300, height: 300))
    }

    func testAreaIsPushedBackInsideItsScreen() {
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let dragged = CGRect(x: 1300, y: 800, width: 400, height: 400)   // hangs off the corner
        let clamped = CaptureTarget.clampArea(dragged, to: screen)
        XCTAssertTrue(screen.contains(clamped), "clamped \(clamped) escaped \(screen)")
        XCTAssertEqual(clamped.width, 400)
        XCTAssertEqual(clamped.height, 400)
    }

    func testTinyAreaIsGrownToTheMinimum() {
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let clamped = CaptureTarget.clampArea(CGRect(x: 10, y: 10, width: 4, height: 4), to: screen)
        XCTAssertEqual(clamped.width, CaptureTarget.minAreaSide)
        XCTAssertEqual(clamped.height, CaptureTarget.minAreaSide)
    }

    func testAreaOnASecondaryScreenKeepsThatScreensOrigin() {
        let screen = CGRect(x: -1920, y: 300, width: 1920, height: 1080)
        let clamped = CaptureTarget.clampArea(CGRect(x: -3000, y: 0, width: 500, height: 500), to: screen)
        XCTAssertTrue(screen.contains(clamped))
        XCTAssertEqual(clamped.origin, CGPoint(x: -1920, y: 300))
    }

    // MARK: Encoder-safe sizes

    func testCaptureSizeIsAlwaysEven() {
        // 401 × 301 points at 2× would be 802 × 602 — fine; at 1× it is odd and
        // an odd dimension makes the HEVC encoder refuse the stream.
        let one = CaptureTarget.evenPixelSize(CGSize(width: 401, height: 301), scale: 1)
        XCTAssertEqual(one.width % 2, 0)
        XCTAssertEqual(one.height % 2, 0)
        let two = CaptureTarget.evenPixelSize(CGSize(width: 640.5, height: 360.5), scale: 2)
        XCTAssertEqual(two.width % 2, 0)
        XCTAssertEqual(two.height % 2, 0)
        XCTAssertEqual(CaptureTarget.evenPixelSize(CGSize(width: 640, height: 360), scale: 2).width, 1280)
    }

    /// From a real take: a 574 × 665 pt WhatsApp window on a 2× display must be
    /// recorded at 1148 × 1330 px. SCK's *window* filter reports
    /// `pointPixelScale == 1` (with a content rect already in pixels), which is
    /// why the window path sizes itself from the window's own point frame and
    /// the screen's backing scale instead — otherwise events.json carried
    /// `scale: 1` and the editor drew the synthetic cursor at half size.
    func testWindowOnARetinaScreenIsSizedFromItsPointFrame() {
        let size = CaptureTarget.evenPixelSize(CGSize(width: 574, height: 665), scale: 2)
        XCTAssertEqual(size.width, 1148)
        XCTAssertEqual(size.height, 1330)
    }

    func testCaptureSizeNeverCollapsesToZero() {
        let s = CaptureTarget.evenPixelSize(CGSize(width: 0, height: 0), scale: 2)
        XCTAssertGreaterThanOrEqual(s.width, 2)
        XCTAssertGreaterThanOrEqual(s.height, 2)
    }

    // MARK: Picking the window under the pointer

    private func window(_ id: CGWindowID, _ frame: CGRect) -> CapturableWindow {
        CapturableWindow(id: id, pid: 42, appName: "Safari", title: "Apple", frame: frame)
    }

    func testFrontmostOverlappingWindowWins() {
        let front = window(1, CGRect(x: 100, y: 100, width: 400, height: 400))
        let back = window(2, CGRect(x: 0, y: 0, width: 800, height: 800))
        // The list is front-to-back, exactly as the window server reports it.
        XCTAssertEqual(CaptureTarget.topmost([front, back], at: CGPoint(x: 200, y: 200))?.id, 1)
        XCTAssertEqual(CaptureTarget.topmost([front, back], at: CGPoint(x: 50, y: 50))?.id, 2)
    }

    func testNoWindowUnderThePointer() {
        XCTAssertNil(CaptureTarget.topmost([window(1, CGRect(x: 0, y: 0, width: 10, height: 10))],
                                           at: CGPoint(x: 900, y: 900)))
    }

    // MARK: Resize grips

    func testDraggingTheTopGripMovesTheTopEdgeOnly() {
        let rect = CGRect(x: 100, y: 100, width: 200, height: 200)
        let top = AreaHandle.all.first { $0.id == "t" }!
        // dy is in global points (y up): +30 raises the visual top edge.
        let grown = top.resize(rect, dx: 0, dy: 30)
        XCTAssertEqual(grown, CGRect(x: 100, y: 100, width: 200, height: 230))
    }

    func testDraggingTheBottomLeftGripMovesBothEdges() {
        let rect = CGRect(x: 100, y: 100, width: 200, height: 200)
        let bl = AreaHandle.all.first { $0.id == "bl" }!
        XCTAssertEqual(bl.resize(rect, dx: -20, dy: -40),
                       CGRect(x: 80, y: 60, width: 220, height: 240))
    }

    func testDraggingAGripPastTheOppositeEdgeStaysAValidRect() {
        let rect = CGRect(x: 100, y: 100, width: 200, height: 200)
        let right = AreaHandle.all.first { $0.id == "r" }!
        let flipped = right.resize(rect, dx: -500, dy: 0)   // dragged way past the left edge
        XCTAssertGreaterThanOrEqual(flipped.width, 0)
        XCTAssertEqual(flipped.minX, -200)
        XCTAssertEqual(flipped.maxX, 100)
    }

    // MARK: Screen point → video pixel

    /// A full-screen or area take fills its frame exactly, so the mapping is
    /// the plain scale conversion — with the y-flip.
    func testFullFrameMappingIsAPlainScaleConversion() {
        let region = CGRect(x: 0, y: 0, width: 1920, height: 1200)     // AppKit
        let video = CGSize(width: 3840, height: 2400)                  // 2×
        // Top-left of the screen in AppKit is (0, 1200) → video (0, 0).
        let topLeft = CaptureTarget.videoPixel(for: CGPoint(x: 0, y: 1200),
                                               region: region, videoSize: video, clamped: false)
        XCTAssertEqual(topLeft.x, 0, accuracy: 0.01)
        XCTAssertEqual(topLeft.y, 0, accuracy: 0.01)
        let centre = CaptureTarget.videoPixel(for: CGPoint(x: 960, y: 600),
                                              region: region, videoSize: video, clamped: false)
        XCTAssertEqual(centre.x, 1920, accuracy: 0.01)
        XCTAssertEqual(centre.y, 1200, accuracy: 0.01)
    }

    func testAreaOnASecondaryDisplayMapsFromItsOwnOrigin() {
        let region = CGRect(x: -1500, y: 300, width: 400, height: 200)
        let video = CGSize(width: 800, height: 400)
        let p = CaptureTarget.videoPixel(for: CGPoint(x: -1300, y: 400),
                                         region: region, videoSize: video, clamped: false)
        XCTAssertEqual(p.x, 400, accuracy: 0.01)   // 200 pt in → 400 px
        XCTAssertEqual(p.y, 200, accuracy: 0.01)   // 100 pt down from the top
    }

    /// A window resized to a different shape mid-take is letterboxed by SCK
    /// inside the fixed video frame; the cursor has to land inside that box,
    /// not be smeared across the black bars.
    func testResizedWindowMapsThroughTheLetterbox() {
        // Recording started on a 1200×800 pt window at 2× → 2400×1600 video.
        let video = CGSize(width: 2400, height: 1600)
        // The user drags the bottom edge up: the window is now 1200×400.
        let region = CGRect(x: 0, y: 400, width: 1200, height: 400)
        // Fit scale = min(2400/1200, 1600/400) = 2 → 2400×800 box, 400 px bars.
        let top = CaptureTarget.videoPixel(for: CGPoint(x: 0, y: 800),   // window's top-left
                                           region: region, videoSize: video, clamped: false)
        XCTAssertEqual(top.x, 0, accuracy: 0.01)
        XCTAssertEqual(top.y, 400, accuracy: 0.01, "the content starts below the top bar")
        let bottom = CaptureTarget.videoPixel(for: CGPoint(x: 1200, y: 400),
                                              region: region, videoSize: video, clamped: false)
        XCTAssertEqual(bottom.x, 2400, accuracy: 0.01)
        XCTAssertEqual(bottom.y, 1200, accuracy: 0.01)
    }

    func testClampingParksTheCursorOnTheContentEdgeNotInTheBars() {
        let video = CGSize(width: 2400, height: 1600)
        let region = CGRect(x: 0, y: 400, width: 1200, height: 400)   // letterboxed
        let above = CaptureTarget.videoPixel(for: CGPoint(x: 600, y: 5000),
                                             region: region, videoSize: video, clamped: true)
        XCTAssertEqual(above.y, 400, accuracy: 0.01)
        let below = CaptureTarget.videoPixel(for: CGPoint(x: 600, y: -5000),
                                             region: region, videoSize: video, clamped: true)
        XCTAssertEqual(below.y, 1200, accuracy: 0.01)
    }

    func testDegenerateRegionDoesNotProduceNaN() {
        let p = CaptureTarget.videoPixel(for: CGPoint(x: 10, y: 10),
                                         region: .zero, videoSize: CGSize(width: 100, height: 100),
                                         clamped: true)
        XCTAssertEqual(p, .zero)
    }

    // MARK: Pointer hit-testing at the top edge

    /// `NSEvent.mouseLocation.y` reaches exactly `frame.maxY` at the top of a
    /// screen — `CGRect.contains` is half-open there and would miss it.
    func testPointerOnAWindowsTopEdgeStillHitsThatWindow() {
        let w = window(1, CGRect(x: 0, y: 0, width: 400, height: 300))   // maxY = 300
        XCTAssertEqual(CaptureTarget.topmost([w], at: CGPoint(x: 200, y: 300))?.id, 1)
        // The bottom edge stays exclusive, so stacked frames never both match.
        XCTAssertNil(CaptureTarget.topmost([w], at: CGPoint(x: 200, y: 0)))
    }

    // MARK: Remembering the last choice

    func testTargetSummaryDescribesAWindow() {
        let t = CaptureTarget.window(window(9, CGRect(x: 0, y: 0, width: 100, height: 100)))
        XCTAssertEqual(t.summary, "Safari · Apple")
        XCTAssertEqual(t.mode, .window)
        XCTAssertEqual(t.followedWindowID, 9)
    }

    func testOnlyAWindowTargetIsFollowed() {
        XCTAssertNil(CaptureTarget.display(1).followedWindowID)
        XCTAssertNil(CaptureTarget.area(display: 1, rect: .zero).followedWindowID)
    }
}
