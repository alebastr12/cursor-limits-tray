import XCTest
@testable import CursorLimitsTray

final class QwenUsageClientTests: XCTestCase {
    func testCombinesPlusAndTokenPlanRows() {
        let plus = QwenPlusResult(
            rows: QwenPlusUsageClient.rows(plan: "Plus", tokens: 1_000_000),
            plan: "Plus",
            error: nil,
            authFailure: false,
            configured: true
        )
        let cloud = QwenCloudUsageClient.Result(
            rows: [LimitRow(id: "qwen-tp-week", title: "week", detail: "", percentUsed: 5,
                            remainingLabel: nil, resetLabel: nil)],
            plan: "lite",
            error: nil,
            authFailure: false
        )
        let snapshot = QwenUsageClient.combine(plus: plus, cloud: cloud)
        XCTAssertEqual(snapshot.rows.count, 3)
        XCTAssertEqual(snapshot.status, "Qwen Plus · Token Plan lite")
        XCTAssertNil(snapshot.error)
        XCTAssertTrue(snapshot.informationalRowsAreLive)
    }

    func testFailingSourceDoesNotBlankTheWorkingOne() {
        let plus = QwenPlusResult(
            rows: QwenPlusUsageClient.rows(plan: "Plus", tokens: 1_000_000),
            plan: "Plus",
            error: nil,
            authFailure: false,
            configured: true
        )
        let cloud = QwenCloudUsageClient.Result(
            rows: [], plan: nil, error: "Cookie expired", authFailure: true
        )
        let snapshot = QwenUsageClient.combine(plus: plus, cloud: cloud)
        XCTAssertEqual(snapshot.rows.count, 2)
        XCTAssertNil(snapshot.error)
        XCTAssertTrue(snapshot.status.contains("Cookie expired"))
    }

    func testNoSourcesConfiguredIsEmpty() {
        let plus = QwenPlusResult(
            rows: [], plan: nil, error: nil, authFailure: false, configured: false
        )
        let snapshot = QwenUsageClient.combine(plus: plus, cloud: nil)
        XCTAssertTrue(snapshot.rows.isEmpty)
        XCTAssertNil(snapshot.error)
        XCTAssertEqual(snapshot.status, "")
    }

    func testWebWeeklyRowIsIncluded() {
        let plus = QwenPlusResult(
            rows: QwenPlusUsageClient.rows(plan: "Plus", tokens: 1_000_000),
            plan: "Plus", error: nil, authFailure: false, configured: true
        )
        let web = QwenWebResult(
            usage: QwenWebUsage(remainingPercent: 18, resetAt: Date(), memberType: "plus"),
            error: nil, authFailure: false, configured: true
        )
        let snapshot = QwenUsageClient.combine(plus: plus, cloud: nil, web: web)
        XCTAssertTrue(snapshot.rows.contains { $0.id == "qwen-web-week" })
        XCTAssertTrue(snapshot.status.contains(L10n.tr("settings.qwen_web_source")))
        XCTAssertNil(snapshot.error)
    }

    func testTransientFailureReturnsNilSnapshotToKeepStaleRows() {
        let plus = QwenPlusResult(
            rows: [], plan: nil, error: "network", authFailure: false, configured: true
        )
        let outcome = QwenUsageClient.outcome(plus: plus, cloud: nil)
        XCTAssertNil(outcome.snapshot)
        XCTAssertEqual(outcome.message, "network")
        XCTAssertFalse(outcome.authFailure)
    }

    func testBothSourcesFailingSetsError() {
        let plus = QwenPlusResult(
            rows: [], plan: nil, error: "auth", authFailure: true, configured: true
        )
        let snapshot = QwenUsageClient.combine(plus: plus, cloud: nil)
        XCTAssertTrue(snapshot.rows.isEmpty)
        XCTAssertEqual(snapshot.error, "auth")
    }
}
