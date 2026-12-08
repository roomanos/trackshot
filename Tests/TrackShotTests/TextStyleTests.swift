import XCTest
import CoreImage
@testable import TrackShot

/// Per-segment caption styling (size / colors / bg opacity) — verifies the
/// overrides visibly change the render (the "invisible effect" trap) and that
/// nil-backed fields keep the classic look for old edit.json documents.
final class TextStyleTests: XCTestCase {
    private func makeComposer(_ seg: TextSegment) -> FrameComposer {
        let events = EventsFile(
            meta: SessionMeta(pixelWidth: 1280, pixelHeight: 720, scale: 1,
                              duration: 3, createdAt: Date(), cameraDelay: nil),
            samples: [], clicks: [],
            cursorShapes: nil, cursorTrack: nil, keystrokes: nil)
        var settings = ComposeSettings()
        settings.textSegments = [seg]
        return FrameComposer(events: events, settings: settings)
    }

    private var src: CIImage {
        CIImage(color: CIColor(red: 0.2, green: 0.3, blue: 0.6))
            .cropped(to: CGRect(x: 0, y: 0, width: 1280, height: 720))
    }

    private func renderBytes(_ seg: TextSegment) throws -> [UInt8] {
        let composer = makeComposer(seg)
        let out = composer.compose(source: src, at: 1.0)
        let cg = try XCTUnwrap(composer.renderCGImage(out))
        let w = cg.width, h = cg.height
        var buf = [UInt8](repeating: 0, count: w * h * 4)
        let ctx = CGContext(data: &buf, width: w, height: h, bitsPerComponent: 8,
                            bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        ctx?.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        return buf
    }

    private func mad(_ a: [UInt8], _ b: [UInt8]) -> Double {
        zip(a, b).reduce(0.0) { $0 + abs(Double($1.0) - Double($1.1)) } / Double(a.count)
    }

    private var baseCaption: TextSegment {
        TextSegment(start: 0, end: 3, text: "Hello from TrackShot", subtext: nil,
                    style: .caption, anchor: nil)
    }

    func testScaleVisiblyGrowsTheCaption() throws {
        var big = baseCaption
        big.scale = 1.8
        let diff = try mad(renderBytes(baseCaption), renderBytes(big))
        XCTAssertGreaterThan(diff, 0.2, "scale 1.8 changed the render by only \(diff)/byte")
    }

    func testColorsVisiblyChangeTheCaption() throws {
        var styled = baseCaption
        styled.textColorHex = "#111111"
        styled.bgColorHex = "#FFD400"
        styled.bgOpacity = 1.0
        let diff = try mad(renderBytes(baseCaption), renderBytes(styled))
        XCTAssertGreaterThan(diff, 0.2, "colors changed the render by only \(diff)/byte")
    }

    func testNilStyleFieldsRenderTheClassicLook() throws {
        // A segment with explicit defaults must render identically to one with
        // nil style fields (backwards compatibility with old edit.json).
        var explicit = baseCaption
        explicit.scale = 1.0
        explicit.textColorHex = "#FFFFFF"
        explicit.bgColorHex = "#000000"
        explicit.bgOpacity = 0.62
        let diff = try mad(renderBytes(baseCaption), renderBytes(explicit))
        XCTAssertLessThan(diff, 0.02, "explicit defaults diverged from the nil look by \(diff)/byte")
    }

    func testTitleWithCustomColorRenders() throws {
        var title = TextSegment(start: 0, end: 3, text: "Big Title", subtext: nil,
                                style: .title, anchor: nil)
        title.textColorHex = "#FFD400"
        title.scale = 1.4
        let bytes = try renderBytes(title)
        XCTAssertFalse(bytes.isEmpty)
    }

    func testFreePositionOverridesAnchor() {
        var seg = baseCaption
        seg.posX = 0.25
        seg.posY = 0.2   // upper-left area (y from top)
        let composer = makeComposer(seg)
        let frames = composer.textFrames(at: 1.0)
        XCTAssertEqual(frames.count, 1)
        let f = frames[0].frame
        XCTAssertEqual(f.midX, composer.canvasW * 0.25, accuracy: 8)
        XCTAssertEqual(f.midY, composer.canvasH * 0.8, accuracy: 8)   // canvas y is from bottom
    }

    func testAnchorLayoutUnchangedWithoutFreePosition() {
        let composer = makeComposer(baseCaption)   // caption default: bottom-centre
        let frames = composer.textFrames(at: 1.0)
        XCTAssertEqual(frames.count, 1)
        let f = frames[0].frame
        XCTAssertEqual(f.midX, composer.canvasW / 2, accuracy: 8)
        XCTAssertLessThan(f.midY, composer.canvasH * 0.3)
    }

    func testFreePositionClampsToCanvas() {
        var seg = baseCaption
        seg.posX = 1.0    // dragged to the far edge
        seg.posY = 1.0
        let composer = makeComposer(seg)
        let f = composer.textFrames(at: 1.0)[0].frame
        XCTAssertGreaterThanOrEqual(f.minX, 0)
        XCTAssertLessThanOrEqual(f.maxX, composer.canvasW)
        XCTAssertGreaterThanOrEqual(f.minY, 0)
    }

    func testNoneBackgroundRendersValidFrame() throws {
        var settings = ComposeSettings()
        settings.background = BackgroundChoice.none
        let events = EventsFile(
            meta: SessionMeta(pixelWidth: 1280, pixelHeight: 720, scale: 1,
                              duration: 3, createdAt: Date(), cameraDelay: nil),
            samples: [], clicks: [],
            cursorShapes: nil, cursorTrack: nil, keystrokes: nil)
        let composer = FrameComposer(events: events, settings: settings)
        let out = composer.compose(source: src, at: 1.0)
        XCTAssertNotNil(composer.renderCGImage(out), "None background failed to render")
    }

    func testTitleBackgroundCardAppearsWhenOpacityRaised() throws {
        let plain = TextSegment(start: 0, end: 3, text: "Big Title", subtext: nil,
                                style: .title, anchor: nil)
        var carded = plain
        carded.bgColorHex = "#FFD400"
        carded.bgOpacity = 0.9
        let diff = try mad(renderBytes(plain), renderBytes(carded))
        XCTAssertGreaterThan(diff, 0.2, "title card changed the render by only \(diff)/byte")
    }

    func testHexRoundTrip() {
        XCTAssertEqual(NSColor(hexString: "#FFD400")?.hexString, "#FFD400")
        XCTAssertEqual(NSColor(hexString: "00ff00")?.hexString, "#00FF00")
        XCTAssertNil(NSColor(hexString: "not-a-color"))
        XCTAssertNil(NSColor(hexString: "#FFF"))
    }
}
