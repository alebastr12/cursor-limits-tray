import Foundation

struct QwenWebFetchResult {
    var usage: QwenWebUsage?
    var cookies: [HTTPCookie]
    var error: String?
    var authFailure: Bool
}

/// Direct Qwen web API access using the imported browser session.
///
/// The web app refreshes its session with a cookie on `auth.qwen.ai`, then
/// reads the weekly limit from `sg-entitlement.qwen.com`. Doing the same from
/// URLSession is reliable and does not need a browser or a hidden web view.
enum QwenWebApi {
    static func fetch(cookies: [HTTPCookie], now: Date = Date()) async -> QwenWebFetchResult {
        guard !cookies.isEmpty else {
            return QwenWebFetchResult(
                usage: nil,
                cookies: [],
                error: L10n.tr("error.qwen_web_login"),
                authFailure: true
            )
        }

        let refreshed: (token: String, cookies: [HTTPCookie])
        do {
            refreshed = try await refresh(cookies: cookies)
        } catch let error as QwenWebApiError {
            return QwenWebFetchResult(
                usage: nil,
                cookies: cookies,
                error: error.message,
                authFailure: error.authFailure
            )
        } catch {
            return QwenWebFetchResult(
                usage: nil,
                cookies: cookies,
                error: L10n.tr("error.qwen_web_network"),
                authFailure: false
            )
        }

        do {
            let usage = try await usage(token: refreshed.token, cookies: refreshed.cookies, now: now)
            return QwenWebFetchResult(
                usage: usage,
                cookies: refreshed.cookies,
                error: nil,
                authFailure: false
            )
        } catch let error as QwenWebApiError {
            return QwenWebFetchResult(
                usage: nil,
                cookies: refreshed.cookies,
                error: error.message,
                authFailure: error.authFailure
            )
        } catch {
            return QwenWebFetchResult(
                usage: nil,
                cookies: refreshed.cookies,
                error: L10n.tr("error.qwen_web_network"),
                authFailure: false
            )
        }
    }

    private static func refresh(cookies: [HTTPCookie]) async throws -> (String, [HTTPCookie]) {
        var request = URLRequest(url: URL(string: "https://auth.qwen.ai/api/v2/auths/refresh")!)
        request.httpMethod = "GET"
        request.timeoutInterval = 20
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("https://chat.qwen.ai", forHTTPHeaderField: "Origin")
        request.setValue("https://chat.qwen.ai/", forHTTPHeaderField: "Referer")
        request.setValue("https://chat.qwen.ai", forHTTPHeaderField: "x-request-origin")
        request.setValue("0.3.54", forHTTPHeaderField: "Version")
        request.setValue("web", forHTTPHeaderField: "source")
        request.setValue(UUID().uuidString, forHTTPHeaderField: "X-Request-Id")
        request.setValue(timezoneHeader(), forHTTPHeaderField: "Timezone")
        request.setValue(browserUserAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(QwenCookieCodec.header(cookies), forHTTPHeaderField: "Cookie")

        let (data, http) = try await HTTPClient.data(for: request)
        if http.statusCode == 401 || http.statusCode == 403 {
            throw QwenWebApiError.loginRequired
        }
        guard http.statusCode == 200,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (root["success"] as? Bool) == true,
              let payload = root["data"] as? [String: Any],
              let token = payload["access_token"] as? String,
              !token.isEmpty
        else {
            if http.statusCode >= 500 { throw QwenWebApiError.network }
            throw QwenWebApiError.loginRequired
        }

        var updated = cookies
        if let refresh = payload["refresh_token"] as? String, !refresh.isEmpty {
            updated = replacingRefreshToken(in: updated, value: refresh)
        }
        if let setCookies = http.value(forHTTPHeaderField: "Set-Cookie") {
            let parsed = HTTPCookie.cookies(
                withResponseHeaderFields: ["Set-Cookie": setCookies],
                for: request.url!
            )
            for cookie in parsed {
                updated.removeAll { $0.name == cookie.name && $0.domain == cookie.domain && $0.path == cookie.path }
                updated.append(cookie)
            }
        }
        return (token, updated)
    }

    private static func usage(
        token: String,
        cookies: [HTTPCookie],
        now: Date
    ) async throws -> QwenWebUsage {
        let tz = TimeZone.current.identifier
        var components = URLComponents(string: "https://sg-entitlement.qwen.com/api/entitlement/agent/usage")!
        components.queryItems = [
            URLQueryItem(name: "biz_id", value: "ai_qwen"),
            URLQueryItem(name: "chat_client", value: "h5"),
            URLQueryItem(name: "device", value: "pc"),
            URLQueryItem(name: "fr", value: "pc"),
            URLQueryItem(name: "pr", value: "qwen-i18n"),
            URLQueryItem(name: "la", value: "ru-RU"),
            URLQueryItem(name: "tz", value: tz),
            URLQueryItem(name: "wv", value: "0.3.54")
        ]
        var request = URLRequest(url: components.url!)
        request.httpMethod = "GET"
        request.timeoutInterval = 20
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("0.3.54", forHTTPHeaderField: "Version")
        request.setValue("web", forHTTPHeaderField: "source")
        request.setValue(UUID().uuidString, forHTTPHeaderField: "X-Request-Id")
        request.setValue(timezoneHeader(), forHTTPHeaderField: "Timezone")
        request.setValue(browserUserAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(QwenCookieCodec.header(cookies), forHTTPHeaderField: "Cookie")

        let (data, http) = try await HTTPClient.data(for: request)
        if http.statusCode == 401 || http.statusCode == 403 {
            throw QwenWebApiError.loginRequired
        }
        guard http.statusCode == 200,
              let object = try? JSONSerialization.jsonObject(with: data),
              let usage = QwenWebUsageParser.parse(object)
        else {
            throw http.statusCode >= 500 ? QwenWebApiError.network : QwenWebApiError.loginRequired
        }
        return usage
    }

    private static func replacingRefreshToken(
        in cookies: [HTTPCookie],
        value: String
    ) -> [HTTPCookie] {
        var result = cookies
        if let index = result.firstIndex(where: { $0.name == "refresh_token" }) {
            let old = result[index]
            var properties: [HTTPCookiePropertyKey: Any] = [
                .name: old.name,
                .value: value,
                .domain: old.domain,
                .path: old.path,
                .secure: old.isSecure ? "TRUE" : "FALSE"
            ]
            if let expires = old.expiresDate {
                properties[.expires] = expires
            }
            if let updated = HTTPCookie(properties: properties) {
                result[index] = updated
            }
        } else if let created = HTTPCookie(properties: [
            .name: "refresh_token",
            .value: value,
            .domain: ".qwen.ai",
            .path: "/",
            .secure: "TRUE"
        ]) {
            result.append(created)
        }
        return result
    }

    private static func timezoneHeader() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "EEE MMM dd yyyy HH:mm:ss 'GMT'Z"
        return formatter.string(from: Date())
    }

    private static var browserUserAgent: String {
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 "
            + "(KHTML, like Gecko) Chrome/143.0.0.0 Safari/537.36"
    }

    private enum QwenWebApiError: Error {
        case loginRequired
        case network

        var authFailure: Bool {
            switch self {
            case .loginRequired: return true
            case .network: return false
            }
        }

        var message: String {
            switch self {
            case .loginRequired: return L10n.tr("error.qwen_web_login")
            case .network: return L10n.tr("error.qwen_web_network")
            }
        }
    }
}
