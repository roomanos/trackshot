import XCTest
import CoreImage
@testable import TrackShot

/// Webcam bubble shapes + gradient rim, the growing camera ↔ screen scene
/// change, and text entrance animations — each checked on real composed
/// pixels, so an effect that silently renders nothing fails here.
final class CameraStyleTests: XCTestCase {
    private let ctx = CIContext()

    private func events(duration: Double = 6) -> EventsFile {
        EventsFile(
            meta: SessionMeta(pixelWidth: 1280, pixelHeight: 720, scale: 1,
                              duration: duration, createdAt: Date(), cameraDelay: nil),
            samples: [], clicks: [],
            cursorShapes: nil, cursorTrack: nil, keystrokes: nil)
    }

    private let screen = CIImage(color: CIColor(red: 0.2, green: 0.2, blue: 0.2))
        .cropped(to: CGRect(x: 0, y: 0, width: 1280, height: 720))
    private let camera = CIImage(color: CIColor(red: 0.95, green: 0.25, blue: 0.2))
        .cropped(to: CGRect(x: 0, y: 0, width: 640, height: 480))

    private func pixel(_ image: CIImage, _ p: CGPoint) -> (r: Int, g: Int, b: Int) {
        var px = [UInt8](repeating: 0, count: 4)
        ctx.render(image, toBitmap: &px, rowBytes: 4,
                   bounds: CGRect(x: floor(p.x), y: floor(p.y), width: 1, height: 1),
                   format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        return (Int(px[0]), Int(px[1]), Int(px[2]))
    }

    private func isCamera(_ c: (r: Int, g: Int, b: Int)) -> Bool { c.r > 180 && c.b < 110 }

    // MARK: Shapes + rim

    func testEveryShapeShowsTheCameraInItsBubble() {
        for shape in CameraShape.allCases {
            var settings = ComposeSettings()
            settings.cameraShape = shape
            let composer = FrameComposer(events: events(), settings: settings)
            let out = composer.compose(source: screen, camera: camera, at: 0.5)
            let p = composer.pipRectForTesting
            XCTAssertEqual(p.width / p.height, shape.aspect, accuracy: 0.01, "\(shape)")
            XCTAssertTrue(isCamera(pixel(out, CGPoint(x: p.midX, y: p.midY))), "\(shape): no camera at the bubble's centre")
        }
    }

    func testGradientRimSurroundsTheBubble() {
        var settings = ComposeSettings()
        settings.cameraShape = .circle
        settings.cameraBorder = .aurora
        settings.cameraBorderWidth = 8
        let composer = FrameComposer(events: events(), settings: settings)
        let out = composer.compose(source: screen, camera: camera, at: 0.5)
        let p = composer.pipRectForTesting
        // Half a rim-width outside the circle's left edge: the aurora's blue-violet.
        let rimWidth = 8 * composer.canvasW / 1920
        let c = pixel(out, CGPoint(x: p.minX - rimWidth / 2, y: p.midY))
        XCTAssertGreaterThan(c.b, 200, "rim should be bright blue-violet, got \(c)")
        XCTAssertGreaterThan(c.b, c.r + 40, "rim should be blue-violet, got \(c)")

        settings.cameraBorder = .none
        let plain = FrameComposer(events: events(), settings: settings)
        let bare = pixel(plain.compose(source: screen, camera: camera, at: 0.5),
                         CGPoint(x: p.minX - rimWidth / 2, y: p.midY))
        XCTAssertLessThan(abs(bare.b - bare.r), 25, "no rim should leave the screen there, got \(bare)")
    }

    func testMorphOutlinesPairByOutwardNormal() {
        // The morph pairs the k-th points of the bubble and the window: both
        // must face the same way (k = 0 rightmost, a quarter round = topmost),
        // and every bubble outline stays inside its box.
        let box = CGRect(x: 0, y: 0, width: 200, height: 200)
        let window = CameraShape.roundedRectSupport(in: CGRect(x: 0, y: 0, width: 1600, height: 900),
                                                    radius: 30, count: 360)
        XCTAssertEqual(window[0].x, 1600, accuracy: 0.001)
        XCTAssertEqual(window[90].y, 900, accuracy: 0.001)
        for shape in CameraShape.allCases {
            let outline = shape.outline(in: box, count: 720, cornerRadius: 20)
            for p in outline {
                XCTAssertTrue(box.insetBy(dx: -0.5, dy: -0.5).contains(p), "\(shape) leaves its box at \(p)")
            }
            let bubble = CameraShape.supportOutline(outline, count: 360)
            XCTAssertEqual(bubble[0].x, outline.map(\.x).max()!, accuracy: 0.001, "\(shape)")
            XCTAssertEqual(bubble[90].y, outline.map(\.y).max()!, accuracy: 0.001, "\(shape)")
        }
    }

    // MARK: Scene change

    func testCameraGrowsIntoTheWindowAndTheScreenSinksBack() {
        var settings = ComposeSettings()
        settings.layoutSegments = [LayoutSegment(start: 2, end: 4, mode: .cameraOnly)]
        settings.sceneTransition = 0.6
        let composer = FrameComposer(events: events(), settings: settings)
        let centre = CGPoint(x: composer.canvasW / 2, y: composer.canvasH / 2)

        XCTAssertFalse(isCamera(pixel(composer.compose(source: screen, camera: camera, at: 1.0), centre)),
                       "before the scene the centre is the screen")
        XCTAssertTrue(isCamera(pixel(composer.compose(source: screen, camera: camera, at: 3.0), centre)),
                      "in the scene the camera fills the window")

        // Mid-change: the camera is part-way between bubble and window, and the
        // screen has started to sink.
        let timeline = LayoutTimeline(segments: settings.layoutSegments, duration: 6,
                                      hasCamera: true, transition: 0.6)
        let mid = timeline.state(at: 2.0)
        XCTAssertEqual(mid.cameraFull, 0.5, accuracy: 0.02)
        XCTAssertLessThan(mid.screenScale, 1)
        XCTAssertGreaterThan(mid.screenScale, 1 - LayoutTimeline.screenRecede)
        XCTAssertNotNil(composer.renderCGImage(composer.compose(source: screen, camera: camera, at: 2.0)))
        // Most of the way: the morphing bubble already covers the window's centre.
        XCTAssertTrue(isCamera(pixel(composer.compose(source: screen, camera: camera, at: 2.15), centre)))
    }

    func testBubblePopsOutInsteadOfOnlyFading() {
        var settings = ComposeSettings()
        settings.cameraShape = .circle
        settings.layoutSegments = [LayoutSegment(start: 2, end: 4, mode: .screenOnly)]
        settings.sceneTransition = 0.6
        let composer = FrameComposer(events: events(), settings: settings)
        let p = composer.pipRectForTesting
        // Near the bubble's left edge: camera before, gone once it has shrunk.
        let edge = CGPoint(x: p.minX + p.width * 0.1, y: p.midY)
        XCTAssertTrue(isCamera(pixel(composer.compose(source: screen, camera: camera, at: 1.0), edge)))
        let shrinking = pixel(composer.compose(source: screen, camera: camera, at: 2.05), edge)
        XCTAssertFalse(isCamera(shrinking), "a leaving bubble should shrink away from its edge, got \(shrinking)")
    }

    // MARK: Text entrances

    private func renderText(_ animation: TextAnimation, at t: Double) throws -> [UInt8] {
        var seg = TextSegment(start: 1, end: 5, text: "Hello from TrackShot", subtext: nil,
                              style: .caption, anchor: .center)
        seg.animation = animation
        var settings = ComposeSettings()
        settings.textSegments = [seg]
        let composer = FrameComposer(events: events(), settings: settings)
        let cg = try XCTUnwrap(composer.renderCGImage(composer.compose(source: screen, at: t)))
        var buf = [UInt8](repeating: 0, count: cg.width * cg.height * 4)
        let bctx = CGContext(data: &buf, width: cg.width, height: cg.height, bitsPerComponent: 8,
                             bytesPerRow: cg.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        bctx?.draw(cg, in: CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
        return buf
    }

    private func mad(_ a: [UInt8], _ b: [UInt8]) -> Double {
        zip(a, b).reduce(0.0) { $0 + abs(Double($1.0) - Double($1.1)) } / Double(a.count)
    }

    func testEveryEntranceIsVisibleMidwayAndSettlesOnTheSameCard() throws {
        let settled = try renderText(.none, at: 3)
        for anim in TextAnimation.allCases {
            XCTAssertTrue(anim.frame(at: 1).isSettled, "\(anim) must end exactly on the card")
            XCTAssertLessThan(try mad(renderText(anim, at: 3), settled), 0.01,
                              "\(anim) doesn't settle on the plain card")
            guard anim != .none else { continue }
            let midway = try mad(renderText(anim, at: 1.15), settled)
            XCTAssertGreaterThan(midway, 0.05, "\(anim) looks settled already mid-entrance (\(midway))")
        }
    }

    func testNoneAppearsAtOnce() throws {
        XCTAssertLessThan(try mad(renderText(.none, at: 1.01), renderText(.none, at: 3)), 0.01)
    }

    func testTypewriterTypesInPlace() throws {
        // Part-typed text draws less ink than the full line, from the same card.
        let empty = try renderText(.none, at: 0.5)          // before the text
        let full = try renderText(.none, at: 3)
        let half = try renderText(.typewriter, at: 1 + 0.45)
        let inkHalf = mad(half, empty), inkFull = mad(full, empty)
        XCTAssertGreaterThan(inkHalf, 0.05)
        XCTAssertLessThan(inkHalf, inkFull * 0.98, "half-typed shows as much as the full line")
    }

    func testStyleDocumentKeepsCameraStyling() throws {
        let doc = StyleDocument(cameraShape: CameraShape.pebble.rawValue,
                                cameraBorder: CameraBorder.sunset.rawValue,
                                cameraBorderWidth: 7)
        let back = try JSONDecoder().decode(StyleDocument.self, from: JSONEncoder().encode(doc))
        XCTAssertEqual(back.cameraShape, "pebble")
        XCTAssertEqual(back.cameraBorder, "sunset")
        XCTAssertEqual(back.cameraBorderWidth, 7)
        var seg = TextSegment(start: 0, end: 1, text: "x", style: .title)
        seg.animation = .tumble
        let segBack = try JSONDecoder().decode(TextSegment.self, from: JSONEncoder().encode(seg))
        XCTAssertEqual(segBack.effectiveAnimation, .tumble)
        XCTAssertEqual(TextSegment(start: 0, end: 1, text: "x", style: .title).effectiveAnimation, .fade)
    }
}
