import AVFoundation

/// Records the front camera to `camera.mov` on the same host clock as the screen
/// capture, so the two can be aligned in the composition. The writer is created
/// lazily from the first frame's dimensions.
final class CameraRecorder: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    private let session = AVCaptureSession()
    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?
    private var firstPTS: CMTime?
    private var outputURL: URL?
    private let queue = DispatchQueue(label: "com.trackshot.camera")

    static func requestAccess() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: .video)
        default: return false
        }
    }

    /// Starts capturing. Returns false if no camera / permission.
    func start(to url: URL) -> Bool {
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else { return false }
        session.beginConfiguration()
        session.sessionPreset = .high

        let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front)
            ?? AVCaptureDevice.default(for: .video)
        guard let device,
              let deviceInput = try? AVCaptureDeviceInput(device: device),
              session.canAddInput(deviceInput) else {
            session.commitConfiguration()
            return false
        }
        session.addInput(deviceInput)

        let output = AVCaptureVideoDataOutput()
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: queue)
        guard session.canAddOutput(output) else {
            session.commitConfiguration()
            return false
        }
        session.addOutput(output)
        session.commitConfiguration()

        outputURL = url
        try? FileManager.default.removeItem(at: url)
        session.startRunning()
        return true
    }

    /// Stops and finalizes; returns the first captured frame's host PTS.
    func stop() async -> CMTime? {
        if session.isRunning { session.stopRunning() }
        let (writer, input, first) = queue.sync { (self.writer, self.input, self.firstPTS) }
        input?.markAsFinished()
        if let writer, writer.status == .writing {
            await writer.finishWriting()
        }
        return first
    }

    // MARK: - AVCaptureVideoDataOutputSampleBufferDelegate (on `queue`)

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard CMSampleBufferDataIsReady(sampleBuffer), let url = outputURL else { return }

        if writer == nil {
            guard let fmt = CMSampleBufferGetFormatDescription(sampleBuffer) else { return }
            let dims = CMVideoFormatDescriptionGetDimensions(fmt)
            guard let w = try? AVAssetWriter(outputURL: url, fileType: .mov) else { return }
            w.movieFragmentInterval = CMTime(value: 5, timescale: 1)
            let settings: [String: Any] = [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: Int(dims.width),
                AVVideoHeightKey: Int(dims.height)
            ]
            let i = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
            i.expectsMediaDataInRealTime = true
            if w.canAdd(i) { w.add(i) }
            guard w.startWriting() else { return }
            writer = w
            input = i
        }

        guard let writer, let input, writer.status == .writing else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        if firstPTS == nil {
            firstPTS = pts
            writer.startSession(atSourceTime: pts)
        }
        if input.isReadyForMoreMediaData {
            input.append(sampleBuffer)
        }
    }
}
