import XCTest
import WebKit
@testable import CursorLimitsTray

final class QwenWebApiTests: XCTestCase {
    override func setUp() {
        super.setUp()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        HTTPClient.sessionOverride = URLSession(configuration: config)
    }

    override func tearDown() {
        HTTPClient.sessionOverride = nil
        MockURLProtocol.handler = nil
        super.tearDown()
    }

    private func refreshCookie() -> HTTPCookie {
        HTTPCookie(properties: [
            .name: "refresh_token", .value: "old-token", .domain: ".qwen.ai",
            .path: "/", .secure: "TRUE"
        ])!
    }

    func testRefreshThenUsageRotatesCookie() async throws {
        var refreshRequest: URLRequest?
        var usageRequest: URLRequest?
        MockURLProtocol.handler = { request in
            let host = request.url?.host ?? ""
            if host == "auth.qwen.ai" {
                refreshRequest = request
                return (200, self.json([
                    "success": true,
                    "data": [
                        "access_token": "access-token",
                        "refresh_token": "new-token",
                        "email": "a@b.c"
                    ]
                ]))
            }
            usageRequest = request
            return (200, self.json([
                "success": true,
                "data": [
                    "remainingPercent": 67,
                    "resetAt": 1_796_581_196_000.0,
                    "memberType": "plus"
                ]
            ]))
        }

        let result = await QwenWebApi.fetch(cookies: [refreshCookie()])
        XCTAssertEqual(result.usage?.remainingPercent, 67)
        XCTAssertNil(result.error)
        XCTAssertFalse(result.authFailure)
        XCTAssertEqual(result.cookies.first(where: { $0.name == "refresh_token" })?.value, "new-token")

        XCTAssertTrue(refreshRequest?.value(forHTTPHeaderField: "Cookie")?.contains("refresh_token=old-token") == true)
        XCTAssertEqual(refreshRequest?.value(forHTTPHeaderField: "Origin"), "https://chat.qwen.ai")
        XCTAssertEqual(refreshRequest?.value(forHTTPHeaderField: "x-request-origin"), "https://chat.qwen.ai")
        XCTAssertEqual(usageRequest?.value(forHTTPHeaderField: "Authorization"), "Bearer access-token")
    }

    func testRefreshUnauthorizedIsAuthFailure() async {
        MockURLProtocol.handler = { _ in (401, Data()) }
        let result = await QwenWebApi.fetch(cookies: [refreshCookie()])
        XCTAssertNil(result.usage)
        XCTAssertTrue(result.authFailure)
        XCTAssertEqual(result.error, L10n.tr("error.qwen_web_login"))
    }

    func testUsageServerErrorIsTransient() async {
        MockURLProtocol.handler = { request in
            if request.url?.host == "auth.qwen.ai" {
                return (200, self.json([
                    "success": true,
                    "data": ["access_token": "access-token", "refresh_token": "new-token"]
                ]))
            }
            return (500, Data())
        }
        let result = await QwenWebApi.fetch(cookies: [refreshCookie()])
        XCTAssertNil(result.usage)
        XCTAssertFalse(result.authFailure)
        XCTAssertEqual(result.error, L10n.tr("error.qwen_web_network"))
    }

    private func json(_ object: Any) -> Data {
        try! JSONSerialization.data(withJSONObject: object)
    }
}
