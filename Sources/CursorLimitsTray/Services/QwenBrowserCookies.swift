import Foundation
import SQLite3

/// One-time import of the Qwen web session from a Chromium profile.
/// Only called from an explicit connect action (may prompt for Safe Storage).
enum QwenBrowserCookies {
    struct Imported {
        var cookies: [HTTPCookie]
        var source: String
    }

    enum ImportError: LocalizedError {
        case noProfiles
        case permissionDenied
        case noCookies
        case database(String)

        var errorDescription: String? {
            switch self {
            case .noProfiles: return "No Chromium browser profiles found."
            case .permissionDenied: return "macOS denied access to the browser cookie database."
            case .noCookies: return "No Qwen session cookies found. Sign in to chat.qwen.ai in Chrome."
            case .database(let message): return message
            }
        }
    }

    private struct Profile {
        var name: String
        var cookiesPath: String
        var keychainService: String
        var keychainAccount: String
        var modified: Date?
    }

    private static func profiles() -> [Profile] {
        let roots: [(root: String, service: String, account: String)] = [
            (NSHomeDirectory() + "/Library/Application Support/Google/Chrome", "Chrome Safe Storage", "Chrome"),
            (NSHomeDirectory() + "/Library/Application Support/BraveSoftware/Brave-Browser", "Brave Safe Storage", "Brave"),
            (NSHomeDirectory() + "/Library/Application Support/Arc/User Data", "Arc Safe Storage", "Arc"),
            (NSHomeDirectory() + "/Library/Application Support/Microsoft Edge", "Microsoft Edge Safe Storage", "Microsoft Edge")
        ]
        var result: [Profile] = []
        let knownProfiles = ["Default", "Profile 1", "Profile 2", "Profile 3", "Profile 4", "Profile 5", "Person 1", "Person 2"]
        for root in roots {
            let entries = (try? FileManager.default.contentsOfDirectory(atPath: root.root))
                ?? knownProfiles
            for entry in entries {
                for sub in ["", "Network"] {
                    let path = root.root + "/" + entry + (sub.isEmpty ? "" : "/" + sub) + "/Cookies"
                    guard FileManager.default.fileExists(atPath: path) else { continue }
                    let modified = (try? FileManager.default.attributesOfItem(atPath: path)[.modificationDate]) as? Date
                    result.append(Profile(
                        name: "\(root.account) \(entry)",
                        cookiesPath: path,
                        keychainService: root.service,
                        keychainAccount: root.account,
                        modified: modified
                    ))
                }
            }
        }
        return result.sorted { ($0.modified ?? .distantPast) > ($1.modified ?? .distantPast) }
    }

    static func chromium() throws -> Imported {
        try chromium(domains: ["qwen.ai", "qwen.com"])
    }

    static func chromium(domains: [String]) throws -> Imported {
        let profiles = profiles()
        guard !profiles.isEmpty else { throw ImportError.noProfiles }

        var sawPermissionDenied = false
        for profile in profiles {
            do {
                let cookies = try readProfile(profile, domains: domains)
                if !cookies.isEmpty {
                    return Imported(cookies: cookies, source: profile.name)
                }
            } catch ImportError.permissionDenied {
                sawPermissionDenied = true
            } catch {
                continue
            }
        }
        if sawPermissionDenied { throw ImportError.permissionDenied }
        throw ImportError.noCookies
    }

    private static func isPermissionDenied(_ error: Error) -> Bool {
        let ns = error as NSError
        if ns.domain == NSPOSIXErrorDomain && ns.code == EPERM { return true }
        if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? NSError,
           underlying.domain == NSPOSIXErrorDomain,
           underlying.code == EPERM {
            return true
        }
        return false
    }

    private static func readProfile(_ profile: Profile, domains: [String]) throws -> [HTTPCookie] {
        guard !domains.isEmpty else { throw ImportError.noCookies }
        let temporary = FileManager.default.temporaryDirectory
            .appendingPathComponent("qwen-cookies-\(UUID().uuidString).db")
        do {
            try FileManager.default.copyItem(atPath: profile.cookiesPath, toPath: temporary.path)
            for suffix in ["-wal", "-shm"] {
                let side = profile.cookiesPath + suffix
                if FileManager.default.fileExists(atPath: side) {
                    try? FileManager.default.copyItem(atPath: side, toPath: temporary.path + suffix)
                }
            }
        } catch {
            if isPermissionDenied(error) {
                throw ImportError.permissionDenied
            }
            throw ImportError.database("Could not read \(profile.name) cookies.")
        }
        defer {
            try? FileManager.default.removeItem(at: temporary)
            try? FileManager.default.removeItem(atPath: temporary.path + "-wal")
            try? FileManager.default.removeItem(atPath: temporary.path + "-shm")
        }

        let password = ForeignKeychainGate.withForeignAccessAllowed {
            ChromiumCrypto.keychainPassword(
                service: profile.keychainService,
                account: profile.keychainAccount,
                allowPrompt: true
            )
        }

        var db: OpaquePointer?
        guard sqlite3_open_v2(
            temporary.path,
            &db,
            SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX,
            nil
        ) == SQLITE_OK, let db else {
            throw ImportError.database("Could not open \(profile.name) cookies.")
        }
        defer { sqlite3_close(db) }

        let conditions = domains
            .map { _ in "(host_key = ? OR host_key = '.' || ? OR host_key LIKE '%.' || ?)" }
            .joined(separator: " OR ")
        let sql = """
        SELECT host_key, name, value, encrypted_value, path, expires_utc, is_secure
        FROM cookies
        WHERE \(conditions);
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK,
              let statement
        else {
            throw ImportError.database("Could not query \(profile.name) cookies.")
        }
        defer { sqlite3_finalize(statement) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        var bindIndex: Int32 = 1
        for domain in domains {
            for _ in 0..<3 {
                guard sqlite3_bind_text(statement, bindIndex, domain, -1, transient) == SQLITE_OK
                else {
                    throw ImportError.database("Could not query \(profile.name) cookies.")
                }
                bindIndex += 1
            }
        }

        var cookies: [HTTPCookie] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let hostC = sqlite3_column_text(statement, 0),
                  let nameC = sqlite3_column_text(statement, 1)
            else { continue }
            let host = String(cString: hostC)
            guard domains.contains(where: { hostMatchesDomain(host, domain: $0) }) else { continue }
            let name = String(cString: nameC)
            let path = sqlite3_column_text(statement, 4).map { String(cString: $0) } ?? "/"

            var value = ""
            if let plain = sqlite3_column_text(statement, 2) {
                value = String(cString: plain)
            }
            if value.isEmpty, let blob = sqlite3_column_blob(statement, 3), let password {
                let data = Data(bytes: blob, count: Int(sqlite3_column_bytes(statement, 3)))
                if let decrypted = ChromiumCrypto.decryptV10(data, password: password) {
                    value = ChromiumCrypto.cookieUTF8(from: decrypted) ?? ""
                }
            }
            guard !value.isEmpty else { continue }

            let expires = sqlite3_column_int64(statement, 5)
            let secure = sqlite3_column_int(statement, 6) != 0
            if let cookie = makeCookie(
                host: host,
                name: name,
                value: value,
                path: path,
                secure: secure,
                expiresUTC: expires
            ) {
                cookies.append(cookie)
            }
        }
        return cookies
    }

    /// Matches only the exact domain, `.domain`, or a real subdomain of it.
    static func hostMatchesDomain(_ host: String, domain: String) -> Bool {
        func normalize(_ value: String) -> String {
            var normalized = value.lowercased()
            while normalized.hasPrefix(".") { normalized.removeFirst() }
            return normalized
        }
        let normalizedHost = normalize(host)
        let normalizedDomain = normalize(domain)
        guard !normalizedHost.isEmpty, !normalizedDomain.isEmpty else { return false }
        return normalizedHost == normalizedDomain
            || normalizedHost.hasSuffix("." + normalizedDomain)
    }

    /// Chromium stores `expires_utc` as microseconds since 1601-01-01; 0 means session cookie.
    static func expirationDate(chromiumMicroseconds: Int64) -> Date? {
        guard chromiumMicroseconds > 0 else { return nil }
        let unix = Double(chromiumMicroseconds) / 1_000_000 - 11_644_473_600
        return Date(timeIntervalSince1970: unix)
    }

    static func makeCookie(
        host: String,
        name: String,
        value: String,
        path: String,
        secure: Bool,
        expiresUTC: Int64
    ) -> HTTPCookie? {
        var properties: [HTTPCookiePropertyKey: Any] = [
            .name: name,
            .value: value,
            .domain: host,
            .path: path,
            .secure: secure ? "TRUE" : "FALSE"
        ]
        // Keep expired dates so the Cookie header builder can discard them
        // instead of treating them as session cookies.
        if let expiration = expirationDate(chromiumMicroseconds: expiresUTC) {
            properties[.expires] = expiration
        }
        return HTTPCookie(properties: properties)
    }
}

extension QwenBrowserCookies {
    static func safari() throws -> Imported {
        try safari(domains: ["qwen.ai", "qwen.com"])
    }

    static func safari(domains: [String]) throws -> Imported {
        do {
            let cookies = try SafariCookieReader.cookies(domains: domains)
            guard !cookies.isEmpty else { throw ImportError.noCookies }
            return Imported(cookies: cookies, source: "Safari")
        } catch SafariCookieReader.ReadError.permissionDenied {
            throw ImportError.permissionDenied
        } catch {
            throw ImportError.noCookies
        }
    }
}

@MainActor
enum QwenWebProbe {
    static func run() async -> String {
        let result = await QwenWebSession.connectChromium()
        let usage = result.usage.map {
            "remaining=\($0.remainingPercent) reset=\($0.resetAt?.timeIntervalSince1970 ?? 0) type=\($0.memberType ?? "?")"
        } ?? "nil"
        return "usage=\(usage)\nerror=\(result.error ?? "nil") auth=\(result.authFailure) fda=\(result.needsFullDiskAccess) source=\(AppPreferences.qwenWebSource.rawValue)"
    }
}
