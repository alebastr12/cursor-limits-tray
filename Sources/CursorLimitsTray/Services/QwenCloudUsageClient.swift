import Foundation

/// QwenCloud Token Plan (Individual/Solo) via a pasted console Cookie or an
/// imported browser session.
///
/// The gateway is the same OneConsole API the dashboard uses. Model API keys
/// cannot read plan usage.
enum QwenCloudUsageClient {
    struct Result: Equatable {
        var rows: [LimitRow]
        var plan: String?
        var error: String?
        var authFailure: Bool
    }

    private static let dashboardURL = URL(
        string: "https://home.qwencloud.com/billing/subscription/token-plan-individual"
    )!
    private static let gatewayURL = URL(string: "https://cs-data.qwencloud.com/data/api.json")!
    private static let origin = "https://home.qwencloud.com"
    private static let product = "sfm_bailian"
    private static let action = "IntlBroadScopeAspnGateway"
    private static let region = "ap-southeast-1"
    private static let language = "en-US"
    private static let usageAPI = "zeldaHttp.apikeyMgr./tokenplan/personal/api/v2/usage"
    private static let subscriptionAPI = "zeldaHttp.apikeyMgr./tokenplan/personal/api/v2/subscription"
    private static let subscriptionProduct = "sfm_tokenplansolo_public_intl"

    static func fetch(cookie: String, now: Date = Date()) async -> Result {
        let normalized = normalizeCookie(cookie)
        guard !normalized.isEmpty else { return authFailureResult() }
        return await fetch(
            apiCookieHeader: normalized,
            dashboardCookieHeader: normalized,
            now: now
        )
    }

    static func fetch(importedCookies: [HTTPCookie], now: Date = Date()) async -> Result {
        let gateway = QwenCloudCookieHeader.header(
            for: "cs-data.qwencloud.com",
            cookies: importedCookies,
            now: now
        )
        let dashboard = QwenCloudCookieHeader.header(
            for: "home.qwencloud.com",
            cookies: importedCookies,
            now: now
        )
        guard !gateway.isEmpty, !dashboard.isEmpty else { return authFailureResult() }
        return await fetch(
            apiCookieHeader: gateway,
            dashboardCookieHeader: dashboard,
            now: now
        )
    }

    private static func authFailureResult() -> Result {
        Result(
            rows: [],
            plan: nil,
            error: L10n.tr("error.qwen_tp_auth"),
            authFailure: true
        )
    }

    private static func fetch(
        apiCookieHeader: String,
        dashboardCookieHeader: String,
        now: Date
    ) async -> Result {
        let dashboardCookie = dashboardCookieHeader.isEmpty ? apiCookieHeader : dashboardCookieHeader
        do {
            let secToken = try await resolveSecToken(cookie: dashboardCookie)
            let usage = try await post(
                api: usageAPI,
                data: [:],
                secToken: secToken,
                cookie: apiCookieHeader
            )
            let parsed = parseUsage(usage, now: now)
            guard !parsed.rows.isEmpty else {
                return Result(
                    rows: [],
                    plan: parsed.plan,
                    error: parsed.error,
                    authFailure: false
                )
            }

            var plan = parsed.plan
            if let subscription = try? await post(
                api: subscriptionAPI,
                data: ["commodityCode": subscriptionProduct],
                secToken: secToken,
                cookie: apiCookieHeader
            ) {
                plan = parseUsage(subscription, now: now).plan ?? plan
            }
            return Result(rows: parsed.rows, plan: plan, error: nil, authFailure: false)
        } catch QwenCloudError.loginRequired {
            return Result(rows: [], plan: nil, error: L10n.tr("error.qwen_tp_auth"), authFailure: true)
        } catch QwenCloudError.invalidCredentials {
            return Result(rows: [], plan: nil, error: L10n.tr("error.qwen_tp_auth"), authFailure: true)
        } catch QwenCloudError.network {
            return Result(
                rows: [],
                plan: nil,
                error: L10n.tr("error.qwen_tp_network"),
                authFailure: false
            )
        } catch {
            return Result(
                rows: [],
                plan: nil,
                error: L10n.tr("error.qwen_tp_network"),
                authFailure: false
            )
        }
    }

    // MARK: - Parsing

    static func parseUsage(
        _ object: Any,
        now: Date = Date()
    ) -> (rows: [LimitRow], plan: String?, error: String?) {
        var flat: [String: Any] = [:]
        flatten(object, into: &flat)

        var rows: [LimitRow] = []

        func append(
            _ prefix: String,
            id: String,
            title: String,
            detail: String
        ) {
            guard let raw = doubleValue(flat[prefix + "percentage"]) else { return }
            var used = raw <= 1.0 ? raw * 100 : raw
            used = min(max(used, 0), 100)
            let reset = date(milliseconds: flat[prefix + "resettime"])
            rows.append(LimitRow(
                id: id,
                title: title,
                detail: detail,
                percentUsed: used,
                remainingLabel: L10n.remainingPercent(100 - used),
                resetLabel: reset.map { L10n.resetLabel(relativeTo: $0, now: now) }
            ))
        }

        append(
            "per5hour",
            id: "qwen-tp-5h",
            title: L10n.tr("limit.window_5h"),
            detail: L10n.tr("limit.rolling_5h")
        )
        append(
            "per1week",
            id: "qwen-tp-week",
            title: L10n.tr("limit.week"),
            detail: L10n.tr("limit.weekly_rate")
        )
        append(
            "per1month",
            id: "qwen-tp-month",
            title: L10n.tr("limit.month"),
            detail: L10n.tr("limit.monthly")
        )

        let plan = (flat["speccode"] as? String) ?? (flat["planname"] as? String)
        let error = rows.isEmpty ? L10n.tr("error.qwen_tp_no_windows") : nil
        return (rows, plan, error)
    }

    static func secToken(fromHTML html: String) -> String? {
        let patterns = [
            #""secToken"\s*:\s*"([^"]+)""#,
            #""sec_token"\s*:\s*"([^"]+)""#,
            #"secToken['"]?\s*[:=]\s*['"]([^'"]+)['"]"#,
            #"sec_token['"]?\s*[:=]\s*['"]([^'"]+)['"]"#,
            #"csrfToken['"]?\s*[:=]\s*['"]([^'"]+)['"]"#
        ]
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            let range = NSRange(html.startIndex..<html.endIndex, in: html)
            guard let match = regex.firstMatch(in: html, range: range),
                  match.numberOfRanges > 1,
                  let valueRange = Range(match.range(at: 1), in: html)
            else { continue }
            let value = html[valueRange].trimmingCharacters(in: .whitespacesAndNewlines)
            if !value.isEmpty { return value }
        }
        return nil
    }

    static func isLoginPage(_ html: String) -> Bool {
        let lowered = html.lowercased()
        return lowered.contains("passport.alibabacloud.com")
            || lowered.contains("signin.aliyun.com")
            || lowered.contains("account.alibabacloud.com/login")
            || lowered.contains("login.qwencloud.com")
            || (lowered.contains("<input")
                && lowered.contains("password")
                && (lowered.contains("sign in") || lowered.contains("login")))
    }

    static func formEncode(_ pairs: [(String, String)]) -> Data {
        let body = pairs
            .map { "\(percentEncode($0.0))=\(percentEncode($0.1))" }
            .joined(separator: "&")
        return Data(body.utf8)
    }

    // MARK: - Network

    private static func resolveSecToken(cookie: String) async throws -> String {
        var dashboardRequest = URLRequest(url: dashboardURL)
        dashboardRequest.timeoutInterval = 20
        dashboardRequest.setValue(cookie, forHTTPHeaderField: "Cookie")
        dashboardRequest.setValue(
            "text/html,application/xhtml+xml",
            forHTTPHeaderField: "Accept"
        )

        var networkFailure = false
        do {
            let (data, http) = try await HTTPClient.data(for: dashboardRequest)
            if http.statusCode == 401 || http.statusCode == 403 {
                throw QwenCloudError.invalidCredentials
            }
            if http.statusCode == 200,
               let html = String(data: data, encoding: .utf8) {
                if isLoginPage(html) { throw QwenCloudError.loginRequired }
                if let token = secToken(fromHTML: html) { return token }
            } else if (500...599).contains(http.statusCode) {
                networkFailure = true
            }
        } catch let error as QwenCloudError {
            throw error
        } catch {
            networkFailure = true
        }

        if let token = cookieValue(named: "sec_token", in: cookie), !token.isEmpty {
            return token
        }

        do {
            if let token = try await userInfoToken(cookie: cookie) {
                return token
            }
        } catch let error as QwenCloudError {
            if case .network = error {
                networkFailure = true
            } else {
                throw error
            }
        } catch {
            networkFailure = true
        }

        if networkFailure { throw QwenCloudError.network }
        throw QwenCloudError.loginRequired
    }

    private static func userInfoToken(cookie: String) async throws -> String? {
        var request = URLRequest(
            url: URL(string: "https://home.qwencloud.com/tool/user/info.json")!
        )
        request.timeoutInterval = 15
        request.setValue(cookie, forHTTPHeaderField: "Cookie")
        request.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")

        let data: Data
        let http: HTTPURLResponse
        do {
            (data, http) = try await HTTPClient.data(for: request)
        } catch {
            throw QwenCloudError.network
        }
        if http.statusCode == 401 || http.statusCode == 403 {
            throw QwenCloudError.invalidCredentials
        }
        guard http.statusCode == 200,
              let object = try? JSONSerialization.jsonObject(with: data)
        else {
            throw QwenCloudError.network
        }

        var flat: [String: Any] = [:]
        flatten(object, into: &flat)
        for key in ["sectoken", "sec_token", "csrftoken", "token"] {
            if let value = flat[key] as? String, !value.isEmpty { return value }
        }
        return nil
    }

    private static func post(
        api: String,
        data: [String: Any],
        secToken: String,
        cookie: String
    ) async throws -> Any {
        var components = URLComponents(url: gatewayURL, resolvingAgainstBaseURL: false)!
        components.queryItems = [
            URLQueryItem(name: "action", value: action),
            URLQueryItem(name: "product", value: product),
            URLQueryItem(name: "api", value: api),
            URLQueryItem(name: "_v", value: "undefined")
        ]
        guard let url = components.url else { throw QwenCloudError.requestFailed }

        var cornerstone: [String: Any] = [
            "feTraceId": UUID().uuidString.lowercased(),
            "feURL": dashboardURL.absoluteString,
            "protocol": "V2",
            "console": "ONE_CONSOLE",
            "productCode": "p_efm",
            "domain": dashboardURL.host ?? "home.qwencloud.com",
            "consoleSite": "QWENCLOUD",
            "userNickName": "",
            "userPrincipalName": "",
            "xsp_lang": language
        ]
        if let anonymous = cookieValue(named: "cna", in: cookie), !anonymous.isEmpty {
            cornerstone["X-Anonymous-Id"] = anonymous
        }
        var payload = data
        payload["cornerstoneParam"] = cornerstone

        let params: [String: Any] = [
            "Api": api,
            "V": "1.0",
            "Data": payload
        ]
        guard let paramsData = try? JSONSerialization.data(withJSONObject: params),
              let paramsJSON = String(data: paramsData, encoding: .utf8)
        else { throw QwenCloudError.requestFailed }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")
        request.setValue(cookie, forHTTPHeaderField: "Cookie")
        request.setValue(origin, forHTTPHeaderField: "Origin")
        request.setValue(dashboardURL.absoluteString, forHTTPHeaderField: "Referer")
        request.setValue("XMLHttpRequest", forHTTPHeaderField: "X-Requested-With")
        if let csrf = cookieValue(named: "login_aliyunid_csrf", in: cookie)
            ?? cookieValue(named: "csrf", in: cookie) {
            request.setValue(csrf, forHTTPHeaderField: "x-xsrf-token")
            request.setValue(csrf, forHTTPHeaderField: "x-csrf-token")
        }
        request.httpBody = formEncode([
            ("product", product),
            ("action", action),
            ("sec_token", secToken),
            ("region", region),
            ("language", language),
            ("params", paramsJSON)
        ])

        let data: Data
        let http: HTTPURLResponse
        do {
            (data, http) = try await HTTPClient.data(for: request)
        } catch {
            throw QwenCloudError.network
        }
        if http.statusCode == 401 || http.statusCode == 403 {
            throw QwenCloudError.invalidCredentials
        }
        if (500...599).contains(http.statusCode) {
            throw QwenCloudError.network
        }
        guard http.statusCode == 200,
              let object = try? JSONSerialization.jsonObject(with: data)
        else { throw QwenCloudError.requestFailed }

        if isNotLoggedIn(object) { throw QwenCloudError.loginRequired }

        if let root = object as? [String: Any] {
            if let success = root["success"] as? Bool, !success {
                let code = (root["errorCode"] as? String)
                    ?? ((root["data"] as? [String: Any])?["errorCode"] as? String)
                throw QwenCloudError.apiError(code ?? "unknown")
            }
            if let dataObject = root["data"] as? [String: Any],
               let success = dataObject["success"] as? Bool, !success {
                let code = dataObject["errorCode"] as? String
                throw QwenCloudError.apiError(code ?? "unknown")
            }
        }
        return object
    }

    static func isNotLoggedIn(_ object: Any) -> Bool {
        var flat: [String: Any] = [:]
        flatten(object, into: &flat)
        if let success = flat["success"] as? Bool, !success {
            let code = (flat["errorcode"] as? String)
                ?? (flat["code"] as? String)
                ?? ""
            if code.uppercased().contains("NOT_LOGIN") { return true }
        }
        return flat.values.contains {
            ($0 as? String)?.uppercased().contains("NOT_LOGIN") == true
        }
    }

    // MARK: - Helpers

    private static func normalizeCookie(_ raw: String) -> String {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.lowercased().hasPrefix("cookie:") {
            value = String(value.dropFirst("cookie:".count))
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return value
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
    }

    private static func cookieValue(named name: String, in header: String) -> String? {
        for pair in header.split(separator: ";") {
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { continue }
            let key = parts[0].trimmingCharacters(in: .whitespaces)
            if key.caseInsensitiveCompare(name) == .orderedSame {
                return parts[1].trimmingCharacters(in: .whitespaces)
            }
        }
        return nil
    }

    private static func percentEncode(_ value: String) -> String {
        let unreserved = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~".utf8)
        return value.utf8.map { byte -> String in
            if unreserved.contains(byte) {
                return String(UnicodeScalar(byte))
            }
            return String(format: "%%%02X", byte)
        }.joined()
    }

    private static func flatten(_ value: Any, into result: inout [String: Any]) {
        if let string = value as? String,
           let data = string.data(using: .utf8),
           let nested = try? JSONSerialization.jsonObject(with: data) {
            flatten(nested, into: &result)
            return
        }
        if let dictionary = value as? [String: Any] {
            for (key, child) in dictionary {
                let normalized = key.lowercased()
                if result[normalized] == nil { result[normalized] = child }
                flatten(child, into: &result)
            }
        } else if let array = value as? [Any] {
            for child in array { flatten(child, into: &result) }
        }
    }

    private static func doubleValue(_ value: Any?) -> Double? {
        switch value {
        case let number as NSNumber: return number.doubleValue
        case let string as String: return Double(string)
        default: return nil
        }
    }

    private static func date(milliseconds value: Any?) -> Date? {
        guard let milliseconds = doubleValue(value), milliseconds > 0 else { return nil }
        return Date(timeIntervalSince1970: milliseconds / 1000)
    }

    private enum QwenCloudError: Error {
        case loginRequired
        case invalidCredentials
        case requestFailed
        case network
        case apiError(String)
    }
}
