import AVFoundation
import CoreMedia
import Foundation

// MARK: - Envelope

/// A loudness envelope of a recording's audio in SOURCE time — the data behind
/// the editor's waveform track and its silence detection.
///
/// Every audio track of the recording (system audio + microphone, or an
/// imported clip's own track) is mixed down to one mono stream first, so the
/// envelope describes what you will actually HEAR: one combined row, not one
/// lane per input.
///
/// Two levels are kept per hop. `peakDB` is the loudest sample — it gives the
/// waveform its lively outline. `rmsDB` is the energy of the hop, which is what
/// silence detection thresholds against and what the solid body of the
/// waveform draws, so "bars below the threshold line get cut" is literally true
/// on screen.
struct AudioEnvelope: Equatable {
    /// Envelope resolution: buckets ("hops") per second.
    let hopsPerSecond: Double
    /// Source seconds the envelope covers.
    let duration: Double
    /// Loudest sample of each hop, dBFS.
    let peakDB: [Float]
    /// RMS level of each hop, dBFS.
    let rmsDB: [Float]

    /// Everything quieter than this reads as digital silence.
    static let silenceFloorDB: Float = -100

    init(hopsPerSecond: Double, duration: Double, peakDB: [Float], rmsDB: [Float]) {
        self.hopsPerSecond = max(1, hopsPerSecond)
        self.duration = max(0, duration)
        self.peakDB = peakDB
        self.rmsDB = rmsDB
    }

    /// A track that exists but carries no sound at all.
    static func silent(duration: Double, hopsPerSecond: Double) -> AudioEnvelope {
        let n = max(1, Int((max(0.1, duration) * hopsPerSecond).rounded(.up)))
        let floor = [Float](repeating: silenceFloorDB, count: n)
        return AudioEnvelope(hopsPerSecond: hopsPerSecond, duration: duration,
                             peakDB: floor, rmsDB: floor)
    }

    var hopCount: Int { peakDB.count }
    var hopDuration: Double { 1 / hopsPerSecond }
    var isEmpty: Bool { peakDB.isEmpty }

    /// The loudest moment in the whole recording, dBFS.
    var maxPeakDB: Double { Double(peakDB.max() ?? Self.silenceFloorDB) }

    /// True when there is audio data but nothing audible in it — the editor
    /// says so instead of drawing a flat line and leaving the user guessing.
    var isEssentiallySilent: Bool { maxPeakDB < -70 }

    /// Amplitude (0…1) → dBFS, floored so log(0) can't escape.
    static func dB(_ amplitude: Double) -> Float {
        guard amplitude > 1e-6 else { return silenceFloorDB }
        return Float(max(Double(silenceFloorDB), 20 * log10(amplitude)))
    }

    /// The loudest peak and RMS anywhere in `[t0, t1]`, dBFS. Used per drawn
    /// bar, so a bar never hides a transient that fell between two samples.
    func levels(from t0: Double, to t1: Double) -> (peak: Double, rms: Double) {
        let floor = Double(Self.silenceFloorDB)
        guard !peakDB.isEmpty else { return (floor, floor) }
        let last = peakDB.count - 1
        let a = min(last, max(0, Int((min(t0, t1) * hopsPerSecond).rounded(.down))))
        let b = min(last, max(a, Int((max(t0, t1) * hopsPerSecond).rounded(.up)) - 1))
        var p = Self.silenceFloorDB
        var r = Self.silenceFloorDB
        for i in a...b {
            if peakDB[i] > p { p = peakDB[i] }
            if rmsDB[i] > r { r = rmsDB[i] }
        }
        return (Double(p), Double(r))
    }

    /// A silence threshold derived from the recording itself: comfortably above
    /// its own noise floor but well below its speech level, so "silence" means
    /// room tone rather than the quiet half of a sentence. Recordings with no
    /// clear separation between the two fall back to a safe default.
    var suggestedThresholdDB: Double {
        guard rmsDB.count > 8 else { return -38 }
        let sorted = rmsDB.sorted()
        func percentile(_ p: Double) -> Double {
            let i = min(sorted.count - 1, max(0, Int(p * Double(sorted.count - 1))))
            return Double(sorted[i])
        }
        let noiseFloor = percentile(0.10)
        // The loudest few percent describe the content. A middling percentile
        // would not: in a recording that is mostly quiet — a sparse voice-over,
        // a demo with occasional UI sound — even the 85th percentile is still
        // silence, and a threshold derived from it cuts nothing.
        let content = max(percentile(0.95), Double(sorted[sorted.count - 1]) - 6)
        // No usable separation (a constant tone, a hiss with nothing over it):
        // sit just above the floor, which finds nothing rather than eating the
        // recording.
        guard content > noiseFloor + 6 else { return min(-18, max(-60, noiseFloor + 6)) }
        // Above the floor, below the content — and never so high that normal
        // speech starts getting cut.
        let t = max(noiseFloor + 8, min(noiseFloor + 14, content - 12))
        return min(-18, max(-60, t))
    }
}

// MARK: - Envelope persistence

/// Analysis decodes the whole audio track, so the result is cached next to the
/// recording. `capture.mov` never changes once written, which makes the cache
/// unconditionally valid — a duration mismatch (a hand-edited folder) simply
/// falls back to re-analysing.
extension AudioEnvelope: Codable {
    private enum CodingKeys: String, CodingKey { case version, hopsPerSecond, duration, peak, rms }
    private static let formatVersion = 1

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let version = try c.decode(Int.self, forKey: .version)
        guard version == Self.formatVersion else {
            throw DecodingError.dataCorruptedError(forKey: .version, in: c,
                                                   debugDescription: "Unsupported waveform cache version")
        }
        let peaks = Self.floats(from: try c.decode(Data.self, forKey: .peak))
        let rms = Self.floats(from: try c.decode(Data.self, forKey: .rms))
        guard peaks.count == rms.count else {
            throw DecodingError.dataCorruptedError(forKey: .rms, in: c,
                                                   debugDescription: "Mismatched waveform channels")
        }
        self.init(hopsPerSecond: try c.decode(Double.self, forKey: .hopsPerSecond),
                  duration: try c.decode(Double.self, forKey: .duration),
                  peakDB: peaks, rmsDB: rms)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(Self.formatVersion, forKey: .version)
        try c.encode(hopsPerSecond, forKey: .hopsPerSecond)
        try c.encode(duration, forKey: .duration)
        try c.encode(Self.data(from: peakDB), forKey: .peak)
        try c.encode(Self.data(from: rmsDB), forKey: .rms)
    }

    /// Copies through an aligned array — a `Data` decoded from base64 has no
    /// alignment guarantee, so binding its bytes to `Float` directly is unsafe.
    private static func floats(from data: Data) -> [Float] {
        let count = data.count / MemoryLayout<Float>.size
        guard count > 0 else { return [] }
        var out = [Float](repeating: 0, count: count)
        out.withUnsafeMutableBytes { raw in
            _ = data.copyBytes(to: raw, count: count * MemoryLayout<Float>.size)
        }
        return out
    }

    private static func data(from floats: [Float]) -> Data {
        floats.withUnsafeBufferPointer { Data(buffer: $0) }
    }
}

enum AudioEnvelopeStore {
    /// Reads a cached envelope, rejecting one that doesn't describe this
    /// recording's length.
    static func load(from url: URL, expectedDuration: Double) -> AudioEnvelope? {
        guard let data = try? Data(contentsOf: url),
              let env = try? JSONDecoder().decode(AudioEnvelope.self, from: data),
              !env.isEmpty,
              abs(env.duration - expectedDuration) < 0.75 else { return nil }
        return env
    }

    static func save(_ envelope: AudioEnvelope, to url: URL) {
        guard let data = try? JSONEncoder().encode(envelope) else { return }
        try? data.write(to: url, options: .atomic)
    }
}

// MARK: - Extraction

/// Decodes a recording's audio once and reduces it to an `AudioEnvelope`.
enum AudioWaveformExtractor {
    /// 20 ms buckets: fine enough to show individual syllables and to place a
    /// silence cut accurately, coarse enough that a 30-minute recording is
    /// still under 100k samples.
    static let hopsPerSecond: Double = 50
    /// Analysis rate. Speech and UI sound live far below Nyquist here, and
    /// decoding to a low rate keeps a long recording's analysis quick.
    private static let analysisSampleRate: Double = 22050

    enum Outcome: Equatable {
        case ready(AudioEnvelope)
        /// The file has no audio track at all (a muted screen recording).
        case noAudio
        /// The audio track exists but couldn't be decoded.
        case failed
    }

    /// - progress: called off the main actor with 0…1 as decoding advances.
    static func analyze(url: URL, duration: Double,
                        progress: (@Sendable (Double) -> Void)? = nil) async -> Outcome {
        let asset = AVURLAsset(url: url)
        guard let tracks = try? await asset.loadTracks(withMediaType: .audio), !tracks.isEmpty else {
            return .noAudio
        }
        let assetDuration = (try? await asset.load(.duration).seconds) ?? 0
        let total = max(0.1, duration > 0.1 ? duration : assetDuration)
        let hopCount = max(1, Int((total * hopsPerSecond).rounded(.up)))

        // One mono stream out of every audio track — the "combined" waveform.
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
            AVNumberOfChannelsKey: 1,
            AVSampleRateKey: analysisSampleRate,
        ]
        guard let reader = try? AVAssetReader(asset: asset) else { return .failed }
        let output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: settings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { return .failed }
        reader.add(output)
        guard reader.startReading() else { return .failed }

        var peak = [Float](repeating: 0, count: hopCount)
        var energy = [Double](repeating: 0, count: hopCount)
        var samples = [Int](repeating: 0, count: hopCount)
        var buffersRead = 0

        while let sb = output.copyNextSampleBuffer() {
            if Task.isCancelled {
                reader.cancelReading()
                return .failed
            }
            // Position by presentation time, never by assuming the stream is
            // contiguous: a mic track that starts after the video would
            // otherwise slide the whole envelope out of sync with the picture.
            let pts = CMSampleBufferGetPresentationTimeStamp(sb).seconds
            var rate = analysisSampleRate
            if let fd = CMSampleBufferGetFormatDescription(sb),
               let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fd)?.pointee,
               asbd.mSampleRate > 0 {
                rate = asbd.mSampleRate
            }
            guard pts.isFinite else { continue }

            try? sb.withAudioBufferList { list, _ in
                for buffer in list {
                    guard let raw = buffer.mData else { continue }
                    let channels = max(1, Int(buffer.mNumberChannels))
                    let floatCount = Int(buffer.mDataByteSize) / MemoryLayout<Float>.size
                    let frames = floatCount / channels
                    guard frames > 0 else { continue }
                    let p = raw.assumingMemoryBound(to: Float.self)
                    for f in 0..<frames {
                        let h = Int((pts + Double(f) / rate) * hopsPerSecond)
                        guard h >= 0, h < hopCount else { continue }
                        var loudest: Float = 0
                        var square = 0.0
                        for c in 0..<channels {
                            let v = p[f * channels + c]
                            let a = abs(v)
                            if a > loudest { loudest = a }
                            square += Double(v) * Double(v)
                        }
                        if loudest > peak[h] { peak[h] = loudest }
                        energy[h] += square / Double(channels)
                        samples[h] += 1
                    }
                }
            }
            buffersRead += 1
            if buffersRead % 256 == 0, let progress {
                progress(min(1, max(0, pts / total)))
            }
        }

        if buffersRead == 0 {
            // Nothing decoded: a genuinely empty track is fine, a broken one is not.
            return reader.status == .completed
                ? .ready(.silent(duration: total, hopsPerSecond: hopsPerSecond))
                : .failed
        }

        var peakDB = [Float](repeating: AudioEnvelope.silenceFloorDB, count: hopCount)
        var rmsDB = [Float](repeating: AudioEnvelope.silenceFloorDB, count: hopCount)
        for i in 0..<hopCount where samples[i] > 0 {
            peakDB[i] = AudioEnvelope.dB(Double(peak[i]))
            rmsDB[i] = AudioEnvelope.dB((energy[i] / Double(samples[i])).squareRoot())
        }
        progress?(1)
        return .ready(AudioEnvelope(hopsPerSecond: hopsPerSecond, duration: total,
                                    peakDB: peakDB, rmsDB: rmsDB))
    }
}

// MARK: - Silence detection

/// A stretch of source time. Used for the silence a plan would remove — a
/// plain struct rather than `ClosedRange`, which traps on an inverted bound.
struct SilenceSpan: Equatable, Hashable, Identifiable {
    var start: Double
    var end: Double
    var id: String { "\(start)-\(end)" }
    var duration: Double { max(0, end - start) }
}

/// What counts as silence worth cutting. The defaults suit narrated screen
/// recordings; the editor seeds `thresholdDB` from the recording's own noise
/// floor the first time the panel opens.
struct SilenceOptions: Equatable {
    /// Anything quieter than this (dBFS, RMS) is a candidate for removal.
    var thresholdDB: Double = -38
    /// Quiet stretches shorter than this are breathing, not dead air — kept.
    var minSilence: Double = 0.7
    /// Time kept on each side of every sound, so words don't get clipped.
    var padding: Double = 0.12

    static let thresholdRange: ClosedRange<Double> = -60...(-15)
    static let minSilenceRange: ClosedRange<Double> = 0.2...3.0
    static let paddingRange: ClosedRange<Double> = 0...0.6
}

/// The result of applying `SilenceOptions` to the current timeline: the clips
/// that would survive, the silence that would go, and what it costs in length.
struct SilencePlan: Equatable {
    var keep: [KeptRange]
    var cuts: [SilenceSpan]
    /// Output seconds before applying (speed-adjusted).
    var currentDuration: Double
    /// Output seconds after applying (speed-adjusted).
    var resultDuration: Double

    var removedSeconds: Double { max(0, currentDuration - resultDuration) }
    /// Nothing worth doing — either no silence found, or only slivers.
    var isEmpty: Bool { cuts.isEmpty || removedSeconds < 0.05 }
    /// Applying this would delete the whole recording; the editor refuses.
    var removesEverything: Bool { keep.isEmpty }
}

/// Turns a loudness envelope into "keep this, cut that".
enum SilenceDetector {
    /// A cut shorter than this isn't worth a seam in the timeline — the quiet
    /// is left in place instead of littering the track with hairline splits.
    static let minimumCut = 0.15
    /// A kept sliver shorter than this can't hold a frame; it's dropped.
    static let minimumKeep = 0.06

    /// The stretches of the recording that carry sound, already bridged over
    /// short pauses and padded for breathing room.
    static func voicedSpans(envelope: AudioEnvelope, options: SilenceOptions) -> [SilenceSpan] {
        let n = envelope.rmsDB.count
        let duration = envelope.duration
        guard n > 0, duration > 0 else { return [] }
        let hop = envelope.hopDuration

        // A short max-filter bridges the gaps *inside* speech (between
        // syllables, the closure before a plosive) so one word doesn't get
        // shredded into five clips.
        let radius = max(1, Int((0.05 * envelope.hopsPerSecond).rounded()))
        let smoothed = maxFiltered(envelope.rmsDB, radius: radius)
        let threshold = Float(options.thresholdDB)

        var spans: [SilenceSpan] = []
        var runStart: Int?
        for i in 0..<n {
            if smoothed[i] > threshold {
                if runStart == nil { runStart = i }
            } else if let s = runStart {
                spans.append(SilenceSpan(start: Double(s) * hop, end: Double(i) * hop))
                runStart = nil
            }
        }
        if let s = runStart {
            spans.append(SilenceSpan(start: Double(s) * hop, end: duration))
        }
        guard !spans.isEmpty else { return [] }

        // Keep pauses that are shorter than the user's threshold for "dead air".
        var bridged: [SilenceSpan] = [spans[0]]
        for s in spans.dropFirst() {
            if s.start - bridged[bridged.count - 1].end < options.minSilence {
                bridged[bridged.count - 1].end = max(bridged[bridged.count - 1].end, s.end)
            } else {
                bridged.append(s)
            }
        }

        // Breathing room, then merge whatever now touches — including gaps too
        // small to be worth cutting at all.
        var padded: [SilenceSpan] = []
        for s in bridged {
            let grown = SilenceSpan(start: max(0, s.start - options.padding),
                                    end: min(duration, s.end + options.padding))
            if var last = padded.last, grown.start <= last.end + minimumCut {
                last.end = max(last.end, grown.end)
                padded[padded.count - 1] = last
            } else {
                padded.append(grown)
            }
        }
        return padded.filter { $0.duration > minimumKeep }
    }

    /// Intersects the CURRENT clips with the voiced spans, so removing silence
    /// refines an edit instead of throwing it away: existing trims survive and
    /// each surviving piece inherits its parent clip's speed.
    static func plan(clips: [KeptRange], sourceDuration: Double,
                     envelope: AudioEnvelope, options: SilenceOptions) -> SilencePlan {
        let voiced = voicedSpans(envelope: envelope, options: options)
        let ordered = clips.filter { $0.duration > 0.001 }.sorted { $0.start < $1.start }
        let before = ordered.isEmpty ? 0 : ClipMap(ranges: ordered, fullDuration: sourceDuration).outputDuration

        guard !voiced.isEmpty else {
            // Everything is below the threshold — nothing survives.
            return SilencePlan(keep: [], cuts: ordered.map { SilenceSpan(start: $0.start, end: $0.end) },
                               currentDuration: before, resultDuration: 0)
        }

        var keep: [KeptRange] = []
        var cuts: [SilenceSpan] = []

        for clip in ordered {
            var cursor = clip.start
            var lastKeptIndex: Int?
            for span in voiced where span.end > clip.start + 0.001 && span.start < clip.end - 0.001 {
                var start = max(clip.start, span.start)
                let end = min(clip.end, span.end)
                guard end - start > minimumKeep else { continue }
                // A gap too small to be worth a seam is simply kept.
                if start - cursor < minimumCut { start = cursor }
                if start > cursor {
                    cuts.append(SilenceSpan(start: cursor, end: start))
                    keep.append(KeptRange(start: start, end: end, speed: clip.speed))
                    lastKeptIndex = keep.count - 1
                } else if let i = lastKeptIndex {
                    keep[i].end = end                       // absorbed the sliver
                } else {
                    keep.append(KeptRange(start: start, end: end, speed: clip.speed))
                    lastKeptIndex = keep.count - 1
                }
                cursor = end
            }
            let tail = clip.end - cursor
            if tail > minimumCut {
                cuts.append(SilenceSpan(start: cursor, end: clip.end))
            } else if tail > 0, let i = lastKeptIndex {
                keep[i].end = clip.end                      // trailing sliver stays put
            } else if tail > 0 {
                cuts.append(SilenceSpan(start: cursor, end: clip.end))
            }
        }

        let after = keep.isEmpty ? 0 : ClipMap(ranges: keep, fullDuration: sourceDuration).outputDuration
        return SilencePlan(keep: keep, cuts: cuts, currentDuration: before, resultDuration: after)
    }

    /// Sliding maximum over ±`radius` samples.
    static func maxFiltered(_ values: [Float], radius: Int) -> [Float] {
        guard radius > 0, values.count > 1 else { return values }
        var out = values
        let n = values.count
        for i in 0..<n {
            var m = values[i]
            let lo = max(0, i - radius), hi = min(n - 1, i + radius)
            for j in lo...hi where values[j] > m { m = values[j] }
            out[i] = m
        }
        return out
    }
}
