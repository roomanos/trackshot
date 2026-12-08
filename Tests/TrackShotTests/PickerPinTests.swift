import XCTest
import SwiftUI
import AppKit
@testable import TrackShot

/// A click in the picker pins the pick. Before, the pick followed the pointer
/// until the take started, so on a multi-display setup walking over to the
/// bar's Start on another screen moved the recording to that screen. A pinned
/// pick stays put, the bar comes along to its screen, and the pick carries its
/// own Start button so the pointer never has to leave it.
@MainActor
final class PickerPinTests: XCTestCase {

    // MARK: Model

    func testPinnedScreenStaysWhenThePointerCrossesToAnotherScreen() throws {
        let screens = NSScreen.screens.compactMap { s in s.displayID.map { (id: $0, frame: s.frame) } }
        guard screens.count >= 2 else { throw XCTSkip("needs two displays") }
        let (a, b) = (screens[0], screens[1])
        let model = RecordingPickerModel()
        model.mode = .fullScreen
        model.updatePointer(CGPoint(x: b.frame.midX, y: b.frame.midY))
        XCTAssertEqual(model.target, .display(b.id), "unpinned, the pick follows the pointer")

        model.pinnedDisplay = a.id
        model.barDisplay = a.id
        XCTAssertEqual(model.target, .display(a.id), "pinned, the pointer no longer moves it")
        XCTAssertEqual(model.barScreen, a.id, "the bar stays with the pin, not the pointer")
    }

    /// The same on a single display: with the pointer nowhere near any screen
    /// the unpinned pick would be lost, the pinned one is not.
    func testPinnedScreenIgnoresThePointer() throws {
        guard let id = NSScreen.main?.displayID else { throw XCTSkip("no display") }
        let model = RecordingPickerModel()
        model.mode = .fullScreen
        model.pinnedDisplay = id
        model.barDisplay = id
        model.updatePointer(CGPoint(x: -100_000, y: -100_000))
        XCTAssertEqual(model.target, .display(id))
        XCTAssertEqual(model.barScreen, id)
        XCTAssertNotNil(model.highlight, "the pinned screen stays outlined")
    }

    func testPinnedWindowStaysWhenThePointerMovesOverAnother() {
        let pinned = window(1, CGRect(x: 0, y: 0, width: 400, height: 300))
        let other = window(2, CGRect(x: 500, y: 0, width: 400, height: 300))
        let model = RecordingPickerModel()
        model.mode = .window
        model.windows = [pinned, other]
        model.selectedWindow = pinned
        model.updatePointer(CGPoint(x: 700, y: 150))
        XCTAssertEqual(model.target, .window(pinned))
        XCTAssertEqual(model.highlight, pinned.frame)
    }

    // MARK: Rendering

    private let screenFrame = CGRect(x: 0, y: 0, width: 800, height: 600)
    /// AppKit points; in the view it spans x 100…700, y 100…500, centre (400, 300).
    private let windowFrame = CGRect(x: 100, y: 100, width: 600, height: 400)

    /// A pinned window shows the red Start pill at its centre; a merely
    /// hovered one only says how to pin it.
    func testPinnedWindowShowsItsOwnStartButton() throws {
        let model = RecordingPickerModel()
        model.mode = .window
        model.selectedWindow = window(1, windowFrame)
        XCTAssertTrue(try redPixels(near: CGPoint(x: 400, y: 300), in: render(model)) > 50,
                      "the pinned window should carry the red Start pill")
    }

    func testHoveredWindowHasNoStartButtonYet() throws {
        let model = RecordingPickerModel()
        model.mode = .window
        model.windows = [window(1, windowFrame)]
        model.updatePointer(CGPoint(x: 400, y: 300))
        XCTAssertEqual(try redPixels(near: CGPoint(x: 400, y: 300), in: render(model)), 0,
                       "nothing is pinned, so there is no Start pill to show")
    }

    private func window(_ id: CGWindowID, _ frame: CGRect) -> CapturableWindow {
        CapturableWindow(id: id, pid: 0, appName: "Safari", title: "Apple", frame: frame)
    }

    private struct Bitmap {
        let px: [UInt8]
        let width: Int
        let height: Int
        let scale: CGFloat
    }

    private func render(_ model: RecordingPickerModel) throws -> Bitmap {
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
        return Bitmap(px: px, width: w, height: h, scale: CGFloat(w) / screenFrame.width)
    }

    /// Record-red pixels in an 80×50 pt box around `center` (view coordinates).
    /// Far from the highlight's red outline, so only the Start pill counts.
    private func redPixels(near center: CGPoint, in img: Bitmap) -> Int {
        var count = 0
        for y in stride(from: center.y - 25, to: center.y + 25, by: 1) {
            for x in stride(from: center.x - 40, to: center.x + 40, by: 1) {
                let px = Int(x * img.scale), py = Int(y * img.scale)
                guard px >= 0, py >= 0, px < img.width, py < img.height else { continue }
                let i = (py * img.width + px) * 4
                let (r, g, b) = (img.px[i], img.px[i + 1], img.px[i + 2])
                if r > 170, g < 90, b < 90 { count += 1 }
            }
        }
        return count
    }
}
