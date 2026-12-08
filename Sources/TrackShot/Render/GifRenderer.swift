import AVFoundation
import CoreImage
import ImageIO
import UniformTypeIdentifiers

/// Renders a composed recording to an animated GIF, reusing the same fixed
/// time-grid approach as ExportRenderer (so static screen stretches stay
/// smooth) but writing frames to a CGImageDestination instead of a movie.
///
/// GIFs are palette-limited and grow fast, so this runs at a lower frame rate
/// and downscaled resolution than MP4 export.
final class GifRenderer {

    private let lock = NSLock()
    private var cancelled = false
    private var lastReportedProgress = -1.0
    func cancel() { lock.lock(); cancelled = true; lock.unlock() }
    private var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }

    /// composer should already be built at a GIF-appropriate resolution.
    func export(composition: AVMutableComposition,
                clipMap: ClipMap,
                composer: FrameComposer,
                fps: Int,
                cameraTrackID: CMPersistentTrackID? = nil,
                screenTransform: CGAffineTransform = .identity,
                to outputURL: URL,
                progress: @escaping (Double) -> Void) async throws {

        let gifFPS = max(8, min(24, fps))
        let videoTracks = try await composition.loadTracks(withMediaType: .video)
        guard let track = videoTracks.first(where: { $0.trackID != cameraTrackID }) ?? videoTracks.first else {
            throw Self.error(30, "No video track found.")
        }
        let cameraTrack = cameraTrackID.flatMap { id in videoTracks.first { $0.trackID == id } }
        let outputDuration = clipMap.outputDuration

        // Output-time ranges where the camera track is empty; draw no PiP there
        // (matches the live preview) instead of freezing the last webcam frame.
        var cameraEmptyRanges: [CMTimeRange] = []
        for seg in (cameraTrack?.segments ?? []) where seg.isEmpty {
            cameraEmptyRanges.append(seg.timeMapping.target)
        }
        func cameraCovered(_ t: Double) -> Bool {
            let ct = CMTime(seconds: t, preferredTimescale: 600)
            return !cameraEmptyRanges.contains { $0.containsTime(ct) }
        }

        // Native biplanar 4:2:0 like the MP4 exporter: no GPU pixel-transfer
        // stage, a fraction of the decode bandwidth.
        let reader = try AVAssetReader(asset: composition)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        ])
        output.alwaysCopiesSampleData = false
        reader.add(output)
        var cameraOutput: AVAssetReaderTrackOutput?
        if let cameraTrack {
            let o = AVAssetReaderTrackOutput(track: cameraTrack, outputSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
            ])
            o.alwaysCopiesSampleData = false
            reader.add(o)
            cameraOutput = o
        }
        guard reader.startReading() else {
            throw reader.error ?? Self.error(31, "Could not read the recording.")
        }

        try? FileManager.default.removeItem(at: outputURL)
        let frameCount = max(1, Int(outputDuration * Double(gifFPS)))
        guard let dest = CGImageDestinationCreateWithURL(
            outputURL as CFURL, UTType.gif.identifier as CFString, frameCount, nil) else {
            throw Self.error(32, "Could not create the GIF file.")
        }
        CGImageDestinationSetProperties(dest, [
            kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]
        ] as CFDictionary)

        let delay = 1.0 / Double(gifFPS)
        var current: CIImage?
        var pending: (image: CIImage, pts: CMTime)?
        var sourceExhausted = false
        var cameraCurrent: CIImage?
        var cameraPending: (image: CIImage, pts: CMTime)?
        var cameraExhausted = false
        var index = 0

        while true {
            if isCancelled {
                reader.cancelReading()
                throw CancellationError()
            }
            let tOut = Double(index) / Double(gifFPS)
            if tOut >= outputDuration { break }

            // Advance composition frames (output time) up to tOut.
            while !sourceExhausted {
                if let p = pending {
                    if p.pts.seconds <= tOut { current = p.image; pending = nil } else { break }
                }
                if pending == nil {
                    guard let sample = output.copyNextSampleBuffer() else {
                        if reader.status == .failed {
                            throw reader.error ?? Self.error(33, "The recording could not be fully read.")
                        }
                        sourceExhausted = true
                        break
                    }
                    if let buf = CMSampleBufferGetImageBuffer(sample) {
                        // The reader hands out raw pixels; turn phone-portrait clips upright.
                        pending = (SourceOrientation.upright(CIImage(cvImageBuffer: buf), by: screenTransform),
                                   CMSampleBufferGetPresentationTimeStamp(sample))
                    }
                }
            }
            guard let frame = current ?? pending?.image else {
                throw Self.error(34, "The recording contains no video frames.")
            }

            if let cameraOutput {
                while !cameraExhausted {
                    if let p = cameraPending {
                        if p.pts.seconds <= tOut { cameraCurrent = p.image; cameraPending = nil } else { break }
                    }
                    if cameraPending == nil {
                        guard let sample = cameraOutput.copyNextSampleBuffer() else { cameraExhausted = true; break }
                        if let buf = CMSampleBufferGetImageBuffer(sample) {
                            cameraPending = (CIImage(cvImageBuffer: buf),
                                             CMSampleBufferGetPresentationTimeStamp(sample))
                        }
                    }
                }
            }

            let camImage = cameraCovered(tOut) ? cameraCurrent : nil
            let composed = composer.compose(source: frame, camera: camImage,
                                            at: clipMap.sourceTime(forOutput: tOut))
            if let cg = composer.ciContext.createCGImage(
                composed, from: composer.canvasRect,
                format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)) {
                CGImageDestinationAddImage(dest, cg, [
                    kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFUnclampedDelayTime: delay]
                ] as CFDictionary)
            }
            index += 1
            // Throttled (~1% steps) so the UI isn't updated per frame.
            let p = min(1.0, Double(index) / Double(frameCount))
            if p - lastReportedProgress >= 0.01 {
                lastReportedProgress = p
                progress(p)
            }
        }

        guard CGImageDestinationFinalize(dest) else {
            throw Self.error(35, "Could not finish writing the GIF.")
        }
        progress(1.0)
    }

    private static func error(_ code: Int, _ message: String) -> NSError {
        NSError(domain: "TrackShot", code: code, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
