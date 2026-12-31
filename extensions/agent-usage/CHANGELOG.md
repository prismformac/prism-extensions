# Changelog

## 1.5.0

- One AI Usage widget replaces the five separate ones. Right-click it to
  choose rings, numbers, or bars, and to change its width. Widgets you
  already added keep their look and place.
- The widget shows every agent you turned on, in your order: scroll to see
  the ones that do not fit.
- The time until a reset counts down while the widget is on screen.

## 1.4.0

- In Japanese, everything is in Japanese: the command, settings, the list,
  messages, and the widgets. Japanese words such as 利用枠 find it in search.

## 1.3.4

- Updated Antigravity quota refresh to use `agy usage --json` directly without starting a CLI conversation, falling back to `agy -p /usage` on older `agy` releases.
- Updated Antigravity quota labels (`Gemini 5h`, `Gemini Weekly`, `Claude & GPT 5h`, `Claude & GPT Weekly`), added per-group model lists from `agy usage` in the detail view, and dynamically surface any additional groups or buckets `agy usage` returns.
- Reduced Claude rate-limit errors by caching account profile lookups for an hour, throttling automatic Claude refreshes to two minutes, skipping requests for locally expired tokens, and persisting 429 cooldown windows (honoring `Retry-After`) across restarts.
- Added Claude Ultra plan support and labeled Enterprise extra usage as Spend.

## 1.3.3

- Fixed a memory spike when refreshing Antigravity quotas by querying `agy -p /usage` directly instead of scanning the `agy` binary and refreshing OAuth credentials from the Keychain.

## 1.3.2

- Fixed Antigravity quota fetching for current `agy` and Antigravity builds:
  reads the Google sign-in from the macOS Keychain, refreshes expired sessions
  automatically, and shows the Gemini quota alongside Claude.

## 1.3.1

- Widgets show fresh quotas as soon as they arrive, instead of a few
  seconds later, and Prism checks on them less often while they wait.

## 1.3.0

- In Simplified or Traditional Chinese, the list, detail pane, widgets,
  quota labels, reset times, and sign-in and error messages are in Chinese
  too. Agent and plan names stay as each service writes them.

## 1.2.0

- When Prism runs in Simplified or Traditional Chinese, it shows this
  extension's name, description, command, settings, and widgets in that
  language, and Chinese words find its command in search.

## 1.1.0

- Runs as its own process, built with PrismExtensionKit, instead of inside
  Prism. The list, detail, widgets, and settings are unchanged.
- Keeps the last results and the refresh throttle in its data folder, so a
  restarted process shows them at once without fetching again.
- Brand icons ship with the extension.
