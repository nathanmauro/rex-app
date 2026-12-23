// Frozen wire contract types (rex-bridge.v1), canonical errors, and secret redaction.

import type { TerminalSink } from './backend.ts';

export const PROTOCOL_VERSION = 'rex-bridge.v1' as const;
export const BRIDGE_VERSION = '0.1.0' as const;
export const REX_API_REVISION = 37 as const;
export const REX_API_MIN_REVISION = 16 as const;

export const BINARY_FRAME_TERMINAL = 0x01;
export const MAX_SEND_TEXT_BYTES = 256 * 1024;
export const MAX_AUDIO_BYTES = 10 * 1024 * 1024;
export const MAX_LAST_WORDS_CHARS = 240;

export type AgentKind = 'claude' | 'codex' | 'agy' | 'shell';
export type BlockState = 'blocked' | 'error' | 'working' | 'done' | 'idle';
export type PromptKind = 'permission' | 'question' | 'auth';
export type VoiceMode = 'operator' | 'session';
export type VoicePlace = 'room' | 'starting' | 'mac' | 'phone' | 'other' | 'off';

export type BosunAttachStatus =
  | 'started'
  | 'already_running'
  | 'moved'
  | 'voice_failed'
  | 'running_elsewhere'
  | 'changed'
  | 'needs_choice'
  | 'failed';

export const BOSUN_ATTACH_STATUSES = new Set<BosunAttachStatus>([
  'started',
  'already_running',
  'moved',
  'voice_failed',
  'running_elsewhere',
  'changed',
  'needs_choice',
  'failed',
]);

export type ErrorCode =
  | 'invalid_request'
  | 'auth_required'
  | 'forbidden_user'
  | 'origin_denied'
  | 'verb_not_allowed'
  | 'not_found'
  | 'conflict'
  | 'input_busy'
  | 'agent_blocked'
  | 'mode_2004_off'
  | 'prompt_changed'
  | 'prompt_unarmed'
  | 'confirm_required'
  | 'nothing_to_undo'
  | 'duplicate_idempotency_key'
  | 'payload_too_large'
  | 'rate_limited'
  | 'internal_error'
  | 'rex_unavailable'
  | 'bosun_unavailable'
  | 'stt_unavailable'
  | 'prompt_verify_failed';

export interface ErrorEnvelope {
  ok: false;
  error: {
    code: ErrorCode;
    message: string;
    retryable: boolean;
    details?: Record<string, unknown>;
  };
}

const ERROR_DEFAULTS: Record<ErrorCode, { status: number; retryable: boolean }> = {
  invalid_request: { status: 400, retryable: false },
  auth_required: { status: 403, retryable: false },
  forbidden_user: { status: 403, retryable: false },
  origin_denied: { status: 403, retryable: false },
  verb_not_allowed: { status: 403, retryable: false },
  not_found: { status: 404, retryable: false },
  conflict: { status: 409, retryable: false },
  input_busy: { status: 409, retryable: true },
  agent_blocked: { status: 409, retryable: false },
  mode_2004_off: { status: 409, retryable: false },
  prompt_changed: { status: 409, retryable: false },
  prompt_unarmed: { status: 409, retryable: true },
  confirm_required: { status: 409, retryable: false },
  nothing_to_undo: { status: 409, retryable: false },
  duplicate_idempotency_key: { status: 409, retryable: false },
  payload_too_large: { status: 413, retryable: false },
  rate_limited: { status: 429, retryable: true },
  internal_error: { status: 500, retryable: true },
  rex_unavailable: { status: 503, retryable: true },
  bosun_unavailable: { status: 503, retryable: true },
  stt_unavailable: { status: 503, retryable: true },
  prompt_verify_failed: { status: 504, retryable: true },
};

export class BridgeError extends Error {
  readonly code: ErrorCode;
  readonly status: number;
  readonly retryable: boolean;
  readonly details?: Record<string, unknown>;

  constructor(
    code: ErrorCode,
    message: string,
    opts?: { status?: number; retryable?: boolean; details?: Record<string, unknown> }
  ) {
    super(redactSecrets(message));
    this.name = 'BridgeError';
    const meta = ERROR_DEFAULTS[code];

    this.code = code;
    this.status = opts?.status ?? meta.status;
    this.retryable = opts?.retryable ?? meta.retryable;
    this.details = opts?.details;
  }

  toEnvelope(): ErrorEnvelope {
    const error: ErrorEnvelope['error'] = {
      code: this.code,
      message: this.message,
      retryable: this.retryable,
    };

    if (this.details !== undefined) {
      error.details = this.details;
    }

    return { ok: false, error };
  }

  toResponse(): Response {
    return Response.json(this.toEnvelope(), {
      status: this.status,
      headers: { 'cache-control': 'no-store' },
    });
  }
}

export interface HostInfo {
  hostId: string;
  hostName: string;
  tailnetUrl: string;
  directRexUrl: string;
  rexApiRevision: number;
  rexServerVersion: string;
  rexConnected: boolean;
  herdrConnected?: boolean;
  herdrVersion?: string;
}

export interface StateCounts {
  all: number;
  pinned: number;
  needsYou: number;
  blocked: number;
  error: number;
  working: number;
  done: number;
  idle: number;
  unread: number;
}

export interface BlockMeta {
  pinned: boolean;
  muted: boolean;
  unread: boolean;
  unreadCount: number;
}

export interface PromptOption {
  optionId: string;
  label: string;
  shortLabel: string;
  description: string | null;
  isDefault: boolean;
  style: 'primary' | 'default' | 'warning' | 'danger';
  requiresConfirm: boolean;
  confirmLabel: string | null;
  inlineVisible: boolean;
}

export interface PromptCard {
  promptId: string;
  blockId: string;
  kind: PromptKind;
  title: string;
  question: string;
  commandPreview: string | null;
  fingerprint: string;
  paintedAt: string;
  armDelayMs: number;
  allowCustomText: boolean;
  options: PromptOption[];
}

export interface BlockSummary extends BlockMeta {
  blockId: string;
  sessionId: string;
  windowId: string;
  sessionLabel: string;
  windowLabel: string;
  title: string;
  agent: AgentKind;
  agentApp: string;
  state: BlockState;
  blockedKind: PromptKind | null;
  progress: number | null;
  lastWords: string;
  cwd: string;
  repo: string | null;
  branch: string | null;
  dirty: boolean;
  diffAdded: number;
  diffRemoved: number;
  ports: number[];
  hasTranscript: boolean;
  transcriptProfile: string | null;
  voiceAttached: boolean;
  lastExit: number | null;
  mode2004: boolean;
  cols: number;
  rows: number;
  ownerClientId: string | null;
  updatedAt: string;
  prompt: PromptCard | null;
  elevatedChildStatus: boolean;
  flavor: string;
  // Additive unified-backend fields. Clients decode `backend` as a plain string, never an enum.
  backend?: 'rex' | 'herdr';
  remoteHost?: string | null;
  herdrTerminalId?: string;
  herdrSpaceId?: string;
  herdrTabId?: string;
  supportsGuestTyping?: boolean;
  supportsResize?: boolean;
  /** The agent's live working line, while a client watches the block's transcript. */
  activity?: BlockActivity | null;
}

/** What the agent's spinner line says it is doing, read off its screen. */
export interface BlockActivity {
  /** The agent's own word for what it is doing, without the ellipsis: "Pontificating". */
  verb: string;
  /**
   * When this stretch of work started, epoch ms, worked out from the elapsed time the agent
   * shows. Null when it shows none.
   */
  sinceMs: number | null;
  /**
   * What else the agent shows beside the verb, minus the elapsed time and minus hints like
   * "esc to interrupt": "↓ 47.7k tokens · thought for 1s". Null when nothing is left.
   */
  detail: string | null;
}

export interface PaneRect {
  blockId: string;
  layer: 'tiled' | 'floating';
  x: number;
  y: number;
  w: number;
  h: number;
  focused: boolean;
  state: BlockState;
  agent: AgentKind;
  title: string;
}

export interface WindowGroup {
  windowId: string;
  sessionId: string;
  label: string;
  index: number;
  focusedBlockId: string | null;
  panes: PaneRect[];
}

export interface SessionGroup {
  sessionId: string;
  label: string;
  revision: number;
  activeWindowId: string | null;
  windows: WindowGroup[];
  backend?: 'rex' | 'herdr';
  remoteHost?: string | null;
}

export interface VoicePlaceState {
  place: VoicePlace;
  app: boolean;
  appBusy: boolean;
  daemon: boolean;
  call: 'live' | 'asleep' | 'closing' | 'closed';
  audio: 'mac' | 'phone' | 'none';
  other: string | null;
  transition: string | null;
  helper: boolean;
  active: string;
  error: string | null;
  mode: VoiceMode;
  attachedBlockId: string | null;
  attachedSessionId: string | null;
  room: string;
  livekitUrl: string | null;
}

export interface VoiceCaptionSegment {
  id: string;
  role: 'user' | 'assistant' | 'system';
  text: string;
  closed: boolean;
  at: string;
  blockId: string | null;
}

export interface StateSnapshot {
  protocolVersion: typeof PROTOCOL_VERSION;
  mode: 'live' | 'demo';
  revision: number;
  generatedAt: string;
  host: HostInfo;
  attentionCount: number;
  counts: StateCounts;
  sessions: SessionGroup[];
  blocks: BlockSummary[];
  voice: VoicePlaceState;
  activeFocus?: ActiveFocusState | null;
}

/** Latest desktop focus per backend; `seq` is monotonic per bridge process. */
export interface ActiveFocusState {
  seq: number;
  updatedAt: string;
  backend: 'rex' | 'herdr' | null;
  blockId: string | null;
  byBackend: { rex: string | null; herdr: string | null };
}

export interface TranscriptToolCall {
  toolId: string;
  name: string;
  summary: string;
  status: 'running' | 'ok' | 'error' | 'blocked';
  outputPreview: string | null;
}

export interface TranscriptTurn {
  turnId: string;
  blockId: string;
  role: 'user' | 'assistant' | 'system';
  text: string;
  timestamp: string;
  streaming: boolean;
  model: string | null;
  tools: TranscriptToolCall[];
  durationMs: number | null;
  /**
   * The model's thinking for this message, when the transcript kept its text. Redacted like
   * `text`.
   */
  thinking?: string | null;
  /**
   * How long the model thought, in ms, when the transcript says. May be set while `thinking` is
   * null: the text was not kept.
   */
  thinkingMs?: number | null;
}

export interface TranscriptPage {
  ok: true;
  blockId: string;
  source: 'claude' | 'codex' | 'agy' | 'demo' | 'none';
  profilePath: string | null;
  sessionFile: string | null;
  hasMore: boolean;
  nextCursor: string | null;
  totalTurns: number;
  turns: TranscriptTurn[];
}

export interface ProcessNode {
  pid: number;
  name: string;
  argv0: string;
  path: string | null;
  cwd: string | null;
}

export interface ProcessInfo {
  lastExit: number | null;
  lastExitError?: string | null;
  home: string | null;
  child: ProcessNode | null;
  foreground: ProcessNode | null;
  ancestors: ProcessNode[];
}

export interface OscStatusRecord {
  id: string | null;
  state: BlockState;
  kind: PromptKind | null;
  app: string;
  effectiveApp: string;
  progress: number | null;
  title?: string | null;
  message: string | null;
  updatedAt: string;
  ownerPid: number;
  ownerName: string;
  stale: boolean;
  elevated: boolean;
}

export interface ListeningPort {
  port: number;
  protocol: 'tcp';
  address: string;
  pid: number;
  processName: string;
  url: string;
}

export interface TerminalModes {
  bracketedPaste2004: boolean;
  altScreen: boolean;
  applicationCursor: boolean;
  focusEvents: boolean;
  mouseTracking: boolean;
  kittyKeyboard: boolean;
}

export interface TerminalSize {
  cols: number;
  rows: number;
  cellWidthPx: number;
  cellHeightPx: number;
}

export interface BlockDetail {
  ok: true;
  block: BlockSummary;
  process: ProcessInfo;
  oscHistory: OscStatusRecord[];
  ports: ListeningPort[];
  modes: TerminalModes;
  size: TerminalSize;
}

export interface ScreenResponse {
  ok: true;
  blockId: string;
  format: 'vt' | 'text';
  cols: number;
  rows: number;
  cursorX: number;
  cursorY: number;
  cursorVisible: boolean;
  mode2004: boolean;
  altScreen: boolean;
  ownerClientId: string | null;
  snapshotSeq: number;
  content: string;
}

export interface GitInfo {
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

export interface DiffFile {
  path: string;
  status: 'modified' | 'added' | 'deleted' | 'renamed';
  added: number;
  removed: number;
  binary: boolean;
  patch: string;
}

export interface DiffResponse {
  ok: true;
  blockId: string;
  git: GitInfo | null;
  truncated: boolean;
  files: DiffFile[];
}

export interface SendRequest {
  text: string;
  submit?: boolean;
  idempotencyKey: string;
  forceWhileTyping?: boolean;
  allowUnsafeNewlines?: boolean;
  flattenNewlines?: boolean;
}

export interface SendResponse {
  ok: true;
  blockId: string;
  idempotencyKey: string;
  status: 'sent' | 'deduped';
  bytesWritten: number;
  mode2004: boolean;
  draftCheckMs: number;
  sentAt: string;
}

export interface PromptAnswerRequest {
  promptId: string;
  optionId: string;
  fingerprint: string;
  confirmed?: boolean;
  customText?: string;
  idempotencyKey: string;
}

export interface PromptAnswerResponse {
  ok: true;
  blockId: string;
  promptId: string;
  optionId: string;
  status: 'accepted' | 'deduped';
  verified: boolean;
  waitMs: number;
}

export interface RexActionItem {
  name: string;
  category: 'session' | 'pane' | 'client';
  label: string;
  description: string;
  requiresBlock: boolean;
  destructive: boolean;
}

export interface ActionsResponse {
  ok: true;
  clientId: string | null;
  clientLabel: string | null;
  actions: RexActionItem[];
}

export interface RosterSearchHit {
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

export interface TranscriptSearchHit {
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

export interface SearchResponse {
  ok: true;
  query: string;
  scope: 'all' | 'roster' | 'transcripts';
  capped: boolean;
  elapsedMs: number;
  rosterHits: RosterSearchHit[];
  transcriptHits: TranscriptSearchHit[];
}

export interface VoiceTokenResponse {
  ok: true;
  url: string;
  token: string;
  room: string;
  identity: string;
  expiresInSec: number;
  demo: boolean;
}

export interface VoiceClaimResponse {
  ok: boolean;
  via: 'none' | 'app' | 'daemon' | 'demo';
  place: VoicePlace;
  transition?: string | null;
  reason?: string | null;
}

export interface VoiceAttachRequest {
  mode: VoiceMode;
  sessionId?: string;
  blockId?: string;
  take?: boolean;
  expect?: string;
}

export interface VoiceAttachResponse {
  ok: boolean;
  status: BosunAttachStatus;
  mode: VoiceMode;
  blockId: string | null;
  sessionId: string | null;
  current?: string | null;
  message?: string | null;
}

export interface VoiceStopAgentResponse {
  ok: boolean;
  blockId: string | null;
  action: 'guarded_esc';
  message?: string;
}

export interface DictateResponse {
  ok: true;
  text: string;
  durationMs: number;
  engine: 'parakeet' | 'demo';
}

export interface HealthResponse {
  ok: true;
  protocolVersion: typeof PROTOCOL_VERSION;
  version: string;
  mode: 'live' | 'demo';
  rexConnected: boolean;
  rexApiRevision: number;
  rexServerVersion: string;
  bosunAvailable: boolean;
  sttAvailable: boolean;
  hostName: string;
  uptimeMs: number;
  now: string;
  wireMismatchCount?: number;
  capabilities?: string[];
  herdrConnected?: boolean;
  herdrVersion?: string;
}

export type NamedKey =
  | 'enter'
  | 'escape'
  | 'tab'
  | 'shift+tab'
  | 'backspace'
  | 'up'
  | 'down'
  | 'left'
  | 'right'
  | 'home'
  | 'end'
  | 'pageup'
  | 'pagedown'
  | 'ctrl+c'
  | 'ctrl+d'
  | 'ctrl+z'
  | 'ctrl+l'
  | 'ctrl+a'
  | 'ctrl+e'
  | 'ctrl+u'
  | 'ctrl+w'
  | 'ctrl+r'
  | 'space'
  | 'y'
  | 'n';

// Server -> Client broadcast event union (excluding welcome/pong/snapshot built per socket).
export type BridgeBroadcastEvent =
  | {
      t: 'block_upsert';
      revision: number;
      block: BlockSummary;
      attentionCount: number;
      counts: StateCounts;
    }
  | {
      t: 'block_removed';
      revision: number;
      blockId: string;
      sessionId: string;
      windowId: string;
      attentionCount: number;
      counts: StateCounts;
    }
  | {
      t: 'sessions_changed';
      revision: number;
      sessions: SessionGroup[];
    }
  | {
      t: 'meta_updated';
      revision: number;
      blockId: string;
      meta: BlockMeta;
    }
  | {
      t: 'transcript_append';
      blockId: string;
      turns: TranscriptTurn[];
    }
  | {
      t: 'transcript_update';
      blockId: string;
      turn: TranscriptTurn;
    }
  | {
      t: 'voice_place';
      voice: VoicePlaceState;
    }
  | {
      t: 'voice_caption';
      segment: VoiceCaptionSegment;
    }
  | {
      t: 'voice_warning';
      code: 'input_busy' | 'agent_blocked' | 'turn_contaminated';
      blockId?: string;
      message: string;
      at: string;
    }
  // Existing server->client frame, broadcast when a reconnect diff is too large to patch.
  | {
      t: 'snapshot';
      state: StateSnapshot;
    }
  // Delivered only to sockets that sent `subscribe_focus`.
  | {
      t: 'focus_changed';
      activeFocus: ActiveFocusState;
    };

export interface TerminalReadyInfo {
  blockId: string;
  cols: number;
  rows: number;
  mode2004: boolean;
  altScreen: boolean;
  ownerClientId: string | null;
  snapshotSeq: number;
  reset: true;
  historyLines?: number;
  hasMoreHistory?: boolean;
}

export interface TerminalMetaInfo {
  blockId: string;
  cols?: number;
  rows?: number;
  mode2004?: boolean;
  altScreen?: boolean;
  ownerClientId?: string | null;
  exited?: { code: number; signal?: string };
}

export interface TerminalSubscriptionCallbacks {
  onReady(info: TerminalReadyInfo, initialReplay: Uint8Array): void;
  onData(chunk: Uint8Array): void;
  onMeta(meta: TerminalMetaInfo): void;
  onError(message: string): void;
  /**
   * Optional backpressure-aware byte path. Providers that honor it write live bytes here instead
   * of `onData` and withhold upstream credit while the socket is above its high-water mark.
   */
  sink?: TerminalSink;
  /** Stable per-socket id so a provider can attribute takes to a client. */
  clientKey?: string;
}

/** A word as prose writes it: one case or capitalised, with at most a full stop after it. */
const PLAIN_WORD_RE = /^(?:[A-Z]?[a-z]+|[A-Z]+)\.?$/;

const AUTH_SCHEME_PATTERNS: ReadonlyArray<RegExp> = [
  /\b(Bearer\s+)([A-Za-z0-9._~+/=-]{8,})/gi,
  /\b(Basic\s+)([A-Za-z0-9+/=]{8,})/gi,
];

/**
 * "Bearer" and "Basic" are also English: "basic thermodynamics" is not an Authorization header.
 * A credential has digits, symbols or mixed case; a plain word after the scheme is left alone.
 */
function redactAuthScheme(match: string, scheme: string, credential: string): string {
  return PLAIN_WORD_RE.test(credential) ? match : `${scheme}[REDACTED]`;
}

const SECRET_PATTERNS: ReadonlyArray<{ pattern: RegExp; replacement: string }> = [
  { pattern: /\bsk-(?:proj-|ant-|live-|test-)?[A-Za-z0-9_-]{12,}\b/g, replacement: '[REDACTED]' },
  { pattern: /\bgh[pousr]_[A-Za-z0-9]{16,}\b/g, replacement: '[REDACTED]' },
  { pattern: /\bgithub_pat_[A-Za-z0-9_]{20,}\b/g, replacement: '[REDACTED]' },
  { pattern: /\bxox[baprs]-[A-Za-z0-9-]{10,}\b/g, replacement: '[REDACTED]' },
  { pattern: /\bAKIA[0-9A-Z]{16}\b/g, replacement: '[REDACTED]' },
  {
    pattern: /\beyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\b/g,
    replacement: '[REDACTED]',
  },
  {
    pattern:
      /((?:reconnect_token|api[_-]?key|secret|password|token)\s*[:=]\s*["']?)[^\s"',;]{8,}/gi,
    replacement: '$1[REDACTED]',
  },
];

export function redactSecrets(input: string): string {
  let out = input;

  for (const pattern of AUTH_SCHEME_PATTERNS) {
    out = out.replace(pattern, redactAuthScheme);
  }

  for (const { pattern, replacement } of SECRET_PATTERNS) {
    out = out.replace(pattern, replacement);
  }

  return out;
}

export function truncateLastWords(input: string, maxChars = MAX_LAST_WORDS_CHARS): string {
  const cleaned = redactSecrets(input).replace(/\s+/g, ' ').trim();

  if (cleaned.length <= maxChars) {
    return cleaned;
  }

  return `${cleaned.slice(0, maxChars - 1)}…`;
}

export function stripAnsi(input: string): string {
  return input
    .replace(/\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)/g, '')
    .replace(/\x1b_[^\x1b]*\x1b\\/g, '')
    .replace(/\x1b\[[0-?]*[ -/]*[@-~]/g, '')
    .replace(/\x1b[@-Z\\-_]/g, '');
}

export function encodeTerminalBinaryFrame(streamId: number, payload: Uint8Array): Uint8Array {
  const frame = new Uint8Array(2 + payload.byteLength);

  frame[0] = BINARY_FRAME_TERMINAL;
  frame[1] = streamId & 0xff;
  frame.set(payload, 2);

  return frame;
}

// Generate an opaque UUIDv7-shaped ID (time-ordered prefix + crypto random tail).
// Never truncate these IDs — all lookups require the full string.
export function generateRexId(prefix: 'session' | 'window' | 'block' | 'prompt' | 'turn'): string {
  const nowMs = BigInt(Date.now());
  const bytes = new Uint8Array(16);

  crypto.getRandomValues(bytes);

  bytes[0] = Number((nowMs >> 40n) & 0xffn);
  bytes[1] = Number((nowMs >> 32n) & 0xffn);
  bytes[2] = Number((nowMs >> 24n) & 0xffn);
  bytes[3] = Number((nowMs >> 16n) & 0xffn);
  bytes[4] = Number((nowMs >> 8n) & 0xffn);
  bytes[5] = Number(nowMs & 0xffn);
  bytes[6] = ((bytes[6] ?? 0) & 0x0f) | 0x70;
  bytes[8] = ((bytes[8] ?? 0) & 0x3f) | 0x80;

  const hex = Array.from(bytes, (b) => b.toString(16).padStart(2, '0')).join('');
  const uuid = `${hex.slice(0, 8)}-${hex.slice(8, 12)}-${hex.slice(12, 16)}-${hex.slice(16, 20)}-${hex.slice(20, 32)}`;

  return `${prefix}:${uuid}`;
}
