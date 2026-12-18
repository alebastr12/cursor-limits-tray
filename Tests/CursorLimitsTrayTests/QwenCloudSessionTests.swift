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

    func testAuthFailureImportShowsSessionExpiredAndKeepsManualCookie() async {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        HTTPClient.sessionOverride = URLSession(configuration: config)
        defer { HTTPClient.sessionOverride = nil; MockURLProtocol.handler = nil }
        MockURLProtocol.handler = { _ in (401, Data()) }
        SessionSecrets.set("manual=1", account: .qwenCloudCookie)

        let result = await QwenCloudSession.connect(imported:
            .init(cookies: [cookie("session", "stale", domain: ".qwencloud.com")], source: "Chrome")
        )
        XCTAssertFalse(result.connected)
        XCTAssertTrue(result.authFailure)
        XCTAssertEqual(result.error, L10n.tr("settings.qwen_cloud_session_expired"))
        XCTAssertNotEqual(result.error, L10n.tr("error.qwen_tp_auth"))
        XCTAssertEqual(SessionSecrets.get(.qwenCloudCookie), "manual=1")
    }

    func testNonAuthImportFailureUsesTemporaryNetworkMessage() async {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        HTTPClient.sessionOverride = URLSession(configuration: config)
        defer { HTTPClient.sessionOverride = nil; MockURLProtocol.handler = nil }
        MockURLProtocol.handler = { _ in (500, Data()) }

        let result = await QwenCloudSession.connect(imported:
            .init(cookies: [cookie("session", "x", domain: ".qwencloud.com")], source: "Chrome")
        )
        XCTAssertFalse(result.connected)
        XCTAssertFalse(result.authFailure)
        XCTAssertEqual(result.error, L10n.tr("error.qwen_tp_network"))
    }

    func testChromiumValidationFailureIsNotMaskedBySafariMissingCookies() async {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        HTTPClient.sessionOverride = URLSession(configuration: config)
        defer { HTTPClient.sessionOverride = nil; MockURLProtocol.handler = nil }
        MockURLProtocol.handler = { _ in (401, Data()) }

        let result = await QwenCloudSession.connectBrowser(
            chromium: {
                await QwenCloudSession.connectChromium(loader: {
                    .init(cookies: [self.cookie("session", "bad", domain: ".qwencloud.com")], source: "Chrome")
                })
            },
            safari: {
                await QwenCloudSession.connectSafari(loader: {
                    throw QwenBrowserCookies.ImportError.noCookies
                })
            }
        )
        XCTAssertFalse(result.connected)
        XCTAssertTrue(result.authFailure)
        XCTAssertTrue(result.cookiesRead)
        XCTAssertEqual(result.error, L10n.tr("settings.qwen_cloud_session_expired"))
        XCTAssertNotEqual(result.error, L10n.tr("settings.qwen_cloud_no_cookies"))
    }

    func testDomainFilterRejectsLookalikeHosts() {
        XCTAssertTrue(QwenBrowserCookies.hostMatchesDomain("qwencloud.com", domain: "qwencloud.com"))
        XCTAssertTrue(QwenBrowserCookies.hostMatchesDomain(".qwencloud.com", domain: "qwencloud.com"))
        XCTAssertTrue(QwenBrowserCookies.hostMatchesDomain("home.qwencloud.com", domain: "qwencloud.com"))
        XCTAssertFalse(QwenBrowserCookies.hostMatchesDomain("notqwencloud.com", domain: "qwencloud.com"))
        XCTAssertFalse(QwenBrowserCookies.hostMatchesDomain("myqwencloud.com", domain: "qwencloud.com"))
        XCTAssertFalse(QwenBrowserCookies.hostMatchesDomain("qwencloud.com.evil.example", domain: "qwencloud.com"))
    }

    func testExpiredChromiumCookieRetainsPastExpiration() {
        let expiredUnix = 1_700_000_000.0
        let chromiumMicros = Int64((expiredUnix + 11_644_473_600) * 1_000_000)
        let cookie = QwenBrowserCookies.makeCookie(
            host: "home.qwencloud.com",
            name: "session",
            value: "old",
            path: "/",
            secure: true,
            expiresUTC: chromiumMicros
        )
        let expires = cookie?.expiresDate
        XCTAssertNotNil(expires)
        XCTAssertEqual(expires?.timeIntervalSince1970 ?? 0, expiredUnix, accuracy: 0.001)
        XCTAssertTrue(expires! <= Date())

        let session = QwenBrowserCookies.makeCookie(
            host: "home.qwencloud.com",
            name: "session",
            value: "fresh",
            path: "/",
            secure: true,
            expiresUTC: 0
        )
        XCTAssertNotNil(session)
        XCTAssertNil(session?.expiresDate)
        XCTAssertNil(QwenBrowserCookies.expirationDate(chromiumMicroseconds: 0))
    }

    func testSecretStoreOverrideChangeResetsCache() {
        FileSecretStore.set("value", account: "k")
        XCTAssertEqual(FileSecretStore.all()["k"], "value")

        let other = FileManager.default.temporaryDirectory
            .appendingPathComponent("secrets-other-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: other) }
        FileSecretStore.directoryURLOverride = other
        XCTAssertNil(FileSecretStore.all()["k"])
    }
}
