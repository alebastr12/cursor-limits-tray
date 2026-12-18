# План реализации Alibaba Token Plan (OpenCode)

> **Для агентов:** ОБЯЗАТЕЛЬНЫЙ ПОД-SKILL: используй `superpowers:subagent-driven-development` (рекомендуется) или `superpowers:executing-plans` для выполнения плана задача за задачей. Шаги отмечай чекбоксами (`- [ ]`).

**Цель:** Показывать реальные лимиты QwenCloud Token Plan для подключения `alibaba-token-plan` в OpenCode через импорт сессии консоли QwenCloud из Chromium/Safari, сохраняя существующий провайдер `Qwen`, строки меню-бара и ручной Cookie как fallback.

**Архитектура:** Остаётся один провайдер `Qwen`. Импортированные из браузера Cookie QwenCloud сохраняются в существующий файл секретов (`0600`), для `home.qwencloud.com` и `cs-data.qwencloud.com` собираются отдельные host-scoped заголовки Cookie, сессия один раз проверяется через usage API и передаётся в существующий `QwenCloudUsageClient`. В OpenCode проверяется только наличие строки `alibaba-token-plan`; её значение не читается.

**Стек:** Swift 5.9, SwiftUI, AppKit, XCTest, URLSession, SQLite3, UserDefaults.

**Спецификация:** `docs/superpowers/specs/2026-12-18-alibaba-token-plan-opencode-design.md`

## Глобальные ограничения

- macOS 14+, Swift 5.9, только SwiftPM; новых зависимостей нет.
- Обычный polling никогда не трогает Keychain или чужой Safe Storage. Импорт из браузера запускается только по явной кнопке и может один раз запросить Chrome Safe Storage.
- Секреты приложения хранятся только в `~/Library/Application Support/TrayAILimits/secrets.json` (`0600`) через `SessionSecrets` / `FileSecretStore`.
- Никогда не показывать токены, Cookie, API-ключи или значения credential OpenCode в UI, логах или выводе тестов.
- Детект OpenCode проверяет только существование строки с `integration_id = 'alibaba-token-plan'` и `active = 1`; не разбирать и не сохранять её `value`.
- Идентификатор провайдера остаётся `Qwen`, ID строк — `qwen-tp-5h`, `qwen-tp-week`, `qwen-tp-month`.
- Ошибка облачного источника не должна обнулять строки Qwen Plus или Qwen web.
- Релиз — только после явного подтверждения пользователя.

## Фокус ревью

- **Утечка/потеря host-scoped Cookie:** gateway-Cookie не должны уходить на dashboard и наоборот; parent-domain Cookie должны попадать на оба хоста. Закрепляется тестом `testCookieHeaderScopesByHost`.
- **Приоритет ручного fallback:** сохранённый ручной Cookie должен побеждать импортированную сессию, а удаление ручного Cookie не должно стирать импортированную сессию. Закрепляется тестом `testManualCookieWinsAndRemovalLeavesImportedSession`.
- **Приватность секрета OpenCode:** детект должен работать даже при некорректном JSON в значении credential и возвращать false для неактивных строк. Закрепляется тестом `testOpenCodeDetectsAlibabaTokenPlanWithoutParsingValue`.
- **Пустой/просроченный импорт:** пустые импортированные Cookie должны давать auth-ошибку без сети и без сохранения сессии; неудачная проверка не должна перезаписывать существующую рабочую сессию. Закрепляется тестами `testImportedSessionWithoutCookiesIsAuthFailure` и `testFailedImportDoesNotStoreSession`.
- **Параллельный доступ к credential:** чтение заблокированной/WAL-базы OpenCode не должно падать и не требует значения секрета; используется тот же fallback через копию, что и в `load()`. Закрепляется тестом `testOpenCodeDetectionUsesDatabaseOverride` и существующим поведением copy fallback.

---

### Task 1: Host-scoped Cookie QwenCloud и хранение сессии

**Файлы:**
- Изменить: `Sources/CursorLimitsTray/Services/KeychainStore.swift`
- Изменить: `Sources/CursorLimitsTray/Services/SessionSecrets.swift`
- Изменить: `Sources/CursorLimitsTray/Services/FileSecretStore.swift`
- Создать: `Sources/CursorLimitsTray/Services/QwenCloudSession.swift`
- Тест: `Tests/CursorLimitsTrayTests/QwenCloudSessionTests.swift`

**Интерфейсы:**
- `KeychainStore.Account.qwenCloudCookies = "qwencloud.cookies"`; добавить в `SessionSecrets` `allCases`.
- `FileSecretStore.directoryURLOverride: URL?` — тестовый seam; если задан, `directoryURL` использует его вместо Application Support.
- `enum QwenCloudCookieHeader { static func header(for host: String, cookies: [HTTPCookie], now: Date = Date()) -> String }`
- `@MainActor enum QwenCloudSession { static func cookies() -> [HTTPCookie]; @discardableResult static func store(_ cookies: [HTTPCookie]) -> Bool; static func clearImported(); static var hasImported: Bool { get } }`
- `struct QwenCloudImportResult: Equatable { var connected: Bool; var error: String?; var authFailure: Bool; var needsFullDiskAccess: Bool = false }`

- [ ] **Шаг 1: Написать падающие тесты host scoping и хранения сессии**

```swift
// Tests/CursorLimitsTrayTests/QwenCloudSessionTests.swift
import XCTest
@testable import CursorLimitsTray

@MainActor
final class QwenCloudSessionTests: XCTestCase {
    private var tempDir: URL!

    override func setUp() {
        super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("qwencloud-session-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        FileSecretStore.directoryURLOverride = tempDir
        SessionSecrets.clearAll()
    }

    override func tearDown() {
        SessionSecrets.clearAll()
        FileSecretStore.directoryURLOverride = nil
        try? FileManager.default.removeItem(at: tempDir)
        super.tearDown()
    }

    private func cookie(_ name: String, _ value: String, domain: String, path: String = "/",
                        expires: Date? = nil) -> HTTPCookie {
        var props: [HTTPCookiePropertyKey: Any] = [
            .name: name, .value: value, .domain: domain, .path: path, .secure: "TRUE"
        ]
        if let expires { props[.expires] = expires }
        return HTTPCookie(properties: props)!
    }

    func testCookieHeaderScopesByHost() {
        let parent = cookie("parent", "p", domain: ".qwencloud.com")
        let home = cookie("home", "h", domain: "home.qwencloud.com")
        let gateway = cookie("gateway", "g", domain: "cs-data.qwencloud.com")
        let other = cookie("other", "x", domain: ".aliyun.com")
        let expired = cookie("old", "o", domain: ".qwencloud.com",
                             expires: Date(timeIntervalSince1970: 1))
        let cookies = [parent, home, gateway, other, expired]

        let homeHeader = QwenCloudCookieHeader.header(for: "home.qwencloud.com", cookies: cookies)
        let gatewayHeader = QwenCloudCookieHeader.header(for: "cs-data.qwencloud.com", cookies: cookies)

        XCTAssertTrue(homeHeader.contains("parent=p"))
        XCTAssertTrue(homeHeader.contains("home=h"))
        XCTAssertFalse(homeHeader.contains("gateway=g"))
        XCTAssertFalse(homeHeader.contains("other=x"))
        XCTAssertFalse(homeHeader.contains("old=o"))
        XCTAssertTrue(gatewayHeader.contains("parent=p"))
        XCTAssertTrue(gatewayHeader.contains("gateway=g"))
        XCTAssertFalse(gatewayHeader.contains("home=h"))
    }

    func testMostSpecificCookieWinsOnNameCollision() {
        let parent = cookie("session", "parent", domain: ".qwencloud.com")
        let home = cookie("session", "child", domain: "home.qwencloud.com")
        let header = QwenCloudCookieHeader.header(
            for: "home.qwencloud.com", cookies: [parent, home])
        XCTAssertEqual(header, "session=child")
    }

    func testSessionEncodeDecodeAndClearImported() {
        let original = cookie("session", "abc", domain: ".qwencloud.com")
        XCTAssertTrue(QwenCloudSession.store([original]))
        let decoded = QwenCloudSession.cookies()
        XCTAssertEqual(decoded.count, 1)
        XCTAssertEqual(decoded.first?.name, "session")
        XCTAssertEqual(decoded.first?.value, "abc")
        XCTAssertEqual(decoded.first?.domain, ".qwencloud.com")
        XCTAssertTrue(QwenCloudSession.hasImported)
        QwenCloudSession.clearImported()
        XCTAssertTrue(QwenCloudSession.cookies().isEmpty)
        XCTAssertFalse(QwenCloudSession.hasImported)
    }
}
```

- [ ] **Шаг 2: Запустить тесты и убедиться, что они падают**

Команда: `swift test --filter QwenCloudSessionTests`
Ожидается: ошибки компиляции из-за отсутствующих `QwenCloudCookieHeader`, `QwenCloudSession`, `.qwenCloudCookies`.

- [ ] **Шаг 3: Реализовать cookie scoping и хранение сессии**

Создать `QwenCloudSession.swift` с:
- `QwenCloudCookieHeader.header(for:cookies:now:)`: принимать Cookie для хоста, если `host == cookieDomain` (без ведущей `.`) или `host.hasSuffix("." + cookieDomain)`; отбрасывать Cookie с `expiresDate <= now`; группировать по имени Cookie, выбирать Cookie с самым длинным совпадающим доменом, затем с самым длинным path; выводить в порядке первого появления имени как `name=value`, соединяя через `"; "`.
- `QwenCloudSession.cookies()` декодирует `SessionSecrets.get(.qwenCloudCookies)` через `QwenCookieCodec.decode`.
- `QwenCloudSession.store(_:)` кодирует через `QwenCookieCodec.encode`, возвращает false при ошибке кодирования/пустом массиве, иначе вызывает `SessionSecrets.set(json, account: .qwenCloudCookies)`.
- `clearImported()` вызывает `SessionSecrets.clear(.qwenCloudCookies)`; `hasImported` проверяет `!cookies().isEmpty`.

Добавить `.qwenCloudCookies` в `KeychainStore.Account` и список `CaseIterable`. Добавить `FileSecretStore.directoryURLOverride` и использовать его в `directoryURL`, когда он non-nil. Поведение ручного `.qwenCloudCookie` не менять.

- [ ] **Шаг 4: Перезапустить тесты и убедиться, что они проходят**

Команда: `swift test --filter QwenCloudSessionTests`
Ожидается: PASS.

- [ ] **Шаг 5: Коммит**

```bash
git add Sources/CursorLimitsTray/Services/KeychainStore.swift \
  Sources/CursorLimitsTray/Services/SessionSecrets.swift \
  Sources/CursorLimitsTray/Services/FileSecretStore.swift \
  Sources/CursorLimitsTray/Services/QwenCloudSession.swift \
  Tests/CursorLimitsTrayTests/QwenCloudSessionTests.swift
git commit -m "feat: store host-scoped QwenCloud session cookies"
```

---

### Task 2: Клиент QwenCloud принимает импортированные Cookie

**Файлы:**
- Изменить: `Sources/CursorLimitsTray/Services/QwenCloudUsageClient.swift`
- Изменить: `Sources/CursorLimitsTray/Services/QwenUsageClient.swift`
- Изменить: `Sources/CursorLimitsTray/Services/ProviderFetcher.swift`
- Тест: `Tests/CursorLimitsTrayTests/QwenCloudAuthTests.swift`
- Тест: `Tests/CursorLimitsTrayTests/QwenCloudSessionTests.swift`

**Интерфейсы:**
- Использует `QwenCloudCookieHeader.header(for:cookies:now:)` и `QwenCloudSession`.
- Предоставляет:
  - `QwenCloudUsageClient.fetch(cookie: String, now: Date = Date()) async -> Result` (существующая сигнатура сохраняется).
  - `QwenCloudUsageClient.fetch(importedCookies: [HTTPCookie], now: Date = Date()) async -> Result`.
  - `enum QwenUsageClient.CloudCredentials { case manual(String), imported([HTTPCookie]) }`
  - `QwenUsageClient.cloudCredentials(cookie: String?, importedCookies: [HTTPCookie]) -> CloudCredentials?`
  - `QwenUsageClient.fetch(cookie: String?, importedCookies: [HTTPCookie] = [], force: Bool = false, webSource: QwenWebSource = .off, now: Date = Date()) async -> ProviderOutcome`
  - `ProviderFetcher.qwen(cookie: String?, importedCookies: [HTTPCookie] = [], webSource: QwenWebSource, force: Bool) async -> ProviderOutcome`

- [ ] **Шаг 1: Добавить падающие auth-тесты host-scoped заголовков и пустого импорта**

Добавить в `QwenCloudAuthTests`:

```swift
func testImportedSessionUsesHostScopedCookies() async throws {
    var homeCookie: String?
    var gatewayCookie: String?
    MockURLProtocol.handler = { request in
        if request.url?.host == "home.qwencloud.com" {
            homeCookie = request.value(forHTTPHeaderField: "Cookie")
            return (200, Data("<script>window.secToken=\"abc\"</script>".utf8))
        }
        gatewayCookie = request.value(forHTTPHeaderField: "Cookie")
        let body: [String: Any] = ["data": [
            "per5HourPercentage": 0.25, "per5HourResetTime": 1_800_000_000_000,
            "specCode": "lite"
        ]]
        return (200, try! JSONSerialization.data(withJSONObject: body))
    }
    let cookies = [
        HTTPCookie(properties: [.name: "home", .value: "1", .domain: "home.qwencloud.com", .path: "/", .secure: "TRUE"])!,
        HTTPCookie(properties: [.name: "gateway", .value: "1", .domain: "cs-data.qwencloud.com", .path: "/", .secure: "TRUE"])!
    ]
    let result = await QwenCloudUsageClient.fetch(importedCookies: cookies)
    XCTAssertEqual(result.rows.map(\.id), ["qwen-tp-5h"])
    XCTAssertTrue(homeCookie?.contains("home=1") == true)
    XCTAssertFalse(homeCookie?.contains("gateway=1") == true)
    XCTAssertTrue(gatewayCookie?.contains("gateway=1") == true)
    XCTAssertFalse(gatewayCookie?.contains("home=1") == true)
}

func testImportedSessionWithoutCookiesIsAuthFailure() async {
    let result = await QwenCloudUsageClient.fetch(importedCookies: [])
    XCTAssertTrue(result.authFailure)
    XCTAssertEqual(result.error, L10n.tr("error.qwen_tp_auth"))
    XCTAssertTrue(result.rows.isEmpty)
}
```

Добавить в `QwenCloudSessionTests`:

```swift
func testManualCookieWinsAndRemovalLeavesImportedSession() {
    let imported = cookie("session", "browser", domain: ".qwencloud.com")
    XCTAssertTrue(QwenCloudSession.store([imported]))
    SessionSecrets.set("manual=1", account: .qwenCloudCookie)

    let source = QwenUsageClient.cloudCredentials(cookie: "manual=1", importedCookies: [imported])
    guard case .manual(let header) = source else { return XCTFail("expected manual") }
    XCTAssertEqual(header, "manual=1")

    let importedSource = QwenUsageClient.cloudCredentials(cookie: nil, importedCookies: [imported])
    guard case .imported = importedSource else { return XCTFail("expected imported") }

    SessionSecrets.clear(.qwenCloudCookie)
    XCTAssertFalse(QwenCloudSession.cookies().isEmpty)
}
```

- [ ] **Шаг 2: Запустить тесты и убедиться, что они падают**

Команда: `swift test --filter QwenCloudAuthTests`
Ожидается: ошибки компиляции из-за отсутствующего `fetch(importedCookies:)`.

- [ ] **Шаг 3: Разделить заголовки в `QwenCloudUsageClient`**

- Сохранить существующий `fetch(cookie:now:)` и нормализацию строки как есть. Добавить `fetch(importedCookies:now:)`, который строит `gateway = QwenCloudCookieHeader.header(for: "cs-data.qwencloud.com", cookies:)` и `dashboard = QwenCloudCookieHeader.header(for: "home.qwencloud.com", cookies:)`. Если любой заголовок пустой, вернуть существующий результат auth-ошибки пустого Cookie (`error.qwen_tp_auth`, `authFailure: true`) без сетевого запроса.
- Вынести текущее тело в `private static func fetch(apiCookieHeader: String, dashboardCookieHeader: String, now: Date) async -> Result`. Использовать dashboard-заголовок для запроса dashboard и fallback Cookie `sec_token`; если dashboard-заголовок пустой, но gateway непустой — использовать gateway-заголовок для dashboard. Использовать gateway-заголовок для `post(...)` и поиска CSRF Cookie.
- Сохранить всю существующую обработку ошибок (`loginRequired`/`invalidCredentials` → `error.qwen_tp_auth`, сеть → `error.qwen_tp_network`).

- [ ] **Шаг 4: Подключить выбор источника в `QwenUsageClient`**

- Добавить `CloudCredentials` и `cloudCredentials(cookie:importedCookies:)`: непустой после trim ручной Cookie побеждает → `.manual(trimmed)`; иначе непустой импортированный массив → `.imported`; иначе `nil`.
- В `fetch` добавить параметр `importedCookies: [HTTPCookie] = []`. Выбирать облачный источник через `cloudCredentials`. Ключ кэша: `"manual:" + header` или `"browser:" + (QwenCookieCodec.encode(cookies) ?? "")`; при отсутствии/невалидном источнике облачный запрос пропускается, как раньше. Для `.imported` вызывать `QwenCloudUsageClient.fetch(importedCookies:now:)`, для `.manual` — `fetch(cookie:now:)`.
- Расширить `ProviderFetcher.qwen` дефолтным `importedCookies: [HTTPCookie] = []` и пробрасывать его.

- [ ] **Шаг 5: Запустить тесты и убедиться, что они проходят**

Команда: `swift test --filter QwenCloudAuthTests && swift test --filter QwenCloudSessionTests && swift test --filter QwenUsageClientTests`
Ожидается: PASS.

- [ ] **Шаг 6: Коммит**

```bash
git add Sources/CursorLimitsTray/Services/QwenCloudUsageClient.swift \
  Sources/CursorLimitsTray/Services/QwenUsageClient.swift \
  Sources/CursorLimitsTray/Services/ProviderFetcher.swift \
  Tests/CursorLimitsTrayTests/QwenCloudAuthTests.swift \
  Tests/CursorLimitsTrayTests/QwenCloudSessionTests.swift
git commit -m "feat: read QwenCloud limits from imported browser session"
```

---

### Task 3: Импорт из Chromium/Safari с проверкой

**Файлы:**
- Изменить: `Sources/CursorLimitsTray/Services/QwenBrowserCookies.swift`
- Изменить: `Sources/CursorLimitsTray/Services/SafariCookieReader.swift`
- Изменить: `Sources/CursorLimitsTray/Services/QwenCloudSession.swift`
- Тест: `Tests/CursorLimitsTrayTests/QwenCloudSessionTests.swift`

**Интерфейсы:**
- `QwenBrowserCookies.chromium()` / `safari()` сохраняют существующее поведение Qwen web.
- Новые `QwenBrowserCookies.chromium(domains: [String]) throws -> Imported` и `safari(domains: [String]) throws -> Imported`; старые методы вызывают их с `["qwen.ai", "qwen.com"]`.
- Новый `SafariCookieReader.cookies(domains: [String]) throws -> [HTTPCookie]`; старый `cookies()` вызывает его с `["qwen.ai", "qwen.com"]`.
- `@MainActor QwenCloudSession.connectBrowser() async -> QwenCloudImportResult`, плюс `connectChromium()` / `connectSafari()`.
- `@MainActor QwenCloudSession.connect(imported: QwenBrowserCookies.Imported) async -> QwenCloudImportResult` как внутренний тестовый seam.

- [ ] **Шаг 1: Написать падающий тест: неудачный импорт не сохраняет сессию**

Добавить в `QwenCloudSessionTests` с `HTTPClient.sessionOverride` + `MockURLProtocol`:

```swift
func testFailedImportDoesNotStoreSession() async {
    QwenCloudSession.clearImported()
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [MockURLProtocol.self]
    HTTPClient.sessionOverride = URLSession(configuration: config)
    defer { HTTPClient.sessionOverride = nil; MockURLProtocol.handler = nil }
    MockURLProtocol.handler = { _ in (401, Data()) }
    let result = await QwenCloudSession.connect(imported: [
        .init(cookies: [HTTPCookie(properties: [
            .name: "session", .value: "bad", .domain: ".qwencloud.com", .path: "/", .secure: "TRUE"
        ])!], source: "Chrome")
    ])
    XCTAssertFalse(result.connected)
    XCTAssertTrue(result.authFailure)
    XCTAssertFalse(QwenCloudSession.hasImported)
}
```

- [ ] **Шаг 2: Запустить тест и убедиться, что он падает**

Команда: `swift test --filter QwenCloudSessionTests`
Ожидается: ошибки компиляции из-за отсутствующих `connect(imported:)` / типа результата.

- [ ] **Шаг 3: Параметризовать чтение Cookie из браузеров**

- В `QwenBrowserCookies` добавить параметр `domains` в `chromium`/`safari` и `readProfile`. Собирать SQLite-запрос с одним условием `host_key LIKE ?` на домен (биндить `%<domain>%`), сохраняя текущую обработку ошибок. Старые `chromium()`/`safari()` оставить обёртками с `["qwen.ai", "qwen.com"]`.
- В `SafariCookieReader` добавить `cookies(domains:)` с фильтром `domains.contains { cookie.domain.contains($0) }`; старый `cookies()` вызывает `cookies(domains: ["qwen.ai", "qwen.com"])`.

- [ ] **Шаг 4: Реализовать проверку/импорт в `QwenCloudSession`**

- Добавить `@MainActor static func connect(imported: QwenBrowserCookies.Imported) async -> QwenCloudImportResult`: если массив Cookie пустой → `connected=false`, ошибка `L10n.tr("settings.qwen_cloud_no_cookies")`, `authFailure=false`; не сохранять. Иначе вызвать `QwenCloudUsageClient.fetch(importedCookies: imported.cookies)`. При непустых rows и `error == nil`: сохранить Cookie, вернуть `connected=true`. Иначе вернуть `connected=false`, `error=result.error ?? L10n.tr("error.qwen_tp_no_windows")`, `authFailure=result.authFailure`. Никогда не перезаписывать существующую рабочую сессию при ошибке.
- `connectChromium()` вызывает `QwenBrowserCookies.chromium(domains: ["qwencloud.com"])`; `ImportError.permissionDenied` → needsFDA с `L10n.tr("settings.qwen_cloud_fda")`, `noCookies` → `settings.qwen_cloud_no_cookies`, остальные ошибки → их localized description. `connectSafari()` аналогично с `QwenBrowserCookies.safari(domains:)`.
- `connectBrowser()` пробует Chromium, затем Safari, возвращает результат сразу при connected или needsFDA; иначе возвращает ошибку Safari, если она есть, иначе Chromium.

- [ ] **Шаг 5: Запустить тесты и убедиться, что они проходят**

Команда: `swift test --filter QwenCloudSessionTests && swift test --filter QwenWebTests && swift test --filter SafariCookieTests`
Ожидается: PASS.

- [ ] **Шаг 6: Коммит**

```bash
git add Sources/CursorLimitsTray/Services/QwenBrowserCookies.swift \
  Sources/CursorLimitsTray/Services/SafariCookieReader.swift \
  Sources/CursorLimitsTray/Services/QwenCloudSession.swift \
  Tests/CursorLimitsTrayTests/QwenCloudSessionTests.swift
git commit -m "feat: import QwenCloud console session from Chromium and Safari"
```

---

### Task 4: Детект OpenCode и подключение в poller

**Файлы:**
- Изменить: `Sources/CursorLimitsTray/Services/OpenCodeLocalAuth.swift`
- Изменить: `Sources/CursorLimitsTray/Services/UsagePoller.swift`
- Изменить: `Sources/CursorLimitsTray/Services/ProviderFetcher.swift` (если ещё не подключено)
- Тест: `Tests/CursorLimitsTrayTests/ProviderHTTPIntegrationTests.swift`

**Интерфейсы:**
- `OpenCodeLocalAuth.hasAlibabaTokenPlan() -> Bool` (проверяет только существование активной `integration_id = 'alibaba-token-plan'`; при сбое прямого чтения использует copy fallback).
- `UsagePoller.@Published private(set) var alibabaTokenPlanInOpenCode: Bool`
- `UsagePoller.forgetQwenCloudManualCookie()`, `UsagePoller.forgetQwenCloudImportedSession()`; `forgetQwenCloud()` очищает оба источника.
- `UsagePoller` читает импортированные Cookie через `QwenCloudSession.cookies()` на main actor до запуска параллельного fetch и передаёт их в `fetchQwenIfConfigured` / `ProviderFetcher.qwen`.

- [ ] **Шаг 1: Написать падающие тесты детекта OpenCode**

Добавить в `ProviderHTTPIntegrationTests`:

```swift
func testOpenCodeDetectsAlibabaTokenPlanWithoutParsingValue() throws {
    let dbURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("opencode-alibaba-\(UUID().uuidString).db")
    tempFiles.append(dbURL)
    var db: OpaquePointer?
    XCTAssertEqual(sqlite3_open(dbURL.path, &db), SQLITE_OK)
    defer { sqlite3_close(db) }
    let sql = #"""
    CREATE TABLE credential (
        id text PRIMARY KEY, integration_id text, label text NOT NULL,
        value text NOT NULL, active integer, time_updated integer NOT NULL
    );
    INSERT INTO credential VALUES ('a1','alibaba-token-plan','Alibaba Token Plan','not-json',1,2);
    INSERT INTO credential VALUES ('a2','alibaba-token-plan','Old','not-json',0,1);
    """#
    XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
    OpenCodeLocalAuth.databasePathOverride = dbURL.path
    XCTAssertTrue(OpenCodeLocalAuth.hasAlibabaTokenPlan())

    XCTAssertEqual(sqlite3_exec(db, "UPDATE credential SET active=0;", nil, nil, nil), SQLITE_OK)
    XCTAssertFalse(OpenCodeLocalAuth.hasAlibabaTokenPlan())
}

func testOpenCodeDetectionUsesDatabaseOverride() throws {
    let dbURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("opencode-empty-\(UUID().uuidString).db")
    tempFiles.append(dbURL)
    var db: OpaquePointer?
    XCTAssertEqual(sqlite3_open(dbURL.path, &db), SQLITE_OK)
    defer { sqlite3_close(db) }
    let sql = #"""
    CREATE TABLE credential (
        id text PRIMARY KEY, integration_id text, label text NOT NULL,
        value text NOT NULL, active integer, time_updated integer NOT NULL
    );
    """#
    XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
    OpenCodeLocalAuth.databasePathOverride = dbURL.path
    XCTAssertFalse(OpenCodeLocalAuth.hasAlibabaTokenPlan())
}
```

- [ ] **Шаг 2: Запустить тесты и убедиться, что они падают**

Команда: `swift test --filter ProviderHTTPIntegrationTests`
Ожидается: ошибка компиляции из-за отсутствующего `hasAlibabaTokenPlan()`.

- [ ] **Шаг 3: Реализовать детект OpenCode**

- Добавить `hasAlibabaTokenPlan()` / `hasCredential(integrationID:)` в `OpenCodeLocalAuth`. Запрос: `SELECT 1 FROM credential WHERE integration_id = ? AND active = 1 LIMIT 1;` с binding через SQLite; не выбирать и не разбирать `value`. Использовать `databasePaths()` и `databasePathOverride`; при сбое прямого чтения (busy/locked) использовать копию БД, как в `load()` (вынести общий helper копирования, чтобы не дублировать очистку temp-файлов).
- Отсутствие таблицы/строки/БД → false; никогда не логировать содержимое credential.

- [ ] **Шаг 4: Подключить импортированную сессию и флаг OpenCode в `UsagePoller`**

- Добавить `@Published private(set) var alibabaTokenPlanInOpenCode = false`; обновлять в `refreshConfiguredFlags()` (чтобы обновлялось при запуске и каждом refresh) через `OpenCodeLocalAuth.hasAlibabaTokenPlan()`.
- В `refresh` прочитать `let qwenImportedCookies = QwenCloudSession.cookies()` до создания async let. Расширить `qwenIsConfigured`, включив `!qwenImportedCookies.isEmpty`. Пробрасывать `importedCookies: qwenImportedCookies` через `fetchQwenIfConfigured` и `ProviderFetcher.qwen`.
- В `saveQwenCloudCookie` сохранить ручное поведение; если импортированная сессия есть, она остаётся сохранённой, но ручной Cookie побеждает. В `forgetQwenCloud()` очищать оба `.qwenCloudCookie` и `.qwenCloudCookies` (плюс существующая очистка строк/статуса). Добавить `forgetQwenCloudManualCookie()` — очищает только `.qwenCloudCookie` и вызывает `refreshNow()`; добавить `forgetQwenCloudImportedSession()` — очищает только `.qwenCloudCookies` и вызывает `refreshNow()`. Для `.qwenCloud` в `SettingsProvider` удаление по-прежнему вызывает `forgetQwenCloud()`.
- В `clearStoredSecrets` `SessionSecrets.clearAll()` уже удаляет новый account; сброс состояния оставить без изменений.

- [ ] **Шаг 5: Запустить тесты и убедиться, что они проходят**

Команда: `swift test --filter ProviderHTTPIntegrationTests && swift test --filter QwenUsageClientTests && swift test --filter ProviderVisibilityTests`
Ожидается: PASS.

- [ ] **Шаг 6: Коммит**

```bash
git add Sources/CursorLimitsTray/Services/OpenCodeLocalAuth.swift \
  Sources/CursorLimitsTray/Services/UsagePoller.swift \
  Sources/CursorLimitsTray/Services/ProviderFetcher.swift \
  Tests/CursorLimitsTrayTests/ProviderHTTPIntegrationTests.swift
git commit -m "feat: detect OpenCode Alibaba Token Plan and wire QwenCloud import"
```

---

### Task 5: UI Settings, локализация и сквозная проверка

**Файлы:**
- Изменить: `Sources/CursorLimitsTray/Views/SettingsView.swift`
- Изменить: `Resources/en.lproj/Localizable.strings`
- Изменить: `Resources/ru.lproj/Localizable.strings`
- Проверка: существующий набор тестов + локальная сборка/DMG.

**Интерфейсы:**
- Использует `QwenCloudSession.connectBrowser()`, `QwenCloudSession.hasImported`, `QwenCloudSession.clearImported()`, `poller.alibabaTokenPlanInOpenCode`, `poller.forgetQwenCloudManualCookie()`, `poller.forgetQwenCloudImportedSession()`, `poller.refreshNow()`.

- [ ] **Шаг 1: Добавить ключи локализации**

Добавить одинаковые ключи в `en` и `ru` файлы:
- `settings.qwen_cloud_browser_hint`
- `settings.qwen_cloud_browser_connect` — EN “Connect from browser”, RU «Подключить из браузера»
- `settings.qwen_cloud_browser_connecting`
- `settings.qwen_cloud_browser_connected`
- `settings.qwen_cloud_browser_failed`
- `settings.qwen_cloud_no_cookies`
- `settings.qwen_cloud_fda`
- `settings.qwen_cloud_disconnect_browser`
- `settings.qwen_cloud_opencode_hint` — обязательно указать, что в OpenCode найден Alibaba Token Plan, а лимиты читаются из сессии консоли QwenCloud, не из API-ключа.
- `settings.qwen_cloud_remove_manual` (или переиспользовать существующий `settings.qwen_remove_cookie`, если текст подходит).
Сохранить совместимость с существующими `settings.qwen_cookie_hint`, `settings.qwen_open_console`, строками сохранения/удаления ручного Cookie.

- [ ] **Шаг 2: Обновить секцию QwenCloud в SettingsView**

- Добавить state: `@State private var qwenCloudStatus: String?`, `qwenCloudStatusIsError = false`, `qwenCloudNeedsFDA = false`, `hasImportedQwenCloudSession = false`; инициализировать `hasImportedQwenCloudSession = QwenCloudSession.hasImported` в `.onAppear`.
- В `Section(L10n.tr("settings.qwen_token_plan"))`: показывать существующий hint, добавить browser hint; если `poller.alibabaTokenPlanInOpenCode` — показать caption `settings.qwen_cloud_opencode_hint`. Добавить кнопку «Подключить из браузера»: ставит статус connecting, на MainActor вызывает `QwenCloudSession.connectBrowser()`, обновляет статус/ошибку/FDA, выставляет `hasImportedQwenCloudSession = QwenCloudSession.hasImported`, при успехе `AppPreferences.qwenDisabled = false` и `poller.refreshNow()`; при успехе статус connected, при ошибке — результат или failed string + кнопка FDA при необходимости. Показывать кнопку FDA, когда `qwenCloudNeedsFDA`.
- Оставить кнопку «Открыть Token Plan» (`https://home.qwencloud.com/billing/subscription/token-plan-individual`), ручной SecureField + сохранение; кнопку удаления ручного Cookie переключить на `poller.forgetQwenCloudManualCookie()` (не полное удаление).
- Если `hasImportedQwenCloudSession` (или `QwenCloudSession.hasImported`), показать destructive-кнопку «Отключить сессию браузера»: `poller.forgetQwenCloudImportedSession()`, `hasImportedQwenCloudSession = false`, очистить статус. Убедиться, что высота/раскладка Settings помещается; Form прокручивается при необходимости.
- Не показывать значения Cookie или credential OpenCode.

- [ ] **Шаг 3: Собрать и прогнать все тесты**

Команда: `swift test`
Ожидается: все тесты проходят (минимум существующие 102 + новые); нет ошибок/предупреждений компиляции.

- [ ] **Шаг 4: Локальная ручная проверка и сборка DMG**

Запустить существующие локальные скрипты сборки/упаковки по README (например `Scripts/package-dmg.sh` после сборки приложения). Проверить:
- приложение запускается, существующие провайдеры на месте;
- в секции QwenCloud есть кнопка подключения из браузера, подсказка OpenCode при наличии `alibaba-token-plan` в локальной БД и ручной Cookie fallback;
- после входа в `home.qwencloud.com` в браузере и нажатия подключения строки Qwen показывают 5ч/неделю/месяц со временем сброса и чекбоксами меню-бара, без чтения значений ключа OpenCode и без Keychain-запросов при обычном polling.
Зафиксировать пути локального приложения/DMG и результаты проверки; релиз не публиковать.

- [ ] **Шаг 5: Коммит**

```bash
git add Sources/CursorLimitsTray/Views/SettingsView.swift \
  Resources/en.lproj/Localizable.strings \
  Resources/ru.lproj/Localizable.strings
git commit -m "feat: connect QwenCloud Token Plan from browser in settings"
```

---

## Самопроверка

- **Покрытие спецификации:** хранение/host scoping Cookie (Задача 1), проверка клиента/приоритет источников (Задача 2), импорт Chromium/Safari + FDA (Задача 3), подсказка OpenCode и poller (Задача 4), локализация Settings + ручной fallback (Задача 5), проверка/rollout (Задача 5). Изменений провайдера/иконок/ID строк нет — соответствует спецификации.
- **Проверка шагов:** в каждой задаче есть шаг с падающим тестом, интерфейсы реализации, команда целевых тестов и коммит. Тестовые seams названы в интерфейсах до использования.
- **Согласованность типов:** `QwenCloudImportResult`, `QwenCloudSession.store/connect/clearImported`, `QwenCloudUsageClient.fetch(importedCookies:)`, `QwenUsageClient.cloudCredentials`, `OpenCodeLocalAuth.hasAlibabaTokenPlan()` согласованы между задачами.
- **Тесты из фокуса ревью:** host scoping (`testCookieHeaderScopesByHost`), приоритет ручного Cookie (`testManualCookieWinsAndRemovalLeavesImportedSession`), приватность OpenCode (`testOpenCodeDetectsAlibabaTokenPlanWithoutParsingValue`), неудачный/пустой импорт (`testImportedSessionWithoutCookiesIsAuthFailure`, `testFailedImportDoesNotStoreSession`), database override (`testOpenCodeDetectionUsesDatabaseOverride`).
