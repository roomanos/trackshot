import XCTest
import SwiftUI
@testable import TrackShot

/// Lane packing is what makes overlapping timeline items individually
/// selectable. Stacked in a single lane, only the topmost pill of an
/// overlapping pair is ever hit-testable — the second blur added over the same
/// moment simply cannot be clicked. These pin that contract.
final class TimelineLaneTests: XCTestCase {

    private func item(_ start: Double, _ end: Double) -> TimelineLanes.Item {
        TimelineLanes.Item(id: UUID(), start: start, end: end)
    }

    /// Items that never overlap all share lane 0 — a track with no overlap
    /// keeps exactly the height it always had.
    func testNonOverlappingItemsStayInOneLane() {
        let a = item(0, 2), b = item(3, 5), c = item(6, 8)
        let result = TimelineLanes.assign([a, b, c], gap: 0.1)

        XCTAssertEqual(result.count, 1)
        XCTAssertEqual(Set(result.lanes.values), [0])
    }

    /// Two items covering the same moment land in different lanes — the bug
    /// this exists to prevent.
    func testOverlappingItemsGetSeparateLanes() {
        let a = item(0, 10), b = item(2, 8)
        let result = TimelineLanes.assign([a, b], gap: 0.1)

        XCTAssertEqual(result.count, 2)
        XCTAssertNotEqual(result.lanes[a.id], result.lanes[b.id])
    }

    /// Any number of items works without the user arranging anything: five
    /// mutually overlapping items take five lanes.
    func testLaneCountScalesWithConcurrency() {
        let items = (0..<5).map { item(Double($0) * 0.2, 10) }
        let result = TimelineLanes.assign(items, gap: 0.1)

        XCTAssertEqual(result.count, 5)
        XCTAssertEqual(Set(result.lanes.values).count, 5)
    }

    /// A lane is reused as soon as it's free, so the track doesn't grow for
    /// items that merely follow one another.
    func testLanesAreReusedOnceFree() {
        let a = item(0, 5), b = item(1, 6), c = item(7, 9)
        let result = TimelineLanes.assign([a, b, c], gap: 0.1)

        XCTAssertEqual(result.count, 2)
        XCTAssertEqual(result.lanes[a.id], 0)
        XCTAssertEqual(result.lanes[b.id], 1)
        XCTAssertEqual(result.lanes[c.id], 0, "lane 0 is clear by 7s and should be reused")
    }

    /// The gap is what keeps two pills from touching once each is drawn at its
    /// minimum width: items closer than it must not share a lane.
    func testGapForcesASeparateLane() {
        let a = item(0, 5), b = item(5.05, 8)
        XCTAssertEqual(TimelineLanes.assign([a, b], gap: 0.5).count, 2)
        XCTAssertEqual(TimelineLanes.assign([a, b], gap: 0.01).count, 1)
    }

    /// Packing is by START time regardless of the input order, so the same set
    /// of regions always produces the same layout.
    func testAssignmentIsOrderIndependent() {
        let a = item(0, 4), b = item(1, 5), c = item(2, 6)
        let forward = TimelineLanes.assign([a, b, c], gap: 0.1)
        let backward = TimelineLanes.assign([c, b, a], gap: 0.1)

        XCTAssertEqual(forward.lanes, backward.lanes)
        XCTAssertEqual(forward.count, backward.count)
    }

    /// An empty track still reports one lane, so its height never collapses.
    func testEmptyTrackKeepsOneLane() {
        XCTAssertEqual(TimelineLanes.assign([], gap: 0.1).count, 1)
    }

    // MARK: Block geometry

    /// Clip blocks are a purely linear function of output time — this is what
    /// keeps the waveform bar under the clip that produced it.
    func testBlocksAreLinearInOutputTime() {
        let clips = [KeptRange(start: 0, end: 4), KeptRange(start: 10, end: 14)]
        let blocks = TimelineLayout.blocks(clips: clips, outputDuration: 8, width: 800)

        XCTAssertEqual(blocks.count, 2)
        XCTAssertEqual(blocks[0].x, 0, accuracy: 0.001)
        XCTAssertEqual(blocks[0].width, 400, accuracy: 0.001)
        XCTAssertEqual(blocks[1].x, 400, accuracy: 0.001)
        XCTAssertEqual(blocks[1].maxX, 800, accuracy: 0.001)
        // Seams are drawn INSIDE the blocks, so positions stay linear.
        XCTAssertEqual(blocks[0].visibleX, 0, accuracy: 0.001)
        XCTAssertEqual(blocks[1].visibleX, 400 + TimelineLayout.seamWidth / 2, accuracy: 0.001)
    }

    /// A sped-up clip occupies its OUTPUT length on the track, not its source
    /// length — otherwise the playhead would drift away from the blocks.
    func testSpeedShrinksABlock() {
        let clips = [KeptRange(start: 0, end: 4, speed: 2), KeptRange(start: 4, end: 6)]
        let blocks = TimelineLayout.blocks(clips: clips, outputDuration: 4, width: 400)

        XCTAssertEqual(blocks[0].width, 200, accuracy: 0.001)   // 4s at 2× = 2s of 4s
        XCTAssertEqual(blocks[1].width, 200, accuracy: 0.001)
    }
}
