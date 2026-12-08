import XCTest
import SwiftUI
import AppKit
@testable import TrackShot

/// Renders the picker's screen overlay and reads the pixels back, so the
/// riskiest geometry in the feature is checked by machine rather than by eye:
/// the selection is punched **out** of the dim layer (bright, exactly where the
/// user dragged), and everything else stays dark — including the y-flip between
/// AppKit's bottom-left screen points and the view's top-left coordinates.
@MainActor
final class PickerOverlayRenderTests: XCTestCase {

    private let screenFrame = CGRect(x: 0, y: 0, width: 800, height: 600)

    private struct Readback {
        let px: [UInt8]
        let width: Int
        let height: Int
        let scale: CGFloat

        /// `point` is in view coordinates (top-left origin), like SwiftUI.
        func alpha(at point: CGPoint) -> Int {
            let x = Int(point.x * scale), y = Int(point.y * scale)
            guard x >= 0, y >= 0, x < width, y < height else { return -1 }
            return Int(px[(y * width + x) * 4 + 3])
        }
    }

    private func render(_ model: RecordingPickerModel) throws -> Readback {
        let view = PickerScreenView(model: model, screenFrame: screenFrame,
                                    displayID: 1, displayName: "Test Display", scale: 2)
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(origin: .zero, size: screenFrame.size)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.contentView = host
        window.orderOut(nil)
        host.layoutSubtreeIfNeeded()

        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else {
            throw XCTSkip("no bitmap rep in this environment")
        }
        host.cacheDisplay(in: host.bounds, to: rep)
        guard let cg = rep.cgImage else { throw XCTSkip("no CGImage in this environment") }

        let w = cg.width, h = cg.height
        var px = [UInt8](repeating: 0, count: w * h * 4)
        guard let ctx = CGContext(data: &px, width: w, height: h,
                                  bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw XCTSkip("no CGContext")
        }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        return Readback(px: px, width: w, height: h, scale: CGFloat(w) / screenFrame.width)
    }

    /// An area drawn near the **top** of the screen (high y in AppKit points)
    /// must be punched out near the **top** of the view (low y). Flip the
    /// conversion and this test fails.
    func testAreaNearScreenTopIsPunchedOutNearViewTop() throws {
        let model = RecordingPickerModel()
        model.mode = .area
        model.area = CGRect(x: 100, y: 400, width: 200, height: 100)   // AppKit: 100 pt below the top
        model.areaDisplay = 1

        let img = try render(model)
        // View rect is x 100…300, y 100…200.
        XCTAssertLessThan(img.alpha(at: CGPoint(x: 200, y: 150)), 60,
                          "the selection should be clear, not dimmed")
        XCTAssertGreaterThan(img.alpha(at: CGPoint(x: 200, y: 450)), 80,
                             "the mirrored position (bottom of the view) must stay dimmed")
        XCTAssertGreaterThan(img.alpha(at: CGPoint(x: 40, y: 40)), 80,
                             "everything outside the selection stays dimmed")
        XCTAssertGreaterThan(img.alpha(at: CGPoint(x: 600, y: 300)), 80)
    }

    /// The same for a window pick: the hovered window's frame is the hole.
    func testHoveredWindowIsPunchedOut() throws {
        let model = RecordingPickerModel()
        model.mode = .window
        model.selectedWindow = CapturableWindow(
            id: 1, pid: 42, appName: "Safari", title: "Apple",
            frame: CGRect(x: 400, y: 50, width: 300, height: 200))   // AppKit: bottom-right

        let img = try render(model)
        // View rect is x 400…700, y 350…550.
        XCTAssertLessThan(img.alpha(at: CGPoint(x: 690, y: 540)), 60,
                          "the window's own pixels should be clear")
        XCTAssertGreaterThan(img.alpha(at: CGPoint(x: 690, y: 60)), 80,
                             "the mirrored position must stay dimmed")
    }

    /// Nothing picked yet: the whole screen is dimmed, with no accidental hole.
    func testNothingPickedLeavesTheScreenDimmed() throws {
        let model = RecordingPickerModel()
        model.mode = .area
        let img = try render(model)
        for p in [CGPoint(x: 40, y: 40), CGPoint(x: 400, y: 300), CGPoint(x: 760, y: 560)] {
            XCTAssertGreaterThan(img.alpha(at: p), 80, "expected dim at \(p)")
        }
    }
}
