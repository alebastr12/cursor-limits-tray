import XCTest
import WebKit
@testable import CursorLimitsTray

final class QwenWebTests: XCTestCase {
    func testParsesAgentUsage() throws {
        let object: [String: Any] = [
            "success": true,
            "data": [
                "remainingPercent": 18,
                "resetAt": 1_796_489_287_000.0,
                "memberType": "plus"
            ]
        ]
        let usage = QwenWebUsageParser.parse(object)
        XCTAssertEqual(usage?.remainingPercent, 18)
        XCTAssertEqual(usage?.memberType, "plus")
        XCTAssertEqual(try XCTUnwrap(usage?.resetAt).timeIntervalSince1970, 1_796_489_287, accuracy: 0.01)
    }

    func testWeeklyRowUsesUsedPercent() {
        let usage = QwenWebUsage(remainingPercent: 18, resetAt: Date(), memberType: "plus")
        let row = QwenWebUsageParser.row(usage)
        XCTAssertEqual(row.id, "qwen-web-week")
        XCTAssertEqual(row.percentUsed, 82)
        XCTAssertEqual(row.remainingLabel, L10n.remainingPercent(18))
    }

    func testCookieCodecRoundTrip() throws {
        let cookie = try XCTUnwrap(HTTPCookie(properties: [
            .name: "session", .value: "abc", .domain: ".qwen.ai", .path: "/",
            .secure: "TRUE", .expires: Date(timeIntervalSince1970: 1_800_000_000)
        ]))
        let json = try XCTUnwrap(QwenCookieCodec.encode([cookie]))
        let decoded = QwenCookieCodec.decode(json)
        XCTAssertEqual(decoded.count, 1)
        XCTAssertEqual(decoded[0].name, "session")
        XCTAssertEqual(decoded[0].value, "abc")
        XCTAssertEqual(decoded[0].domain, ".qwen.ai")
        XCTAssertEqual(try XCTUnwrap(decoded[0].expiresDate).timeIntervalSince1970, 1_800_000_000, accuracy: 1)
    }

    func testManualCookieHeaderParsesAllPairs() {
        let cookies = QwenCookieCodec.parseHeader("a=1; b=2; c=a=b")
        XCTAssertEqual(cookies.count, 3)
        XCTAssertEqual(cookies.map(\.name).sorted(), ["a", "b", "c"])
        XCTAssertEqual(cookies.first(where: { $0.name == "c" })?.value, "a=b")
        XCTAssertTrue(cookies.allSatisfy { $0.domain == ".qwen.ai" })
    }
}
