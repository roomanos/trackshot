import XCTest
@testable import TrackShot

/// The undo contract the editor's settings controls rely on: every control
/// (sliders via `valueSlider`, toggles via `settingsToggle`) checkpoints with
/// `beginTimelineEdit()` BEFORE mutating `settings`. These tests pin the two
/// failure modes that shipped when toggles skipped the checkpoint: the flip
/// folding into the previous edit's undo step, and a stale redo branch
/// surviving the flip.
@MainActor
final class EditorUndoTests: XCTestCase {

    /// Flip with a checkpoint (what `settingsToggle` does) → ⌘Z reverts the
    /// flip, ⌘⇧Z re-applies it.
    func testCheckpointedToggleFlipIsUndoableAndRedoable() {
        let model = EditorModel()
        let original = model.settings.hideCursor

        model.beginTimelineEdit()
        model.settings.hideCursor = !original
        XCTAssertTrue(model.canUndo)

        model.undo()
        XCTAssertEqual(model.settings.hideCursor, original)
        XCTAssertTrue(model.canRedo)

        model.redo()
        XCTAssertEqual(model.settings.hideCursor, !original)
    }

    /// A toggle flip is its own undo step: after a slider-style edit, one ⌘Z
    /// reverts only the flip, the next reverts the earlier edit.
    func testToggleFlipDoesNotFoldIntoPreviousEdit() {
        let model = EditorModel()
        let originalPadding = model.settings.paddingFraction
        let originalRipples = model.settings.clickRipples

        model.beginTimelineEdit()               // slider drag starts…
        model.settings.paddingFraction = 0.12   // …and lands

        model.beginTimelineEdit()               // toggle flips
        model.settings.clickRipples = !originalRipples

        model.undo()
        XCTAssertEqual(model.settings.clickRipples, originalRipples)
        XCTAssertEqual(model.settings.paddingFraction, 0.12,
                       "first ⌘Z must revert only the toggle, not the slider edit")

        model.undo()
        XCTAssertEqual(model.settings.paddingFraction, originalPadding)
    }

    /// A flip after ⌘Z invalidates the redo branch — ⌘⇧Z must not re-apply
    /// the stale state on top of the fresh flip.
    func testToggleFlipClearsRedoBranch() {
        let model = EditorModel()

        model.beginTimelineEdit()
        model.settings.paddingFraction = 0.12
        model.undo()
        XCTAssertTrue(model.canRedo)

        model.beginTimelineEdit()               // new edit while redo is live
        model.settings.clickSound.toggle()
        XCTAssertFalse(model.canRedo, "a new edit must clear the redo branch")
    }
}
