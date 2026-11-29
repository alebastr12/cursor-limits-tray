import Foundation

enum QwenWebSource: String, CaseIterable {
    case off
    case chromium
    case safari
    case manual
}

struct QwenWebUsage: Equatable {
    var remainingPercent: Double
    var resetAt: Date?
    var memberType: String?
}

enum QwenWebUsageParser {
    static func parse(_ object: Any) -> QwenWebUsage? {
        guard let root = object as? [String: Any] else { return nil }
        let data = (root["data"] as? [String: Any]) ?? root
        guard let remaining = double(data["remainingPercent"]) else { return nil }
        let reset = double(data["resetAt"]).map { raw -> Date in
            // The dashboard returns epoch milliseconds; tolerate seconds.
            let milliseconds = raw < 100_000_000_000 ? raw * 1000 : raw
            return Date(timeIntervalSince1970: milliseconds / 1000)
        }
        return QwenWebUsage(
            remainingPercent: min(max(remaining, 0), 100),
            resetAt: reset,
            memberType: data["memberType"] as? String
        )
    }

    static func row(_ usage: QwenWebUsage) -> LimitRow {
        LimitRow(
            id: "qwen-web-week",
            title: L10n.tr("limit.week"),
            detail: L10n.tr("limit.qwen_web"),
            percentUsed: 100 - usage.remainingPercent,
            remainingLabel: L10n.remainingPercent(usage.remainingPercent),
            resetLabel: usage.resetAt.map { L10n.resetLabel(relativeTo: $0) }
        )
    }

    private static func double(_ value: Any?) -> Double? {
        switch value {
        case let number as NSNumber: return number.doubleValue
        case let string as String: return Double(string)
        default: return nil
        }
    }
}

enum QwenCookieCodec {
    static func encode(_ cookies: [HTTPCookie]) -> String? {
        let items: [[String: Any]] = cookies.map { cookie in
            var item: [String: Any] = [
                "name": cookie.name,
                "value": cookie.value,
                "domain": cookie.domain,
                "path": cookie.path,
                "secure": cookie.isSecure
            ]
            if let expires = cookie.expiresDate {
                item["expires"] = expires.timeIntervalSince1970
            }
            return item
        }
        guard let data = try? JSONSerialization.data(withJSONObject: items) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func decode(_ json: String) -> [HTTPCookie] {
        guard let data = json.data(using: .utf8),
              let items = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]
        else { return [] }
        return items.compactMap { item in
            guard let name = item["name"] as? String,
                  let value = item["value"] as? String,
                  let domain = item["domain"] as? String,
                  let path = item["path"] as? String,
                  !name.isEmpty, !domain.isEmpty
            else { return nil }
            var properties: [HTTPCookiePropertyKey: Any] = [
                .name: name,
                .value: value,
                .domain: domain,
                .path: path,
                .secure: (item["secure"] as? Bool ?? true) ? "TRUE" : "FALSE"
            ]
            if let expires = item["expires"] as? Double, expires > 0 {
                properties[.expires] = Date(timeIntervalSince1970: expires)
            }
            return HTTPCookie(properties: properties)
        }
    }

    static func header(_ cookies: [HTTPCookie]) -> String {
        let now = Date()
        return cookies
            .filter { $0.expiresDate.map { $0 > now } ?? true }
            .map { "\($0.name)=\($0.value)" }
            .joined(separator: "; ")
    }

    static func parseHeader(_ header: String, domain: String = ".qwen.ai") -> [HTTPCookie] {
        header.split(separator: ";").compactMap { part in
            let trimmed = part.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let equals = trimmed.firstIndex(of: "=") else { return nil }
            let name = String(trimmed[..<equals]).trimmingCharacters(in: .whitespaces)
            let value = String(trimmed[trimmed.index(after: equals)...])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, !value.isEmpty else { return nil }
            return HTTPCookie(properties: [
                .name: name,
                .value: value,
                .domain: domain,
                .path: "/",
                .secure: "TRUE"
            ])
        }
    }
}
