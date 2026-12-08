import Foundation

/// A stretch of the recording whose audio is replaced — the "punch-in"
/// voiceover: re-record a part of the narration you didn't like, or simply
/// silence it.
///
/// Stored in SOURCE time like every other timeline item, so it rides its
/// content through cuts. A take behaves exactly as the recording's own audio
/// would have in its place: trimmed away with the video it sits under, and
/// silent inside sped-up clips (sped audio would pitch-shift — the same rule
/// the original audio follows).
struct VoiceoverSegment: Codable, Hashable, Identifiable {
    var id = UUID()
    /// Source seconds.
    var start: Double
    var end: Double
    /// The take, relative to the recording folder (e.g. "voiceover/take-….m4a").
    /// nil = a plain mute: the recording's audio is silenced and nothing
    /// replaces it.
    var file: String?
    /// Seconds into `file` that play at `start`. File time maps 1:1 onto
    /// source time from there.
    var fileOffset: Double = 0
    /// Length of the take in seconds, known when it was recorded or imported,
    /// so the timeline can clamp a pill's edges without opening the file.
    var fileDuration: Double?
    /// Gain applied to the take (1 = as recorded).
    var volume: Double = 1
    /// Level of the recording's OWN audio under this segment: 0 = replaced
    /// (the default), 1 = untouched (the take is mixed over it).
    var originalVolume: Double = 0

    static let volumeRange: ClosedRange<Double> = 0...2

    var duration: Double { max(0, end - start) }
    var hasAudio: Bool { file != nil }
    var effectiveVolume: Double { min(Self.volumeRange.upperBound, max(Self.volumeRange.lowerBound, volume)) }
    var effectiveOriginalVolume: Double { min(1, max(0, originalVolume)) }

    /// Earliest source time the take can start at — its first sample.
    /// A plain mute has no such limit.
    var earliestStart: Double { hasAudio ? start - fileOffset : -.infinity }

    /// Latest source time the take can reach — its last sample. A plain mute,
    /// or a take of unknown length, has no such limit.
    var latestEnd: Double {
        guard hasAudio, let fileDuration else { return .infinity }
        return start - fileOffset + fileDuration
    }
}

// MARK: - Planning

/// Pure planning between source-time voiceover segments and the output
/// timeline. No AVFoundation in here on purpose: every decision about WHERE a
/// take plays and WHAT it silences is arithmetic over clips, so it is unit
/// tested on its own and `ClipCompositionBuilder` only has to execute the plan.
///
/// The two directions:
/// * a take spoken while the OUTPUT played is turned into source-time
///   segments once, when recording stops (`segments(recordedFrom:…)`);
/// * stored segments are mapped back onto the output on every rebuild
///   (`pieces`, `ducks`), so cuts, splits and speed changes made after the
///   take was recorded are honoured without rewriting the stored data.
enum VoiceoverPlanner {
    /// One contiguous stretch of a take, placed on the OUTPUT timeline.
    struct Piece: Equatable {
        var file: String
        var outputStart: Double
        /// Seconds into `file` that play at `outputStart`.
        var fileStart: Double
        var duration: Double
        var volume: Double
        var outputEnd: Double { outputStart + duration }
    }

    /// The recording's own audio plays at `level` over output seconds [start, end).
    struct Duck: Equatable {
        var start: Double
        var end: Double
        var level: Double
    }

    /// A take stretch shorter than this isn't worth a segment: it only arises
    /// where a take brushes a clip boundary, and a 10 ms pill could be neither
    /// seen nor grabbed on the timeline.
    static let minSegmentDuration = 0.01
    /// Shortest piece worth a composition segment. Below this its fades
    /// (≤ a quarter of the piece each) would be inaudibly short anyway.
    static let minPieceDuration = 0.005
    /// Two edges this close are the same instant. A split leaves two clips
    /// sharing an edge exactly, but output offsets are sums of doubles, so
    /// "the same" has to allow for rounding.
    static let contiguityTolerance = 0.0005
    /// Ducks closer than this are bridged: restoring the original for a few
    /// milliseconds between two replaced stretches is an audible blip, not a
    /// feature.
    static let duckMergeGap = 0.05
    /// An original level at or above this is "untouched" — no duck at all.
    static let untouchedLevel = 0.999
    /// Two original levels closer than this are the same level.
    static let levelTolerance = 1e-6

    // MARK: Take → segments

    /// Turns a take recorded while the output played [`outStart`, `outEnd`)
    /// into source-time segments: one per normal-speed clip the take crossed,
    /// merged again across a mere split (where source and file both continue
    /// seamlessly).
    ///
    /// - fileOffsetAtStart: seconds into the take that were being recorded
    ///   when output time `outStart` played (`playHost − firstSampleHost`).
    ///   Negative when the microphone delivered its first sample late; the
    ///   segment then starts at that first sample instead of before it, so
    ///   `earliestStart ≤ start` holds for every segment this returns.
    /// - fileDuration: length of the take; stretches past its last sample are
    ///   truncated or dropped. nil = unknown (no clamp).
    /// - file: nil plans a plain mute over the range (fileOffset stays 0 and
    ///   segments merge on source contiguity alone).
    /// - Returns: the segments in source order, and `droppedSeconds` — output
    ///   seconds spoken over sped-up clips, which can't carry audio (sped
    ///   audio would pitch-shift) and are therefore lost. Truncation at the
    ///   take's end isn't counted: nothing was recorded there.
    static func segments(recordedFrom outStart: Double, to outEnd: Double,
                         clips: [KeptRange], sourceDuration: Double,
                         file: String?, fileOffsetAtStart: Double, fileDuration: Double?,
                         originalVolume: Double = 0) -> (segments: [VoiceoverSegment], droppedSeconds: Double) {
        guard outEnd > outStart else { return ([], 0) }
        let map = ClipMap(ranges: clips, fullDuration: sourceDuration)
        var result: [VoiceoverSegment] = []
        var dropped = 0.0

        for (i, clip) in map.ranges.enumerated() {
            let c0 = map.outputStart(ofRange: i)
            let c1 = c0 + clip.outputDuration
            let a = max(c0, outStart), b = min(c1, outEnd)
            guard b > a else { continue }
            guard clip.playsAudio else { dropped += b - a; continue }

            // Normal speed: output and source advance 1:1 inside the clip.
            var start = clip.start + (a - c0)
            var end = clip.start + (b - c0)
            var offset = 0.0
            if file != nil {
                offset = fileOffsetAtStart + (a - outStart)
                if offset < 0 { start -= offset; offset = 0 }   // before the first sample
                if let fileDuration { end = min(end, start + (fileDuration - offset)) }
            }
            guard end - start >= minSegmentDuration else { continue }

            if let last = result.last,
               abs(last.end - start) <= contiguityTolerance,
               file == nil || abs(last.fileOffset + last.duration - offset) <= contiguityTolerance {
                result[result.count - 1].end = end
                continue
            }
            result.append(VoiceoverSegment(start: start, end: end, file: file,
                                           fileOffset: offset, fileDuration: fileDuration,
                                           originalVolume: originalVolume))
        }
        return (result, dropped)
    }

    // MARK: Segments → output

    /// Where each take plays on the output, given the CURRENT clips.
    ///
    /// A segment plays exactly where the recording's own audio would have:
    /// only inside normal-speed clips, and a cut made after recording simply
    /// skips the matching part of the take (the file position stays glued to
    /// source time, so the words after the cut stay in sync with the picture).
    /// Plain mutes and takes missing from `fileDurations` (deleted or
    /// unreadable) produce nothing. Sorted by `outputStart`.
    static func pieces(for segments: [VoiceoverSegment], clips: [KeptRange], sourceDuration: Double,
                       fileDurations: [String: Double]) -> [Piece] {
        let map = ClipMap(ranges: clips, fullDuration: sourceDuration)
        var result: [Piece] = []
        for seg in segments {
            guard let file = seg.file, let fileDuration = fileDurations[file], seg.end > seg.start else { continue }
            var own: [Piece] = []
            for (i, clip) in map.ranges.enumerated() where clip.playsAudio {
                var s = max(seg.start, clip.start)
                let e = min(seg.end, clip.end)
                guard e > s else { continue }
                var fileStart = seg.fileOffset + (s - seg.start)
                if fileStart < 0 { s -= fileStart; fileStart = 0 }   // before the take's first sample
                let len = min(e - s, fileDuration - fileStart)
                guard len >= minPieceDuration else { continue }
                let piece = Piece(file: file,
                                  outputStart: map.outputStart(ofRange: i) + (s - clip.start),
                                  fileStart: fileStart, duration: len, volume: seg.effectiveVolume)
                // Across a split the take continues seamlessly — keep it one
                // piece so it isn't faded out and back in mid-word.
                if let last = own.last,
                   abs(last.outputEnd - piece.outputStart) <= contiguityTolerance,
                   abs(last.fileStart + last.duration - piece.fileStart) <= contiguityTolerance {
                    own[own.count - 1].duration += piece.duration
                } else {
                    own.append(piece)
                }
            }
            result += own
        }
        return result.sorted { ($0.outputStart, $0.fileStart, $0.file) < ($1.outputStart, $1.fileStart, $1.file) }
    }

    /// The recording's own level over the output, as steps: sorted,
    /// non-overlapping intervals where it plays at `level` instead of 1.
    /// Neighbouring steps may TOUCH (`end == next.start`) — the level then
    /// changes from one to the other right there, without returning to the
    /// original in between — and touching steps never share a level.
    ///
    /// Mapped through every clip, sped ones included: a sped clip has no
    /// original audio to duck, so covering it changes nothing audible — but it
    /// keeps one replaced stretch one duck instead of fading the (silent)
    /// original back in and out around every sped clip it spans.
    ///
    /// Where segments overlap, the overlap plays at the LOWER level: when two
    /// segments disagree, hearing less of the narration the user marked as bad
    /// is the safer mistake. Only the overlap, though — outside it each
    /// segment keeps its own level, so a "Lowered" section next to (or under)
    /// a replaced one still sounds lowered rather than silenced.
    static func ducks(for segments: [VoiceoverSegment], clips: [KeptRange], sourceDuration: Double) -> [Duck] {
        let map = ClipMap(ranges: clips, fullDuration: sourceDuration)
        var spans: [Duck] = []
        for seg in segments where seg.effectiveOriginalVolume < untouchedLevel && seg.end > seg.start {
            for (i, clip) in map.ranges.enumerated() {
                let s = max(seg.start, clip.start), e = min(seg.end, clip.end)
                guard e > s else { continue }
                let o0 = map.outputStart(ofRange: i)
                spans.append(Duck(start: o0 + (s - clip.start) / clip.effectiveSpeed,
                                  end: o0 + (e - clip.start) / clip.effectiveSpeed,
                                  level: seg.effectiveOriginalVolume))
            }
        }
        guard !spans.isEmpty else { return [] }
        spans.sort { ($0.start, $0.end) < ($1.start, $1.end) }

        // Step function: between consecutive span edges, the lowest level any
        // covering span asks for (1 where none does — a gap between ducks).
        let edges = Set(spans.flatMap { [$0.start, $0.end] }).sorted()
        var steps: [Duck] = []
        var active: [Duck] = []
        var next = 0
        for (a, b) in zip(edges, edges.dropFirst()) {
            active.removeAll { $0.end <= a }
            while next < spans.count, spans[next].start <= a { active.append(spans[next]); next += 1 }
            let level = active.map(\.level).min() ?? 1
            if let last = steps.last, last.level == level {
                steps[steps.count - 1].end = b
            } else {
                steps.append(Duck(start: a, end: b, level: level))
            }
        }

        var result: [Duck] = []
        for (i, var step) in steps.enumerated() {
            if step.level >= untouchedLevel {
                // A few milliseconds of the original between two ducks is an
                // audible blip, not a feature: bridge it at the gentler
                // neighbour's level, so a "Lowered" section touching a
                // replaced one isn't silenced by it. (Steps start and end with
                // a duck, so a gap always has both neighbours.)
                guard step.end - step.start < duckMergeGap, i > 0, i + 1 < steps.count else { continue }
                step.level = max(steps[i - 1].level, steps[i + 1].level)
            }
            let sliver = step.end - step.start < contiguityTolerance
            if let last = result.last, step.start - last.end <= contiguityTolerance,
               abs(last.level - step.level) < levelTolerance || sliver {
                // Same level, or a rounding sliver too short to ramp into
                // and out of: part of the step before.
                result[result.count - 1].end = step.end
            } else if !sliver {
                result.append(step)
            }
        }
        return result
    }

    /// Packs pieces onto as few audio tracks as possible: greedy first-fit in
    /// output order, so no two overlapping pieces share a track (a composition
    /// track plays one segment at a time). Pieces that merely touch — within
    /// rounding — share a track; the builder shaves the overlap.
    static func packTracks(_ pieces: [Piece]) -> [[Piece]] {
        let ordered = pieces.sorted {
            ($0.outputStart, $0.fileStart, $0.file) < ($1.outputStart, $1.fileStart, $1.file)
        }
        var tracks: [[Piece]] = []
        for piece in ordered {
            if let i = tracks.firstIndex(where: { ($0.last?.outputEnd ?? 0) <= piece.outputStart + contiguityTolerance }) {
                tracks[i].append(piece)
            } else {
                tracks.append([piece])
            }
        }
        return tracks
    }
}
