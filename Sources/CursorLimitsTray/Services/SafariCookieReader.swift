import Foundation

/// Reads Safari's binary cookie store. Requires Full Disk Access.
enum SafariCookieReader {
    enum ReadError: Error {
        case permissionDenied
        case notFound
        case invalid
    }

    static func cookies() throws -> [HTTPCookie] {
        try cookies(domains: ["qwen.ai", "qwen.com"])
    }

    static func cookies(domains: [String]) throws -> [HTTPCookie] {
        let paths = [
            NSHomeDirectory() + "/Library/Containers/com.apple.Safari/Data/Library/Cookies/Cookies.binarycookies",
            NSHomeDirectory() + "/Library/Cookies/Cookies.binarycookies"
        ]
        for path in paths where FileManager.default.fileExists(atPath: path) {
            do {
                let data = try Data(contentsOf: URL(fileURLWithPath: path))
                let all = try parse(data)
                return all.filter { cookie in
                    domains.contains { cookieDomainMatches(cookie.domain, domain: $0) }
                }
            } catch let error as NSError {
                if error.domain == NSPOSIXErrorDomain && error.code == EPERM {
                    throw ReadError.permissionDenied
                }
                continue
            }
        }
        throw ReadError.notFound
    }

    /// Matches only the exact domain, `.domain`, or a real subdomain of it.
    static func cookieDomainMatches(_ cookieDomain: String, domain: String) -> Bool {
        func normalize(_ value: String) -> String {
            var normalized = value.lowercased()
            while normalized.hasPrefix(".") { normalized.removeFirst() }
            return normalized
        }
        let normalizedCookie = normalize(cookieDomain)
        let normalizedDomain = normalize(domain)
        guard !normalizedCookie.isEmpty, !normalizedDomain.isEmpty else { return false }
        return normalizedCookie == normalizedDomain
            || normalizedCookie.hasSuffix("." + normalizedDomain)
    }

    /// Internal for parser tests.
    static func parse(_ data: Data) throws -> [HTTPCookie] {
        let bytes = [UInt8](data)
        guard bytes.count >= 8,
              String(bytes: bytes[0..<4], encoding: .utf8) == "cook",
              let pageCount = be32(bytes, 4)
        else { throw ReadError.invalid }

        var offset = 8
        var pageSizes: [Int] = []
        for _ in 0..<Int(pageCount) {
            guard let size = be32(bytes, offset) else { throw ReadError.invalid }
            pageSizes.append(Int(size))
            offset += 4
        }

        var cookies: [HTTPCookie] = []
        for size in pageSizes {
            guard size > 0, offset + size <= bytes.count else { throw ReadError.invalid }
            cookies.append(contentsOf: parsePage(bytes, start: offset, size: size))
            offset += size
        }
        return cookies
    }

    private static func parsePage(_ bytes: [UInt8], start: Int, size: Int) -> [HTTPCookie] {
        guard size >= 8,
              let header = le32(bytes, start),
              header == 0x00000100 || header == 0x00010000,
              let count = le32(bytes, start + 4)
        else { return [] }

        var cookies: [HTTPCookie] = []
        for index in 0..<Int(count) {
            guard let cookieOffset = le32(bytes, start + 8 + index * 4) else { continue }
            if let cookie = parseCookie(bytes, pageStart: start, cookieOffset: Int(cookieOffset)) {
                cookies.append(cookie)
            }
        }
        return cookies
    }

    private static func parseCookie(
        _ bytes: [UInt8],
        pageStart: Int,
        cookieOffset: Int
    ) -> HTTPCookie? {
        let start = pageStart + cookieOffset
        guard start + 56 <= bytes.count,
              let domainOffset = le32(bytes, start + 16),
              let nameOffset = le32(bytes, start + 20),
              let pathOffset = le32(bytes, start + 24),
              let valueOffset = le32(bytes, start + 28),
              let flags = le32(bytes, start + 8)
        else { return nil }

        guard let domain = string(bytes, start + Int(domainOffset)),
              let name = string(bytes, start + Int(nameOffset)),
              let path = string(bytes, start + Int(pathOffset)),
              let value = string(bytes, start + Int(valueOffset)),
              !name.isEmpty, !domain.isEmpty
        else { return nil }

        let expiry = doubleLE(bytes, start + 40) ?? 0
        var properties: [HTTPCookiePropertyKey: Any] = [
            .name: name,
            .value: value,
            .domain: domain,
            .path: path.isEmpty ? "/" : path,
            .secure: (flags & 1) != 0 ? "TRUE" : "FALSE"
        ]
        if expiry > 0 {
            properties[.expires] = Date(timeIntervalSince1970: expiry + 978_307_200)
        }
        return HTTPCookie(properties: properties)
    }

    private static func string(_ bytes: [UInt8], _ start: Int) -> String? {
        guard start >= 0, start < bytes.count else { return nil }
        var end = start
        while end < bytes.count, bytes[end] != 0 { end += 1 }
        guard end > start else { return "" }
        return String(bytes: bytes[start..<end], encoding: .utf8)
    }

    private static func be32(_ bytes: [UInt8], _ offset: Int) -> UInt32? {
        guard offset >= 0, offset + 4 <= bytes.count else { return nil }
        return (UInt32(bytes[offset]) << 24)
            | (UInt32(bytes[offset + 1]) << 16)
            | (UInt32(bytes[offset + 2]) << 8)
            | UInt32(bytes[offset + 3])
    }

    private static func le32(_ bytes: [UInt8], _ offset: Int) -> UInt32? {
        guard offset >= 0, offset + 4 <= bytes.count else { return nil }
        return UInt32(bytes[offset])
            | (UInt32(bytes[offset + 1]) << 8)
            | (UInt32(bytes[offset + 2]) << 16)
            | (UInt32(bytes[offset + 3]) << 24)
    }

    private static func doubleLE(_ bytes: [UInt8], _ offset: Int) -> Double? {
        guard offset >= 0, offset + 8 <= bytes.count else { return nil }
        var value: UInt64 = 0
        for index in 0..<8 {
            value |= UInt64(bytes[offset + index]) << (8 * index)
        }
        return Double(bitPattern: value)
    }
}
