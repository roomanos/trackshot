import XCTest
import CoreImage
@testable import TrackShot

/// Webcam backdrop (blur / scene) + touch-up smoke tests — headless, synthetic
/// frames. Vision won't find a person in a solid-color "webcam" frame, so
/// these exercise the empty-mask and fallback paths: the pipeline must render
/// a valid canvas frame and never crash, whatever segmentation returns.
final class CameraBackdropTests: XCTestCase {
    private func makeComposer(_ tweak: (inout ComposeSettings) -> Void) -> FrameComposer {
        var samples: [MouseSample] = []
        for i in 0...60 { samples.append(MouseSample(t: Double(i) / 20.0, x: 400, y: 300)) }
        let events = EventsFile(
            meta: SessionMeta(pixelWidth: 1280, pixelHeight: 720, scale: 1,
                              duration: 3, createdAt: Date(), cameraDelay: nil),
            samples: samples, clicks: [],
            cursorShapes: nil, cursorTrack: nil, keystrokes: nil)
        var settings = ComposeSettings()
        settings.cameraEnabled = true
        tweak(&settings)
        return FrameComposer(events: events, settings: settings)
    }

    private var sourceFrame: CIImage {
        CIImage(color: CIColor(red: 0.2, green: 0.3, blue: 0.6))
            .cropped(to: CGRect(x: 0, y: 0, width: 1280, height: 720))
    }
    private var cameraFrame: CIImage {
        CIImage(color: CIColor(red: 0.8, green: 0.6, blue: 0.5))
            .cropped(to: CGRect(x: 0, y: 0, width: 640, height: 480))
    }

    func testBlurBackdropRendersValidFrame() {
        let composer = makeComposer { $0.cameraBackdrop = .blur }
        let out = composer.compose(source: sourceFrame, camera: cameraFrame, at: 1.0)
        XCTAssertEqual(out.extent.width, composer.canvasW)
        XCTAssertEqual(out.extent.height, composer.canvasH)
        XCTAssertNotNil(composer.renderCGImage(out), "blur backdrop frame failed to render")
    }

    func testSceneBackdropRendersValidFrame() {
        let composer = makeComposer {
            $0.cameraBackdrop = .scene
            $0.cameraScene = "aurora"
        }
        let out = composer.compose(source: sourceFrame, camera: cameraFrame, at: 1.0)
        XCTAssertEqual(out.extent.width, composer.canvasW)
        XCTAssertNotNil(composer.renderCGImage(out), "scene backdrop frame failed to render")
    }

    func testUnknownSceneIdFallsBackSafely() {
        // GradientPreset.preset(id:) falls back to a built-in for unknown ids —
        // a stale edit.json must never break rendering.
        let composer = makeComposer {
            $0.cameraBackdrop = .scene
            $0.cameraScene = "no-such-scene"
        }
        let out = composer.compose(source: sourceFrame, camera: cameraFrame, at: 1.0)
        XCTAssertNotNil(composer.renderCGImage(out))
    }

    func testSequentialFramesUseMaskCache() {
        // Walk time forward like an export — exercises the segmenter's
        // sequential cache path; must stay valid across many frames.
        let composer = makeComposer { $0.cameraBackdrop = .blur }
        for i in 0..<30 {
            let t = Double(i) / 10.0
            let out = composer.compose(source: sourceFrame, camera: cameraFrame, at: t)
            XCTAssertEqual(out.extent.width, composer.canvasW, "frame \(i) wrong size")
        }
    }
}
