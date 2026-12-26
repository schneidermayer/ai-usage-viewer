# <img src="docs/images/icon.png" width="44" align="absmiddle" alt=""> AI Usage Viewer

Native macOS app and widgets for one to three accounts in any mix of Claude, Codex, and Gemini: usage remaining, reset countdowns, and provider-specific resources.

[Download](https://github.com/schneidermayer/ai-usage-viewer/releases/latest) · Requires macOS 27+ and the CLI for each provider you use: [Claude Code](https://code.claude.com/docs/en/setup), [Codex](https://learn.chatgpt.com/docs/codex/cli), or [Antigravity CLI (`agy`)](https://antigravity.google/docs/install). This README describes the current source; [release notes](https://github.com/schneidermayer/ai-usage-viewer/releases) describe published builds. Earlier releases retain their original names.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/widget-small.png">
  <img src="docs/images/widget-small-light.png" width="255" alt="Compact small widget with larger usage figures, equal five-hour and weekly panels, provider and subscription badges, and local Claude and Codex indicators">
</picture>
<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/widget-large.png">
  <img src="docs/images/widget-large-light.png" width="540" alt="Wide widget with compact account headers, local Claude and Codex indicators, usage fills, separate reset countdowns, credits, and earned resets">
</picture>
<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/widget-dashboard.png">
  <img src="docs/images/widget-dashboard-light.png" width="540" alt="Taller Dashboard widget with full-height vertical usage fills, large percentages, and aligned reset dates and resources">
</picture>
<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/widget-overview.png">
  <img src="docs/images/widget-overview-light.png" width="704" alt="Extra-large Overview widget with three account cards showing every limit, reset, and credit balance above four creative service cards">
</picture>

*Layout previews with sample accounts.*

## Setup

1. Unzip the download and move the app to Applications.
2. Choose Claude, Codex, or Gemini for the first account, then sign in through its browser profile. If Claude or Gemini displays an authentication code or callback URL, paste it into the app’s **Authentication code** field and choose **Submit code**. Use **Add account** for up to three accounts in any combination; remove accounts from their options menu.
3. In **Edit Widgets**, add **Small** (compact square), **Large** (wide), **Dashboard** (a taller square with detailed account cards), or **Overview** (extra large, with everything in the main window).

Upgrading from Claude and Codex Usage Viewer or Codex Usage Viewer: quit and remove the old app bundle from Applications before installing the renamed app. Account connections remain in their existing storage. If existing desktop widgets keep showing old data after the rename, log out of macOS and back in, or restart, to clear the cached old app location.

Select the appropriate Claude, Codex, or Antigravity (`agy`) executable in Settings if detection fails. Change an account’s provider after disconnecting it. At least one account remains configured.

A login helper refreshes every three minutes and on wake, including after quitting. It checks up to three accounts concurrently and combines overlapping requests. After a timeout, a Codex internal error or a temporary Claude network or server error, the helper retries just the affected accounts once after 30 seconds. Allow or disable the helper in **System Settings → General → Login Items & Extensions**. Connection status appears in app Settings. macOS controls widget refresh timing.

The app checks GitHub for a newer release once when it opens. An available update appears beside the app version and in Settings, with a link to the release and download. Use **Check for Updates…** in the app menu or **Check for Updates** in Settings to check again. Updates are downloaded and installed manually.

Widgets adapt to one to three accounts and show both five-hour and weekly limits when reported, with five-hour above weekly. For Claude plans without a five-hour limit, widgets pair Fable above regular weekly usage (omitting the duplicate Fable percentage from the resource row). **Small** keeps its compact vertical fills, **5h** / **7d** period labels, and countdowns below the segmented reset tracks. **Large** fills its panels from left to right, with the period on the left, percentage on the right, and countdown above the track. **Dashboard** uses vertical fills as the account-column backgrounds, behind the names, large percentages, and reset details. A single limit fills the whole column; paired limits have separate full-width background sections with a subtle divider. There are no inset quota boxes. Reset dates, Codex resources, and earned-reset expiry align at the bottom. Full identities remain available in tooltips and accessibility labels.

**Overview** mirrors the main window’s cards. Each account shows its name and email, every limit with its reset date and countdown, credits (including purchased Claude credits), earned resets with expiry, and the time of the last update. The four creative services appear below with balances, plan allowances, billing, and reset dates. When a reading is out of date the value becomes —, with the previous figure labeled **Last reported**.

Small, Large, and Dashboard place the provider icon, subscription, and local-account indicator together below the name. The computer marks a confirmed match to the default local Claude, Codex, or Gemini account. The row below the bars shows Ⓒ Codex credits and ↶ earned resets; for Claude it shows ✦ the remaining Fable weekly limit as a percentage, ↶ regular earned resets, and ✦ Fable resets as a count; for Gemini it shows Ⓒ AI credits. Purchased Claude credits appear in the main window and Overview, with their reported currency, such as **€42.75**, separately from the monthly spending limit. Each reset category shows its own expiry in the app and Dashboard. In the app, Claude cards show the purchased balance and add a Fable panel with its own countdown and reset date; Gemini cards show Gemini five-hour and weekly limits and AI credits, with third-party model limits available in **All usage limits**. Earned resets are separate from automatic resets. Single-limit accounts have larger panels; paired panels have equal sizes. Credit balances use short forms such as **7.1k** and **71k**, rounded down; full values remain available in tooltips and accessibility labels. Codex Prolite/Pro/Promax display as 100/200/500; Gemini `Google AI Pro`/`Ultra` and `Gemini Enterprise` display as `Pro`/`Ultra`/`Enterprise`; Claude plan names remain unchanged.

Missing data, failed updates, expired limits, and data older than ten minutes are unknown. When a refresh fails, the app shows the error on the account card. If the last reading has a known reset time that is still in the future, the card can also show the percentage and age under **Last reported**. Widgets use compact resource values, — for unknown, and ∞ for unlimited credits. Full identities and exact values remain available to accessibility and in tooltips. A reset timestamp never proves quota recovery.

## Creative Services

Higgsfield, Runway, Suno and Mureka appear in the app and the **Overview** widget. Choose **Connect all…** when two or more services still need sign-in, or **Connect** on a single card. Sign in, then choose **Save & Next** or **Done**. You can skip a service. If usage doesn't appear, choose **Billing** in the sign-in window. If the app still can't detect usage, check that you're signed in there and choose **Reload**. **Done** becomes available when the app detects billing or usage data.

New connections and reconnects share one persistent browser profile inside the app. A site may still ask you to select your Google account or approve access. Existing connections keep using their original profiles until they need sign-in again. **Disconnect** clears that service. The person menu’s **Forget shared sign-in…** clears shared sign-in sites, including Google, while keeping service domains. Opening a page in your regular browser uses that browser's separate session.

Choose **Sync** to reload billing pages. The app also checks for updates every five minutes while the dashboard is active. It loads up to two pages at once and finishes the current batch if you switch windows. You can still refresh widget accounts during a creative sync. The login helper doesn’t refresh creative services, so Overview shows them as out of date about ten minutes after the last sync in the app.

The large balance includes available extras where reported. The bar tracks the plan allowance. **Details** shows the available breakdown, billing period, renewal or cancellation, credit reset times and extra limits. A monthly credit reset can occur during an annual subscription. Missing dates stay unknown. After a failed refresh, the previous balance appears only under **Last reported** in **Details**. These website responses can change, and some services only provide a reset frequency.

WebKit manages the sign-in data. The app reads selected usage and account fields from service responses, including billing data delivered with Suno’s account page, and keeps the full snapshot in a private file outside the widget App Group. Overview receives a separate copy with the displayed plan, balance, billing dates and account label, without prices, seats or browser session details. It never imports cookies from your browser or credentials from MCP clients.

## Build and test

Requires Xcode. Configure signing, team, and App Group for the app, helper, and widget in `CodexUsageViewer.xcodeproj`.

```sh
./scripts/build.sh
swift test
python3 scripts/test_version.py
./scripts/render_widgets.sh
```

Output: `build/Build/Products/Release/AI Usage Viewer.app`.

Swift tests and offscreen widget renders use fixtures and do not drive the desktop UI. There is no automated UI test target. Live-account and desktop widget checks are separate.

To run the same GitHub update check from the installed app without opening windows or starting account connections:

```sh
"/Applications/AI Usage Viewer.app/Contents/MacOS/AI Usage Viewer" --check-for-updates
```

The command prints JSON with the installed version and update status, and exits with a nonzero status if the check fails.

After adding sources, run `ruby scripts/generate_project.rb` (requires the `xcodeproj` gem).

## Releases

Update `VERSION` and `docs/releases/<version>.md`, validate, and commit. From a clean tree:

```sh
release_version=$(cat VERSION)
python3 scripts/release.py "$release_version" --notes "docs/releases/$release_version.md"
```

Notarization uses the existing Keychain profile named in [Config/notary-profile.txt](Config/notary-profile.txt), currently `emoji-picker-macos-notary`. Set `NOTARY_PROFILE` to override it on another Mac.

Publishes a signed, notarized universal ZIP and checksum. Builds display `<latest release tag>-<commits since that tag>`, such as `2.3.1-0`. Never move a published tag.

## Privacy

Codex credentials stay in private app-owned `CODEX_HOME` directories under `~/Library/Application Support/CodexUsageViewer/Accounts/account-{1,2,3}`. Claude uses separate app-owned `CLAUDE_CONFIG_DIR` directories and the CLI’s directory-scoped credential storage. Gemini uses separate app-owned `HOME` directories under `~/Library/Application Support/CodexUsageViewer/GeminiAccounts/account-{1,2,3}` with Antigravity CLI (`agy`). Codex plugins are turned off in the app-owned folders. Never copy, log, or commit credentials. Widgets receive sanitized snapshots; Chrome cookies are not read.

Uses [Codex app-server](https://learn.chatgpt.com/docs/app-server#auth-endpoints) account methods without inference. The default local identity is read through `account/read`, without login, logout, or token refresh. Names come only from app-owned logins matched to the official account email, with email fallback.

Claude sign-in and identity use Claude Code’s [authentication commands and isolated account directories](https://code.claude.com/docs/en/authentication#log-in-with-multiple-accounts), requiring version 2.1.268 or later. Token renewal uses the CLI’s [refresh-token environment variables](https://code.claude.com/docs/en/env-vars). Each refresh token works once, so the helper renews about 30 minutes before the access token expires, ahead of the CLI’s own renewal, and lets a started renewal finish even when quitting. A renewal that fails because the Mac is offline or the server is slow keeps the account connected and is retried. Anthropic still ends each Claude sign-in after about a month; `claude auth status` reports the date. Usage, the Fable weekly limit, and earned resets are read from Anthropic’s OAuth usage endpoint using only that account’s app-owned credentials. Purchased balances use the OAuth profile’s organization and its prepaid credits endpoint, following Claude Code’s currency units. Only the balance and currency are retained from billing responses; purchased Claude credits are displayed only in the main window and Overview widget. The usage request carries the installed Claude Code version as its user agent, because the endpoint reports earned resets only to Claude Code. These endpoints are not documented stable public APIs; unavailable or changed responses remain unknown. A missing credit balance does not prevent regular usage from updating. Local Claude detection uses only the CLI’s [`auth status --json` command](https://code.claude.com/docs/en/cli-reference), validates the reported default directory, and matches the returned email to a connected Claude account. It never reads the normal Claude account’s credential files or Keychain values directly, or logs in, logs out, or renews its tokens. Local badges expire when their identity checks become stale.

Gemini sign-in, quota usage, and AI credits use Antigravity CLI (`agy`) via its [ACP server](https://antigravity.google/docs/ide/extensions/acp) and [`agy usage --json`](https://antigravity.google/docs/cli/commands/usage) inside each account’s isolated `HOME`. The plan is read hourly because each read saves an empty session there; earlier ones are deleted with `agy conversations clean`. Local Gemini detection uses only read-only ACP `initialize` + `session/list`, without reading Keychain values or calling `session/new` or `logout`.

The app keeps its original bundle identifiers and storage paths so existing Codex sign-ins, preferences, and desktop widgets survive the rename. Legacy three-account configurations are preserved; new installations start with one account.

## License

[MIT](LICENSE). Claude, Codex, Gemini and the other service names and logos belong to their owners.
