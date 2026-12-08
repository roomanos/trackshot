import XCTest
import AVFoundation
import CoreImage
@testable import TrackShot

/// End-to-end validation of the render pipeline without screen permission:
/// synthetic video + synthetic mouse data -> CameraTimeline -> FrameComposer
/// -> ExportRenderer -> MP4.
final class RenderPipelineTests: XCTestCase {

    static let srcW = 1280
    static let srcH = 720
    static let duration = 3.0
    static let fps = 30.0

    func makeEvents(duration: Double = RenderPipelineTests.duration) -> EventsFile {
        var samples: [MouseSample] = []
        let n = Int(duration * 60)
        for i in 0...n {
            let t = Double(i) / 60.0
            let x = 200.0 + (Double(Self.srcW) - 400.0) * (t / duration)
            let y = Double(Self.srcH) / 2 + 80 * sin(t * 2)
            samples.append(MouseSample(t: t, x: x, y: y))
        }
        let clicks = [
            ClickEvent(t: 0.8, x: 400, y: 300),
            ClickEvent(t: 1.4, x: 700, y: 420)
        ]
        return EventsFile(
            meta: SessionMeta(pixelWidth: Self.srcW, pixelHeight: Self.srcH,
                              scale: 2.0, duration: duration, createdAt: Date()),
            samples: samples, clicks: clicks)
    }

    /// Writes a synthetic movie. `sparse: true` mimics ScreenCaptureKit on a
    /// static screen: only a few frames, with large PTS gaps.
    func makeSyntheticVideo(at url: URL, sparse: Bool = false) async throws {
        try? FileManager.default.removeItem(at: url)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: Self.srcW,
            AVVideoHeightKey: Self.srcH
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: Self.srcW,
                kCVPixelBufferHeightKey as String: Self.srcH
            ])
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)

        let times: [Double]
        if sparse {
            times = [0, 0.4, 2.6]   // long static gaps
        } else {
            times = (0..<Int(Self.duration * Self.fps)).map { Double($0) / Self.fps }
        }
        for (i, t) in times.enumerated() {
            while !input.isReadyForMoreMediaData {
                try await Task.sleep(nanoseconds: 2_000_000)
            }
            var pb: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &pb)
            guard let pb else { XCTFail("no pixel buffer"); return }
            CVPixelBufferLockBaseAddress(pb, [])
            if let base = CVPixelBufferGetBaseAddress(pb) {
                let value = UInt8((i * 40) % 255)
                memset(base, Int32(value), CVPixelBufferGetDataSize(pb))
            }
            CVPixelBufferUnlockBaseAddress(pb, [])
            let pts = CMTime(seconds: t, preferredTimescale: 600)
            XCTAssertTrue(adaptor.append(pb, withPresentationTime: pts))
        }
        input.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed)
    }

    func makeSession() throws -> (RecordingSession, URL) {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("cr-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        return (RecordingSession(folderURL: tmp), tmp)
    }

    // MARK: - Camera

    func testCameraTimelineZoomsOnClicks() {
        let events = makeEvents()
        let segments = CameraTimeline.autoSegments(events: events, settings: ZoomSettings())
        XCTAssertFalse(segments.isEmpty, "auto segments should be generated from clicks")
        let timeline = CameraTimeline(events: events, segments: segments)

        XCTAssertEqual(timeline.camera(at: 0).scale, 1.0, accuracy: 0.05)
        XCTAssertGreaterThan(timeline.camera(at: 1.3).scale, 1.5, "expected zoom during clicks")
        for t in stride(from: 0.0, through: Self.duration, by: 0.1) {
            let cam = timeline.camera(at: t)
            let halfW = Double(Self.srcW) / (2 * cam.scale)
            let halfH = Double(Self.srcH) / (2 * cam.scale)
            XCTAssertGreaterThanOrEqual(cam.cx + 0.5, halfW)
            XCTAssertLessThanOrEqual(cam.cx - 0.5, Double(Self.srcW) - halfW)
            XCTAssertGreaterThanOrEqual(cam.cy + 0.5, halfH)
            XCTAssertLessThanOrEqual(cam.cy - 0.5, Double(Self.srcH) - halfH)
        }
    }

    // MARK: - Composer

    func testComposeProducesCanvasSizedFrame() {
        let events = makeEvents()
        var settings = ComposeSettings()
        settings.showWatermark = true
        let composer = FrameComposer(events: events, settings: settings)

        let src = CIImage(color: CIColor(red: 0.2, green: 0.4, blue: 0.8))
            .cropped(to: CGRect(x: 0, y: 0, width: Self.srcW, height: Self.srcH))
        let out = composer.compose(source: src, at: 1.3)
        XCTAssertEqual(out.extent.width, composer.canvasW)
        XCTAssertEqual(out.extent.height, composer.canvasH)
        XCTAssertNotNil(composer.renderCGImage(out), "frame failed to render to CGImage")
    }

    /// Background "None" must mean bare video: padding, corners, shadow and a
    /// mismatched aspect are ignored and the source fills the canvas
    /// edge-to-edge (the old behaviour drew the styled layout over black).
    func testNoneBackgroundRendersBareVideoEdgeToEdge() {
        let events = makeEvents()
        var settings = ComposeSettings()
        settings.background = BackgroundChoice.none
        settings.paddingFraction = 0.12   // all of these must be ignored…
        settings.cornerRadius = 40
        settings.shadow = true
        settings.aspect = .square         // …including a non-source aspect
        let composer = FrameComposer(events: events, settings: settings)

        XCTAssertEqual(Double(composer.canvasW / composer.canvasH),
                       Double(Self.srcW) / Double(Self.srcH), accuracy: 0.01,
                       "canvas must keep the source aspect, not the picked one")
        XCTAssertEqual(composer.videoRect, composer.canvasRect,
                       "video must cover the whole canvas")

        // Corner pixels are source content, not black backdrop.
        let src = CIImage(color: CIColor(red: 0.2, green: 0.4, blue: 0.8))
            .cropped(to: CGRect(x: 0, y: 0, width: Self.srcW, height: Self.srcH))
        let out = composer.compose(source: src, at: 0.3)
        let ctx = CIContext()
        for corner in [CGPoint(x: 1, y: 1),
                       CGPoint(x: composer.canvasW - 2, y: composer.canvasH - 2)] {
            var px = [UInt8](repeating: 0, count: 4)
            ctx.render(out, toBitmap: &px, rowBytes: 4,
                       bounds: CGRect(x: corner.x, y: corner.y, width: 1, height: 1),
                       format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
            XCTAssertGreaterThan(Int(px[2]), 100,
                                 "corner \(corner) should show the blue source, not black padding")
        }
    }

    func testCircleGestureDetectionZoomsToCenter() {
        // Synthesize a recording where the cursor traces a circle around (900, 500).
        let cx = 900.0, cy = 500.0, radius = 90.0
        var samples: [MouseSample] = []
        let turns = 40
        for i in 0...turns {
            let t = 0.5 + Double(i) / Double(turns) * 1.0   // ~1s gesture starting at 0.5s
            let a = Double(i) / Double(turns) * 2 * Double.pi
            samples.append(MouseSample(t: t, x: cx + radius * cos(a), y: cy + radius * sin(a)))
        }
        // Some idle motion afterward.
        for i in 0...20 {
            samples.append(MouseSample(t: 1.6 + Double(i) * 0.02, x: 200, y: 200))
        }
        let events = EventsFile(
            meta: SessionMeta(pixelWidth: Self.srcW, pixelHeight: Self.srcH,
                              scale: 2.0, duration: 3.0, createdAt: Date()),
            samples: samples, clicks: [])

        let circles = CameraTimeline.detectCircleZooms(events: events)
        XCTAssertFalse(circles.isEmpty, "a circular gesture should be detected")
        let seg = circles[0]
        XCTAssertEqual(seg.targetX ?? 0, cx, accuracy: 60, "zoom should center on the circle")
        XCTAssertEqual(seg.targetY ?? 0, cy, accuracy: 60)

        // The camera should hold that fixed point during the segment.
        let timeline = CameraTimeline(events: events, segments: circles)
        let cam = timeline.camera(at: (seg.start + seg.end) / 2)
        XCTAssertGreaterThan(cam.scale, 1.5)
        XCTAssertEqual(cam.cx, cx, accuracy: 120)
        XCTAssertEqual(cam.cy, cy, accuracy: 120)
    }

    func testManualZoomSegmentsDriveCamera() {
        // Long enough to see the zoom-out finish: the camera holds its last
        // frame once the recording ends.
        let events = makeEvents(duration: 4)
        // A single manual zoom from 1.0s to 2.0s at 2.5×, no clicks needed.
        let seg = ZoomSegment(start: 1.0, end: 2.0, scale: 2.5)
        let timeline = CameraTimeline(events: events, segments: [seg])
        XCTAssertEqual(timeline.camera(at: 0.2).scale, 1.0, accuracy: 0.1, "no zoom before the segment")
        XCTAssertGreaterThan(timeline.camera(at: 1.6).scale, 2.0, "should zoom inside the manual segment")
        // The zoom-out is eased (no jolt), so it is fully back a little later
        // than the old spring's; CameraTimelineMotionTests pins its feel.
        XCTAssertEqual(timeline.camera(at: 3.5).scale, 1.0, accuracy: 0.05, "zooms back out after the segment")
    }

    func testEditDocumentRoundTrips() throws {
        let (session, tmp) = try makeSession()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let doc = EditDocument(zoomEnabled: true,
                               zoomSegments: [ZoomSegment(start: 0.5, end: 1.8, scale: 2.2)])
        session.saveEdit(doc)
        let loaded = session.loadEdit()
        XCTAssertEqual(loaded?.zoomSegments.count, 1)
        XCTAssertEqual(loaded?.zoomSegments.first?.scale, 2.2)
        XCTAssertEqual(loaded?.zoomSegments.first?.id, doc.zoomSegments.first?.id, "segment id should persist")
    }

    // MARK: - Blur regions

    /// A source frame with fine detail: 8px checkerboard. Any working redaction
    /// destroys the local contrast; a no-op leaves it intact.
    private func detailedSource() -> CIImage {
        let w = Self.srcW, h = Self.srcH
        let cg = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                           space: CGColorSpace(name: CGColorSpace.sRGB)!,
                           bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        for by in 0..<(h / 8) {
            for bx in 0..<(w / 8) {
                let on = (bx + by) % 2 == 0
                cg.setFillColor(red: on ? 1 : 0, green: on ? 1 : 0, blue: on ? 1 : 0, alpha: 1)
                cg.fill(CGRect(x: bx * 8, y: by * 8, width: 8, height: 8))
            }
        }
        return CIImage(cgImage: cg.makeImage()!)
    }

    /// Standard deviation of luminance over a canvas rect — high for the raw
    /// checkerboard, near zero once the area is hidden.
    private func contrast(_ img: CIImage, in rect: CGRect, ctx: CIContext) -> Double {
        let w = Int(rect.width), h = Int(rect.height)
        var px = [UInt8](repeating: 0, count: w * h * 4)
        ctx.render(img, toBitmap: &px, rowBytes: w * 4, bounds: rect,
                   format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        let lum = stride(from: 0, to: px.count, by: 4).map { Double(px[$0]) }
        let mean = lum.reduce(0, +) / Double(lum.count)
        return (lum.map { ($0 - mean) * ($0 - mean) }.reduce(0, +) / Double(lum.count)).squareRoot()
    }

    func testBlurRegionHidesDetailOnlyInsideItsRectAndWindow() {
        let events = makeEvents()
        let src = detailedSource()
        let ctx = CIContext()

        var settings = ComposeSettings()
        settings.resolutionCap = 1200
        settings.hideCursor = true
        settings.clickRipples = false
        settings.zoom.enabled = false
        settings.background = .none
        settings.paddingFraction = 0
        settings.cornerRadius = 0
        settings.shadow = false

        // Region over the LEFT half of the frame, live 1.0–2.0 s.
        let region = BlurRegion(start: 1.0, end: 2.0,
                                x: 0, y: 0,
                                width: Double(Self.srcW) / 2, height: Double(Self.srcH))
        for style in RedactStyle.allCases {
            var s = settings
            var r = region
            r.style = style
            s.blurRegions = [r]
            let composer = FrameComposer(events: events, settings: s)
            let v = composer.videoRect
            // Sample well inside each half so we never straddle the seam.
            let left = CGRect(x: v.minX + v.width * 0.10, y: v.midY - 20, width: 40, height: 40)
            let right = CGRect(x: v.minX + v.width * 0.72, y: v.midY - 20, width: 40, height: 40)

            let hidden = composer.compose(source: src, at: 1.5)   // inside the window
            XCTAssertLessThan(contrast(hidden, in: left, ctx: ctx), 12,
                              "\(style): detail must be destroyed inside the region")
            XCTAssertGreaterThan(contrast(hidden, in: right, ctx: ctx), 40,
                                 "\(style): outside the region must stay sharp")

            let before = composer.compose(source: src, at: 0.5)   // outside the window
            XCTAssertGreaterThan(contrast(before, in: left, ctx: ctx), 40,
                                 "\(style): the region must not apply before its start time")
        }
    }

    /// The classic Core Image trap: blurring a cropped patch without clamping
    /// mixes transparent black into the edges, leaving a dark halo. Compare the
    /// mean brightness of a strip just inside the region's edge against the
    /// region's interior — a halo shows up as a big drop.
    func testBlurRegionLeavesNoDarkHaloAtItsEdges() {
        let events = makeEvents()
        let ctx = CIContext()
        // Flat mid-grey: any darkening at the edge can only come from the filter.
        let src = CIImage(color: CIColor(red: 0.5, green: 0.5, blue: 0.5))
            .cropped(to: CGRect(x: 0, y: 0, width: Self.srcW, height: Self.srcH))

        var settings = ComposeSettings()
        settings.resolutionCap = 1200
        settings.hideCursor = true
        settings.clickRipples = false
        settings.zoom.enabled = false
        settings.background = .none
        settings.paddingFraction = 0
        settings.cornerRadius = 0
        settings.shadow = false
        settings.blurRegions = [BlurRegion(start: 0, end: 3,
                                           x: Double(Self.srcW) * 0.25, y: Double(Self.srcH) * 0.25,
                                           width: Double(Self.srcW) * 0.5, height: Double(Self.srcH) * 0.5,
                                           style: .blur, strength: 1.0)]
        let composer = FrameComposer(events: events, settings: settings)
        let out = composer.compose(source: src, at: 1.0)
        let v = composer.videoRect

        func mean(_ rect: CGRect) -> Double {
            let w = Int(rect.width), h = Int(rect.height)
            var px = [UInt8](repeating: 0, count: w * h * 4)
            ctx.render(out, toBitmap: &px, rowBytes: w * 4, bounds: rect,
                       format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
            return stride(from: 0, to: px.count, by: 4).map { Double(px[$0]) }
                .reduce(0, +) / Double(w * h)
        }
        // The region covers the middle half of the video rect.
        let interior = CGRect(x: v.midX - 15, y: v.midY - 15, width: 30, height: 30)
        // A strip just inside the region's left edge (x = 25% of the video).
        let edge = CGRect(x: v.minX + v.width * 0.25 + 2, y: v.midY - 15, width: 6, height: 30)
        XCTAssertEqual(mean(edge), mean(interior), accuracy: 6,
                       "a dark halo at the region edge means the blur sampled outside the crop")
    }

    func testBlurRegionsSurviveAnEditRoundTrip() throws {
        let (session, tmp) = try makeSession()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let region = BlurRegion(start: 1, end: 2, x: 10, y: 20, width: 300, height: 120,
                                style: .pixelate, strength: 0.8)
        session.saveEdit(EditDocument(zoomEnabled: false, zoomSegments: [],
                                      blurRegions: [region]))
        let back = try XCTUnwrap(session.loadEdit()?.blurRegions)
        XCTAssertEqual(back, [region])

        // And an edit.json written before the feature existed still decodes.
        let legacy = #"{"zoomEnabled":true,"zoomSegments":[]}"#
        try legacy.write(to: session.editURL, atomically: true, encoding: .utf8)
        let old = try XCTUnwrap(session.loadEdit())
        XCTAssertNil(old.blurRegions)
        XCTAssertTrue(old.zoomEnabled)
    }

    func testSpotlightAndPresetsCompose() {
        let events = makeEvents()
        var settings = ComposeSettings()
        StylePreset.presets.first { $0.id == "focus" }?.apply(&settings)
        XCTAssertTrue(settings.cursorSpotlight, "focus preset should enable spotlight")
        let composer = FrameComposer(events: events, settings: settings)
        let src = CIImage(color: CIColor(red: 0.3, green: 0.5, blue: 0.7))
            .cropped(to: CGRect(x: 0, y: 0, width: Self.srcW, height: Self.srcH))
        let out = composer.compose(source: src, at: 1.0)
        XCTAssertEqual(out.extent.width, composer.canvasW)
        XCTAssertEqual(out.extent.height, composer.canvasH)
        XCTAssertNotNil(composer.renderCGImage(out))
    }

    func testAnimatedBackgroundChangesOverTime() {
        let events = makeEvents()
        var settings = ComposeSettings()
        settings.background = .animated("nebula")
        settings.showWatermark = false
        let composer = FrameComposer(events: events, settings: settings)
        let src = CIImage(color: CIColor(red: 0.5, green: 0.5, blue: 0.5))
            .cropped(to: CGRect(x: 0, y: 0, width: Self.srcW, height: Self.srcH))
        // Sample a background pixel (corner, outside the video) at two times.
        let ctx = CIContext()
        func cornerPixel(_ t: Double) -> [UInt8] {
            let out = composer.compose(source: src, at: t)
            var px = [UInt8](repeating: 0, count: 4)
            ctx.render(out, toBitmap: &px, rowBytes: 4,
                       bounds: CGRect(x: 2, y: 2, width: 1, height: 1),
                       format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
            return px
        }
        let a = cornerPixel(0.0)
        let b = cornerPixel(2.5)
        XCTAssertNotEqual(a, b, "animated background should differ between two times")
    }

    func testKeystrokeOverlayCompose() {
        var events = makeEvents()
        events.keystrokes = [KeyEvent(t: 0.5, text: "⌘C"), KeyEvent(t: 1.0, text: "⇧A")]
        var settings = ComposeSettings()
        settings.showWatermark = false
        let composer = FrameComposer(events: events, settings: settings)
        let src = CIImage(color: CIColor(red: 0.2, green: 0.2, blue: 0.2))
            .cropped(to: CGRect(x: 0, y: 0, width: Self.srcW, height: Self.srcH))
        // Compose at a time shortly after a keystroke; should render without error.
        let out = composer.compose(source: src, at: 1.05)
        XCTAssertEqual(out.extent.width, composer.canvasW)
        XCTAssertNotNil(composer.renderCGImage(out))
    }

    // NOTE: Background music is not unit-tested here. Loading any audio asset
    // (AVURLAsset over a sound file) blocks indefinitely in this headless test
    // runner because AVFoundation's audio loading waits on a system audio
    // service that isn't available without a session. The feature is exercised
    // manually with a real music file on a real Mac; the compositing/trim/camera
    // paths above cover everything else in the render pipeline.

    func testCameraPiPCompose() {
        let events = makeEvents()
        var settings = ComposeSettings()
        settings.cameraEnabled = true
        settings.cameraShape = .circle
        settings.showWatermark = false
        let composer = FrameComposer(events: events, settings: settings)
        let screen = CIImage(color: CIColor(red: 0.2, green: 0.2, blue: 0.2))
            .cropped(to: CGRect(x: 0, y: 0, width: Self.srcW, height: Self.srcH))
        let camera = CIImage(color: CIColor(red: 0.9, green: 0.3, blue: 0.3))
            .cropped(to: CGRect(x: 0, y: 0, width: 640, height: 480))
        let out = composer.compose(source: screen, camera: camera, at: 0.5)
        XCTAssertEqual(out.extent.width, composer.canvasW)
        // The PiP corner should now contain camera color, not the screen gray.
        let ctx = CIContext()
        var px = [UInt8](repeating: 0, count: 4)
        let p = composer.pipRectForTesting
        ctx.render(out, toBitmap: &px, rowBytes: 4,
                   bounds: CGRect(x: p.midX, y: p.midY, width: 1, height: 1),
                   format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        XCTAssertGreaterThan(px[0], px[2], "PiP center should be reddish (camera), not gray")
    }

    func testMultiClipExportWithCamera() async throws {
        let (session, tmp) = try makeSession()
        defer { try? FileManager.default.removeItem(at: tmp) }

        try await makeSyntheticVideo(at: session.videoURL)
        // A synthetic camera movie of the same length.
        try await makeSyntheticVideo(at: session.cameraURL)
        let events = makeEvents()
        try JSONEncoder().encode(events).write(to: session.eventsURL)

        var settings = ComposeSettings()
        settings.resolutionCap = 800
        settings.cameraEnabled = true
        let composer = FrameComposer(events: events, settings: settings)

        let built = try await ClipCompositionBuilder.build(
            asset: AVURLAsset(url: session.videoURL),
            keptRanges: [KeptRange(start: 0, end: 3)], fullDuration: Self.duration,
            cameraAsset: AVURLAsset(url: session.cameraURL), cameraDelay: 0)
        XCTAssertNotNil(built.cameraTrackID, "camera track should be added")

        let outURL = tmp.appendingPathComponent("out.mp4")
        try await ExportRenderer().export(composition: built.composition, clipMap: built.clipMap,
                                          composer: composer, options: ExportOptions(),
                                          cameraTrackID: built.cameraTrackID, to: outURL) { _ in }
        XCTAssertTrue(FileManager.default.fileExists(atPath: outURL.path))
        let dur = try await AVURLAsset(url: outURL).load(.duration).seconds
        XCTAssertEqual(dur, 3.0, accuracy: 0.2)
    }

    func testWindowFrameCompose() {
        let events = makeEvents()
        var settings = ComposeSettings()
        settings.windowFrame = .browser
        let composer = FrameComposer(events: events, settings: settings)
        // Video sits below the title bar, so it is shorter than the window.
        XCTAssertLessThan(composer.videoRect.height, composer.canvasH)
        let src = CIImage(color: CIColor(red: 0.4, green: 0.4, blue: 0.4))
            .cropped(to: CGRect(x: 0, y: 0, width: Self.srcW, height: Self.srcH))
        let out = composer.compose(source: src, at: 0.5)
        XCTAssertEqual(out.extent.width, composer.canvasW)
        XCTAssertNotNil(composer.renderCGImage(out))
    }

    func testCapturedCursorShapesCompose() throws {
        let (session, tmp) = try makeSession()
        defer { try? FileManager.default.removeItem(at: tmp) }

        // Write a tiny cursor PNG.
        let cursorsDir = tmp.appendingPathComponent("cursors", isDirectory: true)
        try FileManager.default.createDirectory(at: cursorsDir, withIntermediateDirectories: true)
        let png = cursorsDir.appendingPathComponent("0.png")
        let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = CGContext(data: nil, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 0,
                            space: srgb, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(CGColor(colorSpace: srgb, components: [1, 0, 0, 1])!)
        ctx.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
        let cg = ctx.makeImage()!
        let dest = CGImageDestinationCreateWithURL(png as CFURL, "public.png" as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, cg, nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))

        var events = makeEvents()
        events.cursorShapes = [CursorShape(file: "cursors/0.png", pxW: 16, pxH: 16,
                                           ptW: 16, ptH: 16, hotX: 0, hotY: 0)]
        events.cursorTrack = [CursorSample(t: 0, shape: 0)]

        var settings = ComposeSettings()
        settings.showWatermark = false
        let composer = FrameComposer(events: events, settings: settings, sourceFolder: tmp)
        let src = CIImage(color: CIColor(red: 0.2, green: 0.2, blue: 0.2))
            .cropped(to: CGRect(x: 0, y: 0, width: Self.srcW, height: Self.srcH))
        let out = composer.compose(source: src, at: 0.5)
        XCTAssertNotNil(composer.renderCGImage(out), "compose with a captured cursor should render")
    }

    func testVerticalCanvasKeepsSourceAspect() {
        let events = makeEvents()
        var settings = ComposeSettings()
        settings.aspect = .vertical
        settings.resolutionCap = 1920
        let composer = FrameComposer(events: events, settings: settings)

        // Canvas is 9:16 (allow rounding to even pixels).
        XCTAssertEqual(Double(composer.canvasW / composer.canvasH), 9.0 / 16.0, accuracy: 0.01)
        XCTAssertLessThanOrEqual(max(composer.canvasW, composer.canvasH), 1920)
        // The video inside keeps the source aspect ratio (no cropping/stretching).
        XCTAssertEqual(Double(composer.videoRect.width / composer.videoRect.height),
                       Double(Self.srcW) / Double(Self.srcH), accuracy: 0.01)
        // And fits inside the canvas.
        XCTAssertTrue(composer.canvasRect.contains(composer.videoRect.insetBy(dx: -0.5, dy: -0.5).intersection(composer.canvasRect)))
    }

    // MARK: - Clip map

    func testIdleTrimmerCutsPauses() {
        // Activity 0–1s, then a 3s idle pause, then activity 4–5s.
        var samples: [MouseSample] = []
        for i in 0...20 {
            let t = Double(i) * 0.05                    // 0–1s moving
            samples.append(MouseSample(t: t, x: 100 + Double(i) * 20, y: 300))
        }
        for i in 0...20 {                                // 1–4s: parked (idle)
            samples.append(MouseSample(t: 1.0 + Double(i) * 0.15, x: 500, y: 300))
        }
        for i in 0...20 {
            let t = 4.0 + Double(i) * 0.05               // 4–5s moving again
            samples.append(MouseSample(t: t, x: 100 + Double(i) * 20, y: 600))
        }
        let events = EventsFile(
            meta: SessionMeta(pixelWidth: Self.srcW, pixelHeight: Self.srcH,
                              scale: 2.0, duration: 5.0, createdAt: Date()),
            samples: samples, clicks: [])

        let ranges = IdleTrimmer.activeRanges(events: events, minPause: 1.2, padding: 0.2)
        XCTAssertEqual(ranges.count, 2, "the middle idle pause should split into two kept ranges")
        // Total kept duration should be well under the full 5s (the pause is cut).
        let kept = ranges.reduce(0) { $0 + $1.duration }
        XCTAssertLessThan(kept, 3.5, "idle time should be removed")
        XCTAssertGreaterThan(kept, 1.5, "active time should be preserved")
    }

    func testClipMapMapping() {
        // Keep [0,1] and [2,3]; the middle second is cut. Output = 2 s.
        let ranges = [KeptRange(start: 0, end: 1), KeptRange(start: 2, end: 3)]
        let map = ClipMap(ranges: ranges, fullDuration: 3)
        XCTAssertEqual(map.outputDuration, 2.0, accuracy: 0.001)
        XCTAssertEqual(map.sourceTime(forOutput: 0.5), 0.5, accuracy: 0.001)
        // Output 1.5s falls in the second clip → source 2.5s (the cut is skipped).
        XCTAssertEqual(map.sourceTime(forOutput: 1.5), 2.5, accuracy: 0.001)
        XCTAssertNil(map.outputTime(forSource: 1.5), "cut-out source time has no output time")
        XCTAssertEqual(map.outputTime(forSource: 2.5) ?? -1, 1.5, accuracy: 0.001)
    }

    func testClipSpeedMapping() {
        // One clip 0–4s at 2× → output 2s; source advances twice as fast.
        let map = ClipMap(ranges: [KeptRange(start: 0, end: 4, speed: 2.0)], fullDuration: 4)
        XCTAssertEqual(map.outputDuration, 2.0, accuracy: 0.001)
        XCTAssertEqual(map.sourceTime(forOutput: 1.0), 2.0, accuracy: 0.001, "at 2× output 1s maps to source 2s")
        XCTAssertEqual(map.outputTime(forSource: 3.0) ?? -1, 1.5, accuracy: 0.001)
    }

    func testSpeedExportShortensDuration() async throws {
        let (session, tmp) = try makeSession()
        defer { try? FileManager.default.removeItem(at: tmp) }
        try await makeSyntheticVideo(at: session.videoURL)   // 3 s source
        let events = makeEvents()
        try JSONEncoder().encode(events).write(to: session.eventsURL)

        // Whole clip at 2× → ~1.5 s output.
        let built = try await ClipCompositionBuilder.build(
            asset: AVURLAsset(url: session.videoURL),
            keptRanges: [KeptRange(start: 0, end: 3, speed: 2.0)], fullDuration: Self.duration)
        XCTAssertEqual(built.clipMap.outputDuration, 1.5, accuracy: 0.05)

        var settings = ComposeSettings()
        settings.resolutionCap = 640
        let composer = FrameComposer(events: events, settings: settings)
        let outURL = tmp.appendingPathComponent("out.mp4")
        try await ExportRenderer().export(composition: built.composition, clipMap: built.clipMap,
                                          composer: composer, options: ExportOptions(), to: outURL) { _ in }
        let dur = try await AVURLAsset(url: outURL).load(.duration).seconds
        XCTAssertEqual(dur, 1.5, accuracy: 0.2, "2× speed should roughly halve the output")
    }

    // MARK: - Click sound

    func testClickSoundTrackInsertion() async throws {
        let (session, tmp) = try makeSession()
        defer { try? FileManager.default.removeItem(at: tmp) }
        try await makeSyntheticVideo(at: session.videoURL)

        guard let clickAsset = ClickSoundLibrary.asset else {
            XCTFail("click tick could not be generated"); return
        }
        let tickDur = try await clickAsset.load(.duration).seconds
        XCTAssertEqual(tickDur, ClickSoundLibrary.duration, accuracy: 0.02)

        // Keep [0,1] + [2,3]. Clicks: 0.5 (kept → output 0.5), 0.52 (overlaps the
        // previous tick → skipped), 1.5 (cut → dropped), 2.5 (kept → output 1.5).
        let built = try await ClipCompositionBuilder.build(
            asset: AVURLAsset(url: session.videoURL),
            keptRanges: [KeptRange(start: 0, end: 1), KeptRange(start: 2, end: 3)],
            fullDuration: Self.duration,
            clickSoundAsset: clickAsset, clickTimes: [0.5, 0.52, 1.5, 2.5])

        let audioTracks = try await built.composition.loadTracks(withMediaType: .audio)
        XCTAssertEqual(audioTracks.count, 1, "synthetic video is silent; only the tick track is added")
        let segments = (audioTracks[0].segments as? [AVCompositionTrackSegment] ?? [])
            .filter { !$0.isEmpty }
        XCTAssertEqual(segments.count, 2, "cut and overlapping clicks should not produce ticks")
        let starts = segments.map { $0.timeMapping.target.start.seconds }.sorted()
        XCTAssertEqual(starts[0], 0.5, accuracy: 0.01)
        XCTAssertEqual(starts[1], 1.5, accuracy: 0.01)

        // End-to-end: the gapped tick track must survive a real export — the
        // reader's AVAssetReaderAudioMixOutput has to accept its empty ranges.
        let events = makeEvents()
        var settings = ComposeSettings()
        settings.resolutionCap = 640
        let composer = FrameComposer(events: events, settings: settings)
        let outURL = tmp.appendingPathComponent("out.mp4")
        try await ExportRenderer().export(composition: built.composition, clipMap: built.clipMap,
                                          composer: composer, options: ExportOptions(), to: outURL) { _ in }
        let outAsset = AVURLAsset(url: outURL)
        let outAudio = try await outAsset.loadTracks(withMediaType: .audio)
        XCTAssertEqual(outAudio.count, 1, "exported MP4 should carry the mixed tick audio")
        let dur = try await outAsset.load(.duration).seconds
        XCTAssertEqual(dur, 2.0, accuracy: 0.2)
    }

    func testAllSkippedClicksLeaveNoEmptyAudioTrack() async throws {
        let (session, tmp) = try makeSession()
        defer { try? FileManager.default.removeItem(at: tmp) }
        try await makeSyntheticVideo(at: session.videoURL)
        guard let clickAsset = ClickSoundLibrary.asset else {
            XCTFail("click tick could not be generated"); return
        }

        // Only [2,3] is kept; the sole click (0.5) falls in the cut. A leftover
        // zero-segment tick track would be the composition's ONLY audio track,
        // which kills AVAssetReaderAudioMixOutput (-11800/-12710) at export.
        let built = try await ClipCompositionBuilder.build(
            asset: AVURLAsset(url: session.videoURL),
            keptRanges: [KeptRange(start: 2, end: 3)], fullDuration: Self.duration,
            clickSoundAsset: clickAsset, clickTimes: [0.5])
        let audioTracks = try await built.composition.loadTracks(withMediaType: .audio)
        XCTAssertTrue(audioTracks.isEmpty, "an all-skipped tick track must be removed")

        // And the export must succeed without any audio track.
        let events = makeEvents()
        var settings = ComposeSettings()
        settings.resolutionCap = 640
        let composer = FrameComposer(events: events, settings: settings)
        let outURL = tmp.appendingPathComponent("out.mp4")
        try await ExportRenderer().export(composition: built.composition, clipMap: built.clipMap,
                                          composer: composer, options: ExportOptions(), to: outURL) { _ in }
        XCTAssertTrue(FileManager.default.fileExists(atPath: outURL.path))
    }

    // MARK: - Cursor halo

    func testCursorHaloTintsAroundCursor() {
        let events = makeEvents()
        var base = ComposeSettings()
        base.resolutionCap = 800
        base.hideCursor = true          // isolate the halo from the arrow bitmap
        base.cursorSmoothing = 0        // raw samples → predictable position
        base.zoom.enabled = false       // z = 1, viewOrigin = (0,0)
        var haloOn = base
        haloOn.cursorHalo = true

        let src = CIImage(color: CIColor(red: 0.3, green: 0.3, blue: 0.3))
            .cropped(to: CGRect(x: 0, y: 0, width: Self.srcW, height: Self.srcH))
        let ctx = CIContext()
        func pixel(_ settings: ComposeSettings, t: Double) -> (r: Double, g: Double, b: Double) {
            let composer = FrameComposer(events: events, settings: settings)
            // Same source-px → canvas mapping as FrameComposer.toCanvas at z=1.
            let x = 200.0 + (Double(Self.srcW) - 400.0) * (t / Self.duration)
            let y = Double(Self.srcH) / 2 + 80 * sin(t * 2)
            let fit = composer.videoRect.width / CGFloat(Self.srcW)
            let cx = composer.videoRect.minX + CGFloat(x) * fit
            let cy = composer.videoRect.minY + CGFloat(Double(Self.srcH) - y) * fit
            let out = composer.compose(source: src, at: t)
            var px = [UInt8](repeating: 0, count: 4)
            ctx.render(out, toBitmap: &px, rowBytes: 4,
                       bounds: CGRect(x: cx, y: cy, width: 1, height: 1),
                       format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
            return (Double(px[0]), Double(px[1]), Double(px[2]))
        }

        // Away from any click: halo adds a yellow tint (red up, blue nearly flat).
        let off = pixel(base, t: 0.3)
        let on = pixel(haloOn, t: 0.3)
        XCTAssertGreaterThan(on.r, off.r + 15, "halo should brighten red at the cursor")
        XCTAssertGreaterThan(on.g, off.g + 10, "halo should brighten green at the cursor")
        XCTAssertLessThan(abs(on.b - off.b), 15, "halo should barely touch blue (yellow tint)")

        // At the click peak (click at 0.8 + half of the 0.32 s window) the disc
        // warms toward orange: green gains less relative to red than at rest.
        let rest = pixel(haloOn, t: 0.3)
        let peak = pixel(haloOn, t: 0.96)
        let restRatio = (rest.g - off.g) / max(1, rest.r - off.r)
        let offPeak = pixel(base, t: 0.96)
        let peakRatio = (peak.g - offPeak.g) / max(1, peak.r - offPeak.r)
        XCTAssertLessThan(peakRatio, restRatio - 0.05,
                          "a fresh click should shift the halo toward orange")
    }

    // MARK: - Export

    private func buildComposition(_ session: RecordingSession, ranges: [KeptRange], full: Double)
        async throws -> ClipCompositionBuilder.Built {
        try await ClipCompositionBuilder.build(asset: AVURLAsset(url: session.videoURL),
                                               keptRanges: ranges, fullDuration: full)
    }

    func testEndToEndExportWithMultiClip() async throws {
        let (session, tmp) = try makeSession()
        defer { try? FileManager.default.removeItem(at: tmp) }

        try await makeSyntheticVideo(at: session.videoURL)
        let events = makeEvents()
        try JSONEncoder().encode(events).write(to: session.eventsURL)

        var settings = ComposeSettings()
        settings.resolutionCap = 960
        settings.showWatermark = true
        let composer = FrameComposer(events: events, settings: settings)

        // Keep [0,1] and [2,3], cutting out the middle second → 2 s output.
        let built = try await buildComposition(session,
            ranges: [KeptRange(start: 0, end: 1), KeptRange(start: 2, end: 3)], full: Self.duration)

        var options = ExportOptions()
        options.fps = 30
        let outURL = tmp.appendingPathComponent("out.mp4")
        try await ExportRenderer().export(composition: built.composition, clipMap: built.clipMap,
                                          composer: composer, options: options, to: outURL) { _ in }

        let asset = AVURLAsset(url: outURL)
        let size = try await asset.loadTracks(withMediaType: .video).first!.load(.naturalSize)
        XCTAssertEqual(Int(size.width), 960)
        XCTAssertEqual(Int(size.height), 540)
        let dur = try await asset.load(.duration).seconds
        XCTAssertEqual(dur, 2.0, accuracy: 0.2, "multi-clip export should skip the cut section")
    }

    func testGifExport() async throws {
        let (session, tmp) = try makeSession()
        defer { try? FileManager.default.removeItem(at: tmp) }

        try await makeSyntheticVideo(at: session.videoURL)
        let events = makeEvents()
        try JSONEncoder().encode(events).write(to: session.eventsURL)

        var settings = ComposeSettings()
        settings.resolutionCap = 600
        settings.showWatermark = true
        let composer = FrameComposer(events: events, settings: settings)

        let built = try await buildComposition(session,
            ranges: [KeptRange(start: 0, end: 2)], full: Self.duration)
        let outURL = tmp.appendingPathComponent("out.gif")
        try await GifRenderer().export(composition: built.composition, clipMap: built.clipMap,
                                       composer: composer, fps: 15, to: outURL) { _ in }

        XCTAssertTrue(FileManager.default.fileExists(atPath: outURL.path))
        let src = CGImageSourceCreateWithURL(outURL as CFURL, nil)
        XCTAssertNotNil(src)
        XCTAssertGreaterThan(CGImageSourceGetCount(src!), 5, "GIF should have multiple frames")
    }

    /// Static-screen fix: sparse source frames must still produce a full-length
    /// export driven by the fixed grid, even through the composition.
    func testSparseSourceProducesFullLengthExport() async throws {
        let (session, tmp) = try makeSession()
        defer { try? FileManager.default.removeItem(at: tmp) }

        try await makeSyntheticVideo(at: session.videoURL, sparse: true)
        let events = makeEvents(duration: 4.0)
        try JSONEncoder().encode(events).write(to: session.eventsURL)

        var settings = ComposeSettings()
        settings.resolutionCap = 640
        let composer = FrameComposer(events: events, settings: settings)

        let built = try await buildComposition(session,
            ranges: [KeptRange(start: 0, end: 4.0)], full: 4.0)
        let outURL = tmp.appendingPathComponent("out.mp4")
        try await ExportRenderer().export(composition: built.composition, clipMap: built.clipMap,
                                          composer: composer, options: ExportOptions(), to: outURL) { _ in }

        let asset = AVURLAsset(url: outURL)
        let dur = try await asset.load(.duration).seconds
        XCTAssertEqual(dur, 4.0, accuracy: 0.2,
                       "export must cover the whole session, including the static tail")
    }
}
