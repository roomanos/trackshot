import SwiftUI
import AVFoundation
import AVKit
import Combine
import CoreImage
import UniformTypeIdentifiers

@MainActor
final class EditorModel: ObservableObject {
    @Published var settings = ComposeSettings() {
        didSet { if settings != oldValue { rebuildComposition() } }
    }
    /// Kept sections in source time; edits rebuild the concatenated composition.
    @Published var keptRanges: [KeptRange] = [] {
        didSet {
            guard keptRanges != oldValue else { return }
            rebuildComposition()
            // The silence preview is drawn against the CURRENT clips, so a trim
            // made while the panel is open must re-plan.
            if showSilencePanel { recomputeSilencePlan() }
        }
    }
    @Published var selectedClipID: UUID? {
        didSet { if selectedClipID != nil { selectedSegmentID = nil; selectedLayoutID = nil; selectedTextID = nil ; selectedBlurID = nil; selectedVoiceID = nil } }
    }
    @Published var selectedLayoutID: UUID? {
        didSet { if selectedLayoutID != nil { selectedClipID = nil; selectedSegmentID = nil; selectedTextID = nil ; selectedBlurID = nil; selectedVoiceID = nil } }
    }
    @Published var selectedTextID: UUID? {
        didSet { if selectedTextID != nil { selectedClipID = nil; selectedSegmentID = nil; selectedLayoutID = nil; selectedBlurID = nil; selectedVoiceID = nil } }
    }
    @Published var selectedBlurID: UUID? {
        didSet { if selectedBlurID != nil { selectedClipID = nil; selectedSegmentID = nil; selectedLayoutID = nil; selectedTextID = nil; selectedVoiceID = nil } }
    }
    /// A voiceover take or muted section on the Voiceover track.
    @Published var selectedVoiceID: UUID? {
        didSet { if selectedVoiceID != nil { selectedClipID = nil; selectedSegmentID = nil; selectedLayoutID = nil; selectedTextID = nil; selectedBlurID = nil } }
    }
    @Published var musicURL: URL? { didSet { if musicURL != oldValue { rebuildComposition() } } }
    @Published var musicVolume: Double = 0.3 { didSet { if musicVolume != oldValue { rebuildComposition() } } }
    @Published private(set) var currentTime: Double = 0   // output (composition) time
    @Published private(set) var outputDuration: Double = 0
    @Published private(set) var isPlaying = false
    @Published private(set) var isExporting = false
    @Published private(set) var exportProgress: Double = 0
    @Published var statusMessage: String?
    @Published private(set) var lastExportURL: URL?
    @Published private(set) var isPreparingPreview = false
    @Published private(set) var filmstrip: [NSImage] = []
    @Published private(set) var loadError: String?

    /// The recording's audio, mixed down to one envelope (system audio + mic,
    /// or an imported clip's own track) — the waveform row and the silence
    /// detector both read this.
    @Published private(set) var audioEnvelope: AudioEnvelope?
    @Published private(set) var audioState: AudioTrackState = .analyzing(0)
    /// Remove Silence: the panel, the settings it edits and the plan they
    /// produce. The plan is recomputed on every change so the waveform can
    /// preview the cuts before the user commits to them.
    @Published var showSilencePanel = false
    @Published var silenceOptions = SilenceOptions() {
        didSet {
            guard silenceOptions != oldValue else { return }
            recomputeSilencePlan()
            saveSilenceDefaults()
        }
    }
    @Published private(set) var silencePlan: SilencePlan?

    @Published var exportFPS = 60
    @Published var exportHEVC = false
    @Published var exportFormat: ExportFormat = .mp4
    @Published var selectedSegmentID: UUID? {
        didSet { if selectedSegmentID != nil { selectedClipID = nil; selectedLayoutID = nil; selectedTextID = nil ; selectedBlurID = nil; selectedVoiceID = nil } }
    }
    @Published private(set) var canUndo = false
    @Published private(set) var canRedo = false

    enum ExportFormat: String, CaseIterable, Identifiable {
        case mp4 = "MP4"
        case gif = "GIF"
        var id: String { rawValue }
        var ext: String { self == .gif ? "gif" : "mp4" }
    }

    let player = AVPlayer()
    /// Voiceover punch-in: recording state, takes on disk, their waveforms.
    private(set) lazy var voice = VoiceoverController(model: self)
    private(set) var session: RecordingSession?
    private(set) var events: EventsFile?
    private(set) var sourceDuration: Double = 0

    var clipMap: ClipMap { ClipMap(ranges: keptRanges, fullDuration: sourceDuration) }

    /// Shared source↔output mapping the timeline bars draw through, so the
    /// clips, zoom and scene tracks all stay aligned after cuts.
    var timelineMapping: TimelineMapping {
        TimelineMapping(map: clipMap, sourceDuration: max(0.1, sourceDuration))
    }
    /// Current position expressed in source time (for the clips timeline/playhead).
    var currentSourceTime: Double { clipMap.sourceTime(forOutput: currentTime) }

    private var asset: AVURLAsset?
    private var rebuildTask: Task<Void, Never>?
    private var audioTask: Task<Void, Never>?
    private var cancelHandler: (() -> Void)?
    /// Snapshots of the full edit state (settings carries the zoom/scene/text
    /// segments AND the visual styling) taken before each edit, for ⌘Z / ⌘⇧Z.
    /// Styling is included on purpose: a style preset that wipes your look must
    /// be as undoable as a trim.
    private var undoStack: [(settings: ComposeSettings, ranges: [KeptRange])] = []
    private var redoStack: [(settings: ComposeSettings, ranges: [KeptRange])] = []
    private var timeObserver: Any?
    private var cancellables = Set<AnyCancellable>()

    /// Shared GPU context for live playback compositing.
    private static let playbackContext = CIContext(options: [.cacheIntermediates: false])

    init() {
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(value: 1, timescale: 30), queue: .main) { [weak self] time in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.currentTime = time.seconds
                self.voice.playheadMoved(to: time.seconds)
                // Loop playback over the whole trimmed output — never under a
                // voiceover take, which ends with the video instead.
                if self.isPlaying, !self.voice.isBusy, self.outputDuration > 0.1,
                   time.seconds >= self.outputDuration - 0.02 {
                    self.seek(to: 0)
                }
            }
        }
        player.publisher(for: \.timeControlStatus)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] status in self?.isPlaying = (status == .playing) }
            .store(in: &cancellables)
        // The editor reads the recording phase for its disabled states — and
        // only that: the meter, the live take and the waveforms are drawn by
        // views that observe the controller themselves, so the mic level
        // doesn't re-render the whole editor twenty times a second.
        voice.$phase
            .removeDuplicates()
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)

        // "How long is a pause" and "how much breathing room" are the user's
        // taste, not the recording's, so they carry over between projects. The
        // threshold is not: it's re-derived from each recording's noise floor.
        let d = UserDefaults.standard
        if d.object(forKey: Self.minPauseKey) != nil {
            silenceOptions.minSilence = min(max(SilenceOptions.minSilenceRange.lowerBound,
                                                d.double(forKey: Self.minPauseKey)),
                                            SilenceOptions.minSilenceRange.upperBound)
        }
        if d.object(forKey: Self.paddingKey) != nil {
            silenceOptions.padding = min(max(SilenceOptions.paddingRange.lowerBound,
                                             d.double(forKey: Self.paddingKey)),
                                         SilenceOptions.paddingRange.upperBound)
        }
    }

    private static let minPauseKey = "silenceMinPause"
    private static let paddingKey = "silencePadding"

    private func saveSilenceDefaults() {
        UserDefaults.standard.set(silenceOptions.minSilence, forKey: Self.minPauseKey)
        UserDefaults.standard.set(silenceOptions.padding, forKey: Self.paddingKey)
    }

    deinit {
        if let timeObserver { player.removeTimeObserver(timeObserver) }
    }

    /// No preview, thumbnails or waveform: the automation tools use the model
    /// for its edit state and export only. (The preview compositor's config is
    /// process-global, so a second model building one would hijack the editor's.)
    private(set) var isHeadless = false

    /// Re-reads the project after something else changed it on disk.
    func reload() {
        guard let session else { return }
        self.session = nil
        load(session: session)
    }

    func load(session: RecordingSession, headless: Bool = false) {
        guard session.id != self.session?.id else { return }
        isHeadless = headless
        voice.reset()   // a take in progress belongs to the recording being left
        self.session = session
        statusMessage = nil
        player.pause()
        loadError = nil
        // Don't carry the previous recording's export state onto this one
        // (stale Reveal/Share buttons, leftover progress).
        lastExportURL = nil
        exportProgress = 0
        cancelHandler = nil
        undoStack = []
        redoStack = []
        canUndo = false
        canRedo = false
        outputDuration = 0   // poster shows until the first rebuild lands
        previewComposer = nil
        audioTask?.cancel()
        audioEnvelope = nil
        silencePlan = nil
        showSilencePanel = false
        audioState = .analyzing(0)
        do {
            let events = try session.loadEvents()
            self.events = events
            sourceDuration = events.meta.duration

            let asset = AVURLAsset(url: session.videoURL)
            self.asset = asset

            // Fresh defaults for every recording — without this, the previous
            // recording's styling (background, padding, camera…) silently
            // bled into the next one opened in the same run.
            settings = ComposeSettings()
            // TrackShot is free: exports never carry a watermark.
            settings.showWatermark = false

            // Restore a saved edit, or seed defaults: one full clip + the
            // click-based zoom suggestion the user can then tweak.
            if let edit = session.loadEdit() {
                settings.zoom.enabled = edit.zoomEnabled
                settings.zoomSegments = edit.zoomSegments
                settings.layoutSegments = edit.layoutSegments ?? []
                settings.textSegments = edit.textSegments ?? []
                settings.blurRegions = edit.blurRegions ?? []
                settings.voiceovers = edit.voiceovers ?? []
                settings.avatar = edit.avatar
                if !headless {
                    VoiceoverController.removeOrphanTakes(in: session.folderURL, keeping: settings.voiceovers)
                }
                if let st = edit.sceneTransition { settings.sceneTransition = st }
                if let bd = edit.cameraBackdrop, let b = CameraBackdrop(rawValue: bd) {
                    settings.cameraBackdrop = b
                }
                if let cs = edit.cameraScene { settings.cameraScene = cs }
                if let st = edit.style { apply(st) }
                keptRanges = edit.keptRanges ?? [KeptRange(start: 0, end: sourceDuration)]
                if let mp = edit.musicPath {
                    let stored = URL(fileURLWithPath: mp)
                    if FileManager.default.fileExists(atPath: mp) {
                        musicURL = stored
                    } else if let lib = MusicLibrary.tracks.first(where: { $0.id == stored.lastPathComponent }) {
                        musicURL = lib.url   // bundled track — resolve fresh (the app may have moved)
                    }
                }
                if let mv = edit.musicVolume { musicVolume = mv }
            } else {
                settings.zoomSegments = Self.initialZoomSegments(events: events, zoom: settings.zoom)
                settings.layoutSegments = []
                settings.textSegments = []
                settings.blurRegions = []
                settings.voiceovers = []
                settings.avatar = nil
                // No edit.json at all (not a damaged one): any take here is a
                // leftover from a recording that never got saved.
                if !headless, !FileManager.default.fileExists(atPath: session.editURL.path) {
                    VoiceoverController.removeOrphanTakes(in: session.folderURL, keeping: [])
                }
                keptRanges = [KeptRange(start: 0, end: sourceDuration)]
            }
            selectedSegmentID = nil
            selectedClipID = nil
            selectedLayoutID = nil
            selectedBlurID = nil
            selectedVoiceID = nil
            guard !headless else { return }
            voice.refreshTakes(settings.voiceovers)
            filmstrip = []
            generateFilmstrip()
            analyzeAudio()

            rebuildComposition(debounce: false)
        } catch {
            self.events = nil
            self.asset = nil
            audioState = .failed
            player.replaceCurrentItem(with: nil)
            loadError = "This recording couldn’t be opened — its data may be missing or damaged."
        }
    }

    /// Restores a saved visual look onto fresh default settings — absent
    /// fields keep the default, so old documents stay valid forever.
    private func apply(_ st: StyleDocument) {
        if let v = st.background { settings.background = v }
        if let v = st.backgroundBlur { settings.backgroundBlur = v }
        if let v = st.paddingFraction { settings.paddingFraction = v }
        if let v = st.cornerRadius { settings.cornerRadius = v }
        if let v = st.shadow { settings.shadow = v }
        if let v = st.windowFrame, let w = WindowFrameStyle(rawValue: v) { settings.windowFrame = w }
        if let v = st.aspect, let a = CanvasAspect(rawValue: v) { settings.aspect = a }
        if let v = st.zoomMaxZoom { settings.zoom.maxZoom = v }
        if let v = st.cursorSize { settings.cursorSize = v }
        if let v = st.cursorSmoothing { settings.cursorSmoothing = v }
        if let v = st.hideCursor { settings.hideCursor = v }
        if let v = st.clickRipples { settings.clickRipples = v }
        if let v = st.cursorHalo { settings.cursorHalo = v }
        if let v = st.clickSound { settings.clickSound = v }
        if let v = st.cursorSpotlight { settings.cursorSpotlight = v }
        if let v = st.spotlightDim { settings.spotlightDim = v }
        if let v = st.showKeystrokes { settings.showKeystrokes = v }
        if let v = st.cameraEnabled { settings.cameraEnabled = v }
        if let v = st.cameraPosition, let p = PiPPosition(rawValue: v) { settings.cameraPosition = p }
        if let v = st.cameraSize { settings.cameraSize = v }
        if let v = st.cameraShape, let shape = CameraShape(rawValue: v) {
            settings.cameraShape = shape
        } else if let v = st.cameraCircle {
            // Saved before shapes existed: keep its circle / rounded bubble
            // and the thin white rim it always had.
            settings.cameraShape = v ? .circle : .rounded
            settings.cameraBorder = .white
            settings.cameraBorderWidth = 2
        }
        if let v = st.cameraBorder, let b = CameraBorder(rawValue: v) { settings.cameraBorder = b }
        if let v = st.cameraBorderWidth { settings.cameraBorderWidth = v }
        if let v = st.cameraShadow { settings.cameraShadow = v }
    }

    /// Generates a filmstrip of thumbnails across the source for the timeline.
    private func generateFilmstrip() {
        guard let session, sourceDuration > 0.1 else { return }
        let url = session.videoURL
        let dur = sourceDuration
        let count = 16
        let sid = session.id
        Task.detached(priority: .utility) {
            let gen = AVAssetImageGenerator(asset: AVURLAsset(url: url))
            gen.appliesPreferredTrackTransform = true
            gen.maximumSize = CGSize(width: 240, height: 150)
            gen.requestedTimeToleranceBefore = .positiveInfinity
            gen.requestedTimeToleranceAfter = .positiveInfinity
            var images: [NSImage] = []
            for i in 0..<count {
                let t = dur * (Double(i) + 0.5) / Double(count)
                if let cg = try? gen.copyCGImage(at: CMTime(seconds: t, preferredTimescale: 600), actualTime: nil) {
                    images.append(NSImage(cgImage: cg, size: .zero))
                }
            }
            // Only paint these thumbnails if we're still on the same recording —
            // a slower generation for a previous session must not overwrite this one.
            await MainActor.run { [weak self] in
                guard self?.session?.id == sid else { return }
                self?.filmstrip = images
            }
        }
    }

    // MARK: - Audio analysis (waveform + silence)

    /// Reduces the recording's audio to a loudness envelope, once. Decoding a
    /// long track isn't instant, so the result is cached next to the recording
    /// and reopening a project paints the waveform immediately.
    private func analyzeAudio() {
        guard let session, sourceDuration > 0.1 else { return }
        audioTask?.cancel()
        let url = session.videoURL
        let cacheURL = session.waveformURL
        let dur = sourceDuration
        let sid = session.id

        if let cached = AudioEnvelopeStore.load(from: cacheURL, expectedDuration: dur) {
            adopt(cached)
            return
        }

        audioState = .analyzing(0)
        audioTask = Task.detached(priority: .utility) { [weak self] in
            let outcome = await AudioWaveformExtractor.analyze(url: url, duration: dur) { p in
                Task { @MainActor [weak self] in
                    guard let self, self.session?.id == sid else { return }
                    if case .analyzing = self.audioState { self.audioState = .analyzing(p) }
                }
            }
            guard !Task.isCancelled else { return }
            if case .ready(let env) = outcome {
                AudioEnvelopeStore.save(env, to: cacheURL)
            }
            await MainActor.run { [weak self] in
                // A slower analysis for a previous recording must not paint
                // over this one — same guard the filmstrip uses.
                guard let self, self.session?.id == sid else { return }
                switch outcome {
                case .ready(let env): self.adopt(env)
                case .noAudio:        self.audioState = .noAudio
                case .failed:         self.audioState = .failed
                }
            }
        }
    }

    private func adopt(_ envelope: AudioEnvelope) {
        audioEnvelope = envelope
        audioState = envelope.isEssentiallySilent ? .silent : .ready
        // Seed the threshold from THIS recording's noise floor, so the first
        // thing the panel shows is already a sensible plan.
        silenceOptions.thresholdDB = envelope.suggestedThresholdDB
        recomputeSilencePlan()
    }

    /// True when there is audible sound to trim against.
    var canRemoveSilence: Bool { audioState == .ready && audioEnvelope != nil }

    var silenceButtonHelp: String {
        switch audioState {
        case .noAudio:   return "This recording has no audio"
        case .silent:    return "This recording’s audio is silent"
        case .failed:    return "This recording’s audio couldn’t be read"
        case .analyzing: return "Reading the audio…"
        case .ready:     return "Cut the quiet gaps out of the timeline"
        }
    }

    /// Source-time stretches the pending plan would delete — drawn on the
    /// waveform only while the panel is open.
    var silencePreviewCuts: [SilenceSpan] {
        showSilencePanel ? (silencePlan?.cuts ?? []) : []
    }

    func recomputeSilencePlan() {
        guard let envelope = audioEnvelope, !envelope.isEssentiallySilent else {
            silencePlan = nil
            return
        }
        // Listen to the edit as it SOUNDS: where a voiceover replaces the old
        // narration, the old pauses mean nothing — cutting them would cut
        // words out of the new take.
        let heard = settings.voiceovers.isEmpty
            ? envelope : envelope.withVoiceovers(settings.voiceovers, takes: voice.envelopes)
        silencePlan = SilenceDetector.plan(clips: keptRanges, sourceDuration: sourceDuration,
                                           envelope: heard, options: silenceOptions)
    }

    func openSilencePanel() {
        guard canRemoveSilence else { return }
        recomputeSilencePlan()   // clips may have changed since it was last open
        showSilencePanel = true
    }

    /// Applies the previewed plan. The plan is an INTERSECTION of the current
    /// clips with the parts that carry sound, so existing trims survive and
    /// each surviving piece inherits its parent clip's speed — removing silence
    /// refines an edit instead of throwing it away.
    func applySilencePlan() {
        guard let plan = silencePlan else { return }
        guard !plan.removesEverything else {
            flash("That threshold would remove the whole recording")
            return
        }
        guard !plan.isEmpty else {
            flash("No silence to remove at this setting")
            return
        }
        snapshotForUndo()
        keptRanges = plan.keep
        selectedClipID = nil
        showSilencePanel = false
        persistEdit()
        seek(to: 0)
        flash("Removed \(SilenceTrimPanel.duration(plan.removedSeconds)) of silence — \(plan.keep.count) clips")
    }

    // MARK: - Live preview composition

    private func rebuildComposition(debounce: Bool = true) {
        guard !isHeadless, let events, let asset else { return }
        rebuildTask?.cancel()
        let currentSettings = settings
        let ranges = keptRanges
        let srcDur = sourceDuration
        let cameraAsset = (session?.hasCamera ?? false) ? AVURLAsset(url: session!.cameraURL) : nil
        let cameraDelay = events.meta.cameraDelay ?? 0
        let musicAsset = musicURL.map { AVURLAsset(url: $0) }
        let musicVol = Float(musicVolume)
        let clickTimes = currentSettings.clickSound ? events.clicks.map(\.t) : []
        let voiceovers = currentSettings.voiceovers
        let voiceoverFolder = session?.folderURL
        isPreparingPreview = true
        rebuildTask = Task { [weak self] in
            if debounce {
                try? await Task.sleep(nanoseconds: 120_000_000)
            }
            guard let self, !Task.isCancelled else { return }

            // Build the concatenated (trimmed) composition, incl. camera + music.
            let clickAsset = clickTimes.isEmpty ? nil : ClickSoundLibrary.asset
            guard let built = try? await ClipCompositionBuilder.build(
                asset: asset, keptRanges: ranges, fullDuration: srcDur,
                cameraAsset: cameraAsset, cameraDelay: cameraDelay,
                musicAsset: musicAsset, musicVolume: musicVol,
                clickSoundAsset: clickAsset, clickTimes: clickTimes,
                voiceovers: voiceovers, voiceoverFolder: voiceoverFolder) else {
                // Build failed (e.g. a damaged/incomplete video track after a
                // crash). Don't leave the "Updating preview…" spinner stuck
                // forever — clear it and surface the failure. Skip if a newer
                // rebuild superseded us; that task now owns the flag.
                if !Task.isCancelled {
                    self.isPreparingPreview = false
                    self.loadError = "This recording’s video couldn’t be prepared for editing — the file may be incomplete or damaged."
                }
                return
            }
            let clipMap = built.clipMap
            // A newer rebuild may have superseded us while the (uncancellable)
            // composition build ran — bail before touching previewComposer and
            // the process-global compositor config, or the preview renders the
            // new item through this task's stale composer/clip map.
            guard !Task.isCancelled else { return }

            var previewSettings = currentSettings
            previewSettings.resolutionCap = min(previewSettings.resolutionCap ?? 10_000, 1600)
            previewSettings.keptRanges = ranges
            let avatar = await AvatarPerformer.make(settings: currentSettings, clips: ranges,
                                                    folder: voiceoverFolder, recording: asset.url)
            guard !Task.isCancelled else { return }
            let composer = FrameComposer(events: events, settings: previewSettings,
                                         ciContext: Self.playbackContext,
                                         sourceFolder: voiceoverFolder, avatar: avatar)

            let vidComp = AVMutableVideoComposition()
            vidComp.customVideoCompositorClass = PiPVideoCompositor.self
            vidComp.renderSize = CGSize(width: composer.canvasW, height: composer.canvasH)
            vidComp.frameDuration = CMTime(value: 1, timescale: 60)
            let instruction = AVMutableVideoCompositionInstruction()
            instruction.timeRange = CMTimeRange(start: .zero, duration: built.composition.duration)
            var layers: [AVMutableVideoCompositionLayerInstruction] = []
            if let s = built.composition.track(withTrackID: built.screenTrackID) {
                layers.append(AVMutableVideoCompositionLayerInstruction(assetTrack: s))
            }
            if let camID = built.cameraTrackID, let c = built.composition.track(withTrackID: camID) {
                layers.append(AVMutableVideoCompositionLayerInstruction(assetTrack: c))
            }
            instruction.layerInstructions = layers
            vidComp.instructions = [instruction]

            // A voiceover take is pinned to the CURRENT item's clock once its
            // flow has seeked the picture; swapping the item then would throw
            // the take out of sync. Before that point the flow waits for THIS
            // rebuild to land instead (the editor locks editing while a take
            // runs, so this only ever holds a rebuild already on its way).
            while self.voice.pinsPlayerItem, !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            guard !Task.isCancelled else { return }
            // The composer and the process-global compositor config switch
            // together with the item, never earlier: the item still playing
            // must be drawn through ITS clip map.
            self.previewComposer = composer   // powers on-canvas text dragging
            // A custom compositor feeds both tracks to FrameComposer.
            PiPVideoCompositor.setConfig(.init(
                composer: composer, clipMap: clipMap,
                screenTrackID: built.screenTrackID, cameraTrackID: built.cameraTrackID,
                ciContext: Self.playbackContext,
                screenTransform: built.screenTransform))
            // Preserve the user's place across the rebuild instead of snapping
            // back to 0 on every edit. For settings-only edits the timeline is
            // unchanged so this is exact; for trims it's clamped to the new length.
            let resumeTime = self.currentTime
            let wasPlaying = self.isPlaying
            let item = AVPlayerItem(asset: built.composition)
            item.videoComposition = vidComp
            item.audioMix = built.audioMix   // background-music volume
            self.player.replaceCurrentItem(with: item)
            self.outputDuration = clipMap.outputDuration
            let target = max(0, min(resumeTime, clipMap.outputDuration))
            if target > 0.05 { self.seek(to: target) }
            if wasPlaying { self.player.play() }
            self.isPreparingPreview = false
        }
    }

    // MARK: - Playback

    func togglePlayback() {
        if voice.isRecording { voice.finishRecording(); return }
        guard !voice.isBusy else { return }
        if isPlaying {
            player.pause()
        } else {
            if currentTime >= outputDuration - 0.05 { seek(to: 0) }
            player.play()
        }
    }

    // Coalesced "chase" seeking: interactive scrubs use a ~1-frame tolerance and
    // never queue up (the newest target always wins), so the preview tracks the
    // pointer instantly instead of grinding through an exact decode per tick. A
    // final `precise` seek lands the exact frame when the gesture settles.
    private var isSeekInProgress = false
    private var chaseTime: CMTime = .zero
    private var chaseTolerance: CMTime = .zero

    func seek(to t: Double, precise: Bool = true) {
        let clamped = max(0, min(t, max(0.1, outputDuration)))
        currentTime = clamped                                   // optimistic: playhead jumps now
        chaseTime = CMTime(seconds: clamped, preferredTimescale: 600)
        chaseTolerance = precise ? .zero : CMTime(value: 1, timescale: 30)
        if !isSeekInProgress { actuateSeek() }
    }

    private func actuateSeek() {
        isSeekInProgress = true
        let target = chaseTime
        player.seek(to: target, toleranceBefore: chaseTolerance, toleranceAfter: chaseTolerance) { [weak self] _ in
            guard let self else { return }
            if CMTimeCompare(self.chaseTime, target) == 0 { self.isSeekInProgress = false }
            else { self.actuateSeek() }   // a newer scrub target arrived mid-seek
        }
    }

    /// Exact seek that returns once the frame is there — the voiceover flow
    /// must know the picture sits at the take's start before it starts it.
    func seekExactly(to t: Double) async {
        let clamped = max(0, min(t, max(0.1, outputDuration)))
        currentTime = clamped
        _ = await player.seek(to: CMTime(seconds: clamped, preferredTimescale: 600),
                              toleranceBefore: .zero, toleranceAfter: .zero)
    }

    /// Waits (bounded) for a pending preview rebuild to land.
    func waitForPreviewToSettle() async {
        for _ in 0..<80 where isPreparingPreview {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    func stepFrame(by frames: Int) {
        player.pause()
        // Native, frame-exact step — no seek machinery, no fps assumption.
        if let item = player.currentItem,
           (frames > 0 && item.canStepForward) || (frames < 0 && item.canStepBackward) {
            item.step(byCount: frames)
        } else {
            seek(to: min(max(0, currentTime + Double(frames) / 60.0), outputDuration))
        }
    }

    /// Seek to a source-time position (from a timeline), snapping into the
    /// nearest kept range if it lands in a cut. `precise: false` while scrubbing.
    func seekToSource(_ srcT: Double, precise: Bool = true) {
        let map = clipMap
        if let out = map.outputTime(forSource: srcT) {
            seek(to: out, precise: precise)
        } else if let nearest = keptRanges.sorted(by: { $0.start < $1.start })
            .min(by: { abs(($0.start + $0.end) / 2 - srcT) < abs(($1.start + $1.end) / 2 - srcT) }),
            let out = map.outputTime(forSource: nearest.start) {
            seek(to: out, precise: precise)
        }
    }

    // MARK: - Undo (destructive edits)

    /// Captures the current clips + zooms so the next destructive edit can be
    /// reverted with ⌘Z. Call BEFORE mutating.
    private func snapshotForUndo() {
        let now = (settings: settings, ranges: keptRanges)
        // Skip no-op duplicates (e.g. a slider gesture that never moved).
        if let top = undoStack.last, top == now { return }
        undoStack.append(now)
        if undoStack.count > 50 { undoStack.removeFirst() }
        redoStack = []   // a new edit invalidates the redo branch
        canUndo = true
        canRedo = false
    }

    /// Reverts the last edit — timeline AND styling (trims, deletes, style
    /// presets, colors, positions). ⌘⇧Z steps forward again.
    func undo() {
        guard let last = undoStack.popLast() else { return }
        redoStack.append((settings, keptRanges))
        restore(last)
        canUndo = !undoStack.isEmpty
        canRedo = true
    }

    func redo() {
        guard let next = redoStack.popLast() else { return }
        undoStack.append((settings, keptRanges))
        restore(next)
        canUndo = true
        canRedo = !redoStack.isEmpty
    }

    private func restore(_ state: (settings: ComposeSettings, ranges: [KeptRange])) {
        settings = state.settings
        keptRanges = state.ranges
        selectedClipID = nil
        selectedSegmentID = nil
        selectedLayoutID = nil
        selectedTextID = nil
        selectedBlurID = nil
        selectedVoiceID = nil
        voice.refreshTakes(settings.voiceovers)
        persistEdit()
    }

    /// Snapshot before a direct edit gesture — a timeline drag, a style
    /// slider, a settings toggle, a preview text drag, or opening a
    /// style/position popover — so those edits are undoable too, not just
    /// delete/split. Callers invoke this once at the start of the gesture
    /// (duplicates are dropped).
    func beginTimelineEdit() { snapshotForUndo() }

    /// One-tap style preset — snapshotted so ⌘Z brings the old look back.
    func applyStylePreset(_ preset: StylePreset) {
        snapshotForUndo()
        preset.apply(&settings)
        persistEdit()
        flash("\(preset.name) style")
    }

    private var flashTask: Task<Void, Never>?
    /// Shows a brief status message that auto-clears — feedback for structural edits.
    func flash(_ message: String) {
        statusMessage = message
        flashTask?.cancel()
        flashTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_200_000_000)
            if !Task.isCancelled { self?.statusMessage = nil }
        }
    }

    // MARK: - Clip (multi-trim) editing

    var selectedClip: KeptRange? {
        guard let id = selectedClipID else { return nil }
        return keptRanges.first { $0.id == id }
    }

    /// True when the playhead sits inside a clip (not on an edge / in a cut), so
    /// Split can produce a result. Drives the Split control's enabled state.
    var canSplit: Bool {
        let t = currentSourceTime
        return keptRanges.contains { t > $0.start + 0.1 && t < $0.end - 0.1 }
    }

    /// Delete whatever is selected (scene/zoom/text take priority), for the Delete key.
    func deleteSelection() {
        if selectedLayoutID != nil { deleteSelectedScene() }
        else if selectedSegmentID != nil { deleteSelectedSegment() }
        else if selectedTextID != nil { deleteSelectedText() }
        else if selectedBlurID != nil { deleteSelectedBlur() }
        else if selectedVoiceID != nil { deleteSelectedVoice() }
        else if selectedClipID != nil {
            if keptRanges.count > 1 { deleteSelectedClip() }
            else { flash("Can't delete the only clip — split it first (S)") }
        }
    }

    var hasSelection: Bool {
        selectedLayoutID != nil || selectedSegmentID != nil || selectedTextID != nil
            || selectedBlurID != nil || selectedVoiceID != nil
            || (selectedClipID != nil && keptRanges.count > 1)
    }

    // MARK: - Text overlays (caption / lower third / title)

    var selectedText: TextSegment? {
        guard let id = selectedTextID else { return nil }
        return settings.textSegments.first { $0.id == id }
    }

    func addText(style: TextStyle) {
        snapshotForUndo()
        let (start, end) = segmentRange(at: currentSourceTime, length: style.defaultDuration)
        let seg: TextSegment
        switch style {
        case .caption:    seg = TextSegment(start: start, end: end, text: "Your caption", style: style)
        case .lowerThird: seg = TextSegment(start: start, end: end, text: "Name", subtext: "Title", style: style)
        case .title:      seg = TextSegment(start: start, end: end, text: "Big title", style: style)
        }
        settings.textSegments.append(seg)
        selectedTextID = seg.id
        persistEdit()
        flash("\(style.label) added — type the text on the right of the track")
    }

    func deleteSelectedText() {
        guard let id = selectedTextID else { return }
        snapshotForUndo()
        settings.textSegments.removeAll { $0.id == id }
        selectedTextID = nil
        persistEdit()
        flash("Text removed")
    }

    func deleteText(id: UUID) { selectedTextID = id; deleteSelectedText() }

    func updateText(_ id: UUID, _ mutate: (inout TextSegment) -> Void) {
        guard let i = settings.textSegments.firstIndex(where: { $0.id == id }) else { return }
        mutate(&settings.textSegments[i])
    }

    // MARK: - Blur regions (hide a password, an email, a customer name)

    var selectedBlur: BlurRegion? {
        guard let id = selectedBlurID else { return nil }
        return settings.blurRegions.first { $0.id == id }
    }

    /// Adds a region centred on the frame, covering a comfortable slab the user
    /// then drags into place. Sized in source pixels so it lands the same on any
    /// recording resolution.
    func addBlurRegion(style: RedactStyle = .blur) {
        guard let events else { return }
        snapshotForUndo()
        let (start, end) = segmentRange(at: currentSourceTime, length: 3)
        let w = Double(events.meta.pixelWidth), h = Double(events.meta.pixelHeight)
        let rw = w * 0.28, rh = h * 0.10
        // Cascade off whatever already covers this moment: a second blur added
        // over the same stretch must not land exactly on top of the first,
        // where it can't be grabbed on the canvas. (On the timeline the track
        // stacks them into their own lanes.)
        let stacked = Double(settings.blurRegions.filter { $0.end > start && $0.start < end }.count)
        let step = min(w, h) * 0.035 * stacked
        let region = BlurRegion(start: start, end: end,
                                x: min(max(0, (w - rw) / 2 + step), w - rw),
                                y: min(max(0, (h - rh) / 2 + step), h - rh),
                                width: rw, height: rh, style: style)
        settings.blurRegions.append(region)
        selectedBlurID = region.id
        persistEdit()
        flash("Blur added — drag it over what you want to hide")
    }

    func deleteSelectedBlur() {
        guard let id = selectedBlurID else { return }
        snapshotForUndo()
        settings.blurRegions.removeAll { $0.id == id }
        selectedBlurID = nil
        persistEdit()
        flash("Blur removed")
    }

    func deleteBlur(id: UUID) { selectedBlurID = id; deleteSelectedBlur() }

    func updateBlur(_ id: UUID, _ mutate: (inout BlurRegion) -> Void) {
        guard let i = settings.blurRegions.firstIndex(where: { $0.id == id }) else { return }
        mutate(&settings.blurRegions[i])
    }

    func setBlurStyle(id: UUID, _ style: RedactStyle) {
        snapshotForUndo()
        updateBlur(id) { $0.style = style }
        persistEdit()
    }

    /// Canvas frames of the regions live at the playhead, mapped through the
    /// same zoom the preview is showing.
    func blurFrames() -> [(id: UUID, frame: CGRect)] {
        guard let comp = previewComposer else { return [] }
        let vp = comp.viewport(at: currentSourceTime)
        return comp.blurFrames(at: currentSourceTime, z: vp.z, viewOrigin: vp.origin)
    }

    func blurFrame(id: UUID) -> CGRect? {
        blurFrames().first { $0.id == id }?.frame
    }

    /// The topmost region under a canvas point (later regions draw on top).
    func blurID(atCanvasPoint p: CGPoint) -> UUID? {
        blurFrames().last { $0.frame.insetBy(dx: -6, dy: -6).contains(p) }?.id
    }

    /// Writes a canvas-space rect back to the region as source pixels, clamped
    /// to the frame so a region can never drift off the recording.
    func setBlurCanvasRect(id: UUID, _ r: CGRect) {
        guard let comp = previewComposer, let events else { return }
        let vp = comp.viewport(at: currentSourceTime)
        // Canvas rect corners -> source px (top-left origin).
        let topLeft = comp.toSource(CGPoint(x: r.minX, y: r.maxY), z: vp.z, viewOrigin: vp.origin)
        let bottomRight = comp.toSource(CGPoint(x: r.maxX, y: r.minY), z: vp.z, viewOrigin: vp.origin)
        let w = Double(events.meta.pixelWidth), h = Double(events.meta.pixelHeight)
        let x0 = min(max(0, Double(topLeft.x)), w)
        let y0 = min(max(0, Double(topLeft.y)), h)
        let x1 = min(max(0, Double(bottomRight.x)), w)
        let y1 = min(max(0, Double(bottomRight.y)), h)
        updateBlur(id) {
            $0.x = min(x0, x1)
            $0.y = min(y0, y1)
            $0.width = max(8, abs(x1 - x0))
            $0.height = max(8, abs(y1 - y0))
        }
    }

    // MARK: Direct manipulation on the preview

    /// The composer behind the live preview — exposes text-card frames so the
    /// preview overlay can hit-test and drag them. Replaced on every rebuild.
    @Published private(set) var previewComposer: FrameComposer?

    /// The topmost text under a canvas-space point (bottom-left origin).
    func textID(atCanvasPoint p: CGPoint) -> UUID? {
        previewComposer?.textFrames(at: currentSourceTime)
            .last(where: { $0.frame.insetBy(dx: -6, dy: -6).contains(p) })?.id
    }

    /// Canvas frame of a text at the playhead (for the selection outline).
    func textFrame(id: UUID) -> CGRect? {
        previewComposer?.textFrames(at: currentSourceTime)
            .first(where: { $0.id == id })?.frame
    }

    /// Moves a text's free position to a canvas-space centre (live during a
    /// preview drag; the caller persists on release).
    func moveText(id: UUID, toCanvasCenter c: CGPoint) {
        guard let comp = previewComposer else { return }
        let px = min(max(0, c.x / comp.canvasW), 1)
        let py = min(max(0, 1 - c.y / comp.canvasH), 1)   // stored y is from the top
        updateText(id) { $0.posX = Double(px); $0.posY = Double(py) }
    }

    /// Context-menu targeting helpers: select the tapped item, then act.
    func deleteClip(id: UUID) { selectedClipID = id; deleteSelectedClip() }
    func setClipSpeed(id: UUID, _ s: Double) { selectedClipID = id; setSelectedClipSpeed(s) }
    func deleteSegment(id: UUID) { selectedSegmentID = id; deleteSelectedSegment() }
    func setSegmentScale(id: UUID, _ scale: Double) {
        guard let i = settings.zoomSegments.firstIndex(where: { $0.id == id }) else { return }
        snapshotForUndo()
        settings.zoomSegments[i].scale = scale
        selectedSegmentID = id
        persistEdit()
    }

    /// Splits the kept range under the playhead into two adjacent clips.
    func splitAtPlayhead() {
        let srcT = currentSourceTime
        guard let i = keptRanges.firstIndex(where: { srcT > $0.start + 0.1 && srcT < $0.end - 0.1 }) else { return }
        snapshotForUndo()
        let old = keptRanges[i]
        // Carry the clip's speed into both halves — splitting must not silently
        // reset a sped-up/slowed clip back to 1×.
        let left = KeptRange(start: old.start, end: srcT, speed: old.speed)
        let right = KeptRange(start: srcT, end: old.end, speed: old.speed)
        keptRanges.replaceSubrange(i...i, with: [left, right])
        selectedClipID = right.id
        persistEdit()
        flash("Split — \(keptRanges.count) clips")
    }

    /// Deletes the selected clip; the timeline ripples closed (keeps ≥1 clip).
    func deleteSelectedClip() {
        guard keptRanges.count > 1, let id = selectedClipID else { return }
        snapshotForUndo()
        // Land the playhead on the cut point so what you see next is the join.
        let cutOutput = keptRanges.first { $0.id == id }
            .flatMap { clipMap.outputTime(forSource: $0.start + 0.0005) }
        keptRanges.removeAll { $0.id == id }
        selectedClipID = nil
        persistEdit()
        if let cutOutput {
            seek(to: min(cutOutput, clipMap.outputDuration - 0.001))
        }
        flash("Clip removed")
    }

    func updateClip(_ id: UUID, _ mutate: (inout KeptRange) -> Void) {
        guard let i = keptRanges.firstIndex(where: { $0.id == id }) else { return }
        mutate(&keptRanges[i])
    }

    /// Sets the selected clip's playback speed (2 = 2× faster). Sped-up clips
    /// play silently to avoid pitch-shifted audio.
    func setSelectedClipSpeed(_ speed: Double) {
        guard let id = selectedClipID else { return }
        updateClip(id) { $0.speed = speed }
        persistEdit()
    }

    /// One-button "remove dead air": cuts idle stretches (no mouse/click/key).
    func removeIdleSections(minPause: Double = 1.2) {
        guard let events else { return }
        let ranges = IdleTrimmer.activeRanges(events: events, minPause: minPause)
        if !ranges.isEmpty {
            snapshotForUndo()
            keptRanges = ranges
            selectedClipID = nil
            seek(to: 0)
            persistEdit()
            flash("Removed idle pauses — \(ranges.count) clips")
        }
    }

    /// Restores a single clip covering the whole recording.
    func resetTrim() {
        snapshotForUndo()
        keptRanges = [KeptRange(start: 0, end: sourceDuration)]
        selectedClipID = nil
        persistEdit()
        flash("Trim reset")
    }

    // MARK: - Zoom timeline editing

    var hasKeystrokes: Bool { !(events?.keystrokes?.isEmpty ?? true) }
    var hasCamera: Bool { session?.hasCamera ?? false }
    /// Someone to show in the bubble: the webcam, or an avatar in its place.
    var hasPresenter: Bool { hasCamera || settings.avatar != nil }

    /// True for real recordings (cursor/click capture present); false for an
    /// imported video, whose events.json has empty samples/clicks. Capture-only
    /// controls — the cursor panel, click-based auto-zoom, idle-pause trimming —
    /// no-op without this data, so the UI hides them for imported clips.
    var hasCaptureData: Bool {
        !(events?.samples.isEmpty ?? true) || !(events?.clicks.isEmpty ?? true)
    }

    var selectedSegment: ZoomSegment? {
        guard let id = selectedSegmentID else { return nil }
        return settings.zoomSegments.first { $0.id == id }
    }

    func addZoomAtPlayhead() { addZoom(at: currentSourceTime) }

    /// Adds a 1.5s zoom starting at `srcT`, selects it, and makes it editable.
    /// Used by the toolbar button (at the playhead) and double-click on the track.
    /// Clamps a new segment into the kept clip at (or nearest to) `srcT`, so
    /// segments are never born inside a cut where the ripple bars can't show them.
    func segmentRange(at srcT: Double, length: Double) -> (Double, Double) {
        let ranges = clipMap.ranges
        let r = ranges.first { srcT >= $0.start && srcT <= $0.end }
            ?? ranges.min { abs(($0.start + $0.end) / 2 - srcT) < abs(($1.start + $1.end) / 2 - srcT) }
        guard let r else { return (0, min(sourceDuration, length)) }
        let start = min(max(r.start, srcT), max(r.start, r.end - 0.6))
        return (start, min(r.end, start + length))
    }

    func addZoom(at srcT: Double) {
        snapshotForUndo()
        let (start, end) = segmentRange(at: srcT, length: 1.5)
        let seg = ZoomSegment(start: start, end: end, scale: settings.zoom.maxZoom)
        settings.zoomSegments.append(seg)
        settings.zoom.enabled = true
        selectedSegmentID = seg.id
        persistEdit()
        flash("Zoom added")
    }

    func deleteSelectedSegment() {
        guard let id = selectedSegmentID else { return }
        snapshotForUndo()
        settings.zoomSegments.removeAll { $0.id == id }
        selectedSegmentID = nil
        persistEdit()
        flash("Zoom removed")
    }

    func setSelectedScale(_ scale: Double) {
        guard let id = selectedSegmentID,
              let i = settings.zoomSegments.firstIndex(where: { $0.id == id }) else { return }
        settings.zoomSegments[i].scale = scale
    }

    // MARK: Zoom focus point

    /// Source pixel aspect ratio (w / h) — the shape of the focus mini-map.
    var sourceAspect: CGFloat {
        let w = CGFloat(events?.meta.pixelWidth ?? 16)
        let h = CGFloat(events?.meta.pixelHeight ?? 9)
        return h > 0 ? w / h : 16.0 / 9.0
    }

    /// The selected zoom's fixed focus as a normalized (0…1) source point, or
    /// nil when it isn't pinned (follows the cursor on recordings, holds centre
    /// on imported video).
    var selectedTargetNorm: CGPoint? {
        guard let seg = selectedSegment, let tx = seg.targetX, let ty = seg.targetY,
              let m = events?.meta, m.pixelWidth > 0, m.pixelHeight > 0 else { return nil }
        return CGPoint(x: tx / Double(m.pixelWidth), y: ty / Double(m.pixelHeight))
    }

    /// Pins the selected zoom to a normalized (0…1) point in the source frame.
    /// Live-updates as the user drags; call `persistEdit()` on release.
    func setSelectedTarget(_ p: CGPoint) {
        guard let id = selectedSegmentID,
              let i = settings.zoomSegments.firstIndex(where: { $0.id == id }),
              let m = events?.meta else { return }
        let nx = min(max(0, p.x), 1), ny = min(max(0, p.y), 1)
        settings.zoomSegments[i].targetX = Double(nx) * Double(m.pixelWidth)
        settings.zoomSegments[i].targetY = Double(ny) * Double(m.pixelHeight)
    }

    /// One undo checkpoint per focus drag (call on the drag's first move).
    func beginFocusDrag() { snapshotForUndo() }

    /// Clears the fixed focus — the zoom reverts to following the cursor
    /// (recordings) or holding centre (imported video).
    func clearSelectedTarget() {
        guard let id = selectedSegmentID,
              let i = settings.zoomSegments.firstIndex(where: { $0.id == id }),
              settings.zoomSegments[i].targetX != nil else { return }
        snapshotForUndo()
        settings.zoomSegments[i].targetX = nil
        settings.zoomSegments[i].targetY = nil
        persistEdit()
    }

    /// A still of the source at the selected zoom's midpoint, used as the
    /// backdrop of the focus mini-map. Regenerated when the selection changes.
    @Published var focusFrame: NSImage?
    private var focusFrameKey: String?

    func ensureFocusFrame() {
        guard let seg = selectedSegment, let session else { focusFrame = nil; focusFrameKey = nil; return }
        let t = (seg.start + seg.end) / 2
        let key = "\(session.id)@\(Int(t * 2))"
        guard key != focusFrameKey else { return }
        focusFrameKey = key
        focusFrame = nil
        let url = session.videoURL
        Task.detached(priority: .utility) {
            let gen = AVAssetImageGenerator(asset: AVURLAsset(url: url))
            gen.appliesPreferredTrackTransform = true
            gen.maximumSize = CGSize(width: 520, height: 520)
            gen.requestedTimeToleranceBefore = .positiveInfinity
            gen.requestedTimeToleranceAfter = .positiveInfinity
            let cg = try? gen.copyCGImage(at: CMTime(seconds: t, preferredTimescale: 600), actualTime: nil)
            let img = cg.map { NSImage(cgImage: $0, size: .zero) }
            await MainActor.run { [weak self] in
                guard self?.focusFrameKey == key else { return }
                self?.focusFrame = img
            }
        }
    }

    func resetZoomToAuto() {
        guard let events else { return }
        snapshotForUndo()
        settings.zoomSegments = Self.initialZoomSegments(events: events, zoom: settings.zoom)
        selectedSegmentID = nil
        persistEdit()
        flash("Zoom reset to auto")
    }

    /// Circle-gesture zooms (a fixed focus point) take priority; click-based
    /// auto zooms fill in wherever there wasn't a circle.
    static func initialZoomSegments(events: EventsFile, zoom: ZoomSettings) -> [ZoomSegment] {
        guard zoom.enabled else { return [] }
        let circles = CameraTimeline.detectCircleZooms(events: events)
        let clicks = CameraTimeline.autoSegments(events: events, settings: zoom)
        func overlapsCircle(_ s: ZoomSegment) -> Bool {
            circles.contains { $0.start < s.end && s.start < $0.end }
        }
        return (circles + clicks.filter { !overlapsCircle($0) }).sorted { $0.start < $1.start }
    }

    // MARK: - Layout scenes (camera / screen mix)

    var selectedLayout: LayoutSegment? {
        guard let id = selectedLayoutID else { return nil }
        return settings.layoutSegments.first { $0.id == id }
    }

    func addSceneAtPlayhead(_ mode: CameraLayout = .cameraOnly) { addScene(at: currentSourceTime, mode: mode) }

    /// Adds a ~2.5s scene starting at `srcT`, selects it, makes it editable.
    func addScene(at srcT: Double, mode: CameraLayout = .cameraOnly) {
        snapshotForUndo()
        let (start, end) = segmentRange(at: srcT, length: 2.5)
        let seg = LayoutSegment(start: start, end: end, mode: mode)
        settings.layoutSegments.append(seg)
        selectedLayoutID = seg.id
        persistEdit()
        flash("\(mode.label) scene added")
    }

    func deleteSelectedScene() {
        guard let id = selectedLayoutID else { return }
        snapshotForUndo()
        settings.layoutSegments.removeAll { $0.id == id }
        selectedLayoutID = nil
        persistEdit()
        flash("Scene removed")
    }

    func deleteScene(id: UUID) { selectedLayoutID = id; deleteSelectedScene() }

    func setSceneMode(id: UUID, _ mode: CameraLayout) {
        guard let i = settings.layoutSegments.firstIndex(where: { $0.id == id }) else { return }
        snapshotForUndo()
        settings.layoutSegments[i].mode = mode
        selectedLayoutID = id
        persistEdit()
    }

    func setSelectedSceneMode(_ mode: CameraLayout) {
        guard let id = selectedLayoutID else { return }
        setSceneMode(id: id, mode)
    }

    func persistEdit() {
        guard let session else { return }
        let style = StyleDocument(
            background: settings.background,
            backgroundBlur: settings.backgroundBlur,
            paddingFraction: settings.paddingFraction,
            cornerRadius: settings.cornerRadius,
            shadow: settings.shadow,
            windowFrame: settings.windowFrame.rawValue,
            aspect: settings.aspect.rawValue,
            zoomMaxZoom: settings.zoom.maxZoom,
            cursorSize: settings.cursorSize,
            cursorSmoothing: settings.cursorSmoothing,
            hideCursor: settings.hideCursor,
            clickRipples: settings.clickRipples,
            cursorHalo: settings.cursorHalo,
            clickSound: settings.clickSound,
            cursorSpotlight: settings.cursorSpotlight,
            spotlightDim: settings.spotlightDim,
            showKeystrokes: settings.showKeystrokes,
            cameraEnabled: settings.cameraEnabled,
            cameraPosition: settings.cameraPosition.rawValue,
            cameraSize: settings.cameraSize,
            cameraCircle: settings.cameraShape == .circle,
            cameraShadow: settings.cameraShadow,
            cameraShape: settings.cameraShape.rawValue,
            cameraBorder: settings.cameraBorder.rawValue,
            cameraBorderWidth: settings.cameraBorderWidth)
        session.saveEdit(EditDocument(zoomEnabled: settings.zoom.enabled,
                                      zoomSegments: settings.zoomSegments,
                                      keptRanges: keptRanges,
                                      musicPath: musicURL?.path,
                                      musicVolume: musicVolume,
                                      layoutSegments: settings.layoutSegments,
                                      sceneTransition: settings.sceneTransition,
                                      textSegments: settings.textSegments,
                                      blurRegions: settings.blurRegions,
                                      cameraBackdrop: settings.cameraBackdrop.rawValue,
                                      cameraScene: settings.cameraScene,
                                      style: style,
                                      voiceovers: settings.voiceovers,
                                      avatar: settings.avatar))
    }

    func chooseMusic() {
        NSApp.activate(ignoringOtherApps: true)
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.audio, .mp3, .wav, .aiff, .mpeg4Audio]   // covers mp3/wav/m4a/aiff/aac
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            musicURL = url
            persistEdit()
        }
    }

    func removeMusic() {
        musicURL = nil
        persistEdit()
    }

    /// Selects a bundled library track (or any URL) as the background music.
    func setMusic(_ url: URL) {
        musicURL = url
        persistEdit()
        if let t = MusicLibrary.tracks.first(where: { $0.url == url }) { flash("Music: \(t.title)") }
    }

    /// A friendly name for the current music: the library display or the filename.
    var musicTitle: String {
        guard let url = musicURL else { return "" }
        if let t = MusicLibrary.tracks.first(where: { $0.url == url }) { return t.display }
        return url.lastPathComponent
    }

    // MARK: - Export

    /// Rough output-size estimate for the export button subtitle.
    var estimatedSizeString: String {
        let dur = max(0.1, outputDuration)
        let long = Double(settings.resolutionCap ?? max(events?.meta.pixelWidth ?? 1920,
                                                        events?.meta.pixelHeight ?? 1080))
        let pixels = long * long * 9 / 16
        if exportFormat == .gif {
            let bytes = pixels * Double(min(18, exportFPS)) * dur * 0.08
            return byteString(bytes)
        }
        let bitrate = min(60_000_000, max(8_000_000, pixels * Double(exportFPS) * (exportHEVC ? 0.05 : 0.09)))
        return byteString(bitrate * dur / 8)
    }

    private func byteString(_ bytes: Double) -> String {
        let mb = bytes / 1_000_000
        return mb >= 1000 ? String(format: "~%.1f GB", mb / 1000) : String(format: "~%.0f MB", mb)
    }

    /// The preset whose config the current export settings match (for highlighting).
    var activeExportPreset: ExportPreset? {
        ExportPreset.presets.first {
            $0.matches(resolutionCap: settings.resolutionCap, fps: exportFPS,
                       hevc: exportHEVC, aspect: settings.aspect)
        }
    }

    func applyExportPreset(_ p: ExportPreset) {
        if let a = p.aspect { settings.aspect = a }
        settings.resolutionCap = p.resolutionCap
        exportFPS = p.fps
        exportHEVC = p.hevc
        flash("\(p.name) preset — \(p.subtitle)")
    }

    func export() {
        guard let session, events != nil, !isExporting, !voice.isBusy else { return }
        let format = exportFormat

        NSApp.activate(ignoringOtherApps: true)
        let panel = NSSavePanel()
        panel.allowedContentTypes = [format == .gif ? .gif : .mpeg4Movie]
        // "date time" folder name, prefixed with the user's custom name if set:
        // e.g. "Onboarding demo 2026-07-16 16.38.49.mp4".
        let base = session.customName.map { "\($0) \(session.displayName)" } ?? session.displayName
        panel.nameFieldStringValue = "\(base).\(format.ext)"
        panel.canCreateDirectories = true
        if let dir = UserDefaults.standard.string(forKey: "lastExportDir") {
            panel.directoryURL = URL(fileURLWithPath: dir)
        }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        UserDefaults.standard.set(url.deletingLastPathComponent().path, forKey: "lastExportDir")
        startExport(to: url)
    }

    /// Renders to `url`. Progress and the outcome arrive through
    /// `isExporting`, `exportProgress`, `lastExportURL` and `statusMessage`.
    func startExport(to url: URL, revealInFinder: Bool = true) {
        guard let session, let events, !isExporting, !voice.isBusy else { return }
        let format = exportFormat

        var exportSettings = settings
        exportSettings.showWatermark = false   // free app: never watermarked
        exportSettings.keptRanges = keptRanges
        if format == .gif {
            // Keep GIFs small: cap the long side.
            exportSettings.resolutionCap = min(exportSettings.resolutionCap ?? 10_000, 900)
        }

        player.pause()
        isExporting = true
        exportProgress = 0
        statusMessage = nil
        Diagnostics.log("export started — \(format.rawValue) \(exportFPS)fps hevc=\(exportHEVC) clips=\(keptRanges.count) zooms=\(settings.zoomSegments.count) texts=\(settings.textSegments.count) cam=\(session.hasCamera)")

        // A FRESH Metal context per export — a context reused across exports can
        // wedge the GPU→encoder handoff (encoder stops draining mid-export).
        // priorityRequestLow keeps the export's GPU work behind WindowServer and
        // the app's own UI: exporting must never freeze the machine, and GPU
        // starvation is also what kills the hardware decoder mid-export.
        let exportCtx = CIContext(options: [.cacheIntermediates: false,
                                            .highQualityDownsample: false,
                                            .priorityRequestLow: true])
        let fps = exportFPS, hevc = exportHEVC
        let ranges = keptRanges, srcDur = sourceDuration
        let sourceURL = session.videoURL
        let cameraAsset = session.hasCamera ? AVURLAsset(url: session.cameraURL) : nil
        let cameraDelay = events.meta.cameraDelay ?? 0
        let musicAsset = musicURL.map { AVURLAsset(url: $0) }
        let musicVol = Float(musicVolume)
        let clickTimes = settings.clickSound ? events.clicks.map(\.t) : []
        let clickAsset = clickTimes.isEmpty ? nil : ClickSoundLibrary.asset
        let voiceovers = settings.voiceovers
        let voiceoverFolder = session.folderURL

        // DETACHED at .utility: an export inheriting the UI's high QoS competes
        // with WindowServer for the CPU/GPU and can freeze the whole machine
        // (observed on a real 5-minute export). Utility keeps the Mac fluid;
        // the renderers throttle their progress callbacks so the main thread
        // isn't churned per frame either.
        Task.detached(priority: .utility) { [weak self] in
            do {
                let built = try await ClipCompositionBuilder.build(
                    asset: AVURLAsset(url: sourceURL), keptRanges: ranges, fullDuration: srcDur,
                    cameraAsset: cameraAsset, cameraDelay: cameraDelay,
                    musicAsset: musicAsset, musicVolume: musicVol,
                    clickSoundAsset: clickAsset, clickTimes: clickTimes,
                    voiceovers: voiceovers, voiceoverFolder: voiceoverFolder)
                let avatar = await AvatarPerformer.make(settings: exportSettings, clips: ranges,
                                                        folder: voiceoverFolder, recording: sourceURL)
                let exportComposer = FrameComposer(events: events, settings: exportSettings,
                                                   ciContext: exportCtx,
                                                   sourceFolder: voiceoverFolder, avatar: avatar)
                if format == .gif {
                    let renderer = GifRenderer()
                    await MainActor.run { self?.cancelHandler = { renderer.cancel() } }
                    try await renderer.export(composition: built.composition, clipMap: built.clipMap,
                                              composer: exportComposer, fps: fps,
                                              cameraTrackID: built.cameraTrackID,
                                              screenTransform: built.screenTransform, to: url) { p in
                        Task { @MainActor [weak self] in self?.exportProgress = p }
                    }
                } else {
                    let renderer = ExportRenderer()
                    await MainActor.run { self?.cancelHandler = { renderer.cancel() } }
                    var options = ExportOptions()
                    options.fps = fps
                    options.useHEVC = hevc
                    try await renderer.export(composition: built.composition, clipMap: built.clipMap,
                                              composer: exportComposer, options: options,
                                              cameraTrackID: built.cameraTrackID,
                                              audioMix: built.audioMix,
                                              screenTransform: built.screenTransform, to: url) { p in
                        Task { @MainActor [weak self] in self?.exportProgress = p }
                    }
                }
                Diagnostics.log("export finished ✓ \(url.lastPathComponent)")
                await MainActor.run { [weak self] in
                    self?.isExporting = false
                    self?.statusMessage = "Export finished ✓"
                    self?.lastExportURL = url
                    if revealInFinder { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                }
            } catch is CancellationError {
                try? FileManager.default.removeItem(at: url)
                await MainActor.run { [weak self] in
                    self?.isExporting = false
                    self?.statusMessage = "Export cancelled."
                }
            } catch {
                let e = error as NSError
                Diagnostics.log("export FAILED — \(e.domain) \(e.code): \(error.localizedDescription)")
                try? FileManager.default.removeItem(at: url)
                await MainActor.run { [weak self] in
                    self?.isExporting = false
                    self?.statusMessage = "Export failed: \(error.localizedDescription)"
                }
            }
        }
    }

    func cancelExport() {
        cancelHandler?()
    }
}

// MARK: - Views

struct EditorView: View {
    @EnvironmentObject var appState: AppState
    @StateObject private var model = EditorModel()
    @ObservedObject private var thumbs = ThumbnailStore.shared
    @State private var showMusicCredits = false
    @State private var showTextPosition = false
    @State private var showTextStyle = false
    @State private var showTextAnimation = false
    // On-canvas text dragging.
    // On-canvas blur-region dragging / resizing.
    @State private var blurDrag: BlurDragMode?
    @State private var blurGhost: CGRect?          // live outline while the rebuild catches up
    @State private var blurStartRect: CGRect = .zero
    @State private var dragTextID: UUID?
    @State private var dragGrab = CGSize.zero       // canvas-space grab offset from the card centre
    @State private var dragGhost: CGRect?           // live outline while the preview catches up
    @State private var dragMissed = false
    @State private var keyMonitor: Any?
    /// Full-screen preview of the stage (F, or the button in the transport row).
    @StateObject private var fullscreen = FullscreenPlayerPresenter()
    /// The player's floor as a share of the left column (see EditorStageLayout).
    /// Set by the splitter; a preference, so it carries over between projects.
    @AppStorage(EditorStageLayout.floorFractionKey)
    private var playerFloorFraction: Double = EditorStageLayout.defaultFloorFraction
    /// The tracks' natural, unscrolled height — measured by the scroller.
    @State private var tracksContentHeight: CGFloat = EditorStageLayout.estimatedTracksHeight
    /// The tracks height the player is fitted around, so lanes added while
    /// editing scroll instead of shrinking the video (see StageFit).
    @State private var stageFit = StageFit()
    /// The player's height and floor when the current splitter drag began.
    @State private var splitterDragStartHeight: CGFloat?
    @State private var splitterDragStartFloor: Double?
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        // Depth-push transition (Photos-style): opening a recording, the library
        // flies gently past the camera while the editor approaches from behind;
        // going back reverses the motion. Fast, subtle, spatial.
        ZStack {
            if appState.editingSession != nil {
                editorBody
                    .transition(.opacity.combined(with: .scale(scale: 0.97)))
            } else {
                LibraryView()
                    .transition(.opacity.combined(with: .scale(scale: 1.03)))
            }
        }
        .animation(.spring(response: 0.32, dampingFraction: 0.88),
                   value: appState.editingSession != nil)
        .onAppear {
            if let s = appState.editingSession { model.load(session: s) }
        }
        .onChange(of: appState.editingSession) { _, newValue in
            guard let s = newValue else { return }
            // A different project gets a fresh fit; reopening the same one
            // keeps it (load() returns early for it, so no preview "lands").
            if s.id != model.session?.id { stageFit.projectWillLoad() }
            model.load(session: s)
        }
        .onReceive(NotificationCenter.default.publisher(for: .trackShotProjectChanged)) { note in
            if note.object as? String == model.session?.id { model.reload() }
        }
    }

    /// Esc: clear the selection first; with nothing selected, step back to the
    /// library (Photos-style). Wired both through the window's cancel action
    /// (reliable regardless of focus) and the key monitor below.
    private func handleEscape() {
        // A popover owns Esc while it's up — dismissing the editor out from
        // under an open panel would be an unpleasant surprise.
        if model.voice.isBusy { model.voice.cancelRecording(); return }
        if model.showSilencePanel { model.showSilencePanel = false; return }
        if model.selectedClipID != nil || model.selectedSegmentID != nil
            || model.selectedLayoutID != nil || model.selectedTextID != nil
            || model.selectedBlurID != nil || model.selectedVoiceID != nil {
            model.selectedClipID = nil; model.selectedSegmentID = nil
            model.selectedLayoutID = nil; model.selectedTextID = nil
            model.selectedBlurID = nil; model.selectedVoiceID = nil
            return
        }
        guard !model.isExporting else { return }
        model.player.pause()
        appState.editingSession = nil
    }

    private var editorBody: some View {
        VStack(spacing: 0) {
            editorTopBar
            Rectangle().fill(EditorPalette.hairline(scheme)).frame(height: 1)
            editorMain
        }
        .background(EditorPalette.canvas(scheme).ignoresSafeArea())
        .background(
            // .opacity(0), not .hidden() — hidden views drop out of the
            // key-equivalent chain and the shortcut never fires.
            Button("") { handleEscape() }
                .keyboardShortcut(.cancelAction)
                .opacity(0)
                .frame(width: 1, height: 1)
                .accessibilityHidden(true)
        )
        .onAppear {
            guard keyMonitor == nil else { return }
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                handleEditorKey(event) ? nil : event
            }
        }
        .onDisappear {
            if let m = keyMonitor { NSEvent.removeMonitor(m); keyMonitor = nil }
            model.voice.abandonTake()
        }
    }

    private var editorTopBar: some View {
        HStack(spacing: 10) {
            Button {
                model.player.pause()
                appState.editingSession = nil
            } label: {
                Label("Library", systemImage: "chevron.left")
            }
            .buttonStyle(.plain)
            .disabled(model.isExporting || model.voice.isBusy)
            .help(model.isExporting ? "Finish or cancel the export first"
                  : model.voice.isBusy ? "Finish or cancel the voiceover first" : "Back to all recordings")
            Divider().frame(height: 16)
            Text(appState.editingSession?.title ?? "")
                .font(.callout.weight(.medium))
                .foregroundStyle(.secondary)
            Spacer()
            recordButton
            Divider().frame(height: 16)
            Button {
                model.undo()
            } label: {
                Label("Undo", systemImage: "arrow.uturn.backward")
            }
            .buttonStyle(.plain)
            .disabled(!model.canUndo || model.voice.isBusy)
            .keyboardShortcut("z", modifiers: .command)
            .help("Undo the last edit (⌘Z)")
            Button {
                model.redo()
            } label: {
                Label("Redo", systemImage: "arrow.uturn.forward")
            }
            .buttonStyle(.plain)
            .disabled(!model.canRedo || model.voice.isBusy)
            .keyboardShortcut("z", modifiers: [.command, .shift])
            .help("Redo (⌘⇧Z)")
            Divider().frame(height: 16)
            Button {
                model.export()
            } label: {
                Label("Export", systemImage: "square.and.arrow.up")
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .disabled(model.isExporting || model.voice.isBusy)
            .keyboardShortcut("e", modifiers: .command)
            .help("Export video (⌘E)")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    /// Start/stop a new recording without leaving the editor. The whole app is
    /// excluded from capture, so the open editor never appears in the video.
    @ViewBuilder
    private var recordButton: some View {
        switch appState.capture.state {
        case .recording(let startedAt):
            Button {
                Task { await appState.stopRecordingAndEdit() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "stop.fill")
                    TimelineView(.periodic(from: startedAt, by: 1)) { context in
                        let s = Int(max(0, context.date.timeIntervalSince(startedAt)))
                        Text(String(format: "%02d:%02d", s / 60, s % 60))
                            .font(.system(.caption, design: .monospaced).weight(.semibold))
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(Color.red, in: Capsule())
                .foregroundStyle(.white)
            }
            .buttonStyle(.plain)
            .help("Stop recording")
        case .preparing, .stopping:
            ProgressView().controlSize(.small)
        case .idle:
            Button {
                Task { await appState.startRecording() }
            } label: {
                // The toolbar row has no room for a line underneath, so the
                // global shortcut rides inside the capsule here.
                HStack(spacing: 6) {
                    Circle().fill(.red).frame(width: 8, height: 8)
                    Text("Record").font(.callout.weight(.medium))
                    Text("⌘⇧R").font(.caption2.weight(.semibold)).opacity(0.65)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(.red.opacity(0.14), in: Capsule())
                .overlay(Capsule().strokeBorder(.red.opacity(0.35), lineWidth: 1))
                .foregroundStyle(.red)
            }
            .buttonStyle(.plain)
            .disabled(model.isExporting || model.voice.isBusy)
            .help("Start a new recording — ⌘⇧R starts one at once, from any app, on the screen under the pointer")
        }
    }

    private var editorMain: some View {
        HStack(spacing: 0) {
            // Left: the player stage over the timeline. The tracks scroll under
            // a video that is never squeezed below its floor; the splitter
            // between them trades one for the other.
            stageColumn
                .padding(18)
                // minWidth 0: the timeline's own controls are wide, and without this
                // the left pane refuses to shrink and pushes the inspector off the
                // window — its sliders and the Export button then get clipped.
                // The tracks compress gracefully; the inspector cannot.
                .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)

            // Right: inspector — floating cards on the SAME canvas, so there's no
            // seam line between the preview and the controls. Structure comes from
            // the cards, not a background split.
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    stylePanel.settingsGroup()
                    backgroundPanel.settingsGroup()
                    layoutPanel.settingsGroup()
                    zoomPanel.settingsGroup()
                    // Cursor effects need capture data; hidden for imported video.
                    if model.hasCaptureData { cursorPanel.settingsGroup() }
                    if model.hasPresenter || !avatars.isEmpty { cameraPanel.settingsGroup() }
                    musicPanel.settingsGroup()
                    exportPanel.settingsGroup()
                }
                .padding(16)
                .toggleStyle(.switch)          // premium, app-like switches
                .disabled(model.voice.isBusy)
            }
            .frame(width: 360)
            .layoutPriority(1)          // the inspector is never the one that gets squeezed
            .scrollContentBackground(.hidden)
        }
        .onAppear { fullscreen.model = model }
        .onChange(of: model.voice.isBusy) { _, busy in
            if busy { fullscreen.dismiss() }
        }
        // The full-screen window shows THIS editor's player; it must not
        // outlive the editor (back to the Library, editor window closed).
        .onDisappear { fullscreen.dismiss() }
    }

    /// The left column — player stage, transport, splitter, scrolling tracks —
    /// sized by `EditorStageLayout`: the player takes whatever the tracks don't
    /// need, but never less than its floor, so lanes added below scroll instead
    /// of shrinking the video (0.9.1's bug).
    private var stageColumn: some View {
        GeometryReader { geo in
            let layout = EditorStageLayout(availableHeight: geo.size.height,
                                           tracksContentHeight: tracksContentHeight,
                                           fitTracksHeight: stageFit.height,
                                           floorFraction: playerFloorFraction)
            VStack(spacing: 0) {
                playerStage
                    .frame(height: layout.playerHeight)
                transportRow
                    .frame(height: EditorStageLayout.transportRowHeight)
                    .padding(.top, EditorStageLayout.stageGap)
                EditorStageSplitter(
                    onDragBegan: {
                        splitterDragStartHeight = layout.playerHeight
                        splitterDragStartFloor = playerFloorFraction
                        stageFit.userSized(tracks: tracksContentHeight)
                    },
                    onDrag: { dy in
                        playerFloorFraction = layout.floorFraction(
                            draggingFrom: splitterDragStartHeight ?? layout.playerHeight, by: dy,
                            startFloorFraction: splitterDragStartFloor ?? playerFloorFraction)
                    },
                    onDragEnded: {
                        splitterDragStartHeight = nil
                        splitterDragStartFloor = nil
                    },
                    onReset: {
                        withAnimation(.easeOut(duration: 0.22)) {
                            playerFloorFraction = EditorStageLayout.defaultFloorFraction
                            stageFit.userSized(tracks: tracksContentHeight)
                        }
                    })
                    .frame(height: EditorStageLayout.splitterRowHeight)
                timelineScroller
                    .frame(height: layout.tracksViewportHeight)
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .top)
        }
        // Fit while a project loads (reset where the project is opened, in
        // `body`); once its first preview lands the fit is locked to the
        // tracks as they are, and only ever loosens.
        .onChange(of: model.outputDuration) { old, new in
            if old <= 0, new > 0 { stageFit.previewDidLand(tracks: tracksContentHeight) }
        }
        .onChange(of: tracksContentHeight) { _, h in
            // A take's controls change the header, not the lanes.
            guard !model.voice.isBusy else { return }
            stageFit.tracksMeasured(h)
        }
    }

    /// The live preview — a framed "stage" floating on the canvas — with
    /// everything drawn over it: on-canvas text/blur manipulation, the load
    /// error, the first-load poster and the rebuild badge.
    @ViewBuilder
    private var playerStage: some View {
        let presenter = fullscreen
        PlayerView(player: model.player, onAttach: { presenter.stageView = $0 })
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(EditorPalette.hairline(scheme), lineWidth: 1))
            .shadow(color: .black.opacity(scheme == .dark ? 0.45 : 0.16), radius: 20, y: 10)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay { textManipulationOverlay.allowsHitTesting(!model.voice.isBusy) }
            .overlay { blurManipulationOverlay.allowsHitTesting(!model.voice.isBusy) }
            .overlay {
                if let err = model.loadError {
                    VStack(spacing: 14) {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.system(size: 40)).foregroundStyle(.orange)
                        Text("Can’t open this recording").font(.title3.weight(.semibold))
                        Text(err).font(.callout).foregroundStyle(.secondary)
                            .multilineTextAlignment(.center).frame(maxWidth: 320)
                        Button("Back to Library") { appState.editingSession = nil }
                            .buttonStyle(.borderedProminent)
                    }
                    .padding(28)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(.black.opacity(0.85))
                }
            }
            .overlay {
                // Poster while the composition is first built: a soft
                // blurred preview instead of a black stage, so opening a
                // recording feels instant. Only on the initial load —
                // outputDuration is 0 until the first rebuild lands.
                if model.isPreparingPreview, model.outputDuration <= 0,
                   model.loadError == nil,
                   let s = appState.editingSession,
                   let poster = thumbs.item(for: s).image {
                    Image(nsImage: poster)
                        .resizable()
                        .interpolation(.high)
                        .aspectRatio(contentMode: .fit)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .blur(radius: 7, opaque: true)
                        .overlay(.black.opacity(0.12))
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .transition(.opacity)
                }
            }
            .animation(.easeOut(duration: 0.3), value: model.isPreparingPreview)
            .overlay(alignment: .topTrailing) {
                if model.isPreparingPreview, model.loadError == nil {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text("Updating preview…").font(.caption)
                    }
                    .padding(8)
                    .background(.ultraThinMaterial, in: Capsule())
                    .padding(10)
                }
            }
            .overlay { VoiceoverRecordingOverlay(voice: model.voice, currentTime: model.currentTime) }
    }

    /// Play/pause · time · scrubber · duration · full screen.
    private var transportRow: some View {
        HStack(spacing: 12) {
            Button {
                model.togglePlayback()
            } label: {
                Image(systemName: model.isPlaying ? "pause.fill" : "play.fill")
                    .font(.title3)
                    .frame(width: 28)
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.space, modifiers: [])

            Text(timeString(model.currentTime))
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.secondary)
            Slider(
                value: Binding(
                    get: { model.currentTime },
                    set: { model.seek(to: $0, precise: false) }),   // smooth while dragging
                in: 0...max(0.1, model.outputDuration),
                onEditingChanged: { editing in
                    if !editing { model.seek(to: model.currentTime, precise: true) }  // exact on release
                })
                .disabled(model.voice.isBusy)
            Text(timeString(model.outputDuration))
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.secondary)

            Button {
                presentFullscreen()
            } label: {
                Image(systemName: "arrow.up.left.and.arrow.down.right")
                    .font(.system(size: 13, weight: .semibold))
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .disabled(!canPresentFullscreen)
            .help("Full-screen preview (F)")
            .accessibilityLabel("Full-screen preview")
        }
    }

    /// The tracks' scroll area. Scrolls the Audio track into view when Remove
    /// Silence opens from the Clips menu, so its popover has somewhere to point.
    private var timelineScroller: some View {
        ScrollViewReader { proxy in
            EditorTracksScroller(contentHeight: $tracksContentHeight) {
                timelineTracks
            }
            .onChange(of: model.showSilencePanel) { _, open in
                if open { proxy.scrollTo(Self.audioTrackAnchor) }
            }
        }
    }

    private static let audioTrackAnchor = "editor.timeline.audio"

    /// Every timeline bar's header row is this tall, whatever it shows — a
    /// selected caption's text field, a take's spinner. The stage fits the
    /// video around the tracks' height, so a header that grew by a few points
    /// would read as "the tracks grew" and scroll them for nothing.
    static let trackHeaderHeight: CGFloat = 22

    /// Every timeline bar, top to bottom — one container, so the stage layout
    /// can measure the tracks' natural height and scroll them as a whole.
    private var timelineTracks: some View {
        VStack(spacing: 12) {
            Group {
                clipsTimelineBar
                audioTimelineBar
                    .id(Self.audioTrackAnchor)
            }
            .lockedWhileRecording(model.voice.isBusy)
            VoiceoverTrackBar(model: model, voice: model.voice)
            Group {
                zoomTimelineBar
                if model.hasPresenter { scenesTimelineBar }
                textTimelineBar
                blurTimelineBar
            }
            .lockedWhileRecording(model.voice.isBusy)
        }
    }

    /// Full screen needs a picture to show.
    private var canPresentFullscreen: Bool {
        model.loadError == nil && model.outputDuration > 0 && !model.voice.isBusy
    }

    private func presentFullscreen() {
        guard canPresentFullscreen else { return }
        fullscreen.model = model
        fullscreen.enter()
    }

    /// Editor keyboard verbs via an app-level key monitor — reliable regardless
    /// of SwiftUI focus (a tapped timeline never becomes first responder, so
    /// .onKeyPress would silently miss Delete/arrows). Returns true if consumed.
    private func handleEditorKey(_ event: NSEvent) -> Bool {
        // Never steal keys from a focused text field (e.g. the save panel).
        if let r = NSApp.keyWindow?.firstResponder, r is NSText || r is NSTextView { return false }
        // The full-screen preview owns the keyboard while it's up (zooms
        // included): this monitor sees its window's keys too, and an editor
        // verb behind a window covering the screen would act blind — Delete
        // removing a timeline item you can't see, Esc closing the editor. It
        // also handles Space itself: the play button's shortcut only fires in
        // the editor window. Keys with ⌘ pass through untouched.
        if fullscreen.isActive, !fullscreen.isLeftBehind(by: event) { return fullscreen.handleKey(event) }
        // A voiceover take owns the keyboard: Space keeps it, Esc throws it
        // away, and no editor verb may touch the timeline under it. ⌘-keys
        // pass (their buttons are disabled while recording).
        if model.voice.isBusy {
            guard event.window == nil || event.window === fullscreen.editorWindow,
                  event.modifierFlags.intersection([.command, .option, .control]).isEmpty else { return false }
            if !event.isARepeat {
                switch event.keyCode {
                case 49 where model.voice.isRecording: model.voice.finishRecording()   // Space
                case 53: model.voice.cancelRecording()                                  // Esc
                default: break
                }
            }
            return true
        }
        // While the Remove Silence panel is up it owns the keyboard, so its
        // sliders still respond to the arrow keys; only Esc is handled here.
        if model.showSilencePanel {
            guard event.keyCode == 53 else { return false }
            if !event.isARepeat { handleEscape() }
            return true
        }
        switch event.keyCode {
        case 51, 117:   // Backspace / forward-Delete
            guard model.hasSelection else { return false }
            model.deleteSelection(); return true
        case 53:        // Escape (fallback path; the .cancelAction button is primary)
            // One press, one step back. A held Esc's auto-repeats — say the
            // tail of the press that just left full screen — would otherwise
            // run on from "deselect" to "close the editor". Consumed, so the
            // .cancelAction button doesn't take them either.
            if !event.isARepeat { handleEscape() }
            return true
        case 115: model.seek(to: 0); return true                       // Home
        case 119: model.seek(to: model.outputDuration); return true    // End
        case 123: model.stepFrame(by: -1); return true                 // ←
        case 124: model.stepFrame(by: 1); return true                  // →
        default:
            if event.charactersIgnoringModifiers == "s",
               event.modifierFlags.intersection([.command, .option, .control]).isEmpty {
                if model.canSplit { model.splitAtPlayhead() }
                else { model.flash("Move the playhead into a clip to split") }
                return true
            }
            if FullscreenPreviewCommand.opensPreview(characters: event.charactersIgnoringModifiers,
                                                     modifiers: event.modifierFlags) {
                // Only when the editor window itself has the keyboard — not a
                // sheet over it, the menu-bar panel or the welcome window.
                guard let editorWindow = fullscreen.editorWindow, event.window === editorWindow,
                      canPresentFullscreen else { return false }
                // A held F must not reopen the preview the moment the exit
                // zoom (started by the same press) finishes.
                if !event.isARepeat { presentFullscreen() }
                return true
            }
            return false
        }
    }

    // MARK: Clips timeline bar (multi-trim)

    @ViewBuilder
    private var clipsTimelineBar: some View {
        VStack(spacing: 4) {
            HStack(spacing: 8) {
                Label("Clips", systemImage: "scissors")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Spacer()
                Menu {
                    // Silence trimming is audio-driven, so it works for
                    // imported clips too — it leads, and opens the panel on the
                    // Audio track where the cuts are previewed.
                    if model.canRemoveSilence {
                        Button("Remove Silence…") { model.openSilencePanel() }
                        Divider()
                    }
                    // Idle-pause detection needs mouse/click/key activity —
                    // meaningless for imported clips, so offer only Reset trim.
                    if model.hasCaptureData {
                        Button("Remove short pauses") { model.removeIdleSections(minPause: 0.8) }
                        Button("Remove medium pauses") { model.removeIdleSections(minPause: 1.5) }
                        Button("Remove long pauses") { model.removeIdleSections(minPause: 3.0) }
                        Divider()
                    }
                    Button("Reset trim") { model.resetTrim() }
                } label: {
                    Label("Auto", systemImage: "wand.and.sparkles")
                }
                .menuStyle(.button)
                .controlSize(.small)
                .help(model.hasCaptureData ? "Automatically cut out idle pauses" : "Reset trim")
                if let clip = model.selectedClip {
                    Menu {
                        ForEach([0.5, 1.0, 1.5, 2.0, 3.0, 4.0], id: \.self) { s in
                            Button {
                                model.setSelectedClipSpeed(s)
                            } label: {
                                if clip.effectiveSpeed == s { Label(speedLabel(s), systemImage: "checkmark") }
                                else { Text(speedLabel(s)) }
                            }
                        }
                    } label: {
                        Label(speedLabel(clip.effectiveSpeed), systemImage: "speedometer")
                    }
                    .menuStyle(.button)
                    .controlSize(.small)
                    .help("Playback speed of the selected clip (sped-up clips are silent)")
                }
                Button {
                    model.splitAtPlayhead()
                } label: { Label("Split", systemImage: "square.split.2x1") }
                    .controlSize(.small)
                    .disabled(!model.canSplit)
                    .help("Split at playhead (S)")
                Button(role: .destructive) {
                    model.deleteSelectedClip()
                } label: { Label("Delete", systemImage: "trash") }
                    .controlSize(.small)
                    .disabled(model.selectedClipID == nil || model.keptRanges.count < 2)
                    .help("Cut out the selected clip (⌫)")
            }
            .frame(height: Self.trackHeaderHeight)
            ClipsTimelineView(
                clips: $model.keptRanges,
                selectedID: $model.selectedClipID,
                mapping: model.timelineMapping,
                currentTime: model.currentTime,
                filmstrip: model.filmstrip,
                onSeek: { t, precise in model.seek(to: t, precise: precise) },
                onCommit: { model.persistEdit() },
                onBeginEdit: { model.beginTimelineEdit() },
                menuFor: { id in AnyView(Group {
                    Button("Split at Playhead") {
                        if model.canSplit { model.splitAtPlayhead() }
                        else { model.flash("Move the playhead into a clip to split") }
                    }
                    Menu("Speed") {
                        ForEach([0.5, 1.0, 1.5, 2.0, 3.0, 4.0], id: \.self) { s in
                            Button(s.truncatingRemainder(dividingBy: 1) == 0
                                   ? "\(Int(s))×" : String(format: "%.1f×", s)) {
                                model.setClipSpeed(id: id, s)
                            }
                        }
                    }
                    Divider()
                    Button("Delete Clip", role: .destructive) { model.deleteClip(id: id) }
                }) })
        }
    }

    // MARK: Audio timeline bar (combined waveform + silence trimming)

    /// One combined waveform row, directly under the clips it belongs to —
    /// where the sound is, how much of it there is, and the tool that acts on
    /// it, all in the same place.
    @ViewBuilder
    private var audioTimelineBar: some View {
        VStack(spacing: 4) {
            HStack(spacing: 8) {
                Label("Audio", systemImage: "waveform")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    model.openSilencePanel()
                } label: {
                    Label("Remove Silence", systemImage: "waveform.badge.minus")
                }
                .controlSize(.small)
                .disabled(!model.canRemoveSilence)
                .help(model.silenceButtonHelp)
                .popover(isPresented: $model.showSilencePanel, arrowEdge: .bottom) {
                    SilenceTrimPanel(
                        options: $model.silenceOptions,
                        envelope: model.audioEnvelope,
                        plan: model.silencePlan,
                        sourceDuration: model.sourceDuration,
                        suggestedThresholdDB: model.audioEnvelope?.suggestedThresholdDB ?? -38,
                        onApply: { model.applySilencePlan() },
                        onCancel: { model.showSilencePanel = false })
                }
            }
            .frame(height: Self.trackHeaderHeight)
            AudioTimelineView(
                clips: model.keptRanges,
                mapping: model.timelineMapping,
                currentTime: model.currentTime,
                envelope: model.audioEnvelope,
                state: model.audioState,
                pendingCuts: model.silencePreviewCuts,
                thresholdDB: model.showSilencePanel ? model.silenceOptions.thresholdDB : nil,
                replacedSpans: model.replacedAudioSpans,
                onSeek: { t, precise in model.seek(to: t, precise: precise) })
        }
    }

    // MARK: Zoom timeline bar (under the player)

    @ViewBuilder
    private var zoomTimelineBar: some View {
        VStack(spacing: 4) {
            HStack(spacing: 8) {
                Label("Zoom timeline", systemImage: "plus.magnifyingglass")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Spacer()
                // Inline edit for the SELECTED zoom — level + delete, right here at
                // the timeline instead of across in the inspector.
                if let seg = model.selectedSegment {
                    Menu {
                        ForEach([1.2, 1.5, 1.8, 2.2, 2.6, 3.0], id: \.self) { s in
                            Button {
                                model.setSegmentScale(id: seg.id, s)
                            } label: {
                                if abs(seg.scale - s) < 0.001 { Label(String(format: "%.1f×", s), systemImage: "checkmark") }
                                else { Text(String(format: "%.1f×", s)) }
                            }
                        }
                    } label: {
                        Label(String(format: "%.1f×", seg.scale), systemImage: "arrow.up.left.and.arrow.down.right")
                    }
                    .menuStyle(.button)
                    .controlSize(.small)
                    .help("Zoom level of the selected moment")
                    Button(role: .destructive) {
                        model.deleteSelectedSegment()
                    } label: { Label("Delete", systemImage: "trash") }
                        .controlSize(.small)
                        .help("Delete the selected zoom (⌫)")
                }
                Button {
                    model.addZoomAtPlayhead()
                } label: {
                    Label("Add zoom", systemImage: "plus")
                }
                .controlSize(.small)
                .disabled(model.sourceDuration < 0.5)
            }
            .frame(height: Self.trackHeaderHeight)
            ZoomTimelineView(
                segments: $model.settings.zoomSegments,
                selectedID: $model.selectedSegmentID,
                mapping: model.timelineMapping,
                currentTime: model.currentTime,
                onSeek: { t, precise in model.seek(to: t, precise: precise) },
                onCommit: { model.persistEdit() },
                onBeginEdit: { model.beginTimelineEdit() },
                menuFor: { id in AnyView(Group {
                    Menu("Level") {
                        ForEach([1.2, 1.5, 1.8, 2.2, 2.6, 3.0], id: \.self) { z in
                            Button(String(format: "%.1f×", z)) { model.setSegmentScale(id: id, z) }
                        }
                    }
                    Divider()
                    Button("Delete Zoom", role: .destructive) { model.deleteSegment(id: id) }
                }) })
        }
    }

    // MARK: Scenes timeline bar (camera / screen layout)

    @ViewBuilder
    private var scenesTimelineBar: some View {
        VStack(spacing: 4) {
            HStack(spacing: 8) {
                Label("Scenes", systemImage: "pin")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Spacer()
                // Inline edit for the SELECTED scene — change mode / delete.
                if let seg = model.selectedLayout {
                    Menu {
                        ForEach(CameraLayout.allCases) { m in
                            Button {
                                model.setSelectedSceneMode(m)
                            } label: {
                                if seg.mode == m { Label(m.label, systemImage: "checkmark") }
                                else { Label(m.label, systemImage: m.icon) }
                            }
                        }
                    } label: {
                        Label(seg.mode.shortLabel, systemImage: seg.mode.icon)
                    }
                    .menuStyle(.button).controlSize(.small)
                    .help("What this scene shows")
                    Button(role: .destructive) {
                        model.deleteSelectedScene()
                    } label: { Label("Delete", systemImage: "trash") }
                        .controlSize(.small)
                        .help("Delete the selected scene (⌫)")
                }
                // Transition duration for scene changes.
                Menu {
                    ForEach([0.0, 0.3, 0.45, 0.6, 0.8, 1.2], id: \.self) { d in
                        Button {
                            model.settings.sceneTransition = d
                            model.persistEdit()
                        } label: {
                            let name = d == 0 ? "Instant" : String(format: "%.2gs", d)
                            if abs(model.settings.sceneTransition - d) < 0.01 { Label(name, systemImage: "checkmark") }
                            else { Text(name) }
                        }
                    }
                } label: {
                    Label(model.settings.sceneTransition == 0 ? "Instant"
                          : String(format: "%.2gs", model.settings.sceneTransition), systemImage: "timer")
                }
                .menuStyle(.button).controlSize(.small)
                .help("How long scene changes take to animate")
                // The "pin" — add a scene at the playhead.
                Menu {
                    Button { model.addSceneAtPlayhead(.cameraOnly) } label: {
                        Label("Camera only", systemImage: CameraLayout.cameraOnly.icon) }
                    Button { model.addSceneAtPlayhead(.both) } label: {
                        Label("Camera + Screen", systemImage: CameraLayout.both.icon) }
                    Button { model.addSceneAtPlayhead(.screenOnly) } label: {
                        Label("Screen only", systemImage: CameraLayout.screenOnly.icon) }
                } label: {
                    Label("Scene", systemImage: "pin.fill")
                }
                .menuStyle(.button).controlSize(.small)
                .disabled(model.sourceDuration < 0.5)
                .help("Pin a Camera / Screen layout at the playhead, with animated transitions")
            }
            .frame(height: Self.trackHeaderHeight)
            LayoutTimelineView(
                segments: $model.settings.layoutSegments,
                selectedID: $model.selectedLayoutID,
                mapping: model.timelineMapping,
                currentTime: model.currentTime,
                onSeek: { t, precise in model.seek(to: t, precise: precise) },
                onCommit: { model.persistEdit() },
                onBeginEdit: { model.beginTimelineEdit() },
                menuFor: { id in AnyView(Group {
                    Button("Delete Scene", role: .destructive) { model.deleteScene(id: id) }
                }) })
        }
    }

    // MARK: Blur timeline bar (hide a password, an email, a name)

    @ViewBuilder
    private var blurTimelineBar: some View {
        VStack(spacing: 4) {
            HStack(spacing: 8) {
                Label("Blur", systemImage: "eye.slash")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Spacer()
                // Inline editor for the selected region — style, strength, delete.
                if let sel = model.selectedBlur {
                    Menu {
                        ForEach(RedactStyle.allCases) { st in
                            Button { model.setBlurStyle(id: sel.id, st) } label: {
                                if sel.style == st { Label(st.label, systemImage: "checkmark") }
                                else { Label(st.label, systemImage: st.icon) }
                            }
                        }
                    } label: {
                        Label(sel.style.label, systemImage: sel.style.icon)
                    }
                    .menuStyle(.button).controlSize(.small)
                    .help("How the region hides what's under it")
                    if sel.style == .block {
                        blurColorSwatches(for: sel)
                    } else {
                        Slider(value: Binding(
                            get: { model.selectedBlur?.strength ?? 0.5 },
                            set: { v in model.updateBlur(sel.id) { $0.strength = v } }),
                               in: 0...1,
                               onEditingChanged: { editing in
                                   if editing { model.beginTimelineEdit() } else { model.persistEdit() }
                               })
                            .frame(width: 90)
                            .controlSize(.small)
                            .help("Strength")
                    }
                    Button(role: .destructive) {
                        model.deleteSelectedBlur()
                    } label: {
                        Image(systemName: "trash")
                    }
                    .controlSize(.small)
                    .help("Delete the selected blur (⌫)")
                }
                Menu {
                    ForEach(RedactStyle.allCases) { st in
                        Button { model.addBlurRegion(style: st) } label: {
                            Label(st.label, systemImage: st.icon)
                        }
                    }
                } label: {
                    Label("Blur", systemImage: "plus")
                }
                .menuStyle(.button).controlSize(.small)
                .disabled(model.sourceDuration < 0.5)
                .help("Hide part of the screen at the playhead — then drag it into place on the video")
            }
            .frame(height: Self.trackHeaderHeight)
            BlurTimelineView(
                regions: $model.settings.blurRegions,
                selectedID: $model.selectedBlurID,
                mapping: model.timelineMapping,
                currentTime: model.currentTime,
                onSeek: { t, precise in model.seek(to: t, precise: precise) },
                onCommit: { model.persistEdit() },
                onBeginEdit: { model.beginTimelineEdit() },
                menuFor: { id in AnyView(Group {
                    Menu("Style") {
                        ForEach(RedactStyle.allCases) { st in
                            Button(st.label) { model.setBlurStyle(id: id, st) }
                        }
                    }
                    Divider()
                    Button("Delete Blur", role: .destructive) { model.deleteBlur(id: id) }
                }) })
        }
    }

    /// The ten Solid fills, inline as tappable dots — a picker would be a
    /// dialog for what should be one click.
    @ViewBuilder
    private func blurColorSwatches(for sel: BlurRegion) -> some View {
        let current = sel.colorHex ?? BlockColors.default
        HStack(spacing: 4) {
            ForEach(BlockColors.all, id: \.self) { hex in
                let picked = hex.caseInsensitiveCompare(current) == .orderedSame
                Circle()
                    .fill(Color(nsColor: NSColor(hexString: hex) ?? .black))
                    .frame(width: 14, height: 14)
                    .overlay(
                        Circle().strokeBorder(picked ? Color.accentColor : Color.primary.opacity(0.25),
                                              lineWidth: picked ? 2.5 : 1))
                    .contentShape(Circle())
                    .onTapGesture {
                        model.beginTimelineEdit()
                        model.updateBlur(sel.id) { $0.colorHex = hex }
                        model.persistEdit()
                    }
                    .help(hex)
            }
        }
    }

    // MARK: Text timeline bar (captions / lower thirds / titles)

    @ViewBuilder
    private var textTimelineBar: some View {
        VStack(spacing: 4) {
            HStack(spacing: 8) {
                Label("Text", systemImage: "textformat")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Spacer()
                // Inline editor for the selected text — type, switch style, delete.
                if let sel = model.selectedText {
                    TextField(sel.style == .lowerThird ? "Name" : "Text",
                              text: Binding(
                                get: { model.selectedText?.text ?? "" },
                                set: { v in model.updateText(sel.id) { $0.text = v } }),
                              onCommit: { model.persistEdit() })
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.small)
                        .frame(width: 150)
                    if sel.style == .lowerThird {
                        TextField("Title / role",
                                  text: Binding(
                                    get: { model.selectedText?.subtext ?? "" },
                                    set: { v in model.updateText(sel.id) { $0.subtext = v } }),
                                  onCommit: { model.persistEdit() })
                            .textFieldStyle(.roundedBorder)
                            .controlSize(.small)
                            .frame(width: 130)
                    }
                    Menu {
                        ForEach(TextStyle.allCases) { st in
                            Button {
                                model.updateText(sel.id) { $0.style = st }
                                model.persistEdit()
                            } label: {
                                if sel.style == st { Label(st.label, systemImage: "checkmark") }
                                else { Label(st.label, systemImage: st.icon) }
                            }
                        }
                    } label: {
                        Label(sel.style.label, systemImage: sel.style.icon)
                    }
                    .menuStyle(.button).controlSize(.small)
                    Button {
                        model.beginTimelineEdit()   // ⌘Z returns to the pre-popover position
                        showTextPosition = true
                    } label: {
                        Image(systemName: sel.effectiveAnchor.symbol)
                    }
                    .controlSize(.small)
                    .help("Position on the video")
                    .popover(isPresented: $showTextPosition, arrowEdge: .bottom) {
                        textPositionPicker(for: sel)
                    }
                    Button {
                        model.beginTimelineEdit()   // ⌘Z returns to the pre-popover style
                        showTextStyle = true
                    } label: {
                        Image(systemName: "paintbrush")
                    }
                    .controlSize(.small)
                    .help("Size and colors")
                    .popover(isPresented: $showTextStyle, arrowEdge: .bottom) {
                        textStylePicker(for: sel)
                    }
                    Button {
                        showTextAnimation = true
                    } label: {
                        Label(sel.effectiveAnimation.label, systemImage: "sparkles")
                    }
                    .controlSize(.small)
                    .help("How the text enters the video")
                    .popover(isPresented: $showTextAnimation, arrowEdge: .bottom) {
                        TextAnimationPicker(selection: sel.effectiveAnimation) { anim in
                            model.beginTimelineEdit()
                            model.updateText(sel.id) { $0.animation = anim }
                            model.persistEdit()
                        }
                    }
                    Button(role: .destructive) {
                        model.deleteSelectedText()
                    } label: {
                        Image(systemName: "trash")
                    }
                    .controlSize(.small)
                    .help("Delete the selected text (⌫)")
                }
                Menu {
                    ForEach(TextStyle.allCases) { st in
                        Button { model.addText(style: st) } label: {
                            Label(st.label, systemImage: st.icon)
                        }
                    }
                } label: {
                    Label("Text", systemImage: "plus")
                }
                .menuStyle(.button).controlSize(.small)
                .disabled(model.sourceDuration < 0.5)
                .help("Add a caption, news-style lower third or big title at the playhead")
            }
            .frame(height: Self.trackHeaderHeight)
            TextTimelineView(
                segments: $model.settings.textSegments,
                selectedID: $model.selectedTextID,
                mapping: model.timelineMapping,
                currentTime: model.currentTime,
                onSeek: { t, precise in model.seek(to: t, precise: precise) },
                onCommit: { model.persistEdit() },
                onBeginEdit: { model.beginTimelineEdit() },
                menuFor: { id in AnyView(Group {
                    Menu("Style") {
                        ForEach(TextStyle.allCases) { st in
                            Button(st.label) {
                                model.beginTimelineEdit()
                                model.updateText(id) { $0.style = st }
                                model.persistEdit()
                            }
                        }
                    }
                    Divider()
                    Button("Delete Text", role: .destructive) { model.deleteText(id: id) }
                }) })
        }
    }

    /// Direct manipulation of blur regions on the preview: click to select,
    /// drag the middle to move, drag a corner or edge to resize. Sits above the
    /// text overlay so a region over a caption still grabs the pointer.
    @ViewBuilder
    private var blurManipulationOverlay: some View {
        GeometryReader { geo in
            if let comp = model.previewComposer, model.loadError == nil {
                let cw = comp.canvasW, ch = comp.canvasH
                let fit = min(geo.size.width / max(1, cw), geo.size.height / max(1, ch))
                let offX = (geo.size.width - cw * fit) / 2
                let offY = (geo.size.height - ch * fit) / 2
                let toCanvas = { (p: CGPoint) -> CGPoint in
                    CGPoint(x: (p.x - offX) / fit, y: ch - (p.y - offY) / fit)
                }
                // canvas rect -> view rect (canvas y grows up, view y grows down)
                let toView = { (r: CGRect) -> CGRect in
                    CGRect(x: offX + r.minX * fit, y: offY + (ch - r.maxY) * fit,
                           width: r.width * fit, height: r.height * fit)
                }
                let frames = model.blurFrames()
                let selected = model.selectedBlurID
                let liveRect: CGRect? = blurGhost ?? selected.flatMap { id in
                    frames.first { $0.id == id }?.frame
                }

                ZStack(alignment: .topLeading) {
                    Color.clear
                    // Every region gets a hairline so you can see what's hidden
                    // even when it isn't selected.
                    ForEach(frames, id: \.id) { item in
                        let v = toView(item.frame)
                        Rectangle()
                            .strokeBorder(Color.white.opacity(item.id == selected ? 0 : 0.55),
                                          lineWidth: 1)
                            .frame(width: max(2, v.width), height: max(2, v.height))
                            .offset(x: v.minX, y: v.minY)
                            .allowsHitTesting(false)
                    }
                    if let r = liveRect {
                        let v = toView(r)
                        ZStack(alignment: .topLeading) {
                            Rectangle()
                                .strokeBorder(Color.accentColor, lineWidth: 1.5)
                                .frame(width: max(4, v.width), height: max(4, v.height))
                            // Corner handles.
                            ForEach(0..<4, id: \.self) { i in
                                let right = i % 2 == 1, bottom = i >= 2
                                Rectangle()
                                    .fill(Color.accentColor)
                                    .frame(width: 7, height: 7)
                                    .offset(x: (right ? max(4, v.width) : 0) - 3.5,
                                            y: (bottom ? max(4, v.height) : 0) - 3.5)
                            }
                        }
                        .offset(x: v.minX, y: v.minY)
                        .allowsHitTesting(false)
                    }
                }
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { g in
                            if blurDrag == nil {
                                let start = toCanvas(g.startLocation)
                                // Prefer resizing the already-selected region,
                                // then hit-test the stack for a move target.
                                let selRect = selected.flatMap { id in frames.first { $0.id == id }?.frame }
                                let grab = 10 / fit    // constant on-screen tolerance
                                if let id = selected, let r = selRect,
                                   let mode = BlurDragMode.resizing(id: id, rect: r, at: start, grab: grab) {
                                    model.beginTimelineEdit()
                                    blurDrag = mode
                                    blurStartRect = r
                                    blurGhost = r
                                } else if let id = model.blurID(atCanvasPoint: start),
                                          let r = frames.first(where: { $0.id == id })?.frame {
                                    model.beginTimelineEdit()
                                    model.selectedBlurID = id
                                    blurDrag = .move(id)
                                    blurStartRect = r
                                    blurGhost = r
                                } else {
                                    blurDrag = .miss
                                }
                            }
                            guard let mode = blurDrag, let id = mode.id else { return }
                            let p = toCanvas(g.location)
                            let s = toCanvas(g.startLocation)
                            let d = CGSize(width: p.x - s.x, height: p.y - s.y)
                            let r = mode.apply(to: blurStartRect, delta: d)
                            blurGhost = r
                            model.setBlurCanvasRect(id: id, r)
                        }
                        .onEnded { g in
                            if let mode = blurDrag, mode.id != nil {
                                model.persistEdit()
                            } else if case .miss = blurDrag ?? .miss,
                                      abs(g.translation.width) < 3, abs(g.translation.height) < 3 {
                                model.selectedBlurID = nil   // click empty canvas = deselect
                            }
                            blurDrag = nil
                            blurGhost = nil
                            blurStartRect = .zero
                        }
                )
            }
        }
    }

    /// Direct manipulation on the preview: click a text to select it, drag to
    /// move it anywhere on the canvas (free position; the grid picker snaps it
    /// back). A ghost outline tracks the cursor instantly while the debounced
    /// preview rebuild catches up.
    @ViewBuilder
    private var textManipulationOverlay: some View {
        GeometryReader { geo in
            if let comp = model.previewComposer, model.loadError == nil {
                let cw = comp.canvasW, ch = comp.canvasH
                let fit = min(geo.size.width / max(1, cw), geo.size.height / max(1, ch))
                let offX = (geo.size.width - cw * fit) / 2
                let offY = (geo.size.height - ch * fit) / 2
                // view point -> canvas point (canvas origin bottom-left)
                let toCanvas = { (p: CGPoint) -> CGPoint in
                    CGPoint(x: (p.x - offX) / fit, y: ch - (p.y - offY) / fit)
                }

                ZStack(alignment: .topLeading) {
                    Color.clear
                    if let f = dragGhost ?? model.selectedTextID.flatMap({ model.textFrame(id: $0) }) {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(Color.accentColor, lineWidth: 1.5)
                            .frame(width: max(8, f.width * fit), height: max(8, f.height * fit))
                            .offset(x: offX + f.minX * fit, y: offY + (ch - f.maxY) * fit)
                            .allowsHitTesting(false)
                    }
                }
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { g in
                            if dragTextID == nil && !dragMissed {
                                let startPt = toCanvas(g.startLocation)
                                if let id = model.textID(atCanvasPoint: startPt) {
                                    model.beginTimelineEdit()   // one undo step per drag
                                    dragTextID = id
                                    model.selectedTextID = id
                                    if let f = model.textFrame(id: id) {
                                        dragGrab = CGSize(width: startPt.x - f.midX,
                                                          height: startPt.y - f.midY)
                                        dragGhost = f
                                    }
                                } else {
                                    dragMissed = true
                                }
                            }
                            if let id = dragTextID {
                                let p = toCanvas(g.location)
                                let center = CGPoint(x: p.x - dragGrab.width,
                                                     y: p.y - dragGrab.height)
                                if let f = dragGhost {
                                    dragGhost = CGRect(x: center.x - f.width / 2,
                                                       y: center.y - f.height / 2,
                                                       width: f.width, height: f.height)
                                }
                                model.moveText(id: id, toCanvasCenter: center)
                            }
                        }
                        .onEnded { g in
                            if dragTextID != nil {
                                model.persistEdit()
                            } else if dragMissed,
                                      abs(g.translation.width) < 3, abs(g.translation.height) < 3 {
                                model.selectedTextID = nil   // click empty canvas = deselect
                            }
                            dragTextID = nil
                            dragMissed = false
                            dragGrab = .zero
                            dragGhost = nil
                        }
                )
            }
        }
    }

    /// 3×3 position grid — the video-shaped square with all nine anchor spots.
    private func textPositionPicker(for sel: TextSegment) -> some View {
        VStack(spacing: 8) {
            Text("Position")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            VStack(spacing: 5) {
                ForEach(0..<3, id: \.self) { row in
                    HStack(spacing: 5) {
                        ForEach(0..<3, id: \.self) { col in
                            let anchor = TextAnchor.grid[row][col]
                            let active = sel.effectiveAnchor == anchor
                            Button {
                                // Picking a grid spot also clears any free
                                // (dragged) position — the grid snaps it back.
                                model.updateText(sel.id) {
                                    $0.anchor = anchor
                                    $0.posX = nil; $0.posY = nil
                                }
                                model.persistEdit()
                                showTextPosition = false
                            } label: {
                                RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    .fill(active ? Color.accentColor : Color.primary.opacity(0.1))
                                    .overlay(
                                        Circle()
                                            .fill(active ? Color.white : Color.primary.opacity(0.45))
                                            .frame(width: 5, height: 5))
                                    .frame(width: 34, height: 24)
                            }
                            .buttonStyle(.plain)
                            .help(anchor.rawValue)
                        }
                    }
                }
            }
            .padding(6)
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .padding(12)
    }

    /// Size + colors for the selected text — nil-backed fields mean "the
    /// style's built-in look", so Reset simply clears them.
    private func textStylePicker(for sel: TextSegment) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Style")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            LabeledContent("Size") {
                HStack(spacing: 6) {
                    Slider(value: Binding(
                        get: { model.selectedText?.effectiveScale ?? 1 },
                        set: { v in model.updateText(sel.id) { $0.scale = v } }),
                        in: 0.6...1.8,
                        onEditingChanged: { editing in if !editing { model.persistEdit() } })
                    Text("\(Int((model.selectedText?.effectiveScale ?? 1) * 100))%")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 38, alignment: .trailing)
                }
            }

            ColorPicker("Text color", selection: Binding(
                get: { Color(nsColor: model.selectedText?.textColorHex
                    .flatMap { NSColor(hexString: $0) } ?? .white) },
                set: { c in
                    model.updateText(sel.id) { $0.textColorHex = NSColor(c).hexString }
                    model.persistEdit()
                }), supportsOpacity: false)

            // Titles default to no card (opacity 0) — raising it adds one.
            let defaultBgOpacity = sel.style == .caption ? 0.62 : (sel.style == .lowerThird ? 0.58 : 0)
            ColorPicker("Background", selection: Binding(
                get: { Color(nsColor: model.selectedText?.bgColorHex
                    .flatMap { NSColor(hexString: $0) } ?? .black) },
                set: { c in
                    model.updateText(sel.id) { $0.bgColorHex = NSColor(c).hexString }
                    model.persistEdit()
                }), supportsOpacity: false)
            LabeledContent("Opacity") {
                HStack(spacing: 6) {
                    Slider(value: Binding(
                        get: { model.selectedText?.bgOpacity ?? defaultBgOpacity },
                        set: { v in model.updateText(sel.id) { $0.bgOpacity = v } }),
                        in: 0...1,
                        onEditingChanged: { editing in if !editing { model.persistEdit() } })
                    Text("\(Int((model.selectedText?.bgOpacity ?? defaultBgOpacity) * 100))%")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 38, alignment: .trailing)
                }
            }

            Button("Reset style") {
                model.updateText(sel.id) {
                    $0.scale = nil; $0.textColorHex = nil
                    $0.bgColorHex = nil; $0.bgOpacity = nil
                }
                model.persistEdit()
            }
            .controlSize(.small)
        }
        .padding(14)
        .frame(width: 250)
    }

    // MARK: Panels

    @ViewBuilder
    private var stylePanel: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionHeader(title: "Style", icon: "wand.and.stars")
            Text("One-tap looks — background, padding, zoom, cursor.")
                .font(.caption2).foregroundStyle(.secondary)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 68), spacing: 8)], spacing: 8) {
                ForEach(StylePreset.presets) { preset in
                    StyleCard(name: preset.name,
                              colors: preset.previewBackground.swatchColors.map {
                                  Color(red: $0.r, green: $0.g, blue: $0.b)
                              }) {
                        model.applyStylePreset(preset)
                    }
                }
            }
        }
    }

    private var backgroundKind: Int {
        switch model.settings.background {
        case .none: return 0
        case .gradient: return 1
        case .solid: return 2
        case .animated: return 3
        case .wallpaper: return 4
        case .image: return 5
        }
    }

    static let backgroundKinds: [(tag: Int, label: String)] = [
        (0, "None"), (1, "Gradient"), (2, "Color"),
        (3, "Motion"), (4, "Wallpaper"), (5, "Image"),
    ]

    private func backgroundKindPill(_ tag: Int, _ label: String) -> some View {
        let active = backgroundKind == tag
        return Button {
            switch tag {
            case 0: undoable($model.settings.background).wrappedValue = BackgroundChoice.none
            case 1: undoable($model.settings.background).wrappedValue = .gradient("midnight")
            case 2: undoable($model.settings.background).wrappedValue = .solid("black")
            case 3: undoable($model.settings.background).wrappedValue = .animated("nebula")
            case 4: undoable($model.settings.background).wrappedValue = .wallpaper
            default: chooseImage()   // snapshots only if a file is picked
            }
        } label: {
            Text(label)
                .font(.caption.weight(.semibold))
                .lineLimit(1)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 5)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(active ? Color.accentColor.opacity(0.18) : Color.primary.opacity(0.06)))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(active ? Color.accentColor : Color.clear, lineWidth: 1.5))
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var backgroundPanel: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionHeader(title: "Background", icon: "photo.on.rectangle.angled")
            // A 6-way segmented control can't compress below its labels, so it
            // set the width of the whole inspector column and pushed every
            // card's trailing value off the panel. A wrapping grid of pills —
            // the same control the Export presets already use — fits at any
            // width and keeps the one-tap feel.
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 86), spacing: 6)], spacing: 6) {
                ForEach(Self.backgroundKinds, id: \.tag) { kind in
                    backgroundKindPill(kind.tag, kind.label)
                }
            }

            if case .none = model.settings.background {
                Text("No backdrop — the video fills the frame edge-to-edge.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            switch model.settings.background {
            case .none:
                EmptyView()   // hint text above says it all
            case .animated(let currentID):
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 52))], spacing: 8) {
                    ForEach(AnimatedPreset.presets) { preset in
                        swatch(isSelected: currentID == preset.id, help: preset.name) {
                            LinearGradient(
                                colors: [Color(hue: Double(preset.hueA), saturation: Double(preset.sat), brightness: Double(preset.bri)),
                                         Color(hue: Double(preset.hueB), saturation: Double(preset.sat), brightness: Double(preset.bri))],
                                startPoint: .topLeading, endPoint: .bottomTrailing)
                        } action: {
                            undoable($model.settings.background).wrappedValue = .animated(preset.id)
                        }
                    }
                }
                Text("Gently animated — plays in the preview and export.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            case .gradient(let currentID):
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 52))], spacing: 8) {
                    ForEach(GradientPreset.presets, id: \.id) { preset in
                        swatch(isSelected: currentID == preset.id, help: preset.name) {
                            LinearGradient(
                                colors: preset.swatchColors.map { Color(red: $0.r, green: $0.g, blue: $0.b) },
                                startPoint: .topLeading, endPoint: .bottomTrailing)
                        } action: {
                            undoable($model.settings.background).wrappedValue = .gradient(preset.id)
                        }
                    }
                }
            case .solid(let currentID):
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 52))], spacing: 8) {
                    ForEach(SolidPreset.presets, id: \.id) { preset in
                        swatch(isSelected: currentID == preset.id, help: preset.name) {
                            Color(red: preset.r, green: preset.g, blue: preset.b)
                        } action: {
                            undoable($model.settings.background).wrappedValue = .solid(preset.id)
                        }
                    }
                }
            case .wallpaper:
                Text("Uses your current desktop wallpaper.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            case .image(let path):
                HStack {
                    Text(URL(fileURLWithPath: path).lastPathComponent)
                        .font(.caption)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Button("Change…") { chooseImage() }
                        .controlSize(.small)
                }
            }

            if backgroundKind >= 2 {
                sliderRow("Blur", $model.settings.backgroundBlur, in: 0...40) { "\(Int($0))" }
            }
        }
    }

    private func swatch<Fill: View>(isSelected: Bool, help: String,
                                    @ViewBuilder fill: () -> Fill,
                                    action: @escaping () -> Void) -> some View {
        SwatchButton(isSelected: isSelected, help: help, fill: fill(), action: action)
    }

    private func chooseImage() {
        NSApp.activate(ignoringOtherApps: true)
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            undoable($model.settings.background).wrappedValue = .image(url.path)
        }
    }

    @ViewBuilder
    private var layoutPanel: some View {
        // With no backdrop the video runs edge-to-edge, so canvas styling
        // has nothing to apply to (the window frame still draws).
        let bare = model.settings.background == BackgroundChoice.none
        VStack(alignment: .leading, spacing: 8) {
            SectionHeader(title: "Layout", icon: "square.dashed")
            Picker("Aspect", selection: undoable($model.settings.aspect)) {
                ForEach(CanvasAspect.allCases) { a in
                    Text(a.rawValue).tag(a)
                }
            }
            .pickerStyle(.segmented)
            .disabled(bare)
            sliderRow("Padding", $model.settings.paddingFraction, in: 0...0.16) { pct($0, of: 0...0.16) }
            .disabled(bare)
            sliderRow("Corners", $model.settings.cornerRadius, in: 0...48) { "\(Int($0))" }
            .disabled(bare)
            settingsToggle("Shadow", isOn: $model.settings.shadow)
                .disabled(bare)
            if bare {
                Text("Background is None — the video fills the frame, so these don't apply.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Picker("Window frame", selection: undoable($model.settings.windowFrame)) {
                ForEach(WindowFrameStyle.allCases) { s in
                    Text(s.rawValue).tag(s)
                }
            }
        }
    }

    @ViewBuilder
    private var zoomPanel: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                SectionHeader(title: "Zoom", icon: "plus.magnifyingglass")
                // Auto zoom is generated from clicks; for imported clips there
                // are none, so only manual "＋ Add zoom" applies.
                if model.hasCaptureData {
                    Button("Reset to auto") { model.resetZoomToAuto() }
                        .controlSize(.small)
                        .disabled(!model.settings.zoom.enabled)
                }
            }
            settingsToggle("Enable zoom", isOn: $model.settings.zoom.enabled)
            sliderRow("New zoom level", $model.settings.zoom.maxZoom, in: 1.2...2.6) { String(format: "%.1f×", $0) }

            if let seg = model.selectedSegment {
                Divider()
                Text("Selected zoom").font(.subheadline.weight(.semibold))
                LabeledContent(String(format: "Level %.1f×", seg.scale)) {
                    Slider(value: Binding(
                        get: { seg.scale },
                        set: { model.setSelectedScale($0) }),
                        in: 1.2...3.0,
                        onEditingChanged: { editing in
                            if editing { model.beginTimelineEdit() } else { model.persistEdit() }
                        })
                }
                ZoomFocusPicker(
                    image: model.focusFrame,
                    aspect: model.sourceAspect,
                    scale: seg.scale,
                    target: model.selectedTargetNorm,
                    followsCursor: model.hasCaptureData,
                    onBegin: { model.beginFocusDrag() },
                    onChange: { model.setSelectedTarget($0) },
                    onCommit: { model.persistEdit() },
                    onReset: { model.clearSelectedTarget() }
                )
                .padding(.top, 2)
                Text(String(format: "%@ – %@", timeString(seg.start), timeString(seg.end)))
                    .font(.caption).foregroundStyle(.secondary)
                Button(role: .destructive) {
                    model.deleteSelectedSegment()
                } label: {
                    Label("Delete zoom", systemImage: "trash")
                }
                .controlSize(.small)
            } else {
                Text("Tap a zoom on the timeline to edit it, or use ＋ Add zoom.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .task(id: model.selectedSegmentID) { model.ensureFocusFrame() }
    }

    @ViewBuilder
    private var musicPanel: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionHeader(title: "Background Music", icon: "music.note")
            if model.musicURL != nil {
                HStack {
                    Image(systemName: "music.note")
                    Text(model.musicTitle)
                        .font(.caption).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Button("Remove") { model.removeMusic() }
                        .controlSize(.small)
                }
                sliderRow("Volume", $model.musicVolume, in: 0...1) { pct($0, of: 0...1) }
            }
            // Royalty-free library.
            if !MusicLibrary.tracks.isEmpty {
                Menu {
                    ForEach(MusicLibrary.tracks) { track in
                        Button {
                            model.setMusic(track.url)
                        } label: {
                            if model.musicURL == track.url { Label(track.display, systemImage: "checkmark") }
                            else { Text(track.display) }
                        }
                    }
                } label: {
                    Label(model.musicURL == nil ? "Choose a track…" : "Change track…",
                          systemImage: "music.note.list")
                }
                .menuStyle(.button).controlSize(.small)
                .help("Royalty-free tracks bundled with TrackShot")
            }
            Button {
                model.chooseMusic()
            } label: {
                Label("Add your own…", systemImage: "folder.badge.plus")
            }
            .controlSize(.small)

            if !MusicLibrary.tracks.isEmpty {
                Button {
                    showMusicCredits = true
                } label: {
                    Label("Music credits", systemImage: "info.circle")
                        .font(.caption2)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("Attribution for the bundled royalty-free tracks")
                .popover(isPresented: $showMusicCredits, arrowEdge: .leading) {
                    musicCreditsPopover
                }
            }
        }
    }

    /// Attribution for the bundled freetouse.com tracks. Keeping this visible in
    /// the app is good practice; it does not by itself grant a redistribution
    /// license. NOTE: verify each track's license permits bundling inside a
    /// distributed app before any public release (see MUSIC_CREDITS.md).
    private var musicCreditsPopover: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Music credits")
                .font(.headline)
            Text("Royalty-free tracks provided by freetouse.com. Credit the artists when you publish videos that use them.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Divider()
            ForEach(MusicLibrary.tracks) { track in
                HStack(spacing: 6) {
                    Text(track.title).font(.caption).fontWeight(.medium)
                    if !track.artist.isEmpty {
                        Text("· \(track.artist)")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            Divider()
            Text("Music provided by freetouse.com — Free To Use Music")
                .font(.caption2).foregroundStyle(.secondary)
        }
        .padding(14)
        .frame(width: 280)
    }

    @State private var avatars = AvatarLibrary.all()

    @ViewBuilder
    private var cameraPanel: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionHeader(title: "Camera", icon: "person.crop.square.badge.video")
            if !avatars.isEmpty || model.settings.avatar != nil {
                Picker("Presenter", selection: undoable($model.settings.avatar)) {
                    Text(model.hasCamera ? "Webcam" : "None").tag(String?.none)
                    ForEach(avatars) { a in Text(a.name).tag(String?.some(a.id)) }
                    // Its pack was removed: still name it, so the picker isn't blank.
                    if let id = model.settings.avatar, !avatars.contains(where: { $0.id == id }) {
                        Text("\(id) (missing)").tag(String?.some(id))
                    }
                }
                .help("An avatar speaks with your voiceover, or with the recording's own sound if there is none")
            }
            if model.hasPresenter {
                settingsToggle(model.settings.avatar == nil ? "Show webcam" : "Show avatar",
                               isOn: $model.settings.cameraEnabled)
            }
            if model.settings.cameraEnabled, model.hasPresenter {
                Picker("Position", selection: undoable($model.settings.cameraPosition)) {
                    ForEach(PiPPosition.allCases) { p in Text(p.rawValue).tag(p) }
                }
                CameraShapePicker(selection: undoable($model.settings.cameraShape))
                CameraBorderPicker(selection: undoable($model.settings.cameraBorder))
                if model.settings.cameraBorder.enabled {
                    sliderRow("Width", $model.settings.cameraBorderWidth, in: 1...12) { String(format: "%.0f px", $0) }
                }
                settingsToggle("Shadow", isOn: $model.settings.cameraShadow)
                sliderRow("Size", $model.settings.cameraSize, in: 0.12...0.4) { pct($0, of: 0.12...0.4) }

                // Backdrop: on-device person segmentation (nothing uploaded) —
                // blur the room away or sit in front of a premium scene.
                Picker("Background", selection: undoable($model.settings.cameraBackdrop)) {
                    // An avatar has no room behind it to blur.
                    ForEach(CameraBackdrop.allCases.filter { model.settings.avatar == nil || $0 != .blur }) { b in
                        Text(b.label).tag(b)
                    }
                }
                .pickerStyle(.segmented)
                if model.settings.cameraBackdrop == .scene {
                    Picker("Scene", selection: undoable($model.settings.cameraScene)) {
                        ForEach(GradientPreset.presets) { g in Text(g.name).tag(g.id) }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var cursorPanel: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionHeader(title: "Cursor", icon: "cursorarrow")
            settingsToggle("Hide cursor", isOn: $model.settings.hideCursor)
            if !model.settings.hideCursor {
                sliderRow("Size", $model.settings.cursorSize, in: 0.6...2.0) { String(format: "%.1f×", $0) }
                sliderRow("Smoothing", $model.settings.cursorSmoothing, in: 0...1) { pct($0, of: 0...1) }
            }
            settingsToggle("Click ripples", isOn: $model.settings.clickRipples)
            settingsToggle("Highlight cursor", isOn: $model.settings.cursorHalo)
            settingsToggle("Click sound", isOn: $model.settings.clickSound)
            settingsToggle("Spotlight cursor", isOn: $model.settings.cursorSpotlight)
            if model.settings.cursorSpotlight {
                sliderRow("Dim", $model.settings.spotlightDim, in: 0.2...0.85) { pct($0, of: 0.2...0.85) }
            }
            if model.hasKeystrokes {
                settingsToggle("Show keystrokes", isOn: $model.settings.showKeystrokes)
            }
        }
    }

    @ViewBuilder
    private func exportPresetPill(_ p: ExportPreset) -> some View {
        let active = model.activeExportPreset?.id == p.id
        return Button {
            model.applyExportPreset(p)
        } label: {
            VStack(spacing: 1) {
                Text(p.name).font(.caption.weight(.semibold))
                Text(p.subtitle).font(.system(size: 9)).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(active ? Color.accentColor.opacity(0.18) : Color.primary.opacity(0.06)))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(active ? Color.accentColor : Color.clear, lineWidth: 1.5))
        }
        .buttonStyle(.plain)
        .help("\(p.name) — \(p.subtitle)")
    }

    private var exportPanel: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionHeader(title: "Export", icon: "square.and.arrow.up")
            Picker("Format", selection: $model.exportFormat) {
                ForEach(EditorModel.ExportFormat.allCases) { f in
                    Text(f.rawValue).tag(f)
                }
            }
            .pickerStyle(.segmented)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 92), spacing: 6)], spacing: 6) {
                ForEach(ExportPreset.presets) { preset in
                    exportPresetPill(preset)
                }
            }
            Picker("Resolution", selection: undoable(Binding(
                get: { model.settings.resolutionCap ?? 0 },
                set: { model.settings.resolutionCap = $0 == 0 ? nil : $0 }))) {
                Text("Native").tag(0)
                Text("4K").tag(3840)
                Text("1440p").tag(2560)
                Text("1080p").tag(1920)
                Text("720p").tag(1280)
            }
            Picker("Frame rate", selection: $model.exportFPS) {
                Text("60 fps").tag(60)
                Text("30 fps").tag(30)
            }
            if model.exportFormat == .mp4 {
                Picker("Codec", selection: $model.exportHEVC) {
                    Text("H.264 (compatible)").tag(false)
                    Text("HEVC (smaller)").tag(true)
                }
            }
            HStack {
                Text("Estimated size")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Text(model.estimatedSizeString)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            if model.isExporting {
                ProgressView(value: model.exportProgress) {
                    Text("Exporting… \(Int(model.exportProgress * 100))%")
                }
                Button("Cancel") { model.cancelExport() }
            } else {
                Button {
                    model.export()
                } label: {
                    Label("Export \(model.exportFormat.rawValue)", systemImage: "square.and.arrow.up")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 4)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .keyboardShortcut("e", modifiers: .command)
            }
            if let msg = model.statusMessage {
                Text(msg)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let url = model.lastExportURL, !model.isExporting {
                HStack {
                    Button {
                        NSWorkspace.shared.activateFileViewerSelecting([url])
                    } label: {
                        Label("Reveal", systemImage: "folder")
                    }
                    Button {
                        sharePicker(for: url)
                    } label: {
                        Label("Share", systemImage: "square.and.arrow.up")
                    }
                }
                .controlSize(.small)
            }
        }
    }

    private func sharePicker(for url: URL) {
        guard let window = NSApp.keyWindow ?? NSApp.windows.first(where: { $0.isVisible }) else { return }
        let picker = NSSharingServicePicker(items: [url])
        if let contentView = window.contentView {
            picker.show(relativeTo: .zero, of: contentView, preferredEdge: .minY)
        }
    }

    private func timeString(_ t: Double) -> String {
        let s = Int(t)
        return String(format: "%02d:%02d", s / 60, s % 60)
    }

    private func speedLabel(_ s: Double) -> String {
        s.truncatingRemainder(dividingBy: 1) == 0 ? "\(Int(s))×" : String(format: "%.1f×", s)
    }

    /// A slider with a live numeric readout on the right.
    /// A label + slider + value row that always fits the inspector.
    ///
    /// `LabeledContent` sizes its content to the content's ideal width, and a
    /// Slider's ideal width is wide — so in a 360pt inspector the trailing value
    /// ("43%", "1.8×") was pushed past the card's edge and clipped. Fixed label
    /// and value columns with the slider taking whatever is left is deterministic
    /// at any panel width.
    @ViewBuilder
    private func sliderRow(_ title: String, _ value: Binding<Double>,
                           in range: ClosedRange<Double>,
                           format: @escaping (Double) -> String) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .lineLimit(1)
                .layoutPriority(1)
            Slider(value: value, in: range, onEditingChanged: { editing in
                if editing { model.beginTimelineEdit() } else { model.persistEdit() }
            })
            .frame(minWidth: 60)
            Text(format(value.wrappedValue))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .frame(width: 44, alignment: .trailing)
                .layoutPriority(1)
        }
    }

    private func valueSlider(_ value: Binding<Double>, in range: ClosedRange<Double>,
                             format: @escaping (Double) -> String) -> some View {
        HStack(spacing: 8) {
            // One undo checkpoint per drag; the new value persists on release
            // (styling lives in edit.json since 0.5.0).
            Slider(value: value, in: range, onEditingChanged: { editing in
                if editing { model.beginTimelineEdit() } else { model.persistEdit() }
            })
            Text(format(value.wrappedValue))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 42, alignment: .trailing)
        }
    }
    private func pct(_ v: Double, of range: ClosedRange<Double>) -> String {
        "\(Int(((v - range.lowerBound) / (range.upperBound - range.lowerBound)) * 100))%"
    }

    /// Wraps a `$model.settings` binding with the same undo contract as
    /// `valueSlider`: checkpoint before the change, persist after. Binding
    /// directly to `$model.settings` would fold the change into the previous
    /// snapshot (⌘Z after a trim would silently revert it too) and leave a
    /// stale redo branch alive.
    private func undoable<T: Equatable>(_ value: Binding<T>) -> Binding<T> {
        Binding(
            get: { value.wrappedValue },
            set: { newValue in
                guard newValue != value.wrappedValue else { return }
                model.beginTimelineEdit()
                value.wrappedValue = newValue
                model.persistEdit()
            })
    }

    private func settingsToggle(_ title: String, isOn value: Binding<Bool>) -> some View {
        Toggle(title, isOn: undoable(value))
    }
}

// MARK: - Zoom focus picker

/// "Where does it zoom?" — the source frame with a draggable focus reticle and
/// a rectangle showing exactly what fills the screen at the chosen zoom level.
/// Editing happens on the *un-zoomed* frame (the live preview centres on the
/// target, so it can't be dragged there), which is how premium editors let you
/// place a zoom. Used most for imported clips (no cursor to follow), but works
/// to pin any zoom to a fixed spot.
private struct ZoomFocusPicker: View {
    let image: NSImage?
    let aspect: CGFloat
    let scale: Double
    /// Normalized focus (0…1), or nil when the zoom isn't pinned.
    let target: CGPoint?
    let followsCursor: Bool
    let onBegin: () -> Void
    let onChange: (CGPoint) -> Void   // live, during the drag
    let onCommit: () -> Void          // on release
    let onReset: () -> Void

    @State private var dragging = false

    private var half: CGFloat { CGFloat(0.5 / max(1.01, scale)) }
    private var center: CGPoint {
        let c = target ?? CGPoint(x: 0.5, y: 0.5)
        return CGPoint(x: min(max(half, c.x), 1 - half),
                       y: min(max(half, c.y), 1 - half))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            GeometryReader { geo in
                let W = geo.size.width, H = geo.size.height
                let c = center
                ZStack(alignment: .topLeading) {
                    Group {
                        if let image {
                            Image(nsImage: image).resizable().interpolation(.medium)
                        } else {
                            Rectangle().fill(Color.black.opacity(0.3))
                        }
                    }
                    .overlay(Color.black.opacity(0.32))   // dim so the viewport reads

                    // The region that fills the screen at this zoom level.
                    RoundedRectangle(cornerRadius: 4)
                        .fill(Color.white.opacity(0.10))
                        .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(.white, lineWidth: 2))
                        .frame(width: W / CGFloat(max(1.01, scale)),
                               height: H / CGFloat(max(1.01, scale)))
                        .shadow(color: .black.opacity(0.35), radius: 3)
                        .position(x: c.x * W, y: c.y * H)

                    // Focus reticle.
                    Circle().strokeBorder(.white, lineWidth: 2)
                        .background(Circle().fill(.white.opacity(0.9)))
                        .frame(width: 12, height: 12)
                        .shadow(color: .black.opacity(0.4), radius: 2)
                        .position(x: c.x * W, y: c.y * H)
                }
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { g in
                            if !dragging { dragging = true; onBegin() }
                            let nx = min(max(half, g.location.x / max(1, W)), 1 - half)
                            let ny = min(max(half, g.location.y / max(1, H)), 1 - half)
                            onChange(CGPoint(x: nx, y: ny))
                        }
                        .onEnded { _ in dragging = false; onCommit() }
                )
            }
            .aspectRatio(aspect, contentMode: .fit)
            .frame(maxWidth: .infinity)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.white.opacity(0.12)))

            HStack(spacing: 6) {
                Image(systemName: "scope").font(.caption2).foregroundStyle(.secondary)
                Text(target != nil ? "Drag to move the zoom focus"
                     : followsCursor ? "Follows the cursor — drag to pin a spot"
                     : "Drag to choose where it zooms in")
                    .font(.caption2).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                if target != nil {
                    Button(followsCursor ? "Auto" : "Center", action: onReset)
                        .controlSize(.small)
                        .help(followsCursor ? "Follow the cursor again" : "Recentre the zoom")
                }
            }
        }
    }
}

// MARK: - AVPlayerLayer host

struct PlayerView: NSViewRepresentable {
    let player: AVPlayer
    /// Hands the backing view to whoever needs its on-screen geometry — the
    /// full-screen preview zooms out of (and back into) exactly this view's
    /// video rect. Called again whenever SwiftUI recreates the view.
    var onAttach: ((PlayerNSView) -> Void)? = nil

    func makeNSView(context: Context) -> PlayerNSView {
        let view = PlayerNSView(player: player)
        onAttach?(view)
        return view
    }

    func updateNSView(_ nsView: PlayerNSView, context: Context) {}
}

final class PlayerNSView: NSView {
    private let playerLayer = AVPlayerLayer()

    init(player: AVPlayer) {
        super.init(frame: .zero)
        wantsLayer = true
        playerLayer.player = player
        playerLayer.videoGravity = .resizeAspect
        layer?.addSublayer(playerLayer)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        playerLayer.frame = bounds
        CATransaction.commit()
    }

    /// Where the picture actually is on screen: the aspect-fitted video rect,
    /// not the whole (letterboxed) view. nil while the view is off-window.
    /// Before the first frame the layer reports no video rect, and the whole
    /// view stands in for it.
    var videoFrameOnScreen: NSRect? {
        guard let window else { return nil }
        let video = playerLayer.videoRect
        // The video rect is centred in the layer (.resizeAspect), so it reads
        // the same whether or not the layer's geometry is flipped.
        let local = (video.width > 1 && video.height > 1) ? video : bounds
        return window.convertToScreen(convert(local, to: nil))
    }
}

// MARK: - Premium settings styling

/// Consistent section header for the editor's flat right-hand inspector.
struct SectionHeader: View {
    let title: String
    let icon: String
    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: icon)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.tint)
                .frame(width: 16)
            Text(title.uppercased())
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
                .tracking(0.6)
            Spacer()
        }
        .padding(.bottom, 2)
    }
}

/// A one-tap style preset pill with a subtle hover fill.
/// A premium style card: a mini preview of the look (background + a floating
/// "recording" window) with the style name, hover lift, and press feedback.
struct StyleCard: View {
    let name: String
    let colors: [Color]
    let action: () -> Void
    @State private var hovering = false
    var body: some View {
        Button(action: action) {
            VStack(spacing: 5) {
                ZStack {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(LinearGradient(colors: colors.count > 1 ? colors : colors + colors,
                                             startPoint: .topLeading, endPoint: .bottomTrailing))
                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                        .fill(Color.white.opacity(0.92))
                        .frame(width: 34, height: 21)
                        .shadow(color: .black.opacity(0.3), radius: 2, y: 1)
                }
                .frame(height: 44)
                .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(.white.opacity(0.10), lineWidth: 1))
                Text(name).font(.caption2.weight(.medium)).foregroundStyle(.secondary)
            }
            .scaleEffect(hovering ? 1.03 : 1)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(.spring(response: 0.25, dampingFraction: 0.72), value: hovering)
    }
}

/// A premium color/gradient swatch — soft depth, an accent selection ring that
/// sits *outside* the swatch, and a subtle hover lift.
struct SwatchButton<Fill: View>: View {
    let isSelected: Bool
    let help: String
    let fill: Fill
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(.clear)
            .background(fill.clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous)))
            .frame(height: 40)
            .shadow(color: .black.opacity(0.18), radius: 2, y: 1)
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(.white.opacity(0.12), lineWidth: 1))
            .padding(2)
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(Color.accentColor, lineWidth: 2.5)
                    .opacity(isSelected ? 1 : 0))
            .scaleEffect(hovering ? 1.05 : 1)
            .animation(.easeOut(duration: 0.12), value: hovering)
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
            .onTapGesture(perform: action)
            .help(help)
    }
}

/// One deliberate tonal elevation ladder for the editor, so every surface reads
/// as the same material at a different height — never as clashing system grays.
/// canvas (deepest) → panel (inspector) → card (a grouped section).
enum EditorPalette {
    static func canvas(_ s: ColorScheme) -> Color {
        s == .dark ? Color(red: 0.086, green: 0.086, blue: 0.098)   // #16161A
                   : Color(red: 0.925, green: 0.927, blue: 0.937)
    }
    static func panel(_ s: ColorScheme) -> Color {
        s == .dark ? Color(red: 0.125, green: 0.125, blue: 0.141)   // #202024
                   : Color(red: 0.957, green: 0.959, blue: 0.969)
    }
    static func card(_ s: ColorScheme) -> Color {
        s == .dark ? Color(red: 0.171, green: 0.171, blue: 0.192)   // #2C2C31
                   : Color.white
    }
    static func hairline(_ s: ColorScheme) -> Color {
        s == .dark ? Color.white.opacity(0.07) : Color.black.opacity(0.08)
    }
    static func cardStroke(_ s: ColorScheme) -> Color {
        s == .dark ? Color.white.opacity(0.05) : Color.black.opacity(0.05)
    }
}

private extension View {
    /// A timeline bar that must not be edited while a voiceover take is set up
    /// or recording: any edit would rebuild the preview under the take.
    func lockedWhileRecording(_ locked: Bool) -> some View {
        allowsHitTesting(!locked)
            .opacity(locked ? 0.45 : 1)
            .animation(.easeOut(duration: 0.2), value: locked)
    }
}

private struct SettingsGroup: ViewModifier {
    @Environment(\.colorScheme) private var scheme
    func body(content: Content) -> some View {
        content
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(EditorPalette.card(scheme)))   // borderless, macOS-Settings style
    }
}

extension View {
    /// A grouped inspector section: a soft rounded card that sits one step
    /// above the inspector panel with a hairline edge — cohesive, not boxy.
    func settingsGroup() -> some View { modifier(SettingsGroup()) }
}


/// What an in-progress drag on a blur region is doing. Classified once when the
/// drag starts (from where the pointer went down relative to the selected rect)
/// and then applied to the rect the drag began with, so the region can't drift
/// while the debounced preview rebuild catches up.
enum BlurDragMode {
    case move(UUID)
    case resize(UUID, left: Bool, right: Bool, bottom: Bool, top: Bool)
    case miss

    var id: UUID? {
        switch self {
        case .move(let id): return id
        case .resize(let id, _, _, _, _): return id
        case .miss: return nil
        }
    }

    /// Which edges the pointer grabbed, or nil if it wasn't on the frame at all.
    /// `grab` is the tolerance in canvas units; corners win over edges because
    /// both of their sides match.
    static func resizing(id: UUID, rect: CGRect, at p: CGPoint, grab: CGFloat) -> BlurDragMode? {
        guard rect.insetBy(dx: -grab, dy: -grab).contains(p) else { return nil }
        let left = abs(p.x - rect.minX) <= grab
        let right = abs(p.x - rect.maxX) <= grab
        let bottom = abs(p.y - rect.minY) <= grab
        let top = abs(p.y - rect.maxY) <= grab
        guard left || right || bottom || top else { return nil }
        return .resize(id, left: left, right: right, bottom: bottom, top: top)
    }

    /// The rect this drag produces. Normalised so dragging an edge past the
    /// opposite one flips the rect instead of collapsing it to nothing.
    func apply(to r: CGRect, delta d: CGSize) -> CGRect {
        switch self {
        case .miss:
            return r
        case .move:
            return r.offsetBy(dx: d.width, dy: d.height)
        case .resize(_, let left, let right, let bottom, let top):
            var minX = r.minX, maxX = r.maxX, minY = r.minY, maxY = r.maxY
            if left { minX += d.width }
            if right { maxX += d.width }
            if bottom { minY += d.height }
            if top { maxY += d.height }
            return CGRect(x: min(minX, maxX), y: min(minY, maxY),
                          width: max(6, abs(maxX - minX)), height: max(6, abs(maxY - minY)))
        }
    }
}
