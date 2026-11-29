import Foundation

extension Notification.Name {
    static let qwenWebUsageDidUpdate = Notification.Name("qwenWebUsageDidUpdate")
}

struct QwenWebResult: Equatable {
    var usage: QwenWebUsage?
    var error: String?
    var authFailure: Bool
    var configured: Bool
    var needsFullDiskAccess: Bool = false
}

/// Cached access to the Qwen web weekly limit through the imported session.
@MainActor
enum QwenWebSession {
    static func cookies() -> [HTTPCookie] {
        guard let json = SessionSecrets.get(.qwenWebCookies) else { return [] }
        return QwenCookieCodec.decode(json)
    }

    static func store(_ cookies: [HTTPCookie]) {
        guard let json = QwenCookieCodec.encode(cookies) else { return }
        SessionSecrets.set(json, account: .qwenWebCookies)
    }

    static func clear() {
        SessionSecrets.clear(.qwenWebCookies)
        AppPreferences.qwenWebSource = .off
        Cache.shared.reset()
    }

    static func connectChromium() async -> QwenWebResult {
        do {
            return await connect(imported: try QwenBrowserCookies.chromium())
        } catch QwenBrowserCookies.ImportError.permissionDenied {
            return fdaResult()
        } catch {
            return QwenWebResult(
                usage: nil,
                error: error.localizedDescription,
                authFailure: false,
                configured: false
            )
        }
    }

    static func connectSafari() async -> QwenWebResult {
        do {
            return await connect(imported: try QwenBrowserCookies.safari())
        } catch QwenBrowserCookies.ImportError.permissionDenied {
            return fdaResult()
        } catch {
            return QwenWebResult(
                usage: nil,
                error: error.localizedDescription,
                authFailure: false,
                configured: false
            )
        }
    }

    static func connectBrowser() async -> QwenWebResult {
        let chrome = await connectChromium()
        if chrome.usage != nil || chrome.needsFullDiskAccess { return chrome }
        let safari = await connectSafari()
        if safari.usage != nil || safari.needsFullDiskAccess { return safari }
        return safari.error != nil ? safari : chrome
    }

    private static func fdaResult() -> QwenWebResult {
        QwenWebResult(
            usage: nil,
            error: L10n.tr("settings.qwen_web_fda"),
            authFailure: false,
            configured: false,
            needsFullDiskAccess: true
        )
    }

    private static func connect(imported: QwenBrowserCookies.Imported) async -> QwenWebResult {
        let result = await QwenWebApi.fetch(cookies: imported.cookies)
        guard result.usage != nil else {
            return QwenWebResult(
                usage: nil,
                error: result.error ?? L10n.tr("error.qwen_web_login"),
                authFailure: result.authFailure,
                configured: false
            )
        }
        store(result.cookies.isEmpty ? imported.cookies : result.cookies)
        AppPreferences.qwenWebSource = imported.source == "Safari" ? .safari : .chromium
        Cache.shared.adopt(result.usage)
        NotificationCenter.default.post(name: .qwenWebUsageDidUpdate, object: nil)
        return QwenWebResult(
            usage: result.usage,
            error: nil,
            authFailure: false,
            configured: true
        )
    }

    static func connectManual(_ header: String) async -> QwenWebResult {
        let cookies = QwenCookieCodec.parseHeader(header)
        guard !cookies.isEmpty else {
            return QwenWebResult(
                usage: nil,
                error: L10n.tr("settings.qwen_web_no_cookies"),
                authFailure: false,
                configured: false
            )
        }
        let result = await QwenWebApi.fetch(cookies: cookies)
        guard result.usage != nil else {
            return QwenWebResult(
                usage: nil,
                error: result.error ?? L10n.tr("error.qwen_web_login"),
                authFailure: result.authFailure,
                configured: false
            )
        }
        store(result.cookies.isEmpty ? cookies : result.cookies)
        AppPreferences.qwenWebSource = .manual
        Cache.shared.adopt(result.usage)
        NotificationCenter.default.post(name: .qwenWebUsageDidUpdate, object: nil)
        return QwenWebResult(
            usage: result.usage,
            error: nil,
            authFailure: false,
            configured: true
        )
    }

    static func cachedResult(
        source: QwenWebSource,
        now: Date = Date()
    ) -> QwenWebResult {
        guard source != .off else {
            return QwenWebResult(usage: nil, error: nil, authFailure: false, configured: false)
        }
        let cache = Cache.shared
        if let usage = cache.usage {
            return QwenWebResult(usage: usage, error: nil, authFailure: false, configured: true)
        }
        if let error = cache.error {
            return QwenWebResult(
                usage: nil,
                error: error,
                authFailure: cache.authFailedAt != nil,
                configured: true
            )
        }
        return QwenWebResult(usage: nil, error: nil, authFailure: false, configured: true)
    }

    static func needsRefresh(
        source: QwenWebSource,
        force: Bool,
        now: Date = Date()
    ) -> Bool {
        guard source != .off else { return false }
        let cache = Cache.shared
        if cache.refreshTask != nil { return false }
        if force { return true }
        if cache.usage == nil { return true }
        return now.timeIntervalSince(cache.at ?? .distantPast) >= 5 * 60
    }

    static func refreshIfNeeded(
        source: QwenWebSource,
        force: Bool,
        now: Date = Date()
    ) async {
        if let existing = Cache.shared.refreshTask {
            _ = await existing.value
            return
        }
        guard needsRefresh(source: source, force: force, now: now) else { return }
        let task = Task { @MainActor in
            await fetch(source: source, force: true, now: now)
        }
        Cache.shared.refreshTask = task
        _ = await task.value
        Cache.shared.refreshTask = nil
        NotificationCenter.default.post(name: .qwenWebUsageDidUpdate, object: nil)
    }

    static func fetch(
        source: QwenWebSource,
        force: Bool = false,
        now: Date = Date()
    ) async -> QwenWebResult {
        guard source != .off else {
            return QwenWebResult(usage: nil, error: nil, authFailure: false, configured: false)
        }
        let cookies = cookies()
        guard !cookies.isEmpty else {
            return QwenWebResult(
                usage: nil,
                error: L10n.tr("error.qwen_web_login"),
                authFailure: true,
                configured: true
            )
        }

        let cache = Cache.shared
        if !force, let usage = cache.usage,
           now.timeIntervalSince(cache.at ?? .distantPast) < 5 * 60 {
            return QwenWebResult(usage: usage, error: nil, authFailure: false, configured: true)
        }
        if !force, let failedAt = cache.authFailedAt,
           now.timeIntervalSince(failedAt) < 5 * 60 {
            return QwenWebResult(
                usage: nil,
                error: cache.error ?? L10n.tr("error.qwen_web_login"),
                authFailure: true,
                configured: true
            )
        }
        if !force, let failedAt = cache.transientFailedAt,
           now.timeIntervalSince(failedAt) < 60 {
            return QwenWebResult(
                usage: nil,
                error: cache.error ?? L10n.tr("error.qwen_web_network"),
                authFailure: false,
                configured: true
            )
        }

        let result = await QwenWebApi.fetch(cookies: cookies)
        if let usage = result.usage {
            if !result.cookies.isEmpty { store(result.cookies) }
            cache.usage = usage
            cache.at = now
            cache.authFailedAt = nil
            cache.transientFailedAt = nil
            cache.error = nil
            return QwenWebResult(usage: usage, error: nil, authFailure: false, configured: true)
        }

        let message = result.error ?? L10n.tr("error.qwen_web_network")
        cache.error = message
        if result.authFailure {
            cache.authFailedAt = now
            cache.transientFailedAt = nil
        } else {
            cache.transientFailedAt = now
        }
        return QwenWebResult(
            usage: nil,
            error: message,
            authFailure: result.authFailure,
            configured: true
        )
    }

    private final class Cache {
        static let shared = Cache()
        private let lock = NSLock()
        private var _usage: QwenWebUsage?
        private var _at: Date?
        private var _error: String?
        private var _authFailedAt: Date?
        private var _refreshTask: Task<QwenWebResult, Never>?
        private var _transientFailedAt: Date?

        var refreshTask: Task<QwenWebResult, Never>? {
            get { locked { _refreshTask } }
            set { locked { _refreshTask = newValue } }
        }

        var usage: QwenWebUsage? {
            get { locked { _usage } }
            set { locked { _usage = newValue } }
        }
        var at: Date? {
            get { locked { _at } }
            set { locked { _at = newValue } }
        }
        var error: String? {
            get { locked { _error } }
            set { locked { _error = newValue } }
        }
        var authFailedAt: Date? {
            get { locked { _authFailedAt } }
            set { locked { _authFailedAt = newValue } }
        }
        var transientFailedAt: Date? {
            get { locked { _transientFailedAt } }
            set { locked { _transientFailedAt = newValue } }
        }

        func adopt(_ value: QwenWebUsage?) {
            usage = value
            at = Date()
            error = nil
            authFailedAt = nil
            transientFailedAt = nil
        }

        func reset() {
            usage = nil
            at = nil
            error = nil
            authFailedAt = nil
            transientFailedAt = nil
        }

        private func locked<T>(_ body: () -> T) -> T {
            lock.lock()
            defer { lock.unlock() }
            return body()
        }
    }
}
