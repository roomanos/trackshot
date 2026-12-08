import AVFoundation

/// A kept section of the recording, in source-time seconds. The final video is
/// the concatenation of all kept ranges; anything between them is cut out.
struct KeptRange: Codable, Hashable, Identifiable {
    var id = UUID()
    var start: Double
    var end: Double
    /// Playback speed multiplier (2 = twice as fast). Optional so older edits
    /// still decode; nil means normal speed.
    var speed: Double?

    var duration: Double { max(0, end - start) }             // source seconds
    var effectiveSpeed: Double { max(0.25, min(4, speed ?? 1)) }
    var outputDuration: Double { duration / effectiveSpeed }  // output seconds
    /// Whether the clip plays audio. Sped clips are silent — sped-up audio
    /// would pitch-shift — and everything that places sound (the recording's
    /// own tracks, voiceover takes) must agree on this one rule, or preview
    /// and export drift apart.
    var playsAudio: Bool { effectiveSpeed == 1 }
}

/// Maps between output time (the trimmed/concatenated result) and source time
/// (positions in the original recording), so effects that live in source time
/// — the zoom camera, cursor track, keystrokes — stay aligned after cuts.
struct ClipMap {
    let ranges: [KeptRange]      // sorted by start, non-overlapping
    let outputDuration: Double
    private let offsets: [Double] // cumulative output start of each range
    /// True when no two ranges overlap, which lets lookups binary-search.
    private let disjoint: Bool

    init(ranges: [KeptRange], fullDuration: Double) {
        let sane = ranges.filter { $0.end > $0.start + 0.001 }.sorted { $0.start < $1.start }
        let effective = sane.isEmpty ? [KeptRange(start: 0, end: max(0.1, fullDuration))] : sane
        self.ranges = effective
        var offs: [Double] = []
        var acc = 0.0
        for r in effective { offs.append(acc); acc += r.outputDuration }   // scaled by speed
        offsets = offs
        outputDuration = acc
        disjoint = zip(effective, effective.dropFirst()).allSatisfy { $0.end <= $1.start }
    }

    /// Output time at which `ranges[i]` starts.
    func outputStart(ofRange i: Int) -> Double { offsets[i] }

    /// Index of the first range starting after `t` (`ranges.count` if none).
    /// The camera maps every 60 Hz frame through here, and Remove Silence can
    /// leave hundreds of clips — a linear walk made that a visible hitch.
    private func firstRange(startingAfter t: Double) -> Int {
        var lo = 0, hi = ranges.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if ranges[mid].start > t { hi = mid } else { lo = mid + 1 }
        }
        return lo
    }

    /// Output time for a source time; a time inside a cut collapses onto the
    /// cut point. The total function behind `TimelineMapping.output(forSource:)`.
    func collapsedOutputTime(forSource tSrc: Double) -> Double {
        if let o = outputTime(forSource: tSrc) { return o }
        guard disjoint else {
            var acc = 0.0
            for r in ranges {
                if tSrc < r.start { return acc }
                acc += r.outputDuration
            }
            return outputDuration
        }
        let j = firstRange(startingAfter: tSrc)
        return j < ranges.count ? offsets[j] : outputDuration
    }

    /// Source time for a given output time (accounts for per-clip speed).
    func sourceTime(forOutput tOut: Double) -> Double {
        let t = max(0, min(outputDuration, tOut))
        for (i, r) in ranges.enumerated() {
            let o0 = offsets[i]
            let o1 = o0 + r.outputDuration
            if t <= o1 || i == ranges.count - 1 {
                return r.start + (t - o0) * r.effectiveSpeed
            }
        }
        return ranges.last?.end ?? 0
    }

    /// Output time for a source time, or nil if that source time was cut out.
    func outputTime(forSource tSrc: Double) -> Double? {
        if disjoint {
            let i = firstRange(startingAfter: tSrc) - 1
            // A split leaves two clips sharing an edge; the earlier one owns it.
            if i > 0, tSrc == ranges[i].start, tSrc <= ranges[i - 1].end {
                return offsets[i - 1] + (tSrc - ranges[i - 1].start) / ranges[i - 1].effectiveSpeed
            }
            guard i >= 0, tSrc <= ranges[i].end else { return nil }
            return offsets[i] + (tSrc - ranges[i].start) / ranges[i].effectiveSpeed
        }
        for (i, r) in ranges.enumerated() where tSrc >= r.start && tSrc <= r.end {
            return offsets[i] + (tSrc - r.start) / r.effectiveSpeed
        }
        return nil
    }
}

/// Converts between stored source-time values and the ripple (output) timeline
/// the editor bars draw in. Cuts are collapsed — deleting a clip closes the gap
/// visually — while zoom/scene data stays glued to its content because it is
/// stored in source time and only *rendered* through this mapping.
struct TimelineMapping {
    let map: ClipMap
    let sourceDuration: Double

    var outputDuration: Double { map.outputDuration }

    /// Total source→output function: times inside a cut collapse onto the cut
    /// point, so a pill spanning a removed section simply shrinks by that much.
    func output(forSource t: Double) -> Double { map.collapsedOutputTime(forSource: t) }

    /// Source time shown at an output time (inverse of `output(forSource:)`).
    func source(forOutput t: Double) -> Double { map.sourceTime(forOutput: t) }
}

/// Builds an AVMutableComposition that concatenates the kept ranges (screen
/// video + all audio tracks + optional camera track), used identically by the
/// live preview and the exporters.
enum ClipCompositionBuilder {
    struct Built {
        let composition: AVMutableComposition
        let clipMap: ClipMap
        let screenTrackID: CMPersistentTrackID
        let cameraTrackID: CMPersistentTrackID?
        var audioMix: AVAudioMix?
        /// Composition tracks carrying voiceover takes — one per set of
        /// non-overlapping pieces, so overlapping takes mix instead of
        /// cutting each other off.
        var voiceoverTrackIDs: [CMPersistentTrackID] = []
        /// The source video's `preferredTransform` — identity for screen
        /// recordings, a 90°/270° turn for portrait phone clips. The composition
        /// track itself stays untransformed (readers and the custom compositor
        /// hand out raw pixels), so every frame consumer applies this once via
        /// `SourceOrientation.upright`.
        var screenTransform: CGAffineTransform = .identity
        /// `VoiceoverSegment.file` values whose take couldn't be loaded
        /// (deleted, unreadable, or no folder given), sorted. Their segments
        /// still silence the original as asked; the editor flags them.
        var missingVoiceoverFiles: [String] = []
    }

    /// Voiceover takes are placed at audio-sample precision: at the 600
    /// timescale the video uses, a piece could land up to ~1.7 ms off the
    /// output time the planner computed — audible as a click where a take
    /// abuts the original. 48 kHz is the takes' own rate and a multiple of 600,
    /// so the composition's clip boundaries convert exactly.
    private static let audioTimescale: CMTimeScale = 48_000
    /// Clips are placed in 600ths of a second, the video convention (whole
    /// frames at 24, 25, 30, 50 and 60 fps).
    private static let clipTimescale: CMTimeScale = 600
    /// Fade at each end of a voiceover piece: long enough to kill the click of
    /// a hard cut in a waveform, short enough not to eat a consonant.
    private static let voiceFade = 0.01
    /// Ramp of the recording's own audio into and out of a duck.
    private static let duckFade = 0.02

    static func build(asset: AVURLAsset, keptRanges: [KeptRange], fullDuration: Double,
                      cameraAsset: AVURLAsset? = nil, cameraDelay: Double = 0,
                      musicAsset: AVURLAsset? = nil, musicVolume: Float = 0.3,
                      clickSoundAsset: AVURLAsset? = nil, clickTimes: [Double] = [],
                      voiceovers: [VoiceoverSegment] = [], voiceoverFolder: URL? = nil) async throws -> Built {

        let clipMap = ClipMap(ranges: keptRanges, fullDuration: fullDuration)
        let comp = AVMutableComposition()
        let assetDuration = try await asset.load(.duration)
        let assetDur = assetDuration.seconds
        let assetEnd = assetDuration.convertScale(clipTimescale, method: .roundTowardZero).value

        guard let videoTrack = try await asset.loadTracks(withMediaType: .video).first,
              let compVideo = comp.addMutableTrack(withMediaType: .video,
                                                   preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw NSError(domain: "TrackShot", code: 40,
                          userInfo: [NSLocalizedDescriptionKey: "No video track to trim."])
        }
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        let compAudio = audioTracks.map { _ in
            comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
        }

        // Optional camera track.
        var camSourceTrack: AVAssetTrack?
        var camDur = 0.0
        var camEnd: Int64 = 0
        var compCamera: AVMutableCompositionTrack?
        if let cameraAsset {
            camSourceTrack = try await cameraAsset.loadTracks(withMediaType: .video).first
            let camDuration = (try? await cameraAsset.load(.duration)) ?? .zero
            camDur = camDuration.seconds.isFinite ? camDuration.seconds : 0
            camEnd = camDur > 0 ? camDuration.convertScale(clipTimescale, method: .roundTowardZero).value : 0
            if camSourceTrack != nil {
                compCamera = comp.addMutableTrack(withMediaType: .video,
                                                  preferredTrackID: kCMPersistentTrackID_Invalid)
            }
        }

        // Each clip ENDS where ClipMap says its output ends, rounded to the
        // nearest 600th — it is not the previous clip's end plus its own
        // length. CMTime(seconds:) truncates, so summing per-clip lengths lost
        // up to a tick per clip, always in the same direction: over the
        // hundreds of clips Remove Silence leaves, the picture and the
        // recording's audio ran 100+ ms ahead of ClipMap — the clock the
        // compositor's overlays, the click ticks and every voiceover duck and
        // take are placed by. Anchored, a boundary is never more than half a
        // tick off, however many clips came before it.
        var cursor: Int64 = 0                    // clip ticks placed so far
        for (i, r) in clipMap.ranges.enumerated() {
            let s = max(0, min(r.start, assetDur))
            let e = max(s, min(r.end, assetDur))
            guard e > s else { continue }
            let speed = r.effectiveSpeed
            let length = (e - s) / speed
            let own = clipTicks(length)
            let anchored = clipTicks(clipMap.outputStart(ofRange: i) + length) - cursor
            // The two disagree by more than rounding only after an earlier
            // clip was clamped at the movie's bounds; then the clip just
            // follows on with its own length.
            var outDur = abs(anchored - own) <= 1 ? anchored : own
            let srcStart = clipTicks(s)
            let srcDur: Int64
            if speed == 1.0 {
                // Normal speed: the source span IS the output span, tick for tick.
                srcDur = min(outDur, assetEnd - srcStart)
                outDur = srcDur
            } else {
                srcDur = min(clipTicks(e), assetEnd) - srcStart
            }
            guard srcDur > 0, outDur > 0 else { continue }
            let at = clipTime(cursor)
            let range = CMTimeRange(start: clipTime(srcStart), duration: clipTime(srcDur))

            try compVideo.insertTimeRange(range, of: videoTrack, at: at)
            if speed != 1.0 {
                compVideo.scaleTimeRange(CMTimeRange(start: at, duration: clipTime(srcDur)),
                                         toDuration: clipTime(outDur))
            }
            // Audio only for normal-speed clips (sped-up audio would pitch-shift;
            // sped clips are silent, keeping preview and export in sync).
            if r.playsAudio {
                for (t, src) in audioTracks.enumerated() {
                    try? compAudio[t]?.insertTimeRange(range, of: src, at: at)
                }
            }
            // Camera: same span, shifted by cameraDelay, scaled by the same speed.
            if let compCamera, let camSourceTrack {
                let cs = max(0, min(r.start + cameraDelay, camDur))
                let ce = max(cs, min(r.end + cameraDelay, camDur))
                let camStart = clipTicks(cs)
                // A webcam covering the whole clip gets exactly the screen's
                // span: a sliver of empty edit at a clip edge would hide the
                // PiP for the frames that land in it.
                let covers = r.start + cameraDelay >= 0 && r.end + cameraDelay <= camDur
                let camSrc = min(srcDur, (covers ? camEnd : min(clipTicks(ce), camEnd)) - camStart)
                if ce - cs > 0.01, camSrc > 0 {
                    try? compCamera.insertTimeRange(
                        CMTimeRange(start: clipTime(camStart), duration: clipTime(camSrc)),
                        of: camSourceTrack, at: at)
                    let camOut = camSrc == srcDur
                        ? outDur : min(outDur, Int64((Double(camSrc) / speed).rounded()))
                    if speed != 1.0 {
                        compCamera.scaleTimeRange(CMTimeRange(start: at, duration: clipTime(camSrc)),
                                                  toDuration: clipTime(camOut))
                    }
                    if camOut < outDur {
                        compCamera.insertEmptyTimeRange(
                            CMTimeRange(start: clipTime(cursor + camOut), duration: clipTime(outDur - camOut)))
                    }
                } else {
                    compCamera.insertEmptyTimeRange(CMTimeRange(start: at, duration: clipTime(outDur)))
                }
            }
            cursor += outDur
        }
        let compositionEnd = clipTime(cursor)

        // Every volume instruction (music level, voiceover fades, ducks) goes
        // into ONE audio mix, assembled at the end.
        var mixParams: [AVMutableAudioMixInputParameters] = []

        // Background music: loop it under the whole output at a lower volume.
        if let musicAsset,
           let musicSrc = try? await musicAsset.loadTracks(withMediaType: .audio).first,
           let compMusic = comp.addMutableTrack(withMediaType: .audio,
                                                preferredTrackID: kCMPersistentTrackID_Invalid) {
            let musicDur = (try? await musicAsset.load(.duration)) ?? .zero
            let musicSec = musicDur.seconds
            let totalSec = compositionEnd.seconds
            if musicSec > 0.1, totalSec > 0 {
                // Loop the music in whole-second math (bounded iterations).
                let maxLoops = Int(totalSec / musicSec) + 2
                var atSec = 0.0
                var loops = 0
                while atSec < totalSec - 0.01, loops < maxLoops {
                    let chunkSec = min(musicSec, totalSec - atSec)
                    try? compMusic.insertTimeRange(
                        CMTimeRange(start: .zero, duration: CMTime(seconds: chunkSec, preferredTimescale: 600)),
                        of: musicSrc, at: CMTime(seconds: atSec, preferredTimescale: 600))
                    atSec += chunkSec
                    loops += 1
                }
                let params = AVMutableAudioMixInputParameters(track: compMusic)
                params.setVolume(musicVolume, at: .zero)
                mixParams.append(params)
            }
        }

        // Click sounds: one tick per kept click on its own audio track, placed
        // in output time so preview and export land the sound on the visual
        // click. `outputTime(forSource:)` drops clicks in cut ranges; densely
        // packed clicks (sped clips) skip ticks that would overlap the previous.
        if let clickSoundAsset, !clickTimes.isEmpty,
           let tickSrc = try? await clickSoundAsset.loadTracks(withMediaType: .audio).first,
           let compTicks = comp.addMutableTrack(withMediaType: .audio,
                                                preferredTrackID: kCMPersistentTrackID_Invalid) {
            let tickDur = ((try? await clickSoundAsset.load(.duration)) ?? .zero).seconds
            let totalSec = compositionEnd.seconds
            if tickDur > 0.005 {
                var lastEnd = -1.0
                for tSrc in clickTimes.sorted() {
                    guard let o = clipMap.outputTime(forSource: tSrc), o >= lastEnd else { continue }
                    let len = min(tickDur, totalSec - o)
                    guard len > 0.005 else { continue }
                    try? compTicks.insertTimeRange(
                        CMTimeRange(start: .zero, duration: CMTime(seconds: len, preferredTimescale: 600)),
                        of: tickSrc, at: CMTime(seconds: o, preferredTimescale: 600))
                    lastEnd = o + tickDur
                }
            }
        }

        // Voiceover: silence (or lower) the recording's own audio under every
        // replaced stretch, and lay the takes over it.
        let totalTicks = compositionEnd.convertScale(audioTimescale, method: .roundTowardZero).value
        let ducks = VoiceoverPlanner.ducks(for: voiceovers, clips: keptRanges, sourceDuration: fullDuration)
        if !ducks.isEmpty {
            // Only the recording's OWN tracks: music and clicks were never part
            // of the narration being replaced, and the takes must stay audible.
            for case let track? in compAudio {
                let params = AVMutableAudioMixInputParameters(track: track)
                applyDucks(ducks, to: params, totalTicks: totalTicks)
                mixParams.append(params)
            }
        }
        let voice = await placeVoiceovers(voiceovers, folder: voiceoverFolder, keptRanges: keptRanges,
                                          fullDuration: fullDuration, totalTicks: totalTicks, into: comp)
        mixParams += voice.params
        var voiceoverTrackIDs = voice.trackIDs

        // An audio track that ended up with no media (every click cut out,
        // every clip sped, degenerate music, every take piece clamped away)
        // must not survive: when ALL tracks fed to AVAssetReaderAudioMixOutput
        // are empty, startReading() fails with -11800/-12710 and the whole
        // export dies. Drop them along with THEIR mix parameters — only theirs:
        // dropping the whole mix would silently lose the music volume and
        // every duck on the tracks that remain.
        var removed = Set<CMPersistentTrackID>()
        for track in comp.tracks(withMediaType: .audio) where track.segments.allSatisfy(\.isEmpty) {
            removed.insert(track.trackID)
            comp.removeTrack(track)
        }
        mixParams.removeAll { removed.contains($0.trackID) }
        voiceoverTrackIDs.removeAll { removed.contains($0) }

        var audioMix: AVAudioMix?
        if !mixParams.isEmpty {
            let mix = AVMutableAudioMix()
            mix.inputParameters = mixParams
            audioMix = mix
        }

        return Built(composition: comp, clipMap: clipMap,
                     screenTrackID: compVideo.trackID, cameraTrackID: compCamera?.trackID,
                     audioMix: audioMix,
                     voiceoverTrackIDs: voiceoverTrackIDs,
                     screenTransform: (try? await videoTrack.load(.preferredTransform)) ?? .identity,
                     missingVoiceoverFiles: voice.missingFiles)
    }

    // MARK: Ticks

    /// Seconds → whole ticks ROUNDED to the nearest (CMTime(seconds:) would
    /// truncate). Clips in 600ths, audio in 48 kHz samples.
    private static func clipTicks(_ seconds: Double) -> Int64 {
        Int64((seconds * Double(clipTimescale)).rounded())
    }
    private static func clipTime(_ ticks: Int64) -> CMTime { CMTime(value: ticks, timescale: clipTimescale) }
    private static func ticks(_ seconds: Double) -> Int64 {
        Int64((seconds * Double(audioTimescale)).rounded())
    }
    private static func time(_ ticks: Int64) -> CMTime { CMTime(value: ticks, timescale: audioTimescale) }

    // MARK: Voiceover

    /// Ramps the recording's own audio along the planner's duck steps. Every
    /// level change gets one ramp, lying inside the QUIETER of the two sides
    /// it joins — for a lone duck: 1 → L over its first `duckFade`, L → 1 over
    /// its last. A step thus ramps at most at both of its ends, each within
    /// half its length, and whole-tick arithmetic lets ramps touch but never
    /// overlap (overlapping ramps on one track are undefined).
    private static func applyDucks(_ ducks: [VoiceoverPlanner.Duck], to params: AVMutableAudioMixInputParameters,
                                   totalTicks: Int64) {
        let steps: [(a: Int64, b: Int64, level: Float)] = ducks.compactMap { duck in
            let a = max(0, ticks(duck.start)), b = min(totalTicks, ticks(duck.end))
            return b > a ? (a, b, Float(duck.level)) : nil
        }
        for (i, step) in steps.enumerated() {
            let before: Float = i > 0 && steps[i - 1].b == step.a ? steps[i - 1].level : 1
            let after: Float = i + 1 < steps.count && steps[i + 1].a == step.b ? steps[i + 1].level : 1
            let fade = min(ticks(duckFade), (step.b - step.a) / 2)
            guard fade > 0 else { continue }
            if step.level < before {
                params.setVolumeRamp(fromStartVolume: before, toEndVolume: step.level,
                                     timeRange: CMTimeRange(start: time(step.a), duration: time(fade)))
            }
            if step.level < after {
                params.setVolumeRamp(fromStartVolume: step.level, toEndVolume: after,
                                     timeRange: CMTimeRange(start: time(step.b - fade), duration: time(fade)))
            }
        }
    }

    /// A take opened for placement. The asset is held on purpose:
    /// `AVAssetTrack.asset` is weak, and inserting a track whose asset has
    /// already been released fails (-11800 / -12780).
    private struct Take {
        let asset: AVURLAsset
        let track: AVAssetTrack
        let duration: Double
    }

    /// Opens one take: its first audio track and how many seconds of it can be
    /// placed. nil when the file is gone or has no readable audio.
    private static func loadTake(_ file: String, in folder: URL?) async -> Take? {
        guard let folder else { return nil }
        let url = folder.appendingPathComponent(file)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        // Precise timing: pieces start at arbitrary offsets into the take, and
        // an imported MP3 without a seek table would otherwise be entered at
        // estimated positions — drifting against the picture after a cut.
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard let track = try? await asset.loadTracks(withMediaType: .audio).first else { return nil }
        var duration = (try? await asset.load(.duration).seconds) ?? 0
        // The track can end before the container claims to (encoder priming /
        // a truncated write); never ask for media past its last sample.
        if let range = try? await track.load(.timeRange), range.end.seconds.isFinite, range.end.seconds > 0 {
            duration = duration > 0 ? min(duration, range.end.seconds) : range.end.seconds
        }
        guard duration.isFinite, duration >= VoiceoverPlanner.minPieceDuration else { return nil }
        return Take(asset: asset, track: track, duration: duration)
    }

    /// Lays every take piece onto composition audio tracks (one per packed
    /// lane) with a short fade at each end, truncated at the composition's
    /// end. Returns the tracks' mix parameters, their IDs and the takes that
    /// couldn't be loaded.
    private static func placeVoiceovers(_ voiceovers: [VoiceoverSegment], folder: URL?,
                                        keptRanges: [KeptRange], fullDuration: Double,
                                        totalTicks: Int64, into comp: AVMutableComposition) async
        -> (params: [AVMutableAudioMixInputParameters], trackIDs: [CMPersistentTrackID], missingFiles: [String]) {
        let files = Set(voiceovers.compactMap(\.file)).sorted()
        guard !files.isEmpty else { return ([], [], []) }

        var takes: [String: Take] = [:]
        var missing: [String] = []
        for file in files {
            guard let take = await loadTake(file, in: folder) else { missing.append(file); continue }
            takes[file] = take
        }
        let fileDurations = takes.mapValues(\.duration)

        let pieces = VoiceoverPlanner.pieces(for: voiceovers, clips: keptRanges,
                                             sourceDuration: fullDuration, fileDurations: fileDurations)
        let minTicks = ticks(VoiceoverPlanner.minPieceDuration)
        var allParams: [AVMutableAudioMixInputParameters] = []
        var trackIDs: [CMPersistentTrackID] = []
        for lane in VoiceoverPlanner.packTracks(pieces) {
            guard let track = comp.addMutableTrack(withMediaType: .audio,
                                                   preferredTrackID: kCMPersistentTrackID_Invalid) else { continue }
            let params = AVMutableAudioMixInputParameters(track: track)
            // End of the media placed so far. insertTimeRange INSERTS — it
            // would ripple anything already after `at` — so a piece must never
            // start before this; rounding overlaps are shaved off its head.
            var laneEnd: Int64 = 0
            for piece in lane {
                guard let take = takes[piece.file] else { continue }
                var at = ticks(piece.outputStart)
                var from = ticks(piece.fileStart)
                if at < laneEnd { from += laneEnd - at; at = laneEnd }
                let end = min(ticks(piece.outputEnd), totalTicks, at + (ticks(take.duration) - from))
                guard end - at >= minTicks else { continue }
                // A gap before `at` needs no insertEmptyTimeRange: inserting
                // past a track's end pads it with an empty edit (pinned by
                // VoiceoverTests.testPiecesLandAtTheirOutputTimeAfterAGap).
                do {
                    try track.insertTimeRange(CMTimeRange(start: time(from), duration: time(end - at)),
                                              of: take.track, at: time(at))
                } catch {
                    continue
                }
                laneEnd = end
                let volume = Float(piece.volume)
                let fade = min(ticks(voiceFade), (end - at) / 4)
                params.setVolumeRamp(fromStartVolume: 0, toEndVolume: volume,
                                     timeRange: CMTimeRange(start: time(at), duration: time(fade)))
                params.setVolumeRamp(fromStartVolume: volume, toEndVolume: 0,
                                     timeRange: CMTimeRange(start: time(end - fade), duration: time(fade)))
            }
            allParams.append(params)
            trackIDs.append(track.trackID)
        }
        // The optimizer may end `takes`' lifetime at its last lookup — before
        // the final insert. The assets must outlive every insert (see `Take`).
        withExtendedLifetime(takes) {}
        return (allParams, trackIDs, missing)
    }
}
