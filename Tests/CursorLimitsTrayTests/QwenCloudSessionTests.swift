import XCTest
@testable import CursorLimitsTray

@MainActor
final class QwenCloudSessionTests: XCTestCase {
    private var tempDir: URL!

    override func setUp() {
        super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("qwencloud-session-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        FileSecretStore.directoryURLOverride = tempDir
        SessionSecrets.clearAll()
    }

    override func tearDown() {
        SessionSecrets.clearAll()
        FileSecretStore.directoryURLOverride = nil
        try? FileManager.default.removeItem(at: tempDir)
        super.tearDown()
    }

    private func cookie(_ name: String, _ value: String, domain: String, path: String = "/",
                        expires: Date? = nil) -> HTTPCookie {
        var props: [HTTPCookiePropertyKey: Any] = [
            .name: name, .value: value, .domain: domain, .path: path, .secure: "TRUE"
        ]
        if let expires { props[.expires] = expires }
        return HTTPCookie(properties: props)!
    }

    func testCookieHeaderScopesByHost() {
        let parent = cookie("parent", "p", domain: ".qwencloud.com")
        let home = cookie("home", "h", domain: "home.qwencloud.com")
        let gateway = cookie("gateway", "g", domain: "cs-data.qwencloud.com")
        let other = cookie("other", "x", domain: ".aliyun.com")
        let expired = cookie("old", "o", domain: ".qwencloud.com",
                             expires: Date(timeIntervalSince1970: 1))
        let cookies = [parent, home, gateway, other, expired]

        let homeHeader = QwenCloudCookieHeader.header(for: "home.qwencloud.com", cookies: cookies)
        let gatewayHeader = QwenCloudCookieHeader.header(for: "cs-data.qwencloud.com", cookies: cookies)

        XCTAssertTrue(homeHeader.contains("parent=p"))
        XCTAssertTrue(homeHeader.contains("home=h"))
        XCTAssertFalse(homeHeader.contains("gateway=g"))
        XCTAssertFalse(homeHeader.contains("other=x"))
        XCTAssertFalse(homeHeader.contains("old=o"))
        XCTAssertTrue(gatewayHeader.contains("parent=p"))
        XCTAssertTrue(gatewayHeader.contains("gateway=g"))
        XCTAssertFalse(gatewayHeader.contains("home=h"))
    }

    func testMostSpecificCookieWinsOnNameCollision() {
        let parent = cookie("session", "parent", domain: ".qwencloud.com")
        let home = cookie("session", "child", domain: "home.qwencloud.com")
        let header = QwenCloudCookieHeader.header(
            for: "home.qwencloud.com", cookies: [parent, home])
        XCTAssertEqual(header, "session=child")
    }

    func testSessionEncodeDecodeAndClearImported() {
        let original = cookie("session", "abc", domain: ".qwencloud.com")
        XCTAssertTrue(QwenCloudSession.store([original]))
        let decoded = QwenCloudSession.cookies()
        XCTAssertEqual(decoded.count, 1)
        XCTAssertEqual(decoded.first?.name, "session")
        XCTAssertEqual(decoded.first?.value, "abc")
        XCTAssertEqual(decoded.first?.domain, ".qwencloud.com")
        XCTAssertTrue(QwenCloudSession.hasImported)
        QwenCloudSession.clearImported()
        XCTAssertTrue(QwenCloudSession.cookies().isEmpty)
        XCTAssertFalse(QwenCloudSession.hasImported)
    }

    func testManualCookieWinsAndRemovalLeavesImportedSession() {
        let imported = cookie("session", "browser", domain: ".qwencloud.com")
        XCTAssertTrue(QwenCloudSession.store([imported]))
        SessionSecrets.set("manual=1", account: .qwenCloudCookie)

        let source = QwenUsageClient.cloudCredentials(cookie: "manual=1", importedCookies: [imported])
        guard case .manual(let header) = source else { return XCTFail("expected manual") }
        XCTAssertEqual(header, "manual=1")

        let importedSource = QwenUsageClient.cloudCredentials(cookie: nil, importedCookies: [imported])
        guard case .imported = importedSource else { return XCTFail("expected imported") }

        SessionSecrets.clear(.qwenCloudCookie)
        XCTAssertFalse(QwenCloudSession.cookies().isEmpty)
    }

    func testFailedImportDoesNotStoreSession() async {
        QwenCloudSession.clearImported()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        HTTPClient.sessionOverride = URLSession(configuration: config)
        defer { HTTPClient.sessionOverride = nil; MockURLProtocol.handler = nil }
        MockURLProtocol.handler = { _ in (401, Data()) }
        let result = await QwenCloudSession.connect(imported:
            .init(cookies: [HTTPCookie(properties: [
                .name: "session", .value: "bad", .domain: ".qwencloud.com", .path: "/", .secure: "TRUE"
            ])!], source: "Chrome")
        )
        XCTAssertFalse(result.connected)
        XCTAssertTrue(result.authFailure)
        XCTAssertFalse(QwenCloudSession.hasImported)
    }
}
