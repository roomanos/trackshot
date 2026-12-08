import XCTest
import AVFoundation
@testable import TrackShot

/// The voiceover punch-in contract: how a take spoken over the OUTPUT is
/// stored in source time, how stored segments are mapped back onto the output
/// through cuts, splits and speed changes made later, and how
/// `ClipCompositionBuilder` turns that plan into take tracks, fades and ducks.
///
/// The planner tests are pure arithmetic. The composition tests synthesize a
/// tiny movie (video + a steady 440 Hz tone standing in for the narration)
/// and a take (880 Hz, louder every second, so a window's level tells which
/// second of the take is playing). Both are uncompressed PCM: no codec has to
/// decode anything, and there's no encoder priming to shift samples around.
final class VoiceoverTests: XCTestCase {

    private let take = "voiceover/take-a.wav"

    // MARK: - segments(recordedFrom:…)

    func testTakeInsideOneClipBecomesOneSegment() {
        // The clip starts at source 1 (a cut at the head), so output 2…5 is source 3…6.
        let r = VoiceoverPlanner.segments(recordedFrom: 2, to: 5,
                                          clips: [KeptRange(start: 1, end: 10)], sourceDuration: 10,
                                          file: take, fileOffsetAtStart: 3, fileDuration: 10)
        XCTAssertEqual(r.droppedSeconds, 0)
        XCTAssertEqual(r.segments.count, 1)
        let s = r.segments[0]
        XCTAssertEqual(s.start, 3, accuracy: 1e-9)
        XCTAssertEqual(s.end, 6, accuracy: 1e-9)
        XCTAssertEqual(s.fileOffset, 3, accuracy: 1e-9)
        XCTAssertEqual(s.file, take)
        XCTAssertEqual(s.fileDuration, 10)
        XCTAssertEqual(s.originalVolume, 0, "a recorded take replaces the original by default")
        XCTAssertEqual(s.volume, 1)
        XCTAssertLessThanOrEqual(s.earliestStart, s.start)
    }

    func testTakeAcrossACutBecomesTwoSegments() {
        // [0,4] + [6,10]: output 2…6 crosses the cut at output 4 (source 4 → 6).
        let r = VoiceoverPlanner.segments(recordedFrom: 2, to: 6,
                                          clips: [KeptRange(start: 0, end: 4), KeptRange(start: 6, end: 10)],
                                          sourceDuration: 10, file: take, fileOffsetAtStart: 1, fileDuration: 20)
        XCTAssertEqual(r.segments.count, 2)
        XCTAssertEqual(r.segments[0].start, 2, accuracy: 1e-9)
        XCTAssertEqual(r.segments[0].end, 4, accuracy: 1e-9)
        XCTAssertEqual(r.segments[0].fileOffset, 1, accuracy: 1e-9)
        XCTAssertEqual(r.segments[1].start, 6, accuracy: 1e-9)
        XCTAssertEqual(r.segments[1].end, 8, accuracy: 1e-9)
        XCTAssertEqual(r.segments[1].fileOffset, 3, accuracy: 1e-9,
                       "the take kept running through the cut: 2 s later in the file")
        XCTAssertEqual(r.droppedSeconds, 0)
    }

    func testTakeAcrossASplitStaysOneSegment() {
        let r = VoiceoverPlanner.segments(recordedFrom: 3, to: 7,
                                          clips: [KeptRange(start: 0, end: 5), KeptRange(start: 5, end: 10)],
                                          sourceDuration: 10, file: take, fileOffsetAtStart: 0.5, fileDuration: 20)
        XCTAssertEqual(r.segments.count, 1, "a split edge is contiguous in source and file")
        XCTAssertEqual(r.segments[0].start, 3, accuracy: 1e-9)
        XCTAssertEqual(r.segments[0].end, 7, accuracy: 1e-9)
        XCTAssertEqual(r.segments[0].fileOffset, 0.5, accuracy: 1e-9)
    }

    func testTakeOverASpedClipDropsThatStretch() {
        // Output: [0,4] normal · [4,6] = source [4,8] at 2× · [6,8] = source [8,10].
        let clips = [KeptRange(start: 0, end: 4), KeptRange(start: 4, end: 8, speed: 2),
                     KeptRange(start: 8, end: 10)]
        let r = VoiceoverPlanner.segments(recordedFrom: 3, to: 7, clips: clips, sourceDuration: 10,
                                          file: take, fileOffsetAtStart: 0, fileDuration: 20)
        XCTAssertEqual(r.droppedSeconds, 2, accuracy: 1e-9, "the 2 output seconds over the 2× clip")
        XCTAssertEqual(r.segments.count, 2)
        XCTAssertEqual(r.segments[0].start, 3, accuracy: 1e-9)
        XCTAssertEqual(r.segments[0].end, 4, accuracy: 1e-9)
        XCTAssertEqual(r.segments[0].fileOffset, 0, accuracy: 1e-9)
        XCTAssertEqual(r.segments[1].start, 8, accuracy: 1e-9)
        XCTAssertEqual(r.segments[1].end, 9, accuracy: 1e-9)
        XCTAssertEqual(r.segments[1].fileOffset, 3, accuracy: 1e-9)
    }

    func testTakeIsClampedToItsFileDuration() {
        let clips = [KeptRange(start: 0, end: 4), KeptRange(start: 6, end: 10)]
        // The take holds 4 s from offset 0.5 → it runs out at output 4.5 (source 6.5).
        let r = VoiceoverPlanner.segments(recordedFrom: 1, to: 7, clips: clips, sourceDuration: 10,
                                          file: take, fileOffsetAtStart: 0.5, fileDuration: 4)
        XCTAssertEqual(r.segments.count, 2)
        XCTAssertEqual(r.segments[0].start, 1, accuracy: 1e-9)
        XCTAssertEqual(r.segments[0].end, 4, accuracy: 1e-9)
        XCTAssertEqual(r.segments[1].start, 6, accuracy: 1e-9)
        XCTAssertEqual(r.segments[1].end, 6.5, accuracy: 1e-9)
        XCTAssertEqual(r.segments[1].fileOffset, 3.5, accuracy: 1e-9)
        XCTAssertEqual(r.segments[1].latestEnd, 6.5, accuracy: 1e-9)

        // Ending exactly at the cut: nothing of the take is left for the second clip.
        let short = VoiceoverPlanner.segments(recordedFrom: 1, to: 7, clips: clips, sourceDuration: 10,
                                              file: take, fileOffsetAtStart: 0.5, fileDuration: 3.5)
        XCTAssertEqual(short.segments.count, 1)
        XCTAssertEqual(short.segments[0].end, 4, accuracy: 1e-9)
    }

    func testLateFirstSampleStartsTheSegmentAtTheTake() {
        // The mic's first sample arrived 0.25 s after playback started.
        let r = VoiceoverPlanner.segments(recordedFrom: 2, to: 5,
                                          clips: [KeptRange(start: 0, end: 10)], sourceDuration: 10,
                                          file: take, fileOffsetAtStart: -0.25, fileDuration: 2.75)
        XCTAssertEqual(r.segments.count, 1)
        XCTAssertEqual(r.segments[0].start, 2.25, accuracy: 1e-9)
        XCTAssertEqual(r.segments[0].end, 5, accuracy: 1e-9)
        XCTAssertEqual(r.segments[0].fileOffset, 0, accuracy: 1e-9)
        XCTAssertEqual(r.segments[0].earliestStart, r.segments[0].start, accuracy: 1e-9)
    }

    func testPlainMuteMergesOnSourceContiguityOnly() {
        // [0,5] | [5,8] is a split; [9,12] follows a 1 s cut.
        let clips = [KeptRange(start: 0, end: 5), KeptRange(start: 5, end: 8), KeptRange(start: 9, end: 12)]
        let r = VoiceoverPlanner.segments(recordedFrom: 3, to: 10, clips: clips, sourceDuration: 12,
                                          file: nil, fileOffsetAtStart: 7, fileDuration: nil)
        XCTAssertEqual(r.segments.count, 2)
        XCTAssertEqual(r.segments[0].start, 3, accuracy: 1e-9)
        XCTAssertEqual(r.segments[0].end, 8, accuracy: 1e-9)
        XCTAssertEqual(r.segments[1].start, 9, accuracy: 1e-9)
        XCTAssertEqual(r.segments[1].end, 11, accuracy: 1e-9)
        for s in r.segments {
            XCTAssertNil(s.file)
            XCTAssertFalse(s.hasAudio)
            XCTAssertEqual(s.fileOffset, 0, "a mute has no file to be offset into")
            XCTAssertNil(s.fileDuration)
        }
    }

    func testSegmentsEdgeCases() {
        let clip = [KeptRange(start: 0, end: 10)]
        XCTAssertTrue(VoiceoverPlanner.segments(recordedFrom: 5, to: 5, clips: clip, sourceDuration: 10,
                                                file: take, fileOffsetAtStart: 0, fileDuration: 9).segments.isEmpty)
        XCTAssertTrue(VoiceoverPlanner.segments(recordedFrom: 5, to: 4, clips: clip, sourceDuration: 10,
                                                file: take, fileOffsetAtStart: 0, fileDuration: 9).segments.isEmpty)
        // A take shorter than the minimum keeps nothing.
        XCTAssertTrue(VoiceoverPlanner.segments(recordedFrom: 5, to: 5.005, clips: clip, sourceDuration: 10,
                                                file: take, fileOffsetAtStart: 0, fileDuration: 9).segments.isEmpty)
        // Recording past the end of the output is clamped to it.
        let past = VoiceoverPlanner.segments(recordedFrom: 8, to: 20, clips: clip, sourceDuration: 10,
                                             file: take, fileOffsetAtStart: 0, fileDuration: nil)
        XCTAssertEqual(past.segments.count, 1)
        XCTAssertEqual(past.segments[0].end, 10, accuracy: 1e-9)
        // The requested original level is carried onto every segment.
        let mixed = VoiceoverPlanner.segments(recordedFrom: 1, to: 2, clips: clip, sourceDuration: 10,
                                              file: take, fileOffsetAtStart: 0, fileDuration: 9,
                                              originalVolume: 0.25)
        XCTAssertEqual(mixed.segments.first?.originalVolume, 0.25)
        // No clips at all → one full clip (ClipMap's fallback).
        let none = VoiceoverPlanner.segments(recordedFrom: 1, to: 2, clips: [], sourceDuration: 10,
                                             file: take, fileOffsetAtStart: 0, fileDuration: 9)
        XCTAssertEqual(none.segments.count, 1)
        XCTAssertEqual(none.segments[0].start, 1, accuracy: 1e-9)
    }

    // MARK: - pieces(for:)

    private func segment(_ start: Double, _ end: Double, file: String? = "voiceover/take-a.wav",
                         offset: Double = 0, volume: Double = 1, original: Double = 0) -> VoiceoverSegment {
        VoiceoverSegment(start: start, end: end, file: file, fileOffset: offset,
                         fileDuration: nil, volume: volume, originalVolume: original)
    }

    func testCutMadeAfterRecordingSkipsThatPartOfTheTake() {
        // Recorded over [2,8] with no cuts; later [4,6] was cut out.
        let pieces = VoiceoverPlanner.pieces(for: [segment(2, 8, offset: 1)],
                                             clips: [KeptRange(start: 0, end: 4), KeptRange(start: 6, end: 10)],
                                             sourceDuration: 10, fileDurations: [take: 20])
        XCTAssertEqual(pieces.count, 2)
        XCTAssertEqual(pieces[0].outputStart, 2, accuracy: 1e-9)
        XCTAssertEqual(pieces[0].fileStart, 1, accuracy: 1e-9)
        XCTAssertEqual(pieces[0].duration, 2, accuracy: 1e-9)
        XCTAssertEqual(pieces[1].outputStart, 4, accuracy: 1e-9, "the second clip starts at output 4")
        XCTAssertEqual(pieces[1].fileStart, 5, accuracy: 1e-9,
                       "source 6 is 4 s into the segment → 1 + 4 s into the file")
        XCTAssertEqual(pieces[1].duration, 2, accuracy: 1e-9)
    }

    func testSplitDoesNotSplitThePiece() {
        let pieces = VoiceoverPlanner.pieces(for: [segment(3, 7, offset: 0.5)],
                                             clips: [KeptRange(start: 0, end: 5), KeptRange(start: 5, end: 10)],
                                             sourceDuration: 10, fileDurations: [take: 20])
        XCTAssertEqual(pieces, [VoiceoverPlanner.Piece(file: take, outputStart: 3, fileStart: 0.5,
                                                        duration: 4, volume: 1)])
    }

    func testSpedClipCarriesNoPiece() {
        XCTAssertTrue(VoiceoverPlanner.pieces(for: [segment(2, 4)],
                                              clips: [KeptRange(start: 0, end: 10, speed: 2)],
                                              sourceDuration: 10, fileDurations: [take: 20]).isEmpty)
        // Only the normal-speed part of a segment plays.
        let mixed = VoiceoverPlanner.pieces(for: [segment(3, 6)],
                                            clips: [KeptRange(start: 0, end: 4), KeptRange(start: 4, end: 8, speed: 2)],
                                            sourceDuration: 8, fileDurations: [take: 20])
        XCTAssertEqual(mixed.count, 1)
        XCTAssertEqual(mixed[0].outputStart, 3, accuracy: 1e-9)
        XCTAssertEqual(mixed[0].duration, 1, accuracy: 1e-9)
    }

    func testMutesAndMissingTakesProduceNoPieces() {
        let segs = [segment(1, 2, file: nil), segment(3, 4, file: "voiceover/gone.m4a")]
        XCTAssertTrue(VoiceoverPlanner.pieces(for: segs, clips: [KeptRange(start: 0, end: 10)],
                                              sourceDuration: 10, fileDurations: [take: 20]).isEmpty)
    }

    func testPieceIsClampedToTheTake() {
        let clips = [KeptRange(start: 0, end: 10)]
        // Head before the first sample is skipped…
        let early = VoiceoverPlanner.pieces(for: [segment(2, 5, offset: -0.5)], clips: clips,
                                            sourceDuration: 10, fileDurations: [take: 20])
        XCTAssertEqual(early.count, 1)
        XCTAssertEqual(early[0].outputStart, 2.5, accuracy: 1e-9)
        XCTAssertEqual(early[0].fileStart, 0, accuracy: 1e-9)
        XCTAssertEqual(early[0].duration, 2.5, accuracy: 1e-9)
        // …and so is the tail past its last sample.
        let late = VoiceoverPlanner.pieces(for: [segment(2, 8)], clips: clips,
                                           sourceDuration: 10, fileDurations: [take: 3])
        XCTAssertEqual(late.count, 1)
        XCTAssertEqual(late[0].duration, 3, accuracy: 1e-9)
        // A segment entirely past the take's end plays nothing.
        XCTAssertTrue(VoiceoverPlanner.pieces(for: [segment(6, 8, offset: 4)], clips: clips,
                                              sourceDuration: 10, fileDurations: [take: 3]).isEmpty)
    }

    func testPiecesFollowEarlierCutsAndAreSorted() {
        let b = "voiceover/take-b.wav"
        let segs = [segment(7, 8, file: b, volume: 3), segment(5, 6, offset: 2)]
        let pieces = VoiceoverPlanner.pieces(for: segs,
                                             clips: [KeptRange(start: 0, end: 2), KeptRange(start: 4, end: 10)],
                                             sourceDuration: 10, fileDurations: [take: 20, b: 20])
        XCTAssertEqual(pieces.count, 2)
        XCTAssertEqual(pieces[0].file, take)
        XCTAssertEqual(pieces[0].outputStart, 3, accuracy: 1e-9, "source 5 sits 2 s after the 2 s cut")
        XCTAssertEqual(pieces[0].fileStart, 2, accuracy: 1e-9)
        XCTAssertEqual(pieces[1].file, b)
        XCTAssertEqual(pieces[1].outputStart, 5, accuracy: 1e-9)
        XCTAssertEqual(pieces[1].volume, 2, "volume is clamped to VoiceoverSegment.volumeRange")
    }

    // MARK: - ducks(for:)

    func testDuckSpansACutAsOneInterval() {
        let ducks = VoiceoverPlanner.ducks(for: [segment(2, 8)],
                                           clips: [KeptRange(start: 0, end: 4), KeptRange(start: 6, end: 10)],
                                           sourceDuration: 10)
        XCTAssertEqual(ducks, [VoiceoverPlanner.Duck(start: 2, end: 6, level: 0)])
    }

    func testMixedOverTakeDoesNotDuck() {
        XCTAssertTrue(VoiceoverPlanner.ducks(for: [segment(2, 8, original: 1)],
                                             clips: [KeptRange(start: 0, end: 10)], sourceDuration: 10).isEmpty)
        let lowered = VoiceoverPlanner.ducks(for: [segment(2, 8, original: 0.25)],
                                             clips: [KeptRange(start: 0, end: 10)], sourceDuration: 10)
        XCTAssertEqual(lowered, [VoiceoverPlanner.Duck(start: 2, end: 8, level: 0.25)])
    }

    private func duck(_ start: Double, _ end: Double, _ level: Double) -> VoiceoverPlanner.Duck {
        VoiceoverPlanner.Duck(start: start, end: end, level: level)
    }

    func testOverlappingDucksTakeTheLowerLevelOnlyWhereTheyOverlap() {
        let clips = [KeptRange(start: 0, end: 20)]
        func ducks(_ segs: [VoiceoverSegment]) -> [VoiceoverPlanner.Duck] {
            VoiceoverPlanner.ducks(for: segs, clips: clips, sourceDuration: 20)
        }
        // A lowered stretch overlapping a replaced one: the overlap is
        // replaced, the rest stays lowered.
        XCTAssertEqual(ducks([segment(1, 3, original: 0.25), segment(2.5, 5)]),
                       [duck(1, 2.5, 0.25), duck(2.5, 5, 0)])
        // A mute inside a lowered stretch cuts a hole in it, no more.
        XCTAssertEqual(ducks([segment(1, 5, original: 0.25), segment(2, 3, file: nil)]),
                       [duck(1, 2, 0.25), duck(2, 3, 0), duck(3, 5, 0.25)])
        // Same level overlapping: one duck.
        XCTAssertEqual(ducks([segment(2, 4), segment(1, 3)]), [duck(1, 4, 0)])
    }

    func testTouchingDucksKeepTheirOwnLevels() {
        let clips = [KeptRange(start: 0, end: 20)]
        func ducks(_ segs: [VoiceoverSegment]) -> [VoiceoverPlanner.Duck] {
            VoiceoverPlanner.ducks(for: segs, clips: clips, sourceDuration: 20)
        }
        // Lowered, then a replaced section right after it: the level steps
        // down at the edge instead of the lowered part being silenced too.
        XCTAssertEqual(ducks([segment(1, 2, original: 0.25), segment(2, 3)]),
                       [duck(1, 2, 0.25), duck(2, 3, 0)])
        XCTAssertEqual(ducks([segment(2, 3, original: 0.25), segment(1, 2)]),
                       [duck(1, 2, 0), duck(2, 3, 0.25)])
        // A 30 ms gap between different levels is bridged at the gentler one.
        XCTAssertEqual(ducks([segment(1, 2, original: 0.25), segment(2.03, 3)]),
                       [duck(1, 2.03, 0.25), duck(2.03, 3, 0)])
        XCTAssertEqual(ducks([segment(1, 2), segment(2.03, 3, original: 0.25)]),
                       [duck(1, 2, 0), duck(2, 3, 0.25)])
        // Rounding noise leaves no sliver too short to ramp into and out of:
        // a hair's gap between two levels is closed…
        let noisy = ducks([segment(1, 2, original: 0.25), segment(2.0000001, 3)])
        XCTAssertEqual(noisy.count, 2)
        XCTAssertEqual(noisy[0].level, 0.25)
        XCTAssertEqual(noisy[1].level, 0)
        XCTAssertEqual(noisy[0].end, noisy[1].start, "touching steps share their edge exactly")
        // …and a hair-thin step is absorbed by its neighbours.
        XCTAssertEqual(ducks([segment(1, 3, original: 0.25), segment(2, 2.0000001, file: nil)]),
                       [duck(1, 3, 0.25)])
    }

    func testDucksMergeAcrossBlips() {
        let clips = [KeptRange(start: 0, end: 20)]
        // A 30 ms gap is a blip → merged; a 100 ms gap is real → kept apart.
        XCTAssertEqual(VoiceoverPlanner.ducks(for: [segment(1, 2, original: 0.25), segment(2.03, 3, original: 0.25)],
                                              clips: clips, sourceDuration: 20).count, 1)
        let apart = VoiceoverPlanner.ducks(for: [segment(6, 7), segment(1, 2), segment(2.1, 3)],
                                           clips: clips, sourceDuration: 20)
        XCTAssertEqual(apart.map(\.start), [1, 2.1, 6], "sorted by start")
        // Plain mutes duck too, and a segment entirely inside a cut doesn't.
        XCTAssertEqual(VoiceoverPlanner.ducks(for: [segment(1, 2, file: nil)], clips: clips, sourceDuration: 20).count, 1)
        XCTAssertTrue(VoiceoverPlanner.ducks(for: [segment(4.5, 5.5)],
                                             clips: [KeptRange(start: 0, end: 4), KeptRange(start: 6, end: 10)],
                                             sourceDuration: 10).isEmpty)
    }

    func testDuckMapsThroughSpedClips() {
        let ducks = VoiceoverPlanner.ducks(for: [segment(2, 4)],
                                           clips: [KeptRange(start: 0, end: 4, speed: 2)], sourceDuration: 4)
        XCTAssertEqual(ducks.count, 1)
        XCTAssertEqual(ducks[0].start, 1, accuracy: 1e-9)
        XCTAssertEqual(ducks[0].end, 2, accuracy: 1e-9)
    }

    // MARK: - packTracks

    func testPackTracksNeverOverlapsWithinATrack() {
        func p(_ s: Double, _ e: Double) -> VoiceoverPlanner.Piece {
            VoiceoverPlanner.Piece(file: take, outputStart: s, fileStart: s, duration: e - s, volume: 1)
        }
        let a = p(0, 2), b = p(1, 3), c = p(2, 4), d = p(2.5, 3.5), e = p(3, 5)
        let tracks = VoiceoverPlanner.packTracks([e, d, c, b, a])
        XCTAssertEqual(tracks, [[a, c], [b, e], [d]], "greedy first-fit in output order; touching pieces share")
        for track in tracks {
            for (x, y) in zip(track, track.dropFirst()) {
                XCTAssertLessThanOrEqual(x.outputEnd, y.outputStart + VoiceoverPlanner.contiguityTolerance)
            }
        }
        XCTAssertTrue(VoiceoverPlanner.packTracks([]).isEmpty)
    }

    // MARK: - Composition: structure

    func testNoVoiceoversAndNoMusicLeaveNoAudioMix() async throws {
        let fx = try await Fixture.make()
        defer { fx.cleanUp() }
        let built = try await ClipCompositionBuilder.build(asset: fx.movie, keptRanges: [KeptRange(start: 0, end: 4)],
                                                           fullDuration: Fixture.duration)
        XCTAssertNil(built.audioMix, "nothing to mix → no audio mix, exactly as before voiceovers existed")
        XCTAssertTrue(built.voiceoverTrackIDs.isEmpty)
        XCTAssertTrue(built.missingVoiceoverFiles.isEmpty)
        let audio = try await built.composition.loadTracks(withMediaType: .audio)
        XCTAssertEqual(audio.count, 1, "the recording's own tone track")
    }

    /// The reference scene: keep [0,1.5] + [2.5,4]; a take replaces source
    /// [1,3] (fileOffset 0.5) across that cut, and source [3.4,3.7] is muted.
    private func referenceVoiceovers() -> [VoiceoverSegment] {
        [VoiceoverSegment(start: 1, end: 3, file: Fixture.takeName, fileOffset: 0.5, fileDuration: 4),
         VoiceoverSegment(start: 3.4, end: 3.7, file: nil)]
    }
    private let referenceClips = [KeptRange(start: 0, end: 1.5), KeptRange(start: 2.5, end: 4)]

    /// Lowered [0.5,1.5] touching a mute [1.5,2]; a mute [2.5,3] touching a
    /// lowered [3,3.5].
    private func steppedVoiceovers() -> [VoiceoverSegment] {
        [VoiceoverSegment(start: 0.5, end: 1.5, file: nil, originalVolume: 0.25),
         VoiceoverSegment(start: 1.5, end: 2.0, file: nil),
         VoiceoverSegment(start: 2.5, end: 3.0, file: nil),
         VoiceoverSegment(start: 3.0, end: 3.5, file: nil, originalVolume: 0.25)]
    }

    func testReplacingTakeBuildsATrackFadesAndDucks() async throws {
        let fx = try await Fixture.make()
        defer { fx.cleanUp() }
        let built = try await ClipCompositionBuilder.build(
            asset: fx.movie, keptRanges: referenceClips, fullDuration: Fixture.duration,
            voiceovers: referenceVoiceovers(), voiceoverFolder: fx.folder)

        XCTAssertTrue(built.missingVoiceoverFiles.isEmpty)
        XCTAssertEqual(built.voiceoverTrackIDs.count, 1, "the two pieces touch, so they share one track")
        let audio = try await built.composition.loadTracks(withMediaType: .audio)
        XCTAssertEqual(audio.count, 2, "own tone + one voiceover track")
        let voiceID = try XCTUnwrap(built.voiceoverTrackIDs.first)
        let voice = try XCTUnwrap(built.composition.track(withTrackID: voiceID))
        let ownID = try XCTUnwrap(audio.first { $0.trackID != voiceID }?.trackID)

        // Output [1,1.5] plays take [0.5,1]; after the cut, output [1.5,2] plays take [2,2.5].
        let media = voice.segments.filter { !$0.isEmpty }
        XCTAssertEqual(media.count, 2)
        XCTAssertEqual(media[0].timeMapping.target.start.seconds, 1.0, accuracy: 0.0001)
        XCTAssertEqual(media[0].timeMapping.source.start.seconds, 0.5, accuracy: 0.0001)
        XCTAssertEqual(media[0].timeMapping.target.duration.seconds, 0.5, accuracy: 0.0001)
        XCTAssertEqual(media[1].timeMapping.target.start.seconds, 1.5, accuracy: 0.0001)
        XCTAssertEqual(media[1].timeMapping.source.start.seconds, 2.0, accuracy: 0.0001)
        XCTAssertEqual(media[1].timeMapping.target.duration.seconds, 0.5, accuracy: 0.0001)

        let mix = try XCTUnwrap(built.audioMix)
        XCTAssertEqual(mix.inputParameters.count, 2, "ducks on the own track + fades on the voice track")
        let voiceParams = try XCTUnwrap(mix.inputParameters.first { $0.trackID == voiceID })
        let ownParams = try XCTUnwrap(mix.inputParameters.first { $0.trackID == ownID })

        // 10 ms fades at both ends of each piece.
        assertRamp(voiceParams, at: 1.001, from: 0, to: 1, start: 1.0, duration: 0.01)
        assertRamp(voiceParams, at: 1.495, from: 1, to: 0, start: 1.49, duration: 0.01)
        assertRamp(voiceParams, at: 1.501, from: 0, to: 1, start: 1.5, duration: 0.01)
        assertRamp(voiceParams, at: 1.995, from: 1, to: 0, start: 1.99, duration: 0.01)
        // The original ducks to silence over output [1,2] (one duck across the
        // cut) and under the mute at output [2.4,2.7], with 20 ms ramps.
        assertRamp(ownParams, at: 1.005, from: 1, to: 0, start: 1.0, duration: 0.02)
        assertRamp(ownParams, at: 1.99, from: 0, to: 1, start: 1.98, duration: 0.02)
        assertRamp(ownParams, at: 2.405, from: 1, to: 0, start: 2.4, duration: 0.02)
        assertRamp(ownParams, at: 2.69, from: 0, to: 1, start: 2.68, duration: 0.02)
        // At the cut the original simply stays silent — one duck, not a ramp
        // back up and down again. (Asked between ramps, AVFoundation reports
        // the NEXT ramp; either way nothing may ramp at the cut itself.)
        var s: Float = -1, e: Float = -1
        var r = CMTimeRange.zero
        if ownParams.getVolumeRamp(for: CMTime(seconds: 1.5, preferredTimescale: 48_000),
                                   startVolume: &s, endVolume: &e, timeRange: &r) {
            let heldSilence = s == 0 && e == 0
            XCTAssertTrue(heldSilence || r.start.seconds >= 1.98 - 0.0001,
                          "unexpected ramp \(s)→\(e) at \(r.start.seconds) around the cut")
        }
    }

    func testLoweredOriginalRampsToItsLevel() async throws {
        let fx = try await Fixture.make()
        defer { fx.cleanUp() }
        let seg = VoiceoverSegment(start: 1, end: 2, file: Fixture.takeName, fileDuration: 4, originalVolume: 0.25)
        let built = try await ClipCompositionBuilder.build(
            asset: fx.movie, keptRanges: [KeptRange(start: 0, end: 4)], fullDuration: Fixture.duration,
            voiceovers: [seg], voiceoverFolder: fx.folder)
        let voiceID = try XCTUnwrap(built.voiceoverTrackIDs.first)
        let own = try XCTUnwrap(built.audioMix?.inputParameters.first { $0.trackID != voiceID })
        assertRamp(own, at: 1.01, from: 1, to: 0.25, start: 1, duration: 0.02)
        assertRamp(own, at: 1.99, from: 0.25, to: 1, start: 1.98, duration: 0.02)

        // Fully mixed over (original untouched): the take plays, nothing ducks.
        var full = seg
        full.originalVolume = 1
        let mixed = try await ClipCompositionBuilder.build(
            asset: fx.movie, keptRanges: [KeptRange(start: 0, end: 4)], fullDuration: Fixture.duration,
            voiceovers: [full], voiceoverFolder: fx.folder)
        XCTAssertEqual(mixed.voiceoverTrackIDs.count, 1)
        XCTAssertEqual(mixed.audioMix?.inputParameters.map(\.trackID), mixed.voiceoverTrackIDs,
                       "only the take's fades — the own track has no parameters")
    }

    func testPiecesLandAtTheirOutputTimeAfterAGap() async throws {
        // insertTimeRange past a track's end must pad the gap with an empty edit
        // (not slide the piece to 0) — the builder relies on it instead of
        // calling insertEmptyTimeRange itself.
        let fx = try await Fixture.make()
        defer { fx.cleanUp() }
        let segs = [VoiceoverSegment(start: 0.75, end: 1.25, file: Fixture.takeName, fileOffset: 2, fileDuration: 4),
                    VoiceoverSegment(start: 2.0, end: 2.5, file: Fixture.takeName, fileOffset: 1, fileDuration: 4)]
        let built = try await ClipCompositionBuilder.build(
            asset: fx.movie, keptRanges: [KeptRange(start: 0, end: 4)], fullDuration: Fixture.duration,
            voiceovers: segs, voiceoverFolder: fx.folder)
        let voice = try XCTUnwrap(built.voiceoverTrackIDs.first.flatMap { built.composition.track(withTrackID: $0) })
        XCTAssertEqual(built.voiceoverTrackIDs.count, 1)
        let segments: [AVCompositionTrackSegment] = voice.segments
        let media = segments.filter { !$0.isEmpty }
        XCTAssertEqual(media.count, 2)
        let tick = 1.0 / 48_000
        XCTAssertEqual(media[0].timeMapping.target.start.seconds, 0.75, accuracy: tick)
        XCTAssertEqual(media[0].timeMapping.source.start.seconds, 2.0, accuracy: tick)
        XCTAssertEqual(media[1].timeMapping.target.start.seconds, 2.0, accuracy: tick)
        XCTAssertEqual(media[1].timeMapping.source.start.seconds, 1.0, accuracy: tick)
        XCTAssertEqual(media[1].timeMapping.target.end.seconds, 2.5, accuracy: tick)
        // The gaps are explicit empty edits, and the edits tile the track.
        XCTAssertTrue(segments.first?.isEmpty ?? false, "silence before the first piece")
        for (x, y) in zip(segments, segments.dropFirst()) {
            XCTAssertEqual(x.timeMapping.target.end.seconds, y.timeMapping.target.start.seconds, accuracy: tick)
        }
    }

    func testOverlappingTakesGetTheirOwnTracks() async throws {
        let fx = try await Fixture.make()
        defer { fx.cleanUp() }
        let segs = [VoiceoverSegment(start: 0.5, end: 2.5, file: Fixture.takeName, fileDuration: 4, originalVolume: 1),
                    VoiceoverSegment(start: 1.0, end: 1.5, file: Fixture.takeName, fileOffset: 3, fileDuration: 4)]
        let built = try await ClipCompositionBuilder.build(
            asset: fx.movie, keptRanges: [KeptRange(start: 0, end: 4)], fullDuration: Fixture.duration,
            voiceovers: segs, voiceoverFolder: fx.folder)
        XCTAssertEqual(built.voiceoverTrackIDs.count, 2, "overlapping pieces can't share a track")
        let audio = try await built.composition.loadTracks(withMediaType: .audio)
        XCTAssertEqual(audio.count, 3)
        XCTAssertEqual(built.audioMix?.inputParameters.count, 3, "two voice tracks + the own track's duck")
    }

    func testMissingTakeIsReportedAndStillSilencesTheOriginal() async throws {
        let fx = try await Fixture.make()
        defer { fx.cleanUp() }
        let gone = "voiceover/take-gone.m4a"
        let built = try await ClipCompositionBuilder.build(
            asset: fx.movie, keptRanges: [KeptRange(start: 0, end: 4)], fullDuration: Fixture.duration,
            voiceovers: [VoiceoverSegment(start: 1, end: 2, file: gone, fileDuration: 1)],
            voiceoverFolder: fx.folder)
        XCTAssertEqual(built.missingVoiceoverFiles, [gone])
        XCTAssertTrue(built.voiceoverTrackIDs.isEmpty)
        let audio = try await built.composition.loadTracks(withMediaType: .audio)
        XCTAssertEqual(audio.count, 1)
        XCTAssertEqual(built.audioMix?.inputParameters.count, 1, "the duck on the own track stays")

        // No folder at all: every take is unresolvable.
        let noFolder = try await ClipCompositionBuilder.build(
            asset: fx.movie, keptRanges: [KeptRange(start: 0, end: 4)], fullDuration: Fixture.duration,
            voiceovers: referenceVoiceovers())
        XCTAssertEqual(noFolder.missingVoiceoverFiles, [Fixture.takeName])
        XCTAssertTrue(noFolder.voiceoverTrackIDs.isEmpty)
    }

    func testPiecesAreTruncatedAtTheCompositionEnd() async throws {
        let fx = try await Fixture.make()
        defer { fx.cleanUp() }
        // The kept range claims 4.5 s, but the movie (and so the composition) is 4 s.
        let built = try await ClipCompositionBuilder.build(
            asset: fx.movie, keptRanges: [KeptRange(start: 0, end: 4.5)], fullDuration: 4.5,
            voiceovers: [VoiceoverSegment(start: 3.5, end: 4.5, file: Fixture.takeName, fileDuration: 4)],
            voiceoverFolder: fx.folder)
        let voice = try XCTUnwrap(built.voiceoverTrackIDs.first.flatMap { built.composition.track(withTrackID: $0) })
        let media = voice.segments.filter { !$0.isEmpty }
        XCTAssertEqual(media.count, 1)
        XCTAssertEqual(media[0].timeMapping.target.end.seconds, 4.0, accuracy: 0.0001)
        XCTAssertLessThanOrEqual(media[0].timeMapping.target.end.seconds,
                                 built.composition.duration.seconds + 1.0 / 48_000)
    }

    func testRemovingAnEmptyTrackKeepsTheRestOfTheMix() async throws {
        let fx = try await Fixture.make()
        defer { fx.cleanUp() }
        // Every clip sped → the own tone track ends up empty and is removed,
        // taking its duck with it; the music track and its volume survive.
        let built = try await ClipCompositionBuilder.build(
            asset: fx.movie, keptRanges: [KeptRange(start: 0, end: 4, speed: 2)], fullDuration: Fixture.duration,
            musicAsset: AVURLAsset(url: fx.takeURL), musicVolume: 0.3,
            voiceovers: [VoiceoverSegment(start: 1, end: 2, file: nil)], voiceoverFolder: fx.folder)
        let audio = try await built.composition.loadTracks(withMediaType: .audio)
        XCTAssertEqual(audio.count, 1, "only the music track survives")
        let mix = try XCTUnwrap(built.audioMix, "the music volume must not be dropped with the empty track")
        XCTAssertEqual(mix.inputParameters.map(\.trackID), audio.map(\.trackID))
        var v: Float = -1, e: Float = -1
        var r = CMTimeRange.zero
        XCTAssertTrue(mix.inputParameters[0].getVolumeRamp(for: CMTime(seconds: 0.5, preferredTimescale: 600),
                                                           startVolume: &v, endVolume: &e, timeRange: &r))
        XCTAssertEqual(v, 0.3, accuracy: 0.001)
    }

    func testDuckStepsRampFromLevelToLevel() async throws {
        let fx = try await Fixture.make()
        defer { fx.cleanUp() }
        let built = try await ClipCompositionBuilder.build(
            asset: fx.movie, keptRanges: [KeptRange(start: 0, end: 4)], fullDuration: Fixture.duration,
            voiceovers: steppedVoiceovers(), voiceoverFolder: fx.folder)
        let own = try XCTUnwrap(built.audioMix?.inputParameters.first)
        XCTAssertEqual(built.audioMix?.inputParameters.count, 1)
        // Lowered [0.5,1.5] → replaced [1.5,2]: each level change ramps once,
        // inside the quieter side.
        assertRamp(own, at: 0.51, from: 1, to: 0.25, start: 0.5, duration: 0.02)
        assertRamp(own, at: 1.51, from: 0.25, to: 0, start: 1.5, duration: 0.02)
        assertRamp(own, at: 1.99, from: 0, to: 1, start: 1.98, duration: 0.02)
        // Replaced [2.5,3] → lowered [3,3.5].
        assertRamp(own, at: 2.51, from: 1, to: 0, start: 2.5, duration: 0.02)
        assertRamp(own, at: 2.99, from: 0, to: 0.25, start: 2.98, duration: 0.02)
        assertRamp(own, at: 3.49, from: 0.25, to: 1, start: 3.48, duration: 0.02)
    }

    // MARK: - Composition: clip placement

    /// 66 clips of 49.9 ms with 10.1 ms cuts between them, every 8th at 2×:
    /// lengths that aren't whole 600ths, as Remove Silence leaves them.
    private func manyClips() -> [KeptRange] {
        var clips: [KeptRange] = []
        var t = 0.0
        while t + 0.0499 <= Fixture.duration {
            clips.append(KeptRange(start: t, end: t + 0.0499, speed: clips.count % 8 == 7 ? 2 : nil))
            t += 0.06
        }
        return clips
    }

    /// The video segments of the screen track — one per clip, where it PLAYS.
    private func playedClips(_ built: ClipCompositionBuilder.Built) throws -> [CMTimeRange] {
        let screen = try XCTUnwrap(built.composition.track(withTrackID: built.screenTrackID))
        return screen.segments.filter { !$0.isEmpty }.map(\.timeMapping.target)
    }

    func testClipBoundariesDoNotDriftOverManyClips() async throws {
        let fx = try await Fixture.make()
        defer { fx.cleanUp() }
        let built = try await ClipCompositionBuilder.build(
            asset: fx.movie, keptRanges: manyClips(), fullDuration: Fixture.duration,
            cameraAsset: AVURLAsset(url: fx.movie.url))
        let map = built.clipMap
        XCTAssertEqual(map.ranges.count, 66)
        let halfTick = 0.5 / 600 + 1e-9
        let screen = try XCTUnwrap(built.composition.track(withTrackID: built.screenTrackID))
        let video = screen.segments.filter { !$0.isEmpty }
        XCTAssertEqual(video.count, map.ranges.count)
        // Every clip plays where ClipMap — and so the compositor, the ticks and
        // the voiceover — expects it, however many clips came before.
        for (i, seg) in video.enumerated() {
            XCTAssertEqual(seg.timeMapping.target.start.seconds, map.outputStart(ofRange: i), accuracy: halfTick,
                           "clip \(i) starts off its ClipMap time")
            XCTAssertEqual(seg.timeMapping.source.start.seconds, map.ranges[i].start, accuracy: halfTick)
        }
        XCTAssertEqual(built.composition.duration.seconds, map.outputDuration, accuracy: halfTick)

        // The recording's own audio: one segment per normal-speed clip, at the same times.
        let audioTracks = try await built.composition.loadTracks(withMediaType: .audio)
        let ownID = try XCTUnwrap(audioTracks.first?.trackID)
        let own = try XCTUnwrap(built.composition.track(withTrackID: ownID))
        let audible = map.ranges.indices.filter { map.ranges[$0].playsAudio }
        let audio = own.segments.filter { !$0.isEmpty }
        XCTAssertEqual(audio.count, audible.count)
        for (seg, i) in zip(audio, audible) {
            XCTAssertEqual(seg.timeMapping.target, video[i].timeMapping.target, "audio of clip \(i)")
        }

        // The webcam covers every clip, so it mirrors the screen exactly — no
        // sliver of empty edit (which would hide the PiP) at any clip edge.
        let camera = try XCTUnwrap(built.cameraTrackID.flatMap { built.composition.track(withTrackID: $0) })
        XCTAssertFalse(camera.segments.contains { $0.isEmpty })
        XCTAssertEqual(camera.segments.map(\.timeMapping.target), screen.segments.map(\.timeMapping.target))
    }

    func testTakeOnTheLastOfManyClipsStaysInSync() async throws {
        let fx = try await Fixture.make()
        defer { fx.cleanUp() }
        let clips = manyClips()
        let last = try XCTUnwrap(clips.last)
        XCTAssertTrue(last.playsAudio)
        let built = try await ClipCompositionBuilder.build(
            asset: fx.movie, keptRanges: clips, fullDuration: Fixture.duration,
            voiceovers: [VoiceoverSegment(start: last.start, end: last.end, file: Fixture.takeName,
                                          fileOffset: 1, fileDuration: 4, originalVolume: 1)],
            voiceoverFolder: fx.folder)
        XCTAssertEqual(built.voiceoverTrackIDs.count, 1, "the take must not be truncated away at the end")
        let voice = try XCTUnwrap(built.voiceoverTrackIDs.first.flatMap { built.composition.track(withTrackID: $0) })
        let piece = try XCTUnwrap(voice.segments.first { !$0.isEmpty }?.timeMapping.target)
        let clip = try XCTUnwrap(playedClips(built).last)
        XCTAssertEqual(piece.start.seconds, clip.start.seconds, accuracy: 0.001)
        XCTAssertEqual(piece.end.seconds, clip.end.seconds, accuracy: 0.001)
    }

    // MARK: - Composition: what you hear

    /// Mixes the reference scene the way ExportRenderer reads it
    /// (AVAssetReaderAudioMixOutput + the built audio mix) and checks the
    /// level window by window.
    func testMixedAudioReplacesTheNarration() async throws {
        let fx = try await Fixture.make()
        defer { fx.cleanUp() }
        let built = try await ClipCompositionBuilder.build(
            asset: fx.movie, keptRanges: referenceClips, fullDuration: Fixture.duration,
            voiceovers: referenceVoiceovers(), voiceoverFolder: fx.folder)
        let samples = try await renderMix(built)

        let original = Double(Fixture.toneAmplitude) / 2.squareRoot()
        func take(_ second: Int) -> Double { Double(Fixture.takeLevels[second]) / 2.squareRoot() }
        let tolerance = 0.012

        XCTAssertEqual(rms(samples, 0.10, 0.90), original, accuracy: tolerance, "untouched narration before")
        XCTAssertEqual(rms(samples, 1.05, 1.45), take(0), accuracy: tolerance, "take second 0 (from offset 0.5)")
        XCTAssertEqual(rms(samples, 1.55, 1.95), take(2), accuracy: tolerance,
                       "after the cut the take resumes 1 s later in the file: second 2")
        XCTAssertEqual(rms(samples, 2.05, 2.35), original, accuracy: tolerance, "narration back after the take")
        XCTAssertLessThan(rms(samples, 2.45, 2.65), 0.003, "the muted stretch is silent")
        XCTAssertEqual(rms(samples, 2.75, 2.95), original, accuracy: tolerance, "narration back after the mute")
    }

    func testLoweredSectionNextToAReplacedOneKeepsItsLevel() async throws {
        let fx = try await Fixture.make()
        defer { fx.cleanUp() }
        let built = try await ClipCompositionBuilder.build(
            asset: fx.movie, keptRanges: [KeptRange(start: 0, end: 4)], fullDuration: Fixture.duration,
            voiceovers: steppedVoiceovers(), voiceoverFolder: fx.folder)
        let samples = try await renderMix(built)
        let original = Double(Fixture.toneAmplitude) / 2.squareRoot()

        XCTAssertEqual(rms(samples, 0.55, 1.45), 0.25 * original, accuracy: 0.004, "lowered, before the mute")
        XCTAssertLessThan(rms(samples, 1.53, 1.97), 0.003, "replaced")
        XCTAssertEqual(rms(samples, 2.05, 2.45), original, accuracy: 0.012, "untouched in between")
        XCTAssertLessThan(rms(samples, 2.53, 2.97), 0.003, "replaced")
        XCTAssertEqual(rms(samples, 3.02, 3.47), 0.25 * original, accuracy: 0.004, "lowered, after the mute")
        XCTAssertEqual(rms(samples, 3.55, 3.95), original, accuracy: 0.012, "untouched after")
    }

    /// A mute over clips 33…37 of the many-clip edit must silence exactly what
    /// those clips play — not a stretch drifted later by the clips before them.
    func testMuteLandsWhereItsClipsPlay() async throws {
        let fx = try await Fixture.make()
        defer { fx.cleanUp() }
        let clips = manyClips()
        // Normal speed throughout, neighbours included (a sped one is silent).
        XCTAssertTrue(clips[32...38].allSatisfy(\.playsAudio))
        let built = try await ClipCompositionBuilder.build(
            asset: fx.movie, keptRanges: clips, fullDuration: Fixture.duration,
            voiceovers: [VoiceoverSegment(start: clips[33].start, end: clips[37].end, file: nil)],
            voiceoverFolder: fx.folder)
        let played = try playedClips(built)
        let a = played[33].start.seconds, b = played[37].end.seconds
        let samples = try await renderMix(built)
        let original = Double(Fixture.toneAmplitude) / 2.squareRoot()

        XCTAssertEqual(rms(samples, a - 0.045, a - 0.002), original, accuracy: 0.012, "kept narration before")
        XCTAssertLessThan(rms(samples, a + 0.022, b - 0.022), 0.003, "the muted clips are silent")
        XCTAssertEqual(rms(samples, b + 0.002, b + 0.045), original, accuracy: 0.012, "kept narration after")
    }

    // MARK: - Helpers

    private func assertRamp(_ params: AVAudioMixInputParameters, at t: Double, from: Float, to: Float,
                            start: Double, duration: Double, file: StaticString = #filePath, line: UInt = #line) {
        var s: Float = -1, e: Float = -1
        var range = CMTimeRange.zero
        let found = params.getVolumeRamp(for: CMTime(seconds: t, preferredTimescale: 48_000),
                                         startVolume: &s, endVolume: &e, timeRange: &range)
        XCTAssertTrue(found, "no volume ramp at \(t)", file: file, line: line)
        guard found else { return }
        XCTAssertEqual(s, from, accuracy: 0.001, "ramp start volume at \(t)", file: file, line: line)
        XCTAssertEqual(e, to, accuracy: 0.001, "ramp end volume at \(t)", file: file, line: line)
        XCTAssertEqual(range.start.seconds, start, accuracy: 0.0001, "ramp start at \(t)", file: file, line: line)
        XCTAssertEqual(range.duration.seconds, duration, accuracy: 0.0001, "ramp length at \(t)", file: file, line: line)
    }

    private func rms(_ samples: [Float], _ t0: Double, _ t1: Double) -> Double {
        let a = max(0, Int(t0 * Fixture.sampleRate)), b = min(samples.count, Int(t1 * Fixture.sampleRate))
        guard b > a else { return 0 }
        var sum = 0.0
        for i in a..<b { sum += Double(samples[i]) * Double(samples[i]) }
        return (sum / Double(b - a)).squareRoot()
    }

    /// Reads the composition's audio through the mix into mono 48 kHz floats,
    /// indexed by presentation time. Decoding audio in `swift test` has blocked
    /// headless before ("AVFoundation waits for the audio service"), so the
    /// read runs on its own thread under a deadline and SKIPS rather than
    /// hanging the suite if the audio stack never answers.
    private func renderMix(_ built: ClipCompositionBuilder.Built) async throws -> [Float] {
        let tracks = try await built.composition.loadTracks(withMediaType: .audio)
        let reader = try AVAssetReader(asset: built.composition)
        let output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
            AVNumberOfChannelsKey: 1,
            AVSampleRateKey: Fixture.sampleRate,
        ])
        output.audioMix = built.audioMix
        reader.add(output)
        let read = MixRead(reader: reader, output: output,
                           count: Int((built.composition.duration.seconds + 1) * Fixture.sampleRate))
        let finished = await read.run(deadline: 30)
        guard finished else {
            reader.cancelReading()
            throw XCTSkip("Audio mixing didn't answer within 30 s — AVFoundation's audio stack is unavailable "
                          + "in this headless test run. The structural composition tests still cover the plan.")
        }
        XCTAssertEqual(reader.status, .completed, "audio mix read failed: \(String(describing: reader.error))")
        return read.samples
    }
}

/// One blocking AVAssetReader pass on a GCD thread, awaited with a deadline
/// (never blocking a Swift-concurrency thread while AVFoundation works).
private final class MixRead: @unchecked Sendable {
    private let reader: AVAssetReader
    private let output: AVAssetReaderAudioMixOutput
    private let lock = NSLock()
    private var resumed = false
    /// Mono samples indexed by presentation time; valid once `run` returned true.
    private(set) var samples: [Float]

    init(reader: AVAssetReader, output: AVAssetReaderAudioMixOutput, count: Int) {
        self.reader = reader
        self.output = output
        self.samples = [Float](repeating: 0, count: count)
    }

    /// true = the read ended (successfully or not) before `deadline` seconds.
    func run(deadline: Double) async -> Bool {
        await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let finish: @Sendable (Bool) -> Void = { [self] value in
                lock.lock()
                let first = !resumed
                resumed = true
                lock.unlock()
                if first { continuation.resume(returning: value) }
            }
            DispatchQueue.global(qos: .utility).async { [self] in
                read()
                finish(true)
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + deadline) { finish(false) }
        }
    }

    private func read() {
        guard reader.startReading() else { return }
        var out = [Float](repeating: 0, count: samples.count)
        let count = out.count
        while let sb = output.copyNextSampleBuffer() {
            var frame = Int((CMSampleBufferGetPresentationTimeStamp(sb).seconds * Fixture.sampleRate).rounded())
            try? sb.withAudioBufferList { list, _ in
                for buffer in list {
                    guard let raw = buffer.mData else { continue }
                    let n = Int(buffer.mDataByteSize) / MemoryLayout<Float>.size
                    let p = raw.assumingMemoryBound(to: Float.self)
                    for i in 0..<n where frame + i >= 0 && frame + i < count { out[frame + i] = p[i] }
                    frame += n
                }
            }
        }
        lock.lock()
        samples = out
        lock.unlock()
    }
}

/// A 4 s movie (160×120 video + a 440 Hz tone at `toneAmplitude`) and a 4 s
/// take (880 Hz at `takeLevels[second]`) in a fresh temporary folder laid out
/// like a recording folder.
private struct Fixture {
    static let duration = 4.0
    static let sampleRate = 48_000.0
    static let toneAmplitude: Float = 0.1
    static let takeLevels: [Float] = [0.2, 0.3, 0.4, 0.5]
    static let takeName = "voiceover/take-a.wav"

    let folder: URL
    let movie: AVURLAsset
    var takeURL: URL { folder.appendingPathComponent(Self.takeName) }

    static func make() async throws -> Fixture {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("voiceover-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("voiceover"),
                                                withIntermediateDirectories: true)
        let movieURL = folder.appendingPathComponent("capture.mov")
        try await writeMovie(to: movieURL)
        let takeSamples = (0..<Int(duration * sampleRate)).map { i -> Float in
            let t = Double(i) / sampleRate
            return takeLevels[min(takeLevels.count - 1, Int(t))] * Float(sin(2 * .pi * 880 * t))
        }
        try wavData(takeSamples).write(to: folder.appendingPathComponent(takeName))
        return Fixture(folder: folder, movie: AVURLAsset(url: movieURL))
    }

    func cleanUp() { try? FileManager.default.removeItem(at: folder) }

    /// H.264 video at 10 fps + uncompressed float tone, interleaved in time
    /// order so neither writer input stalls waiting for the other.
    private static func writeMovie(to url: URL) async throws {
        let w = 160, h = 120, fps = 10
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: w, AVVideoHeightKey: h,
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: w, kCVPixelBufferHeightKey as String: h,
        ])
        let format = try floatMonoFormat()
        let audio = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: format)
        writer.add(video)
        writer.add(audio)
        guard writer.startWriting() else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        writer.startSession(atSourceTime: .zero)

        let framesPerChunk = Int(sampleRate) / fps
        for i in 0..<Int(duration) * fps {
            while !video.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 2_000_000) }
            var pb: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &pb)
            guard let pb else { throw CocoaError(.fileWriteUnknown) }
            CVPixelBufferLockBaseAddress(pb, [])
            if let base = CVPixelBufferGetBaseAddress(pb) {
                memset(base, Int32((i * 6) % 255), CVPixelBufferGetDataSize(pb))
            }
            CVPixelBufferUnlockBaseAddress(pb, [])
            guard adaptor.append(pb, withPresentationTime: CMTime(value: CMTimeValue(i), timescale: CMTimeScale(fps)))
            else { throw writer.error ?? CocoaError(.fileWriteUnknown) }

            let first = i * framesPerChunk
            let chunk = (first..<first + framesPerChunk).map { n -> Float in
                toneAmplitude * Float(sin(2 * .pi * 440 * Double(n) / sampleRate))
            }
            while !audio.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 2_000_000) }
            guard audio.append(try sampleBuffer(chunk, firstFrame: first, format: format))
            else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        }
        video.markAsFinished()
        audio.markAsFinished()
        writer.endSession(atSourceTime: CMTime(seconds: duration, preferredTimescale: 600))
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
    }

    private static func floatMonoFormat() throws -> CMAudioFormatDescription {
        var asbd = AudioStreamBasicDescription(
            mSampleRate: sampleRate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
            mChannelsPerFrame: 1, mBitsPerChannel: 32, mReserved: 0)
        var format: CMAudioFormatDescription?
        let status = CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: &asbd,
                                                    layoutSize: 0, layout: nil, magicCookieSize: 0,
                                                    magicCookie: nil, extensions: nil,
                                                    formatDescriptionOut: &format)
        guard status == noErr, let format else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
        return format
    }

    private static func sampleBuffer(_ samples: [Float], firstFrame: Int,
                                     format: CMAudioFormatDescription) throws -> CMSampleBuffer {
        let bytes = samples.count * MemoryLayout<Float>.size
        var block: CMBlockBuffer?
        var status = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: bytes,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
            dataLength: bytes, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
        guard status == noErr, let block else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
        status = samples.withUnsafeBytes {
            CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block,
                                          offsetIntoDestination: 0, dataLength: bytes)
        }
        guard status == noErr else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
        var buffer: CMSampleBuffer?
        status = CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
            sampleCount: samples.count,
            presentationTimeStamp: CMTime(value: CMTimeValue(firstFrame), timescale: CMTimeScale(sampleRate)),
            packetDescriptions: nil, sampleBufferOut: &buffer)
        guard status == noErr, let buffer else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
        return buffer
    }

    /// Minimal RIFF/WAVE container, 48 kHz mono 16-bit (as ClickSoundLibrary writes).
    private static func wavData(_ samples: [Float]) -> Data {
        var data = Data(capacity: 44 + samples.count * 2)
        func put(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
        func put(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
        let byteCount = UInt32(samples.count * 2)
        let rate = UInt32(sampleRate)
        data.append(contentsOf: Array("RIFF".utf8)); put(36 + byteCount)
        data.append(contentsOf: Array("WAVE".utf8))
        data.append(contentsOf: Array("fmt ".utf8)); put(UInt32(16))
        put(UInt16(1)); put(UInt16(1)); put(rate); put(rate * 2); put(UInt16(2)); put(UInt16(16))
        data.append(contentsOf: Array("data".utf8)); put(byteCount)
        for s in samples {
            let v = Int16(max(-1, min(1, s)) * Float(Int16.max))
            withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) }
        }
        return data
    }
}
