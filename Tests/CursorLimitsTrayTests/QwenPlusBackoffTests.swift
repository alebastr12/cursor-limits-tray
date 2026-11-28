import XCTest
@testable import CursorLimitsTray

final class QwenPlusBackoffTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        HTTPClient.sessionOverride = URLSession(configuration: config)
        QwenPlusUsageClient.resetCacheForTests()

        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        HTTPClient.sessionOverride = nil
        MockURLProtocol.handler = nil
        QwenPlusUsageClient.resetCacheForTests()
        try? FileManager.default.removeItem(at: directory)
    }

    func testUserInfoFailureIsCachedForFiveMinutes() async throws {
        let credentials = directory.appendingPathComponent("subscription_credentials.json")
        let json = #"{"revision":"r","tokens":{"access_token":"a","refresh_token":"r","expiresAt":9999999999999}}"#
        try json.data(using: .utf8)!.write(to: credentials)

        var calls = 0
        MockURLProtocol.handler = { _ in
            calls += 1
            return (500, Data())
        }

        let first = await QwenPlusUsageClient.fetch(
            force: true, credentialsURL: credentials, projectsURL: directory)
        XCTAssertTrue(first.configured)
        XCTAssertEqual(first.plan, "Qwen")

        let second = await QwenPlusUsageClient.fetch(
            force: false, credentialsURL: credentials, projectsURL: directory)
        XCTAssertEqual(second.plan, "Qwen")
        XCTAssertEqual(calls, 1, "userinfo failures must be negatively cached")
    }

    func testTransportFailureDoesNotMarkAuthFailure() async throws {
        let credentials = directory.appendingPathComponent("subscription_credentials.json")
        let expired = #"{"revision":"r","tokens":{"access_token":"a","refresh_token":"r","expiresAt":1000}}"#
        try expired.data(using: .utf8)!.write(to: credentials)

        QwenPlusUsageClient.resetCacheForTests()
        let result = await QwenPlusUsageClient.fetch(
            force: true, credentialsURL: credentials, projectsURL: directory)
        XCTAssertTrue(result.configured)
        XCTAssertFalse(result.authFailure)
        XCTAssertEqual(result.error, L10n.tr("error.qwen_plus_network"))
    }
}
