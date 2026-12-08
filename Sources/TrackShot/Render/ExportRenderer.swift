import AVFoundation
import CoreImage

struct ExportOptions: Equatable {
    var fps: Int = 60
    var useHEVC = false
}

/// Reads a pre-trimmed composition (kept ranges already concatenated), runs
/// every output frame through FrameComposer, and writes an MP4 with mixed audio.
///
/// Output frames are generated on a fixed time grid (not per source frame):
/// ScreenCaptureKit only delivers frames when screen content changes, so a
/// static screen would otherwise freeze the synthetic cursor, ripples and zoom.
/// The grid re-uses the latest source frame for every tick, which keeps overlays
/// smooth and preserves the static tail of the recording. Effects are evaluated
/// in *source* time via ClipMap so cuts don't desync the camera/cursor/keys.
final class ExportRenderer {

    private let lock = NSLock()
    private var cancelled = false
    private var lastReportedProgress = -1.0
    private weak var activeVideoReader: AVAssetReader?
    private weak var activeAudioReader: AVAssetReader?
    private weak var activeWriter: AVAssetWriter?

    /// Cancel forcibly tears down the reader(s) and writer — setting a flag alone
    /// can't unblock a media loop that has stopped requesting data, or an
    /// in-flight `finishWriting()`. Cancelling the writer makes both return.
    func cancel() {
        lock.lock()
        cancelled = true
        let vr = activeVideoReader, ar = activeAudioReader, w = activeWriter
        lock.unlock()
        vr?.cancelReading()
        ar?.cancelReading()
        w?.cancelWriting()
    }
    private var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }

    private func trackForCancel(video: AVAssetReader?, audio: AVAssetReader?, writer: AVAssetWriter?) {
        lock.lock(); activeVideoReader = video; activeAudioReader = audio; activeWriter = writer; lock.unlock()
    }

    func export(composition: AVMutableComposition,
                clipMap: ClipMap,
                composer: FrameComposer,
                options: ExportOptions,
                cameraTrackID: CMPersistentTrackID? = nil,
                audioMix: AVAudioMix? = nil,
                screenTransform: CGAffineTransform = .identity,
                to outputURL: URL,
                progress: @escaping @Sendable (Double) -> Void) async throws {

        let videoTracks = try await composition.loadTracks(withMediaType: .video)
        guard let videoTrack = videoTracks.first(where: { $0.trackID != cameraTrackID }) ?? videoTracks.first else {
            throw Self.error(10, "No video track found.")
        }
        let cameraTrack = cameraTrackID.flatMap { id in videoTracks.first { $0.trackID == id } }
        let audioTracks = try await composition.loadTracks(withMediaType: .audio)
        let outputDuration = clipMap.outputDuration

        // Output-time ranges where the camera composition track is empty (webcam
        // ended before the screen, or dropped mid-recording). The live preview
        // draws no PiP there; mirror that in export instead of freezing the last
        // webcam frame.
        var cameraEmptyRanges: [CMTimeRange] = []
        for seg in (cameraTrack?.segments ?? []) where seg.isEmpty {
            cameraEmptyRanges.append(seg.timeMapping.target)
        }
        func cameraCovered(_ t: Double) -> Bool {
            let ct = CMTime(seconds: t, preferredTimescale: 600)
            return !cameraEmptyRanges.contains { $0.containsTime(ct) }
        }

        // Decode to the decoder's NATIVE biplanar 4:2:0 (Core Image takes YCbCr
        // directly). Requesting BGRA here would insert a GPU pixel-transfer
        // stage and quadruple the per-frame footprint (~31 MB vs ~12 MB at
        // Retina sizes) — at 60 fps that pressure starves the GPU, randomly
        // kills the hardware decoder (-11821/-12137) and can freeze the whole
        // machine (WindowServer shares the GPU). No copies either: frames go
        // zero-copy into Core Image, and the loop retains at most two decoded
        // frames per track, well within the decoder pool.
        let readerPixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        func makeVideoReader(startingAt t: Double) throws -> (AVAssetReader, AVAssetReaderTrackOutput, AVAssetReaderTrackOutput?) {
            let reader = try AVAssetReader(asset: composition)
            if t > 0 {
                reader.timeRange = CMTimeRange(start: CMTime(seconds: t, preferredTimescale: 600),
                                               end: composition.duration)
            }
            let vOut = AVAssetReaderTrackOutput(track: videoTrack, outputSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: readerPixelFormat
            ])
            vOut.alwaysCopiesSampleData = false
            reader.add(vOut)
            var cOut: AVAssetReaderTrackOutput?
            if let cameraTrack {
                let o = AVAssetReaderTrackOutput(track: cameraTrack, outputSettings: [
                    kCVPixelBufferPixelFormatTypeKey as String: readerPixelFormat
                ])
                o.alwaysCopiesSampleData = false
                reader.add(o)
                cOut = o
            }
            return (reader, vOut, cOut)
        }

        var (videoReader, videoOutput, cameraOutput) = try makeVideoReader(startingAt: 0)

        var audioReader: AVAssetReader?
        var audioOutput: AVAssetReaderAudioMixOutput?
        if !audioTracks.isEmpty {
            let r = try AVAssetReader(asset: composition)
            let o = AVAssetReaderAudioMixOutput(audioTracks: audioTracks,
                                                audioSettings: [AVFormatIDKey: kAudioFormatLinearPCM])
            o.audioMix = audioMix   // lowers the background-music track volume
            r.add(o)
            audioReader = r
            audioOutput = o
        }

        let outW = Int(composer.canvasW)
        let outH = Int(composer.canvasH)
        try? FileManager.default.removeItem(at: outputURL)
        let writer = try AVAssetWriter(outputURL: outputURL, fileType: .mp4)

        let useHEVC = options.useHEVC || outW > 4096 || outH > 2304
        let fps = max(10, min(60, options.fps))
        let bitrate = min(60_000_000, max(8_000_000,
            Int(Double(outW * outH * fps) * (useHEVC ? 0.05 : 0.09))))
        let videoSettings: [String: Any] = [
            AVVideoCodecKey: useHEVC ? AVVideoCodecType.hevc : AVVideoCodecType.h264,
            AVVideoWidthKey: outW,
            AVVideoHeightKey: outH,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: bitrate,
                AVVideoExpectedSourceFrameRateKey: fps,
                AVVideoMaxKeyFrameIntervalKey: fps * 2,
                // Disable B-frame reordering: at high resolution the encoder's
                // lookahead buffer deadlocks (stops requesting data after ~68
                // frames), hanging the export. No reordering = frames drain as fed.
                AVVideoAllowFrameReorderingKey: false
            ]
        ]
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        videoInput.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: videoInput,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: outW,
                kCVPixelBufferHeightKey as String: outH,
                // IOSurface-backed buffers are REQUIRED for the hardware encoder to
                // drain — without this the encoder stalls after buffering a batch of
                // frames (isReadyForMoreMediaData never returns true → export hangs).
                kCVPixelBufferIOSurfacePropertiesKey as String: [:] as CFDictionary,
                kCVPixelBufferCGImageCompatibilityKey as String: true
            ])
        writer.add(videoInput)

        var audioInput: AVAssetWriterInput?
        if audioOutput != nil {
            let a = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: 2,
                AVEncoderBitRateKey: 192_000
            ])
            a.expectsMediaDataInRealTime = false
            writer.add(a)
            audioInput = a
        }

        guard videoReader.startReading() else {
            throw videoReader.error ?? Self.error(11, "Could not read the recording.")
        }
        if let audioReader, !audioReader.startReading() {
            throw audioReader.error ?? Self.error(11, "Could not read the recording's audio.")
        }
        guard writer.startWriting() else {
            throw writer.error ?? Self.error(12, "Could not create the output file.")
        }
        writer.startSession(atSourceTime: .zero)
        // Now cancel() can forcibly abort these if the user cancels.
        trackForCancel(video: videoReader, audio: audioReader, writer: writer)
        if isCancelled { writer.cancelWriting(); throw CancellationError() }

        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)

        // MARK: Video on a fixed output-time grid.
        // Poll-based, NOT requestMediaDataWhenReady: a callback that appends many
        // frames until the input fills can then never be re-invoked — leaking the
        // continuation and hanging the export forever (observed at ~9%). Polling
        // readiness with a short await between frames is robust and cancellable.
        func bailIfCancelled() throws {
            if isCancelled {
                videoReader.cancelReading(); audioReader?.cancelReading(); writer.cancelWriting()
                throw CancellationError()
            }
        }

        // Feed audio CONCURRENTLY with video. An MP4 muxer with both a video and
        // an audio input stalls the video input if it never receives audio to
        // interleave — isReadyForMoreMediaData stays false after a batch of video
        // frames and the export hangs (observed at exactly ~68 frames / 9%).
        // Running both together lets the muxer interleave and drain.
        let audioTask: Task<Void, Error>?
        if let audioReader, let audioOutput, let audioInput {
            audioTask = Task {
                while true {
                    try bailIfCancelled()
                    while !audioInput.isReadyForMoreMediaData {
                        try bailIfCancelled()
                        try await Task.sleep(nanoseconds: 3_000_000)
                    }
                    guard let sample = audioOutput.copyNextSampleBuffer() else {
                        if audioReader.status == .failed {
                            throw Self.annotated(audioReader.error,
                                                 stage: "reading the audio", at: nil,
                                                 fallback: "The recording's audio could not be fully read.")
                        }
                        break
                    }
                    if !audioInput.append(sample) {
                        throw writer.error ?? Self.error(13, "Writing audio failed.")
                    }
                }
                audioInput.markAsFinished()
            }
        } else {
            audioTask = nil
        }

        var frameIndex = 0
        var pending: (image: CIImage, pts: CMTime)?
        var currentImage: CIImage?
        var sourceExhausted = false
        var cameraPending: (image: CIImage, pts: CMTime)?
        var cameraImage: CIImage?
        var cameraExhausted = false

        // The hardware video decoder can die transiently under full pipeline
        // load (2 decodes + Core Image + encode): AVFoundation -11821 "Cannot
        // Decode" / OSStatus -12137, at a random position, on media that reads
        // cleanly in isolation. A dead AVAssetReader cannot resume, but a fresh
        // one can pick up where it stopped — so on failure, rebuild the reader
        // from just before the current output time and carry on (bounded).
        var readerRestarts = 0
        var lastRestartAt = -1.0
        func restartVideoReader(near tOut: Double, after failure: Error?) throws {
            // Restarts that made real progress since the previous one don't
            // count against the budget — long recordings may hit several
            // transient decoder deaths. Only a position we can't get past
            // (several restarts within the same ~2s) aborts the export.
            if tOut - lastRestartAt > 2.0 { readerRestarts = 0 }
            lastRestartAt = tOut
            readerRestarts += 1
            guard readerRestarts <= 4 else {
                throw Self.annotated(failure, stage: "reading the video (after repeated recovery attempts)",
                                     at: tOut, fallback: "The recording could not be fully read.")
            }
            videoReader.cancelReading()
            let (r, vOut, cOut) = try makeVideoReader(startingAt: max(0, tOut - 0.1))
            guard r.startReading() else {
                throw Self.annotated(r.error ?? failure, stage: "reopening the video", at: tOut,
                                     fallback: "The recording could not be reopened.")
            }
            fputs("[Export] decoder died at \(String(format: "%.1f", tOut))s (\((failure as NSError?)?.code ?? 0)) — recovered with a fresh reader\n", stderr)
            videoReader = r; videoOutput = vOut; cameraOutput = cOut
            pending = nil; cameraPending = nil
            sourceExhausted = false
            cameraExhausted = cOut == nil
            trackForCancel(video: r, audio: audioReader, writer: writer)
        }

        while true {
            try bailIfCancelled()
            if writer.status == .failed { throw writer.error ?? Self.error(13, "Writing failed — the disk may be full.") }
            let tOut = Double(frameIndex) / Double(fps)
            if tOut >= outputDuration { break }

            // Wait (cooperatively) for the encoder to drain and accept more data.
            while !videoInput.isReadyForMoreMediaData {
                try bailIfCancelled()
                if writer.status == .failed { throw writer.error ?? Self.error(13, "Writing failed.") }
                try await Task.sleep(nanoseconds: 3_000_000)
            }

            // Advance the screen track to tOut (reuse the latest frame for a static screen).
            while !sourceExhausted {
                if let p = pending {
                    if p.pts.seconds <= tOut { currentImage = p.image; pending = nil } else { break }
                }
                if pending == nil {
                    guard let sample = videoOutput.copyNextSampleBuffer() else {
                        if videoReader.status == .failed {
                            try restartVideoReader(near: tOut, after: videoReader.error)
                            continue
                        }
                        sourceExhausted = true; break
                    }
                    if let buf = CMSampleBufferGetImageBuffer(sample) {
                        // The reader hands out raw pixels; turn phone-portrait clips upright.
                        pending = (SourceOrientation.upright(CIImage(cvImageBuffer: buf), by: screenTransform),
                                   CMSampleBufferGetPresentationTimeStamp(sample))
                    }
                }
            }
            guard let current = currentImage ?? pending?.image else {
                throw Self.error(15, "The recording contains no video frames.")
            }

            // Advance the camera track to tOut. (Re-binds `cameraOutput` every
            // iteration so a reader restart is picked up mid-loop.)
            while !cameraExhausted, let camOut = cameraOutput {
                if let p = cameraPending {
                    if p.pts.seconds <= tOut { cameraImage = p.image; cameraPending = nil } else { break }
                }
                if cameraPending == nil {
                    guard let sample = camOut.copyNextSampleBuffer() else {
                        if videoReader.status == .failed {
                            try restartVideoReader(near: tOut, after: videoReader.error)
                            continue
                        }
                        cameraExhausted = true; break
                    }
                    if let buf = CMSampleBufferGetImageBuffer(sample) {
                        cameraPending = (CIImage(cvImageBuffer: buf), CMSampleBufferGetPresentationTimeStamp(sample))
                    }
                }
            }

            // Effects run in source time. Drop the PiP where the camera track is empty.
            let camImg = cameraCovered(tOut) ? cameraImage : nil
            let composed = composer.compose(source: current, camera: camImg,
                                            at: clipMap.sourceTime(forOutput: tOut))
            var outBuffer: CVPixelBuffer?
            if let pool = adaptor.pixelBufferPool { CVPixelBufferPoolCreatePixelBuffer(nil, pool, &outBuffer) }
            if outBuffer == nil {
                CVPixelBufferCreate(nil, outW, outH, kCVPixelFormatType_32BGRA,
                                    [kCVPixelBufferIOSurfacePropertiesKey: [:],
                                     kCVPixelBufferCGImageCompatibilityKey: true] as CFDictionary, &outBuffer)
            }
            guard let outBuffer else { throw Self.error(16, "Could not allocate an output frame.") }
            composer.ciContext.render(composed, to: outBuffer, bounds: composer.canvasRect, colorSpace: colorSpace)
            if !adaptor.append(outBuffer, withPresentationTime: CMTime(seconds: tOut, preferredTimescale: 600)) {
                throw writer.error ?? Self.error(13, "Writing the exported video failed.")
            }
            frameIndex += 1
            // Throttled progress (~1% steps): an update per frame would spawn
            // thousands of main-actor hops and churn the UI thread.
            if outputDuration > 0 {
                let p = min(1.0, tOut / outputDuration)
                if p - lastReportedProgress >= 0.01 {
                    lastReportedProgress = p
                    progress(p)
                }
            }
            await Task.yield()   // cooperative breather at utility priority
        }
        videoInput.markAsFinished()

        // Wait for the concurrent audio feeding to finish (propagates its error).
        if let audioTask {
            do { try await audioTask.value }
            catch {
                writer.cancelWriting()
                throw error
            }
        }

        if isCancelled { writer.cancelWriting(); throw CancellationError() }
        await writer.finishWriting()
        if isCancelled || writer.status == .cancelled { throw CancellationError() }
        guard writer.status == .completed else {
            throw writer.error ?? Self.error(18, "Export did not complete.")
        }
        progress(1.0)
    }

    private static func error(_ code: Int, _ message: String) -> NSError {
        NSError(domain: "TrackShot", code: code, userInfo: [NSLocalizedDescriptionKey: message])
    }

    /// Wraps a reader/writer error with the pipeline stage (and output time) so
    /// a failure message says *where* it happened, not just "cannot decode".
    private static func annotated(_ underlying: Error?, stage: String, at t: Double?,
                                  fallback: String) -> NSError {
        guard let underlying = underlying as NSError? else { return error(14, fallback) }
        let when = t.map { String(format: " near %d:%02d", Int($0) / 60, Int($0) % 60) } ?? ""
        return NSError(domain: underlying.domain, code: underlying.code, userInfo: [
            NSLocalizedDescriptionKey:
                "\(underlying.localizedDescription) — while \(stage)\(when).",
            NSUnderlyingErrorKey: underlying,
        ])
    }
}
