import XCTest
@testable import TrackShot

/// The version comparator behind the in-app update prompt — dotted-numeric, so
/// "0.10.0" beats "0.9.0" (a plain string compare would get this wrong).
final class UpdateCheckerTests: XCTestCase {
    func testNewerVersions() {
        XCTAssertTrue(UpdateChecker.isNewer("0.4.1", than: "0.4.0"))
        XCTAssertTrue(UpdateChecker.isNewer("0.5.0", than: "0.4.9"))
        XCTAssertTrue(UpdateChecker.isNewer("0.10.0", than: "0.9.0"))   // numeric, not lexicographic
        XCTAssertTrue(UpdateChecker.isNewer("1.0.0", than: "0.9.9"))
        XCTAssertTrue(UpdateChecker.isNewer("0.4.1", than: "0.4"))      // 0.4 == 0.4.0
    }

    func testNotNewer() {
        XCTAssertFalse(UpdateChecker.isNewer("0.4.0", than: "0.4.0"))   // equal
        XCTAssertFalse(UpdateChecker.isNewer("0.3.0", than: "0.4.0"))   // older
        XCTAssertFalse(UpdateChecker.isNewer("0.9.0", than: "0.10.0"))  // numeric
        XCTAssertFalse(UpdateChecker.isNewer("0.4", than: "0.4.0"))     // 0.4 == 0.4.0
        XCTAssertFalse(UpdateChecker.isNewer("0.4.0", than: "0.4.1"))
    }
}
