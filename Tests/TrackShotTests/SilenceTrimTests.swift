import XCTest
@testable import TrackShot

/// The Remove Silence contract, tested on synthetic envelopes — decoding real
/// audio can't run headless (AVFoundation blocks waiting for the audio service),
/// but every decision the feature makes lives in `SilenceDetector`, which is
/// pure arithmetic over an `AudioEnvelope`.
final class SilenceTrimTests: XCTestCase {

    /// Builds an envelope from `[(seconds, dBFS)]` segments at 50 hops/s.
    private func envelope(_ segments: [(Double, Float)]) -> AudioEnvelope {
        let hps = 50.0
        var rms: [Float] = []
        for (seconds, level) in segments {
            rms.append(contentsOf: [Float](repeating: level, count: Int((seconds * hps).rounded())))
        }
        return AudioEnvelope(hopsPerSecond: hps,
                             duration: Double(rms.count) / hps,
                             peakDB: rms.map { $0 + 6 },   // peaks sit above RMS, as in real audio
                             rmsDB: rms)
    }

    private var options: SilenceOptions {
        SilenceOptions(thresholdDB: -40, minSilence: 0.5, padding: 0)
    }

    // MARK: Detection

    /// loud · quiet · loud → the middle gap is cut and the two sounds survive.
    func testCutsALongPauseBetweenTwoSounds() {
        let env = envelope([(2, -20), (3, -70), (2, -20)])
        let plan = SilenceDetector.plan(clips: [KeptRange(start: 0, end: 7)],
                                        sourceDuration: 7, envelope: env, options: options)

        XCTAssertEqual(plan.keep.count, 2)
        XCTAssertEqual(plan.cuts.count, 1)
        XCTAssertEqual(plan.cuts[0].start, 2, accuracy: 0.15)
        XCTAssertEqual(plan.cuts[0].end, 5, accuracy: 0.15)
        XCTAssertEqual(plan.resultDuration, 4, accuracy: 0.2)
        XCTAssertEqual(plan.removedSeconds, 3, accuracy: 0.2)
        XCTAssertFalse(plan.isEmpty)
        XCTAssertFalse(plan.removesEverything)
    }

    /// A pause shorter than `minSilence` is breathing room, not dead air.
    func testKeepsPausesShorterThanTheMinimum() {
        let env = envelope([(2, -20), (0.3, -70), (2, -20)])
        let plan = SilenceDetector.plan(clips: [KeptRange(start: 0, end: 4.3)],
                                        sourceDuration: 4.3, envelope: env, options: options)

        XCTAssertEqual(plan.keep.count, 1)
        XCTAssertTrue(plan.isEmpty, "a sub-threshold pause must not produce a cut")
    }

    /// Padding keeps time on both sides of every sound, so the cut is shorter
    /// than the silence it sits in and words don't get clipped.
    func testPaddingShrinksTheCut() {
        let env = envelope([(2, -20), (3, -70), (2, -20)])
        var padded = options
        padded.padding = 0.25
        let plan = SilenceDetector.plan(clips: [KeptRange(start: 0, end: 7)],
                                        sourceDuration: 7, envelope: env, options: padded)

        XCTAssertEqual(plan.cuts.count, 1)
        XCTAssertEqual(plan.cuts[0].duration, 3 - 0.5, accuracy: 0.2)
        XCTAssertGreaterThan(plan.keep[0].end, 2.0)   // the first sound keeps its tail
        XCTAssertLessThan(plan.keep[1].start, 5.0)    // the second keeps its lead-in
    }

    /// Raising the threshold above everything must not silently delete the
    /// recording — the plan reports it and the editor refuses to apply it.
    func testEverythingBelowThresholdIsFlagged() {
        let env = envelope([(4, -55)])
        let plan = SilenceDetector.plan(clips: [KeptRange(start: 0, end: 4)],
                                        sourceDuration: 4, envelope: env, options: options)

        XCTAssertTrue(plan.keep.isEmpty)
        XCTAssertTrue(plan.removesEverything)
    }

    /// Silence with nothing quiet in it is a no-op, not a rewrite of the timeline.
    func testUniformlyLoudAudioProducesNoCuts() {
        let env = envelope([(5, -18)])
        let plan = SilenceDetector.plan(clips: [KeptRange(start: 0, end: 5)],
                                        sourceDuration: 5, envelope: env, options: options)

        XCTAssertTrue(plan.isEmpty)
        XCTAssertEqual(plan.keep.count, 1)
        XCTAssertEqual(plan.resultDuration, plan.currentDuration, accuracy: 0.05)
    }

    // MARK: Intersection with the existing edit

    /// Removing silence REFINES the current edit: it never resurrects material
    /// the user already trimmed away.
    func testNeverBringsBackTrimmedMaterial() {
        let env = envelope([(2, -20), (3, -70), (2, -20)])
        // The user already cut everything after 4s.
        let plan = SilenceDetector.plan(clips: [KeptRange(start: 0, end: 4)],
                                        sourceDuration: 7, envelope: env, options: options)

        XCTAssertFalse(plan.keep.contains { $0.end > 4.001 },
                       "a kept range must never extend past the clip it came from")
        XCTAssertFalse(plan.cuts.contains { $0.end > 4.001 })
    }

    /// Each surviving piece inherits its parent clip's speed — silence trimming
    /// must not quietly reset a sped-up clip back to 1×.
    func testSurvivingPiecesInheritClipSpeed() {
        let env = envelope([(2, -20), (3, -70), (2, -20)])
        let plan = SilenceDetector.plan(clips: [KeptRange(start: 0, end: 7, speed: 2)],
                                        sourceDuration: 7, envelope: env, options: options)

        XCTAssertEqual(plan.keep.count, 2)
        XCTAssertTrue(plan.keep.allSatisfy { $0.speed == 2 })
        // Durations are speed-adjusted, so a 2× edit reports half the wall time.
        XCTAssertEqual(plan.currentDuration, 3.5, accuracy: 0.05)
        XCTAssertEqual(plan.resultDuration, 2, accuracy: 0.15)
    }

    /// Silence spanning a seam between two clips is cut on both sides, and the
    /// clips stay separate ranges.
    func testHandlesSilenceAcrossSeveralClips() {
        let env = envelope([(2, -20), (3, -70), (2, -20)])
        let clips = [KeptRange(start: 0, end: 3.5), KeptRange(start: 3.5, end: 7)]
        let plan = SilenceDetector.plan(clips: clips, sourceDuration: 7,
                                        envelope: env, options: options)

        XCTAssertEqual(plan.keep.count, 2)
        XCTAssertEqual(plan.resultDuration, 4, accuracy: 0.25)
    }

    /// A cut too short to be worth a seam is left alone rather than littering
    /// the timeline with hairline splits.
    func testSliverCutsAreNotWorthASeam() {
        // 0.55s of quiet, all but 0.05s of it eaten by padding.
        let env = envelope([(2, -20), (0.55, -70), (2, -20)])
        var padded = options
        padded.minSilence = 0.5
        padded.padding = 0.25
        let plan = SilenceDetector.plan(clips: [KeptRange(start: 0, end: 4.55)],
                                        sourceDuration: 4.55, envelope: env, options: padded)

        XCTAssertTrue(plan.cuts.allSatisfy { $0.duration >= SilenceDetector.minimumCut - 0.001 },
                      "cuts below the minimum must be absorbed, not emitted")
    }

    // MARK: Envelope

    /// The auto threshold lands between the recording's noise floor and its
    /// content, which is what makes "Auto" produce a usable plan on first open.
    func testSuggestedThresholdSitsBetweenFloorAndContent() {
        let env = envelope([(5, -65), (5, -18)])
        let t = env.suggestedThresholdDB
        XCTAssertGreaterThan(t, -65)
        XCTAssertLessThan(t, -18)
    }

    /// A recording with nothing audible is reported as silent, so the editor
    /// says so instead of offering a tool that can only delete everything.
    func testSilentRecordingIsDetected() {
        XCTAssertTrue(envelope([(4, -95)]).isEssentiallySilent)
        XCTAssertFalse(envelope([(4, -30)]).isEssentiallySilent)
    }

    /// `levels(from:to:)` reports the LOUDEST moment in the window, so a bar
    /// never hides a transient that fell between two samples.
    func testLevelsReportTheWindowPeak() {
        let env = envelope([(1, -60), (0.1, -10), (1, -60)])
        XCTAssertEqual(env.levels(from: 0, to: 2.1).rms, -10, accuracy: 0.5)
        XCTAssertEqual(env.levels(from: 0, to: 0.5).rms, -60, accuracy: 0.5)
    }

    /// The cache is derived data: it must survive a round trip exactly, and a
    /// file describing a different recording must be rejected rather than
    /// painting the wrong waveform.
    func testEnvelopeCacheRoundTripsAndRejectsAMismatch() throws {
        let env = envelope([(1, -60), (1, -12)])
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("waveform-test-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }

        AudioEnvelopeStore.save(env, to: url)
        let loaded = try XCTUnwrap(AudioEnvelopeStore.load(from: url, expectedDuration: env.duration))
        XCTAssertEqual(loaded, env)
        XCTAssertNil(AudioEnvelopeStore.load(from: url, expectedDuration: env.duration + 10))
    }
}
