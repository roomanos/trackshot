import XCTest
import SwiftUI
@testable import TrackShot

/// A voiceover pill carries SOUND, so dragging it has rules the other pill
/// tracks don't: its audio maps 1:1 onto source time, it can't be stretched
/// past audio that was never recorded, and trimming its head must leave the
/// remaining words exactly where they were spoken. These pin those rules, plus
/// the timeline mapping helpers, which sections the track shows at all, and
/// the hatch the Audio track's "replaced" veil is drawn with.
final class VoiceoverTimelineTests: XCTestCase {

    private let eps = 1e-9

    /// A 6 s take placed at source 10 s, playing from 1 s into its file:
    /// the file's first sample sits at source 9 s, its last at 15 s.
    private func take(start: Double = 10, end: Double = 13,
                      fileOffset: Double = 1, fileDuration: Double? = 6) -> VoiceoverSegment {
        VoiceoverSegment(start: start, end: end, file: "voiceover/take-a.m4a",
                         fileOffset: fileOffset, fileDuration: fileDuration)
    }

    private func mute(start: Double = 10, end: Double = 13) -> VoiceoverSegment {
        VoiceoverSegment(start: start, end: end, file: nil)
    }

    /// File time heard at source time `t` — what "the audio stays put" means.
    private func fileTime(_ seg: VoiceoverSegment, atSource t: Double) -> Double {
        seg.fileOffset + (t - seg.start)
    }

    // MARK: Move

    /// Moving keeps the SOURCE length and the file offset: the whole take
    /// travels, nothing in it is squeezed or re-cut.
    func testMoveKeepsSourceLengthAndAudio() {
        let base = take()
        let moved = VoiceoverTrackEdit.moved(base, toStart: 20, within: 0...60)

        XCTAssertEqual(moved.start, 20, accuracy: eps)
        XCTAssertEqual(moved.end, 23, accuracy: eps)
        XCTAssertEqual(moved.fileOffset, base.fileOffset, accuracy: eps)
        XCTAssertEqual(moved.id, base.id)
    }

    /// A move is clamped into its bounds at both ends without changing the
    /// section's length.
    func testMoveClampsIntoTheBounds() {
        let base = take()
        let early = VoiceoverTrackEdit.moved(base, toStart: -4, within: 0...60)
        XCTAssertEqual(early.start, 0, accuracy: eps)
        XCTAssertEqual(early.end, 3, accuracy: eps)

        let late = VoiceoverTrackEdit.moved(base, toStart: 59, within: 0...60)
        XCTAssertEqual(late.end, 60, accuracy: eps)
        XCTAssertEqual(late.end - late.start, 3, accuracy: eps)

        // Longer than the bounds: it starts at their start, length intact.
        let squeezed = VoiceoverTrackEdit.moved(base, toStart: 7, within: 5...6)
        XCTAssertEqual(squeezed.start, 5, accuracy: eps)
        XCTAssertEqual(squeezed.end, 8, accuracy: eps)
    }

    /// A move may only go where the timeline still shows: between the first
    /// kept clip's start and the last kept clip's end — never into a trimmed
    /// head or tail.
    func testMoveBoundsAreTheKeptExtent() {
        let trimmed = ClipMap(ranges: [KeptRange(start: 10, end: 20), KeptRange(start: 25, end: 40)],
                              fullDuration: 60)
        XCTAssertEqual(VoiceoverTrackEdit.moveBounds(map: trimmed, sourceDuration: 60), 10...40)

        let untrimmed = ClipMap(ranges: [], fullDuration: 60)          // falls back to one full clip
        XCTAssertEqual(VoiceoverTrackEdit.moveBounds(map: untrimmed, sourceDuration: 60), 0...60)

        let past = ClipMap(ranges: [KeptRange(start: 0, end: 80)], fullDuration: 60)
        XCTAssertEqual(VoiceoverTrackEdit.moveBounds(map: past, sourceDuration: 60).upperBound, 60,
                       accuracy: eps, "never past the end of the recording")
    }

    // MARK: Drag-move

    /// 60 s recording with its tail trimmed (only 0–30 s kept), on an 800 pt
    /// track: 8 pt of snapping is 0.3 s of output.
    private let trimmedTail = TimelineMapping(map: ClipMap(ranges: [KeptRange(start: 0, end: 30)],
                                                           fullDuration: 60),
                                              sourceDuration: 60)

    /// Dragged towards the end of a timeline whose tail was trimmed, a pill
    /// stops with its end on the last kept frame. It used to be able to snap
    /// its START onto the timeline's end and land wholly in the trimmed tail —
    /// invisible, ungrabbable, yet saved.
    func testDragMoveNeverLeavesAPillInATrimmedTail() {
        let base = take(start: 20, end: 23, fileOffset: 0, fileDuration: 3)
        let snapTol = 8.0 / 800 * trimmedTail.outputDuration
        let targets = [5.0, 0, trimmedTail.outputDuration]           // playhead + both ends
        for delta in stride(from: 0.0, through: 40, by: 0.1) {
            guard let moved = VoiceoverTrackEdit.dragMove(base, by: delta, snapTargets: targets,
                                                          snapTolerance: snapTol,
                                                          mapping: trimmedTail) else {
                return XCTFail("a move inside the kept extent always has somewhere to go (delta \(delta))")
            }
            XCTAssertTrue(VoiceoverTrackEdit.isOnTimeline(moved, mapping: trimmedTail), "delta \(delta)")
            XCTAssertLessThanOrEqual(moved.end, 30 + eps, "delta \(delta)")
            XCTAssertEqual(moved.end - moved.start, 3, accuracy: 1e-9, "delta \(delta)")
        }
    }

    /// The mirror case: a short section dragged to the left edge of a timeline
    /// whose head was trimmed. Its END used to snap onto output 0 and pull the
    /// whole section back into the trimmed head.
    func testDragMoveNeverLeavesAPillInATrimmedHead() {
        let mapping = TimelineMapping(map: ClipMap(ranges: [KeptRange(start: 10, end: 60)], fullDuration: 60),
                                      sourceDuration: 60)
        let base = mute(start: 30, end: 30.2)
        let snapTol = 8.0 / 800 * mapping.outputDuration                 // 0.5 s > the section
        let moved = VoiceoverTrackEdit.dragMove(base, by: -40, snapTargets: [25, 0, mapping.outputDuration],
                                                snapTolerance: snapTol, mapping: mapping)
        XCTAssertNotNil(moved)
        XCTAssertEqual(moved?.start ?? -1, 10, accuracy: eps)
        XCTAssertEqual(moved?.end ?? -1, 10.2, accuracy: eps)
    }

    /// Away from the ends a drag is the plain output-space move it looks
    /// like, snapping included.
    func testDragMoveFollowsThePointerAndSnaps() {
        let base = take(start: 10, end: 13, fileOffset: 0, fileDuration: 3)
        let free = VoiceoverTrackEdit.dragMove(base, by: 4, snapTargets: [], snapTolerance: 0.3,
                                               mapping: trimmedTail)
        XCTAssertEqual(free?.start ?? -1, 14, accuracy: eps)
        XCTAssertEqual(free?.fileOffset ?? -1, 0, accuracy: eps, "a move never touches the audio")

        let startSnap = VoiceoverTrackEdit.dragMove(base, by: 4.2, snapTargets: [14.4], snapTolerance: 0.3,
                                                    mapping: trimmedTail)
        XCTAssertEqual(startSnap?.start ?? -1, 14.4, accuracy: eps)

        let endSnap = VoiceoverTrackEdit.dragMove(base, by: 4.2, snapTargets: [17.4], snapTolerance: 0.3,
                                                  mapping: trimmedTail)
        XCTAssertEqual(endSnap?.end ?? -1, 17.4, accuracy: eps)
    }

    // MARK: Resize start

    /// Trimming the head moves `fileOffset` with the edge, so every word that
    /// remains is heard at exactly the same source time as before.
    func testHeadTrimKeepsTheAudioInPlace() {
        let base = take()
        let trimmed = VoiceoverTrackEdit.resizedStart(base, to: 11.5)

        XCTAssertEqual(trimmed.start, 11.5, accuracy: eps)
        XCTAssertEqual(trimmed.end, base.end, accuracy: eps)
        XCTAssertEqual(trimmed.fileOffset, 2.5, accuracy: eps)
        XCTAssertEqual(fileTime(trimmed, atSource: 12), fileTime(base, atSource: 12), accuracy: eps)
    }

    /// The head can be pulled back to the take's first sample — and no
    /// further: before it nothing was recorded.
    func testHeadExtendsOnlyToTheTakesFirstSample() {
        let base = take()                                   // first sample at source 9
        let extended = VoiceoverTrackEdit.resizedStart(base, to: 9.4)
        XCTAssertEqual(extended.start, 9.4, accuracy: eps)
        XCTAssertEqual(extended.fileOffset, 0.4, accuracy: eps)

        let tooFar = VoiceoverTrackEdit.resizedStart(base, to: 5)
        XCTAssertEqual(tooFar.start, 9, accuracy: eps)
        XCTAssertEqual(tooFar.fileOffset, 0, accuracy: eps, "the take must start at its first sample")
    }

    /// The start can't cross the end: at least `minDuration` remains.
    func testHeadTrimLeavesTheMinimumDuration() {
        let base = take()
        let trimmed = VoiceoverTrackEdit.resizedStart(base, to: 20)
        XCTAssertEqual(trimmed.start, base.end - VoiceoverTrackEdit.minDuration, accuracy: eps)
        XCTAssertEqual(fileTime(trimmed, atSource: trimmed.start),
                       fileTime(base, atSource: trimmed.start), accuracy: eps)
    }

    /// A plain mute has no file: its start only stops at the recording's
    /// beginning, and it never grows a file offset.
    func testMuteStartClampsAtZeroAndKeepsNoOffset() {
        let base = mute(start: 2, end: 5)
        let extended = VoiceoverTrackEdit.resizedStart(base, to: -3)
        XCTAssertEqual(extended.start, 0, accuracy: eps)
        XCTAssertEqual(extended.fileOffset, 0, accuracy: eps)

        let trimmed = VoiceoverTrackEdit.resizedStart(base, to: 3)
        XCTAssertEqual(trimmed.start, 3, accuracy: eps)
        XCTAssertEqual(trimmed.fileOffset, 0, accuracy: eps)
    }

    /// A section already shorter than the minimum (a sliver a recording left
    /// at a clip edge) must not jump when grabbed: its current start stays
    /// reachable and it can only be lengthened.
    func testShortSectionStartNeverJumps() {
        let base = take(start: 10, end: 10.05, fileOffset: 1)
        let nudged = VoiceoverTrackEdit.resizedStart(base, to: 10.03)
        XCTAssertEqual(nudged.start, 10, accuracy: eps)

        let lengthened = VoiceoverTrackEdit.resizedStart(base, to: 9.5)
        XCTAssertEqual(lengthened.start, 9.5, accuracy: eps)
    }

    // MARK: Resize end

    /// The tail can reach the take's last sample and no further.
    func testTailExtendsOnlyToTheTakesLastSample() {
        let base = take()                                   // last sample at source 15
        let extended = VoiceoverTrackEdit.resizedEnd(base, to: 14.2, sourceDuration: 60)
        XCTAssertEqual(extended.end, 14.2, accuracy: eps)
        XCTAssertEqual(extended.fileOffset, base.fileOffset, accuracy: eps, "a tail trim never moves the audio")

        let tooFar = VoiceoverTrackEdit.resizedEnd(base, to: 40, sourceDuration: 60)
        XCTAssertEqual(tooFar.end, 15, accuracy: eps)
    }

    /// …and never past the end of the recording, whichever limit is nearer.
    func testTailClampsAtTheRecordingsEnd() {
        let base = take(fileDuration: nil)                  // length unknown: only the recording limits it
        let clamped = VoiceoverTrackEdit.resizedEnd(base, to: 99, sourceDuration: 30)
        XCTAssertEqual(clamped.end, 30, accuracy: eps)

        let longTake = take(fileDuration: 600)
        XCTAssertEqual(VoiceoverTrackEdit.resizedEnd(longTake, to: 99, sourceDuration: 30).end, 30, accuracy: eps)
    }

    func testTailTrimLeavesTheMinimumDuration() {
        let base = take()
        let trimmed = VoiceoverTrackEdit.resizedEnd(base, to: 0, sourceDuration: 60)
        XCTAssertEqual(trimmed.end, base.start + VoiceoverTrackEdit.minDuration, accuracy: eps)
    }

    func testMuteEndClampsOnlyAtTheRecordingsEnd() {
        let base = mute(start: 2, end: 5)
        XCTAssertEqual(VoiceoverTrackEdit.resizedEnd(base, to: 25, sourceDuration: 30).end, 25, accuracy: eps)
        XCTAssertEqual(VoiceoverTrackEdit.resizedEnd(base, to: 45, sourceDuration: 30).end, 30, accuracy: eps)
    }

    // MARK: Snapping

    func testSnapPicksTheNearestTargetWithinTolerance() {
        let targets = [0.0, 4.0, 4.3, 10.0]
        XCTAssertEqual(VoiceoverTrackEdit.nearest(to: 4.2, among: targets, within: 0.25), 4.3)
        XCTAssertEqual(VoiceoverTrackEdit.nearest(to: 4.1, among: targets, within: 0.25), 4.0)
        XCTAssertNil(VoiceoverTrackEdit.nearest(to: 7, among: targets, within: 0.25))
        XCTAssertNil(VoiceoverTrackEdit.nearest(to: 1, among: [.infinity, -.infinity], within: 10))
    }

    // MARK: Mapping

    /// Clips 0–4 s and 10–14 s (a 6 s cut between) plus a 2× clip 20–24 s.
    private let map = ClipMap(ranges: [KeptRange(start: 0, end: 4),
                                       KeptRange(start: 10, end: 14),
                                       KeptRange(start: 20, end: 24, speed: 2)],
                              fullDuration: 30)

    /// A START dropped exactly on a seam begins at the later clip's first
    /// frame — not at the start of the cut, where a take would lose its first
    /// seconds to the cut.
    func testStartOnASeamResolvesToTheLaterClip() {
        XCTAssertEqual(map.sourceTime(forOutput: 4), 4, accuracy: eps, "ClipMap: seam belongs to the earlier clip")
        XCTAssertEqual(VoiceoverTrackEdit.sourceStart(forOutput: 4, map: map), 10, accuracy: eps)
        XCTAssertEqual(VoiceoverTrackEdit.sourceStart(forOutput: 8, map: map), 20, accuracy: eps)
    }

    /// Away from seams it is exactly the ordinary mapping, sped clips included.
    func testStartAwayFromSeamsMatchesTheClipMap() {
        for t in stride(from: 0.0, through: map.outputDuration, by: 0.37) {
            let onSeam = [4.0, 8.0].contains { abs($0 - t) < 1e-6 }
            guard !onSeam else { continue }
            XCTAssertEqual(VoiceoverTrackEdit.sourceStart(forOutput: t, map: map),
                           map.sourceTime(forOutput: t), accuracy: 1e-9, "at output \(t)")
        }
        XCTAssertEqual(VoiceoverTrackEdit.sourceStart(forOutput: -1, map: map), 0, accuracy: eps)
        XCTAssertEqual(VoiceoverTrackEdit.sourceStart(forOutput: 99, map: map), 24, accuracy: eps)
    }

    /// The waveform's cursor answers exactly what the clip map answers, seams
    /// included, and reports the clip's speed so sped stretches can be ghosted.
    func testOutputCursorMatchesTheClipMap() {
        var cursor = OutputTimeCursor(map: map)
        var t = -0.5
        while t <= map.outputDuration + 0.5 {
            let hit = cursor.locate(t)
            XCTAssertEqual(hit.source, map.sourceTime(forOutput: t), accuracy: 1e-9, "at output \(t)")
            t += 0.25
        }

        var probe = OutputTimeCursor(map: map)
        XCTAssertEqual(probe.locate(1).speed, 1)
        XCTAssertEqual(probe.locate(4).speed, 1, "a seam belongs to the earlier clip")
        XCTAssertEqual(probe.locate(5).speed, 1)
        XCTAssertEqual(probe.locate(9).speed, 2)
    }

    // MARK: Which sections the track shows

    /// A short section is the common case here — a muted cough — and must
    /// stay on the track however long the video is. (The zoom/text rule,
    /// `TimelineMapping.isVisible`, hides anything under 0.15 % of the
    /// output: that would make a 0.5 s mute vanish from a ten-minute video
    /// while it still silenced the mix.)
    func testShortSectionsStayOnLongTimelines() {
        let tenMinutes = TimelineMapping(map: ClipMap(ranges: [KeptRange(start: 0, end: 600)], fullDuration: 600),
                                         sourceDuration: 600)
        XCTAssertTrue(VoiceoverTrackEdit.isOnTimeline(mute(start: 100, end: 100.5), mapping: tenMinutes))
        XCTAssertTrue(VoiceoverTrackEdit.isOnTimeline(
            mute(start: 100, end: 100 + VoiceoverTrackEdit.minDuration), mapping: tenMinutes))
        // The shortest stretch a recording keeps (10 ms) too.
        XCTAssertTrue(VoiceoverTrackEdit.isOnTimeline(mute(start: 100, end: 100.01), mapping: tenMinutes))
    }

    /// Only a section whose content was cut out entirely hides.
    func testSectionsInsideACutHide() {
        XCTAssertFalse(VoiceoverTrackEdit.isOnTimeline(mute(start: 5, end: 9), mapping: TimelineMapping(
            map: map, sourceDuration: 30)), "inside the 4–10 s cut")
        XCTAssertFalse(VoiceoverTrackEdit.isOnTimeline(mute(start: 31, end: 35), mapping: trimmedTail),
                       "inside the trimmed tail")
        XCTAssertTrue(VoiceoverTrackEdit.isOnTimeline(mute(start: 9, end: 10.5), mapping: TimelineMapping(
            map: map, sourceDuration: 30)), "partly kept")
        XCTAssertTrue(VoiceoverTrackEdit.isOnTimeline(mute(start: 21, end: 21.1), mapping: TimelineMapping(
            map: map, sourceDuration: 30)), "inside a sped clip: shorter in output, still there")
    }

    // MARK: Hatch

    /// The hatch is phase-locked to the x origin, so two hatched rects side by
    /// side continue one pattern instead of meeting at a kink.
    func testHatchIsPhaseLockedAcrossRects() {
        let spacing: CGFloat = 5
        for rect in [CGRect(x: 13, y: 0, width: 20, height: 10),
                     CGRect(x: 33, y: 4, width: 7, height: 30)] {
            var starts: [CGFloat] = []
            DiagonalHatch(spacing: spacing).path(in: rect).forEach { element in
                if case .move(let p) = element { starts.append(p.x) }
            }
            XCTAssertFalse(starts.isEmpty)
            for x in starts {
                XCTAssertEqual(x.truncatingRemainder(dividingBy: spacing), 0, accuracy: 1e-9)
            }
            // The lines cover the rect: the first starts left of it by a full
            // rise, the last at or past its right edge minus one step.
            XCTAssertLessThanOrEqual(starts.first!, rect.minX - rect.height + 1e-9)
            XCTAssertGreaterThan(starts.last! + spacing, rect.maxX)
        }
        XCTAssertTrue(DiagonalHatch().path(in: .zero).isEmpty)
    }
}
