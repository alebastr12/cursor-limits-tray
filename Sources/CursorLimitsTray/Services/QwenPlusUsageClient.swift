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
        if !force, let failedAt = cache.transientFailedAt,
           now.timeIntervalSince(failedAt) < 60 {
            return QwenPlusResult(
                rows: [],
                plan: nil,
                error: cache.transientError ?? L10n.tr("error.qwen_plus_network"),
                authFailure: false,
                configured: true
            )
        }

        let credentials: QwenCredentials?
        do {
            credentials = try QwenCredentialStore.load(from: credentialsURL)
        } catch {
            return failure(error, cache: cache, now: now)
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
            return failure(error, cache: cache, now: now)
        }
        cache.authFailedAt = nil
        cache.transientFailedAt = nil

        var info = cache.userInfo
        let userInfoFailedRecently = cache.userInfoFailedAt.map {
            now.timeIntervalSince($0) < 300
        } ?? false
        let userInfoFresh = info != nil
            && now.timeIntervalSince(cache.userInfoAt ?? .distantPast) < 6 * 60 * 60
        if force || (!userInfoFailedRecently && !userInfoFresh) {
            do {
                info = try await fetchUserInfo(token: token)
                cache.userInfo = info
                cache.userInfoAt = now
                cache.userInfoFailedAt = nil
            } catch {
                // Keep a cached plan; otherwise show local usage under "Qwen".
                cache.userInfoFailedAt = now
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

        let data: Data
        let response: HTTPURLResponse
        do {
            (data, response) = try await HTTPClient.data(for: request)
        } catch {
            throw QwenCredentialError.transport
        }
        if response.statusCode == 401 || response.statusCode == 403 {
            throw QwenCredentialError.refreshRejected
        }
        guard response.statusCode == 200,
              let object = try? JSONSerialization.jsonObject(with: data),
              let info = parseUserInfo(object)
        else {
            throw QwenCredentialError.transport
        }
        return info
    }

    static func resetCacheForTests() {
        let cache = Cache.shared
        cache.userInfo = nil
        cache.userInfoAt = nil
        cache.userInfoFailedAt = nil
        cache.tokens = nil
        cache.tokensAt = nil
        cache.authFailedAt = nil
        cache.authError = nil
        cache.transientFailedAt = nil
        cache.transientError = nil
    }

    private static func failure(
        _ error: Error,
        cache: Cache,
        now: Date
    ) -> QwenPlusResult {
        let credentialError = error as? QwenCredentialError
        let isTransient: Bool
        switch credentialError {
        case .transport, .lockTimeout:
            isTransient = true
        default:
            isTransient = error is CancellationError
        }
        let message = isTransient
            ? L10n.tr("error.qwen_plus_network")
            : L10n.tr("error.qwen_plus_auth")
        if isTransient {
            cache.transientFailedAt = now
            cache.transientError = message
        } else {
            cache.authFailedAt = now
            cache.authError = message
        }
        return QwenPlusResult(
            rows: [],
            plan: nil,
            error: message,
            authFailure: !isTransient,
            configured: true
        )
    }

    private final class Cache {
        static let shared = Cache()
        private let lock = NSLock()
        private var _userInfo: QwenPlusUserInfo?
        private var _userInfoAt: Date?
        private var _userInfoFailedAt: Date?
        private var _tokens: Int?
        private var _tokensAt: Date?
        private var _authFailedAt: Date?
        private var _authError: String?
        private var _transientFailedAt: Date?
        private var _transientError: String?

        var userInfo: QwenPlusUserInfo? {
            get { locked { _userInfo } }
            set { locked { _userInfo = newValue } }
        }
        var userInfoAt: Date? {
            get { locked { _userInfoAt } }
            set { locked { _userInfoAt = newValue } }
        }
        var userInfoFailedAt: Date? {
            get { locked { _userInfoFailedAt } }
            set { locked { _userInfoFailedAt = newValue } }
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
        var transientFailedAt: Date? {
            get { locked { _transientFailedAt } }
            set { locked { _transientFailedAt = newValue } }
        }
        var transientError: String? {
            get { locked { _transientError } }
            set { locked { _transientError = newValue } }
        }

        private func locked<T>(_ body: () -> T) -> T {
            lock.lock()
            defer { lock.unlock() }
            return body()
        }
    }
}
