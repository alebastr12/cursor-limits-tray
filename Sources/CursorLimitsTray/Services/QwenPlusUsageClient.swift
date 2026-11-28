import Foundation

struct QwenPlusUserInfo: Equatable {
    var name: String?
    var email: String?
    var memberType: String
}

struct QwenPlusResult: Equatable {
    var rows: [LimitRow]
    var plan: String?
    var error: String?
    var authFailure: Bool
    var configured: Bool
}

/// Qwen Plus (chat.qwen.ai) via Qwen Code's OAuth session.
///
/// The subscription exposes no remaining-quota API, so the rows are the plan
/// name and the locally observed token total for the last seven days. They are
/// informational only and never become menu-bar percentages.
enum QwenPlusUsageClient {
    private static let userInfoURL = URL(string: "https://auth.qwen.ai/api/oauth/userinfo")!

    static func fetch(
        now: Date = Date(),
        force: Bool = false,
        credentialsURL: URL = QwenHome.credentialsURL,
        projectsURL: URL = QwenHome.projectsURL
    ) async -> QwenPlusResult {
        let cache = Cache.shared
        if !force, let failedAt = cache.authFailedAt,
           now.timeIntervalSince(failedAt) < 300 {
            return QwenPlusResult(
                rows: [],
                plan: nil,
                error: cache.authError ?? L10n.tr("error.qwen_plus_auth"),
                authFailure: true,
                configured: true
            )
        }

        let credentials: QwenCredentials?
        do {
            credentials = try QwenCredentialStore.load(from: credentialsURL)
        } catch {
            let message = (error as? LocalizedError)?.errorDescription
                ?? L10n.tr("error.qwen_plus_auth")
            cache.authFailedAt = now
            cache.authError = message
            return QwenPlusResult(
                rows: [],
                plan: nil,
                error: message,
                authFailure: true,
                configured: true
            )
        }
        guard credentials != nil else {
            return QwenPlusResult(
                rows: [],
                plan: nil,
                error: nil,
                authFailure: false,
                configured: false
            )
        }

        let token: String
        do {
            token = try await QwenCredentialStore.validAccessToken(from: credentialsURL, now: now)
        } catch {
            let message = (error as? LocalizedError)?.errorDescription
                ?? L10n.tr("error.qwen_plus_auth")
            cache.authFailedAt = now
            cache.authError = message
            return QwenPlusResult(
                rows: [],
                plan: nil,
                error: message,
                authFailure: true,
                configured: true
            )
        }
        cache.authFailedAt = nil

        var info = cache.userInfo
        let userInfoFresh = info != nil
            && now.timeIntervalSince(cache.userInfoAt ?? .distantPast) < 6 * 60 * 60
        if force || !userInfoFresh {
            do {
                info = try await fetchUserInfo(token: token)
                cache.userInfo = info
                cache.userInfoAt = now
            } catch {
                // Keep a cached plan; otherwise show local usage under "Qwen".
                info = cache.userInfo
            }
        }
        let plan = info?.memberType.capitalized ?? "Qwen"

        var tokens = cache.tokens
        let tokensFresh = tokens != nil
            && now.timeIntervalSince(cache.tokensAt ?? .distantPast) < 5 * 60
        if force || !tokensFresh {
            tokens = QwenLocalUsage.tokensLast7Days(projectsURL: projectsURL, now: now)
            cache.tokens = tokens
            cache.tokensAt = now
        }

        return QwenPlusResult(
            rows: rows(plan: plan, tokens: tokens ?? 0),
            plan: plan,
            error: nil,
            authFailure: false,
            configured: true
        )
    }

    static func rows(plan: String, tokens: Int) -> [LimitRow] {
        [
            LimitRow(
                id: "qwen-plus-plan",
                title: L10n.tr("limit.qwen_plan"),
                detail: "Qwen Code",
                percentUsed: nil,
                remainingLabel: plan,
                resetLabel: nil
            ),
            LimitRow(
                id: "qwen-plus-week",
                title: L10n.tr("limit.qwen_week_tokens"),
                detail: L10n.tr("limit.qwen_rolling_7d"),
                percentUsed: nil,
                remainingLabel: QwenLocalUsage.formatTokens(tokens),
                resetLabel: nil
            )
        ]
    }

    static func parseUserInfo(_ object: Any) -> QwenPlusUserInfo? {
        guard let root = object as? [String: Any],
              let member = root["member_type"] as? String ?? root["memberType"] as? String,
              !member.isEmpty
        else { return nil }
        return QwenPlusUserInfo(
            name: root["name"] as? String,
            email: root["email"] as? String,
            memberType: member
        )
    }

    private static func fetchUserInfo(token: String) async throws -> QwenPlusUserInfo {
        var request = URLRequest(url: userInfoURL)
        request.timeoutInterval = 15
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(QwenHome.userAgent, forHTTPHeaderField: "User-Agent")

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse,
              http.statusCode == 200,
              let object = try? JSONSerialization.jsonObject(with: data),
              let info = parseUserInfo(object)
        else {
            throw QwenCredentialError.invalidResponse
        }
        return info
    }

    private final class Cache {
        static let shared = Cache()
        private let lock = NSLock()
        private var _userInfo: QwenPlusUserInfo?
        private var _userInfoAt: Date?
        private var _tokens: Int?
        private var _tokensAt: Date?
        private var _authFailedAt: Date?
        private var _authError: String?

        var userInfo: QwenPlusUserInfo? {
            get { locked { _userInfo } }
            set { locked { _userInfo = newValue } }
        }
        var userInfoAt: Date? {
            get { locked { _userInfoAt } }
            set { locked { _userInfoAt = newValue } }
        }
        var tokens: Int? {
            get { locked { _tokens } }
            set { locked { _tokens = newValue } }
        }
        var tokensAt: Date? {
            get { locked { _tokensAt } }
            set { locked { _tokensAt = newValue } }
        }
        var authFailedAt: Date? {
            get { locked { _authFailedAt } }
            set { locked { _authFailedAt = newValue } }
        }
        var authError: String? {
            get { locked { _authError } }
            set { locked { _authError = newValue } }
        }

        private func locked<T>(_ body: () -> T) -> T {
            lock.lock()
            defer { lock.unlock() }
            return body()
        }
    }
}
