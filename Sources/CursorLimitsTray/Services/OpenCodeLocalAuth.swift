import Foundation
import SQLite3

/// Reads the local OpenCode Console credential (the same token OpenCode uses).
/// The Go usage API accepts it as a Bearer token; no separate Go API key is
/// required for users signed in to OpenCode.
enum OpenCodeLocalAuth {
    struct Credentials {
        let accessToken: String
        let source: String
    }

    private enum ReadResult {
        case found(Credentials)
        case noCredential
        case failed
    }

    private enum PresenceResult: Equatable {
        case found
        case noCredential
        case failed
    }

    static func load() -> Credentials? {
        for path in databasePaths() where FileManager.default.fileExists(atPath: path) {
            switch read(path: path) {
            case .found(let credentials):
                return credentials
            case .noCredential:
                continue
            case .failed:
                if let credentials = readFromCopy(path: path) {
                    return credentials
                }
            }
        }
        return nil
    }

    /// True when OpenCode has an active credential for the Alibaba Token Plan
    /// integration. Never reads or parses the credential `value`.
    static func hasAlibabaTokenPlan() -> Bool {
        hasCredential(integrationID: "alibaba-token-plan")
    }

    static func hasCredential(integrationID: String) -> Bool {
        for path in databasePaths() where FileManager.default.fileExists(atPath: path) {
            switch containsCredential(path: path, integrationID: integrationID) {
            case .found:
                return true
            case .noCredential:
                continue
            case .failed:
                if hasCredentialFromCopy(path: path, integrationID: integrationID) {
                    return true
                }
            }
        }
        return false
    }

    /// Test seam: points `load()` and credential detection at a fixture database.
    static var databasePathOverride: String?

    private static func databasePaths() -> [String] {
        if let databasePathOverride { return [databasePathOverride] }
        var paths: [String] = []
        if let xdg = ProcessInfo.processInfo.environment["XDG_DATA_HOME"], !xdg.isEmpty {
            paths.append(xdg + "/opencode/opencode.db")
        }
        paths.append(NSHomeDirectory() + "/.local/share/opencode/opencode.db")
        paths.append(NSHomeDirectory() + "/Library/Application Support/opencode/opencode.db")
        return paths
    }

    /// Read-only; the DB may be open in WAL mode. A 36 MB copy is only made
    /// when the direct read fails (busy/locked).
    private static func withDatabaseCopy<T>(path: String, _ body: (String) -> T?) -> T? {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory
            .appendingPathComponent("opencode-credential-\(UUID().uuidString).db")
        do {
            try fm.copyItem(atPath: path, toPath: tmp.path)
            for suffix in ["-wal", "-shm"] where fm.fileExists(atPath: path + suffix) {
                try? fm.copyItem(atPath: path + suffix, toPath: tmp.path + suffix)
            }
        } catch {
            return nil
        }
        defer {
            try? fm.removeItem(at: tmp)
            try? fm.removeItem(atPath: tmp.path + "-wal")
            try? fm.removeItem(atPath: tmp.path + "-shm")
        }
        return body(tmp.path)
    }

    private static func readFromCopy(path: String) -> Credentials? {
        withDatabaseCopy(path: path) { copyPath in
            if case .found(let credentials) = read(path: copyPath) {
                return credentials
            }
            return nil
        }
    }

    private static func hasCredentialFromCopy(path: String, integrationID: String) -> Bool {
        withDatabaseCopy(path: path) { copyPath in
            containsCredential(path: copyPath, integrationID: integrationID) == .found
        } ?? false
    }

    private static func containsCredential(path: String, integrationID: String) -> PresenceResult {
        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(path, &db, flags, nil) == SQLITE_OK, let db else {
            return .failed
        }
        defer { sqlite3_close(db) }

        let sql = "SELECT 1 FROM credential WHERE integration_id = ? AND active = 1 LIMIT 1;"
        var stmt: OpaquePointer?
        let prepareResult = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        guard prepareResult == SQLITE_OK, let stmt else {
            // A missing table is not a transient read failure: do not copy the DB.
            return isReadFailure(prepareResult) ? .failed : .noCredential
        }
        defer { sqlite3_finalize(stmt) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        guard sqlite3_bind_text(stmt, 1, integrationID, -1, transient) == SQLITE_OK else {
            return .failed
        }

        let stepResult = sqlite3_step(stmt)
        switch stepResult {
        case SQLITE_ROW:
            return .found
        default:
            return isReadFailure(stepResult) ? .failed : .noCredential
        }
    }

    /// Busy/locked and I/O-like SQLite failures where a database copy can help.
    static func isReadFailure(_ code: Int32) -> Bool {
        switch code & 0xFF {
        case SQLITE_BUSY, SQLITE_LOCKED, SQLITE_IOERR, SQLITE_CANTOPEN, SQLITE_NOTADB, SQLITE_CORRUPT:
            return true
        default:
            return false
        }
    }

    private static func read(path: String) -> ReadResult {
        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(path, &db, flags, nil) == SQLITE_OK, let db else {
            return .failed
        }
        defer { sqlite3_close(db) }

        let sql = """
        SELECT value FROM credential
        WHERE integration_id = 'opencode' AND active = 1
        ORDER BY time_updated DESC LIMIT 1;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return .failed
        }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW,
              let text = sqlite3_column_text(stmt, 0)
        else { return .noCredential }

        let raw = String(cString: text)
        guard let data = raw.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let access = object["access"] as? String,
              !access.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return .noCredential }

        return .found(Credentials(accessToken: access, source: "OpenCode CLI"))
    }
}
