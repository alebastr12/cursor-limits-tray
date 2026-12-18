import Foundation

struct QwenCloudImportResult: Equatable {
    var connected: Bool
    var error: String?
    var authFailure: Bool
    var needsFullDiskAccess: Bool = false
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
        let chromium = await connectChromium()
        if chromium.connected || chromium.needsFullDiskAccess { return chromium }
        let safari = await connectSafari()
        if safari.connected || safari.needsFullDiskAccess { return safari }
        return safari.error != nil ? safari : chromium
    }

    static func connectChromium() async -> QwenCloudImportResult {
        do {
            return await connect(imported: try QwenBrowserCookies.chromium(domains: ["qwencloud.com"]))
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
        do {
            return await connect(imported: try QwenBrowserCookies.safari(domains: ["qwencloud.com"]))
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
            return QwenCloudImportResult(
                connected: false,
                error: result.error ?? L10n.tr("error.qwen_tp_no_windows"),
                authFailure: result.authFailure
            )
        }
        store(imported.cookies)
        return QwenCloudImportResult(
            connected: true,
            error: nil,
            authFailure: false
        )
    }
}
