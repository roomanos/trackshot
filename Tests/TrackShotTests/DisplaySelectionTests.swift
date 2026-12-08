import XCTest
@testable import TrackShot

/// Which display gets recorded on a multi-monitor setup. The regression this
/// pins: the app silently recorded `displays.first` (the main display) even
/// when the user had picked another monitor in a previous launch.
final class DisplaySelectionTests: XCTestCase {

    private let big = DisplayInfo(id: 1, name: "Studio Display", width: 5120, height: 2880)
    private let small = DisplayInfo(id: 2, name: "DELL U2412M", width: 1920, height: 1200)

    func testCurrentSelectionSurvivesRefresh() {
        XCTAssertEqual(CaptureEngine.resolveSelection(
            current: 2, savedID: 1, savedName: "Studio Display",
            displays: [big, small]), 2)
    }

    func testSavedIDRestoredAcrossLaunches() {
        XCTAssertEqual(CaptureEngine.resolveSelection(
            current: nil, savedID: 2, savedName: "DELL U2412M",
            displays: [big, small]), 2)
    }

    /// Display IDs can change across reboots/replug — the name is the fallback.
    func testSavedNameRestoredWhenIDChanged() {
        XCTAssertEqual(CaptureEngine.resolveSelection(
            current: nil, savedID: 7, savedName: "DELL U2412M",
            displays: [big, small]), 2)
    }

    func testUnpluggedSelectionFallsBackToFirst() {
        XCTAssertEqual(CaptureEngine.resolveSelection(
            current: 2, savedID: 2, savedName: "DELL U2412M",
            displays: [big]), 1)
    }

    func testNoSavedChoiceDefaultsToFirst() {
        XCTAssertEqual(CaptureEngine.resolveSelection(
            current: nil, savedID: nil, savedName: nil,
            displays: [big, small]), 1)
    }

    func testNoDisplaysReturnsNil() {
        XCTAssertNil(CaptureEngine.resolveSelection(
            current: 1, savedID: 1, savedName: "Studio Display", displays: []))
    }
}
