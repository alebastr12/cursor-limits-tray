import Foundation
import Darwin

struct QwenCredentials: Equatable {
    var revision: String
    var accessToken: String
    var refreshToken: String
    var expiresAt: Date
}

struct QwenTokenResponse: Equatable {
    var accessToken: String
    var refreshToken: String
    var expiresIn: Double
}

enum QwenCredentialError: LocalizedError, Equatable {
    case missing
    case unreadable
    case refreshRejected
    case invalidResponse
    /// Network/DNS/timeout — transient, never a reason to re-authenticate.
    case transport
    /// Another Qwen Code process held the refresh lock for too long.
    case lockTimeout

    var errorDescription: String? {
        switch self {
        case .missing: return "Qwen Code is not signed in."
        case .unreadable: return "Qwen Code credentials are unreadable."
        case .refreshRejected: return "Qwen Code session expired. Run /auth."
        case .invalidResponse: return "Qwen OAuth returned an invalid response."
        case .transport: return "Could not reach Qwen OAuth."
        case .lockTimeout: return "Qwen Code is refreshing its session."
        }
    }
}

/// Reads and refreshes Qwen Code's subscription credentials.
///
/// The refresh uses the same `<file>.lock` directory contract as Qwen Code
/// (proper-lockfile: stale after 60 s), re-reads under the lock, and only
/// replaces the file when `revision` + `refresh_token` still match. The write
/// is atomic and mode 0600, preserving every unknown key.
enum QwenCredentialStore {
    static func load(from url: URL) throws -> QwenCredentials? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        guard let data = try? Data(contentsOf: url),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tokens = root["tokens"] as? [String: Any],
              let access = tokens["access_token"] as? String,
              let refresh = tokens["refresh_token"] as? String,
              !access.isEmpty,
              !refresh.isEmpty
        else {
            throw QwenCredentialError.unreadable
        }

        let revision = root["revision"] as? String ?? ""
        let expiresAt = date(fromMilliseconds: tokens["expiresAt"]) ?? .distantPast
        return QwenCredentials(
            revision: revision,
            accessToken: access,
            refreshToken: refresh,
            expiresAt: expiresAt
        )
    }

    static func validAccessToken(
        from url: URL,
        now: Date = Date(),
        refresh: (String) async throws -> QwenTokenResponse = QwenOAuth.refresh
    ) async throws -> String {
        guard let initial = try load(from: url) else { throw QwenCredentialError.missing }
        if initial.expiresAt.timeIntervalSince(now) > 60 {
            return initial.accessToken
        }

        let lock = try await QwenFileLock.acquireAsync(at: url, timeout: 5)
        defer { lock.release() }

        guard let latest = try load(from: url) else { throw QwenCredentialError.missing }
        if latest.expiresAt.timeIntervalSince(now) > 60 {
            return latest.accessToken
        }

        let response: QwenTokenResponse
        do {
            response = try await refresh(latest.refreshToken)
        } catch let error as QwenCredentialError {
            throw error
        } catch is CancellationError {
            throw QwenCredentialError.lockTimeout
        } catch {
            throw QwenCredentialError.transport
        }

        do {
            try save(response, to: url, expected: latest)
            return response.accessToken
        } catch QwenCredentialError.refreshRejected {
            // Another Qwen Code process refreshed between our read and write.
            // Use its token instead of overwriting it.
            if let winner = try? load(from: url),
               winner.expiresAt.timeIntervalSince(now) > 60 {
                return winner.accessToken
            }
            throw QwenCredentialError.refreshRejected
        }
    }

    static func save(
        _ response: QwenTokenResponse,
        to url: URL,
        expected: QwenCredentials
    ) throws {
        guard let data = try? Data(contentsOf: url),
              var root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              var tokens = root["tokens"] as? [String: Any],
              let revision = root["revision"] as? String,
              let currentRefresh = tokens["refresh_token"] as? String,
              revision == expected.revision,
              currentRefresh == expected.refreshToken
        else {
            throw QwenCredentialError.refreshRejected
        }

        let refreshToken = response.refreshToken.isEmpty
            ? expected.refreshToken
            : response.refreshToken
        let expiresAt = Date().timeIntervalSince1970 * 1000 + response.expiresIn * 1000
        tokens["access_token"] = response.accessToken
        tokens["refresh_token"] = refreshToken
        tokens["expires_in"] = response.expiresIn
        tokens["expiresAt"] = expiresAt
        root["tokens"] = tokens

        guard let output = try? JSONSerialization.data(withJSONObject: root) else {
            throw QwenCredentialError.invalidResponse
        }
        try atomicWrite(output, to: url)
    }

    private static func date(fromMilliseconds value: Any?) -> Date? {
        let milliseconds: Double?
        switch value {
        case let number as NSNumber: milliseconds = number.doubleValue
        case let string as String: milliseconds = Double(string)
        default: milliseconds = nil
        }
        guard let milliseconds, milliseconds.isFinite, milliseconds > 0 else { return nil }
        return Date(timeIntervalSince1970: milliseconds / 1000)
    }

    private static func atomicWrite(_ data: Data, to url: URL) throws {
        let directory = url.deletingLastPathComponent()
        let temporary = directory.appendingPathComponent(
            ".\(url.lastPathComponent).tmp-\(UUID().uuidString)"
        )

        // O_EXCL + mode 0600: the token is never briefly world-readable.
        let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else { throw QwenCredentialError.unreadable }
        var writeFailed = false
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                let written = write(fd, base.advanced(by: offset), raw.count - offset)
                if written <= 0 {
                    writeFailed = true
                    return
                }
                offset += written
            }
        }
        fsync(fd)
        close(fd)
        guard !writeFailed else {
            try? FileManager.default.removeItem(at: temporary)
            throw QwenCredentialError.unreadable
        }

        guard rename(temporary.path, url.path) == 0 else {
            try? FileManager.default.removeItem(at: temporary)
            throw QwenCredentialError.unreadable
        }
        let directoryFD = open(directory.path, O_RDONLY)
        if directoryFD >= 0 {
            fsync(directoryFD)
            close(directoryFD)
        }
    }
}

/// Directory lock compatible with Qwen Code's `proper-lockfile` usage.
struct QwenFileLock {
    let url: URL

    static func acquire(at file: URL, timeout: TimeInterval) throws -> QwenFileLock {
        let lockURL = file.appendingPathExtension("lock")
        let manager = FileManager.default
        let deadline = Date().addingTimeInterval(timeout)

        while true {
            do {
                try manager.createDirectory(at: lockURL, withIntermediateDirectories: false)
                return QwenFileLock(url: lockURL)
            } catch {
                guard Self.isAlreadyExists(error) else {
                    throw QwenCredentialError.unreadable
                }
                if Self.removeIfStale(lockURL, manager: manager) { continue }
                if Date() >= deadline {
                    throw QwenCredentialError.lockTimeout
                }
                Thread.sleep(forTimeInterval: 0.1)
            }
        }
    }

    static func acquireAsync(at file: URL, timeout: TimeInterval) async throws -> QwenFileLock {
        let lockURL = file.appendingPathExtension("lock")
        let manager = FileManager.default
        let deadline = Date().addingTimeInterval(timeout)

        while true {
            do {
                try manager.createDirectory(at: lockURL, withIntermediateDirectories: false)
                return QwenFileLock(url: lockURL)
            } catch {
                guard Self.isAlreadyExists(error) else {
                    throw QwenCredentialError.unreadable
                }
                if Self.removeIfStale(lockURL, manager: manager) { continue }
                if Date() >= deadline {
                    throw QwenCredentialError.lockTimeout
                }
                try await Task.sleep(nanoseconds: 100_000_000)
            }
        }
    }

    private static func isAlreadyExists(_ error: Error) -> Bool {
        let ns = error as NSError
        return (ns.domain == NSCocoaErrorDomain && ns.code == NSFileWriteFileExistsError)
            || (ns.domain == NSPOSIXErrorDomain && ns.code == EEXIST)
    }

    private static func removeIfStale(_ lockURL: URL, manager: FileManager) -> Bool {
        guard let attributes = try? manager.attributesOfItem(atPath: lockURL.path),
              let modified = attributes[.modificationDate] as? Date,
              Date().timeIntervalSince(modified) > 60
        else { return false }
        try? manager.removeItem(at: lockURL)
        return true
    }

    func release() {
        try? FileManager.default.removeItem(at: url)
    }

    static func withLock<T>(
        at file: URL,
        timeout: TimeInterval = 35,
        body: () throws -> T
    ) throws -> T {
        let lock = try acquire(at: file, timeout: timeout)
        defer { lock.release() }
        return try body()
    }
}

enum QwenOAuth {
    static let tokenURL = URL(string: "https://auth.qwen.ai/api/oauth/token")!

    static func refresh(refreshToken: String) async throws -> QwenTokenResponse {
        var request = URLRequest(url: tokenURL)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(QwenHome.userAgent, forHTTPHeaderField: "User-Agent")
        request.httpBody = formBody([
            ("grant_type", "refresh_token"),
            ("client_id", "qwen-code-cli"),
            ("refresh_token", refreshToken)
        ])

        let data: Data
        let response: HTTPURLResponse
        do {
            (data, response) = try await HTTPClient.data(for: request)
        } catch {
            throw QwenCredentialError.transport
        }

        if (500...599).contains(response.statusCode) {
            throw QwenCredentialError.transport
        }
        let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        if (400...499).contains(response.statusCode) {
            let code = (object?["error"] as? String)?.lowercased() ?? ""
            if code == "invalid_grant" || code == "invalid_token"
                || response.statusCode == 401 || response.statusCode == 403 {
                throw QwenCredentialError.refreshRejected
            }
            throw QwenCredentialError.invalidResponse
        }
        guard (200..<300).contains(response.statusCode),
              let object,
              let access = object["access_token"] as? String,
              !access.isEmpty
        else {
            throw QwenCredentialError.invalidResponse
        }

        let refresh = (object["refresh_token"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            ?? refreshToken
        let expiresIn = doubleValue(object["expires_in"]) ?? 900
        return QwenTokenResponse(
            accessToken: access,
            refreshToken: refresh,
            expiresIn: expiresIn
        )
    }

    private static func doubleValue(_ value: Any?) -> Double? {
        switch value {
        case let number as NSNumber: return number.doubleValue
        case let string as String: return Double(string)
        default: return nil
        }
    }

    private static func formBody(_ pairs: [(String, String)]) -> Data {
        let encoded = pairs.map { "\(percentEncode($0.0))=\(percentEncode($0.1))" }
            .joined(separator: "&")
        return Data(encoded.utf8)
    }

    private static func percentEncode(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }
}
