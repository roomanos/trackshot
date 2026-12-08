import XCTest
import AVFoundation
import CoreImage
@testable import TrackShot

/// A phone held upright records SIDEWAYS pixels (e.g. 1920×1080) plus a
/// `preferredTransform` that tells players to turn them 90°. AVAssetReader and
/// custom compositors never apply that transform, so the pipeline has to — or
/// an imported portrait clip shows up rotated inside a landscape box.
final class RotatedSourceTests: XCTestCase {

    // iPhone-portrait: rotate 90° clockwise. For raw height H the translation
    // brings the turned frame back into the positive quadrant.
    private func portraitTransform(rawHeight: CGFloat) -> CGAffineTransform {
        CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: rawHeight, ty: 0)
    }

    // MARK: - Pure orientation helper

    /// Raw frame: red top-left quadrant on blue. After the 90° CW turn the red
    /// quadrant must sit at the TOP-RIGHT of the (now portrait) image.
    func testUprightTurnsSidewaysFrameIntoPortrait() throws {
        let rawW: CGFloat = 400, rawH: CGFloat = 200
        let blue = CIImage(color: CIColor(red: 0, green: 0, blue: 1))
            .cropped(to: CGRect(x: 0, y: 0, width: rawW, height: rawH))
        // Core Image is bottom-left origin: the TOP-left quadrant starts at y = rawH/2.
        let red = CIImage(color: CIColor(red: 1, green: 0, blue: 0))
            .cropped(to: CGRect(x: 0, y: rawH / 2, width: rawW / 2, height: rawH / 2))
        let raw = red.composited(over: blue)

        let turned = SourceOrientation.upright(raw, by: portraitTransform(rawHeight: rawH))

        XCTAssertEqual(turned.extent, CGRect(x: 0, y: 0, width: rawH, height: rawW),
                       "portrait result must start at the origin with swapped sides")

        let ctx = CIContext()
        func rgba(atX x: CGFloat, topY: CGFloat) -> [UInt8] {
            var px = [UInt8](repeating: 0, count: 4)
            // topY is measured from the top; Core Image counts from the bottom.
            ctx.render(turned, toBitmap: &px, rowBytes: 4,
                       bounds: CGRect(x: x, y: turned.extent.height - topY - 1, width: 1, height: 1),
                       format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
            return px
        }
        let topRight = rgba(atX: rawH - 20, topY: 20)
        XCTAssertGreaterThan(topRight[0], 200, "top-right should be the red quadrant")
        XCTAssertLessThan(topRight[2], 60)
        for (name, p) in [("top-left", rgba(atX: 20, topY: 20)),
                          ("bottom-left", rgba(atX: 20, topY: rawW - 20)),
                          ("bottom-right", rgba(atX: rawH - 20, topY: rawW - 20))] {
            XCTAssertGreaterThan(p[2], 200, "\(name) should be blue")
            XCTAssertLessThan(p[0], 60, "\(name) must not be red")
        }
    }

    func testUprightIsANoOpForIdentity() {
        let img = CIImage(color: .red).cropped(to: CGRect(x: 0, y: 0, width: 64, height: 32))
        XCTAssertEqual(SourceOrientation.upright(img, by: .identity).extent, img.extent)
    }

    // MARK: - End to end: import → compose → export

    /// Writes a 640×360 clip (red top-left quadrant on blue) tagged with an
    /// iPhone-portrait transform, so it is displayed as 360×640.
    private func makeSidewaysPhoneClip(at url: URL) async throws {
        let W = 640, H = 360, fps = 30.0
        try? FileManager.default.removeItem(at: url)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: W, AVVideoHeightKey: H])
        input.transform = portraitTransform(rawHeight: CGFloat(H))
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: W, kCVPixelBufferHeightKey as String: H])
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        for i in 0..<Int(1.5 * fps) {
            while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 2_000_000) }
            var pb: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &pb)
            let buf = try XCTUnwrap(pb)
            CVPixelBufferLockBaseAddress(buf, [])
            let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(buf)).assumingMemoryBound(to: UInt8.self)
            let rowBytes = CVPixelBufferGetBytesPerRow(buf)
            for y in 0..<H {
                for x in 0..<W {
                    let red = x < W / 2 && y < H / 2          // y = 0 is the TOP row
                    let p = base + y * rowBytes + x * 4        // BGRA
                    p[0] = red ? 0 : 255; p[1] = 0; p[2] = red ? 255 : 0; p[3] = 255
                }
            }
            CVPixelBufferUnlockBaseAddress(buf, [])
            XCTAssertTrue(adaptor.append(buf, withPresentationTime:
                CMTime(seconds: Double(i) / fps, preferredTimescale: 600)))
        }
        input.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed)
    }

    /// Samples a decoded frame at fractional positions (fy: 0 = top).
    private func sampler(for cg: CGImage) -> (_ fx: Double, _ fy: Double) -> (r: Int, g: Int, b: Int) {
        var data = [UInt8](repeating: 0, count: cg.width * cg.height * 4)
        let bitmap = CGContext(data: &data, width: cg.width, height: cg.height, bitsPerComponent: 8,
                               bytesPerRow: cg.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                               bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        bitmap.draw(cg, in: CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
        let w = cg.width, h = cg.height
        return { fx, fy in
            let i = (Int(Double(h) * fy) * w + Int(Double(w) * fx)) * 4
            return (Int(data[i]), Int(data[i + 1]), Int(data[i + 2]))
        }
    }

    /// The live preview path: AVPlayer → PiPVideoCompositor (a custom compositor
    /// that is handed RAW pixels) must also come out upright.
    func testPreviewCompositorShowsPortraitPhoneClipUpright() async throws {
        let src = FileManager.default.temporaryDirectory
            .appendingPathComponent("phone-prev-\(UUID().uuidString).mov")
        try await makeSidewaysPhoneClip(at: src)
        defer { try? FileManager.default.removeItem(at: src) }
        let session = try await RecordingSession.importVideo(from: src)
        defer { session.delete() }
        let events = try session.loadEvents()

        let built = try await ClipCompositionBuilder.build(
            asset: AVURLAsset(url: session.videoURL),
            keptRanges: [KeptRange(start: 0, end: events.meta.duration)],
            fullDuration: events.meta.duration)
        var settings = ComposeSettings()
        settings.background = BackgroundChoice.none
        let ctx = CIContext()
        let composer = FrameComposer(events: events, settings: settings, ciContext: ctx)

        // Same wiring as EditorView's preview rebuild.
        let vidComp = AVMutableVideoComposition()
        vidComp.customVideoCompositorClass = PiPVideoCompositor.self
        vidComp.renderSize = CGSize(width: composer.canvasW, height: composer.canvasH)
        vidComp.frameDuration = CMTime(value: 1, timescale: 30)
        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = CMTimeRange(start: .zero, duration: built.composition.duration)
        let screen = try XCTUnwrap(built.composition.track(withTrackID: built.screenTrackID))
        instruction.layerInstructions = [AVMutableVideoCompositionLayerInstruction(assetTrack: screen)]
        vidComp.instructions = [instruction]
        PiPVideoCompositor.setConfig(.init(
            composer: composer, clipMap: built.clipMap,
            screenTrackID: built.screenTrackID, cameraTrackID: built.cameraTrackID,
            ciContext: ctx, screenTransform: built.screenTransform))

        let gen = AVAssetImageGenerator(asset: built.composition)
        gen.videoComposition = vidComp
        let (cg, _) = try await gen.image(at: CMTime(seconds: 0.5, preferredTimescale: 600))
        XCTAssertGreaterThan(cg.height, cg.width, "preview of a portrait clip must be portrait")

        let rgb = sampler(for: cg)
        let topRight = rgb(0.75, 0.12)
        XCTAssertGreaterThan(topRight.r, 150, "top-right should be red, got \(topRight)")
        XCTAssertLessThan(topRight.b, 110)
        for (name, p) in [("top-left", rgb(0.25, 0.12)), ("bottom-left", rgb(0.25, 0.88)),
                          ("bottom-right", rgb(0.75, 0.88))] {
            XCTAssertGreaterThan(p.b, 150, "\(name) should be blue, got \(p)")
            XCTAssertLessThan(p.r, 110, "\(name) must not be red")
        }
    }

    func testImportedPortraitPhoneClipExportsUpright() async throws {
        let src = FileManager.default.temporaryDirectory
            .appendingPathComponent("phone-src-\(UUID().uuidString).mov")
        try await makeSidewaysPhoneClip(at: src)
        defer { try? FileManager.default.removeItem(at: src) }

        let session = try await RecordingSession.importVideo(from: src)
        defer { session.delete() }
        let events = try session.loadEvents()
        XCTAssertEqual(events.meta.pixelWidth, 360)
        XCTAssertEqual(events.meta.pixelHeight, 640)

        let built = try await ClipCompositionBuilder.build(
            asset: AVURLAsset(url: session.videoURL),
            keptRanges: [KeptRange(start: 0, end: events.meta.duration)],
            fullDuration: events.meta.duration)
        XCTAssertFalse(built.screenTransform.isIdentity,
                       "the clip's rotation must reach the renderers")

        var settings = ComposeSettings()
        settings.background = BackgroundChoice.none   // bare video, edge to edge
        let composer = FrameComposer(events: events, settings: settings)

        let out = FileManager.default.temporaryDirectory
            .appendingPathComponent("phone-out-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: out) }
        var options = ExportOptions()
        options.fps = 30
        try await ExportRenderer().export(
            composition: built.composition, clipMap: built.clipMap, composer: composer,
            options: options, screenTransform: built.screenTransform, to: out) { _ in }

        let gen = AVAssetImageGenerator(asset: AVURLAsset(url: out))
        gen.appliesPreferredTrackTransform = true
        let (cg, _) = try await gen.image(at: CMTime(seconds: 0.5, preferredTimescale: 600))
        XCTAssertGreaterThan(cg.height, cg.width, "export of a portrait clip must be portrait")

        var data = [UInt8](repeating: 0, count: cg.width * cg.height * 4)
        let bitmap = CGContext(data: &data, width: cg.width, height: cg.height, bitsPerComponent: 8,
                               bytesPerRow: cg.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                               bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        bitmap.draw(cg, in: CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
        func rgb(_ fx: Double, _ fy: Double) -> (r: Int, g: Int, b: Int) {   // fy: 0 = top
            let x = Int(Double(cg.width) * fx), y = Int(Double(cg.height) * fy)
            let i = (y * cg.width + x) * 4
            return (Int(data[i]), Int(data[i + 1]), Int(data[i + 2]))
        }
        // The raw top-left red quadrant lands top-RIGHT once turned upright.
        let topRight = rgb(0.75, 0.12)
        XCTAssertGreaterThan(topRight.r, 150, "top-right should be red, got \(topRight)")
        XCTAssertLessThan(topRight.b, 110)
        for (name, p) in [("top-left", rgb(0.25, 0.12)), ("bottom-left", rgb(0.25, 0.88)),
                          ("bottom-right", rgb(0.75, 0.88))] {
            XCTAssertGreaterThan(p.b, 150, "\(name) should be blue, got \(p)")
            XCTAssertLessThan(p.r, 110, "\(name) must not be red")
        }
    }
}
