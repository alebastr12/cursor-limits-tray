import XCTest
@testable import CursorLimitsTray

final class QwenCloudTests: XCTestCase {
    func testFormEncodingPreservesReservedCharacters() {
        let data = QwenCloudUsageClient.formEncode([
            ("sec_token", "a+b/c% d"), ("params", #"{"X":"1+2"}"#)
        ])
        let body = String(data: data, encoding: .utf8)!
        XCTAssertTrue(body.contains("sec_token=a%2Bb%2Fc%25%20d"))
        XCTAssertTrue(body.contains("params=%7B%22X%22%3A%221%2B2%22%7D"))
    }

    func testParsesNestedStringifiedUsage() {
        let inner = #"{"per5HourPercentage":0.25,"per5HourResetTime":1800000000000,"per1WeekPercentage":0.5,"per1WeekResetTime":1800604800000}"#
        let envelope: [String: Any] = ["data": ["DataV2": ["data": inner]]]
        let parsed = QwenCloudUsageClient.parseUsage(envelope, now: Date(timeIntervalSince1970: 100))
        XCTAssertEqual(parsed.rows.map(\.percentUsed), [25, 50])
        XCTAssertEqual(parsed.rows.map(\.id), ["qwen-tp-5h", "qwen-tp-week"])
        XCTAssertNotNil(parsed.rows[0].resetLabel)
    }

    func testMonthlyOnly() {
        let parsed = QwenCloudUsageClient.parseUsage(
            ["data": ["per1MonthPercentage": 0.1, "per1MonthResetTime": 1800000000000]],
            now: Date(timeIntervalSince1970: 100))
        XCTAssertEqual(parsed.rows.map(\.percentUsed), [10])
        XCTAssertEqual(parsed.rows.map(\.id), ["qwen-tp-month"])
    }

    func testPercentAlreadyInPercentIsNotMultiplied() {
        let parsed = QwenCloudUsageClient.parseUsage(
            ["per5HourPercentage": 42],
            now: Date(timeIntervalSince1970: 100))
        XCTAssertEqual(parsed.rows.first?.percentUsed, 42)
    }

    func testExtractsSecTokenFromHTML() {
        XCTAssertEqual(QwenCloudUsageClient.secToken(fromHTML: #"window.x={"secToken":"abc"}"#), "abc")
        XCTAssertEqual(QwenCloudUsageClient.secToken(fromHTML: #"sec_token = 'xyz'"#), "xyz")
    }

    func testLoginPageDetection() {
        XCTAssertTrue(QwenCloudUsageClient.isLoginPage("<script src=\"https://passport.alibabacloud.com/x\"></script>"))
        XCTAssertTrue(QwenCloudUsageClient.isLoginPage("<form><input type=password> login sign in</form>"))
        XCTAssertFalse(QwenCloudUsageClient.isLoginPage("<html><body>token plan</body></html>"))
    }

    func testEmptyUsageHasError() {
        let result = QwenCloudUsageClient.parseUsage([:], now: Date())
        XCTAssertTrue(result.rows.isEmpty)
        XCTAssertEqual(result.error, L10n.tr("error.qwen_tp_no_windows"))
    }
}
