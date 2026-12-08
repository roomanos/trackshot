import XCTest
@testable import TrackShot

/// A new take or muted section always wins over what was already there —
/// a punch-in. These pin how existing segments are trimmed and split around
/// it, and that a trimmed take's audio stays where it was in time.
final class VoiceoverCarveTests: XCTestCase {

    private func take(_ start: Double, _ end: Double, offset: Double = 0) -> VoiceoverSegment {
        VoiceoverSegment(start: start, end: end, file: "voiceover/a.m4a", fileOffset: offset, fileDuration: 60)
    }

    private func mute(_ start: Double, _ end: Double) -> VoiceoverSegment {
        VoiceoverSegment(start: start, end: end, file: nil)
    }

    func testNoOverlapLeavesSegmentsUntouched() {
        let existing = [take(0, 2), mute(5, 6)]
        let out = VoiceoverPlanner.carve(existing, around: [take(3, 4)])
        XCTAssertEqual(out, existing)
    }

    func testFullyCoveredSegmentDisappears() {
        let out = VoiceoverPlanner.carve([take(2, 3)], around: [take(1, 4)])
        XCTAssertTrue(out.isEmpty)
    }

    func testOverlappedTailIsTrimmed() {
        let old = take(0, 5, offset: 1)
        let out = VoiceoverPlanner.carve([old], around: [take(3, 8)])
        XCTAssertEqual(out.count, 1)
        XCTAssertEqual(out[0].id, old.id)
        XCTAssertEqual(out[0].start, 0)
        XCTAssertEqual(out[0].end, 3)
        XCTAssertEqual(out[0].fileOffset, 1, "a tail trim must not move the audio")
    }

    /// Trimming a take's head keeps every remaining sample at the same moment:
    /// the file offset advances by exactly what was trimmed.
    func testOverlappedHeadIsTrimmedAndAudioStaysInPlace() {
        let old = take(2, 10, offset: 0.5)
        let out = VoiceoverPlanner.carve([old], around: [mute(0, 4)])
        XCTAssertEqual(out.count, 1)
        XCTAssertEqual(out[0].start, 4)
        XCTAssertEqual(out[0].end, 10)
        XCTAssertEqual(out[0].fileOffset, 0.5 + 2, accuracy: 1e-9)
        // Same file time at source t=6 before and after the trim.
        let before = old.fileOffset + (6 - old.start)
        let after = out[0].fileOffset + (6 - out[0].start)
        XCTAssertEqual(before, after, accuracy: 1e-9)
    }

    func testSegmentStraddlingANewTakeIsSplitInTwo() {
        let old = mute(0, 10)
        let out = VoiceoverPlanner.carve([old], around: [take(4, 6)])
        XCTAssertEqual(out.count, 2)
        XCTAssertEqual(out[0].id, old.id, "the left half keeps the identity")
        XCTAssertNotEqual(out[1].id, old.id, "the right half is a new segment")
        XCTAssertEqual(out[0].start, 0); XCTAssertEqual(out[0].end, 4)
        XCTAssertEqual(out[1].start, 6); XCTAssertEqual(out[1].end, 10)
    }

    func testSplitTakeKeepsBothHalvesAligned() {
        let old = take(10, 20, offset: 3)
        let out = VoiceoverPlanner.carve([old], around: [take(12, 15)])
        XCTAssertEqual(out.count, 2)
        for t in [11.0, 17.0] {
            let piece = out.first { t >= $0.start && t <= $0.end }!
            XCTAssertEqual(piece.fileOffset + (t - piece.start), old.fileOffset + (t - old.start), accuracy: 1e-9)
        }
    }

    func testSeveralHolesInOneSegment() {
        let out = VoiceoverPlanner.carve([mute(0, 10)], around: [take(1, 2), take(5, 6)])
        XCTAssertEqual(out.map { [$0.start, $0.end] }, [[0, 1], [2, 5], [6, 10]])
        XCTAssertEqual(Set(out.map(\.id)).count, 3)
    }

    func testSliversAreDropped() {
        let out = VoiceoverPlanner.carve([take(0, 5)], around: [take(0.02, 4.98)])
        XCTAssertTrue(out.isEmpty, "50 ms or less on either side is noise, not a segment")
    }

    func testNothingAddedChangesNothing() {
        let existing = [take(0, 2)]
        XCTAssertEqual(VoiceoverPlanner.carve(existing, around: []), existing)
    }
}

/// Remove Silence listens to the edit as it sounds: a new take's words must
/// not be cut where the OLD narration paused, and a muted stretch is silence.
final class VoiceoverHearingTests: XCTestCase {
    private let hps = 50.0

    /// `level` dBFS for `seconds`, as a flat envelope.
    private func flat(_ seconds: Double, _ level: Float) -> AudioEnvelope {
        let n = Int(seconds * hps)
        return AudioEnvelope(hopsPerSecond: hps, duration: seconds,
                             peakDB: .init(repeating: level + 6, count: n),
                             rmsDB: .init(repeating: level, count: n))
    }

    private func rms(_ env: AudioEnvelope, at t: Double) -> Double {
        env.levels(from: t, to: t + 0.01).rms
    }

    func testATakeIsHeardWhereTheOriginalWasSilent() {
        let original = flat(10, AudioEnvelope.silenceFloorDB)            // the old narration paused here
        let take = flat(4, -20)                                           // the new one speaks
        let seg = VoiceoverSegment(start: 3, end: 7, file: "voiceover/t.m4a", fileOffset: 0, fileDuration: 4)
        let heard = original.withVoiceovers([seg], takes: ["voiceover/t.m4a": take])
        XCTAssertEqual(rms(heard, at: 5), -20, accuracy: 0.5)
        XCTAssertEqual(rms(heard, at: 1), Double(AudioEnvelope.silenceFloorDB), accuracy: 0.5, "untouched outside")
    }

    func testAMutedStretchIsSilenceHoweverLoudTheOriginal() {
        let original = flat(10, -12)
        let mute = VoiceoverSegment(start: 2, end: 4, file: nil)
        let heard = original.withVoiceovers([mute], takes: [:])
        XCTAssertEqual(rms(heard, at: 3), Double(AudioEnvelope.silenceFloorDB), accuracy: 0.5)
        XCTAssertEqual(rms(heard, at: 6), -12, accuracy: 0.5)
    }

    func testALoweredOriginalIsHeardLower() {
        let original = flat(10, -12)
        var seg = VoiceoverSegment(start: 2, end: 4, file: nil)
        seg.originalVolume = 0.25                                         // ≈ −12 dB
        let heard = original.withVoiceovers([seg], takes: [:])
        XCTAssertEqual(rms(heard, at: 3), -12 + 20 * log10(0.25), accuracy: 0.5)
    }

    /// The take's own timing: file time = fileOffset + (t − start), so a take
    /// that only speaks in its second half is only heard there.
    func testTheTakeIsReadAtItsOwnFileTime() {
        let original = flat(10, AudioEnvelope.silenceFloorDB)
        var take = flat(6, AudioEnvelope.silenceFloorDB)
        let n = take.rmsDB.count
        let loud = (0..<n).map { $0 >= n / 2 ? Float(-18) : AudioEnvelope.silenceFloorDB }
        take = AudioEnvelope(hopsPerSecond: hps, duration: 6, peakDB: loud.map { $0 + 6 }, rmsDB: loud)
        // File seconds 1…5 play at source 4…8: the loud half (file 3…6) lands at source 6…8.
        let seg = VoiceoverSegment(start: 4, end: 8, file: "f", fileOffset: 1, fileDuration: 6)
        let heard = original.withVoiceovers([seg], takes: ["f": take])
        XCTAssertEqual(rms(heard, at: 5), Double(AudioEnvelope.silenceFloorDB), accuracy: 0.5)
        XCTAssertEqual(rms(heard, at: 7), -18, accuracy: 0.5)
    }

    func testATakeNotYetAnalysedCountsAsSpeech() {
        let original = flat(10, AudioEnvelope.silenceFloorDB)
        let seg = VoiceoverSegment(start: 3, end: 5, file: "pending", fileDuration: 2)
        let heard = original.withVoiceovers([seg], takes: [:])
        XCTAssertGreaterThan(rms(heard, at: 4), -1, "an unknown take must never be cut as silence")
    }
}
