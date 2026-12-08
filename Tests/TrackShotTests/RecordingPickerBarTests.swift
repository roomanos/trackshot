import XCTest
import SwiftUI
import AppKit
@testable import TrackShot

/// The record-time picker's control bar is shown on a **non-activating** panel,
/// which never becomes key — and AppKit draws system-styled controls there in
/// their washed-out inactive style: a dark button on a dark bar, effectively
/// invisible. That is why every control in the bar is hand-drawn.
///
/// The bar is therefore rendered here inside a real **non-key** window, the same
/// condition the overlay runs under; `ImageRenderer` would draw controls in
/// their active style and hide the very bug this guards against.
@MainActor
final class RecordingPickerBarTests: XCTestCase {

    private func model(withTarget: Bool) -> RecordingPickerModel {
        let m = RecordingPickerModel()
        m.mode = .window          // a window pick needs no live screens to resolve
        if withTarget {
            m.selectedWindow = CapturableWindow(
                id: 1, pid: 42, appName: "Safari", title: "Apple",
                frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        }
        return m
    }

    private func renderInNonKeyWindow(_ model: RecordingPickerModel) throws -> [UInt8] {
        let host = NSHostingView(rootView: RecordingPickerBar(model: model))
        host.frame = NSRect(origin: .zero, size: host.fittingSize)

        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.contentView = host
        window.orderOut(nil)      // never key, never main — as on the overlay panel
        XCTAssertFalse(window.isKeyWindow)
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
        return px
    }

    private func vividRedPixels(_ px: [UInt8]) -> Int {
        var count = 0
        for i in stride(from: 0, to: px.count, by: 4) {
            let r = Int(px[i]), g = Int(px[i + 1]), b = Int(px[i + 2]), a = Int(px[i + 3])
            if a > 200, r > 170, g < 100, b < 100 { count += 1 }
        }
        return count
    }

    /// With something picked, Start must read as a big vivid red slab even
    /// though the window is not key.
    func testStartButtonStaysVividRedInNonKeyWindow() throws {
        let red = vividRedPixels(try renderInNonKeyWindow(model(withTarget: true)))
        XCTAssertGreaterThan(red, 1500, "Start Recording should be a large vivid red area (got \(red) px)")
    }

    /// With nothing picked yet, Start is inert — it must not look like a live
    /// record button the user can press.
    func testStartButtonIsMutedUntilSomethingIsPicked() throws {
        let red = vividRedPixels(try renderInNonKeyWindow(model(withTarget: false)))
        XCTAssertLessThan(red, 400, "disabled Start should not render as a red button (got \(red) px)")
    }

    // MARK: The hover latch (walking over to the bar must not change the pick)

    private func windowModeModel() -> (RecordingPickerModel, CapturableWindow, CapturableWindow) {
        let m = RecordingPickerModel()
        m.mode = .window
        // Front-to-back, as the window server reports it.
        let wanted = CapturableWindow(id: 1, pid: 1, appName: "Safari", title: "Docs",
                                      frame: CGRect(x: 0, y: 400, width: 400, height: 300))
        let underBar = CapturableWindow(id: 2, pid: 2, appName: "Finder", title: "",
                                        frame: CGRect(x: 0, y: 0, width: 900, height: 220))
        m.windows = [wanted, underBar]
        m.barRect = CGRect(x: 100, y: 30, width: 700, height: 90)   // lies over `underBar`
        return (m, wanted, underBar)
    }

    func testPickSurvivesTheWalkOverToTheBar() {
        let (m, wanted, _) = windowModeModel()
        m.updatePointer(CGPoint(x: 200, y: 500))          // pointing at the window we want
        XCTAssertEqual(m.hoveredWindow?.id, wanted.id)

        m.updatePointer(CGPoint(x: 200, y: 60))           // now on the bar, over another window
        XCTAssertTrue(m.isPointerOverBar)
        XCTAssertEqual(m.hoveredWindow?.id, wanted.id,
                       "the preview must not jump to whatever lies under the bar")
        XCTAssertEqual(m.target?.followedWindowID, wanted.id, "Start must record the pointed-at window")
    }

    /// Honest semantics: the latch is "the last window pointed at **before**
    /// the bar", not a sticky earlier choice — the preview follows the pointer
    /// live, so crossing another window on the way re-latches it in plain sight.
    func testCrossingAnotherWindowOnTheWayRelatchesIt() {
        let (m, wanted, underBar) = windowModeModel()
        m.updatePointer(CGPoint(x: 200, y: 500))          // on the window we want
        XCTAssertEqual(m.hoveredWindow?.id, wanted.id)
        m.updatePointer(CGPoint(x: 200, y: 150))          // crossing the other window
        m.updatePointer(CGPoint(x: 200, y: 60))           // onto the bar
        XCTAssertEqual(m.hoveredWindow?.id, underBar.id)
    }

    func testLeavingTheBarResumesLiveHover() {
        let (m, _, underBar) = windowModeModel()
        m.updatePointer(CGPoint(x: 200, y: 500))
        m.updatePointer(CGPoint(x: 200, y: 60))           // on the bar
        m.updatePointer(CGPoint(x: 200, y: 15))           // below the bar, over `underBar`
        XCTAssertFalse(m.isPointerOverBar)
        XCTAssertEqual(m.hoveredWindow?.id, underBar.id)
    }

    /// The mode pills live on the bar, so the pointer is always over the bar
    /// when the mode changes — the previous mode's latch must not become the
    /// new mode's pick.
    func testSwitchingModeOnTheBarDropsTheLatchedWindow() {
        let (m, _, _) = windowModeModel()
        m.updatePointer(CGPoint(x: 200, y: 500))          // latch the window
        m.updatePointer(CGPoint(x: 200, y: 60))           // move onto the bar
        m.mode = .area                                    // click a mode pill
        m.mode = .window                                  // …and back
        XCTAssertNil(m.hoveredWindow)
        XCTAssertNil(m.target, "Start stays disabled until a window is actually pointed at")
    }

    func testWithNoBarFrameYetHoverIsLive() {
        let (m, _, underBar) = windowModeModel()
        m.barRect = nil
        m.updatePointer(CGPoint(x: 200, y: 60))
        XCTAssertFalse(m.isPointerOverBar)
        XCTAssertEqual(m.hoveredWindow?.id, underBar.id)
    }

    func testTargetResolvesFromTheSelectedWindow() {
        let m = model(withTarget: true)
        XCTAssertEqual(m.target?.mode, .window)
        XCTAssertEqual(m.target?.followedWindowID, 1)
        XCTAssertNil(model(withTarget: false).target)
    }
}
