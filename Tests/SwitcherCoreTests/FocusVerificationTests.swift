import XCTest
import SwitcherCore

final class FocusVerificationTests: XCTestCase {
    func testSameAppStillFocusedOnOldWindowGetsOneRepairThenConfirmsTarget() {
        var verification = FocusVerification(selected: 42, canRepair: true)
        XCTAssertEqual(verification.observe(41, isCurrent: true, isAppFrontmost: true), .repair)
        XCTAssertEqual(verification.observe(42, isCurrent: true, isAppFrontmost: true), .confirm)
    }

    func testLateResultsCannotConfirmOldSwitchOrDispatchItsRepair() {
        var verification = FocusVerification(selected: 42, canRepair: true)
        XCTAssertEqual(verification.observe(42, isCurrent: false, isAppFrontmost: true), .discard)
        XCTAssertEqual(verification.observe(41, isCurrent: false, isAppFrontmost: true), .discard)
    }

    func testFailedRepairDoesNotConfirmOrRaiseAgain() {
        var verification = FocusVerification(selected: 42, canRepair: true)
        XCTAssertEqual(verification.observe(nil, isCurrent: true, isAppFrontmost: true), .repair)
        XCTAssertEqual(verification.observe(41, isCurrent: true, isAppFrontmost: true), .unconfirmed)
    }

    func testAnotherFrontmostAppPreventsConfirmationAndRepair() {
        var verification = FocusVerification(selected: 42, canRepair: true)
        XCTAssertEqual(verification.observe(41, isCurrent: true, isAppFrontmost: false), .retry)
        XCTAssertEqual(verification.observe(42, isCurrent: true, isAppFrontmost: false), .unconfirmed)
    }

    func testNormalPathDoesNotRaiseAfterAnUncertainRead() {
        var verification = FocusVerification(selected: 42, canRepair: false)
        XCTAssertEqual(verification.observe(nil, isCurrent: true, isAppFrontmost: true), .retry)
        XCTAssertEqual(verification.observe(42, isCurrent: true, isAppFrontmost: true), .confirm)
    }
}
