---
name: extension-recipes
description: Proven patterns for building features in Prism extensions, each pointing at the extension in this repo that already does it — list commands, filters, actions, detail panes, live status rows, widgets, preferences, credentials, caching and background refresh, protected folders, host tasks, CJK search, translations, and tests with PrismTestHost. Use when adding or changing a feature in any extension.
---

# Extension recipes

Before inventing a pattern, find the extension that already solved it and
copy its shape. Paths are relative to the repository root. The Kit README is
the reference for every field named here.

## Command results

`run` returns `ExtensionCommandResult`:

- `.done`: finished; the launcher closes and focus returns.
- `.completed(message:restoreFocus:)`: finished with a brief message.
- `.keepOpen(message:)`: the launcher stays open and shows the message.
- `.failed(message:)`: an expected failure the user should read.

Throw `PrismExtensionError("…")` only for unexpected states. Example:
`extensions/caffeinate/Sources/Caffeinate/Caffeinate.swift`.

## List commands

`extensions/github/Sources/GitHub/GitHub.swift` is the fullest example;
`extensions/apple-notes/Sources/AppleNotes/AppleNotes.swift` the simplest real one.

- **Who filters.** `filtering: .prism` lets Prism filter the returned items
  as the user types (small, complete lists). `.extension` sends `query` to
  `list` on every keystroke (search APIs, large local data). A newer load
  cancels the older one.
- **⌘P filters.** Return `filters: [ExtensionListFilter(id:title:symbol:)]`;
  the chosen ID arrives as `filter` (`nil` until picked). Return the same
  `filters` from every load of that command (GitHub's `ListShape`).
- **Rows.** Stable `id`, `title`, `subtitle` (one line), `icon`,
  `accessories` (text, tinted symbol, meter ring, `help` tooltip), `section` to group,
  `keywords` for extra match terms.
- **Actions.** The first runs on Return. `kind` is `.perform` (calls
  `perform`), `.copy(text:)`, `.open(url:)`, or `.grantFolder(id:)`. Give
  secondary actions shortcuts such as `cmd+shift+c`; never a key the launcher
  uses. Destructive actions set `style: .destructive` or a
  `confirmationMessage`, and Prism confirms. Return `.reload(message:)` from
  `perform` when the list changed, `.done` to close.
- **Detail pane.** Inline `detail` on an item, or `showsDetail` plus
  `detail(command:item:context:)` for expensive ones. A detail has a header,
  `notice`, `markdown`, `sections` of rows (badge, meter, date), and pinned
  `metadata`. Example: `extensions/agent-usage/Sources/AgentUsage/AgentUsagePresentation.swift`.
- **Empty and failure states.** Always set `emptyMessage` with a title and
  symbol, different for "nothing yet" and "no match". When a refresh fails but
  older data exists, return that data with `fetchedAt` and `error` so Prism
  marks it stale. Sign-in, token, and grant prompts are rows with an action,
  not errors (`extensions/github/Sources/GitHub/GitHubRows.swift`).
- **Open a list from an app's row.** `"searchesApp": "<bundle id>"` on the
  command (Apple Notes, GitHub).

## Remote data

- **Cache with a max age per kind of request** to respect rate limits, and
  keep the last response for offline display:
  `extensions/github/Sources/GitHub/ResponseCache.swift`.
- **Parallel requests** with a throwing task group, merged in a fixed order
  (GitHub's `issues`).
- **Serve instantly, refresh after.** Return cached data at once, refresh in
  a background `Task`, then `context.listChanged(command)` so an open list
  reloads; persist the cache in `context.dataDirectory` because the process is
  stopped when idle: `extensions/agent-usage/Sources/AgentUsage/AgentUsageSession.swift`.
- `try Task.checkCancellation()` between network steps.
- One client and one mapper per service, mapper tested against canned JSON
  (`extensions/agent-usage/Sources/AgentUsage/<Provider>/`).

## Credentials

- `secret` preference: Prism stores it in the Keychain and passes it like any
  other preference. Trim whitespace; treat empty as unset.
- Fall back to a CLI's existing login (`gh auth token`) with
  `spawnProcesses`, cached and re-asked only when its login changes:
  `extensions/github/Sources/GitHub/GitHubCLI.swift`.
- Read another app's Keychain item with `/usr/bin/security
  find-generic-password`, which never prompts, plus `keychainRead`:
  `extensions/agent-usage/Sources/AgentUsage/Claude/ClaudeAuthStore.swift`.
- Env vars and config files in `~` as further fallbacks, with `readHomeFiles`:
  `extensions/agent-usage/Sources/AgentUsage/ZAI/ZAIAuthStore.swift`.
- Captions say where the credential is sent ("Sent only to GitHub").

## Local data and protected folders

- Declare the folder in the manifest (`folders: [{id, path, reason}]`); map
  the permission error to an "Allow Access…" row whose action is
  `.grantFolder(id:)`. Never ask for Full Disk Access.
- Open another app's SQLite database read-only (`SQLITE_OPEN_READONLY`),
  reread only when it changed, and search in memory:
  `extensions/apple-notes/Sources/AppleNotes/NoteStore.swift`,
  `NoteLibrary.swift`, `NoteSearch.swift`.
- Chinese text: add pinyin keywords and cache them in `dataDirectory`
  (`PinyinKeywords.swift`, `PinyinCache.swift`).
- Cap results per load (Apple Notes returns 100) and rank title matches first.

## Live status rows

Manifest `"liveStatus": true`; implement `status(for:context:)` returning
`ExtensionRowStatus(text:symbol:isLive:)` or `nil`. Set
`statusRefreshInterval` only when the state changes outside the extension
(Caffeinate polls every 2 s). Status reads cannot write state.
Example: `extensions/caffeinate`, `templates/swift`.

## Widgets

- `toggleCard`: an on/off card whose tap runs `toggleCommandID`
  (`extensions/caffeinate`).
- `gauges`: one or more metered values. Send every item in order; the card
  shows as many as fit and pages through the rest. Manifest `styles` lists the
  looks the user can pick (`ring`, `number`, `bar`), `resetsAt` draws a live
  countdown, and a `.command` action opens a list on click
  (`extensions/agent-usage`, `AgentUsagePresentation.gauges`). Prefer it to
  the older `quotaRing`, `quotaNumber`, `quotaRings`, `quotaNumbers`, and
  `quotaBars`, which are one fixed look each.
- To merge or rename widgets, list the old IDs in the new widget's `replaces`
  with the `style` and `span` each had, so added ones stay in the strip.
- A widget load must be fast and must not show made-up numbers; use
  `emptyText` when there is nothing real yet.
- A widget that needs a template Prism lacks is a `kit-change`.

## Preferences

- Read on every request; values change while the process runs.
- `section` groups preferences in settings, in first-seen order.
- `orderedList`: implement `preferenceItems` with each item's default
  `isOn`, then resolve with
  `context.preferences.orderedList(id).enabledIDs(with: items)`
  (`extensions/agent-usage`, the `agents` preference).

## Host tasks and processes

- A program that must outlive the request (or Prism) is declared under
  `tasks` with an absolute `executable` and `survivesHost` when needed, plus
  `hostTasks`; start it with `context.startTask(id, arguments:)` and poll for
  it to appear (Caffeinate's `start`).
- Finding or stopping processes needs `inspectProcesses`; hide it behind a
  protocol so tests use a fake (`CaffeinateProcesses.swift`).
- Short-lived helpers (`gh`, `security`) run with `spawnProcesses`, are
  awaited within the request, and get a timeout.

## Icons

`ExtensionIcon` takes `symbol`, `tint`, `artwork`, `app`, `image`, and
`style`. An extension for an app ships that app's icon as `artwork`, a 512 ×
512 PNG on an app icon's canvas under `icons/` (Bear, Things), so it draws
whether or not the app is installed; keep `app` beside it only for Prism
versions that predate `artwork` (Kit 0.17.0). `image` is an SVG under `icons/` (GitHub's Octicons,
Agent Usage's provider marks), with its license file beside it; `style:
.glyph` colors a row's icon by meaning (pull request state); `.tile` puts a
brand mark on a tile for the extension's own icon.

## Languages

Prism runs in `en`, `zh-Hans`, `zh-Hant`, or `ja`; translations are optional,
except that Prism's own (`prism.`) extensions translate all manifest text
into `zh-Hans`, `zh-Hant`, and `ja`. `zh-Hant` uses Taiwan terms, matching
Prism's own catalog (檔案, 設定, 小工具, 金鑰). `ja` uses Apple's macOS terms
(ウインドウ, フォルダ, ゴミ箱) and no space between Japanese and Latin text;
for an extension that works with an app, use the words of that app's own
Japanese interface (Things says 明日以降 for Upcoming). Translate the way people
talk, not word for word: keep brand and product names (Caffeinate, GitHub,
1Password), keep the developer terms people already say in English (PR,
Issue, Token), and let a playful extension stay playful (Caffeinate's
command is 喝杯咖啡, not 保持唤醒). Put the literal terms in `keywords` so
they still find the command.
Manifest text (name, description, command titles and keywords, preference
rows and sections, widget titles, folder reasons) goes in the manifest's
`localizations`, keyed by ID; `prism-extension lint` fails on unknown IDs,
misspelled keys, `zh-CN`-style keys, and empty text, and warns about gaps
(fails, for a `prism.` extension). Search does not transliterate, so put
the words people type in the translation's `keywords`: pinyin for Chinese,
hiragana and romaji for Japanese.
Runtime text comes from a `Localizable.xcstrings` in the target's resources
(`defaultLocalization: "en"` in `Package.swift`), looked up with
`String(localized: "…", bundle: .module.prismLocalized)`; plain `.module`
follows macOS, not Prism. Format numbers and dates with `context.locale`.
Test a translation with `PrismTestHost(…, language: "zh-Hans")`. sh
extensions read `$PRISM_LANGUAGE`. Never let `zh-Hant` fall back to
Simplified text: leave it out and the untranslated text shows.

## Testing patterns

`PrismTestHost(MyExtension(...), extensionID:, preferences:, state:, dataDirectory:)`
then `run`, `list(_:query:filter:)`, `detail(_:in:)`, `perform(_:on:in:)`,
`widget`, `status`, `preferenceItems`, `setPreferences`, `restart`, and the
recorded `state`, `startedTasks`, `changedLists`, `logs`.

- Fake HTTP with an actor that routes by path and records requests:
  `FakeGitHub` in `extensions/github/Tests/GitHubTests/GitHubTests.swift`.
- A settable `Clock` for cache expiry and relative dates; reference dates
  chosen so the test holds in every time zone.
- `restart` to prove that something survives the process stopping.
- Shared builders in a `*TestSupport.swift` file
  (`extensions/agent-usage/Tests/AgentUsageTests/AgentUsageTestSupport.swift`).
