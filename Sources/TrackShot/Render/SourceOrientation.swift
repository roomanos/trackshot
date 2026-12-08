import CoreImage
import CoreGraphics

/// Turns a decoded frame upright using its track's `preferredTransform`.
///
/// A phone held upright records SIDEWAYS pixels (e.g. 1920×1080) and stores the
/// rotation as track metadata. QuickTime/Photos honour it, but neither
/// `AVAssetReader` nor a custom `AVVideoCompositing` ever applies it — they hand
/// over the raw pixels. Every place that decodes the screen track therefore has
/// to run its frames through here, or an imported portrait clip is drawn rotated
/// inside a landscape box. Screen recordings carry the identity transform, so
/// for them this is a no-op.
enum SourceOrientation {

    /// - Parameter transform: the source track's `preferredTransform`
    ///   (AVFoundation convention: top-left origin, y down).
    /// - Returns: the frame turned upright, its extent starting at (0, 0) with
    ///   the *displayed* width/height — the size `RecordingSession.importVideo`
    ///   stored in `events.meta`.
    static func upright(_ image: CIImage, by transform: CGAffineTransform) -> CIImage {
        guard !transform.isIdentity else { return image }
        // Core Image is bottom-left origin, so conjugate the linear part with a
        // vertical flip (which negates b and c). The translation is dropped and
        // recomputed from the result's extent: files differ in how they encode it.
        let linear = CGAffineTransform(a: transform.a, b: -transform.b,
                                       c: -transform.c, d: transform.d,
                                       tx: 0, ty: 0)
        let turned = image.transformed(by: linear)
        let e = turned.extent
        return turned.transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY))
    }
}
