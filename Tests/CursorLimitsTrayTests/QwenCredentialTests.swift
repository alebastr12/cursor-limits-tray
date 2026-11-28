import XCTest
@testable import CursorLimitsTray

final class QwenCredentialTests: XCTestCase {
    private var dir: URL!
    private var file: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        file = dir.appendingPathComponent("subscription_credentials.json")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func write(_ json: String) throws {
        try json.data(using: .utf8)!.write(to: file)
    }

    func testLoadsTokenAndExpiry() throws {
        try write(#"{"revision":"r1","models":["qwen4-max"],"tokens":{"access_token":"a","refresh_token":"r","token_type":"Bearer","scope":"x","expires_in":900,"expiresAt":2000000000000}}"#)
        let creds = try XCTUnwrap(QwenCredentialStore.load(from: file))
        XCTAssertEqual(creds.accessToken, "a")
        XCTAssertEqual(creds.refreshToken, "r")
        XCTAssertEqual(creds.revision, "r1")
        XCTAssertEqual(creds.expiresAt.timeIntervalSince1970, 2_000_000_000, accuracy: 0.001)
    }

    func testMissingFileIsNil() throws {
        XCTAssertNil(try QwenCredentialStore.load(from: file))
    }

    func testRefreshesOnlyWhenExpiredAndPreservesUnknownKeys() async throws {
        try write(#"{"revision":"r1","models":["qwen4-max"],"modelMetadata":["m"],"tokens":{"access_token":"old","refresh_token":"r1","token_type":"Bearer","scope":"x","expires_in":900,"expiresAt":1000}}"#)
        let calls = LockedCounter()
        let token = try await QwenCredentialStore.validAccessToken(
            from: file,
            now: Date(timeIntervalSince1970: 10),
            refresh: { rt in
                calls.value += 1
                XCTAssertEqual(rt, "r1")
                return QwenTokenResponse(accessToken: "new", refreshToken: "r2", expiresIn: 900)
            })
        XCTAssertEqual(token, "new")
        XCTAssertEqual(calls.value, 1)

        let object = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as! [String: Any]
        XCTAssertEqual(object["models"] as? [String], ["qwen4-max"])
        XCTAssertEqual(object["modelMetadata"] as? [String], ["m"])
        let tokens = object["tokens"] as! [String: Any]
        XCTAssertEqual(tokens["access_token"] as? String, "new")
        XCTAssertEqual(tokens["refresh_token"] as? String, "r2")
        XCTAssertEqual(tokens["token_type"] as? String, "Bearer")
        XCTAssertEqual(tokens["scope"] as? String, "x")
        XCTAssertGreaterThan(tokens["expiresAt"] as! Double, 1_000_000)
        let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(mode?.intValue, 0o600)
    }

    func testFreshTokenIsReturnedWithoutRefresh() async throws {
        let future = Date().addingTimeInterval(3_600).timeIntervalSince1970 * 1000
        try write(#"{"revision":"r1","tokens":{"access_token":"fresh","refresh_token":"r1","expiresAt":\#(future)}}"#)
        let calls = LockedCounter()
        let token = try await QwenCredentialStore.validAccessToken(
            from: file,
            refresh: { _ in
                calls.value += 1
                return QwenTokenResponse(accessToken: "x", refreshToken: "y", expiresIn: 900)
            })
        XCTAssertEqual(token, "fresh")
        XCTAssertEqual(calls.value, 0)
    }

    func testRefusesToOverwriteChangedRevision() throws {
        try write(#"{"revision":"r1","tokens":{"access_token":"old","refresh_token":"r1","expiresAt":1000}}"#)
        let expected = try XCTUnwrap(QwenCredentialStore.load(from: file))
        try write(#"{"revision":"r2","tokens":{"access_token":"other","refresh_token":"r9","expiresAt":1000}}"#)
        XCTAssertThrowsError(try QwenCredentialStore.save(
            QwenTokenResponse(accessToken: "new", refreshToken: "r2", expiresIn: 900),
            to: file,
            expected: expected))
    }

    func testExpiredTokenWithChangedFileUsesTheNewFile() async throws {
        try write(#"{"revision":"r1","tokens":{"access_token":"old","refresh_token":"r1","expiresAt":1000}}"#)
        let calls = LockedCounter()
        let token = try await QwenCredentialStore.validAccessToken(
            from: file,
            now: Date(timeIntervalSince1970: 10),
            refresh: { _ in
                calls.value += 1
                let fresh = #"{"revision":"r2","tokens":{"access_token":"fresh","refresh_token":"r2","expiresAt":9999999999999}}"#
                try fresh.data(using: .utf8)!.write(to: self.file)
                return QwenTokenResponse(accessToken: "ours", refreshToken: "r3", expiresIn: 900)
            })
        XCTAssertEqual(token, "fresh")
        XCTAssertEqual(calls.value, 1)
    }

    func testAsyncFileLockTimesOut() async throws {
        let held = try QwenFileLock.acquire(at: file, timeout: 0.2)
        defer { held.release() }
        do {
            _ = try await QwenFileLock.acquireAsync(at: file, timeout: 0.1)
            XCTFail("Expected a lock timeout")
        } catch let error as QwenCredentialError {
            XCTAssertEqual(error, .lockTimeout)
        }
    }

    func testFileLockRejectsSecondHolder() throws {
        try QwenFileLock.withLock(at: file, timeout: 1) {
            XCTAssertThrowsError(try QwenFileLock.withLock(at: file, timeout: 0.1) {})
        }
    }
}

private final class LockedCounter {
    private let lock = NSLock()
    private var storage = 0

    var value: Int {
        get {
            lock.lock()
            defer { lock.unlock() }
            return storage
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            storage = newValue
        }
    }
}
