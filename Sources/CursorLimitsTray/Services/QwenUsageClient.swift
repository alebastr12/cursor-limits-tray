import Foundation

/// Combines the two Qwen sources into one provider snapshot.
enum QwenUsageClient {
    enum CloudCredentials {
        case manual(String)
        case imported([HTTPCookie])
    }

    static func cloudCredentials(
        cookie: String?,
        importedCookies: [HTTPCookie]
    ) -> CloudCredentials? {
        if let cookie {
            let trimmed = cookie.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return .manual(trimmed) }
        }
        if !importedCookies.isEmpty { return .imported(importedCookies) }
        return nil
    }

    static func fetch(
        cookie: String?,
        importedCookies: [HTTPCookie] = [],
        force: Bool = false,
        webSource: QwenWebSource = .off,
        now: Date = Date()
    ) async -> ProviderOutcome {
        async let plusFetch = QwenPlusUsageClient.fetch(now: now, force: force)
        var cachedWeb = await MainActor.run {
            QwenWebSession.cachedResult(source: webSource, now: now)
        }
        if webSource != .off, cachedWeb.usage == nil {
            // First poll after launch: the direct API is ~2 s. Do it inline so
            // the weekly row is present immediately, then use the cache.
            await QwenWebSession.refreshIfNeeded(source: webSource, force: true, now: now)
            cachedWeb = await MainActor.run {
                QwenWebSession.cachedResult(source: webSource, now: now)
            }
        }
        Task { @MainActor in
            if QwenWebSession.needsRefresh(source: webSource, force: force, now: now) {
                await QwenWebSession.refreshIfNeeded(source: webSource, force: force, now: now)
            }
        }

        var cloud: QwenCloudUsageClient.Result?
        if let credentials = cloudCredentials(cookie: cookie, importedCookies: importedCookies) {
            let key: String
            switch credentials {
            case .manual(let header):
                key = "manual:" + header
            case .imported(let cookies):
                key = "browser:" + (QwenCookieCodec.encode(cookies) ?? "")
            }
            let cache = CloudCache.shared
            if !force, cache.cookie == key, let cached = cache.result,
               now.timeIntervalSince(cache.at ?? .distantPast) < 5 * 60 {
                cloud = cached
            } else {
                let result: QwenCloudUsageClient.Result
                switch credentials {
                case .manual(let header):
                    result = await QwenCloudUsageClient.fetch(cookie: header, now: now)
                case .imported(let cookies):
                    result = await QwenCloudUsageClient.fetch(importedCookies: cookies, now: now)
                }
                cache.cookie = key
                cache.result = result
                cache.at = now
                cloud = result
            }
        }

        let plus = await plusFetch
        return outcome(plus: plus, cloud: cloud, web: cachedWeb)
    }

    static func outcome(
        plus: QwenPlusResult,
        cloud: QwenCloudUsageClient.Result?,
        web: QwenWebResult? = nil
    ) -> ProviderOutcome {
        let snapshot = combine(plus: plus, cloud: cloud, web: web)
        let authFailure = plus.authFailure || (cloud?.authFailure ?? false) || (web?.authFailure ?? false)
        if snapshot.rows.isEmpty, let error = snapshot.error {
            // Return no snapshot so `UsagePoller.apply` keeps the previous rows
            // and only replaces the status/error.
            return ProviderOutcome(
                snapshot: nil,
                message: error,
                authFailure: authFailure,
                source: nil
            )
        }
        if snapshot.rows.isEmpty {
            return ProviderOutcome(
                snapshot: snapshot,
                message: nil,
                authFailure: false,
                source: nil
            )
        }
        return .success(snapshot)
    }

    static func combine(
        plus: QwenPlusResult,
        cloud: QwenCloudUsageClient.Result?,
        web: QwenWebResult? = nil
    ) -> ProviderSnapshot {
        let webRow = web?.usage.map(QwenWebUsageParser.row)
        let rows = plus.rows + (webRow.map { [$0] } ?? []) + (cloud?.rows ?? [])
        var parts: [String] = []

        if plus.configured || !plus.rows.isEmpty {
            parts.append(plus.plan.map { "Qwen \($0)" } ?? "Qwen")
        }
        if web?.usage != nil {
            parts.append(L10n.tr("settings.qwen_web_source"))
        }
        if let cloud, !cloud.rows.isEmpty || cloud.plan != nil || cloud.error != nil {
            parts.append(cloud.plan.map { "Token Plan \($0)" } ?? "Token Plan")
        }
        if let error = plus.error { parts.append(error) }
        if let error = web?.error { parts.append(error) }
        if let error = cloud?.error { parts.append(error) }

        let error: String? = rows.isEmpty
            ? (plus.error ?? web?.error ?? cloud?.error)
            : nil
        return ProviderSnapshot(
            name: "Qwen",
            status: parts.joined(separator: " · "),
            rows: rows,
            fetchedAt: rows.isEmpty ? nil : Date(),
            error: error,
            informationalRowsAreLive: !plus.rows.isEmpty
        )
    }

    private final class CloudCache {
        static let shared = CloudCache()
        private let lock = NSLock()
        private var _cookie: String?
        private var _result: QwenCloudUsageClient.Result?
        private var _at: Date?

        var cookie: String? {
            get { locked { _cookie } }
            set { locked { _cookie = newValue } }
        }
        var result: QwenCloudUsageClient.Result? {
            get { locked { _result } }
            set { locked { _result = newValue } }
        }
        var at: Date? {
            get { locked { _at } }
            set { locked { _at = newValue } }
        }

        private func locked<T>(_ body: () -> T) -> T {
            lock.lock()
            defer { lock.unlock() }
            return body()
        }
    }
}
