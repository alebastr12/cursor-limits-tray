import Foundation

/// Combines the two Qwen sources into one provider snapshot.
enum QwenUsageClient {
    static func fetch(
        cookie: String?,
        force: Bool = false,
        now: Date = Date()
    ) async -> ProviderOutcome {
        async let plusFetch = QwenPlusUsageClient.fetch(now: now, force: force)

        var cloud: QwenCloudUsageClient.Result?
        if let cookie, !cookie.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let cache = CloudCache.shared
            if !force, cache.cookie == cookie, let cached = cache.result,
               now.timeIntervalSince(cache.at ?? .distantPast) < 5 * 60 {
                cloud = cached
            } else {
                let result = await QwenCloudUsageClient.fetch(cookie: cookie, now: now)
                cache.cookie = cookie
                cache.result = result
                cache.at = now
                cloud = result
            }
        }

        let plus = await plusFetch
        return outcome(plus: plus, cloud: cloud)
    }

    static func outcome(
        plus: QwenPlusResult,
        cloud: QwenCloudUsageClient.Result?
    ) -> ProviderOutcome {
        let snapshot = combine(plus: plus, cloud: cloud)
        let authFailure = plus.authFailure || (cloud?.authFailure ?? false)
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
        cloud: QwenCloudUsageClient.Result?
    ) -> ProviderSnapshot {
        let rows = plus.rows + (cloud?.rows ?? [])
        var parts: [String] = []

        if plus.configured || !plus.rows.isEmpty {
            parts.append(plus.plan.map { "Qwen \($0)" } ?? "Qwen")
        }
        if let cloud, !cloud.rows.isEmpty || cloud.plan != nil || cloud.error != nil {
            parts.append(cloud.plan.map { "Token Plan \($0)" } ?? "Token Plan")
        }
        if let error = plus.error { parts.append(error) }
        if let error = cloud?.error { parts.append(error) }

        let error: String? = rows.isEmpty ? (plus.error ?? cloud?.error) : nil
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
