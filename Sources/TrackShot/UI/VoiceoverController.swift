import AppKit
import AVFoundation
import Combine

/// Drives the voiceover punch-in: re-record a stretch of narration while the
/// video plays, mute a stretch, or drop an audio file in.
///
/// Owns the recording state machine and the takes' waveforms. The segments
/// themselves live in `EditorModel.settings.voiceovers`, so undo, persistence
/// and the preview rebuild treat them exactly like every other timeline item.
///
/// Sync is clock arithmetic, not guesswork: the microphone is already running
/// through the countdown, so the take's first sample predates the picture; the
/// picture is then started at a chosen host time with
/// `setRate(_:time:atHostTime:)`, which pins output time `start` to that host
/// time. The take's offset is the difference of the two host times.
@MainActor
final class VoiceoverController: ObservableObject {
    enum Phase: Equatable {
        case idle
        /// Permission, mic spin-up, settling the preview, seeking to the start.
        case preparing
        /// 3-2-1 before the picture moves — the mic is already live.
        case countdown(Int)
        /// Output seconds the take started at, and where it stops by itself:
        /// the end of the section being re-recorded, or nil = the end of the video.
        case recording(start: Double, end: Double?)
        /// Finalizing the take file.
        case finishing
    }

    @Published private(set) var phase: Phase = .idle
    /// Microphone peak level 0…1 while recording, for the meter.
    @Published private(set) var inputLevel: Float = 0
    /// Loudness envelopes of the takes, keyed by `VoiceoverSegment.file`.
    @Published private(set) var envelopes: [String: AudioEnvelope] = [:]
    /// Takes the edit refers to that are no longer on disk.
    @Published private(set) var missingFiles: Set<String> = []
    /// A short notice drawn over the player — status messages elsewhere sit at
    /// the bottom of the inspector, far from where the recording happened.
    @Published private(set) var notice: String?

    var isBusy: Bool { phase != .idle }
    /// True once the flow has seeked the picture for a take: from then until
    /// the take is saved or dropped, the player item must not be swapped (the
    /// take is timed against ITS clock). Before that a pending preview rebuild
    /// may — and must — land, so the take is spoken over the current edit.
    private(set) var pinsPlayerItem = false
    var isRecording: Bool {
        if case .recording = phase { return true }
        return false
    }

    /// Takes live in this folder inside the recording's folder.
    static let folderName = "voiceover"
    static let countdownFrom = 3
    /// A take aimed at the rest of the video shorter than this was a slip of
    /// the finger, not narration.
    static let minOpenTake = 0.25
    /// A section can be re-recorded down to this length — a single coughed
    /// word is a legitimate target.
    static let minSectionTake = 0.1

    private weak var model: EditorModel?
    private var recorder: VoiceoverRecorder?
    /// Relative path + URL of the take being recorded.
    private var takeFile: String?
    /// The section being re-recorded, if the take was aimed at one.
    private var replacingID: UUID?
    /// Host seconds at which the recording's output start was on screen.
    private var playHost: Double = 0
    /// Identifies the current recording attempt; an attempt that was cancelled
    /// while one of its awaits was in flight sees a different token and bows out.
    private var attempt = UUID()
    private var flowTask: Task<Void, Never>?
    private var boundaryObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var envelopeTasks: [String: Task<Void, Never>] = [:]
    private var noticeTask: Task<Void, Never>?

    init(model: EditorModel) {
        self.model = model
    }

    // MARK: - Recording

    /// Records from the playhead until Space / Finish or the end of the video —
    /// or, with a section selected, exactly over that section (it stops by
    /// itself at the section's end and the take replaces the section).
    func startRecording() {
        guard phase == .idle, let model, model.session != nil, !model.isExporting,
              model.outputDuration > 0.3 else { return }
        let mapping = model.timelineMapping
        var start = model.currentTime
        var end: Double?
        replacingID = nil
        if let section = model.selectedVoice {
            start = mapping.output(forSource: section.start)
            let sectionEnd = mapping.output(forSource: section.end)
            guard sectionEnd - start > Self.minSectionTake else {
                show(sectionEnd - start <= 0.01
                     ? "That section was cut out of the video"
                     : "That section is too short to record over — drag its edges wider")
                return
            }
            end = sectionEnd
            replacingID = section.id
        } else if start >= model.outputDuration - 0.25 {
            show("Move the playhead to where the new narration should start")
            return
        }

        // A caption field left focused would swallow Space — the key that
        // finishes the take — and type into the caption instead.
        NSApp.keyWindow?.makeFirstResponder(nil)
        let token = UUID()
        attempt = token
        phase = .preparing
        flowTask = Task { [weak self] in
            await self?.runRecording(token: token, from: start, to: end)
        }
    }

    private func runRecording(token: UUID, from start: Double, to end: Double?) async {
        guard let model, let session = model.session else { return reset(token) }
        guard await ensureMicrophoneAccess() else { return reset(token) }
        guard attempt == token else { return }

        // A rebuild still in flight would swap the player item under the take:
        // let it land first, so the take is spoken over the edit as it is.
        await model.waitForPreviewToSettle()
        guard attempt == token else { return }
        guard !model.isPreparingPreview else {
            show("The preview is still updating — try again in a moment")
            return reset(token)
        }

        let dir = session.folderURL.appendingPathComponent(Self.folderName, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch {
            show("Couldn’t create the voiceover folder: \(error.localizedDescription)")
            return reset(token)
        }
        let name = "take-\(UUID().uuidString).m4a"
        let url = dir.appendingPathComponent(name)

        pinsPlayerItem = true
        model.player.pause()
        await model.seekExactly(to: start)
        guard attempt == token else { return }

        let rec = VoiceoverRecorder()
        // Speech peaks sit around 0.05–0.3 linear; the dB-scaled position is
        // what makes the meter actually move.
        rec.onLevel = { [weak self] peak in
            self?.inputLevel = VoiceoverRecorder.meterPosition(forPeak: peak)
        }
        // Mic unplugged / capture error mid-take: keep what was recorded.
        rec.onInterruption = { [weak self] _ in
            guard let self else { return }
            if self.isRecording {
                self.finishRecording()
            } else if self.isBusy {
                self.cancelRecording()
                self.show("The microphone stopped — try again")
            }
        }
        do {
            try await rec.start(to: url)
        } catch {
            await rec.cancel()
            guard attempt == token else { return }
            show(error.localizedDescription)
            return reset(token)
        }
        // Cancelled while the microphone was coming up: nobody else holds this
        // recorder yet, so it's ours to throw away.
        guard attempt == token else {
            await rec.cancel()
            return
        }
        recorder = rec
        takeFile = "\(Self.folderName)/\(name)"

        // Prime the decoders during the countdown so the picture starts clean.
        let player = model.player
        let primer = Task { @MainActor in
            // preroll raises unless the item is ready and the player is paused.
            if player.currentItem?.status == .readyToPlay, player.rate == 0 {
                _ = await player.preroll(atRate: 1)
            }
        }
        for n in stride(from: Self.countdownFrom, through: 1, by: -1) {
            phase = .countdown(n)
            try? await Task.sleep(nanoseconds: 800_000_000)
            guard attempt == token else { return }
        }
        _ = await primer.value
        guard attempt == token else { return }

        // 2.4 s of countdown and not a single sample: the input is dead (or
        // muted at the hardware), and a take of nothing would silently wipe
        // the original audio.
        guard rec.firstSampleHostTime != nil else {
            recorder = nil
            takeFile = nil
            await rec.cancel()
            guard attempt == token else { return }
            show("No sound is arriving from the microphone — check System Settings › Sound › Input")
            return reset(token)
        }

        // Start the picture at a known host time: output `start` is on screen
        // exactly at `go`. The old narration must not leak into the mic, so the
        // preview plays muted.
        player.isMuted = true
        player.automaticallyWaitsToMinimizeStalling = false   // required by setRate(_:time:atHostTime:)
        let go = CMTimeAdd(CMClockGetTime(CMClockGetHostTimeClock()),
                           CMTime(value: 60, timescale: 1000))
        playHost = go.seconds
        player.setRate(1, time: .invalid, atHostTime: go)
        // The item can end a hair before the clip map's output length (a
        // recording whose last frames carry no audio, rounding); the take must
        // still end with the picture rather than run on over a frozen frame.
        endObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification, object: player.currentItem,
            queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.finishRecording() }
            }
        if let end {
            // Exact stop at the section's end — the periodic observer is only 30 Hz.
            boundaryObserver = player.addBoundaryTimeObserver(
                forTimes: [NSValue(time: CMTime(seconds: end, preferredTimescale: 600))],
                queue: .main) { [weak self] in
                    MainActor.assumeIsolated { self?.finishRecording() }
                }
        }
        phase = .recording(start: start, end: end)
    }

    /// The model's periodic time observer reports here: a take aimed at the
    /// rest of the video ends when the video does.
    func playheadMoved(to t: Double) {
        guard case .recording(_, let end) = phase, let model else { return }
        // A section's end is the boundary observer's job — exact, where these
        // 30 Hz ticks would stop up to a tick early and let the old narration
        // back in for that moment. Only the video's own end is caught here.
        if end == nil, t >= model.outputDuration - 0.03 { finishRecording() }
    }

    /// Space / Finish / the section's end: keep the take.
    func finishRecording() {
        guard case .recording(let start, let end) = phase, let model,
              let rec = recorder, let file = takeFile else { return }
        phase = .finishing
        let token = attempt
        let hostStop = CMClockGetTime(CMClockGetHostTimeClock()).seconds
        let shown = model.player.currentTime().seconds
        stopPlayback()
        recorder = nil
        // Where the picture got to — the player's own clock, with the host
        // clock as the fallback should the item report nonsense.
        let bound = min(end ?? model.outputDuration, model.outputDuration)
        let reached = shown.isFinite && shown >= start ? shown : start + (hostStop - playHost)
        var stop = min(bound, max(start, reached))
        // A stop within a hair of the section's end IS the end: the take keeps
        // running until `rec.stop()`, so it covers that moment, and a sliver
        // left over would let the old narration back in.
        if end != nil, bound - stop < 0.05 { stop = bound }
        let playHost = self.playHost
        let replacing = replacingID
        Task { [weak self] in
            let take = await rec.stop()
            guard let self, self.attempt == token else { return }
            self.commit(take: take, file: file, replacing: replacing,
                        outputStart: start, outputEnd: stop, playHost: playHost)
        }
    }

    /// Esc / Cancel: throw the take away, at any point of the flow.
    func cancelRecording() {
        guard isBusy, phase != .finishing else { return }
        let rec = recorder
        attempt = UUID()              // every await still in flight bows out
        flowTask?.cancel()
        flowTask = nil
        recorder = nil
        takeFile = nil
        replacingID = nil
        stopPlayback()
        phase = .idle
        pinsPlayerItem = false
        inputLevel = 0
        if let rec { Task { await rec.cancel() } }
        show("Voiceover cancelled")
    }

    /// The editor is going away (back to the Library, window closed): any take
    /// in progress ends unsaved — including one still being finalised, whose
    /// file is swept up as an orphan next time. The takes' waveforms stay:
    /// coming back to the same recording doesn't load it again.
    func abandonTake() {
        let rec = recorder
        attempt = UUID()
        flowTask?.cancel()
        flowTask = nil
        recorder = nil
        takeFile = nil
        replacingID = nil
        if phase != .idle { stopPlayback() }
        phase = .idle
        pinsPlayerItem = false
        inputLevel = 0
        if let rec { Task { await rec.cancel() } }
    }

    /// Switching recordings: end any take, and forget the old recording's takes.
    func reset() {
        abandonTake()
        envelopeTasks.values.forEach { $0.cancel() }
        envelopeTasks = [:]
        envelopes = [:]
        missingFiles = []
        notice = nil
    }

    private func commit(take: VoiceoverRecorder.Take?, file: String, replacing: UUID?,
                        outputStart: Double, outputEnd: Double, playHost: Double) {
        defer {
            phase = .idle
            pinsPlayerItem = false
            inputLevel = 0
            takeFile = nil
            replacingID = nil
        }
        guard let model else { return }
        guard let take else {
            show("No sound arrived from the microphone — nothing was added")
            return
        }
        guard outputEnd - outputStart >= (replacing == nil ? Self.minOpenTake : Self.minSectionTake) else {
            try? FileManager.default.removeItem(at: take.url)
            show("Too short — nothing was added")
            return
        }
        // Seconds into the take at which output `outputStart` was on screen.
        // Negative only if the mic came up after the picture started; then
        // the take simply begins a little later on the timeline.
        var offset = playHost - take.firstSampleHostTime
        var start = outputStart
        if offset < 0 {
            start -= offset
            offset = 0
        }
        let replaced = replacing.flatMap { id in model.settings.voiceovers.first { $0.id == id } }
        let plan = VoiceoverPlanner.segments(
            recordedFrom: start, to: outputEnd,
            clips: model.keptRanges, sourceDuration: model.sourceDuration,
            file: file, fileOffsetAtStart: offset, fileDuration: take.duration,
            originalVolume: replaced?.originalVolume ?? 0)
        guard !plan.segments.isEmpty else {
            try? FileManager.default.removeItem(at: take.url)
            show(plan.droppedSeconds > 0
                 ? "Sped-up clips are silent — set the clip to 1× to narrate over it"
                 : "Nothing was recorded")
            return
        }
        var added = plan.segments
        if let replaced, replaced.effectiveOriginalVolume < VoiceoverPlanner.untouchedLevel {
            let section = VoiceoverSegment(start: replaced.start, end: replaced.end, file: nil,
                                           originalVolume: replaced.originalVolume)
            added += VoiceoverPlanner.carve([section], around: plan.segments)
        }
        model.insertVoiceovers(added, replacing: replacing)
        missingFiles.remove(file)
        loadEnvelope(file: file, duration: take.duration)
        model.seek(to: start)
        show(plan.droppedSeconds > 0.05
             ? "Voiceover recorded — sped-up clips stay silent. Press Space to hear it"
             : "Voiceover recorded — press Space to hear it")
    }

    private func reset(_ token: UUID) {
        guard attempt == token else { return }
        stopPlayback()
        phase = .idle
        pinsPlayerItem = false
        inputLevel = 0
        takeFile = nil
        replacingID = nil
    }

    private func stopPlayback() {
        if let e = endObserver {
            NotificationCenter.default.removeObserver(e)
            endObserver = nil
        }
        guard let model else { return }
        if let b = boundaryObserver {
            model.player.removeTimeObserver(b)
            boundaryObserver = nil
        }
        model.player.pause()
        model.player.isMuted = false
        model.player.automaticallyWaitsToMinimizeStalling = true
    }

    private func ensureMicrophoneAccess() async -> Bool {
        switch VoiceoverRecorder.authorization {
        case .authorized:
            return true
        case .notDetermined:
            if await VoiceoverRecorder.requestAccess() { return true }
        default:
            break
        }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Microphone access is off"
        alert.informativeText = "TrackShot needs the microphone to record a voiceover. Allow it in System Settings › Privacy & Security › Microphone, then try again."
        alert.addButton(withTitle: "Open System Settings")
        alert.addButton(withTitle: "Cancel")
        if alert.runModal() == .alertFirstButtonReturn, let url = VoiceoverRecorder.privacySettingsURL {
            NSWorkspace.shared.open(url)
        }
        return false
    }

    // MARK: - Import

    /// Places an audio file's sound at the playhead, replacing the original
    /// audio under it — for narration recorded in another app.
    func importAudioFile() {
        guard phase == .idle, let model, let session = model.session else { return }
        NSApp.activate(ignoringOtherApps: true)
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.audio, .mp3, .wav, .aiff, .mpeg4Audio]
        panel.allowsMultipleSelection = false
        panel.message = "Choose narration to place at the playhead"
        guard panel.runModal() == .OK, let source = panel.url else { return }
        let start = model.currentTime
        guard start < model.outputDuration - 0.1 else {
            show("Move the playhead to where the audio should start")
            return
        }
        Task { [weak self] in
            // Precise timing: an MP3 without a seek table otherwise reports an
            // estimated length the pills would be clamped against.
            let asset = AVURLAsset(url: source, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
            let hasAudio = ((try? await asset.loadTracks(withMediaType: .audio)) ?? []).isEmpty == false
            let duration = (try? await asset.load(.duration).seconds) ?? 0
            guard let self, let model = self.model, model.session?.id == session.id else { return }
            guard !self.isBusy else {
                self.show("Finish the voiceover recording first")
                return
            }
            guard hasAudio, duration.isFinite, duration > 0.05 else {
                self.show("That file has no audio TrackShot can read")
                return
            }
            let dir = session.folderURL.appendingPathComponent(Self.folderName, isDirectory: true)
            let ext = source.pathExtension.isEmpty ? "m4a" : source.pathExtension.lowercased()
            let name = "import-\(UUID().uuidString).\(ext)"
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                try FileManager.default.copyItem(at: source, to: dir.appendingPathComponent(name))
            } catch {
                self.show("Couldn’t copy that file: \(error.localizedDescription)")
                return
            }
            let file = "\(Self.folderName)/\(name)"
            let plan = VoiceoverPlanner.segments(
                recordedFrom: start, to: min(model.outputDuration, start + duration),
                clips: model.keptRanges, sourceDuration: model.sourceDuration,
                file: file, fileOffsetAtStart: 0, fileDuration: duration)
            guard !plan.segments.isEmpty else {
                try? FileManager.default.removeItem(at: dir.appendingPathComponent(name))
                self.show("Sped-up clips are silent — set the clip to 1× to place audio there")
                return
            }
            model.insertVoiceovers(plan.segments, replacing: nil)
            self.loadEnvelope(file: file, duration: duration)
            let title = source.deletingPathExtension().lastPathComponent
            self.show(plan.droppedSeconds > 0.05
                      ? "Placed “\(title)” — the part over sped-up clips stays silent"
                      : "Placed “\(title)” at the playhead")
        }
    }

    // MARK: - Takes on disk

    /// Called whenever the edit's segments are (re)loaded: notes missing takes
    /// and reads the waveform of every take not yet analysed.
    func refreshTakes(_ segments: [VoiceoverSegment]) {
        guard let folder = model?.session?.folderURL else { return }
        let files = Set(segments.compactMap(\.file))
        missingFiles = files.filter {
            !FileManager.default.fileExists(atPath: folder.appendingPathComponent($0).path)
        }
        for file in files where envelopes[file] == nil && envelopeTasks[file] == nil
            && !missingFiles.contains(file) {
            let duration = segments.first { $0.file == file }?.fileDuration
            loadEnvelope(file: file, duration: duration)
        }
    }

    private func loadEnvelope(file: String, duration: Double?) {
        guard let model, let session = model.session else { return }
        let url = session.folderURL.appendingPathComponent(file)
        let sid = session.id
        envelopeTasks[file]?.cancel()
        envelopeTasks[file] = Task.detached(priority: .utility) { [weak self] in
            let outcome = await AudioWaveformExtractor.analyze(url: url, duration: duration ?? 0)
            await MainActor.run { [weak self] in
                guard let self, self.model?.session?.id == sid else { return }
                self.envelopeTasks[file] = nil
                if case .ready(let envelope) = outcome { self.envelopes[file] = envelope }
            }
        }
    }

    /// Deletes takes that no edit refers to any more — sections re-recorded or
    /// deleted in an earlier session, whose undo history ended with it, and a
    /// take left half-written by a crash. Only called with an edit document
    /// that actually loaded, so a damaged edit.json can never wipe the takes.
    static func removeOrphanTakes(in folder: URL, keeping segments: [VoiceoverSegment]) {
        let dir = folder.appendingPathComponent(folderName, isDirectory: true)
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: nil) else { return }
        let keep = Set(segments.compactMap(\.file).map { ($0 as NSString).lastPathComponent })
        for url in items where !keep.contains(url.lastPathComponent) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    // MARK: - Notices

    private func show(_ message: String) {
        notice = message
        model?.flash(message)
        noticeTask?.cancel()
        noticeTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_800_000_000)
            if !Task.isCancelled { self?.notice = nil }
        }
    }
}

// MARK: - Segment editing on the model

extension EditorModel {
    var selectedVoice: VoiceoverSegment? {
        guard let id = selectedVoiceID else { return nil }
        return settings.voiceovers.first { $0.id == id }
    }

    /// Stretches of the recording's own audio a voiceover replaces or lowers,
    /// for the veil on the Audio track — the composition's own ducks, so the
    /// veil shows exactly the level the mix plays.
    var replacedAudioSpans: [ReplacedAudioSpan] {
        guard !settings.voiceovers.isEmpty else { return [] }
        return VoiceoverPlanner.ducks(for: settings.voiceovers, clips: keptRanges,
                                      sourceDuration: sourceDuration)
            .map { ReplacedAudioSpan(outputStart: $0.start, outputEnd: $0.end, level: $0.level) }
    }

    /// Silences 3 s of the recording's audio at the playhead; drag its edges
    /// over the part to replace, then Record fills it with a new take.
    func addMuteAtPlayhead() {
        guard !voice.isBusy, sourceDuration >= 0.5 else { return }
        let (start, end) = segmentRange(at: currentSourceTime, length: 3)
        guard end - start > 0.1 else { return }
        insertVoiceovers([VoiceoverSegment(start: start, end: end, file: nil)], replacing: nil)
        flash("Section muted — drag its edges over the part to replace, then Record Here")
    }

    /// Adds new segments — the newest always wins: whatever already covered
    /// the same moments is trimmed back (or split) around them, exactly like
    /// a punch-in on a tape machine.
    func insertVoiceovers(_ added: [VoiceoverSegment], replacing id: UUID?) {
        guard !added.isEmpty else { return }
        beginTimelineEdit()
        var kept = settings.voiceovers
        if let id { kept.removeAll { $0.id == id } }
        settings.voiceovers = VoiceoverPlanner.carve(kept, around: added) + added
        selectedVoiceID = added.first?.id
        persistEdit()
    }

    func deleteSelectedVoice() {
        guard let id = selectedVoiceID, !voice.isBusy else { return }
        beginTimelineEdit()
        settings.voiceovers.removeAll { $0.id == id }
        selectedVoiceID = nil
        persistEdit()
        flash("Voiceover removed — the original audio is back")
    }

    func deleteVoice(id: UUID) { selectedVoiceID = id; deleteSelectedVoice() }

    func updateVoice(_ id: UUID, _ mutate: (inout VoiceoverSegment) -> Void) {
        guard let i = settings.voiceovers.firstIndex(where: { $0.id == id }) else { return }
        mutate(&settings.voiceovers[i])
    }

    /// How much of the recording's own audio stays under a take (one undo step).
    func setVoiceOriginalVolume(id: UUID, _ level: Double) {
        beginTimelineEdit()
        updateVoice(id) { $0.originalVolume = level }
        persistEdit()
    }
}

// MARK: - Punch-in carving

extension VoiceoverPlanner {
    /// `existing` with every moment covered by `added` cut out of it: segments
    /// fully covered disappear, overlapped ones are trimmed, and one that
    /// straddles a new segment is split in two. A trimmed head keeps its audio
    /// where it was by advancing `fileOffset`. Slivers under 50 ms are dropped.
    static func carve(_ existing: [VoiceoverSegment], around added: [VoiceoverSegment]) -> [VoiceoverSegment] {
        let holes = added.map { ($0.start, $0.end) }.filter { $0.1 > $0.0 }
        guard !holes.isEmpty else { return existing }
        var result: [VoiceoverSegment] = []
        for seg in existing {
            var pieces = [seg]
            for (h0, h1) in holes {
                var next: [VoiceoverSegment] = []
                for p in pieces {
                    guard h0 < p.end, h1 > p.start else { next.append(p); continue }
                    if h0 > p.start {
                        var left = p
                        left.end = h0
                        next.append(left)
                    }
                    if h1 < p.end {
                        var right = p
                        right.id = h0 > p.start ? UUID() : p.id
                        right.fileOffset = p.fileOffset + (h1 - p.start)
                        right.start = h1
                        next.append(right)
                    }
                }
                pieces = next
            }
            result += pieces.filter { $0.duration >= 0.05 }
        }
        return result
    }
}

// MARK: - What Remove Silence hears

extension AudioEnvelope {
    /// This (source-time) envelope as the edit will SOUND with its voiceovers:
    /// the recording's own level lowered wherever a segment ducks it, and each
    /// take's own level where it plays — the louder of the two standing in for
    /// their mix.
    ///
    /// Remove Silence has to listen to this, not to the raw recording: a new
    /// take pauses in different places than the narration it replaced, so
    /// cutting the OLD pauses cuts words out of the new take — and a muted
    /// stretch is silence however loud the cough under it was.
    ///
    /// A take whose waveform isn't known (still being analysed, or unreadable)
    /// counts as speech: never cut blind.
    func withVoiceovers(_ segments: [VoiceoverSegment], takes: [String: AudioEnvelope]) -> AudioEnvelope {
        guard !segments.isEmpty, !peakDB.isEmpty else { return self }
        let floor = Self.silenceFloorDB
        var peak = peakDB, rms = rmsDB
        func gainDB(_ g: Double) -> Float { g <= 1e-5 ? -.infinity : Float(20 * log10(g)) }
        func hops(_ seg: VoiceoverSegment) -> Range<Int> {
            let a = max(0, Int((seg.start * hopsPerSecond).rounded(.down)))
            let b = min(peak.count, Int((seg.end * hopsPerSecond).rounded(.up)))
            return a..<max(a, b)
        }

        // 1. The original, lowered where segments duck it — the deepest duck wins.
        var duck = [Float](repeating: 0, count: peak.count)
        for seg in segments where seg.effectiveOriginalVolume < VoiceoverPlanner.untouchedLevel {
            let g = gainDB(seg.effectiveOriginalVolume)
            for i in hops(seg) { duck[i] = min(duck[i], g) }
        }
        for i in peak.indices where duck[i] < 0 {
            peak[i] = max(floor, peak[i] + duck[i])
            rms[i] = max(floor, rms[i] + duck[i])
        }

        // 2. Each take at its own level, where its file has sound.
        let half = 0.5 / hopsPerSecond
        for seg in segments {
            guard let file = seg.file else { continue }
            let g = gainDB(seg.effectiveVolume)
            let take = takes[file]
            for i in hops(seg) {
                var p: Float = 0, r: Float = 0          // unknown take: assume speech
                if let take {
                    let ft = seg.fileOffset + ((Double(i) + 0.5) / hopsPerSecond - seg.start)
                    guard ft >= 0, ft <= take.duration else { continue }
                    let level = take.levels(from: ft - half, to: ft + half)
                    p = Float(level.peak) + g
                    r = Float(level.rms) + g
                }
                peak[i] = max(peak[i], max(floor, p))
                rms[i] = max(rms[i], max(floor, r))
            }
        }
        return AudioEnvelope(hopsPerSecond: hopsPerSecond, duration: duration, peakDB: peak, rmsDB: rms)
    }
}
