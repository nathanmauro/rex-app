# Wire Protocol Contract (`rex-bridge.v1` + Direct Rex rev 37)

This document is the single frozen wire contract shared by `bridge/` (Bun TS), `android/` (Kotlin), and `ios/` (Swift). Golden JSON payloads live in `shared/fixtures/`.

## Conventions

- **Casing rule (strict):**
  - `rex-bridge.v1` REST & `WS /ws` payloads use **`camelCase`** everywhere (matches Bosun `/voice/place` fields like `appBusy` and avoids Swift/Kotlin key-conversion traps on UUID-keyed dictionaries).
  - Direct Rex (`rex.control.v1` rev 37) uses Rex's verbatim **`snake_case`** (`session_id`, `block_id`, `window_id`, `bytes_written`, etc.).
- **Identifiers:** Always full opaque strings (`session:<uuidv7>`, `window:<uuidv7>`, `block:<uuidv7>`, `client:<uuidv7>`, `host:<uuidv7>`). **Never truncate UUIDv7 prefixes.** URL-encode `:blockId` when sending in REST paths if needed; bridge MUST accept both literal `block:019a...` and percent-encoded `block%3A019a...`.
- **Timestamps:** ISO-8601 UTC strings (`YYYY-MM-DDTHH:mm:ss.sssZ`). Keepalive `ts` fields use integer Unix epoch milliseconds.
- **Forward compatibility:** Clients MUST ignore unknown JSON keys (`ignoreUnknownKeys = true` in Kotlin; standard `Codable` in Swift).

## Default Endpoints

| Service                  | Loopback (Mac / iOS Sim)                                      | Android Emulator        | Tailnet (Owner-only)                  |
| ------------------------ | ------------------------------------------------------------- | ----------------------- | ------------------------------------- |
| `rex-bridge` HTTP        | `http://127.0.0.1:7460`                                       | `http://10.0.2.2:7460`  | `https://my-mac.example.ts.net:8460`  |
| `rex-bridge` WS          | `ws://127.0.0.1:7460/ws`                                      | `ws://10.0.2.2:7460/ws` | `wss://my-mac.example.ts.net:8460/ws` |
| Direct Rex (`tsnet`)     | Unix socket (`~/Library/Application Support/rex/server.sock`) | —                       | `https://my-mac-rex.example.ts.net`   |
| Bosun realtime (proxied) | `http://127.0.0.1:7496`                                       | `http://10.0.2.2:7496`  | `https://my-mac.example.ts.net:8496`  |
| Bosun LiveKit SFU        | `ws://127.0.0.1:7880`                                         | `ws://10.0.2.2:7880`    | `wss://my-mac.example.ts.net:8495`    |

## Authentication & Origin Policy (`rex-bridge`)

Zero accounts, passwords, or static bearer tokens on mobile. Remote exposure is exclusively via `tailscale serve` (never Tailscale Funnel).

1. **`Host` header allowlist** (port ignored or exact host:port):
   - Always allowed on bare loopback: `127.0.0.1`, `localhost`, `[::1]`, `10.0.2.2`.
   - Tailnet host(s) from `--allowed-hosts` / `REX_BRIDGE_ALLOWED_HOSTS` (default: none, so a bare
     run serves loopback clients only).
   - Unknown `Host` → `403 origin_denied`.
2. **`Origin` header check** (when present; native clients normally omit `Origin`):
   - Scheme MUST be `http:` or `https:` and hostname MUST match the `Host` allowlist.
   - Mismatched `Origin` → `403 origin_denied`.
3. **`Tailscale-User-Login` identity check:**
   - If the request arrives from a non-loopback peer **OR** includes **any** `X-Forwarded-*` header:
     - `Tailscale-User-Login` MUST be present (else `403 auth_required`).
     - When `REX_BRIDGE_OWNER_LOGIN` is set, `Tailscale-User-Login` MUST equal it case-insensitively (else `403 forbidden_user`).
   - Bare loopback peer (`127.0.0.1` / `::1`) with **no** `X-Forwarded-*` headers is permitted for simulators, Android emulator (`10.0.2.2`), and local tests.
4. **No redirects on auth failure:** `GET /api/health` returns JSON `403` (`auth_required` / `forbidden_user`) so clients probing after 4 WS failures can distinguish Tailscale auth rejection from offline/VPN-down.
5. **Secret hygiene:** `bosun` attach daemon bearer tokens (`~/.local/state/bosun/attach/server.json`) and LiveKit API secrets (`~/.config/bosun/livekit.yaml`) NEVER leave the Mac. Bridge MUST redact credential-like substrings (`sk-...`, `Bearer ...`, `ghp_...`, `xoxb-...`) from `lastWords`, `commandPreview`, `outputPreview`, and server logs.

## Error Envelope & Canonical Codes

Every non-2xx REST response returns:

```json
{
  "ok": false,
  "error": {
    "code": "input_busy",
    "message": "Mac user appears to be typing in this pane.",
    "retryable": true,
    "details": {
      "draftPreview": "bun test --fi"
    }
  }
}
```

| Code                        | HTTP | Retryable | Meaning                                                                                                               |
| --------------------------- | ---- | --------- | --------------------------------------------------------------------------------------------------------------------- |
| `invalid_request`           | 400  | `false`   | Malformed JSON, missing field, or invalid parameter.                                                                  |
| `auth_required`             | 403  | `false`   | Proxied/remote request missing `Tailscale-User-Login`.                                                                |
| `forbidden_user`            | 403  | `false`   | `Tailscale-User-Login` does not match `REX_BRIDGE_OWNER_LOGIN`.                                                       |
| `origin_denied`             | 403  | `false`   | `Host` or `Origin` not in allowlist.                                                                                  |
| `verb_not_allowed`          | 403  | `false`   | Action name or key not in narrow server allowlist.                                                                    |
| `not_found`                 | 404  | `false`   | Unknown session, window, block, prompt, or option ID.                                                                 |
| `conflict`                  | 409  | `false`   | State mismatch (e.g. resizing a block not owned by caller).                                                           |
| `input_busy`                | 409  | `true`    | Color-aware pre-write check detected non-placeholder text typed in composer.                                          |
| `agent_blocked`             | 409  | `false`   | Pane is `blocked` on a prompt; answer via `/prompt/answer` instead of blind send.                                     |
| `mode_2004_off`             | 409  | `false`   | Multi-line text refused because DEC bracketed paste mode 2004 is OFF.                                                 |
| `prompt_changed`            | 409  | `false`   | Screen fingerprint no longer matches `PromptCard.fingerprint`.                                                        |
| `prompt_unarmed`            | 409  | `true`    | Prompt disappeared or reset during the 300 ms arming wait.                                                            |
| `confirm_required`          | 409  | `false`   | Widening/destructive prompt option, action, or active pane close requires `confirmed: true`.                          |
| `duplicate_idempotency_key` | 409  | `false`   | Same `idempotencyKey` reused with a different request payload. (Same payload returns `200` with `status: "deduped"`.) |
| `payload_too_large`         | 413  | `false`   | Request exceeds size cap (e.g. `> 10 MiB` audio upload, `> 256 KiB` send text).                                       |
| `rate_limited`              | 429  | `true`    | Caller exceeded mutation burst limit.                                                                                 |
| `internal_error`            | 500  | `true`    | Unexpected bridge error.                                                                                              |
| `rex_unavailable`           | 503  | `true`    | Rex control/data socket disconnected or unreachable.                                                                  |
| `bosun_unavailable`         | 503  | `true`    | Local `bosun-realtime` or attach daemon unavailable.                                                                  |
| `stt_unavailable`           | 503  | `true`    | Local Parakeet binary missing or failed.                                                                              |
| `prompt_verify_failed`      | 504  | `true`    | Prompt key sent after 300 ms guard, but prompt stayed identical on re-read.                                           |

## Core JSON Schemas

### Scalar Enums

```ts
type AgentKind = 'claude' | 'codex' | 'agy' | 'shell';
type BlockState = 'blocked' | 'error' | 'working' | 'done' | 'idle';
type PromptKind = 'permission' | 'question' | 'auth';
type VoiceMode = 'operator' | 'session';
type VoicePlace = 'room' | 'starting' | 'mac' | 'phone' | 'other' | 'off';
type BosunAttachStatus =
  | 'started'
  | 'already_running'
  | 'moved'
  | 'voice_failed'
  | 'running_elsewhere'
  | 'changed'
  | 'needs_choice'
  | 'failed';
```

### `StateSnapshot`

```ts
interface StateSnapshot {
  protocolVersion: 'rex-bridge.v1';
  mode: 'live' | 'demo';
  revision: number;
  generatedAt: string; // ISO-8601 UTC
  host: HostInfo;
  attentionCount: number; // count of non-muted blocks with state === 'blocked'
  counts: StateCounts;
  sessions: SessionGroup[];
  blocks: BlockSummary[]; // canonical Pulse order
  voice: VoicePlaceState;
}

interface HostInfo {
  hostId: string;
  hostName: string;
  tailnetUrl: string;
  directRexUrl: string;
  rexApiRevision: number;
  rexServerVersion: string;
  rexConnected: boolean;
}

interface StateCounts {
  all: number;
  pinned: number;
  needsYou: number; // blocked + error
  blocked: number;
  error: number;
  working: number;
  done: number;
  idle: number;
  unread: number;
}
```

**Canonical Pulse sort order:**

1. `pinned === true` first, ordered internally by state urgency (`blocked → error → working → done → idle`), then `updatedAt` desc, then full `blockId` asc.
2. Unpinned sections in order: `blocked → error → working → done → idle`, ordered internally by `updatedAt` desc, then full `blockId` asc.
3. `attentionCount` counts all **non-muted** blocks with `state === 'blocked'` (including pinned ones). Tapping **`? N`** cycles through those blocks (falling back to `error` blocks if `blocked === 0`). The **`Needs you`** filter chip matches `state === 'blocked' || state === 'error'`.

### `BlockSummary` & `BlockMeta`

```ts
interface BlockMeta {
  pinned: boolean;
  muted: boolean;
  unread: boolean;
  unreadCount: number;
}

interface BlockSummary extends BlockMeta {
  blockId: string; // full "block:<uuidv7>"
  sessionId: string; // full "session:<uuidv7>"
  windowId: string; // full "window:<uuidv7>"
  sessionLabel: string;
  windowLabel: string;
  title: string;
  agent: AgentKind;
  agentApp: string; // e.g. "claude-code", "codex", "antigravity", "zsh", "bun"
  state: BlockState;
  blockedKind: PromptKind | null;
  progress: number | null; // 0..100
  lastWords: string; // max 240 chars, redacted
  cwd: string;
  repo: string | null;
  branch: string | null;
  dirty: boolean;
  diffAdded: number;
  diffRemoved: number;
  ports: number[]; // sorted ascending TCP ports
  hasTranscript: boolean;
  transcriptProfile: string | null; // e.g. "~/.claude", "~/.claude-work", "~/.codex"
  voiceAttached: boolean;
  lastExit: number | null;
  mode2004: boolean;
  cols: number;
  rows: number;
  ownerClientId: string | null;
  updatedAt: string;
  prompt: PromptCard | null;
  elevatedChildStatus: boolean;
  flavor: string; // "terminal"
  activity?: BlockActivity | null; // optional; see below
}

interface BlockActivity {
  verb: string; // the agent's word, no ellipsis: "Pontificating"
  sinceMs: number | null; // epoch ms this stretch of work started; null when no time shown
  detail: string | null; // e.g. "↓ 47.7k tokens · thought for 1s"; null when nothing is left
}
```

`activity` is the agent's live working line, the spinner row Claude Code draws while it works
(`✽ Seasoning… (8m 23s · ↓ 47.7k tokens · thought for 1s)`). The bridge reads it off a Herdr
pane's screen about every 2 seconds, only while the block is `working` and a client is subscribed
to its transcript; otherwise it is `null`. `sinceMs` stays put for the length of one stretch of
work, so clients count the elapsed time up themselves; `detail` may change on every read. Key
hints such as `esc to interrupt` are dropped.

### `SessionGroup`, `WindowGroup`, & `PaneRect`

```ts
interface SessionGroup {
  sessionId: string;
  label: string;
  revision: number;
  activeWindowId: string | null;
  windows: WindowGroup[];
}

interface WindowGroup {
  windowId: string;
  sessionId: string;
  label: string;
  index: number;
  focusedBlockId: string | null;
  panes: PaneRect[];
}

interface PaneRect {
  blockId: string;
  layer: 'tiled' | 'floating';
  x: number; // normalized 0.0..1.0
  y: number; // normalized 0.0..1.0
  w: number; // normalized 0.0..1.0
  h: number; // normalized 0.0..1.0
  focused: boolean;
  state: BlockState;
  agent: AgentKind;
  title: string;
}
```

### `PromptCard` & `PromptOption`

```ts
interface PromptCard {
  promptId: string;
  blockId: string;
  kind: PromptKind;
  title: string;
  question: string;
  commandPreview: string | null;
  fingerprint: string; // opaque hash of terminal menu region
  paintedAt: string; // ISO-8601 UTC
  armDelayMs: number; // 300 ms Claude key-drop guard
  allowCustomText: boolean;
  options: PromptOption[];
}

interface PromptOption {
  optionId: string; // opaque server-resolved ID (never a raw key digit)
  label: string;
  shortLabel: string; // <= 14 chars for fixed-height inline Pulse card strip
  description: string | null;
  isDefault: boolean;
  style: 'primary' | 'default' | 'warning' | 'danger';
  requiresConfirm: boolean;
  confirmLabel: string | null; // rendered in-place inside identical row height
  inlineVisible: boolean; // at most 2 options true per prompt
}
```

A card describes the menu on screen now, and a menu moves without the pane leaving `blocked`:
a multi-question picker steps through its questions and ends on a review step. Each step is a
new `promptId`; the bridge re-reads a blocked Herdr pane about once a second while a client is
connected, and right after every answer, so clients only render the card they are sent.

- `fingerprint` covers the question and the option labels, not the selection cursor. Moving the
  cursor on the Mac keeps the same `promptId`.
- For `kind: "question"`, `question` is the question text (never the picker's tab strip), and
  `title` reports progress through a multi-question picker: `Question · 1 of 3 answered`, then
  `Review answers` on the last step.
- The picker's own "Type something else" row is not an option. It is what `allowCustomText`
  stands for: `customText` on an answer is typed into that row, whichever `optionId` rides
  along. A step without that row (the review step) has `allowCustomText: false`.

### `TranscriptTurn` & `TranscriptToolCall`

```ts
interface TranscriptTurn {
  turnId: string;
  blockId: string;
  role: 'user' | 'assistant' | 'system';
  text: string;
  timestamp: string;
  streaming: boolean;
  model: string | null;
  tools: TranscriptToolCall[];
  durationMs: number | null;
  thinking?: string | null; // optional; redacted and capped like `text`
  thinkingMs?: number | null; // optional
}

interface TranscriptToolCall {
  toolId: string;
  name: string;
  summary: string;
  status: 'running' | 'ok' | 'error' | 'blocked';
  outputPreview: string | null;
}
```

`thinking` is the model's thinking for the message, when the transcript kept its text; Claude
Code usually keeps a short summary or nothing. `thinkingMs` is how long it thought, and may be
set while `thinking` is `null`. Both are absent on turns with no thinking. A message that has
only thought so far is still a turn with `text: ""` (`streaming` while it has no stop reason),
so clients can show it thinking; its text and tools arrive later as a `transcript_update` of
the same `turnId`.

### `BlockDetail` (`GET /api/blocks/:blockId`)

```ts
interface ProcessNode {
  pid: number;
  name: string;
  argv0: string;
  path: string | null;
  cwd: string | null;
}

interface ProcessInfo {
  lastExit: number | null;
  home: string | null;
  child: ProcessNode | null;
  foreground: ProcessNode | null;
  ancestors: ProcessNode[];
}

interface OscStatusRecord {
  id: string | null; // null for root, set for child records
  state: BlockState;
  kind: PromptKind | null;
  app: string;
  effectiveApp: string;
  progress: number | null;
  message: string | null;
  updatedAt: string;
  ownerPid: number;
  ownerName: string;
  stale: boolean; // true if filtered out during normalization
  elevated: boolean; // true if child superseded idle root
}

interface ListeningPort {
  port: number;
  protocol: 'tcp';
  address: string;
  pid: number;
  processName: string;
  url: string; // tailnet/local tap-to-open URL
}

interface TerminalModes {
  bracketedPaste2004: boolean;
  altScreen: boolean;
  applicationCursor: boolean;
  focusEvents: boolean;
  mouseTracking: boolean;
  kittyKeyboard: boolean;
}

interface TerminalSize {
  cols: number;
  rows: number;
  cellWidthPx: number;
  cellHeightPx: number;
}
```

### `GitInfo` & `DiffFile`

```ts
interface GitInfo {
  repo: string;
  rootPath: string;
  branch: string;
  upstream: string | null;
  ahead: number;
  behind: number;
  dirty: boolean;
  stagedCount: number;
  unstagedCount: number;
  untrackedCount: number;
  added: number;
  removed: number;
}

interface DiffFile {
  path: string;
  status: 'modified' | 'added' | 'deleted' | 'renamed';
  added: number;
  removed: number;
  binary: boolean;
  patch: string; // unified diff hunk text (@@ ... @@)
}
```

### `VoicePlaceState` & `VoiceCaptionSegment`

Fields `place` through `error` match `bosun/realtime/CONTRACT.md` verbatim.

```ts
interface VoicePlaceState {
  place: VoicePlace;
  app: boolean;
  appBusy: boolean;
  daemon: boolean;
  call: 'live' | 'asleep' | 'closing' | 'closed';
  audio: 'mac' | 'phone' | 'none';
  other: string | null; // "gemini" | "plex" | "duplex" | null
  transition: string | null;
  helper: boolean;
  active: string; // LiveKit identity ("pixel-app", "ipad-app", "legacy-ws", or "")
  error: string | null;
  mode: VoiceMode;
  attachedBlockId: string | null;
  attachedSessionId: string | null;
  room: string; // "bosun"
  livekitUrl: string | null;
}

interface VoiceCaptionSegment {
  id: string;
  role: 'user' | 'assistant' | 'system';
  text: string;
  closed: boolean;
  at: string;
  blockId: string | null;
}
```

### `SendRequest` & `SendResponse`

```ts
interface SendRequest {
  text: string;
  submit?: boolean; // default true
  idempotencyKey: string; // required unique key per send attempt
  forceWhileTyping?: boolean; // default false; user-confirmed override for input_busy
  allowUnsafeNewlines?: boolean; // default false; override when mode2004 === false
  flattenNewlines?: boolean; // default false; replace \n with single space
}

interface SendResponse {
  ok: true;
  blockId: string;
  idempotencyKey: string;
  status: 'sent' | 'deduped';
  bytesWritten: number;
  mode2004: boolean;
  draftCheckMs: number;
  sentAt: string;
}
```

### `RexActionItem` & Search Hits

```ts
interface RexActionItem {
  name: string; // e.g. "session.select", "pane.split.right"
  category: 'session' | 'pane' | 'client';
  label: string;
  description: string;
  requiresBlock: boolean;
  destructive: boolean; // if true, requires confirmed: true
}

interface RosterSearchHit {
  blockId: string;
  sessionId: string;
  title: string;
  sessionLabel: string;
  windowLabel: string;
  agent: AgentKind;
  state: BlockState;
  branch: string | null;
  ports: number[];
  matchField: 'title' | 'session' | 'repo' | 'branch' | 'port' | 'lastWords';
  snippet: string;
  score: number;
}

interface TranscriptSearchHit {
  blockId: string;
  turnId: string;
  role: 'user' | 'assistant';
  title: string;
  agent: AgentKind;
  timestamp: string;
  snippet: string;
  matchStart: number;
  matchLength: number;
}
```

## REST Endpoints (`rex-bridge.v1`)

All JSON request bodies require `Content-Type: application/json`. All 2xx responses contain `ok: true`.

### Health & State

- **`GET /api/health`**
  Response: `{ ok: true, protocolVersion: "rex-bridge.v1", version, mode: "live"|"demo", rexConnected, rexApiRevision, rexServerVersion, bosunAvailable, sttAvailable, hostName, uptimeMs, now }`
- **`GET /api/state`**
  Response: `{ ok: true, ...StateSnapshot }` — `StateSnapshot` fields at the top level alongside `ok: true` (matches `shared/fixtures/demo-state.json` directly).
- **`GET /api/blocks/:blockId`**
  Response: `{ ok: true, block: BlockSummary, process: ProcessInfo, oscHistory: OscStatusRecord[], ports: ListeningPort[], modes: TerminalModes, size: TerminalSize }`
- **`PATCH /api/blocks/:blockId/meta`**
  Body: `{ pinned?: boolean, muted?: boolean, unread?: boolean }`
  Response: `{ ok: true, blockId, meta: BlockMeta }`
  Persists metadata to disk and broadcasts WS `meta_updated`. Setting `unread: false` resets `unreadCount` to `0`.

### Transcripts (`Stream` Tab)

- **`GET /api/blocks/:blockId/transcript?before=<turnId>&limit=<1..100>`** (default `limit=40`)
  Response: `{ ok: true, blockId, source: "claude"|"codex"|"agy"|"demo"|"none", profilePath: string|null, sessionFile: string|null, hasMore: boolean, nextCursor: string|null, totalTurns: number, turns: TranscriptTurn[] }`

### Terminal (`Terminal` Tab) & Guarded Input

- **`GET /api/blocks/:blockId/screen?format=vt|text&lines=<1..10000>&unwrap=<true|false>`** (defaults: `format=vt`, `lines=2000`, `unwrap=true`)
  Response: `{ ok: true, blockId, format: "vt"|"text", cols, rows, cursorX, cursorY, cursorVisible, mode2004, altScreen, ownerClientId, snapshotSeq, content }`
- **`POST /api/blocks/:blockId/send`**
  Body: `SendRequest`
  Checks (in order):
  1. Idempotency store lookup (same payload → `200 { status: "deduped" }`; different payload → `409 duplicate_idempotency_key`).
  2. Active prompt guard → `409 agent_blocked`.
  3. Multi-line + DEC mode 2004 check (`terminal.modes`) → if `\n` present and `mode2004 === false` and neither `flattenNewlines` nor `allowUnsafeNewlines` → `409 mode_2004_off`.
  4. Color-aware pre-write draft check (unless `forceWhileTyping === true`) → inspects active composer line ANSI attributes; ignores dim/grey placeholder text; rejects bright/default typed text with `409 input_busy { details: { draftPreview } }`.
  5. Single atomic write via `com.superlogical.terminal.input` (`{ parts: [{ paste: payload }, ...(submit ? [{ key: "enter" }] : [])] }`). Note: Rex uses `enter`, never `return`.
     Response: `SendResponse`.
- **`POST /api/blocks/:blockId/key`**
  Body: `{ key: NamedKey, idempotencyKey?: string }`
  Allowed `NamedKey` values (strict allowlist): `enter`, `escape`, `tab`, `shift+tab`, `backspace`, `up`, `down`, `left`, `right`, `home`, `end`, `pageup`, `pagedown`, `ctrl+c`, `ctrl+d`, `ctrl+z`, `ctrl+l`, `ctrl+a`, `ctrl+e`, `ctrl+u`, `ctrl+w`, `ctrl+r`, `space`, `y`, `n`.
  Response: `{ ok: true, blockId, key, bytesWritten }`.
- **`POST /api/blocks/:blockId/prompt/answer`**
  Body: `{ promptId: string, optionId: string, fingerprint: string, confirmed?: boolean, customText?: string, idempotencyKey: string }`
  Rules:
  1. Never accepts raw key digits from the client.
  2. Verifies `promptId`, `optionId`, and current screen `fingerprint` (`409 prompt_changed` on drift).
  3. If `option.requiresConfirm && !confirmed` → `409 confirm_required`.
  4. Enforces **300 ms** minimum delay since `paintedAt` (sleeps remaining ms; re-checks fingerprint after wait).
  5. Writes resolved key(s) via `terminal.input`, re-reads screen (up to 1.5 s poll) to confirm prompt dismissed/advanced (`504 prompt_verify_failed` if unchanged).
     Response: `{ ok: true, blockId, promptId, optionId, status: "accepted"|"deduped", verified: boolean, waitMs: number }`.
- **`POST /api/blocks/:blockId/own`**
  Body: `{ mode: "take" | "release", cols?: number, rows?: number }`
  Response: `{ ok: true, blockId, owned: boolean, ownerClientId: string|null, cols, rows }`.
  (`Watch` mode never calls `take`; `Fit` calls `take` + optional initial resize; switching away or tapping `Watch` calls `release` via `session.disown_block`.)
- **`POST /api/blocks/:blockId/resize`**
  Body: `{ cols: number, rows: number, cellWidthPx?: number, cellHeightPx?: number }`
  Response: `{ ok: true, blockId, cols, rows }`.

### File Upload (§5.7)

Advertised by `block-files` in `GET /api/health` → `capabilities`. Clients hide the attach control when it is absent.

- **`POST /api/blocks/:blockId/files?name=<percent-encoded file name>`**
  Body: the raw file bytes (not multipart, not base64). `Content-Type` is the file's MIME type or `application/octet-stream`. Limit: **64 MiB** (`413 payload_too_large`, checked against `Content-Length` first and again while streaming).
  Response: `{ ok: true, blockId, name, bytes, path }`.
  - `name` is the name on disk. The receiving side may sanitize it (whitespace becomes `_`) or de-duplicate it (`shot.png`, `shot-2.png`), so clients show and insert the returned value, never the one they sent.
  - `path` is absolute on the machine that runs the block's terminal. Clients append it to the composer draft; nothing is sent to the terminal by the upload itself.
    In the draft the path is written the way a terminal writes a dragged-in file: a backslash before each of `space tab \ ' " ( ) & ; $ ` | < > * ? !`. iOS and Android must agree; `shared/wire-vectors/draft-path-token.json` holds the cases both test against.
  - `name` in the query is reduced to its last path component, stripped of control characters, and shortened to 200 UTF-8 bytes keeping the extension. A missing, empty, `.` or `..` name is `400 invalid_request`, as is an empty body.
    Checks (in order): name → block exists and can take a file (before any byte of the body is read) → body streamed to a private staging folder → copy → staging removed, on success or failure.
  - **Herdr block:** `hc put --json -- <address> <staged file>`. Core stores it beside the terminal (`~/.local/state/herdr-core/<session>/files/<terminal>/`), on the terminal's own machine for a remote pane, and removes the store with the terminal. An exited terminal is `409 conflict { details: { reason: "finished" } }`; a failed copy is `rex_unavailable { details: { backend: "herdr", reason: "failed"|"timeout"|"hc_missing" } }`.
  - **Rex block:** the bridge keeps the file in `<state-dir>/block-files/<blockId>/` and drops files older than 30 days the next time anything is stored.
  - **Demo:** nothing is stored; `path` is `/demo/files/<name>`.

### Inspect, Git Diff & Command Palette

- **`GET /api/blocks/:blockId/diff`**
  Response: `{ ok: true, blockId, git: GitInfo | null, truncated: boolean, files: DiffFile[] }`
- **`POST /api/blocks/:blockId/focus-mac`** (explicit **Show on Mac** only)
  Response: `{ ok: true, blockId, clientId: string }`
- **`GET /api/actions?q=<query>`**
  Response: `{ ok: true, clientId: string | null, clientLabel: string | null, actions: RexActionItem[] }`
- **`POST /api/actions/perform`**
  Body: `{ action: string, sessionId?: string, windowId?: string, blockId?: string, confirmed?: boolean }`
  Allowlisted action prefixes/verbs only (`403 verb_not_allowed` otherwise; `409 confirm_required` if destructive without `confirmed: true`).
  Response: `{ ok: true, action, performedAt }`.

### Workspace Lifecycle

- **`POST /api/sessions`** — Body: `{ label?: string, cwd?: string, preset?: AgentKind }` → `{ ok: true, sessionId, windowId, blockId }`
- **`POST /api/sessions/:sessionId/windows`** — Body: `{ label?: string, cwd?: string, preset?: AgentKind }` → `{ ok: true, sessionId, windowId, blockId }`
- **`POST /api/blocks/:blockId/split`** — Body: `{ direction: "right"|"down", cwd?: string, preset?: AgentKind }` → `{ ok: true, sessionId, windowId, blockId }`
- **`POST /api/blocks/:blockId/close`** — Body: `{ confirmed?: boolean }` → `{ ok: true, blockId, emptySessionRemaining: boolean }` (requires `confirmed: true` if `state` is `working` or `blocked`).

### Unified Search

- **`GET /api/search?q=<query>&scope=all|roster|transcripts&limit=<1..200>`** (defaults: `scope=all`, `limit=50`)
  Server caps transcript scans at **200 hits**, **8 GiB total scanned**, and **25 s wall clock**.
  Response: `{ ok: true, query, scope, capped, elapsedMs, rosterHits: RosterSearchHit[], transcriptHits: TranscriptSearchHit[] }`

### Voice (Bosun LiveKit v2 + Local Dictation Proxy)

- **`GET /api/voice/place`** → `{ ok: true, ...VoicePlaceState }`
- **`GET /api/voice/token?device=<id>&kind=<kind>`**
  Validates against live Bosun allowlist: `device` matches `/^(?:(?:pixel|ipad|mac)-(?:web|flick|app)|test-[a-z0-9-]{1,24})$/` and `kind` ∈ `{web, flick, ipad, mac, android}`.
  Response: `{ ok: true, url, token, room: "bosun", identity, expiresInSec: 86400, demo: boolean }`
- **`POST /api/voice/claim`** (ONLY on explicit user tap — never on connect/foreground!)
  Body: `{}`
  Proxies `bosun-realtime` `POST /voice/claim`; if 404 (older server), falls back to `POST /wake {}`.
  Response: `{ ok: boolean, via: "none"|"app"|"daemon"|"demo", place: VoicePlace, transition?: string|null, reason?: string|null }`
- **`POST /api/voice/attach`**
  Body: `{ mode: "operator"|"session", sessionId?: string, blockId?: string, take?: boolean, expect?: string }`
  Response: `{ ok: boolean, status: BosunAttachStatus, mode: VoiceMode, blockId: string|null, sessionId: string|null, current?: string|null, message?: string|null }`
- **`POST /api/voice/stop-agent`** (guarded Esc — completely separate from speaker barge-in!)
  Body: `{ blockId?: string, confirmed?: boolean }`
  Response: `{ ok: boolean, blockId: string|null, action: "guarded_esc", message?: string }`
- **`GET /api/voice/events`** (SSE `text/event-stream`)
  Events: `voice_place`, `voice_caption`, `voice_warning` (`input_busy` | `agent_blocked` | `turn_contaminated`), `heartbeat` (every 15 s).
- **`POST /api/voice/dictate`** (optional Mac Parakeet STT)
  Body: raw audio bytes (`audio/wav`, `audio/m4a`, `audio/webm`, `audio/ogg`; max `10 MiB`).
  Bridge creates isolated `TMPDIR`, spawns `~/.local/bin/transcribe` in a detached process group, kills `-pid` and removes `TMPDIR` on abort/timeout/exit.
  Response: `{ ok: true, text, durationMs, engine: "parakeet"|"demo" }`. Client inserts `text` at composer caret **unsent**.

## Multiplexed WebSocket (`WS /ws`)

Single socket carries both UTF-8 JSON control frames and binary terminal frames.

### Binary Frame Format (Server → Client)

```text
Offset  Size     Field     Description
0       1 byte   kind      0x01 = raw UTF-8 / ANSI VT terminal bytes (0x02..0xFF reserved)
1       1 byte   streamId  Client-assigned stream ID (1..255) from subscribe_terminal
2       N bytes  payload   Raw VT/ANSI bytes (GHOSTSNP & APC stripped; soft wraps preserved)
```

After a client sends `subscribe_terminal`, the server sends a JSON `terminal_ready` frame with `reset: true`, immediately followed by one or more `0x01` binary frames containing the initial scrollback replay (`unwrap: true`, no hard CRLF insertion), followed seamlessly by live PTY output chunks.

### JSON Text Frames — Client → Server

| `t`                      | Payload fields                                                                                                  | Notes                                                                                                                                                                                                                                                                                                                                                                                                                 |
| ------------------------ | --------------------------------------------------------------------------------------------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `hello`                  | `clientName`, `clientVersion`, `platform` (`"android"\|"ios"\|"ipados"\|"other"`), `lastRevision?`              | Sent immediately after WS open.                                                                                                                                                                                                                                                                                                                                                                                       |
| `ping`                   | `ts` (epoch ms)                                                                                                 | Sent after 10 s of inbound silence.                                                                                                                                                                                                                                                                                                                                                                                   |
| `subscribe_terminal`     | `blockId`, `streamId` (`1..255`), `mode?` (`"watch"\|"fit"`), `cols?`, `rows?`, `replayLines?` (default `2000`) | Default `mode` is `"watch"` (never calls `own_block`).                                                                                                                                                                                                                                                                                                                                                                |
| `unsubscribe_terminal`   | `blockId`, `streamId`                                                                                           | Releases server stream (and disowns if owned).                                                                                                                                                                                                                                                                                                                                                                        |
| `terminal_resize`        | `blockId`, `cols`, `rows`                                                                                       | Applied only when subscribed in `"fit"` mode.                                                                                                                                                                                                                                                                                                                                                                         |
| `terminal_input_raw`     | `blockId`, `data`                                                                                               | Interactive single-key / VT escape input from the Terminal tab and the key bar (Stream and Terminal). Modified keys travel here as xterm sequences (`ESC b`, `CSI 1;5A`). A Herdr block writes every byte as attach data, on the taken channel or a short same-size attach while observing, never `hc keys`: core holds `hc keys` back about 3 s after a person's attach input. Composer sends MUST use `POST /send`. |
| `subscribe_transcript`   | `blockId`                                                                                                       | Watches JSONL file for live turns.                                                                                                                                                                                                                                                                                                                                                                                    |
| `unsubscribe_transcript` | `blockId`                                                                                                       | Stops watching JSONL file.                                                                                                                                                                                                                                                                                                                                                                                            |
| `subscribe_voice`        | _(none)_                                                                                                        | Enables `voice_place`, `voice_caption`, `voice_warning` frames on `/ws`.                                                                                                                                                                                                                                                                                                                                              |
| `unsubscribe_voice`      | _(none)_                                                                                                        | Stops voice event frames.                                                                                                                                                                                                                                                                                                                                                                                             |
| `search_start`           | `searchId`, `query`, `scope?`, `limit?`                                                                         | Starts streamed search (same caps: 200 hits / 8 GB / 25 s).                                                                                                                                                                                                                                                                                                                                                           |
| `search_cancel`          | `searchId`                                                                                                      | Aborts in-flight scan immediately.                                                                                                                                                                                                                                                                                                                                                                                    |

### JSON Text Frames — Server → Client

| `t`                 | Payload fields                                                                                                     | Notes                                                         |
| ------------------- | ------------------------------------------------------------------------------------------------------------------ | ------------------------------------------------------------- |
| `welcome`           | `protocolVersion`, `mode`, `serverVersion`, `hostName`, `rexConnected`, `rexApiRevision`                           | Response to `hello`.                                          |
| `pong`              | `ts` (echoed), `serverTs`                                                                                          | Client updates RTT pill (`now - ts`).                         |
| `snapshot`          | `state: StateSnapshot`                                                                                             | Full canonical snapshot on connect or revision gap.           |
| `block_upsert`      | `revision`, `block: BlockSummary`, `attentionCount`, `counts`                                                      | Incremental update or creation.                               |
| `block_removed`     | `revision`, `blockId`, `sessionId`, `windowId`, `attentionCount`, `counts`                                         | Block closed.                                                 |
| `sessions_changed`  | `revision`, `sessions: SessionGroup[]`                                                                             | Layout/window/pane rect tree update.                          |
| `meta_updated`      | `revision`, `blockId`, `meta: BlockMeta`                                                                           | Synced pin/mute/unread change.                                |
| `terminal_ready`    | `blockId`, `streamId`, `cols`, `rows`, `mode2004`, `altScreen`, `ownerClientId`, `snapshotSeq`, `reset: true`      | Client resets VT grid **without** flipping `isUserScrolling`. |
| `terminal_meta`     | `blockId`, `streamId`, `cols?`, `rows?`, `mode2004?`, `altScreen?`, `ownerClientId?`, `exited?: { code, signal? }` | Live metadata updates.                                        |
| `terminal_error`    | `blockId`, `streamId`, `error`                                                                                     | Error scoped to one stream.                                   |
| `transcript_append` | `blockId`, `turns: TranscriptTurn[]`                                                                               | One or more new turns.                                        |
| `transcript_update` | `blockId`, `turn: TranscriptTurn`                                                                                  | In-place update to streaming turn (`turnId`).                 |
| `voice_place`       | `voice: VoicePlaceState`                                                                                           | Live handoff/active state update.                             |
| `voice_caption`     | `segment: VoiceCaptionSegment`                                                                                     | Live speech transcript caption.                               |
| `voice_warning`     | `code` (`"input_busy"\|"agent_blocked"\|"turn_contaminated"`), `blockId?`, `message`, `at`                         | Surfaces voice turn warnings.                                 |
| `search_hit`        | `searchId`, `kind` (`"roster"\|"transcript"`), `hit`                                                               | Streamed search result.                                       |
| `search_done`       | `searchId`, `capped`, `elapsedMs`, `totalHits`                                                                     | End of search stream.                                         |
| `error`             | `code`, `message`, `refType?`                                                                                      | Protocol-level error.                                         |

### Keepalive & Reconnect Timing Contract (Clients)

- **Silence ping:** send `{ t: "ping", ts }` after **10,000 ms** without any inbound frame.
- **Pong deadline:** **5,000 ms** normally; **2,500 ms** immediately after app foreground/wake.
- **Frozen-timer guard:** if wall clock advances `> 2,000 ms` past a scheduled timer, send an immediate ping instead of falsely marking the link dead.
- **Reconnect backoff:** exponential **500 ms → 10,000 ms** (±20% jitter). Reset to `500 ms` upon receiving `welcome`.
- **4-fail health probe:** after **4 consecutive failed attempts**, issue `GET /api/health`:
  - `403` → display Tailscale auth error banner (do not spin fast).
  - Network/DNS failure → display unreachable banner with **Open Tailscale** button and optional **Switch to Direct Rex** button.
- **Draft safety:** unsent composer drafts stay persisted locally keyed by full `blockId` and are **NEVER** auto-sent on reconnect.

## Direct Rex Wire Notes (API Revision 37)

Used by both `bridge/` (upstream to Rex) and mobile `DirectRexTransport` (zero-bridge fallback to `wss://my-mac-rex.example.ts.net`). Note: Rex Server exposes **no REST RPC endpoints and no SSE** — only WebSockets plus read-only `GET /api/help` and `GET /llms.txt`.

### Control WebSocket (`GET /api/control`, subprotocol `rex.control.v1`)

- **Handshake (5 s deadline):** Keep `hello` **< 512 bytes and uncompressed** so `reconnect_token` is never compressed.
  ```json
  // C -> S
  {"type":"hello","api_revision":37,"client":{"kind":"app","platform":"other","name":"rex-app","version":"0.1.0"}}
  // S -> C
  {"type":"welcome","protocol":"rex.control.v1","limits":{"max_message_bytes":1048576},"client":{"id":"client:<uuid>","reconnect_token":"<secret>"},"api_revision":37,"api_server_revision":37}
  ```
- **RPC envelope:** `id` MUST be a non-empty string unique among in-flight requests (else WS close `1002`).
  ```json
  {"type":"request","id":"1","method":"com.superlogical.terminal.input","payload":{"session_id":"session:<uuid>","block_id":"block:<uuid>","args":{"parts":[{"paste":"ls"},{"key":"enter"}]}}}
  {"type":"response","id":"1","seq":0,"payload":{"bytes_written":3}}
  {"type":"response","id":"1","seq":0,"error":{"code":"not_found","message":"...","status":404}}
  ```
- **Ordering:** 28 layout/focus/input RPCs (`block.event`, `client.key`, `client.action`, `session.focus_*`, `session.new_*`, `block.close`, `session.own_block`, etc.) run sequentially; `terminal.write` / `terminal.input` run **concurrently** (always await response before sending dependent writes).
- **Bootstrap & seq reconciliation:** Call `session.bootstrap` (`attach_all`, `event_scope: "all"`, `server_status`, optional `data_tickets`) in 1 RTT. Apply response `view`, drop events with `seq <= response.seq`, apply `seq > response.seq`, dedupe by monotonic `session.view.revision`. Trust `block_owner_changed` events over stale APC `resize.owner`.
- **Limits & keepalive:** `max_message_bytes = 1 MiB`; event backlog = `8 MiB` (`1008`); server pings every `120 s` (`60 s` timeout, 3 misses → `1001`). Unclean drop preserves client + attachments for **60 s** (`reconnect_token` valid ~55 s); missed events are **not** replayed — re-fetch `session.view`.
- **Key methods:** `session.bootstrap`, `session.view`, `session.own_block` (`mode: "request"|"take"`), `session.disown_block`, `data.connect` (requires `session.attach`/`bootstrap`; `attach_all` alone fails `conflict`), `com.superlogical.terminal.{input,write,format,program_status,process,ports,modes,size,resize,title,pwd}`, `client.{list,inspect,perform}`.

### Terminal Data WebSocket (`GET /api/data`, subprotocol `rex.data.terminal.v1`)

Uncompressed little-endian binary frames (1–64 KiB chunks), unidirectional server → client per block. Tickets are 16 bytes (22-char base64url), single-use, 60 s TTL.

- **`HELLO` (C → S, 17 B):** `[0x01][16B ticket]`
- **`RESUME` (C → S, 25 B):** `[0x02][16B reconnect_token][u64 exact_bytes_consumed]`
- **`WELCOME` (S → C, 32 B):** `[0x81][16B reconnect_token][3B 0x00][u32 resume_ttl_ms=60000][u64 channel_nonce!=0]`
- **`REJECT` (S → C, 2 B):** `[0x82][reason 0x01..0x07]` (`0x01` bad/expired/used — keep previous token on transient retry; `0x02` duplicate stream; `0x03` closed/undercount — fall back to fresh `data.connect`; `0x05` malformed/overcount; `0x07` wrong subprotocol).
- **Close rule:** Send WS close `1000` ONLY when truly unsubscribing; unclean drops stay buffered 60 s (1 MiB window) for `RESUME`. Count **every** byte received after `WELCOME` (including `GHOSTSNP` and APC bytes!).
- **`GHOSTSNP` & APC handling:**
  1. Stream starts with Ghostty binary snapshot magic `GHOSTSNP` (`47 48 4f 53 54 53 4e 50`), followed by nonce-authenticated APC frames:
     `ESC _ rex1;<decimal_nonce>;<json> ESC \` (`0x1b 0x5f ... 0x1b 0x5c`).
  2. Parse `<decimal_nonce>` and **drop** any APC frame whose nonce ≠ `WELCOME.channel_nonce`.
  3. APC `type` values: `resize` (`cols`, `rows`, `cell_width_px`, `cell_height_px`, `owner`), `theme`, `child_exited`.
  4. **Never feed `GHOSTSNP` into a standard VT parser.** Skip stream bytes up through the initial `resize` APC, seed history via `com.superlogical.terminal.format` (`format: "vt"`, `unwrap: true`), then forward all subsequent raw PTY VT bytes.
