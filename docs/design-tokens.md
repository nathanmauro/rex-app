# Design Tokens, UX Spec & Deep Links

Visual language inherited from `herdr-phone/web/styles/tokens.css` and `themes.css`, tuned for native OLED phones (Pixel 10 Pro XL) and large tablets (`iPad Pro 13-inch (M5)`).

**Design philosophy:** Near-neutral surfaces, one saturated blue accent for selection/focus/user action, quiet **non-blue** agent states, zero web fonts, zero visual chrome that steals lines from agent output.

## 1. Color Themes (4 Built-In)

Theme IDs used in settings, deep links, and launch args: `charcoal` (default), `oled`, `tokyo-night`, `light`.

| Token               | `charcoal` (Default) | `oled` (OLED Black) | `tokyo-night`     | `light`           |
| ------------------- | -------------------- | ------------------- | ----------------- | ----------------- |
| `bg`                | `#0F0F11`            | `#000000`           | `#1A1B26`         | `#F2F2F0`         |
| `bgPanel`           | `#17171A`            | `#000000`           | `#1A1B26`         | `#FAFAF9`         |
| `bgElevated`        | `#1F1F23`            | `#0A0A0C`           | `#24283B`         | `#EFEFED`         |
| `bgHover`           | `#29292E`            | `#161619`           | `#292E42`         | `#E6E6E3`         |
| `bgInput`           | `#141416`            | `#050507`           | `#161722`         | `#FFFFFF`         |
| `border`            | `#29292E`            | `#242736`           | `#414868`         | `#DCDCD8`         |
| `borderStrong`      | `#3A3A41`            | `#4A5172`           | `#565F89`         | `#C4C4BF`         |
| `text`              | `#D4D4D8`            | `#D8DDF2`           | `#C0CAF5`         | `#242424`         |
| `textDim`           | `#93939C`            | `#9BA3C7`           | `#A9B1D6`         | `#5F5B56`         |
| `textStrong`        | `#F4F4F5`            | `#F4F6FF`           | `#E2E8FF`         | `#111111`         |
| `accent`            | `#5B9DFF`            | `#7AA2F7`           | `#7AA2F7`         | `#1D63DC`         |
| `accentTint`        | `#5B9DFF` @ `14%`    | `#7AA2F7` @ `14%`   | `#7AA2F7` @ `13%` | `#1D63DC` @ `10%` |
| `primary`           | `#4A8DF0`            | `#7AA2F7`           | `#7AA2F7`         | `#1D63DC`         |
| `primaryText`       | `#071222`            | `#070B14`           | `#1A1B26`         | `#FAFAF9`         |
| `statusIdle`        | `#6A6A75`            | `#697196`           | `#697196`         | `#5F5B56`         |
| `statusWorking`     | `#D6B25E`            | `#E0AF68`           | `#E0AF68`         | `#8A5300`         |
| `statusWorkingTint` | `#D6B25E` @ `14%`    | `#E0AF68` @ `14%`   | `#E0AF68` @ `14%` | `#8A5300` @ `12%` |
| `statusBlocked`     | `#F0857A`            | `#FC7A92`           | `#FC7A92`         | `#B3261E`         |
| `statusBlockedTint` | `#F0857A` @ `14%`    | `#FC7A92` @ `14%`   | `#FC7A92` @ `14%` | `#B3261E` @ `12%` |
| `statusError`       | `#E5534B`            | `#F7596E`           | `#F7768E`         | `#9E1C1C`         |
| `statusErrorTint`   | `#E5534B` @ `16%`    | `#F7596E` @ `16%`   | `#F7768E` @ `16%` | `#9E1C1C` @ `13%` |
| `statusDone`        | `#9BBF7F`            | `#9ECE6A`           | `#9ECE6A`         | `#22743A`         |
| `statusDoneTint`    | `#9BBF7F` @ `14%`    | `#9ECE6A` @ `14%`   | `#9ECE6A` @ `14%` | `#22743A` @ `12%` |
| `scrim`             | `#000000` @ `60%`    | `#000000` @ `72%`   | `#1A1B26` @ `55%` | `#141414` @ `35%` |
| `termBg`            | `#17171A`            | `#000000`           | `#1A1B26`         | `#FAFAF9`         |
| `termFg`            | `#D4D4D8`            | `#D8DDF2`           | `#C0CAF5`         | `#242424`         |
| `termCursor`        | `#D4D4D8`            | `#C0CAF5`           | `#C0CAF5`         | `#242424`         |
| `termSelection`     | `#3A3A41`            | `#2D3650`           | `#2D3650`         | `#DEDAD3`         |
| `termFind`          | `#5C4C1C`            | `#5C4C1C`           | `#4E4420`         | `#F2DF9B`         |
| `termFindCurrent`   | `#D6B25E`            | `#E0AF68`           | `#E0AF68`         | `#8A5300`         |

> **Why `statusWorking` is amber across all 4 themes:** Keeps agent states quiet and never blue, so blue (`accent`) stays unambiguous for user selection, links, focus, and Send.

### Agent Marks

| `agent`  | Display Name | Monogram / Glyph | Dark Themes (`charcoal`/`oled`/`tokyo-night`) | `light`   | Tint Alpha               |
| -------- | ------------ | ---------------- | --------------------------------------------- | --------- | ------------------------ |
| `claude` | Claude       | `C`              | `#D9926F`                                     | `#A8501F` | Dark `16%` / Light `12%` |
| `codex`  | Codex        | `X`              | `#C8C8D0`                                     | `#3F3F47` | Dark `13%` / Light `10%` |
| `agy`    | Agy          | `A`              | `#A894E6`                                     | `#5B42B0` | Dark `15%` / Light `12%` |
| `shell`  | Shell        | `>_`             | `#7E8291`                                     | `#5F5B56` | Dark `14%` / Light `10%` |

### Voice Capsule Ring Colors

| Voice State                 | Ring / Dot Token | Behavior                                                   |
| --------------------------- | ---------------- | ---------------------------------------------------------- |
| `off`                       | `borderStrong`   | Static muted pill; zero network/audio active.              |
| `starting` / `reconnecting` | `statusWorking`  | Soft breathing opacity (`2000 ms` cycle).                  |
| `listening`                 | `statusDone`     | Live amplitude ring driven by mic RMS.                     |
| `speaking`                  | `statusWorking`  | Live amplitude ring driven by inbound `voice` track level. |
| `ptt`                       | `accent`         | Crisp solid ring + subtle haptic tick on press/release.    |
| `error`                     | `statusError`    | Static alert dot; tap opens Voice Sheet error details.     |

### Terminal ANSI 16-Color Palette

| Index | Name           | `charcoal` / `oled` | `tokyo-night` | `light`   |
| ----- | -------------- | ------------------- | ------------- | --------- |
| 0     | Black          | `#1F1F23`           | `#15161E`     | `#242424` |
| 1     | Red            | `#E5534B`           | `#F7768E`     | `#B3261E` |
| 2     | Green          | `#9BBF7F`           | `#9ECE6A`     | `#22743A` |
| 3     | Yellow         | `#D6B25E`           | `#E0AF68`     | `#8A5300` |
| 4     | Blue           | `#5B9DFF`           | `#7AA2F7`     | `#0B6E8A` |
| 5     | Magenta        | `#B89BF2`           | `#BB9AF7`     | `#6F42C1` |
| 6     | Cyan           | `#63C5CE`           | `#7DCFFF`     | `#0F6F74` |
| 7     | White          | `#D4D4D8`           | `#A9B1D6`     | `#5F5B56` |
| 8     | Bright Black   | `#6A6A75`           | `#565F89`     | `#4E4B47` |
| 9     | Bright Red     | `#F0857A`           | `#FF899D`     | `#C92D24` |
| 10    | Bright Green   | `#B2D497`           | `#B9F27C`     | `#277D3F` |
| 11    | Bright Yellow  | `#E6C87A`           | `#F2C97D`     | `#9F6100` |
| 12    | Bright Blue    | `#85B7FF`           | `#8DB0FF`     | `#1A7391` |
| 13    | Bright Magenta | `#CEB8F8`           | `#CAAEFB`     | `#7F52D1` |
| 14    | Bright Cyan    | `#89DCE3`           | `#A4DAFF`     | `#13767E` |
| 15    | Bright White   | `#F4F4F5`           | `#E2E8FF`     | `#111111` |

Native VT renderers MUST also support **256-color (`38;5;n` / `48;5;n`)** and **24-bit truecolor (`38;2;r;g;b` / `48;2;r;g;b`)**, bold (`1`), dim (`2`), italic (`3`), underline (`4`), inverse (`7`), strikethrough (`9`), and reset (`0`).

## 2. Typography Scale

**No web fonts / bundled font bloat.** Use platform native UI and monospace families:

- **Android:** `FontFamily.SansSerif` (Roboto) + `FontFamily.Monospace`
- **iOS / iPadOS:** `.system(.body, design: .default)` (SF Pro) + `.system(.body, design: .monospaced)` (SF Mono)

| Token     | Size (`sp` / `pt`) | Line Height | Weight    | Usage                                                              |
| --------- | ------------------ | ----------- | --------- | ------------------------------------------------------------------ |
| `fs2xs`   | `11`               | `14`        | `500`     | Meta strip badges, pane rect labels, port chips                    |
| `fsXs`    | `12`               | `16`        | `500`     | Section headers, relative timestamps, tool pills                   |
| `fsSm`    | `13`               | `18`        | `400/500` | Card meta strip, filter chips, diff/terminal default               |
| `fsMd`    | `14`               | `20`        | `400/500` | Card second line (`lastWords`), prompt options                     |
| `fsChat`  | `15`               | `22`        | `400`     | Stream tab chat message bubbles                                    |
| `fsLg`    | `16`               | `22`        | `600`     | Card title, sheet headers                                          |
| `fsXl`    | `18`               | `24`        | `600`     | Screen title (`Pulse`, `Spaces`, `Settings`)                       |
| `fsInput` | **`16`**           | `22`        | `400`     | **Composer & search inputs (hard minimum `16pt` — prevents zoom)** |

Terminal pinch-to-zoom font size range: **`8pt` – `20pt`** (default `12.5pt` phone / `13.5pt` iPad, line height `1.32x`).

## 3. Spacing, Radii, Sizing & Motion

Base grid: **`4dp` / `4pt`**.

| Token                   | Value (`dp` / `pt`) | Notes                                                     |
| ----------------------- | ------------------- | --------------------------------------------------------- |
| `space1`                | `4`                 | Tight inline gap                                          |
| `space2`                | `8`                 | Chip gap, vertical compact padding                        |
| `space3`                | `12`                | Card internal horizontal padding, list gap                |
| `space4`                | `16`                | Screen horizontal margin                                  |
| `space5`                | `20`                | Sheet top/side breathing room                             |
| `space6`                | `24`                | Major section separation                                  |
| `radiusSm`              | `6`                 | Code pills, mini pane rects                               |
| `radiusMd`              | `8`                 | Buttons, prompt option rows, diff blocks                  |
| `radiusLg`              | `12`                | Session cards, prompt card container                      |
| `radiusXl`              | `16`                | Bottom sheets, voice sheet                                |
| `radiusPill`            | `999`               | Filter chips, segmented tabs, voice capsule, `? N` chip   |
| `headerHeight`          | `52`                | Compact top bar height                                    |
| `touchTargetMin`        | **`44`**            | Hard minimum interactive hit target (`44dp` / `44pt`)     |
| `promptRowHeight`       | **`48`**            | Fixed option row height inside bottom-docked Prompt Card  |
| `inlinePromptBarHeight` | **`52`**            | Fixed inline action bar height inside Pulse blocked cards |
| `terminalRightGutter`   | **`44`**            | Right margin holding floating jump-to-latest pill         |
| `agentMarkSize`         | `28`                | Rounded square (`radiusMd`) or circle agent badge         |
| `statusDotSize`         | `8`                 | Solid status indicator dot                                |
| `hairline`              | `1`                 | Crisp 1dp/1px card and surface stroke                     |

**Motion:**

- `durFast`: `120 ms` (in-place confirm swap, press tint, chevron rotate)
- `durBase`: `180 ms` (card arrival, sheet transition, segmented pill slide)
- `durBreathe`: `2000 ms` (working status dot & voice starting ring; disabled under reduced motion)
- Easing: standard ease-out `cubic-bezier(0.2, 0, 0, 1)`

## 4. Screen & Component Contracts

### Top Bar (Pulse & Spaces)

- Height `52pt`, single row, horizontal padding `16pt`:
  - **Left:** Compact connection pill (`statusDot` + `hostName` or `Demo` + `RTT ms` + mode tag `Bridge`/`Direct`). Tapping opens host switcher / diagnostics sheet.
  - **Right:**
    1. Search icon button (`44×44pt`).
    2. **`? N` Attention Jump chip** (`statusBlocked` tint when `attentionCount > 0`; cycles through non-muted `blocked` panes; hidden or quiet `0` badge when clear).
    3. View toggle (`Pulse` / `Spaces`) or clean bottom/segmented switch.

### Single-Row Combinable Filter Rail (Pulse)

Horizontal scroll strip, `8pt` gap, pill chips (`34pt` visual height inside `44pt` touch hit-box):

- **State chips (single-select, default `All`):** `All`, `Needs you` (`blocked + error`), `Working`, `Done`, `Idle`, `Pinned` (with live compact counts when `> 0`).
- **Divider (`1×18pt` `border`)**
- **Agent chips (multi-select toggleable):** `Claude`, `Codex`, `Agy`, `Shell`.
- **Divider (`1×18pt` `border`)**
- **Session chips (single/multi-select toggleable):** one pill per `SessionGroup.label` (e.g. `rex-app`, `bosun-voice`, `cockpit-ops`).
- Active filters combine with **AND** across groups (`state AND agent AND session`). Show a compact `Clear` chip whenever any non-default filter is active.

### Session Card (Pulse — Max 3 Content Lines)

Vertical padding `12pt`, horizontal `12pt`, `radiusLg` (`12pt`), `bgPanel` fill, `1pt` `border` (blocked cards use `statusBlocked` border at `55%` alpha + `3pt` left accent bar; error cards use `statusError` left accent bar):

1. **Line 1 (Header):** Agent mark (`28×28pt`) + **Title** (`fsLg`, `600`, single-line ellipsis) + optional pin/mute glyph + status dot + relative time (`fsXs`, `textDim`, e.g. `12s`, `2m`, `1h`).
2. **Line 2 (Body — max 1 line, or 2 lines if no prompt bar, never >3 total card lines):** Actual `lastWords` / blocked `prompt.question` (`fsMd`, `text` or `textStrong` when unread). For `working` panes with `progress != null`, render an inline `2pt` progress hairline beneath the card header or trailing `68%`.
3. **Line 3 (Quiet Meta Strip — single line ellipsis, `fsXs`, `textDim`, monospace for branch/port):**
   `branch* · session › window · :3000 · voice` (omit null/empty parts; `*` appended when `dirty === true`; `voice` pill tinted `statusDone` when `voiceAttached === true`; `unreadCount` dot/badge if `unread === true`).
4. **Swipe actions:**
   - **Swipe right:** Pin / Unpin + Mark Read (if unread).
   - **Swipe left:** Attach Voice / Interrupt (`^C`, with confirm if working).

### Fixed-Height Prompt Card & Inline Prompt Bar (Anti-Thumb-Shift Rule)

> **INVARIANT:** Confirming any prompt option MUST NEVER increase the height of a blocked Pulse card or bottom-docked Session Detail Prompt Card by even 1 pixel. No adjacent button may shift under a resting thumb.

- **Pulse inline prompt bar (`blocked` cards only):**
  - Strictly locked to **`52dp` / `52pt`** height (mounted below Line 3 with `8pt` top gap).
  - Default state: renders up to 2 `PromptOption` items with `inlineVisible === true` side-by-side (equal weight or primary-weighted) plus a `44pt` `…` button opening Session Detail when `options.length > 2`.
  - Confirm state (when tapping an option where `requiresConfirm === true`): **cross-fades (`120 ms`) in-place inside the exact same `52pt` container** to `[Cancel]` (left, neutral fill) + `[Confirm <short>]` (right, `statusBlocked`/`warning` fill). Zero vertical expansion!
- **Session Detail bottom-docked Prompt Card:**
  - Each `PromptOption` row is fixed at **`48dp` / `48pt`** height.
  - Tapping a `requiresConfirm === true` option replaces **only that row in-place** (`48pt` → `48pt`) with `[Cancel]` and `[Confirm]`.
  - **300 ms arming rule:** Newly rendered cards remain visually subdued (`alpha = 0.70`, taps ignored) for `prompt.armDelayMs` (`300 ms`) from appearance, matching the server-side Claude Code key-drop guard.
  - **Over `Terminal` tab:** Prompt Card **floats** over the bottom edge of the VT viewport (does NOT shrink terminal height, so zero PTY reflow!).

### Adaptive Layout (Phone vs iPadOS)

- **Compact width (`< 700pt`, Android phone / iPhone):** Single-column navigation stack (`Pulse` / `Spaces` → push `Session Detail`; modal sheets for `Search`, `Voice`, `Settings`).
- **Regular width (`>= 700pt`, `iPad Pro 13-inch (M5)` landscape & portrait):** `NavigationSplitView` — persistent `340pt` sidebar hosting `Pulse` / `Spaces` + Filter Rail + Search, detail column hosting active `Session Detail` (`Stream` / `Terminal` / `Inspect` + composer), floating `Voice Capsule` anchored bottom-trailing in detail column (popover/sheet on tap).

## 5. Deep Links, Android Intent Extras & iOS Launch Args

Used for deterministic user handoffs and automated screenshot verification (`android screen capture`, `xcrun simctl io booted screenshot`).

> **Voice deep link safety:** Opening `rexapp://voice` or passing `rex_voice_sheet=open` displays the Voice Sheet UI ONLY — it MUST **never** auto-start LiveKit, claim `bosun.active`, or open the microphone.

### Canonical `rexapp://` URL Scheme (Android + iOS)

| URL                                                        | Target Screen & Behavior                                                                                                                           |
| ---------------------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------- |
| `rexapp://pulse`                                           | Pulse triage home. Optional query: `?filter=all\|needs_you\|working\|done\|idle\|pinned&agent=claude\|codex\|agy\|shell&session=<fullSessionId>`   |
| `rexapp://spaces`                                          | Spaces tiled pane map. Optional query: `?session=<fullSessionId>`                                                                                  |
| `rexapp://session/<blockId>?tab=stream\|terminal\|inspect` | Session Detail for full `block:<uuidv7>` (accept literal `:` and `%3A`). Defaults to `stream` if `hasTranscript`, else `terminal`.                 |
| `rexapp://search?q=<query>&scope=all\|roster\|transcripts` | Opens Unified Search pre-filled and running query.                                                                                                 |
| `rexapp://voice`                                           | Opens Voice Sheet UI (never auto-claims mic). Optional: `?mode=operator\|session&block=<fullBlockId>`                                              |
| `rexapp://settings`                                        | Opens Settings & Hosts. Optional: `?section=hosts\|theme\|voice`                                                                                   |
| `rexapp://theme/<id>`                                      | Switches active theme immediately (`charcoal` \| `oled` \| `tokyo-night` \| `light`). Optional `&next=pulse\|spaces\|settings\|session/<blockId>`. |
| `rexapp://demo`                                            | Switches to demo mode. Optional `?bridge=<url>` (e.g. `http://127.0.0.1:7460` or `http://10.0.2.2:7460`).                                          |

### Android Intent Extras (`dev.nathan.rex/.MainActivity`)

```bash
adb shell am start -n dev.nathan.rex/.MainActivity \
  --ez rex_demo true \
  --es rex_bridge_url "http://10.0.2.2:7460" \
  --es rex_theme "charcoal" \
  --es rex_route "session" \
  --es rex_block_id "block:019af8a0-2001-7000-8000-000000000001" \
  --es rex_tab "stream"
```

| Extra Key         | Type      | Values                                                                   |
| ----------------- | --------- | ------------------------------------------------------------------------ |
| `rex_route`       | `String`  | `pulse`, `spaces`, `session`, `search`, `voice`, `settings`              |
| `rex_block_id`    | `String`  | Full `block:<uuidv7>`                                                    |
| `rex_tab`         | `String`  | `stream`, `terminal`, `inspect`                                          |
| `rex_filter`      | `String`  | `all`, `needs_you`, `working`, `done`, `idle`, `pinned`                  |
| `rex_agent`       | `String`  | `claude`, `codex`, `agy`, `shell` (comma-separated for multi)            |
| `rex_session_id`  | `String`  | Full `session:<uuidv7>`                                                  |
| `rex_query`       | `String`  | Pre-filled search query                                                  |
| `rex_theme`       | `String`  | `charcoal`, `oled`, `tokyo-night`, `light`                               |
| `rex_bridge_url`  | `String`  | Override bridge base URL (e.g. `http://10.0.2.2:7460`)                   |
| `rex_demo`        | `Boolean` | Enable deterministic demo mode (offline bundled fixtures or demo bridge) |
| `rex_voice_sheet` | `String`  | `open` or `closed` (UI only; never auto-claims mic)                      |

### iOS / iPadOS Launch Arguments (`dev.nathan.rex`)

```bash
xcrun simctl launch booted dev.nathan.rex \
  -rex-demo YES \
  -rex-bridge-url "http://127.0.0.1:7460" \
  -rex-theme charcoal \
  -rex-route session \
  -rex-block-id "block:019af8a0-2001-7000-8000-000000000001" \
  -rex-tab terminal
```

| Argument           | Value                                                                 |
| ------------------ | --------------------------------------------------------------------- |
| `-rex-route`       | `pulse` \| `spaces` \| `session` \| `search` \| `voice` \| `settings` |
| `-rex-block-id`    | Full `block:<uuidv7>`                                                 |
| `-rex-tab`         | `stream` \| `terminal` \| `inspect`                                   |
| `-rex-filter`      | `all` \| `needs_you` \| `working` \| `done` \| `idle` \| `pinned`     |
| `-rex-agent`       | `claude` \| `codex` \| `agy` \| `shell` (comma-separated)             |
| `-rex-session-id`  | Full `session:<uuidv7>`                                               |
| `-rex-query`       | Pre-filled search query                                               |
| `-rex-theme`       | `charcoal` \| `oled` \| `tokyo-night` \| `light`                      |
| `-rex-bridge-url`  | Override bridge base URL (e.g. `http://127.0.0.1:7460`)               |
| `-rex-demo`        | `YES` / `1` (or bare flag)                                            |
| `-rex-voice-sheet` | `open` \| `closed` (UI only; never auto-claims mic)                   |

### Example Tailscale Quick-Open Targets

- **Android:** launch package `com.tailscale.ipn` (`packageManager.getLaunchIntentForPackage("com.tailscale.ipn")`, fallback Play Store URL).
- **iOS / iPadOS:** open URL `tailscale://` (fallback App Store `https://apps.apple.com/app/tailscale/id1470499037`).
