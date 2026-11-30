import XCTest
@testable import Neiro

final class TagSubmissionStateTests: XCTestCase {
    func testFirstSubmissionCannotRunUntilRulesAreConfirmedAndCannotReenter() {
        var state = TagSubmissionState()
        var requests = 0
        if state.request(rulesConfirmed: false) { requests += 1 }
        XCTAssertTrue(state.isConfirming)
        XCTAssertEqual(requests, 0)
        if state.confirmRules() { requests += 1 }
        if state.confirmRules() { requests += 1 }
        if state.request(rulesConfirmed: true) { requests += 1 }
        XCTAssertEqual(requests, 1)
        XCTAssertTrue(state.isSubmitting)
        XCTAssertFalse(state.isConfirming, "提交期间回列表展示 spinner，不停留在规则卡")
    }

    func testConfirmationFailureReturnsToVisibleErrorAndRetryUsesConfirmedRules() {
        var state = TagSubmissionState()
        XCTAssertFalse(state.request(rulesConfirmed: false))
        XCTAssertTrue(state.confirmRules())
        state.fail("网络连接失败")
        XCTAssertEqual(state.phase, .picking)
        XCTAssertEqual(state.errorMessage, "网络连接失败")
        XCTAssertFalse(state.isSubmitting)
        XCTAssertTrue(state.request(rulesConfirmed: true))
        XCTAssertFalse(state.isConfirming)
        XCTAssertNil(state.errorMessage)
    }

    func testCancellingRulesDoesNotConfirmOrSubmit() {
        var state = TagSubmissionState()
        XCTAssertFalse(state.request(rulesConfirmed: false))
        state.cancelConfirmation()
        XCTAssertFalse(state.confirmRules())
        XCTAssertFalse(state.isSubmitting)
        XCTAssertFalse(state.request(rulesConfirmed: false))
        XCTAssertTrue(state.isConfirming)
    }

    func testIdentityInvalidationRejectsLateCompletionState() {
        var state = TagSubmissionState()
        XCTAssertTrue(state.request(rulesConfirmed: true))
        state.invalidate()
        state.fail("旧请求错误")
        XCTAssertEqual(state.phase, .picking)
        XCTAssertNil(state.errorMessage)
        XCTAssertFalse(state.isSubmitting)
    }
}
