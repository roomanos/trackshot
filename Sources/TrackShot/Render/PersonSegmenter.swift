import CoreImage
import Vision

/// On-device person segmentation for the webcam bubble — powers background
/// blur / scene replacement. Wraps `VNGeneratePersonSegmentationRequest`
/// (Apple Vision: free, offline, nothing leaves the Mac) with a small
/// sequential cache: preview and export walk time forward, so masks are
/// computed at ~15 Hz of source time and reused between frames instead of
/// segmenting every output frame. Thread-safe (a lock guards the request +
/// cache) because the preview compositor and export loop own separate
/// FrameComposer instances but a composer may be driven from a render queue.
final class PersonSegmenter {
    private let request: VNGeneratePersonSegmentationRequest
    private let lock = NSLock()
    private var cache: [(key: Int, mask: CIImage)] = []
    private let maxCache = 6
    /// Masks per second of source time — webcam pose changes slowly, so 15 Hz
    /// is visually indistinguishable from per-frame while cutting GPU work
    /// ~4× at 60 fps (matters: export already runs the GPU near saturation).
    private let rate = 15.0

    init() {
        let r = VNGeneratePersonSegmentationRequest()
        // .accurate gives visibly better hair/shoulder matting than .balanced.
        // Its cost is bounded by downscaling the INPUT to ~1024 px below, so
        // 4K webcams don't pay 4K segmentation prices.
        r.qualityLevel = .accurate
        r.outputPixelFormat = kCVPixelFormatType_OneComponent8
        request = r
    }

    /// A refined person-alpha matte covering `image`'s extent, or nil when
    /// segmentation fails (callers must fall back to the untouched frame).
    func mask(for image: CIImage, at t: Double) -> CIImage? {
        let key = Int(t * rate)
        lock.lock()
        defer { lock.unlock() }
        if let hit = cache.first(where: { $0.key == key }) { return hit.mask }

        let ext = image.extent
        guard ext.width > 0, ext.height > 0 else { return nil }
        // Bound the segmentation input so .accurate stays fast on any camera.
        let inScale = min(1, 1024 / ext.width)
        let segInput = inScale < 1
            ? image.transformed(by: CGAffineTransform(scaleX: inScale, y: inScale))
            : image

        let handler = VNImageRequestHandler(ciImage: segInput, options: [:])
        guard (try? handler.perform([request])) != nil,
              let buffer = request.results?.first?.pixelBuffer else { return nil }

        var mask = CIImage(cvPixelBuffer: buffer)
        let mExt = mask.extent
        guard mExt.width > 0, mExt.height > 0 else { return nil }
        // Scale the matte up to the camera frame, then refine it the way
        // premium mattes are refined:
        // 1. HARDEN — Vision's raw matte often sits below full opacity over
        //    the person (soft light, hair, fabric). Blending that directly
        //    mixes the blurred room INTO the person, rendering them soft. A
        //    steep transfer curve pushes the interior to solid white so the
        //    person stays pixel-for-pixel sharp; only a narrow edge band
        //    keeps intermediate values. The curve's midpoint sits slightly
        //    inward (0.55) so the room never halos the outline.
        // 2. FEATHER — a small blur on that hardened edge so it never looks
        //    scissor-cut, sized to stay subtle after the PiP downscale.
        mask = mask
            .transformed(by: CGAffineTransform(scaleX: ext.width / mExt.width,
                                               y: ext.height / mExt.height))
            .transformed(by: CGAffineTransform(translationX: ext.minX, y: ext.minY))
            .clampedToExtent()
            .applyingFilter("CIColorControls", parameters: [
                kCIInputBrightnessKey: -0.05,
                kCIInputContrastKey: 4.0,
            ])
            .applyingFilter("CIColorClamp", parameters: [:])
            .applyingGaussianBlur(sigma: max(1.0, ext.width / 900))
            .cropped(to: ext)

        cache.append((key, mask))
        if cache.count > maxCache { cache.removeFirst() }
        return mask
    }
}
