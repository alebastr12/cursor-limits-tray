# Qwen + Menu-Bar Toggles Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Add a combined Qwen provider (Plus plan/local usage + QwenCloud Token Plan) and per-row/per-provider menu-bar visibility toggles.

**Architecture:** One `qwen` provider assembles rows from two independent sources. Qwen Plus reads `$QWEN_HOME/subscription_credentials.json`, refreshes the OAuth token under the same lock Qwen Code uses, and scans local JSONL usage. QwenCloud Token Plan uses a manually pasted console Cookie and the public dashboard gateway. A small `MenuBarVisibility` store filters `MenuBarPresenter` segments; the popover edits it with checkboxes.

**Tech Stack:** Swift 5.9, SwiftUI, AppKit, XCTest, URLSession, FileManager/POSIX locking, UserDefaults.

**Spec:** `docs/superpowers/specs/2026-11-28-qwen-and-menubar-toggles-design.md`

## Global Constraints

- macOS 14+, Swift 5.9, SwiftPM only; no new dependencies.
- Normal path never touches Keychain or foreign Safe Storage. QwenCloud Cookie lives in `FileSecretStore` (0600).
- Never write Qwen Code credentials without: `<file>.lock` directory lock (stale 60 s), re-read under lock, revision + refresh-token compare-and-swap, atomic temp-file rename, mode 0600.
- Qwen Plus has **no percentage**: informational rows only, never a menu-bar segment.
- Token Plan percentages are fractions of 1.0 → multiply by 100; reset times are epoch ms.
- Form encoding must preserve `+` and reserved characters (no `URLComponents`).
- A failing source must not blank a working source; `snapshot.error` only when no rows remain.
- Manual Refresh bypasses all Qwen caches; timer polling uses them.
- Release only after explicit user confirmation.

## Review Focus

- **Credential corruption:** a refresh must never overwrite a token another Qwen Code process just wrote, and must never truncate the file.
- **Expired Token Plan Cookie:** must produce a clear auth error, not 0% or invented windows.
- **Plus-only visibility:** percent-less Qwen rows must stay visible after auth/network failure, without making Claude’s empty placeholder visible.
- **Toggle correctness:** hidden rows/providers must disappear from the menu bar immediately, and a hidden provider must not raise the warning triangle.
- **Form encoding:** `+`, `%`, `/`, spaces, and `sec_token` must survive the gateway POST; a silent encoding bug yields an empty but “successful” response.

---

### Task 1: Provider identity, snapshot slot, and visibility store

**Files:**
- Create: `Sources/CursorLimitsTray/Models/MenuBarVisibility.swift`
- Modify: `Sources/CursorLimitsTray/Models/MenuBarSegment.swift`
- Modify: `Sources/CursorLimitsTray/Models/UsageModels.swift`
- Modify: `Sources/CursorLimitsTray/Services/MenuBarPresenter.swift`
- Test: `Tests/CursorLimitsTrayTests/MenuBarVisibilityTests.swift`

**Interfaces:**
- Produces:
  - `MenuBarSegment.Provider.qwen`, `var id: String`, `resourceName "ProviderQwen"`, fallback `"sparkles"`, accessibility `"Qwen"`.
  - `UsageSnapshot.qwen: ProviderSnapshot` with a default in `empty` and `demo`.
  - `MenuBarVisibility.Selection` (`hiddenProviders: Set<String>`, `hiddenRows: Set<String>`, `static let allVisible`, `isProviderVisible(_:)`, `isRowVisible(provider:rowID:)`).
  - `MenuBarVisibility` (`@MainActor`, `shared`, `@Published private(set) var selection`, `setProvider(_:visible:)`, `setRow(provider:rowID:visible:)`, `init(defaults:)`).
  - `MenuBarPresenter.make(..., qwenConnected: Bool = false, visibility: MenuBarVisibility.Selection = .allVisible)` and `Output.qwenSeverity`.

- [ ] **Step 1: Write the failing tests**

```swift
// Tests/CursorLimitsTrayTests/MenuBarVisibilityTests.swift
import XCTest
@testable import CursorLimitsTray

@MainActor
final class MenuBarVisibilityTests: XCTestCase {
    func testDefaultsShowEverything() {
        let selection = MenuBarVisibility.Selection.allVisible
        XCTAssertTrue(selection.isProviderVisible(.cursor))
        XCTAssertTrue(selection.isRowVisible(provider: .qwen, rowID: "qwen-tp-week"))
    }

    func testProviderAndRowCanBeHiddenIndependently() {
        var selection = MenuBarVisibility.Selection.allVisible
        selection.hiddenProviders.insert("qwen")
        selection.hiddenRows.insert("cursor|c1")
        XCTAssertFalse(selection.isProviderVisible(.qwen))
        XCTAssertFalse(selection.isRowVisible(provider: .qwen, rowID: "qwen-tp-week"))
        XCTAssertFalse(selection.isRowVisible(provider: .cursor, rowID: "c1"))
        XCTAssertTrue(selection.isRowVisible(provider: .cursor, rowID: "c2"))
    }

    func testPresenterSkipsHiddenRowsAndProvider() {
        let snapshot = UsageSnapshot(
            cursor: .init(name: "Cursor", status: "", rows: [
                LimitRow(id: "c1", title: "5h", detail: "", percentUsed: 20, remainingLabel: nil, resetLabel: nil),
                LimitRow(id: "c2", title: "week", detail: "", percentUsed: 40, remainingLabel: nil, resetLabel: nil)
            ], fetchedAt: nil, error: nil),
            chatGPT: .init(name: "ChatGPT", status: "", rows: [], fetchedAt: nil, error: nil),
            claude: .init(name: "Claude", status: "", rows: [], fetchedAt: nil, error: nil),
            openCodeGo: .init(name: "OpenCode Go", status: "", rows: [], fetchedAt: nil, error: nil),
            qwen: .init(name: "Qwen", status: "", rows: [
                LimitRow(id: "qwen-tp-week", title: "week", detail: "", percentUsed: 10, remainingLabel: nil, resetLabel: nil)
            ], fetchedAt: nil, error: nil),
            isDemo: false
        )
        var selection = MenuBarVisibility.Selection.allVisible
        selection.hiddenRows.insert("cursor|c1")
        selection.hiddenProviders.insert("qwen")
        let output = MenuBarPresenter.make(
            snapshot: snapshot, cursorConnected: true, chatGPTConnected: false,
            claudeConnected: false, openCodeGoConnected: false, qwenConnected: true,
            visibility: selection)
        XCTAssertEqual(output.segments.map(\.remainingPercent), [60])
        XCTAssertEqual(output.cursorSeverity, .ok)
        XCTAssertEqual(output.qwenSeverity, .unknown)
    }

    func testHiddenProviderStoresSurviveRecreation() {
        let defaults = UserDefaults(suiteName: "MenuBarVisibilityTests-\(UUID().uuidString)")!
        let store = MenuBarVisibility(defaults: defaults)
        store.setProvider(.qwen, visible: false)
        store.setRow(provider: .cursor, rowID: "c1", visible: false)
        let recreated = MenuBarVisibility(defaults: defaults)
        XCTAssertFalse(recreated.selection.isProviderVisible(.qwen))
        XCTAssertFalse(recreated.selection.isRowVisible(provider: .cursor, rowID: "c1"))
    }
}
```

- [ ] **Step 2: Run tests to verify they fail**

Run: `swift test --filter MenuBarVisibilityTests`
Expected: compile error (`MenuBarVisibility`, `.qwen`, `qwen:` not found).

- [ ] **Step 3: Implement the store and identity**

Create `MenuBarVisibility.swift`: `Selection` is a pure `Equatable` value; store persists two arrays (`menuBar.hiddenProviders`, `menuBar.hiddenRows`) with row keys `"<provider.id>|<rowID>"`. `setProvider`/`setRow` update `@Published selection` and `UserDefaults`. Add `.qwen` and `id` to `MenuBarSegment.Provider`, `qwen` to `UsageSnapshot` (default `.init(name: "Qwen", ...)`), demo rows `qwen-plus-plan` + one Token Plan row, and the presenter filtering. `remainingMeters` takes the selection and skips hidden rows.

- [ ] **Step 4: Run tests and the existing presenter tests**

Run: `swift test --filter 'MenuBarVisibilityTests|MenuBarPresenterTests|SmokeTests'`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add Sources/CursorLimitsTray/Models/MenuBarVisibility.swift \
  Sources/CursorLimitsTray/Models/MenuBarSegment.swift \
  Sources/CursorLimitsTray/Models/UsageModels.swift \
  Sources/CursorLimitsTray/Services/MenuBarPresenter.swift \
  Tests/CursorLimitsTrayTests/MenuBarVisibilityTests.swift
git commit -m "feat: add menu-bar visibility store and Qwen provider identity"
```

---

### Task 2: Percent-less Qwen rows count as live data

**Files:**
- Modify: `Sources/CursorLimitsTray/Models/UsageModels.swift`
- Modify: `Sources/CursorLimitsTray/Models/ProviderActivity.swift`
- Modify: `Sources/CursorLimitsTray/Services/UsagePoller.swift`
- Test: `Tests/CursorLimitsTrayTests/ProviderVisibilityTests.swift`

**Interfaces:**
- Produces: `ProviderSnapshot.informationalRowsAreLive: Bool` (default `false`); `ProviderActivity.ID.qwen`; `isVisible`/`markSuccess` treat `percent row || informationalRowsAreLive` as live; warning gated by `MenuBarVisibility.shared.selection.isProviderVisible`.

- [ ] **Step 1: Write failing tests**

```swift
func testQwenInformationalRowsAreVisibleAfterFailure() {
    let plus = ProviderSnapshot(
        name: "Qwen", status: "", fetchedAt: Date(),
        rows: [LimitRow(id: "qwen-plus-plan", title: "План", detail: "", percentUsed: nil,
                        remainingLabel: "Plus", resetLabel: nil)],
        error: nil, informationalRowsAreLive: true)
    XCTAssertTrue(ProviderActivity.isVisible(id: .qwen, connected: false, snapshot: plus))
}

func testPlaceholderRowWithoutPercentIsStillNotEnough() { /* existing test unchanged */ }
```

- [ ] **Step 2: Run to verify failure**

Run: `swift test --filter ProviderVisibilityTests`
Expected: `informationalRowsAreLive` / `.qwen` not found.

- [ ] **Step 3: Implement**

Add the flag with a default value so existing initializers compile. Update `isVisible` and `markSuccess` to `hasPercentRow || snapshot.informationalRowsAreLive`. Add `.qwen` to `ProviderActivity.ID`. In `publishMenuBar`, pass `qwenConnected`; in `updateProviderWarning`, add Qwen and require `MenuBarVisibility.shared.selection.isProviderVisible(.qwen)` (and the same master gate for the other providers).

- [ ] **Step 4: Run tests**

Run: `swift test --filter 'ProviderVisibilityTests|MenuBarPresenterTests'`
Expected: PASS, including the unchanged Claude placeholder test.

- [ ] **Step 5: Commit**

```bash
git add Sources/CursorLimitsTray/Models/UsageModels.swift \
  Sources/CursorLimitsTray/Models/ProviderActivity.swift \
  Sources/CursorLimitsTray/Services/UsagePoller.swift \
  Tests/CursorLimitsTrayTests/ProviderVisibilityTests.swift
git commit -m "feat: keep informational Qwen rows visible"
```

---

### Task 3: Qwen home, OAuth refresh, lock, and atomic credential write

**Files:**
- Create: `Sources/CursorLimitsTray/Services/QwenHome.swift`
- Create: `Sources/CursorLimitsTray/Services/QwenCredentialStore.swift`
- Test: `Tests/CursorLimitsTrayTests/QwenCredentialTests.swift`

**Interfaces:**
- Produces:
  - `QwenHome.directory`, `.credentialsURL`, `.projectsURL`, `.version`, `.userAgent`.
  - `QwenCredentials` (`revision`, `accessToken`, `refreshToken`, `expiresAt`).
  - `QwenTokenResponse` (`accessToken`, `refreshToken`, `expiresIn`).
  - `QwenCredentialError` (`.missing`, `.unreadable`, `.refreshRejected`, `.invalidResponse`).
  - `QwenCredentialStore.load(from:) throws -> QwenCredentials?`.
  - `QwenCredentialStore.validAccessToken(from:now:refresh:) async throws -> String`.
  - `QwenCredentialStore.save(_:to:expected:) throws`.
  - `QwenFileLock.withLock(at:timeout:body:) throws -> T`.

- [ ] **Step 1: Write failing tests**

```swift
final class QwenCredentialTests: XCTestCase {
    private var dir: URL!
    private var file: URL!
    override func setUp() {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        file = dir.appendingPathComponent("subscription_credentials.json")
    }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    private func write(_ json: String) { try! json.data(using: .utf8)!.write(to: file) }

    func testLoadsTokenAndExpiry() throws {
        write(#"{"revision":"r1","models":["qwen4-max"],"tokens":{"access_token":"a","refresh_token":"r","token_type":"Bearer","scope":"x","expires_in":900,"expiresAt":2000000000000}}"#)
        let creds = try XCTUnwrap(QwenCredentialStore.load(from: file))
        XCTAssertEqual(creds.accessToken, "a")
        XCTAssertEqual(creds.refreshToken, "r")
        XCTAssertEqual(creds.revision, "r1")
    }

    func testRefreshesOnlyWhenExpiredAndPreservesUnknownKeys() async throws {
        write(#"{"revision":"r1","models":["qwen4-max"],"modelMetadata":["m"],"tokens":{"access_token":"old","refresh_token":"r1","token_type":"Bearer","scope":"x","expires_in":900,"expiresAt":1000}}"#)
        var calls = 0
        let token = try await QwenCredentialStore.validAccessToken(
            from: file, now: Date(timeIntervalSince1970: 10), refresh: { rt in
                calls += 1
                XCTAssertEqual(rt, "r1")
                return QwenTokenResponse(accessToken: "new", refreshToken: "r2", expiresIn: 900)
            })
        XCTAssertEqual(token, "new")
        XCTAssertEqual(calls, 1)
        let object = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as! [String: Any]
        XCTAssertEqual(object["models"] as? [String], ["qwen4-max"])
        let tokens = object["tokens"] as! [String: Any]
        XCTAssertEqual(tokens["access_token"] as? String, "new")
        XCTAssertEqual(tokens["refresh_token"] as? String, "r2")
    }

    func testRefusesToOverwriteChangedRevision() throws {
        write(#"{"revision":"r1","tokens":{"access_token":"old","refresh_token":"r1","expiresAt":1000}}"#)
        let expected = try XCTUnwrap(QwenCredentialStore.load(from: file))
        write(#"{"revision":"r2","tokens":{"access_token":"other","refresh_token":"r9","expiresAt":1000}}"#)
        XCTAssertThrowsError(try QwenCredentialStore.save(
            QwenTokenResponse(accessToken: "new", refreshToken: "r2", expiresIn: 900),
            to: file, expected: expected))
    }

    func testExpiredTokenWithChangedFileUsesTheNewFile() async throws {
        write(#"{"revision":"r1","tokens":{"access_token":"old","refresh_token":"r1","expiresAt":1000}}"#)
        var calls = 0
        let token = try await QwenCredentialStore.validAccessToken(
            from: file, now: Date(timeIntervalSince1970: 10), refresh: { _ in
                calls += 1
                try #"{"revision":"r2","tokens":{"access_token":"fresh","refresh_token":"r2","expiresAt":9999999999999}}"#
                    .data(using: .utf8)!.write(to: self.file)
                return QwenTokenResponse(accessToken: "ours", refreshToken: "r3", expiresIn: 900)
            })
        XCTAssertEqual(token, "fresh")
        XCTAssertEqual(calls, 1)
    }

    func testFileLockRejectsSecondHolder() throws {
        try QwenFileLock.withLock(at: file, timeout: 0.3) {
            XCTAssertThrowsError(try QwenFileLock.withLock(at: file, timeout: 0.1) {})
        }
    }
}
```

- [ ] **Step 2: Run to verify failure**

Run: `swift test --filter QwenCredentialTests`
Expected: types not found.

- [ ] **Step 3: Implement**

`QwenHome` resolves `QWEN_HOME` (absolute or `~`-prefixed) else `~/.qwen`; version from `bin/qwen/version.txt`; UA `QwenCode/<version> (darwin; arm64)`.

`QwenCredentialStore.load` parses `[String: Any]`, requires `tokens.access_token` / `refresh_token`; `expiresAt` is ms since epoch. `validAccessToken`:
1. load; nil → `.missing`.
2. if `expiresAt.timeIntervalSince(now) > 60` → return token.
3. `QwenFileLock.withLock` then re-load.
4. if the re-read token is now fresh → return it (another process refreshed).
5. call `refresh(refreshToken)`; on 400 `invalid_grant` → `.refreshRejected`.
6. `save(response, to:, expected: re-read)`.

`save` re-reads, compares `revision` + `tokens.refresh_token` to `expected`; mismatch → throw `.refreshRejected` (caller re-loads). Otherwise mutate only `tokens` (`access_token`, `refresh_token`, `expires_in`, `expiresAt = now + expires_in*1000`, keep `token_type`/`scope` if present), write JSON to `file.tmp-<uuid>` with `0600`, `fsync`, rename. `QwenOAuth.refresh` POSTs form data to `https://auth.qwen.ai/api/oauth/token` with UA.

`QwenFileLock` creates `<file>.lock` with `FileManager.createDirectory`; on EEXIST, remove if `mtime` older than 60 s, retry every 100 ms until timeout; `defer` removes the directory.

- [ ] **Step 4: Run tests**

Run: `swift test --filter QwenCredentialTests`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add Sources/CursorLimitsTray/Services/QwenHome.swift \
  Sources/CursorLimitsTray/Services/QwenCredentialStore.swift \
  Tests/CursorLimitsTrayTests/QwenCredentialTests.swift
git commit -m "feat: refresh Qwen Code credentials safely"
```

---

### Task 4: Local Qwen Code token aggregation

**Files:**
- Create: `Sources/CursorLimitsTray/Services/QwenLocalUsage.swift`
- Test: `Tests/CursorLimitsTrayTests/QwenLocalUsageTests.swift`

**Interfaces:**
- Produces: `QwenLocalUsage.tokensLast7Days(projectsURL:now:) -> Int`; `QwenLocalUsage.formatTokens(_:) -> String`.

- [ ] **Step 1: Write failing test**

```swift
func testSumsOnlyLastSevenDaysAndTokenFields() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let project = root.appendingPathComponent("-Users-me")
    try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
    let now = ISO8601DateFormatter().date(from: "2026-11-28T12:00:00Z")!
    let old = "2026-11-01T12:00:00.000Z"
    let recent = "2026-11-27T12:00:00.000Z"
    let lines = [
        #"{"type":"assistant","timestamp":"\#(recent)","message":{"usage":{"input_tokens":100,"output_tokens":20,"cache_read_input_tokens":5,"cache_creation_input_tokens":1}}}"#,
        #"{"type":"assistant","timestamp":"\#(old)","message":{"usage":{"input_tokens":999,"output_tokens":999}}}"#,
        #"{"type":"user","timestamp":"\#(recent)","message":{"usage":{"input_tokens":999}}}"#,
        "not-json"
    ]
    try lines.joined(separator: "\n").write(to: project.appendingPathComponent("s.jsonl"), atomically: true, encoding: .utf8)
    XCTAssertEqual(QwenLocalUsage.tokensLast7Days(projectsURL: root, now: now), 126)
}
```

- [ ] **Step 2: Run to verify failure**

Run: `swift test --filter QwenLocalUsageTests`
Expected: `QwenLocalUsage` not found.

- [ ] **Step 3: Implement**

Recursively enumerate `**/*.jsonl`, read line by line, `JSONSerialization`, accept `type == "assistant"` and `message.usage` (or top-level `usage`), parse ISO-8601 with/without fractional seconds, sum four token keys when the timestamp is `>= now - 7 days`. Ignore malformed lines and files. `formatTokens`: `< 1_000_000` → `"12.3K"`, else `"61.8M"` (one decimal, trim `.0`).

- [ ] **Step 4: Run tests**

Run: `swift test --filter QwenLocalUsageTests`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add Sources/CursorLimitsTray/Services/QwenLocalUsage.swift \
  Tests/CursorLimitsTrayTests/QwenLocalUsageTests.swift
git commit -m "feat: aggregate local Qwen Code token usage"
```

---

### Task 5: Qwen Plus client (plan + rows + caches)

**Files:**
- Create: `Sources/CursorLimitsTray/Services/QwenPlusUsageClient.swift`
- Test: `Tests/CursorLimitsTrayTests/QwenPlusTests.swift`

**Interfaces:**
- Consumes: `QwenCredentialStore`, `QwenLocalUsage`, `QwenHome`.
- Produces:
  - `QwenPlusUserInfo` (`name`, `email`, `memberType`).
  - `QwenPlusResult` (`rows`, `plan`, `error`, `authFailure`, `configured`).
  - `QwenPlusUsageClient.fetch(now:force:credentialsURL:projectsURL:) async -> QwenPlusResult` (URLs default to `QwenHome`; tests inject temp paths).
  - `QwenPlusUsageClient.rows(plan:tokens:) -> [LimitRow]`.
  - `QwenPlusUsageClient.parseUserInfo(_:) -> QwenPlusUserInfo?`.

- [ ] **Step 1: Write failing tests**

```swift
func testPlanAndTokenRowsHaveNoPercent() {
    let rows = QwenPlusUsageClient.rows(plan: "Plus", tokens: 61_800_000)
    XCTAssertEqual(rows.map(\.id), ["qwen-plus-plan", "qwen-plus-week"])
    XCTAssertNil(rows[0].percentUsed)
    XCTAssertNil(rows[1].percentUsed)
    XCTAssertEqual(rows[0].remainingLabel, "Plus")
    XCTAssertEqual(rows[1].remainingLabel, "61.8M")
}

func testParsesUserInfo() {
    let info = QwenPlusUsageClient.parseUserInfo([
        "sub": "x", "name": "A", "email": "a@b.c", "member_type": "plus"
    ])
    XCTAssertEqual(info?.memberType, "plus")
    XCTAssertEqual(info?.email, "a@b.c")
}

func testMissingCredentialsIsNotAnError() async {
    let missing = FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString)
        .appendingPathComponent("subscription_credentials.json")
    let result = await QwenPlusUsageClient.fetch(
        now: Date(), force: true, credentialsURL: missing, projectsURL: missing)
    XCTAssertTrue(result.rows.isEmpty)
    XCTAssertFalse(result.configured)
    XCTAssertNil(result.error)
}
```

- [ ] **Step 2: Run to verify failure**

Run: `swift test --filter QwenPlusTests`
Expected: `QwenPlusUsageClient` not found.

- [ ] **Step 3: Implement**

`fetch`:
1. `QwenCredentialStore.load(from: QwenHome.credentialsURL)`; nil → `QwenPlusResult(rows: [], configured: false)`.
2. Auth failure cache (`UserDefaults` key `qwen.plus.authFailedAt`): if < 5 min and `!force`, return cached error result.
3. `validAccessToken`; on error set cache, return configured + error + `authFailure`.
4. Userinfo cache (`qwen.plus.userInfo` JSON + `qwen.plus.userInfoAt`): reuse < 6 h unless `force`; else GET `https://auth.qwen.ai/api/oauth/userinfo` with `Authorization: Bearer`, UA, 15 s timeout. On failure use cached info if present; otherwise fall back to plan `"Qwen"` and keep the token rows (a userinfo outage must not hide local usage).
5. Tokens: cached in memory (`lastTokens`, `lastScanAt`) for 5 min unless `force`; else `QwenLocalUsage.tokensLast7Days(projectsURL: QwenHome.projectsURL, now: now)`.
6. Return `rows(plan: info.memberType.capitalized, tokens: tokens)`, `configured: true`.
Use an `NSLock` around the in-memory scan cache.

- [ ] **Step 4: Run tests**

Run: `swift test --filter QwenPlusTests`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add Sources/CursorLimitsTray/Services/QwenPlusUsageClient.swift \
  Tests/CursorLimitsTrayTests/QwenPlusTests.swift
git commit -m "feat: read Qwen Plus plan and local usage"
```

---

### Task 6: QwenCloud Token Plan client

**Files:**
- Create: `Sources/CursorLimitsTray/Services/QwenCloudUsageClient.swift`
- Test: `Tests/CursorLimitsTrayTests/QwenCloudTests.swift`

**Interfaces:**
- Produces:
  - `QwenCloudUsageClient.Result` (`rows`, `plan`, `error`, `authFailure`).
  - `fetch(cookie:now:) async -> Result`.
  - `formEncode(_ pairs: [(String, String)]) -> Data`.
  - `parseUsage(_ object: Any, now: Date) -> (rows: [LimitRow], plan: String?)`.
  - `secToken(fromHTML:) -> String?`; `isLoginPage(_ html: String) -> Bool`.

- [ ] **Step 1: Write failing tests**

```swift
func testFormEncodingPreservesReservedCharacters() {
    let body = String(data: QwenCloudUsageClient.formEncode([
        ("sec_token", "a+b/c% d"), ("params", #"{"X":"1+2"}"#)
    ]), encoding: .utf8)!
    XCTAssertTrue(body.contains("sec_token=a%2Bb%2Fc%25%20d"))
    XCTAssertTrue(body.contains("params=%7B%22X%22%3A%221%2B2%22%7D"))
}

func testParsesNestedStringifiedUsage() {
    let inner = #"{"per5HourPercentage":0.25,"per5HourResetTime":1800000000000,"per1WeekPercentage":0.5,"per1WeekResetTime":1800604800000}"#
    let envelope: [String: Any] = ["data": ["DataV2": ["data": inner]]]
    let parsed = QwenCloudUsageClient.parseUsage(envelope, now: Date(timeIntervalSince1970: 100))
    XCTAssertEqual(parsed.rows.map(\.percentUsed), [25, 50])
    XCTAssertEqual(parsed.rows.map(\.id), ["qwen-tp-5h", "qwen-tp-week"])
}

func testMonthlyOnly() {
    let parsed = QwenCloudUsageClient.parseUsage(
        ["data": ["per1MonthPercentage": 0.1, "per1MonthResetTime": 1800000000000]],
        now: Date(timeIntervalSince1970: 100))
    XCTAssertEqual(parsed.rows.map(\.percentUsed), [10])
}

func testExtractsSecTokenFromHTMLAndCookie() {
    XCTAssertEqual(QwenCloudUsageClient.secToken(fromHTML: #"window.x={"secToken":"abc"}"#), "abc")
}

func testLoginPageDetection() {
    XCTAssertTrue(QwenCloudUsageClient.isLoginPage("<script src=\"https://passport.alibabacloud.com/x\"></script>"))
    XCTAssertFalse(QwenCloudUsageClient.isLoginPage("<html><body>token plan</body></html>"))
}
```

- [ ] **Step 2: Run to verify failure**

Run: `swift test --filter QwenCloudTests`
Expected: `QwenCloudUsageClient` not found.

- [ ] **Step 3: Implement**

Constants from the spec. `fetch`:
1. normalize Cookie (trim, strip `Cookie:` prefix).
2. GET dashboard with Cookie; detect login HTML → auth error; extract sec_token from HTML; fallbacks: cookie `sec_token`, `/tool/user/info.json` recursive key search.
3. POST usage with form fields in order (`product`, `action`, `sec_token`, `region`, `language`, `params`); headers Cookie/Origin/Referer/X-Requested-With/CSRF.
4. Parse usage; if empty rows → error “нет данных”.
5. POST subscription (optional, failure ignored) with `commodityCode`; extract `specCode`/`planName`.
6. HTTP 401/403 or `success == false` with `NOT_LOGIN` → auth error.
`parseUsage` recursively expands stringified JSON, finds keys case-insensitively, handles `per5Hour`, `per1Week`, `per1Month`, maps fractions ×100 and ms dates. `secToken` uses the five regexes from the spec; returns nil for login pages.

- [ ] **Step 4: Run tests**

Run: `swift test --filter QwenCloudTests`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add Sources/CursorLimitsTray/Services/QwenCloudUsageClient.swift \
  Tests/CursorLimitsTrayTests/QwenCloudTests.swift
git commit -m "feat: read QwenCloud Token Plan usage"
```

---

### Task 7: Combine both sources and wire into the poller

**Files:**
- Create: `Sources/CursorLimitsTray/Services/QwenUsageClient.swift`
- Modify: `Sources/CursorLimitsTray/Services/ProviderFetcher.swift`
- Modify: `Sources/CursorLimitsTray/Services/UsagePoller.swift`
- Test: `Tests/CursorLimitsTrayTests/QwenUsageClientTests.swift`

**Interfaces:**
- Produces:
  - `QwenUsageClient.fetch(cookie:force:now:) async -> ProviderOutcome`.
  - `QwenUsageClient.combine(plus:cloud:) -> ProviderSnapshot` where `cloud` is optional.
  - `UsagePoller.qwenConnected`, `.qwenConfigured`, `.qwenVisible`, `.qwenSource`, `.qwenSeverity`, `saveQwenCloudCookie(_:)`, `forgetQwenCloud()`.
- Consumes: Tasks 5/6, `SessionSecrets` account `.qwenCloudCookie`.

- [ ] **Step 1: Write failing tests**

```swift
func testCombinesPlusAndTokenPlanRows() {
    let plus = QwenPlusResult(rows: QwenPlusUsageClient.rows(plan: "Plus", tokens: 1_000_000),
                              plan: "Plus", error: nil, authFailure: false, configured: true)
    let cloud = QwenCloudUsageClient.Result(
        rows: [LimitRow(id: "qwen-tp-week", title: "week", detail: "", percentUsed: 5,
                        remainingLabel: nil, resetLabel: nil)],
        plan: "lite", error: nil, authFailure: false)
    let snapshot = QwenUsageClient.combine(plus: plus, cloud: cloud)
    XCTAssertEqual(snapshot.rows.count, 3)
    XCTAssertEqual(snapshot.status, "Qwen Plus · Token Plan lite")
    XCTAssertNil(snapshot.error)
    XCTAssertTrue(snapshot.informationalRowsAreLive)
}

func testFailingSourceDoesNotBlankTheWorkingOne() {
    let plus = QwenPlusResult(rows: QwenPlusUsageClient.rows(plan: "Plus", tokens: 1_000_000),
                              plan: "Plus", error: nil, authFailure: false, configured: true)
    let cloud = QwenCloudUsageClient.Result(rows: [], plan: nil,
                                            error: "Cookie expired", authFailure: true)
    let snapshot = QwenUsageClient.combine(plus: plus, cloud: cloud)
    XCTAssertEqual(snapshot.rows.count, 2)
    XCTAssertNil(snapshot.error)
    XCTAssertTrue(snapshot.status.contains("Cookie expired"))
}
```

- [ ] **Step 2: Run to verify failure**

Run: `swift test --filter QwenUsageClientTests`
Expected: `QwenUsageClient` not found.

- [ ] **Step 3: Implement**

`combine`: rows = plus.rows + (cloud?.rows ?? []); status joins `Qwen <plan>` and `Token Plan <plan>`, appending short errors from either source; `error` only when rows are empty; `informationalRowsAreLive = !plus.rows.isEmpty`. No synthetic error rows: the source line carries the error.

`fetch` caches the last Token Plan result (success or failure) for 5 minutes keyed by the Cookie header hash; `force` bypasses it. It calls `QwenPlusUsageClient.fetch(force:)` and `QwenCloudUsageClient.fetch` only when a Cookie exists.

`ProviderFetcher.qwen(cookie:force:)` calls `QwenUsageClient.fetch`.

`UsagePoller`:
- Add published `qwenConnected`, `qwenConfigured`, `qwenVisible`, `qwenSeverity`.
- `resolveQwenCookie()` returns `SessionSecrets.get(.qwenCloudCookie)`.
- Run `async let qwenFetch = ProviderFetcher.qwen(cookie: cookie, force: force)` with the other providers; apply like OpenCode Go; `qwenConfigured = qwen fetch was attempted`; `markSuccess(.qwen)`.
- Add Qwen to `checkLowBalances`, `visibleProviderCount`, `updateProviderWarning`, `publishMenuBar`.
- Add `refreshNow()` → `refresh(force: true)`; timer/start → false. `refresh(generation:force:)` passes `force` to Qwen only.
- Subscribe to `MenuBarVisibility.shared.$selection` and call `publishMenuBar()` on change (store cancellables).
- `saveQwenCloudCookie` stores the secret + refresh; `forgetQwenCloud` clears it, `ProviderActivity.clear(.qwen)`, empties only the Token Plan rows (keep Plus rows), refreshes.

- [ ] **Step 4: Run tests and build**

Run: `swift test --filter 'QwenUsageClientTests|MenuBarPresenterTests|ProviderVisibilityTests' && swift build`
Expected: PASS/build OK.

- [ ] **Step 5: Commit**

```bash
git add Sources/CursorLimitsTray/Services/QwenUsageClient.swift \
  Sources/CursorLimitsTray/Services/ProviderFetcher.swift \
  Sources/CursorLimitsTray/Services/UsagePoller.swift \
  Tests/CursorLimitsTrayTests/QwenUsageClientTests.swift
git commit -m "feat: integrate Qwen into the usage poller"
```

---

### Task 8: Popover — Qwen section, source line, checkboxes

**Files:**
- Modify: `Sources/CursorLimitsTray/Views/PopoverView.swift`

**Interfaces:**
- Consumes: `MenuBarVisibility.shared`, `poller.qwenVisible`, `poller.snapshot.qwen`, `poller.qwenConnected`, `poller.qwenSource`.

- [ ] **Step 1: Add the section and source line**

Insert after OpenCode Go:

```swift
if poller.qwenVisible {
    ProviderSection(
        provider: .qwen,
        snapshot: poller.snapshot.qwen,
        connected: poller.qwenConnected,
        source: poller.qwenSource
    )
}
```

Update `anyVisible`, the subtitle date list, and `visibleProviderCount` usage.

- [ ] **Step 2: Add checkboxes**

In `ProviderSection`, observe `MenuBarVisibility.shared`. Add a master checkbox in the header before the status chip. In `LimitRowView`, pass `provider: provider` and add a row checkbox only when `row.percentUsed != nil`. Bindings call `setProvider` / `setRow`. Help text: `L10n.tr("popover.show_in_menubar")` and `L10n.tr("popover.hide_provider")`.

- [ ] **Step 3: Build and inspect**

Run: `swift build`
Expected: build OK.

- [ ] **Step 4: Commit**

```bash
git add Sources/CursorLimitsTray/Views/PopoverView.swift
git commit -m "feat: add Qwen section and menu-bar checkboxes"
```

---

### Task 9: Settings — Qwen connection and Token Plan Cookie

**Files:**
- Modify: `Sources/CursorLimitsTray/Services/KeychainStore.swift`
- Modify: `Sources/CursorLimitsTray/Services/SessionSecrets.swift`
- Modify: `Sources/CursorLimitsTray/Views/SettingsView.swift`

**Interfaces:**
- Produces: `KeychainStore.Account.qwenCloudCookie` (`"qwencloud.cookie"`), included in `allCases`; `SettingsProvider.qwenCloud`; `poller.qwenConfigured`, `poller.saveQwenCloudCookie`, `poller.forgetQwenCloud`.

- [ ] **Step 1: Add the secret account**

Add the case and `allCases` entry. No Keychain code changes: `SessionSecrets` already writes to `FileSecretStore`.

- [ ] **Step 2: Add the Settings UI**

After OpenCode Go:
- `connectionRow(title: "Qwen", ok: poller.qwenConnected, detail: qwenDetail, onRemove: poller.qwenCloudConfigured ? { requestRemove(.qwenCloud) } : nil)`.
- `qwenDetail`: `poller.qwenConnected ? (poller.qwenSource ?? "Qwen") : (poller.qwenConfigured ? L10n.tr("settings.qwen_cookie_invalid") : L10n.tr("settings.qwen_need"))`. `qwenSource` already carries “Qwen Plus · Token Plan Lite”.
- `DisclosureGroup(L10n.tr("settings.qwen_token_plan"))` with:
  - hint copy;
  - `secretField(L10n.tr("settings.qwen_cookie"), text: $manualQwenCloudCookie)`;
  - `Button(L10n.tr("settings.qwen_open_console"))` opening the Token Plan URL;
  - `Button(L10n.tr("settings.qwen_save_cookie"))` calling `poller.saveQwenCloudCookie`.
- `onAppear` loads `SessionSecrets.get(.qwenCloudCookie)`.
- `save()` saves the trimmed Cookie if non-empty.
- `performRemove(.qwenCloud)` clears the field, calls `poller.forgetQwenCloud()`, sets the status message.
- Raise the window height to 780.

- [ ] **Step 3: Build**

Run: `swift build`
Expected: build OK.

- [ ] **Step 4: Commit**

```bash
git add Sources/CursorLimitsTray/Services/KeychainStore.swift \
  Sources/CursorLimitsTray/Services/SessionSecrets.swift \
  Sources/CursorLimitsTray/Views/SettingsView.swift
git commit -m "feat: configure QwenCloud Token Plan in Settings"
```

---

### Task 10: Localization, icon, docs, full verification

**Files:**
- Modify: `Resources/en.lproj/Localizable.strings`
- Modify: `Resources/ru.lproj/Localizable.strings`
- Create: `Resources/MenuBarProviders/ProviderQwen.png`, `ProviderQwen@2x.png`
- Modify: `README.md`
- Modify: `Resources/Info.plist` (`CFBundleShortVersionString` 0.2.34, `CFBundleVersion` 36)
- Modify: `Scripts/package-dmg.sh`, `Scripts/package-release.sh` (version fallback 0.2.34)

- [ ] **Step 1: Add strings**

Add every key referenced above:
`limit.qwen_plan`, `limit.qwen_week_tokens`, `limit.qwen_rolling_7d`,
`popover.show_in_menubar`, `popover.hide_provider`,
`settings.qwen_need`, `settings.qwen_plus_ok`, `settings.qwen_token_ok`,
`settings.qwen_both_ok`, `settings.qwen_token_plan`, `settings.qwen_cookie`,
`settings.qwen_cookie_hint`, `settings.qwen_open_console`,
`settings.qwen_save_cookie`, `settings.qwen_cookie_saved`,
`settings.qwen_cookie_invalid`, `settings.qwen_removed`,
`error.qwen_plus_auth`, `error.qwen_tp_auth`, `error.qwen_tp_no_windows`.
Russian copy uses «попап», not «popover».

- [ ] **Step 2: Add the icon**

Generate an 18×18 black/alpha template PNG + @2x (simple rounded “Q” mark) at the two paths. `ProviderIcon` already finds `ProviderQwen@2x.png`; fallback `sparkles` covers a missing asset.

- [ ] **Step 3: Update README**

Add Qwen to the provider list; explain:
- Plus = plan + local 7-day tokens, no server quota API;
- Token Plan = 5h/week/month, paste Cookie from the console, no Keychain;
- menu-bar checkboxes per limit/provider.
Bump the version notes; keep old entries.

- [ ] **Step 4: Full test + build**

Run: `swift test`
Expected: all tests pass (existing 51 + new).

Run: `swift build -c release`
Expected: build OK.

- [ ] **Step 5: Local app + DMG**

```bash
Scripts/package-dmg.sh
```

Expected: `build/TrayAILimits.app` signed with `TrayAILimits Dev` and a DMG in `build/`. Launch it, verify:
- Qwen section shows Plus plan + weekly tokens;
- checkboxes hide/show rows immediately;
- Token Plan disclosure is present but says no Cookie.

- [ ] **Step 6: Ask for verification; do not release**

Report the DMG path and ask the user to confirm Qwen Plus rows and the toggles. Release only after explicit confirmation.

- [ ] **Step 7: Commit**

```bash
git add Resources/en.lproj/Localizable.strings Resources/ru.lproj/Localizable.strings \
  Resources/MenuBarProviders/ProviderQwen.png Resources/MenuBarProviders/ProviderQwen@2x.png \
  README.md Scripts/package-dmg.sh Scripts/package-release.sh
git commit -m "docs: document Qwen support and menu-bar toggles"
```
