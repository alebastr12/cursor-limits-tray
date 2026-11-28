import XCTest
@testable import CursorLimitsTray

final class QwenPlusTests: XCTestCase {
    func testPlanAndTokenRowsHaveNoPercent() {
        let rows = QwenPlusUsageClient.rows(plan: "Plus", tokens: 61_800_000)
        XCTAssertEqual(rows.map(\.id), ["qwen-plus-plan", "qwen-plus-week"])
        XCTAssertNil(rows[0].percentUsed)
        XCTAssertNil(rows[1].percentUsed)
        XCTAssertEqual(rows[0].remainingLabel, "Plus")
        XCTAssertEqual(rows[1].remainingLabel, "61.8M")
    }

    func testParsesUserInfo() {
        let info = QwenPlusUsageClient.parseUserInfo([
            "sub": "x", "name": "A", "email": "a@b.c", "member_type": "plus"
        ])
        XCTAssertEqual(info?.memberType, "plus")
        XCTAssertEqual(info?.email, "a@b.c")
        XCTAssertEqual(info?.name, "A")
    }

    func testMissingCredentialsIsNotAnError() async {
        let missing = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathComponent("subscription_credentials.json")
        let result = await QwenPlusUsageClient.fetch(
            now: Date(), force: true, credentialsURL: missing, projectsURL: missing)
        XCTAssertTrue(result.rows.isEmpty)
        XCTAssertFalse(result.configured)
        XCTAssertNil(result.error)
    }

    func testRowsAreInformationalNotPercentages() {
        let rows = QwenPlusUsageClient.rows(plan: "Pro", tokens: 500)
        XCTAssertEqual(rows.count, 2)
        XCTAssertTrue(rows.allSatisfy { $0.percentUsed == nil })
        XCTAssertEqual(rows[1].remainingLabel, "500")
    }
}
