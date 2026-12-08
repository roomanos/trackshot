import XCTest
import CoreGraphics
@testable import TrackShot

/// The library's Play sheet sizes itself to the recording. The regression this
/// pins: a vertical (9:16) clip was drawn at the sheet's full 760pt width, so
/// its height came out ~1351pt and the sheet ran off the screen.
final class PreviewLayoutTests: XCTestCase {

    /// A 27" display; visibleFrame is smaller than the panel, hence 1415.
    private let bigScreen = CGSize(width: 2560, height: 1415)
    /// A 13" laptop, the tightest realistic case.
    private let laptop = CGSize(width: 1440, height: 845)

    private func fit(_ video: CGSize, screen: CGSize) -> (video: CGSize, sheet: CGFloat, area: CGSize) {
        let area = PreviewLayout.availableArea(screen: screen)
        let v = PreviewLayout.videoSize(video: video, available: area)
        return (v, PreviewLayout.sheetWidth(videoWidth: v.width, available: area), area)
    }

    /// The reported bug: portrait clips must fit the screen, not overflow it.
    func testVerticalVideoFitsOnScreen() {
        for screen in [bigScreen, laptop] {
            let r = fit(CGSize(width: 1080, height: 1920), screen: screen)
            XCTAssertLessThanOrEqual(r.video.height, r.area.height,
                                     "portrait video taller than the available area on \(screen)")
            XCTAssertLessThanOrEqual(r.video.height, screen.height,
                                     "portrait video taller than the screen itself on \(screen)")
            XCTAssertLessThanOrEqual(r.sheet, screen.width)
            // Height-limited, so it must be narrower than the 760 cap.
            XCTAssertLessThan(r.video.width, PreviewLayout.maxWidth)
        }
    }

    /// The exact case that overflowed before: 760 / (9/16) = 1351pt tall.
    func testVerticalVideoIsNotSizedFromWidth() {
        let r = fit(CGSize(width: 1080, height: 1920), screen: laptop)
        XCTAssertLessThan(r.video.height, 1351,
                          "height still derived from the full sheet width")
    }

    /// Aspect ratio survives the fit — no stretching to fill the box.
    func testAspectRatioPreserved() {
        for video in [CGSize(width: 1080, height: 1920),
                      CGSize(width: 3456, height: 2234),
                      CGSize(width: 1080, height: 1080),
                      CGSize(width: 3440, height: 1440)] {
            for screen in [bigScreen, laptop] {
                let r = fit(video, screen: screen)
                XCTAssertEqual(r.video.width / r.video.height,
                               video.width / video.height, accuracy: 0.02,
                               "aspect drifted for \(video) on \(screen)")
            }
        }
    }

    /// Landscape recordings still get the full 760pt width (no shrinking).
    func testLandscapeUsesTheFullWidthCap() {
        let r = fit(CGSize(width: 3456, height: 2234), screen: bigScreen)
        XCTAssertEqual(r.video.width, PreviewLayout.maxWidth, accuracy: 1)
        XCTAssertEqual(r.sheet, PreviewLayout.maxWidth, accuracy: 1)
    }

    /// A narrow vertical video must not squeeze the header row.
    func testSheetKeepsAMinimumWidthForTheHeader() {
        let r = fit(CGSize(width: 1080, height: 1920), screen: bigScreen)
        XCTAssertGreaterThanOrEqual(r.sheet, PreviewLayout.minSheetWidth)
    }

    /// Rotated portrait clips report a landscape naturalSize; the transform is
    /// what makes them portrait, and the layout must follow the transform.
    func testRotationTransformDecidesOrientation() {
        let natural = CGSize(width: 1920, height: 1080)
        let rotated = PreviewLayout.displaySize(naturalSize: natural,
                                                transform: CGAffineTransform(rotationAngle: .pi / 2))
        XCTAssertEqual(rotated.width, 1080, accuracy: 1)
        XCTAssertEqual(rotated.height, 1920, accuracy: 1)

        let upright = PreviewLayout.displaySize(naturalSize: natural, transform: .identity)
        XCTAssertEqual(upright.width, 1920, accuracy: 1)
        XCTAssertEqual(upright.height, 1080, accuracy: 1)
    }

    /// Degenerate metadata must not produce a zero or NaN sized sheet.
    func testDegenerateSizesFallBackSanely() {
        for bad in [CGSize.zero, CGSize(width: 0, height: 1080), CGSize(width: 1920, height: 0)] {
            let r = fit(bad, screen: laptop)
            XCTAssertGreaterThan(r.video.width, 0)
            XCTAssertGreaterThan(r.video.height, 0)
            XCTAssertLessThanOrEqual(r.video.height, r.area.height)
            XCTAssertTrue(r.video.width.isFinite && r.video.height.isFinite)
        }
    }
}
