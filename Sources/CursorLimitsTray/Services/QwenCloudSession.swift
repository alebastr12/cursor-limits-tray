import Foundation

struct QwenCloudImportResult: Equatable {
    var connected: Bool
    var error: String?
    var authFailure: Bool
    var needsFullDiskAccess: Bool = false
}

/// Builds a Cookie header containing only the cookies that apply to one host.
enum QwenCloudCookieHeader {
    static func header(for host: String, cookies: [HTTPCookie], now: Date = Date()) -> String {
        let host = host.lowercased()
        var order: [String] = []
        var bestByName: [String: HTTPCookie] = [:]
        var bestDomainLength: [String: Int] = [:]
        var bestPathLength: [String: Int] = [:]

        for cookie in cookies {
            if let expires = cookie.expiresDate, expires <= now { continue }
            let domain = cookie.domain.lowercased()
            let bareDomain = domain.hasPrefix(".") ? String(domain.dropFirst()) : domain
            guard !bareDomain.isEmpty,
                  host == bareDomain || host.hasSuffix("." + bareDomain)
            else { continue }

            let name = cookie.name
            let domainLength = bareDomain.count
            let pathLength = cookie.path.count
            if let currentDomain = bestDomainLength[name],
               let currentPath = bestPathLength[name] {
                let isBetter = domainLength > currentDomain
                    || (domainLength == currentDomain && pathLength > currentPath)
                guard isBetter else { continue }
            } else {
                order.append(name)
            }
            bestByName[name] = cookie
            bestDomainLength[name] = domainLength
            bestPathLength[name] = pathLength
        }

        return order.compactMap { name in
            guard let cookie = bestByName[name] else { return nil }
            return "\(cookie.name)=\(cookie.value)"
        }.joined(separator: "; ")
    }
}

/// Cached access to the QwenCloud session imported from a browser.
@MainActor
enum QwenCloudSession {
    static func cookies() -> [HTTPCookie] {
        guard let json = SessionSecrets.get(.qwenCloudCookies) else { return [] }
        return QwenCookieCodec.decode(json)
    }

    @discardableResult
    static func store(_ cookies: [HTTPCookie]) -> Bool {
        guard !cookies.isEmpty, let json = QwenCookieCodec.encode(cookies) else { return false }
        SessionSecrets.set(json, account: .qwenCloudCookies)
        return true
    }

    static func clearImported() {
        SessionSecrets.clear(.qwenCloudCookies)
    }

    static var hasImported: Bool {
        !cookies().isEmpty
    }
}
