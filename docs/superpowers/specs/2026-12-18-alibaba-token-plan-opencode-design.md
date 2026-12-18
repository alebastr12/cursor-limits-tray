# Alibaba Token Plan (OpenCode) — browser session import

Date: 2026-12-18
Status: proposed (waiting for approval)

## Intent

Показывать реальные лимиты **Alibaba Token Plan**, который подключён в
**OpenCode**, в существующем провайдере `Qwen`.

В OpenCode credential `alibaba-token-plan` — это API-ключ QwenCloud Token Plan
(Individual, `token-plan.maas.qwencloudapi.com`). Проверено вживую: этот ключ
не читает лимиты — gateway отвечает `BailianGateway.Login.NotLogined`.
Официальный CLI и CodexBar также используют для квот только сессию консоли.
Поэтому источник цифр — сессия консоли QwenCloud, а запись в OpenCode нужна
как понятная подсказка пользователю.

## Why this shape

- Один провайдер `Qwen`: без второго значка, второй секции и дублирующихся
  чекбоксов. Существующие строки `qwen-tp-5h`, `qwen-tp-week`,
  `qwen-tp-month` уже поддерживают меню-бар и тултипы.
- Автоимпорт Cookie консоли из Chromium/Safari повторяет уже принятый flow
  Qwen web: одно явное действие, затем обычный polling без браузера и без
  Keychain-запросов.
- API-ключ из OpenCode не копируется и не хранится приложением: проверяется
  только наличие активной записи `alibaba-token-plan`, значение не читается.

## Goals

- Подключить QwenCloud Token Plan одной кнопкой из браузера:
  Chromium (Chrome/Brave/Arc/Edge), затем Safari; при отказе в доступе —
  показать кнопку Full Disk Access.
- Сохранить ручной Cookie как fallback без регрессий.
- Показывать в Settings подсказку, если в OpenCode найден
  `alibaba-token-plan`.
- Хранить сессию только в `~/Library/Application Support/TrayAILimits/secrets.json`
  (`0600`); не логировать Cookie/ключи.

## Non-goals

- Чтение API-ключа OpenCode или его передача в сеть.
- Новый провайдер/иконка/пункт меню-бара для Alibaba Token Plan.
- Вызов `bl` CLI или зависимость от него.
- Team-пул кредитов и другие тарифы.
- Автоматическое доказательство, что консоль и OpenCode относятся к одному
  аккаунту (API-ключ не отдаёт подписку). В UI честно указано, что лимиты
  берутся из сессии консоли QwenCloud.

## Design

### Хранение и выбор источника

- Остаётся `KeychainStore.Account.qwenCloudCookie` (ручной Cookie) как есть.
- Добавляется `KeychainStore.Account.qwenCloudCookies = "qwencloud.cookies"`
  для JSON-сериализованных `HTTPCookie`, импортированных из браузера.
- Приоритет: ручной Cookie, если он задан; иначе импортированная сессия.
- `QwenCloudUsageClient` получает два host-scoped заголовка Cookie:
  отдельно для `home.qwencloud.com` (dashboard / `sec_token`) и
  `cs-data.qwencloud.com` (gateway). Для ручного Cookie оба заголовка — один
  и тот же введённый заголовок (текущее поведение).
- Заголовок для хоста включает host-only cookies этого хоста и parent-domain
  cookies (`.qwencloud.com`), с приоритетом более конкретного домена/пути;
  чужие домены и истёкшие cookies не отправляются.

### Импорт из браузера

- Новый `QwenCloudBrowserSession` (по образцу `QwenWebSession`):
  `connectBrowser()` пробует Chromium, затем Safari; импорт только по явному
  нажатию, может один раз спросить Chrome Safe Storage.
- Фильтр cookies: `qwencloud.com` (покрывает `home.` и `cs-data.`).
- Перед сохранением импортированная сессия проверяется реальным запросом
  usage/subscription. Сохраняется только успешная сессия; ошибка
  `authFailure` показывает «Войдите в консоль QwenCloud в браузере», сетевая —
  временную ошибку.
- После успеха: `qwenDisabled = false`, очистка кэша и `poller.refreshNow()`.
- `forgetQwenCloud()` очищает и ручной Cookie, и импортированную сессию.
  Ручной Cookie можно удалить отдельно, не трогая импорт.

### OpenCode подсказка

- `OpenCodeLocalAuth` получает метод `hasAlibabaTokenPlan()` с read-only
  SQL-запросом наличия активной записи `integration_id = 'alibaba-token-plan'`
  (значение не читается).
- `UsagePoller` публикует `alibabaTokenPlanInOpenCode` (обновляется при
  refresh/старте, без отдельного таймера).
- Settings показывает подсказку: «Alibaba Token Plan найден в OpenCode.
  Лимиты читаются из сессии консоли QwenCloud — войдите в консоль в браузере
  и подключите сессию». Подсказка не утверждает, что данные взяты из
  OpenCode.

### Settings UI

Секция «QwenCloud Token Plan»:

- существующие кнопки «Открыть Token Plan», ручной Cookie и удаление;
- новая кнопка «Подключить из браузера» + статус (подключение/успех/ошибка)
  и кнопка FDA при необходимости;
- подсказка OpenCode, если запись найдена;
- кнопка удаления импортированной сессии, если она сохранена.

### Localization

Новые ключи в `Resources/en.lproj/Localizable.strings` и
`Resources/ru.lproj/Localizable.strings` для импорта сессии QwenCloud,
сообщений об ошибках/успехе/FDA и подсказки OpenCode.

## Tests

- Выбор host-scoped Cookie: parent-domain cookies попадают в оба хоста,
  host-only — только в свой, чужие домены и истёкшие исключены.
- Сериализация/декодирование импортированной сессии, приоритет ручного Cookie,
  очистка обоих источников.
- `OpenCodeLocalAuth.hasAlibabaTokenPlan()` на фикстурной БД:
  активная/неактивная запись, отсутствие таблицы/записи, значение не нужно.
- `QwenCloudUsageClient`: импортированная сессия передаёт разные заголовки на
  dashboard и gateway; ошибка/успех без изменения ручного fallback.
- Существующие тесты Qwen/QwenCloud/visibility/tooltip остаются зелёными.

## Rollout

1. Implement + `swift test`.
2. Локальная сборка и проверка DMG.
3. Пользователь входит в консоль QwenCloud в браузере и проверяет импорт.
4. Версия/релиз — только после явного подтверждения пользователя.
