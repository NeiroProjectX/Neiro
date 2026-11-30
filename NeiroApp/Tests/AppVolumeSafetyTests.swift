import XCTest
@testable import Neiro

final class AppVolumeSafetyTests: XCTestCase {
    func testPositiveGainRequiresSessionConfirmation() {
        var safety = AppVolumeSafety()
        XCTAssertFalse(safety.requiresConfirmation(gainDB: -24))
        XCTAssertFalse(safety.requiresConfirmation(gainDB: 0))
        XCTAssertTrue(safety.requiresConfirmation(gainDB: 0.5))
        XCTAssertTrue(safety.requiresConfirmation(gainDB: 12))
        safety.confirmPositiveGain()
        XCTAssertFalse(safety.requiresConfirmation(gainDB: 12))
        XCTAssertTrue(AppVolumeSafety().requiresConfirmation(gainDB: 0.5))
    }

    func testNonfiniteGainIsNotConsentEligible() {
        let safety = AppVolumeSafety()
        XCTAssertFalse(safety.requiresConfirmation(gainDB: .nan))
        XCTAssertFalse(safety.requiresConfirmation(gainDB: .infinity))
        XCTAssertFalse(safety.requiresConfirmation(gainDB: -.infinity))
    }
}
