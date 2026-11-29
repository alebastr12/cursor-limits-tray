# Qwen limits + per-limit menu-bar toggles

Date: 2026-11-28
Status: proposed (waiting for approval)

## Intent

Add Qwen to «Tray AI limits» and let the user choose which limits appear in the
menu bar.

The user has a **Qwen Plus** subscription (`chat.qwen.ai`) today and wants
**QwenCloud Token Plan** supported too, for when that subscription is used.
Both should work in the same app, with or without the other.

Why this shape: Qwen Plus exposes **no quota API**. Its OAuth token returns the
plan (`member_type`) but not remaining weekly credits; the web dashboard uses a
cookie-only entitlement endpoint. QwenCloud Token Plan exposes real 5-hour /
weekly / monthly windows, but only through the console session (Cookie header).
So the two sources give different things and must be presented honestly.

## Goals

- Show Qwen Plus plan and local Qwen Code token usage for the last 7 days.
- Show QwenCloud Token Plan 5-hour / weekly / monthly usage percentages, reset
  times, and plan name when a console Cookie is configured.
- Toggle every menu-bar meter per row, plus a per-provider master toggle.
- Keep the existing “no Keychain prompts in the normal path” rule.
- Preserve all existing providers and tests.

## Non-goals

- Inventing a Qwen Plus percentage. There is no total to divide by.
- Browser-cookie auto-import for QwenCloud. The user pastes a Cookie header.
- AppleScript/browser-bridge access to a running browser. Rejected as a product flow.
- Team Token Plan credit pools. Only the Individual/Solo usage API.
- Changing the low-balance notification thresholds.
- Releasing without explicit confirmation.

## Approaches considered

1. **Two separate providers** (`Qwen Plus`, `QwenCloud Token Plan`) — clean
   data boundaries, but two menu-bar logos, two Settings rows, two visibility
   concepts for what the user calls “Qwen”. Rejected.
2. **One combined `Qwen` provider** whose rows come from both sources — one
   section, one icon, one visibility concept. A failing source does not hide a
   working one. **Chosen.**
3. **Menu-bar checkboxes per provider only** — fewer controls, but the request
   is per-limit. Rejected.

## Data model

`UsageSnapshot` gains `qwen: ProviderSnapshot`. `MenuBarSegment.Provider` gains
`.qwen` (icon `ProviderQwen`, fallback `sparkles`). `ProviderActivity.ID` gains
`.qwen`.

`LimitRow` stays unchanged; informational rows simply have
`percentUsed == nil`. They appear in the popover but never in the menu bar.

Qwen row ids:

| id | source | title | percent |
|---|---|---|---|
| `qwen-plus-plan` | Plus | `limit.qwen_plan` | no |
| `qwen-plus-week` | Plus | `limit.qwen_week_tokens` | no |
| `qwen-tp-5h` | Token Plan | `limit.window_5h` | yes |
| `qwen-tp-week` | Token Plan | `limit.week` | yes |
| `qwen-tp-month` | Token Plan | `limit.month` | yes |
| `qwen-web-week` | Qwen web | `limit.week` | yes |

Status line joins available sources, e.g. `Qwen Plus · Token Plan Lite`.
`snapshot.error` is set only when no source produced rows; a failing source is
reported in `status` (short) instead of blanking the section. Stale rows are
kept on transient failures.

The popover chip still says “Connected” for a healthy provider
(`ProviderSection.statusChip` ignores `snapshot.status`). The joined Qwen source
label is passed through the existing `source:` line under the provider name, so
the chip logic stays untouched for every provider.

Visibility (`ProviderActivity`) gains a Qwen-only flag rather than a global
rule: `ProviderSnapshot.informationalRowsAreLive` (default `false`) marks rows
without a percentage as real data. Qwen sets it when Plus rows exist;
`isVisible` and `markSuccess` treat `percent row || informationalRowsAreLive`
as live. The existing Claude placeholder test (`testPlaceholderRowWithoutPercentIsNotEnough`)
must keep passing: a percent-less placeholder is still not enough for Claude.

Warning policy: `providerWarning` keeps its existing shape
(`configured && visible && !connected`). Qwen is included only when it has no
rows at all (both sources failed); a working Plus source therefore never raises
a triangle just because the Token Plan Cookie expired. The new provider master
toggle also gates the warning for every provider: a provider hidden from the
menu bar cannot raise the triangle. Per-row hiding does not suppress it.

Row ids: the new Qwen ids are stable by design. Existing Claude/ChatGPT rows
keep their current index-based ids; the toggle map is best-effort for them
(missing ids default to visible, stale ids are ignored). Stabilising those ids
is out of scope for this change.

## Qwen Plus

Credential file: `$QWEN_HOME/subscription_credentials.json` (default
`~/.qwen/subscription_credentials.json`), read only.

1. Read `tokens.access_token`, `tokens.refresh_token`, `tokens.expiresAt`.
2. If the access token expires within 60 s, refresh:
   - Lock `<file>.lock` as a directory, stale after 60 s, retry ~100 ms up to
     35 s — the same contract Qwen Code uses, so both processes serialize.
   - Re-read the file after acquiring the lock.
   - `POST https://auth.qwen.ai/api/oauth/token`, form-encoded:
     `grant_type=refresh_token`, `client_id=qwen-code-cli`,
     `refresh_token=<token>`.
   - Atomically replace the file (same directory temp file, mode 0600, rename)
     preserving every unknown key and updating only `tokens`.
   - Compare `revision` + `tokens.refresh_token` before replacing; if another
     process changed them, re-read and use its token instead of overwriting.
   - Never delete or rewrite `models`, `modelMetadata`, `retryAfter`.
3. `GET https://auth.qwen.ai/api/oauth/userinfo` with `Bearer` token and
   `User-Agent: QwenCode/<version> (darwin; arm64)`, where `<version>` is read
   from `$QWEN_HOME/bin/qwen/version.txt` (fallback `1.0.0-preview.2`). Verified:
   chrome-like and QwenCode UAs get 200; curl UA gets 405. Cache
   name/email/`member_type` for 6 hours; fall back to the cache on error.
4. Local usage: scan `$QWEN_HOME/projects/**/*.jsonl` (default `~/.qwen`), sum
   `input_tokens + output_tokens + cache_read_input_tokens +
   cache_creation_input_tokens` for messages in the last 7 days (rolling).
   Cache the scan for 5 minutes. Format as `61.8M` / `61,8 млн`.
5. `qwen-plus-plan` shows the plan (`Plus`), `qwen-plus-week` shows the token
   count and `limit.qwen_rolling_7d` as detail. Neither gets a percent.

Failure: missing file / unreadable / refresh rejected → Plus rows are omitted
and a RU/EN hint points to `/auth` in Qwen Code (`/upgrade` for plans). Never
offer “disconnect”: the file belongs to Qwen Code. A failed refresh or userinfo
call is negatively cached for 5 minutes, so a broken login is not retried (and
does not re-enter the 35 s lock) on every 45 s poll. Manual Refresh clears the
negative cache.

## Qwen web weekly limit (0.2.34 addendum)

Qwen Plus *does* expose a weekly limit on `chat.qwen.ai/settings/usage-billing`.
The page uses a web session (not the Qwen Code OAuth token):

- `GET https://auth.qwen.ai/api/v2/auths/refresh` with the browser cookies and
  headers `Origin: https://chat.qwen.ai`, `Referer: https://chat.qwen.ai/`,
  `x-request-origin: https://chat.qwen.ai`, `Version: 0.3.54`, `source: web`,
  `X-Request-Id`, `Timezone`.
- `GET https://sg-entitlement.qwen.com/api/entitlement/agent/usage` with
  `Authorization: Bearer <access_token>`; the response contains
  `remainingPercent` and `resetAt` (epoch ms).

Product flow: “Подключить Qwen” imports cookies from Chromium
(Chrome/Brave/Arc/Edge) or a manual `Cookie` header. The app needs Full Disk
Access for the browser data and one Chrome Safe Storage unlock; normal polling
uses only the stored cookies. Cookies are stored as JSON in the existing
`0600` secret file; the rotated `refresh_token` from the response replaces the
old one. The weekly row is `qwen-web-week`, has a percentage, a reset label and
a menu-bar checkbox. A hidden WKWebView was prototyped and rejected: chat.qwen.ai
is slow/flaky when hidden, while the direct API is ~2 s and deterministic.
Safari cookies are parsed from `Cookies.binarycookies` (FDA required); manual Cookie remains the fallback.

## QwenCloud Token Plan

Secret: new `KeychainStore.Account.qwenCloudCookie`, stored by the existing
`FileSecretStore` (0600), no Keychain prompt. Manual Cookie header only.

Request flow (mirrors the public dashboard, MIT-licensed reference: CodexBar):

1. `GET https://home.qwencloud.com/billing/subscription/token-plan-individual`
   with `Cookie`; parse `secToken` / `sec_token` / `csrfToken` inline constants.
   Fallbacks: `sec_token` cookie, then `GET /tool/user/info.json` and recursive
   key search. A login page (passport/signin/login HTML) means `authFailure`.
2. `POST https://cs-data.qwencloud.com/data/api.json?
   product=sfm_bailian&action=IntlBroadScopeAspnGateway&api=<encoded>`
   form body, fields in this order:
   `product`, `action`, `sec_token`, `region=ap-southeast-1`,
   `language=en-US`, `params=<JSON>`.
   `params` = `{"Api": api, "V": "1.0", "Data": {...,"cornerstoneParam":{...}}}`.
   Headers: `Cookie`, `Origin: https://home.qwencloud.com`, dashboard Referer,
   `X-Requested-With: XMLHttpRequest`, `x-xsrf-token` / `x-csrf-token` from
   `login_aliyunid_csrf` or `csrf` cookies.
   Form encoding must percent-encode `+` and reserved characters (not
   `URLComponents`, which leaves `+` literal).
3. APIs:
   - `zeldaHttp.apikeyMgr./tokenplan/personal/api/v2/usage`
   - `zeldaHttp.apikeyMgr./tokenplan/personal/api/v2/subscription`
     (`Data.commodityCode = sfm_tokenplansolo_public_intl`)
4. Parse recursively through stringified JSON envelopes. Percentages are
   fractions of 1.0 → `percentUsed = value * 100`; reset times are epoch ms.
   Keys: `per5HourPercentage` / `per5HourResetTime`, `per1Week...`,
   `per1Month...`. If only monthly exists, it becomes the only percentage row.
   `specCode` from subscription becomes the plan name (`lite`, `plus`, `pro`).
5. Cache successful Token Plan fetches for 5 minutes; manual refresh bypasses
   the cache. Polling every 45 s would hammer a console session.

Failure mapping:
- login page / 401 / 403 / `NOT_LOGIN` → auth error, settings hint
  “Cookie устарел — скопируйте новый”.
- network / 5xx → transient error, keep stale rows.
- parsed but no windows → “Token Plan: нет данных”.

Both successful and failed Token Plan fetches are cached for 5 minutes (negative
cache for failures), so a stale Cookie is not retried every 45 s. The toolbar
Refresh button bypasses this cache, the 6 h userinfo cache, and the 5 min JSONL
scan; the timer poll uses the caches.

### Pinned request contract

Reference used for the wire format (MIT): CodexBar commit
`1f6da9bec44455288ddee5ef6f3617a803d8eb2a`,
`Sources/CodexBarCore/Providers/QwenCloud/QwenCloudUsageFetcher.swift`,
`QwenCloudTokenPlanAPIClient.swift`, and
`Sources/CodexBarCore/Providers/Shared/AliyunOneConsole/OneConsoleSECTokenResolver.swift`.

- `api` query value is the full string
  `zeldaHttp.apikeyMgr./tokenplan/personal/api/v2/usage` (and `.../subscription`),
  percent-encoded in the query.
- `params` JSON: `{"Api": api, "V": "1.0", "Data": {"cornerstoneParam": {...}}}`
  with `cornerstoneParam` = `feTraceId` (lowercased UUID), `feURL` (dashboard
  URL), `protocol: "V2"`, `console: "ONE_CONSOLE"`, `productCode: "p_efm"`,
  `domain` (dashboard host), `consoleSite: "QWENCLOUD"`, empty
  `userNickName`/`userPrincipalName`, `xsp_lang: "en-US"`, plus
  `X-Anonymous-Id` from the `cna` cookie when present.
- `secToken` regexes, in order: `"secToken"\s*:\s*"([^"]+)"`,
  `"sec_token"\s*:\s*"([^"]+)"`, `secToken['"]?\s*[:=]\s*['"]([^'"]+)['"]`,
  `sec_token['"]?\s*[:=]\s*['"]([^'"]+)['"]`,
  `csrfToken['"]?\s*[:=]\s*['"]([^'"]+)['"]`.
- Subscription request adds `Data.commodityCode =
  "sfm_tokenplansolo_public_intl"`; usage sends `Data = {cornerstoneParam}`.
- Login page detection: HTML contains `passport.alibabacloud.com`,
  `signin.aliyun.com`, `account.alibabacloud.com/login`, or
  `login.qwencloud.com`.

No live Cookie is available in the repo. Token Plan parsing is fixture-tested
against the envelopes in CodexBar issues #2328 / #3905; live verification is a
rollout step and needs the user’s Cookie.

## Menu-bar visibility

New `MenuBarVisibility` (`@MainActor ObservableObject`), persisted in
`UserDefaults`:

- provider master: `menuBar.show.<provider>` (default true)
- row: `menuBar.show.<provider>.<rowID>` (default true)

Effective visibility = provider master && row toggle.

- `MenuBarPresenter.make(...)` takes the store and skips hidden rows. A provider
  with no visible percent rows gets `.unknown` severity, so it cannot raise the
  warning icon.
- Popover: a checkbox at the trailing edge of every percent row
  (`Toggle(...).toggleStyle(.checkbox)`, label hidden, help text). A master
  checkbox sits in the provider header next to the status chip.
- Non-percent rows (Qwen Plus plan/tokens) have no checkbox: they never produce
  a segment.
- Changes publish immediately (`objectWillChange`) and re-run `publishMenuBar()`;
  no refresh or restart.

## Settings

One Qwen connection row in the existing block:

- green when Plus credentials are readable or Token Plan has a Cookie;
- detail: `Qwen Plus · email`, `Token Plan · Lite`, or both;
- a red `✕` removes only the Token Plan Cookie (Plus is read-only);
- a `DisclosureGroup` “QwenCloud Token Plan” with:
  - short hint: open the Token Plan page, copy the `Cookie:` header from the
    `.../personal/api/v2/usage` request, paste here;
  - `SecureField` (reuse `secretField`), Save, status message;
  - “Open Token Plan” button opening the console URL.
- Settings window height 720 → 780; the top block stays unscrolled so the
  disclosure fits. Verify on a 13" display.

## Localization

New keys in `Resources/en.lproj/Localizable.strings` and
`Resources/ru.lproj/Localizable.strings`:

- `limit.qwen_plan`, `limit.qwen_week_tokens`, `limit.qwen_rolling_7d`
- `settings.qwen_*` (need/ok/token plan hint, copied, invalid, removed)
- `error.qwen_plus_auth`, `error.qwen_plus_missing`,
  `error.qwen_tp_auth`, `error.qwen_tp_no_windows`, `error.qwen_tp_network`
- `tooltip.*` reuses existing 5h/week/month labels.

## Tests

- Qwen Plus:
  - JSONL aggregation over a temp `projects` tree (7-day boundary, cache fields,
    malformed lines ignored, non-assistant lines ignored).
  - credential decoding + `expiresAt` freshness; refresh request form fields.
  - atomic credential update preserves unknown keys and refuses to overwrite a
    changed revision.
  - userinfo plan parsing.
- QwenCloud:
  - form encoder keeps `+`, `%`, `/`, and spaces correctly.
  - nested/stringified usage envelope → 5h/week/month rows; fraction → percent;
    ms → Date; monthly-only case.
  - login page / 401 / NOT_LOGIN → auth failure.
- Visibility:
  - hidden row excluded, hidden provider excluded, severity ignores hidden rows,
    defaults are visible;
  - a percent-less Plus row keeps the provider visible and can be marked as a
    past success;
  - a provider hidden by its master toggle does not raise `providerWarning`.
- Backoff: a failed Plus refresh is not retried before 5 minutes; manual
  refresh clears it.
- Existing 51 tests stay green.

## Icons

`Resources/MenuBarProviders/ProviderQwen.png` + `@2x.png`, 18×18 template
(black/alpha). Fallback SF Symbol `sparkles` if the asset is missing. Reuse the
same icon for both sources.

## Rollout

1. Implement + tests; `swift test`.
2. Build `build/TrayAILimits.app`, local sign `TrayAILimits Dev`, package DMG.
3. Ask the user to verify Qwen Plus rows and (if they have it) Token Plan.
4. Bump to 0.2.34, update README, package release, publish only after explicit
   confirmation.

## Risks

- Qwen Code rotates refresh tokens. A wrong write can sign the CLI out. Locking
  + compare-and-swap + atomic write are mandatory; a failed refresh never
  touches the file.
- The QwenCloud gateway is undocumented and can change. The parser must fail
  closed with a readable message, not invent zeros.
- Reading `~/.qwen` requires no special permission today. If the user moves
  `QWEN_HOME`, `settings.qwen_plus_missing` explains how to sign in again.
- Qwen Plus token usage is local, not server truth: label it “локально”.
