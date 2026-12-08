import AVFoundation
import CoreImage

/// Custom compositor for the live preview: receives the screen and (optional)
/// camera track frames and runs them through FrameComposer, so the preview
/// matches the export exactly — including the webcam picture-in-picture.
///
/// AVFoundation instantiates this class itself, so configuration is passed via
/// a shared holder (only one preview runs at a time).
final class PiPVideoCompositor: NSObject, AVVideoCompositing {

    struct Config {
        let composer: FrameComposer
        let clipMap: ClipMap
        let screenTrackID: CMPersistentTrackID
        let cameraTrackID: CMPersistentTrackID?
        let ciContext: CIContext
        /// Rotation of the source clip (portrait phone video); see `SourceOrientation`.
        var screenTransform: CGAffineTransform = .identity
    }

    private static let lock = NSLock()
    private static var _config: Config?
    static func setConfig(_ c: Config) { lock.lock(); _config = c; lock.unlock() }
    private static var config: Config? { lock.lock(); defer { lock.unlock() }; return _config }

    var sourcePixelBufferAttributes: [String: Any]? = [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
    var requiredPixelBufferAttributesForRenderContext: [String: Any] = [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]

    func renderContextChanged(_ newRenderContext: AVVideoCompositionRenderContext) {}

    func startRequest(_ request: AVAsynchronousVideoCompositionRequest) {
        guard let cfg = Self.config,
              let screenPB = request.sourceFrame(byTrackID: cfg.screenTrackID) else {
            request.finish(with: NSError(domain: "TrackShot", code: 50))
            return
        }
        let screen = SourceOrientation.upright(CIImage(cvPixelBuffer: screenPB), by: cfg.screenTransform)
        var camera: CIImage?
        if let camID = cfg.cameraTrackID, let camPB = request.sourceFrame(byTrackID: camID) {
            camera = CIImage(cvPixelBuffer: camPB)
        }
        let src = cfg.clipMap.sourceTime(forOutput: request.compositionTime.seconds)
        let out = cfg.composer.compose(source: screen, camera: camera, at: src)

        guard let dst = request.renderContext.newPixelBuffer() else {
            request.finish(with: NSError(domain: "TrackShot", code: 51))
            return
        }
        cfg.ciContext.render(out, to: dst, bounds: cfg.composer.canvasRect,
                             colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        request.finish(withComposedVideoFrame: dst)
    }
}
