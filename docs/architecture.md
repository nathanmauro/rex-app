# Architecture

`rex-app` pairs a thin, zero-npm-dependency Mac companion daemon (`rex-bridge`) with two native clients: an Android app (`android/`, Kotlin + Jetpack Compose + Material 3, primary phone target Pixel 10 Pro XL) and a universal Apple app (`ios/`, SwiftUI for iPhone + iPadOS, primary tablet target `iPad Pro 13-inch (M5)`).

Both native clients support **dual transport**:

1. **Bridge Mode (`BridgeTransport`, recommended default)** — connects over Tailscale Serve (or loopback in `--demo` / simulator testing) to `rex-bridge` (`:7460` local / `:8460` tailnet). Unlocks chat transcripts, git branch/dirty/diffs, synced pin/mute/unread metadata, cross-session search, guarded send + prompt verification, and Bosun LiveKit voice proxying.
2. **Direct Rex Mode (`DirectRexTransport`, zero-bridge fallback)** — connects straight to Rex Server's built-in `tsnet` endpoint (`wss://my-mac-rex.example.ts.net/api/control` and `/api/data`, API revision 37) with zero daemon running on the Mac.

Native clients replace browser PWAs specifically because mobile browsers kill mic/speaker on manual screen lock and Android WebAPK app links ignore ports (causing one tailnet PWA to hijack navigations to sibling services on other ports).

## System Topology

```mermaid
flowchart LR
    subgraph Mobile["Native Clients (dev.nathan.rex)"]
        AND["Android App\nPixel 10 Pro XL\nCompose + M3 + LiveKit 2.31"]
        IOS["iOS / iPadOS App\niPhone + iPad Pro M5\nSwiftUI + LiveKit 2.20"]
    end

    subgraph Tailnet["Tailscale WireGuard Tailnet (owner-only, never Funnel)"]
        TSB["Tailscale Serve :8460\nTailscale-User-Login header"]
        TSR["Rex tsnet :443\nmy-mac-rex.example.ts.net\nWhoIs owner-only"]
        TSLK["LiveKit SFU :8495\nUDP 50100-50200 / TCP 7881"]
    end

    subgraph Mac["Mac Host (my-mac)"]
        BR["rex-bridge (Bun TS, :7460)\nZero npm deps · --demo mode"]
        REX["Rex Server (rev 37)\nunix://.../rex/server.sock"]
        JSONL["Claude (~/.claude*/sessions)\nCodex (~/.codex/sessions)"]
        GIT["Git Repos (branch/dirty/diff)"]
        STT["Parakeet STT (optional)\n~/.local/bin/transcribe"]
        BRT["bosun-realtime (:7496)\n& bosun attach daemon"]
        LK["bosun-livekit (:7880)\nRoom: bosun"]
    end

    AND -->|"HTTPS + WS /ws"| TSB
    IOS -->|"HTTPS + WS /ws"| TSB
    TSB -->|"127.0.0.1:7460"| BR

    AND -.->|"Direct fallback\nrex.control.v1 + data"| TSR
    IOS -.->|"Direct fallback\nrex.control.v1 + data"| TSR
    TSR --> REX

    AND <-->|"Opus mic/voice\n+ RPC claim/wake"| TSLK
    IOS <-->|"Opus mic/voice\n+ RPC claim/wake"| TSLK
    TSLK --> LK <--> BRT

    BR <-->|"Persistent socket\n(~0.5 ms RPC)"| REX
    BR -->|"Read-only JSONL"| JSONL
    BR -->|"Read-only git"| GIT
    BR -.->|"Isolated TMPDIR\n+ detached pgrp"| STT
    BR <-->|"127.0.0.1 proxy\n(keeps bearer token)"| BRT
```

## Transport Capability Matrix

| Capability                                               | Bridge (`rex-bridge.v1`)                          | Direct Rex (`rex.control.v1` rev 37)                 |
| -------------------------------------------------------- | ------------------------------------------------- | ---------------------------------------------------- |
| Live session / window / pane layout (`layers[]` rects)   | Yes (normalized `SessionGroup`)                   | Yes (`session.bootstrap` / `session.view`)           |
| OSC 7501 status (`idle/working/done/blocked/error`)      | Yes (stale child filter + blocked elevation)      | Yes (client applies identical normalizer)            |
| Raw ANSI VT streaming (Watch default, explicit Fit)      | Yes (`WS /ws` binary `[0x01][streamId][vt]`)      | Yes (`rex.data.terminal.v1`, skip `GHOSTSNP`)        |
| Scrollback seed without breaking soft wraps              | Yes (`format(vt, unwrap: true)`)                  | Yes (`com.superlogical.terminal.format`)             |
| Chat transcript `Stream` tab (zero PTY resize)           | Yes (`~/.claude*/sessions` + `~/.codex/sessions`) | No (falls back to `Terminal` tab)                    |
| Cross-session transcript search                          | Yes (streamed, capped 200 hits / 8 GB / 25 s)     | Roster filter only                                   |
| Git branch, dirty stats, unified diff                    | Yes                                               | No (Rex has no git API)                              |
| Listening TCP ports & process tree                       | Yes                                               | Yes (`terminal.ports`, `terminal.process`)           |
| `Show on Mac` & Command Palette (`client.perform`)       | Yes (allowlisted named verbs)                     | Yes (allowlisted named verbs)                        |
| Guarded send (mode 2004 + color-aware draft check)       | Yes (server-enforced + disk idempotency)          | Best-effort client-side mode 2004 + `terminal.input` |
| Server-side prompt answer + 300 ms verify                | Yes (resolves `optionId`, verifies fingerprint)   | No (shows screen + explicit guarded key actions)     |
| Synced pin / mute / unread metadata                      | Yes (persisted JSON state on Mac)                 | Local-only on device                                 |
| Bosun LiveKit v2 voice proxy + attach router             | Yes (tokens + `/voice/*`, bearer kept on Mac)     | Direct token fetch only if `:8496` reachable         |
| Local Mac Parakeet dictation (`~/.local/bin/transcribe`) | Yes (optional; device STT always works)           | Device on-device STT only                            |
| Deterministic `--demo` mode (safe simulator QA)          | Yes (`shared/fixtures/*.json`)                    | Bundled fixture replay on client                     |
| Works if `rex-bridge` is stopped                         | No (auto-offers switch to Direct)                 | Yes                                                  |

### Measured Baseline Latencies (`my-mac`, rev 37)

- Persistent `wss://my-mac-rex.example.ts.net/api/control`: **15.3 ms** connect, **2.4 ms** `hello → welcome`, **0.5 ms** `server.version` RPC.
- `wss://.../api/data` (`rex.data.terminal.v1`): **9.2 ms** to `WELCOME`, **10.4 ms** for initial 27.4 KB `GHOSTSNP` + APC frame.
- `rex` CLI spawn (avoided by design): **19.4 ms** local / **32.2 ms** over Tailscale HTTPS.

## Monorepo Ownership Boundaries

| Directory          | Owner         | Stack                         | Key Constraint                                                                                                                                                                                                             |
| ------------------ | ------------- | ----------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `bridge/`          | `bridge-dev`  | Bun 1.4.4 TypeScript          | Zero npm dependencies (`package.json` has no runtime `dependencies`).                                                                                                                                                      |
| `android/`         | `android-dev` | Kotlin + Jetpack Compose + M3 | `dev.nathan.rex`, `minSdk 29`, `targetSdk 35`, `compileSdk 36`, native ANSI VT (zero WebView), `livekit-android:2.31.0`. Pin `sdk.dir` in gitignored `local.properties` to `/opt/homebrew/share/android-commandlinetools`. |
| `ios/`             | `ios-dev`     | Universal SwiftUI (`1,2`)     | `dev.nathan.rex`, `IPHONEOS_DEPLOYMENT_TARGET = 18.0` (Xcode 27.0 SDK + iOS 26.4 simulator runtime!), Swift 6.4, minimal `.xcodeproj` with synchronized root groups (no XcodeGen needed), native ANSI VT (zero WebView).   |
| `docs/`            | `architect`   | Markdown                      | Frozen single source of truth for protocol, tokens, and invariants.                                                                                                                                                        |
| `shared/fixtures/` | `architect`   | JSON                          | Loaded verbatim by `bridge --demo` and consumed by Android/iOS unit tests.                                                                                                                                                 |

## Core UX Architecture

All three tiers (`bridge`, `android`, `ios`) map cleanly to six surfaces:

1. **Pulse (Home Triage Inbox)** — Sections sorted `pinned → blocked → error → working → done → idle` (collapsible, remembered locally). Within `pinned`, sort by status urgency (`blocked → error → working → done → idle`), then `updatedAt` desc. Within status sections, sort by `updatedAt` desc, tie-break by full `blockId` asc. Single-row combinable Filter Rail (`All`, `Needs you`, `Working`, `Done`, `Idle`, `Pinned` + agent marks `Claude`, `Codex`, `Agy`, `Shell` + session chips). Top bar carries a compact connection pill (`host`, RTT ms, `Bridge`/`Direct`), Search trigger, and signature **`? N` Attention Jump chip** (`N` = count of non-muted `blocked` blocks; taps cycle through waiting blocks). Cards are max 3 lines + fixed-height inline prompt bar when blocked.
2. **Spaces (Map Toggle)** — Mirrors exact Rex `session → window → pane` hierarchy with normalized `[x, y, w, h]` tiled pane-rect previews (`layers[]`), colored by live OSC 7501 status.
3. **Session Detail** — Adaptive `NavigationSplitView` master-detail on iPad; push screen on iPhone and Android phone. 3-way segmented pill:
   - **`Stream`** (default when `hasTranscript === true`) — clean chat bubbles, collapsible tool pills, copyable fenced code blocks, zero PTY resize.
   - **`Terminal`** (default when `hasTranscript === false`) — fast native ANSI VT renderer, **`Watch` mode default**, explicit `Fit` toggle, pinch-font, floating jump-to-latest button inside a `44pt` right gutter, collapsible sticky-modifier quick-key rail (`Esc Tab Ctrl ↑ ↓ ← → ^C Enter`).
   - **`Inspect`** — process tree, foreground `cwd`, git branch/dirty + unified diff viewer, listening TCP ports with tap-to-open tailnet URL, OSC 7501 history, explicit `Show on Mac` action, and searchable Rex Command Palette.
   - **Bottom Composer Dock** — `16pt` input font (prevents mobile zoom), draft saved locally keyed by full `blockId`, hold-to-dictate mic (inserts at caret unsent), guarded Send (surfaces `input_busy` / `agent_blocked` / `mode_2004_off` banners cleanly), and quick-actions sheet (`New Session`, `New Window`, `Split Right/Down`, `Interrupt ^C`, `Read Last Turn Aloud`, `Pin`, `Mute`, `Close Pane`).
4. **Unified Search** — Instant fuzzy filter over sessions/titles/repos/branches/ports plus streamed cross-session transcript search.
5. **Persistent Voice Capsule & Voice Sheet** — Compact floating pill docked cleanly above safe-area bottom insets (never covers composer Send or terminal quick-keys). Tap opens Voice Sheet; long-press runs instant PTT. Mode toggle: **`Operator`** (cross-session Bosun brain) vs **`Session`** (bound to one `blockId` via `bosun attach`). Live amplitude ring, `Talk here` / `Mute` / `PTT` / `Barge-in` / `Disconnect`, separate guarded **`Stop agent (Esc)`**, audio route badge, live transcript captions, and handoff `place` indicator (`room | starting | mac | phone | other | off`).
6. **Settings & Hosts** — Host profiles (Bridge URL, Direct Rex URL, defaults compiled in from the gitignored `android/local.properties` / `ios/Config/Local.xcconfig`, blank otherwise, Demo toggle), 4 themes (`charcoal`, `oled`, `tokyo-night`, `light`), Bosun voice identity (`pixel-app`/`ipad-app` compatible with live `bosun/realtime/server.mjs` allowlist, plus override field for `test-*` parallel sessions), PTT vs open-mic default, and `Open Tailscale` quick-launch intent/URL.

## Voice Integration Architecture (Bosun LiveKit v2)

We do **not** modify the Bosun repository. Instead `rex-bridge` proxies local HTTP/SSE seams while native clients speak LiveKit WebRTC directly to `bosun-livekit`:

- **Mode A — Quick Dictation & TTS (zero server voice cost, works offline/direct):**
  - Android: `SpeechRecognizer` + `TextToSpeech`.
  - iOS: `SFSpeechRecognizer` (`Speech`) + `AVSpeechSynthesizer`.
  - Optional bridge upgrade: `POST /api/voice/dictate` invoking Mac Parakeet (`~/.local/bin/transcribe`). Dictated text **always lands at the composer caret unsent** so the user verifies before sending.
- **Mode B — Full-Duplex Bosun LiveKit v2:**
  - Live `bosun/realtime/server.mjs` enforces `DEVICE = /^(?:(?:pixel|ipad|mac)-(?:web|flick|app)|test-[a-z0-9-]{1,24})$/` and `KINDS = { web, flick, ipad, mac, android }`.
  - Default identities stay strictly inside that allowlist without patching Bosun:
    - Android default: `device="pixel-app"`, `kind="android"` (configurable to e.g. `test-android-rex` to run side-by-side without `DUPLICATE_IDENTITY` disconnect).
    - iPadOS / iOS default: `device="ipad-app"`, `kind="ipad"` (configurable to e.g. `test-ios-rex` on iPhone or alongside `BosunPad`).
  - Arbitration is owned exclusively by `bosun-voice` participant attributes (`bosun.active`, `bosun.epoch`, `bosun.call`). Inactive devices stay subscribed to `voice` at volume `0` with `mic` muted (`DTX=true` on client `mic`, `DTX=false` on `voice`).
  - RPC `claim` (`{ "reason": "join" | "tap" }`): send `join` on connect/reconnect (succeeds only if `bosun.active` is `""` or self); send `tap` **only** on explicit `"Talk here"` button tap. Send RPC `wake` if `bosun.call === "asleep"`.
  - `POST /api/voice/attach` wraps `BOSUN_HERDR=rex bosun attach --session <id> [--take --expect <cur>:<pid>] --json` (returning the exact Bosun status enum). Note: `bosun`'s `rex-adapter` lives in an unmerged worktree (`1f0b144`), so live session-bound voice warns and surfaces `input_busy` / `agent_blocked` / `turn_contaminated` when reported.
- **Mode C — `DemoVoiceEngine`:** deterministic simulator/offline engine emitting synthetic amplitude curves, simulated caption segments, and instant state transitions (`off → room → listening → speaking`) with zero microphone or network dependency.

## Ten Non-Negotiable Safety & Anti-Pattern Invariants

Every invariant below comes from verified failures and hardware measurements in sibling repos (`herdr-phone`, `bosun`, `rex` rev 31–37):

1. **Never truncate UUIDv7 IDs.** The first 8 hex digits share a ~65.5 s timestamp bucket. All maps, caches, drafts, deep links, diff lookups, and UI list keys MUST use full `session:<uuid>`, `window:<uuid>`, and `block:<uuid>` strings. (The demo fixtures deliberately share prefix `019af8a0` across all 8 blocks to catch truncation bugs.)
2. **Narrow named verb allowlist; zero raw shell passthrough.** No endpoint or WS message runs arbitrary CLI strings. Destructive or scope-widening actions fail closed with `confirm_required` until `confirmed: true`. Redact bearer tokens, API keys, and credential patterns from cards, logs, and push payloads.
3. **Narrow the typing race & never auto-send after disconnect.** Rex rev 37 lacks conditional writes and typing holds (CLI Gate 2 failed at 70–110 ms look-to-write). Always use a **persistent** `rex.control.v1` socket (~0.5 ms RPC), perform a **color-aware pre-write draft check** (grey placeholder ≠ typed user text), send atomically via `com.superlogical.terminal.input`, require disk-backed idempotency keys, and **never** auto-flush unsent drafts on reconnect.
4. **Check DEC mode 2004 before multi-line paste.** When bracketed paste mode `2004` is OFF, Rex `block.event paste` translates `\n` to `\r`, prematurely submitting mid-message. Query `terminal.modes` and reject unguarded multi-line writes with `mode_2004_off`.
5. **Filter stale OSC 7501 child records & elevate blocked children.** Rex `terminal.program_status` returns `{ records: [...] }` where child entries (`id` set) linger after the root returns to `idle`. Drop records whose `owner.pid` / `owner.name` no longer match the live process tree, and elevate any active `blocked` child over an `idle` root.
6. **Server-side prompt answers, 300 ms Claude key-drop guard, & fixed-height UI.** Claude Code silently drops answering keys for ~150 ms after painting a menu (`60/108` stuck → `0/108` with 300 ms wait + re-read). Never send raw client menu digits; resolve `optionId` against screen fingerprint server-side, wait until `>= 300 ms` post-paint, write the key, and re-read the screen to verify transition. Prompt cards and inline prompt bars **never grow vertically on Confirm** — swap in-place so no adjacent option shifts under a resting thumb.
7. **Never resize Mac PTYs or move Mac focus by browsing.** Default to `Stream` (transcript JSONL) when present; default `Terminal` to `Watch` (no `own_block`). Call `own_block` only on explicit `Fit`, with one exception on Android: while the Terminal tab's keyboard types into the session and the "Fit the terminal while typing" setting is on (default), raising the keyboard takes the PTY and fits it to the phone, and leaving the tab, the session or the app (or switching the setting off) releases it so the Mac size comes back. Hiding the keyboard keeps the fit, and a Take tapped by hand is never released by this. Float prompts over Terminal so opening them never refits cells. Call `client.perform` focus only on explicit **Show on Mac**.
8. **Skip `GHOSTSNP`, authenticate APC nonces, preserve soft wraps, & guard `reset()`.** In `rex.data.terminal.v1`, validate `ESC _ rex1;<decimal_nonce>;<json> ESC \` against `WELCOME.channel_nonce`, never feed `GHOSTSNP` to a VT parser, count every byte (snapshot + APCs included) for `RESUME`, seed history via `terminal.format(vt, unwrap: true)` (no hard CRLFs that break wrapped selection/Find), and suppress `isUserScrolling` transitions caused by programmatic buffer resets.
9. **Scan multi-profile Claude directories & prefer foreground `cwd`.** Glob `~/.claude*/sessions/<pid>.json` (including `~/.claude-work`, never hardcode `~/.claude`) plus `~/.codex/sessions`. Use `terminal.process.foreground.cwd` over OSC 7 `pwd` (which returns `{}` when a shell omits OSC 7).
10. **Voice stays silent until tapped, survives lock/handover, & cleans up STT processes.** Start nothing on launch; **never auto-claim `bosun.active` on foreground, connect, or visibility change**. Keep **one** `AudioSwitch` (Android) / `AVAudioSession` (iOS, `.playAndRecord` + `.voiceChat` + `[.defaultToSpeaker, .allowBluetoothHFP]`, `microphoneMuteMode = .inputMixer`) alive across `Room` instances. Reset reconnect backoff only when **media flows**. On Android: `foregroundServiceType="microphone|mediaPlayback"` + `PARTIAL_WAKE_LOCK`, no sticky restart, explicitly republish muted mic tracks after reconnect, poll `bosun.active` every 1 s, run per-direction byte/STUN watchdog (`8 s` / `3 s` / `2 s` post-handover) with make-before-break rejoin. Barge-in cuts speaker only; agent Esc is a separate guarded button. Keep daemon bearer tokens on the Mac. Run local Parakeet STT inside an isolated `TMPDIR` and detached process group (`kill -pid` on cancel/timeout).

### Operational & Rex CLI Notes

- **No Tailscale CLI inside LaunchAgents:** `tailscale` CLI fails under `launchd` outside a GUI session; configure `REX_BRIDGE_TAILNET_HOST` and `REX_BRIDGE_OWNER_LOGIN` via environment variables when launching with `cockpit-svc`.
- **Rex quirks:** key name is `enter` (never `return`); if invoking `rex` binary anywhere, pass `--autostart=false` and strip `REX_BLOCK`, `REX_WINDOW`, `REX_SESSION`; closing the last block via `block.close` leaves an empty 0-window session (`emptySessionRemaining: true`); `rex capture` uses `--format=text|html|vt` (no `--ansi`).
- **Bosun LiveKit networking:** no TURN server is configured on `bosun-livekit`; media travels over Tailscale UDP `50100–50200` / TCP `7881`. Surface ICE handover states clearly during Wi-Fi ↔ cellular switches.
- **Test isolation:** automated tests and simulator verification MUST run against `--demo` fixtures or an isolated scratch socket — never Nathan's live `server.sock` or active Bosun call.
