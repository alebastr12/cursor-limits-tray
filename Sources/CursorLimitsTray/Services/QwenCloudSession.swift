import Foundation

struct QwenCloudImportResult: Equatable {
    var connected: Bool
    var error: String?
    var authFailure: Bool
    var needsFullDiskAccess: Bool = false
    var cookiesRead: Bool = false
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

    static func connectBrowser() async -> QwenCloudImportResult {
        await connectBrowser(
            chromium: { await connectChromium() },
            safari: { await connectSafari() }
        )
    }

    static func connectBrowser(
        chromium: () async -> QwenCloudImportResult,
        safari: () async -> QwenCloudImportResult
    ) async -> QwenCloudImportResult {
        let chromiumResult = await chromium()
        if chromiumResult.connected || chromiumResult.needsFullDiskAccess { return chromiumResult }
        // Chromium found cookies but validation/network failed: keep that
        // meaningful error instead of masking it with Safari's empty result.
        if chromiumResult.cookiesRead { return chromiumResult }
        let safariResult = await safari()
        if safariResult.connected || safariResult.needsFullDiskAccess { return safariResult }
        if safariResult.cookiesRead { return safariResult }
        return chromiumResult.error != nil ? chromiumResult : safariResult
    }

    static func connectChromium() async -> QwenCloudImportResult {
        await connectChromium(loader: { try QwenBrowserCookies.chromium(domains: ["qwencloud.com"]) })
    }

    static func connectChromium(
        loader: () throws -> QwenBrowserCookies.Imported
    ) async -> QwenCloudImportResult {
        do {
            var result = await connect(imported: try loader())
            result.cookiesRead = true
            return result
        } catch QwenBrowserCookies.ImportError.permissionDenied {
            return QwenCloudImportResult(
                connected: false,
                error: L10n.tr("settings.qwen_cloud_fda"),
                authFailure: false,
                needsFullDiskAccess: true
            )
        } catch QwenBrowserCookies.ImportError.noCookies {
            return QwenCloudImportResult(
                connected: false,
                error: L10n.tr("settings.qwen_cloud_no_cookies"),
                authFailure: false
            )
        } catch {
            return QwenCloudImportResult(
                connected: false,
                error: error.localizedDescription,
                authFailure: false
            )
        }
    }

    static func connectSafari() async -> QwenCloudImportResult {
        await connectSafari(loader: { try QwenBrowserCookies.safari(domains: ["qwencloud.com"]) })
    }

    static func connectSafari(
        loader: () throws -> QwenBrowserCookies.Imported
    ) async -> QwenCloudImportResult {
        do {
            var result = await connect(imported: try loader())
            result.cookiesRead = true
            return result
        } catch QwenBrowserCookies.ImportError.permissionDenied {
            return QwenCloudImportResult(
                connected: false,
                error: L10n.tr("settings.qwen_cloud_fda"),
                authFailure: false,
                needsFullDiskAccess: true
            )
        } catch QwenBrowserCookies.ImportError.noCookies {
            return QwenCloudImportResult(
                connected: false,
                error: L10n.tr("settings.qwen_cloud_no_cookies"),
                authFailure: false
            )
        } catch {
            return QwenCloudImportResult(
                connected: false,
                error: error.localizedDescription,
                authFailure: false
            )
        }
    }

    static func connect(imported: QwenBrowserCookies.Imported) async -> QwenCloudImportResult {
        guard !imported.cookies.isEmpty else {
            return QwenCloudImportResult(
                connected: false,
                error: L10n.tr("settings.qwen_cloud_no_cookies"),
                authFailure: false
            )
        }
        let result = await QwenCloudUsageClient.fetch(importedCookies: imported.cookies)
        guard !result.rows.isEmpty, result.error == nil else {
            let error: String
            if result.authFailure {
                error = L10n.tr("settings.qwen_cloud_session_expired")
            } else {
                error = result.error ?? L10n.tr("error.qwen_tp_no_windows")
            }
            return QwenCloudImportResult(
                connected: false,
                error: error,
                authFailure: result.authFailure
            )
        }
        guard store(imported.cookies) else {
            return QwenCloudImportResult(
                connected: false,
                error: L10n.tr("settings.qwen_cloud_save_failed"),
                authFailure: false
            )
        }
        return QwenCloudImportResult(
            connected: true,
            error: nil,
            authFailure: false
        )
    }
}
