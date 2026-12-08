import XCTest
import AppKit
import SwiftUI
@testable import TrackShot

/// The editor's left column: how the player stage and the timeline tracks
/// share the height, and how keys are routed while the stage is shown full
/// screen.
///
/// The regression these pin is 0.9.1's: the player took whatever the tracks
/// left over, so every extra lane (a second zoom over the same moment, a stack
/// of captions) shrank the video, until a busy timeline left a thumbnail with
/// no way to enlarge it. Now the player auto-fits down to a FLOOR, and past
/// that the tracks scroll.
final class EditorStageLayoutTests: XCTestCase {

    /// Transport 28 + splitter 16 + gap 10 — the defaults the view lays out.
    private let chrome: CGFloat = 54

    private func layout(_ available: CGFloat, tracks: CGFloat, fit: CGFloat? = nil,
                        floor: Double = EditorStageLayout.defaultFloorFraction) -> EditorStageLayout {
        EditorStageLayout(availableHeight: available, tracksContentHeight: tracks,
                          fitTracksHeight: fit, floorFraction: floor)
    }

    /// A splitter drag the way the view runs it: from the layout on screen,
    /// remembering the floor the drag started from.
    private func drag(_ l: EditorStageLayout, by dy: CGFloat) -> Double {
        l.floorFraction(draggingFrom: l.playerHeight, by: dy, startFloorFraction: l.floorFraction)
    }

    // MARK: Auto-fit with a floor

    /// Few tracks: the player takes every point the tracks don't need, and the
    /// tracks show in full — the 0.9.1 look for a quiet timeline is unchanged.
    func testFewTracksPlayerTakesTheLeftover() {
        let l = layout(700, tracks: 200)

        XCTAssertEqual(l.chromeHeight, chrome)
        XCTAssertEqual(l.tracksViewportHeight, 200)
        XCTAssertEqual(l.playerHeight, 700 - chrome - 200)
        XCTAssertGreaterThan(l.playerHeight, l.floorHeight)
        XCTAssertFalse(l.tracksScroll)
        XCTAssertFalse(l.isHeldAtFloor)
    }

    /// Many tracks: the player is held at its floor and the tracks scroll —
    /// the bug this exists to fix.
    func testManyTracksHoldThePlayerAtTheFloorAndScroll() {
        let l = layout(700, tracks: 900)

        XCTAssertEqual(l.playerHeight, (0.52 * 700).rounded())
        XCTAssertEqual(l.tracksViewportHeight, 700 - chrome - l.playerHeight)
        XCTAssertTrue(l.tracksScroll)
        XCTAssertTrue(l.isHeldAtFloor)
    }

    /// Adding lanes one at a time: the player may shrink while the tracks still
    /// fit, but never below the floor, never grows back on its own, and the
    /// column is always exactly filled.
    func testAddingLanesNeverSqueezesThePlayerBelowTheFloor() {
        let available: CGFloat = 659            // the default 1200×760 editor window
        let floor = (0.52 * available).rounded()
        var previous = CGFloat.infinity
        var sawAutoFit = false, sawFloor = false
        for lanes in 0...60 {
            let tracks = 120 + CGFloat(lanes) * 29   // one dense lane = 26 + 3 gap
            let l = layout(available, tracks: tracks)
            if l.isHeldAtFloor { sawFloor = true } else { sawAutoFit = true }
            XCTAssertGreaterThanOrEqual(l.playerHeight, floor, "squeezed below the floor at \(lanes) lanes")
            XCTAssertLessThanOrEqual(l.playerHeight, previous, "player grew while lanes were added")
            XCTAssertEqual(l.playerHeight + l.tracksViewportHeight + l.chromeHeight, available,
                           accuracy: 0.001, "column not exactly filled at \(lanes) lanes")
            XCTAssertLessThanOrEqual(l.tracksViewportHeight, tracks + 0.001,
                                     "tracks given more room than they can use")
            previous = l.playerHeight
        }
        XCTAssertTrue(sawAutoFit && sawFloor, "the sweep should cross from auto-fit into the floor")
    }

    /// However high the floor, the tracks keep their minimum viewport — and
    /// tracks shorter than that minimum are shown whole, not padded out.
    func testTracksKeepTheirMinimumViewport() {
        let tall = layout(700, tracks: 600, floor: 0.85)
        XCTAssertEqual(tall.tracksViewportHeight, EditorStageLayout.minTracksViewportHeight)
        XCTAssertEqual(tall.playerHeight, 700 - chrome - EditorStageLayout.minTracksViewportHeight)

        let short = layout(700, tracks: 80, floor: 0.85)
        XCTAssertEqual(short.tracksViewportHeight, 80)
        XCTAssertFalse(short.tracksScroll)
    }

    /// A fractional column never makes the tracks scroll by half a point: the
    /// player is rounded DOWN, the spare fraction goes to the tracks.
    func testRoundingNeverForcesAScroll() {
        let l = layout(900.5, tracks: 382, floor: 0.3)   // auto-fit: 464.5

        XCTAssertEqual(l.playerHeight, l.playerHeight.rounded(.down))
        XCTAssertGreaterThanOrEqual(l.tracksViewportHeight, 382)
        XCTAssertFalse(l.tracksScroll)
    }

    // MARK: Small windows

    /// A window too small for both: the player keeps its minimum and the
    /// tracks get what's left, possibly nothing — never a negative height.
    func testTinyWindowFavoursThePlayer() {
        let l = layout(300, tracks: 400)       // inner = 246
        XCTAssertEqual(l.playerHeight, EditorStageLayout.minPlayerHeight)
        XCTAssertEqual(l.tracksViewportHeight, 300 - chrome - EditorStageLayout.minPlayerHeight)

        let tiny = layout(180, tracks: 400)    // inner = 126 < minPlayer
        XCTAssertEqual(tiny.playerHeight, 126)
        XCTAssertEqual(tiny.tracksViewportHeight, 0)
    }

    /// Smaller than the chrome itself, or garbage from a geometry reader
    /// mid-transition: everything collapses to zero instead of going negative
    /// or NaN.
    func testDegenerateInputsStayFiniteAndNonNegative() {
        for (available, tracks) in [(CGFloat(30), CGFloat(400)), (0, 0), (-50, 100),
                                    (.nan, 100), (700, .nan), (.infinity, 100)] {
            let l = layout(available, tracks: tracks)
            XCTAssertTrue(l.playerHeight.isFinite && l.tracksViewportHeight.isFinite,
                          "non-finite output for \(available)/\(tracks)")
            XCTAssertGreaterThanOrEqual(l.playerHeight, 0)
            XCTAssertGreaterThanOrEqual(l.tracksViewportHeight, 0)
        }
        XCTAssertEqual(layout(30, tracks: 400).playerHeight, 0)
    }

    // MARK: Splitter

    /// Dragging the splitter down grows the player point for point, through
    /// the floor it sets.
    func testDraggingDownGrowsThePlayerByTheDrag() {
        let start = layout(700, tracks: 600)                  // held at 364
        let f = drag(start, by: 100)
        let after = layout(700, tracks: 600, floor: f)

        XCTAssertEqual(after.playerHeight, start.playerHeight + 100)
    }

    /// Dragging past what the column can give clamps to the maximum — so
    /// dragging back responds at once instead of crossing a dead zone.
    func testDraggingPastTheMaximumClamps() {
        let start = layout(700, tracks: 600)
        let f = drag(start, by: 5000)
        let after = layout(700, tracks: 600, floor: f)

        XCTAssertEqual(after.playerHeight, start.maxPlayerHeight)
        XCTAssertEqual(after.tracksViewportHeight, EditorStageLayout.minTracksViewportHeight)
        // One point back up moves the stage one point.
        let back = drag(after, by: -1)
        XCTAssertEqual(layout(700, tracks: 600, floor: back).playerHeight, after.playerHeight - 1)
    }

    /// Dragging up while every track already shows moves nothing on screen —
    /// and must not move the stored floor either: lowered invisibly, it would
    /// shrink the video unasked in the next project (the reviewer's repro: a
    /// tall display's no-op drag left 0.2 behind for the laptop window).
    func testANoOpDragUpKeepsTheFloor() {
        let quiet = layout(1314, tracks: 464)                 // auto-fit 796, floor 683
        for dy: CGFloat in [-50, -500, -700] {
            XCTAssertEqual(drag(quiet, by: dy), quiet.floorFraction, "dy \(dy) changed the floor")
        }
    }

    /// A drag up that does shrink the player stores the height it stopped at
    /// — the tracks fully shown — not the unreachable point the pointer got to.
    func testDraggingUpStoresTheHeightTheUserSees() {
        let held = layout(1314, tracks: 900, floor: 0.7)      // floor 920, auto 360
        let f = drag(held, by: -800)
        let after = layout(1314, tracks: 900, floor: f)
        XCTAssertEqual(after.playerHeight, max(EditorStageLayout.minPlayerHeight, held.autoPlayerHeight),
                       accuracy: 1)
        XCTAssertEqual(after.tracksViewportHeight, 900, accuracy: 1)
    }

    // MARK: Lanes added while editing

    /// The user's complaint, literally: "the more the tracks fill up, the
    /// smaller the video gets". Fitted around the tracks as they were when
    /// the project opened, the player holds its size however many lanes are
    /// added — the tracks scroll instead — on a tall display as on a laptop.
    func testAddingLanesWhileEditingNeverShrinksTheVideo() {
        for available: CGFloat in [659, 1314] {
            let opened: CGFloat = 464                         // six bars, one lane each
            let before = layout(available, tracks: opened, fit: opened)
            for lanes in 1...40 {
                let now = layout(available, tracks: opened + CGFloat(lanes) * 29, fit: opened)
                XCTAssertEqual(now.playerHeight, before.playerHeight,
                               "video shrank at \(lanes) added lanes in a \(available)-pt column")
                XCTAssertEqual(now.playerHeight + now.tracksViewportHeight + now.chromeHeight, available,
                               accuracy: 0.001)
            }
        }
    }

    /// Lanes removed hand their room back: the fit follows the tracks DOWN,
    /// so the video grows into space that would otherwise sit empty.
    func testRemovedLanesHandTheirRoomBack() {
        let busy = layout(1314, tracks: 700, fit: 700)
        let quiet = layout(1314, tracks: 400, fit: 400)
        XCTAssertGreaterThan(quiet.playerHeight, busy.playerHeight)
        XCTAssertFalse(quiet.tracksScroll)
    }

    /// A fit taller than the tracks (stale) is never trusted: the player
    /// can't push the tracks into a scroll they don't need.
    func testAStaleFitNeverExceedsTheTracks() {
        let l = layout(1314, tracks: 300, fit: 900)
        XCTAssertEqual(l, layout(1314, tracks: 300, fit: 300))
    }

    /// The floor can't be dragged out of its range, either way.
    func testDragClampsToTheFractionRange() {
        let l = layout(700, tracks: 600)
        XCTAssertEqual(drag(l, by: -5000),
                       EditorStageLayout.floorFractionRange.lowerBound)
        XCTAssertLessThanOrEqual(drag(l, by: 5000),
                                 EditorStageLayout.floorFractionRange.upperBound)
    }

    /// Double-click resets to the default; a corrupted stored value can't
    /// break the layout — non-finite falls back to the default, the rest is
    /// clamped.
    func testResetAndStoredValueSanitising() {
        XCTAssertEqual(EditorStageLayout.clampedFraction(EditorStageLayout.defaultFloorFraction),
                       EditorStageLayout.defaultFloorFraction)
        XCTAssertEqual(EditorStageLayout.clampedFraction(.nan), EditorStageLayout.defaultFloorFraction)
        XCTAssertEqual(EditorStageLayout.clampedFraction(.infinity), EditorStageLayout.defaultFloorFraction)
        XCTAssertEqual(EditorStageLayout.clampedFraction(-1), EditorStageLayout.floorFractionRange.lowerBound)
        XCTAssertEqual(EditorStageLayout.clampedFraction(7), EditorStageLayout.floorFractionRange.upperBound)
        XCTAssertEqual(layout(700, tracks: 900, floor: 7).floorFraction,
                       EditorStageLayout.floorFractionRange.upperBound)

        let dragged = layout(700, tracks: 900, floor: 0.7)
        let reset = layout(700, tracks: 900, floor: EditorStageLayout.defaultFloorFraction)
        XCTAssertNotEqual(dragged.playerHeight, reset.playerHeight)
        XCTAssertEqual(reset, layout(700, tracks: 900))
    }

    // MARK: The real scroller, laid out

    /// The measurement loop end to end, in a real (offscreen) window: the
    /// tracks' height has to come OUT of the ScrollView for the layout to work
    /// at all (were it lost, the estimate would stick, or a 0 would let the
    /// player swallow the column), and the column has to settle rather than
    /// ping-pong. Few rows → the player auto-fits over them; many rows → the
    /// player stays at the floor and the scroller keeps the rest.
    @MainActor
    func testScrollerReportsTracksHeightAndTheColumnSettles() throws {
        let few = try settle(rows: 5)
        XCTAssertEqual(few.measured, 5 * 40 + 4 * 12, accuracy: 0.5, "tracks' height not reported")
        XCTAssertEqual(few.layout.playerHeight, 700 - chrome - few.measured, accuracy: 1)
        XCTAssertFalse(few.layout.tracksScroll)

        let many = try settle(rows: 20)
        XCTAssertEqual(many.measured, 20 * 40 + 19 * 12, accuracy: 0.5)
        XCTAssertEqual(many.layout.playerHeight, (0.52 * 700).rounded(), accuracy: 0.5,
                       "player squeezed by the extra rows")
        XCTAssertTrue(many.layout.tracksScroll)
    }

    @MainActor
    private func settle(rows: Int) throws -> (measured: CGFloat, layout: EditorStageLayout) {
        let probe = StageProbe()
        let host = NSHostingView(rootView: StageHarness(rows: rows, probe: probe))
        host.frame = NSRect(x: 0, y: 0, width: 800, height: 700)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.contentView = host
        window.orderOut(nil)
        func pump(_ passes: Int) {
            for _ in 0..<passes {
                host.layoutSubtreeIfNeeded()
                RunLoop.main.run(until: Date().addingTimeInterval(0.03))
            }
        }
        // The measurement lands on a later update pass — give it a few.
        pump(10)
        guard let last = probe.layouts.last else { throw XCTSkip("SwiftUI never laid out offscreen") }
        // Settled: more passes produce nothing new…
        let settledAt = probe.layouts.count
        pump(5)
        XCTAssertTrue(probe.layouts.dropFirst(settledAt).allSatisfy { $0 == last },
                      "column still changing: \(probe.layouts.map(\.playerHeight))")
        // …and it got there directly (estimate → measured), not by oscillating.
        let distinct = probe.layouts.reduce(into: [EditorStageLayout]()) { acc, l in
            if acc.last != l { acc.append(l) }
        }
        XCTAssertLessThanOrEqual(distinct.count, 2, "column oscillated: \(distinct.map(\.playerHeight))")
        return (last.tracksContentHeight, last)
    }

    // MARK: Full-screen key routing

    private func key(_ code: UInt16, _ chars: String? = nil,
                     _ mods: NSEvent.ModifierFlags = []) -> FullscreenPreviewCommand? {
        FullscreenPreviewCommand.command(keyCode: code, characters: chars, modifiers: mods)
    }

    /// Space plays/pauses (the editor's play-button shortcut doesn't fire in
    /// the full-screen window); Esc and F leave; arrows step; Home/End jump.
    func testFullscreenKeysMapToPreviewCommands() {
        XCTAssertEqual(key(49, " "), .togglePlayback)
        XCTAssertEqual(key(53), .exit)
        XCTAssertEqual(key(3, "f"), .exit)
        XCTAssertEqual(key(3, "F", .shift), .exit)
        XCTAssertEqual(key(123, nil, [.function, .numericPad]), .step(-1))
        XCTAssertEqual(key(124, nil, [.function, .numericPad]), .step(1))
        XCTAssertEqual(key(115, nil, .function), .toStart)
        XCTAssertEqual(key(119, nil, .function), .toEnd)
    }

    /// Editor verbs are swallowed, not passed on: Delete would remove a
    /// timeline item you can't see, S would split behind the window.
    func testFullscreenSwallowsEditorVerbs() {
        XCTAssertEqual(key(51), .ignore)       // Backspace
        XCTAssertEqual(key(117), .ignore)      // forward Delete
        XCTAssertEqual(key(1, "s"), .ignore)
        XCTAssertEqual(key(53, nil, .option), .ignore)
    }

    /// Anything with ⌘ passes through untouched, so menu shortcuts keep working.
    func testFullscreenPassesCommandKeysThrough() {
        XCTAssertNil(key(3, "f", .command))
        XCTAssertNil(key(3, "f", [.command, .control]))
        XCTAssertNil(key(12, "q", .command))
        XCTAssertNil(key(49, " ", .command))
    }

    /// A held key's auto-repeats must not undo its own first press: Esc/F
    /// arriving again mid-zoom would bounce the preview straight back out,
    /// Space would flicker playback. Stepping keeps repeating, so holding →
    /// still scrubs.
    func testToggleCommandsIgnoreKeyRepeats() {
        XCTAssertTrue(FullscreenPreviewCommand.exit.ignoresRepeats)
        XCTAssertTrue(FullscreenPreviewCommand.togglePlayback.ignoresRepeats)
        XCTAssertFalse(FullscreenPreviewCommand.step(1).ignoresRepeats)
        XCTAssertFalse(FullscreenPreviewCommand.step(-1).ignoresRepeats)
        XCTAssertFalse(FullscreenPreviewCommand.toStart.ignoresRepeats)
        XCTAssertFalse(FullscreenPreviewCommand.toEnd.ignoresRepeats)
    }

    /// Only a plain F opens the preview. fn/Globe-F is macOS's own "Enter Full
    /// Screen" for the editor window and must reach it; ⌘/⌥/⌃ chords belong to
    /// menus; Shift-F is not the documented key.
    func testOnlyAPlainFOpensThePreview() {
        XCTAssertTrue(FullscreenPreviewCommand.opensPreview(characters: "f", modifiers: []))
        // Caps Lock alone doesn't change what was meant.
        XCTAssertTrue(FullscreenPreviewCommand.opensPreview(characters: "f", modifiers: .capsLock))
        XCTAssertTrue(FullscreenPreviewCommand.opensPreview(characters: "F", modifiers: .capsLock))
        XCTAssertFalse(FullscreenPreviewCommand.opensPreview(characters: "f", modifiers: .function))
        XCTAssertFalse(FullscreenPreviewCommand.opensPreview(characters: "f", modifiers: .command))
        XCTAssertFalse(FullscreenPreviewCommand.opensPreview(characters: "f", modifiers: [.command, .control]))
        XCTAssertFalse(FullscreenPreviewCommand.opensPreview(characters: "f", modifiers: .option))
        XCTAssertFalse(FullscreenPreviewCommand.opensPreview(characters: "F", modifiers: .shift))
        XCTAssertFalse(FullscreenPreviewCommand.opensPreview(characters: "s", modifiers: []))
        XCTAssertFalse(FullscreenPreviewCommand.opensPreview(characters: nil, modifiers: []))
    }
}

/// Records every layout the harness computes (a reference, not state, so
/// recording never triggers another pass).
@MainActor
private final class StageProbe {
    var layouts: [EditorStageLayout] = []
}

/// The editor's column with the real scroller and stand-in tracks: rows 40 pt
/// tall, 12 pt apart, like the timeline bars.
private struct StageHarness: View {
    let rows: Int
    let probe: StageProbe
    @State private var tracksHeight = EditorStageLayout.estimatedTracksHeight

    var body: some View {
        GeometryReader { geo in
            let layout = EditorStageLayout(availableHeight: geo.size.height,
                                           tracksContentHeight: tracksHeight)
            let _ = probe.layouts.append(layout)
            VStack(spacing: 0) {
                Color.black.frame(height: layout.playerHeight)
                Color.gray.frame(height: EditorStageLayout.transportRowHeight)
                    .padding(.top, EditorStageLayout.stageGap)
                Color.clear.frame(height: EditorStageLayout.splitterRowHeight)
                EditorTracksScroller(contentHeight: $tracksHeight) {
                    VStack(spacing: 12) {
                        ForEach(0..<rows, id: \.self) { _ in Color.blue.frame(height: 40) }
                    }
                }
                .frame(height: layout.tracksViewportHeight)
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .top)
        }
    }
}

/// The fit the stage sizes the video around, as editing goes on — and a
/// splitter drag starting from a stage that fit is holding up.
final class StageFitTests: XCTestCase {

    func testFitFollowsTheProjectLifecycle() {
        var fit = StageFit()
        XCTAssertNil(fit.height, "a loading project fits the tracks as they are")
        fit.previewDidLand(tracks: 464)
        XCTAssertEqual(fit.height, 464)
        fit.tracksMeasured(700)                       // lanes added: the video keeps its size
        XCTAssertEqual(fit.height, 464)
        fit.tracksMeasured(460)                       // a header twitch: ignored
        XCTAssertEqual(fit.height, 464)
        fit.tracksMeasured(435)                       // a lane removed: room handed back
        XCTAssertEqual(fit.height, 435)
        fit.userSized(tracks: 700)                    // the splitter: fit to the tracks as they are
        XCTAssertEqual(fit.height, 700)
        fit.projectWillLoad()
        XCTAssertNil(fit.height)
    }

    /// Lanes were added since the project opened, so the fit holds the player
    /// above its floor. Touching the splitter re-fits to the current tracks —
    /// the player must follow the pointer, never drop by the difference.
    func testTouchingTheSplitterOnAFitHeldStageNeverJumps() {
        let held = EditorStageLayout(availableHeight: 1314, tracksContentHeight: 700, fitTracksHeight: 464)
        XCTAssertEqual(held.playerHeight, 796)
        for dy: CGFloat in [-0.4, -0.2, 0, 0.3, 12, -40] {
            let f = held.floorFraction(draggingFrom: held.playerHeight, by: dy,
                                       startFloorFraction: held.floorFraction)
            let after = EditorStageLayout(availableHeight: 1314, tracksContentHeight: 700,
                                          fitTracksHeight: 700, floorFraction: f)
            XCTAssertEqual(after.playerHeight, held.playerHeight + dy, accuracy: 1, "dy \(dy)")
        }
    }

    /// A quiet stage (every track shown) keeps its floor through any drag
    /// that moves nothing — up or not at all.
    func testANoOpDragOnAQuietStageKeepsTheFloor() {
        let quiet = EditorStageLayout(availableHeight: 1314, tracksContentHeight: 464)
        for dy: CGFloat in [0, -0.3, -50, -700] {
            XCTAssertEqual(quiet.floorFraction(draggingFrom: quiet.playerHeight, by: dy,
                                               startFloorFraction: quiet.floorFraction),
                           quiet.floorFraction, "dy \(dy)")
        }
    }
}
