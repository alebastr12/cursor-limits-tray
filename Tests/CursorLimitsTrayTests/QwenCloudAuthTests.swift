import XCTest
@testable import CursorLimitsTray

final class QwenCloudAuthTests: XCTestCase {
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

    func testLoginPageIsAuthFailure() async {
        MockURLProtocol.handler = { _ in
            (200, Data("<script src=\"https://passport.alibabacloud.com/x\"></script>".utf8))
        }
        let result = await QwenCloudUsageClient.fetch(cookie: "a=b")
        XCTAssertTrue(result.authFailure)
        XCTAssertEqual(result.error, L10n.tr("error.qwen_tp_auth"))
    }

    func testUnauthorizedIsAuthFailure() async {
        MockURLProtocol.handler = { _ in (401, Data()) }
        let result = await QwenCloudUsageClient.fetch(cookie: "a=b")
        XCTAssertTrue(result.authFailure)
        XCTAssertEqual(result.error, L10n.tr("error.qwen_tp_auth"))
    }

    func testNestedNotLoggedInIsAuthFailure() async throws {
        MockURLProtocol.handler = { request in
            if request.url?.path.contains("billing") == true {
                return (200, Data("<script>window.secToken=\"abc\"</script>".utf8))
            }
            let nested = #"{"success":false,"errorCode":"NOT_LOGIN"}"#
            let body: [String: Any] = ["data": ["DataV2": ["data": nested]]]
            return (200, try! JSONSerialization.data(withJSONObject: body))
        }
        let result = await QwenCloudUsageClient.fetch(cookie: "a=b")
        XCTAssertTrue(result.authFailure)
        XCTAssertNotEqual(result.error, L10n.tr("error.qwen_tp_no_windows"))
    }

    func testNetworkFailureIsNotAuthFailure() async {
        MockURLProtocol.handler = { _ in (500, Data()) }
        let result = await QwenCloudUsageClient.fetch(cookie: "a=b")
        XCTAssertFalse(result.authFailure)
        XCTAssertEqual(result.error, L10n.tr("error.qwen_tp_network"))
    }

    func testEmptyCookieIsAuthFailure() async {
        let result = await QwenCloudUsageClient.fetch(cookie: "   ")
        XCTAssertTrue(result.authFailure)
        XCTAssertEqual(result.error, L10n.tr("error.qwen_tp_auth"))
    }

    func testImportedSessionUsesHostScopedCookies() async throws {
        var homeCookie: String?
        var gatewayCookie: String?
        MockURLProtocol.handler = { request in
            if request.url?.host == "home.qwencloud.com" {
                homeCookie = request.value(forHTTPHeaderField: "Cookie")
                return (200, Data("<script>window.secToken=\"abc\"</script>".utf8))
            }
            gatewayCookie = request.value(forHTTPHeaderField: "Cookie")
            let body: [String: Any] = ["data": [
                "per5HourPercentage": 0.25, "per5HourResetTime": 1_800_000_000_000,
                "specCode": "lite"
            ]]
            return (200, try! JSONSerialization.data(withJSONObject: body))
        }
        let cookies = [
            HTTPCookie(properties: [.name: "home", .value: "1", .domain: "home.qwencloud.com", .path: "/", .secure: "TRUE"])!,
            HTTPCookie(properties: [.name: "gateway", .value: "1", .domain: "cs-data.qwencloud.com", .path: "/", .secure: "TRUE"])!
        ]
        let result = await QwenCloudUsageClient.fetch(importedCookies: cookies)
        XCTAssertEqual(result.rows.map(\.id), ["qwen-tp-5h"])
        XCTAssertTrue(homeCookie?.contains("home=1") == true)
        XCTAssertFalse(homeCookie?.contains("gateway=1") == true)
        XCTAssertTrue(gatewayCookie?.contains("gateway=1") == true)
        XCTAssertFalse(gatewayCookie?.contains("home=1") == true)
    }

    func testImportedSessionWithoutCookiesIsAuthFailure() async {
        let result = await QwenCloudUsageClient.fetch(importedCookies: [])
        XCTAssertTrue(result.authFailure)
        XCTAssertEqual(result.error, L10n.tr("error.qwen_tp_auth"))
        XCTAssertTrue(result.rows.isEmpty)
    }
}
