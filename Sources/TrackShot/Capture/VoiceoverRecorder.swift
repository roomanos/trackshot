import AVFoundation

/// Records narration from the default microphone to an AAC .m4a, and reports the host-clock time of
/// its first sample so the take can be aligned with the video that played while it was spoken.
///
/// The alignment is the whole point: the editor starts the preview with
/// `player.setRate(1, time: .invalid, atHostTime: playHost)`, so output time
/// `o0` plays at host time `playHost`, and the take's own first sample was
/// heard at `firstSampleHostTime`. `playHost − firstSampleHostTime` is then
/// exactly how far into the file the voice that matches `o0` sits — no
/// guessing at countdown lengths or player start-up latency. For that to hold
/// past the first sample, every later sample must also sit in the file at
/// its own capture time; `VoiceoverTakeWriter` fills any hole in the mic's
/// stream with silence to keep it so.
///
/// Threading: every sample buffer arrives on one serial queue (`queue`) and
/// while a take runs its file is touched only there; it is finalized after a
/// barrier on that queue. The capture session's blocking
/// `startRunning`/`stopRunning` run on a second serial queue so they never
/// stall the main thread or the sample callbacks. The few values other
/// threads read — the active take and its first-sample time — sit behind a
/// lock. `onLevel` and `onInterruption` are main-thread state: set them on
/// the main thread, and they are always called there.
///
/// A recorder can record any number of takes, one at a time. `stop()` or
/// `cancel()` may race a `start()` still in flight: whichever claims the take
/// first tears it down, and the `start()` then throws `CancellationError`
/// instead of bringing a session nobody owns to life.
final class VoiceoverRecorder: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate {

    enum RecorderError: LocalizedError {
        case permissionDenied
        case noMicrophone
        case cannotStart(String)

        var errorDescription: String? {
            switch self {
            case .permissionDenied:
                return "TrackShot can’t use the microphone. Allow it in System Settings › Privacy & Security › Microphone."
            case .noMicrophone:
                return "No microphone is connected."
            case .cannotStart(let reason):
                return "The voiceover couldn’t start recording: \(reason)"
            }
        }
    }

    /// A finished take.
    struct Take {
        /// The .m4a on disk.
        let url: URL
        /// Host-clock seconds (`CMClockGetHostTimeClock`, the same clock as
        /// `CACurrentMediaTime`) at which the file's time 0 was captured.
        let firstSampleHostTime: Double
        /// Seconds of audio in the file.
        let duration: Double
    }

    /// Where the user grants (or revokes) microphone access.
    static let privacySettingsURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")

    static var authorization: AVAuthorizationStatus {
        AVCaptureDevice.authorizationStatus(for: .audio)
    }

    /// Asks for microphone access when it was never decided; otherwise just
    /// reports the standing answer (macOS won't prompt twice).
    static func requestAccess() async -> Bool {
        switch authorization {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: .audio)
        default: return false
        }
    }

    /// Maps a linear peak (0…1, what `onLevel` delivers) onto a 0…1 meter
    /// position on a decibel scale. Speech at a normal mic gain peaks around
    /// 0.05–0.3 linear, which would barely move a linear meter; on this scale
    /// −48 dBFS and below reads 0 and full scale reads 1.
    static func meterPosition(forPeak peak: Float) -> Float {
        guard peak.isFinite, peak > 0 else { return 0 }
        let db = 20 * log10(min(1, peak))
        return min(1, max(0, (db - meterFloorDB) / -meterFloorDB))
    }

    private static let meterFloorDB: Float = -48

    /// Main-queue callback, ~20 Hz, input peak level 0…1 (for a meter).
    /// Linear amplitude — run it through `meterPosition(forPeak:)` for a
    /// meter that reads like a mixer's.
    var onLevel: ((Float) -> Void)?

    /// Main-queue callback when capture stopped on its own: the microphone
    /// was unplugged, the capture session hit a runtime error, or the file
    /// could not be written (e.g. the disk is full). Called at most once per
    /// take. Whatever was recorded up to then is kept — call `stop()` to
    /// finalize it (it returns nil if the file itself failed).
    var onInterruption: ((Error) -> Void)?

    /// How often `onLevel` fires: a meter needs no more than ~20 updates a
    /// second, and every update is a main-queue hop.
    private static let levelInterval = 0.05

    /// What the mic is converted to before it reaches the writer. Pinning one
    /// format keeps the meter and the encoder on one known path whatever the
    /// current input device delivers (a 44.1 kHz USB mic, a 16 kHz Bluetooth
    /// headset, an 8-channel interface). Should a device ignore it, nothing
    /// breaks: the writer converts any LPCM to its 48 kHz mono AAC, and fills
    /// holes with silence in whatever format arrives.
    private static let captureSettings: [String: Any] = [
        AVFormatIDKey: kAudioFormatLinearPCM,
        AVSampleRateKey: VoiceoverTakeWriter.sampleRate,
        AVNumberOfChannelsKey: 1,
        AVLinearPCMBitDepthKey: 32,
        AVLinearPCMIsFloatKey: true,
        AVLinearPCMIsNonInterleaved: false,
        AVLinearPCMIsBigEndianKey: false,
    ]

    /// Everything one take needs, created together in `start` and torn down
    /// together by `stop`/`cancel`. The observers belong to the take, so a
    /// teardown removes exactly its own — never a later take's.
    private struct ActiveTake {
        let id: UUID
        let session: AVCaptureSession
        let output: AVCaptureAudioDataOutput
        let device: AVCaptureDevice
        let file: VoiceoverTakeWriter
        let observers: [NSObjectProtocol]
    }

    /// How a take's capture session came up.
    private enum Launch { case running, failed, cancelled }

    private let lock = NSLock()
    // --- Lock-protected ---
    private var active: ActiveTake?
    private var _firstSampleHostTime: Double?
    private var interruptionReported = false
    // ----------------------

    // --- Confined to `queue` while a take runs ---
    private var feedID: UUID?
    private var feedFile: VoiceoverTakeWriter?
    private var feedSession: AVCaptureSession?
    /// The take's own output. A previous take's session can still be winding
    /// down (its `stopRunning` hasn't returned) when the next take starts,
    /// and both deliver to this one delegate — only this output's buffers
    /// belong in `feedFile`.
    private var feedOutput: AVCaptureOutput?
    private var accepting = false
    private var pendingPeak: Float = 0
    private var lastLevelPTS: CMTime?
    // ----------------------------------------------

    private let queue = DispatchQueue(label: "com.trackshot.voiceover")
    private let sessionQueue = DispatchQueue(label: "com.trackshot.voiceover.session")

    deinit {
        // Only reachable if the owner dropped the recorder mid-take: don't
        // leave the mic running (and its menu-bar indicator lit) behind it.
        if let take = active {
            take.output.setSampleBufferDelegate(nil, queue: nil)
            if take.session.isRunning { take.session.stopRunning() }
            take.file.discard()
            Self.remove(take.observers)
        }
    }

    /// Host-clock seconds (CMClockGetHostTimeClock) of the first written sample, once one arrived.
    var firstSampleHostTime: Double? {
        lock.lock(); defer { lock.unlock() }
        return _firstSampleHostTime
    }

    /// True between a successful `start` and the matching `stop`/`cancel`.
    var isRecording: Bool {
        lock.lock(); defer { lock.unlock() }
        return active != nil
    }

    // MARK: - Lifecycle

    /// Starts the mic → file. Returns once the capture session is running. Throws on no mic/permission.
    ///
    /// Asks for microphone access first if it was never decided. The folder
    /// holding `url` is created if needed, and an existing file there is
    /// replaced. Samples start flowing a few milliseconds after this returns;
    /// `firstSampleHostTime` is set when the first one is written.
    ///
    /// Throws `CancellationError` when a `stop()`/`cancel()` ended the take
    /// before it was running — that call has already disposed of it.
    func start(to url: URL) async throws {
        guard !isRecording else { throw RecorderError.cannotStart("A voiceover is already being recorded.") }
        guard await Self.requestAccess() else { throw RecorderError.permissionDenied }
        guard let device = AVCaptureDevice.default(for: .audio) else { throw RecorderError.noMicrophone }

        let deviceInput: AVCaptureDeviceInput
        do {
            deviceInput = try AVCaptureDeviceInput(device: device)
        } catch {
            throw RecorderError.cannotStart(error.localizedDescription)
        }

        let session = AVCaptureSession()
        let output = AVCaptureAudioDataOutput()
        session.beginConfiguration()
        guard session.canAddInput(deviceInput) else {
            session.commitConfiguration()
            throw RecorderError.cannotStart("“\(device.localizedName)” can’t be used right now.")
        }
        session.addInput(deviceInput)
        guard session.canAddOutput(output) else {
            session.commitConfiguration()
            throw RecorderError.cannotStart("The microphone’s audio can’t be captured.")
        }
        session.addOutput(output)
        // After `addOutput`: an output with no connection yet only reports
        // (and may only honour) its default format.
        output.audioSettings = Self.captureSettings
        session.commitConfiguration()

        let file: VoiceoverTakeWriter
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            file = try VoiceoverTakeWriter(url: url)
        } catch {
            throw RecorderError.cannotStart(error.localizedDescription)
        }

        // Observers first, so the take carries them from the moment anyone
        // can claim it, and whoever tears it down removes them.
        let id = UUID()
        let take = ActiveTake(id: id, session: session, output: output, device: device, file: file,
                              observers: observeInterruptions(of: id, session: session, device: device))
        guard activate(take) else {
            Self.remove(take.observers)
            file.discard()
            throw RecorderError.cannotStart("A voiceover is already being recorded.")
        }

        // Hand the file to the sample queue — unless a `stop`/`cancel` already
        // claimed the take. Checked on the queue itself: a teardown's own
        // block there is queued after its claim, so either this block sees
        // the claim, or the teardown's block runs after it and clears it.
        let handedOver = await onQueue { () -> Bool in
            guard self.isActive(id) else { return false }
            self.feedID = id
            self.feedFile = file
            self.feedSession = session
            self.feedOutput = output
            self.accepting = true
            self.pendingPeak = 0
            self.lastLevelPTS = nil
            return true
        }
        guard handedOver else { throw CancellationError() }

        // Same reasoning on the session queue: the delegate is attached and
        // the session started only while the take is still ours, and a
        // teardown claimed any later queues its stop behind this block.
        let launch = await onSessionQueue { () -> Launch in
            guard self.isActive(id) else { return .cancelled }
            output.setSampleBufferDelegate(self, queue: self.queue)
            session.startRunning()
            return session.isRunning ? .running : .failed
        }
        switch launch {
        case .running:
            // Claimed while the session came up: the claimer stops it.
            guard isActive(id) else { throw CancellationError() }
        case .cancelled:
            throw CancellationError()
        case .failed:
            guard let failed = claim(id) else { throw CancellationError() }
            await tearDown(failed, keepFile: false)
            throw RecorderError.cannotStart("The microphone didn’t start — another app may be using it exclusively.")
        }
        Diagnostics.log("voiceover: recording from “\(device.localizedName)”")
    }

    /// Stops and finalizes; nil if nothing was recorded.
    func stop() async -> Take? {
        guard let take = claim(nil) else { return nil }
        let summary = await tearDown(take, keepFile: true)
        guard let summary else { return nil }
        Diagnostics.log(String(format: "voiceover: take finished — %.2f s", summary.duration))
        return summary
    }

    /// Stops and deletes the file.
    func cancel() async {
        guard let take = claim(nil) else { return }
        await tearDown(take, keepFile: false)
        Diagnostics.log("voiceover: take cancelled")
    }

    /// Makes `take` the active one, unless another take got there first.
    private func activate(_ take: ActiveTake) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard active == nil else { return false }
        active = take
        _firstSampleHostTime = nil
        interruptionReported = false
        return true
    }

    /// Takes the active take out of `active` so exactly one caller tears it
    /// down. With an `id`, only that take is claimed (a later one is left alone).
    private func claim(_ id: UUID?) -> ActiveTake? {
        lock.lock(); defer { lock.unlock() }
        guard let take = active, id == nil || take.id == id else { return nil }
        active = nil
        return take
    }

    /// Stops the session, closes the sample queue to further buffers, and
    /// either finalizes the file into a `Take` or deletes it.
    @discardableResult
    private func tearDown(_ take: ActiveTake, keepFile: Bool) async -> Take? {
        Self.remove(take.observers)
        await onSessionQueue {
            if take.session.isRunning { take.session.stopRunning() }
            // Never from the sample queue itself: detaching the delegate may
            // wait for callbacks in flight there.
            take.output.setSampleBufferDelegate(nil, queue: nil)
        }
        // `stopRunning` has returned, so no new buffers are being handed out;
        // this block runs after any that were already queued, so the file
        // has every sample that was captured before the stop.
        await onQueue {
            if self.feedID == take.id {
                self.accepting = false
                self.feedID = nil
                self.feedFile = nil
                self.feedSession = nil
                self.feedOutput = nil
            }
        }

        guard keepFile else {
            take.file.discard()
            return nil
        }
        // Read from the take's own file, not `firstSampleHostTime`: a new take
        // may already have started (and reset that) while this one stopped.
        guard await take.file.finish(), let duration = take.file.duration,
              let firstHost = take.file.firstHostTime else {
            if let error = take.file.error {
                Diagnostics.log("voiceover: take not saved — \(error.localizedDescription)")
            }
            take.file.discard()
            return nil
        }
        Self.logGaps(of: take.file)
        return Take(url: take.file.url, firstSampleHostTime: firstHost, duration: duration)
    }

    /// One line in the diagnostics log when the mic's stream had holes: the
    /// take is still in sync (they were filled with silence), but a burst of
    /// them points at an overloaded Mac or a flaky input device.
    private static func logGaps(of file: VoiceoverTakeWriter) {
        guard file.filledGaps > 0 || file.unfilledSeconds > 0 else { return }
        var line = String(format: "voiceover: mic stream had %d gap(s) — %.0f ms filled with silence",
                          file.filledGaps, file.filledSeconds * 1000)
        if file.droppedBuffers > 0 {
            line += ", \(file.droppedBuffers) buffer(s) the encoder couldn’t take"
        }
        if file.unfilledSeconds > 0 {
            line += String(format: "; %.0f ms NOT filled — the take is out of sync after it",
                           file.unfilledSeconds * 1000)
        }
        Diagnostics.log(line)
    }

    // MARK: - Interruptions

    /// A runtime error or an unplugged mic stops the session on its own. The
    /// file written so far is fine, so the take isn't thrown away: the
    /// session is stopped (so nothing half-alive lingers) and the UI is told,
    /// so it can `stop()` and keep what was spoken. The closures hold only
    /// the take's id, so a stale one can't keep a session alive.
    private func observeInterruptions(of id: UUID, session: AVCaptureSession,
                                      device: AVCaptureDevice) -> [NSObjectProtocol] {
        let center = NotificationCenter.default
        let runtime = center.addObserver(forName: AVCaptureSession.runtimeErrorNotification,
                                         object: session, queue: nil) { [weak self] note in
            let error = (note.userInfo?[AVCaptureSessionErrorKey] as? Error)
                ?? RecorderError.cannotStart("The microphone stopped unexpectedly.")
            self?.interrupt(id, error: error, reason: "capture runtime error")
        }
        let unplugged = center.addObserver(forName: AVCaptureDevice.wasDisconnectedNotification,
                                           object: device, queue: nil) { [weak self] _ in
            self?.interrupt(id, error: RecorderError.noMicrophone, reason: "microphone disconnected")
        }
        return [runtime, unplugged]
    }

    private static func remove(_ observers: [NSObjectProtocol]) {
        for o in observers { NotificationCenter.default.removeObserver(o) }
    }

    /// Reports an interruption of take `id` once, and stops its session if
    /// it is still the active take (a stale notification for a finished take
    /// is ignored).
    private func interrupt(_ id: UUID, error: Error, reason: String) {
        lock.lock()
        let take = active?.id == id ? active : nil
        let first = take != nil && !interruptionReported
        if first { interruptionReported = true }
        lock.unlock()
        guard let take, first else { return }

        Diagnostics.log("voiceover: interrupted — \(reason): \(error.localizedDescription)")
        sessionQueue.async {
            if take.session.isRunning { take.session.stopRunning() }
        }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isActive(id) else { return }
            self.onInterruption?(error)
        }
    }

    private func isActive(_ id: UUID) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return active?.id == id
    }

    // MARK: - AVCaptureAudioDataOutputSampleBufferDelegate (on `queue`)

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        // A buffer that isn't ready (or is skipped for any other reason) is
        // a hole in the stream; the writer fills it with silence when the
        // next buffer arrives, so the take stays on the capture timeline.
        guard accepting, output === feedOutput, let file = feedFile, let id = feedID,
              CMSampleBufferDataIsReady(sampleBuffer) else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard pts.isNumeric else { return }

        let wasEmpty = file.firstPTS == nil
        guard file.append(sampleBuffer) else {
            // The writer failed (disk full, I/O error): later buffers can't
            // be saved either, so stop taking them and let the UI finish.
            accepting = false
            interrupt(id, error: file.error ?? RecorderError.cannotStart("The take couldn’t be written."),
                      reason: "writer failed")
            return
        }
        if wasEmpty, let first = file.firstPTS {
            // Sample times are on the session's synchronization clock — on a
            // Mac usually the audio device's own clock, which drifts against
            // the host clock the player is scheduled on. Convert once, here.
            let clock: CMClock = feedSession?.synchronizationClock ?? CMClockGetHostTimeClock()
            let host = CMSyncConvertTime(first, from: clock, to: CMClockGetHostTimeClock())
            let seconds = host.isNumeric ? host.seconds : first.seconds
            file.firstHostTime = seconds
            lock.lock()
            if active?.id == id { _firstSampleHostTime = seconds }
            lock.unlock()
        }
        meter(sampleBuffer, at: pts, take: id)
    }

    /// Collects the loudest sample since the last report and hands it to the
    /// main queue at most every `levelInterval` seconds (of capture time, so
    /// the rate holds no matter how the mic batches its buffers).
    private func meter(_ sampleBuffer: CMSampleBuffer, at pts: CMTime, take id: UUID) {
        pendingPeak = max(pendingPeak, VoiceoverTakeWriter.peakLevel(of: sampleBuffer))
        if let last = lastLevelPTS, (pts - last).seconds < Self.levelInterval { return }
        lastLevelPTS = pts
        let peak = pendingPeak
        pendingPeak = 0
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isActive(id) else { return }
            self.onLevel?(peak)
        }
    }

    // MARK: - Queue hops

    private func onSessionQueue<T>(_ body: @escaping () -> T) async -> T {
        await withCheckedContinuation { cont in
            sessionQueue.async { cont.resume(returning: body()) }
        }
    }

    private func onQueue<T>(_ body: @escaping () -> T) async -> T {
        await withCheckedContinuation { cont in
            queue.async { cont.resume(returning: body()) }
        }
    }
}

/// The file half of a take: appends the microphone's LPCM buffers (any rate,
/// channel count or sample type — the encoder converts) to a 48 kHz mono AAC
/// .m4a and keeps the timing the take is aligned by. Kept apart from the
/// capture session so it can be fed synthetic buffers — exercising the real
/// microphone would need a permission prompt.
///
/// The file stays on the capture timeline: a sample captured at `pts` sits
/// at file time `pts − firstPTS`. That is not automatic — an audio writer
/// takes the first buffer's time and then packs every later sample straight
/// after the previous one, ignoring their presentation times, so a hole in
/// the stream (a buffer the encoder couldn't take, one the capture layer
/// skipped, samples the input lost while the Mac was overloaded) would close
/// up and pull everything said afterwards early. So before a buffer that
/// starts later than the file's end, the hole is written as silence.
///
/// Not thread-safe: `append` must be called from one serial queue, and
/// `finish`/`discard` only once appending has stopped.
final class VoiceoverTakeWriter {
    static let sampleRate: Double = 48_000
    static let bitRate = 128_000

    /// A hole up to this long is left alone. Sample-accurate devices never
    /// leave one; timestamp jitter or clock drift can open a sliver, and
    /// filling those would sprinkle clicks of silence through the speech.
    /// Holes add up until they pass it, so the file never sits further than
    /// this from the capture timeline — far below the tens of milliseconds
    /// at which a voice starts to look out of sync.
    static let gapTolerance = 0.005
    /// A hole longer than this isn't a lost buffer but a broken clock (the
    /// capture layer never stalls that long while the session runs), so it
    /// isn't filled — a timestamp jump must not turn into minutes of silence.
    static let maxGapFill = 10.0
    /// Silence is written in buffers of at most this many seconds.
    private static let silenceChunk = 0.5

    let url: URL
    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    /// Capture-clock time of the first appended sample — the file's time 0.
    private(set) var firstPTS: CMTime?
    /// Capture-clock time the next sample belongs at: `firstPTS` plus all
    /// that was written (silence included). A buffer stamped later than
    /// this left a hole.
    private(set) var nextPTS: CMTime?
    /// Length of the file's audio: every sample written, silence included.
    private var written: CMTime = .zero
    /// Silence is mid-way through a hole (the encoder stopped taking buffers
    /// part-way); counts the hole once it is closed.
    private var filling = false
    /// `firstPTS` on the host clock, filled in by the recorder (which knows
    /// the capture session's clock).
    var firstHostTime: Double?

    /// Holes filled with silence, and how much silence that took.
    private(set) var filledGaps = 0
    private(set) var filledSeconds = 0.0
    /// Buffers dropped because the encoder couldn't take them; their time
    /// was filled with silence.
    private(set) var droppedBuffers = 0
    /// Holes that could not be filled (too long, or a format silence can't be
    /// made in): the file is that much early from there on.
    private(set) var unfilledSeconds = 0.0

    init(url: URL) throws {
        self.url = url
        try? FileManager.default.removeItem(at: url)
        writer = try AVAssetWriter(outputURL: url, fileType: .m4a)
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: Self.sampleRate,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: Self.bitRate,
        ]
        input = AVAssetWriterInput(mediaType: .audio, outputSettings: settings)
        input.expectsMediaDataInRealTime = true
        guard writer.canAdd(input) else {
            throw writer.error ?? Self.error("The voiceover file can’t take an AAC audio track.")
        }
        writer.add(input)
        guard writer.startWriting() else {
            throw writer.error ?? Self.error("The voiceover file couldn’t be created.")
        }
    }

    /// Why the file failed, if it did.
    var error: Error? { writer.error }

    /// Seconds of audio appended so far, once anything was — the length of
    /// the finished file.
    var duration: Double? {
        guard firstPTS != nil else { return nil }
        let d = written.seconds
        return d.isFinite && d > 0 ? d : nil
    }

    /// Appends one buffer; the first one opens the file's timeline at its
    /// presentation time. Returns false once the writer has failed.
    /// A buffer the encoder can't take right now is dropped, never queued
    /// (this is a live source); the next one fills its time with silence.
    func append(_ sampleBuffer: CMSampleBuffer) -> Bool {
        guard writer.status == .writing else { return false }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard pts.isNumeric else { return true }
        guard input.isReadyForMoreMediaData else {
            if firstPTS != nil { droppedBuffers += 1 }
            return true
        }
        if firstPTS == nil {
            // Opened only for a buffer that is really written, so the file's
            // time 0 — what `firstPTS` and the host time derived from it
            // promise — is always an actual sample, never a gap before one.
            writer.startSession(atSourceTime: pts)
            firstPTS = pts
            nextPTS = pts
        } else if let expected = nextPTS, (pts - expected).seconds > Self.gapTolerance {
            switch fillSilence(until: pts, like: sampleBuffer) {
            case .done:
                break
            case .pending:
                // Writing this buffer now would put it before its time; it
                // is dropped, and the next one carries on filling.
                droppedBuffers += 1
                return true
            case .failed:
                return writer.status != .failed
            case .impossible:
                // Whatever is left of the hole: the file jumps ahead to this
                // buffer, so it's early by that much from here on.
                unfilledSeconds += (pts - (nextPTS ?? expected)).seconds
                filling = false
                nextPTS = pts
            }
            guard input.isReadyForMoreMediaData else {
                droppedBuffers += 1
                return true
            }
        }
        guard input.append(sampleBuffer) else { return writer.status != .failed }
        let length = Self.duration(of: sampleBuffer)
        written = written + length
        nextPTS = (nextPTS ?? pts) + length
        return true
    }

    private enum Fill { case done, pending, failed, impossible }

    /// Writes silence from `nextPTS` up to `pts`, in `template`'s format (a
    /// buffer the encoder already takes). Stops early — `.pending` — when the
    /// encoder can't take more right now.
    private func fillSilence(until pts: CMTime, like template: CMSampleBuffer) -> Fill {
        guard let start = nextPTS, (pts - start).seconds <= Self.maxGapFill,
              let format = CMSampleBufferGetFormatDescription(template),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
              Self.canWriteSilence(asbd) else { return .impossible }
        let rate = asbd.mSampleRate
        let timescale = CMTimeScale(rate.rounded())
        var at = start
        while true {
            let remaining = Int(((pts - at).seconds * rate).rounded())
            guard remaining > 0 else { break }
            guard input.isReadyForMoreMediaData else { return .pending }
            let frames = min(remaining, max(1, Int(rate * Self.silenceChunk)))
            guard let silence = Self.silence(frames: frames, at: at, format: format, asbd: asbd) else {
                return .impossible
            }
            guard input.append(silence) else { return .failed }
            let length = CMTime(value: CMTimeValue(frames), timescale: timescale)
            written = written + length
            at = at + length
            nextPTS = at
            filledSeconds += length.seconds
            filling = true
        }
        if filling {
            filledGaps += 1
            filling = false
        }
        return .done
    }

    /// Zero bytes are silence for float and signed-integer LPCM — what any
    /// mic hands over; anything else is left unfilled rather than guessed at.
    private static func canWriteSilence(_ asbd: AudioStreamBasicDescription) -> Bool {
        let signal = asbd.mFormatFlags & (kAudioFormatFlagIsFloat | kAudioFormatFlagIsSignedInteger)
        return asbd.mFormatID == kAudioFormatLinearPCM && asbd.mBytesPerFrame > 0
            && asbd.mSampleRate > 0 && signal != 0
    }

    /// `frames` of silence in `format`. Non-interleaved audio keeps one plane
    /// per channel back to back in the block, so it needs one per channel.
    private static func silence(frames: Int, at pts: CMTime, format: CMAudioFormatDescription,
                                asbd: AudioStreamBasicDescription) -> CMSampleBuffer? {
        let nonInterleaved = asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
        let planes = nonInterleaved ? max(1, Int(asbd.mChannelsPerFrame)) : 1
        let bytes = frames * Int(asbd.mBytesPerFrame) * planes
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
                allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: bytes,
                blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
                dataLength: bytes, flags: kCMBlockBufferAssureMemoryNowFlag,
                blockBufferOut: &block) == kCMBlockBufferNoErr,
              let block,
              CMBlockBufferFillDataBytes(with: 0, blockBuffer: block, offsetIntoDestination: 0,
                                         dataLength: bytes) == kCMBlockBufferNoErr else { return nil }
        var buffer: CMSampleBuffer?
        guard CMAudioSampleBufferCreateReadyWithPacketDescriptions(
                allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
                sampleCount: frames, presentationTimeStamp: pts, packetDescriptions: nil,
                sampleBufferOut: &buffer) == noErr else { return nil }
        return buffer
    }

    /// Finalizes the file. True when it holds at least one sample and was
    /// written completely; a take with no samples is cancelled instead.
    func finish() async -> Bool {
        guard writer.status == .writing else { return writer.status == .completed }
        guard firstPTS != nil, written > .zero else {
            writer.cancelWriting()
            return false
        }
        input.markAsFinished()
        await writer.finishWriting()
        return writer.status == .completed
    }

    /// Abandons the file and deletes it.
    func discard() {
        if writer.status == .writing { writer.cancelWriting() }
        try? FileManager.default.removeItem(at: url)
    }

    /// A buffer's length. Capture buffers carry it; when one doesn't, it's
    /// worked out from its frame count and sample rate.
    private static func duration(of sampleBuffer: CMSampleBuffer) -> CMTime {
        let d = CMSampleBufferGetDuration(sampleBuffer)
        if d.isNumeric, d > .zero { return d }
        let frames = CMSampleBufferGetNumSamples(sampleBuffer)
        var rate = sampleRate
        if let fd = CMSampleBufferGetFormatDescription(sampleBuffer),
           let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fd)?.pointee,
           asbd.mSampleRate > 0 {
            rate = asbd.mSampleRate
        }
        return CMTime(value: CMTimeValue(frames), timescale: CMTimeScale(rate.rounded()))
    }

    /// The loudest sample in a buffer, 0…1. Reads float32 (what the recorder
    /// asks the mic for) and, should a device ever hand over integers anyway,
    /// 16- and 32-bit signed PCM; anything else reads as silence.
    static func peakLevel(of sampleBuffer: CMSampleBuffer) -> Float {
        guard let fd = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fd)?.pointee,
              asbd.mFormatID == kAudioFormatLinearPCM else { return 0 }
        let isFloat = asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0
        let isBigEndian = asbd.mFormatFlags & kAudioFormatFlagIsBigEndian != 0
        let bits = asbd.mBitsPerChannel
        guard !isBigEndian, (isFloat && bits == 32) || (!isFloat && (bits == 16 || bits == 32)) else { return 0 }

        var peak: Float = 0
        try? sampleBuffer.withAudioBufferList { list, _ in
            for buffer in list {
                guard let raw = buffer.mData else { continue }
                let bytes = Int(buffer.mDataByteSize)
                if isFloat {
                    let p = raw.assumingMemoryBound(to: Float.self)
                    for i in 0..<(bytes / MemoryLayout<Float>.size) where p[i].isFinite {
                        peak = max(peak, abs(p[i]))
                    }
                } else if bits == 16 {
                    let p = raw.assumingMemoryBound(to: Int16.self)
                    for i in 0..<(bytes / MemoryLayout<Int16>.size) {
                        peak = max(peak, Float(p[i].magnitude) / Float(Int16.max))
                    }
                } else {
                    let p = raw.assumingMemoryBound(to: Int32.self)
                    for i in 0..<(bytes / MemoryLayout<Int32>.size) {
                        peak = max(peak, Float(p[i].magnitude) / Float(Int32.max))
                    }
                }
            }
        }
        return min(1, peak)
    }

    private static func error(_ message: String) -> NSError {
        NSError(domain: "TrackShot", code: 60, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
