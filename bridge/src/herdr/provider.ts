// HerdrProvider: roster, title coalescer, per-subscriber attach channels with manual credit,
// the take/observe ledger, idle-gated enrichment, guarded input, and Herdr lifecycle verbs.

import { basename } from 'node:path';
import {
  RejectedIdTracker,
  encodeHerdrBlockId,
  encodeHerdrSessionId,
  encodeHerdrWindowId,
  splitHerdrAddr,
  type RevisionClock,
  type TerminalSink,
} from '../backend.ts';
import { parseAgentActivity, settleActivity } from '../activity.ts';
import { FitLedger } from '../engine.ts';
import type { GitCache } from '../git.ts';
import {
  assertAllowedNamedKey,
  assertSendPayloadSize,
  detectPromptFromScreen,
  inspectDraftColorAware,
  prepareSendPayload,
  promptAnswerParts,
  verifyAndAnswerPrompt,
  type DetectedPrompt,
} from '../guard.ts';
import { validateLaunchCwd, type LaunchSizeInput } from '../presets.ts';
import type { ProcPool } from '../proc.ts';
import type { RexTerminalInputPart } from '../rex-client.ts';
import type { StagedUpload, UploadedFile } from '../routes-files.ts';
import type { CreateResult } from '../routes-lifecycle.ts';
import type { BridgeStore } from '../store.ts';
import { primeProcessProbes } from '../transcripts-agy.ts';
import { resolveTranscriptForBlock, type ResolvedTranscript } from '../transcripts.ts';
import type { BlockContext } from '../types-lens.ts';
import type {
  AgentKind,
  BlockDetail,
  BlockMeta,
  BlockSummary,
  NamedKey,
  PaneRect,
  ProcessInfo,
  ProcessNode,
  PromptAnswerRequest,
  PromptAnswerResponse,
  ScreenResponse,
  SendRequest,
  SendResponse,
  SessionGroup,
  TerminalReadyInfo,
  TerminalSubscriptionCallbacks,
  WindowGroup,
} from '../types.ts';
import { BridgeError, redactSecrets } from '../types.ts';
import { decodeSize, FrameKind, HcProtocolError, type HcFrame } from './hc-frames.ts';
import {
  HcConnection,
  HcRpcError,
  type HcAttachResult,
  type HcConnectionOptions,
  type HcSpawner,
  type HcSubscribeResult,
} from './hc-conn.ts';
import type { HerdrAppClient, HerdrLayout } from './layout.ts';
import {
  classifyAgentKind,
  friendlyTerminalName,
  initialUpdatedAt,
  mapBlockedKind,
  mapHerdrState,
  normalizeHerdrTitle,
  normalizeRawTerminal,
  toWire,
  type HerdrRawTerminal,
  type HerdrRecord,
} from './map.ts';

export const HERDR_SELF_OWNER = 'client:rex-bridge';
export const HERDR_DESKTOP_OWNER = 'herdr';
export const MAX_HERDR_CHANNELS = 32;
export const CREDIT_HIGH_WATER_BYTES = 256 * 1024;
export const MAX_HISTORY_LINES = 2_000;
export const DEFAULT_HISTORY_LINES = 200;
const MAX_RAW_INPUT_BYTES = 4_096;

/** A remote terminal receives the file over its machine link, which can be slow. */
const HC_PUT_TIMEOUT_MS = 120_000;
const SENT_SIZE_MEMORY = 4;
const DEFAULT_PROMPT_POLL_MS = 1_000;
const DEFAULT_ACTIVITY_POLL_MS = 2_000;
const DEFAULT_TRANSCRIPT_RETRY_MS = 2_000;
const EMPTY = new Uint8Array(0);

// `hc keys` names for all 25 allowlisted NamedKeys.
export const HERDR_KEY_MAP: Readonly<Record<NamedKey, string>> = {
  enter: 'enter',
  escape: 'esc',
  tab: 'tab',
  'shift+tab': 'shift+tab',
  backspace: 'backspace',
  up: 'up',
  down: 'down',
  left: 'left',
  right: 'right',
  home: 'home',
  end: 'end',
  pageup: 'pageup',
  pagedown: 'pagedown',
  'ctrl+c': 'ctrl+c',
  'ctrl+d': 'ctrl+d',
  'ctrl+z': 'ctrl+z',
  'ctrl+l': 'ctrl+l',
  'ctrl+a': 'ctrl+a',
  'ctrl+e': 'ctrl+e',
  'ctrl+u': 'ctrl+u',
  'ctrl+w': 'ctrl+w',
  'ctrl+r': 'ctrl+r',
  space: 'space',
  y: 'y',
  n: 'n',
};

const PRESET_ARGV: Readonly<Record<AgentKind, string[] | undefined>> = {
  claude: ['claude'],
  codex: ['codex'],
  agy: ['agy'],
  shell: undefined,
};

const RAW_ESCAPES: ReadonlyArray<[string, string]> = [
  ['\x1b[A', 'up'],
  ['\x1b[B', 'down'],
  ['\x1b[C', 'right'],
  ['\x1b[D', 'left'],
  ['\x1bOA', 'up'],
  ['\x1bOB', 'down'],
  ['\x1bOC', 'right'],
  ['\x1bOD', 'left'],
  ['\x1b[H', 'home'],
  ['\x1b[F', 'end'],
  ['\x1b[5~', 'pageup'],
  ['\x1b[6~', 'pagedown'],
  ['\x1b[3~', 'delete'],
  ['\x1b[Z', 'shift+tab'],
];

// Live `hc keys` (hc 0.1.23) rejects shifted ASCII punctuation (`!"#$%&()*+:<>?@^_{|}~`) with
// `unknown key` and drops the shift modifier on uppercase `A-Z` in legacy keyboard mode.
/** Parses `hc put --json`: `{"bytes":6,"path":"/abs/path"}`. */
export function parseHcPut(stdout: string): { bytes: number; path: string } | null {
  let raw: unknown;

  try {
    raw = JSON.parse(stdout);
  } catch {
    return null;
  }

  const rec = raw as { bytes?: unknown; path?: unknown } | null;

  if (!rec || typeof rec.path !== 'string' || !rec.path.startsWith('/')) {
    return null;
  }

  return { bytes: typeof rec.bytes === 'number' ? rec.bytes : 0, path: rec.path };
}

const SAFE_HC_PRINTABLE_RE = /^[',\-./0-9;=[\\\]`a-z]$/;

// Terminal-emulator reports and mouse packets that must not leak into an observed PTY or split
// into invalid `hc keys` tokens when a viewer merely clicks, hovers, scrolls, or focuses.
const OBSERVE_NOISE_RE =
  /\x1b\[<[0-9;]*[Mm]|\x1b\[[0-9]+;[0-9]+;[0-9]+M|\x1b\[M[\s\S]{3}|\x1b\[[IO]|\x1b\[[?>=][0-9;]*c|\x1b\[c|\x1b\[\??[0-9]+;[0-9]+R|\x1b\[\??[0-9;]*\$y|\x1b\[[48](?:;[0-9]+)*t|\x1b\[\?[0-9]+u|\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)|\x1bP[^\x1b]*\x1b\\/g;

/** Removes unsolicited terminal reports and mouse tracking frames while watching passively. */
export function stripObserveNoise(text: string): string {
  return text.replace(OBSERVE_NOISE_RE, '');
}

/** Like `textToHcKeys`, but returns `null` if any code point would be rejected or altered by `hc keys`. */
export function textToSafeHcKeys(text: string): string[] | null {
  const keys: string[] = [];

  for (const ch of text) {
    const code = ch.codePointAt(0)!;

    if (ch === ' ') {
      keys.push('space');
    } else if (ch === '\r' || ch === '\n') {
      keys.push('enter');
    } else if (ch === '\t') {
      keys.push('tab');
    } else if (code === 0x7f || code === 0x08) {
      keys.push('backspace');
    } else if (code >= 0x01 && code <= 0x1a) {
      keys.push(`ctrl+${String.fromCharCode(code + 0x60)}`);
    } else if (SAFE_HC_PRINTABLE_RE.test(ch)) {
      keys.push(ch);
    } else {
      return null;
    }
  }

  return keys;
}

/** Maps text to `hc keys` tokens, one per character (control bytes become named keys). */
export function textToHcKeys(text: string): string[] {
  const keys: string[] = [];

  for (const ch of text) {
    const code = ch.codePointAt(0)!;

    if (ch === ' ') {
      keys.push('space');
    } else if (ch === '\r' || ch === '\n') {
      keys.push('enter');
    } else if (ch === '\t') {
      keys.push('tab');
    } else if (code === 0x7f || code === 0x08) {
      keys.push('backspace');
    } else if (code === 0x1b) {
      keys.push('esc');
    } else if (code >= 0x01 && code <= 0x1a) {
      keys.push(`ctrl+${String.fromCharCode(code + 0x60)}`);
    } else if (code >= 0x20) {
      keys.push(ch);
    }
  }

  return keys;
}

/** Guest keystrokes (raw VT input) to `hc keys` tokens; recognizes common escape sequences. */
export function rawInputToHcKeys(data: string): string[] {
  const keys: string[] = [];
  let i = 0;

  while (i < data.length) {
    if (data[i] === '\x1b') {
      const match = RAW_ESCAPES.find(([seq]) => data.startsWith(seq, i));

      if (match) {
        keys.push(match[1]);
        i += match[0].length;
        continue;
      }
    }

    const cp = data.codePointAt(i)!;
    const ch = String.fromCodePoint(cp);

    keys.push(...textToHcKeys(ch));
    i += ch.length;
  }

  return keys;
}

export function partsToHcKeys(parts: readonly RexTerminalInputPart[]): string[] {
  const keys: string[] = [];

  for (const part of parts) {
    const p = part as { key?: string; text?: string; paste?: string };

    if (typeof p.key === 'string') {
      keys.push(HERDR_KEY_MAP[p.key as NamedKey] ?? p.key);
    } else if (typeof p.text === 'string') {
      keys.push(...textToHcKeys(p.text));
    } else if (typeof p.paste === 'string') {
      keys.push(...textToHcKeys(p.paste));
    }
  }

  return keys;
}

/** Streams DEC 2004 / 1049 state out of live bytes, tolerating sequences split across chunks. */
export class ModeTracker {
  mode2004: boolean | null = null;
  altScreen: boolean | null = null;
  private tail = '';

  push(bytes: Uint8Array): boolean {
    if (this.tail === '' && bytes.indexOf(0x1b) < 0) {
      return false;
    }

    const text =
      this.tail + Buffer.from(bytes.buffer, bytes.byteOffset, bytes.byteLength).toString('latin1');
    const before2004 = this.mode2004;
    const beforeAlt = this.altScreen;
    const on2004 = text.lastIndexOf('\x1b[?2004h');
    const off2004 = text.lastIndexOf('\x1b[?2004l');
    const onAlt = text.lastIndexOf('\x1b[?1049h');
    const offAlt = text.lastIndexOf('\x1b[?1049l');

    if (on2004 >= 0 || off2004 >= 0) {
      this.mode2004 = on2004 > off2004;
    }

    if (onAlt >= 0 || offAlt >= 0) {
      this.altScreen = onAlt > offAlt;
    }

    const lastEsc = text.lastIndexOf('\x1b');

    this.tail = lastEsc >= 0 && text.length - lastEsc < 8 ? text.slice(lastEsc) : '';

    return before2004 !== this.mode2004 || beforeAlt !== this.altScreen;
  }
}

function clampDim(value: number | undefined, fallback: number, max: number): number {
  if (typeof value !== 'number' || !Number.isFinite(value) || value <= 0) {
    return fallback;
  }

  return Math.max(1, Math.min(max, Math.round(value)));
}

export function clampHistory(value: number | undefined): number {
  if (typeof value !== 'number' || !Number.isFinite(value)) {
    return DEFAULT_HISTORY_LINES;
  }

  return Math.max(0, Math.min(MAX_HISTORY_LINES, Math.floor(value)));
}

/** Alternate-screen apps keep no main-screen history (`Terminal.screen` is `exact` | `inexact`). */
export function isAltScreenAttach(res: HcAttachResult): boolean {
  const term = res.terminal ?? {};

  return (
    term.screen === 'alternate' ||
    res.screen === 'alternate' ||
    term.alt_screen === true ||
    res.alt_screen === true
  );
}

function concatBytes(parts: Uint8Array[], total: number): Uint8Array {
  if (parts.length === 1) {
    return parts[0]!;
  }

  const out = new Uint8Array(total);
  let off = 0;

  for (const part of parts) {
    out.set(part, off);
    off += part.byteLength;
  }

  return out;
}

export interface HerdrProviderEvents {
  blockUpsert(block: BlockSummary, revision: number): void;
  blockRemoved(
    info: { blockId: string; sessionId: string; windowId: string },
    revision: number
  ): void;
  metaUpdated(blockId: string, meta: BlockMeta, revision: number): void;
  sessionsChanged(revision: number): void;
  snapshotNeeded(): void;
  connectionChanged(connected: boolean): void;
  focusChanged(blockId: string | null): void;
}

export type TranscriptResolver = (
  rec: HerdrRecord,
  agent: AgentKind,
  processInfo: ProcessInfo
) => Promise<ResolvedTranscript | null>;

export interface HerdrProviderOptions {
  clock: RevisionClock;
  store: BridgeStore;
  git: GitCache;
  pool: ProcPool;
  homeDir: string;
  hcBin: string;
  hcSession?: string | null;
  hcSpawner?: HcSpawner;
  connOptions?: Partial<HcConnectionOptions>;
  herdrApp?: HerdrAppClient | null;
  coalesceMs?: number;
  layoutDebounceMs?: number;
  layoutPollMs?: number;
  focusPollMs?: number;
  /** How often a blocked pane's menu is re-read while a client is connected; 0 turns it off. */
  promptPollMs?: number;
  /** How often a watched, working pane's spinner line is re-read; 0 turns it off. */
  activityPollMs?: number;
  /** How long after a turn or state change to look once more for a transcript not yet found. */
  transcriptRetryMs?: number;
  sendTimeoutMs?: number;
  captureIdleMs?: number;
  captureCapMs?: number;
  captureCacheMs?: number;
  transcriptResolver?: TranscriptResolver;
  log?: (message: string) => void;
}

interface StreamSub {
  id: number;
  clientKey: string;
  blockId: string;
  callbacks: TerminalSubscriptionCallbacks;
  sink: TerminalSink | null;
  mode: 'observe' | 'take';
  channel: number | null;
  history: number;
  cols: number;
  rows: number;
  chain: Promise<void>;
  closed: boolean;
  headless: boolean;
  releasing: boolean;
  hasResizeNotifications: boolean;
  pendingCredit: number;
  drainOff: (() => void) | null;
  tracker: ModeTracker;
}

export interface HerdrProviderStats {
  connectionState: string;
  connected: boolean;
  totalBlocks: number;
  liveBlocks: number;
  activeChannels: number;
  subscribers: number;
  clientCount: number;
  revCount: number;
  upsertEmits: number;
  titleEmits: number;
  spinnerTicksDropped: number;
  rejectedIds: number;
  readCalls: number;
  resizeFramesSent: number;
  creditWithheldBytes: number;
  layoutRefreshes: number;
  focusPolls: number;
  enrichRuns: number;
  procPool: ReturnType<ProcPool['stats']>;
}

export class HerdrProvider {
  readonly conn: HcConnection;
  private readonly opts: HerdrProviderOptions;
  private readonly clock: RevisionClock;
  private readonly store: BridgeStore;
  private readonly git: GitCache;
  private readonly herdrApp: HerdrAppClient | null;
  private readonly coalesceMs: number;
  private readonly rejects: RejectedIdTracker;
  private events: HerdrProviderEvents | null = null;

  private records = new Map<string, HerdrRecord>();
  private byAddr = new Map<string, string>();
  private lastWire = new Map<string, { json: string; block: BlockSummary }>();
  private dirty = new Set<string>();
  private coalesceTimer: ReturnType<typeof setTimeout> | null = null;
  private lastFlushAt = 0;
  private prompts = new Map<string, DetectedPrompt>();
  private transcripts = new Map<string, ResolvedTranscript | null>();
  private transcriptInFlight = new Map<string, Promise<ResolvedTranscript | null>>();
  /** One pending second look per block; see `lookForLateTranscript`. */
  private transcriptRetries = new Map<string, ReturnType<typeof setTimeout>>();
  private pendingPromptReads = new Set<string>();
  private promptReadsInFlight = new Set<string>();
  /** Blocks whose transcript a client watches; only these have their working line read. */
  private activityWatched = new Set<string>();
  private activityReadsInFlight = new Set<string>();
  private layout: HerdrLayout | null = null;

  /**
   * Finished terminals the Herdr window does not show. Core keeps them until `hc rm`, so they
   * stay out of the roster (a closed tab must not return as an empty pane) but are held here
   * so a later layout can restore one that is still on screen.
   */
  private parked = new Map<string, HerdrRawTerminal>();
  private lastSessionsKey = '';
  private lastSeq: number | null = null;
  private everLive = false;
  private stopping = false;

  private clientCount = 0;
  private layoutTimer: ReturnType<typeof setTimeout> | null = null;
  private layoutPoll: ReturnType<typeof setInterval> | null = null;
  private focusTimer: ReturnType<typeof setInterval> | null = null;
  private promptPoll: ReturnType<typeof setInterval> | null = null;
  private activityPoll: ReturnType<typeof setInterval> | null = null;
  private focusPolling = false;
  private lastFocusBlockId: string | null = null;

  private subs = new Map<number, StreamSub>();
  private channels = new Map<number, StreamSub>();
  private inFlightAttaches = 0;
  private inFlightIdempotency = new Set<string>();
  private nextSubId = 1;
  private ledger = new FitLedger();
  private sentSizes = new Map<string, Array<{ cols: number; rows: number }>>();
  private preTakeSize = new Map<string, { cols: number; rows: number }>();
  private inputChains = new Map<string, Promise<unknown>>();
  private paintCache = new Map<string, { at: number; vt: string }>();
  private paintInFlight = new Map<string, Promise<string | null>>();
  private createdWaiters: Array<(rec: HerdrRecord) => void> = [];

  private counters = {
    revCount: 0,
    upsertEmits: 0,
    titleEmits: 0,
    spinnerTicksDropped: 0,
    creditWithheldBytes: 0,
    layoutRefreshes: 0,
    focusPolls: 0,
    enrichRuns: 0,
  };

  constructor(opts: HerdrProviderOptions) {
    this.opts = opts;
    this.clock = opts.clock;
    this.store = opts.store;
    this.git = opts.git;
    this.herdrApp = opts.herdrApp ?? null;
    this.coalesceMs = opts.coalesceMs ?? 250;
    this.rejects = new RejectedIdTracker(opts.log);
    this.conn = new HcConnection({
      hcBin: opts.hcBin,
      session: opts.hcSession ?? null,
      spawner: opts.hcSpawner,
      ...opts.connOptions,
      onLive: (snapshot) => this.onLive(snapshot),
      onDown: () => this.onDown(),
      onMessage: (msg) => this.onCoreMessage(msg),
    });
  }

  // ---- Lifecycle ----

  setEvents(events: HerdrProviderEvents): void {
    this.events = events;
  }

  get connected(): boolean {
    return this.conn.isLive;
  }

  async start(): Promise<void> {
    this.stopping = false;
    this.conn.start();
  }

  /** Releases every take (Focus false, Close) before the child goes away; no re-attach. */
  async stop(): Promise<void> {
    this.stopping = true;

    for (const sub of this.subs.values()) {
      sub.closed = true;

      if (sub.mode === 'take' && sub.channel !== null) {
        this.safe(() => this.conn.sendFocus(sub.channel!, false));
      }

      if (sub.channel !== null) {
        this.conn.releaseChannel(sub.channel);
      }

      sub.drainOff?.();
    }

    this.subs.clear();
    this.channels.clear();
    this.stopTimers();

    if (this.coalesceTimer) {
      clearTimeout(this.coalesceTimer);
      this.coalesceTimer = null;
    }

    await this.conn.stop();
  }

  stats(): HerdrProviderStats {
    const connStats = this.conn.stats();
    let liveBlocks = 0;

    for (const rec of this.records.values()) {
      if (rec.raw.state === 'live') {
        liveBlocks += 1;
      }
    }

    return {
      connectionState: connStats.state,
      connected: this.conn.isLive,
      totalBlocks: this.records.size,
      liveBlocks,
      activeChannels: this.channels.size,
      subscribers: this.subs.size,
      clientCount: this.clientCount,
      revCount: this.counters.revCount,
      upsertEmits: this.counters.upsertEmits,
      titleEmits: this.counters.titleEmits,
      spinnerTicksDropped: this.counters.spinnerTicksDropped,
      rejectedIds: this.rejects.count,
      readCalls: connStats.readCalls,
      resizeFramesSent: connStats.resizeFramesSent,
      creditWithheldBytes: this.counters.creditWithheldBytes,
      layoutRefreshes: this.counters.layoutRefreshes,
      focusPolls: this.counters.focusPolls,
      enrichRuns: this.counters.enrichRuns,
      procPool: this.opts.pool.stats(),
    };
  }

  /** Everything that spawns, polls or arms a timer requires at least one client (H10). */
  setClientCount(count: number): void {
    const prev = this.clientCount;

    this.clientCount = Math.max(0, count);

    if (prev === 0 && this.clientCount > 0) {
      this.startTimers();
      void this.sweep();
    } else if (prev > 0 && this.clientCount === 0) {
      this.stopTimers();
    }
  }

  /** Herdr desktop focus: `herdr-app status` once now, then 1 Hz, only while asked. */
  setFocusPolling(on: boolean): void {
    if (on === this.focusPolling) {
      return;
    }

    this.focusPolling = on;

    if (this.focusTimer) {
      clearInterval(this.focusTimer);
      this.focusTimer = null;
    }

    if (!on || !this.herdrApp) {
      return;
    }

    void this.pollFocus();
    this.focusTimer = setInterval(() => void this.pollFocus(), this.opts.focusPollMs ?? 1_000);
    this.focusTimer.unref?.();
  }

  private startTimers(): void {
    if (this.herdrApp && !this.layoutPoll) {
      this.layoutPoll = setInterval(
        () => void this.refreshLayout(),
        this.opts.layoutPollMs ?? 30_000
      );
      this.layoutPoll.unref?.();
    }

    const promptPollMs = this.opts.promptPollMs ?? DEFAULT_PROMPT_POLL_MS;

    if (promptPollMs > 0 && !this.promptPoll) {
      this.promptPoll = setInterval(() => this.rereadBlockedPrompts(), promptPollMs);
      this.promptPoll.unref?.();
    }

    this.armActivityPoll();
  }

  private stopTimers(): void {
    if (this.layoutPoll) {
      clearInterval(this.layoutPoll);
      this.layoutPoll = null;
    }

    if (this.layoutTimer) {
      clearTimeout(this.layoutTimer);
      this.layoutTimer = null;
    }

    if (this.promptPoll) {
      clearInterval(this.promptPoll);
      this.promptPoll = null;
    }

    this.disarmActivityPoll();

    for (const timer of this.transcriptRetries.values()) {
      clearTimeout(timer);
    }

    this.transcriptRetries.clear();
  }

  /** The bounded sweep run on the 0 -> 1 client edge. */
  private async sweep(): Promise<void> {
    this.flushDirty();

    for (const id of this.pendingPromptReads) {
      const rec = this.records.get(id);

      if (rec) {
        void this.readPrompt(rec);
      }
    }

    this.pendingPromptReads.clear();
    await this.refreshLayout();
    await this.enrichAll();
  }

  // ---- Roster reads ----

  has(blockId: string): boolean {
    return this.records.has(blockId);
  }

  ownsSession(sessionId: string): boolean {
    for (const rec of this.records.values()) {
      if (rec.sessionId === sessionId) {
        return true;
      }
    }

    return false;
  }

  getRecord(blockId: string): HerdrRecord | undefined {
    return this.records.get(blockId);
  }

  private require(blockId: string): HerdrRecord {
    const rec = this.records.get(blockId);

    if (!rec) {
      throw new BridgeError('not_found', `Unknown blockId: ${blockId}`);
    }

    return rec;
  }

  private requireLive(): void {
    if (!this.conn.isLive) {
      throw new BridgeError('rex_unavailable', 'Herdr core is not connected.', {
        details: { backend: 'herdr' },
      });
    }
  }

  /** Last-known wire records from memory; pending coalesced titles are flushed first. */
  getBlocks(): BlockSummary[] {
    if (this.dirty.size > 0 && this.clientCount === 0) {
      this.flushDirty();
    }

    return Array.from(this.lastWire.values(), (w) => w.block);
  }

  getSessionGroups(): SessionGroup[] {
    const sessions = new Map<
      string,
      {
        label: string;
        machine: string | null;
        order: number;
        windows: Map<string, { label: string; index: number; recs: HerdrRecord[] }>;
      }
    >();
    const spaceOrder = this.layout?.spaceOrder ?? [];

    for (const rec of this.sortedRecords()) {
      let session = sessions.get(rec.sessionId);

      if (!session) {
        const idx = rec.spaceId ? spaceOrder.indexOf(rec.spaceId) : -1;

        session = {
          label: rec.sessionLabel,
          machine: rec.machine,
          order: idx >= 0 ? idx : spaceOrder.length + sessions.size,
          windows: new Map(),
        };
        sessions.set(rec.sessionId, session);
      }

      let win = session.windows.get(rec.windowId);

      if (!win) {
        const pane = this.layout?.byTerminal.get(rec.addr);

        win = { label: rec.windowLabel, index: pane?.tabIndex ?? session.windows.size, recs: [] };
        session.windows.set(rec.windowId, win);
      }

      win.recs.push(rec);
    }

    const out: SessionGroup[] = [];

    for (const [sessionId, session] of [...sessions].sort((a, b) => a[1].order - b[1].order)) {
      const windows: WindowGroup[] = [];

      for (const [windowId, win] of session.windows) {
        const n = win.recs.length;
        const panes: PaneRect[] = win.recs.map((rec, i) => {
          const wire = this.lastWire.get(rec.blockId)?.block ?? toWire(rec);

          return {
            blockId: rec.blockId,
            layer: 'tiled',
            x: i / n,
            y: 0,
            w: 1 / n,
            h: 1,
            focused: rec.blockId === this.lastFocusBlockId,
            state: wire.state,
            agent: wire.agent,
            title: wire.title,
          };
        });

        windows.push({
          windowId,
          sessionId,
          label: win.label,
          index: win.index,
          focusedBlockId: panes.find((p) => p.focused)?.blockId ?? null,
          panes,
        });
      }

      windows.sort((a, b) => a.index - b.index);
      out.push({
        sessionId,
        label: session.label,
        revision: this.clock.current(),
        activeWindowId: windows[0]?.windowId ?? null,
        windows,
        backend: 'herdr',
        remoteHost: session.machine,
      });
    }

    return out;
  }

  private sortedRecords(): HerdrRecord[] {
    return Array.from(this.records.values()).sort((a, b) => {
      const pa = this.layout?.byTerminal.get(a.addr);
      const pb = this.layout?.byTerminal.get(b.addr);
      const ka = [pa?.tabIndex ?? 1e6, pa?.paneIndex ?? 0];
      const kb = [pb?.tabIndex ?? 1e6, pb?.paneIndex ?? 0];

      return ka[0]! - kb[0]! || ka[1]! - kb[1]! || (a.addr < b.addr ? -1 : a.addr > b.addr ? 1 : 0);
    });
  }

  private sessionsKey(): string {
    const parts: string[] = [];

    for (const rec of this.sortedRecords()) {
      parts.push(
        `${rec.sessionId}|${rec.sessionLabel}|${rec.windowId}|${rec.windowLabel}|${rec.blockId}`
      );
    }

    return parts.join('\n');
  }

  private maybeEmitSessions(quiet = false): void {
    const key = this.sessionsKey();

    if (key === this.lastSessionsKey) {
      return;
    }

    this.lastSessionsKey = key;

    if (!quiet) {
      this.events?.sessionsChanged(this.clock.next());
    }
  }

  processInfoFor(rec: HerdrRecord): ProcessInfo {
    if (!rec.localIo) {
      return {
        lastExit: rec.raw.exitCode,
        home: null,
        child: null,
        foreground: null,
        ancestors: [],
      };
    }

    const fg = rec.raw.foreground;
    const node = (
      pid: number | null | undefined,
      name: string,
      argv: string[],
      cwd: string | null
    ) =>
      pid && pid > 0
        ? ({ pid, name, argv0: argv[0] ?? name, path: null, cwd, argv } as ProcessNode)
        : null;

    return {
      lastExit: rec.raw.exitCode,
      home: null,
      child: node(rec.raw.pid, rec.raw.argv[0] ?? '', rec.raw.argv, rec.raw.cwd || null),
      foreground: fg ? node(fg.pid, fg.name ?? '', fg.argv ?? [], fg.cwd ?? null) : null,
      ancestors: [],
    };
  }

  async getBlockDetail(blockId: string): Promise<BlockDetail> {
    const rec = this.require(blockId);
    const block = this.lastWire.get(blockId)?.block ?? toWire(rec);

    return {
      ok: true,
      block,
      process: this.processInfoFor(rec),
      oscHistory: [],
      ports: [],
      modes: {
        bracketedPaste2004: rec.mode2004,
        altScreen: rec.altScreen,
        applicationCursor: false,
        focusEvents: false,
        mouseTracking: false,
        kittyKeyboard: false,
      },
      size: { cols: rec.raw.cols, rows: rec.raw.rows, cellWidthPx: 0, cellHeightPx: 0 },
    };
  }

  /**
   * The single `localIo` gate (H11): remote panes never resolve pids, cwd, git or transcripts on
   * this Mac, so a coincidental local pid cannot attach another session's transcript.
   */
  async getBlockContext(blockId: string): Promise<BlockContext | null> {
    const rec = this.records.get(blockId);

    if (!rec) {
      return null;
    }

    const wire = this.lastWire.get(blockId)?.block ?? toWire(rec);

    if (!rec.localIo) {
      return {
        blockId,
        agent: wire.agent,
        cwd: '',
        title: wire.title,
        process: null,
        transcript: null,
      };
    }

    let transcript = this.transcripts.get(blockId);

    if (transcript === undefined) {
      transcript = await this.resolveTranscript(rec);
    }

    return {
      blockId,
      agent: wire.agent,
      cwd: wire.cwd,
      title: wire.title,
      process: this.processInfoFor(rec),
      transcript,
    };
  }

  getCachedTranscript(blockId: string): ResolvedTranscript | null {
    return this.transcripts.get(blockId) ?? null;
  }

  private async resolveTranscript(rec: HerdrRecord): Promise<ResolvedTranscript | null> {
    const running = this.transcriptInFlight.get(rec.blockId);

    if (running) {
      return running;
    }

    const run = this.doResolveTranscript(rec).finally(() => {
      if (this.transcriptInFlight.get(rec.blockId) === run) {
        this.transcriptInFlight.delete(rec.blockId);
      }
    });

    this.transcriptInFlight.set(rec.blockId, run);

    return run;
  }

  private async doResolveTranscript(rec: HerdrRecord): Promise<ResolvedTranscript | null> {
    if (!rec.localIo || rec.raw.state !== 'live') {
      return null;
    }

    const { agent } = classifyAgentKind(rec.raw, rec.layoutApp);

    if (agent === 'shell') {
      this.transcripts.set(rec.blockId, null);

      return null;
    }

    const pi = this.processInfoFor(rec);
    const resolver: TranscriptResolver =
      this.opts.transcriptResolver ??
      (async (r, a, p) => {
        await primeProcessProbes(p);

        return resolveTranscriptForBlock(
          this.opts.homeDir,
          a,
          p,
          r.raw.foreground?.cwd || r.raw.cwd
        );
      });

    let transcript: ResolvedTranscript | null = null;

    try {
      transcript = await resolver(rec, agent, pi);
    } catch {
      transcript = null;
    }

    if (this.records.get(rec.blockId) !== rec) {
      return transcript;
    }

    this.transcripts.set(rec.blockId, transcript);

    const hasTranscript = transcript !== null;
    const profile = transcript?.profilePath ?? null;

    if (rec.hasTranscript !== hasTranscript || rec.transcriptProfile !== profile) {
      rec.hasTranscript = hasTranscript;
      rec.transcriptProfile = profile;
      this.markDirty(rec);
    }

    return transcript;
  }

  /**
   * A new agent has no transcript until its first prompt, and the lookup made when its pane
   * appeared remembers that it found none. A turn or a change of state is when one may have
   * appeared. The agent's first write can trail the event, so each look is followed by one more.
   */
  private lookForLateTranscript(rec: HerdrRecord): void {
    const watchable = rec.localIo && rec.raw.state === 'live';

    if (this.clientCount === 0 || !watchable || this.transcripts.get(rec.blockId)) {
      return;
    }

    if (classifyAgentKind(rec.raw, rec.layoutApp).agent === 'shell') {
      return;
    }

    void this.resolveTranscript(rec);

    if (this.transcriptRetries.has(rec.blockId)) {
      return;
    }

    const retryMs = this.opts.transcriptRetryMs ?? DEFAULT_TRANSCRIPT_RETRY_MS;

    const timer = setTimeout(() => {
      this.transcriptRetries.delete(rec.blockId);

      const current = this.records.get(rec.blockId) === rec;

      if (current && this.clientCount > 0 && !this.transcripts.get(rec.blockId)) {
        void this.resolveTranscript(rec);
      }
    }, retryMs);

    timer.unref?.();
    this.transcriptRetries.set(rec.blockId, timer);
  }

  async patchBlockMeta(
    blockId: string,
    patch: { pinned?: boolean; muted?: boolean; unread?: boolean }
  ): Promise<{ blockId: string; meta: BlockMeta }> {
    const rec = this.require(blockId);
    const wire = this.lastWire.get(blockId)?.block ?? toWire(rec);
    const updated = this.store.patchMeta(blockId, patch, wire);
    const meta: BlockMeta = {
      pinned: updated.pinned,
      muted: updated.muted,
      unread: updated.unread,
      unreadCount: updated.unreadCount,
    };

    rec.meta = meta;
    this.events?.metaUpdated(blockId, meta, this.clock.next());
    this.flush([blockId]);

    return { blockId, meta };
  }

  // ---- Core events, snapshot and identity ----

  private onLive(snapshot: HcSubscribeResult): void {
    this.lastSeq = snapshot.seq;
    this.applySnapshot(snapshot.terminals);
    this.everLive = true;
    this.events?.connectionChanged(true);
    this.reattachAll();

    if (this.clientCount > 0) {
      void this.refreshLayout().then(() => this.enrichAll());
    }
  }

  private onDown(): void {
    for (const sub of this.subs.values()) {
      if (sub.channel !== null) {
        this.channels.delete(sub.channel);
        sub.channel = null;
      }
    }

    this.paintCache.clear();
    this.paintInFlight.clear();
    this.events?.connectionChanged(false);
  }

  private onCoreMessage(msg: Record<string, unknown>): void {
    const method = typeof msg.method === 'string' ? msg.method : '';
    const params =
      msg.params && typeof msg.params === 'object' ? (msg.params as Record<string, unknown>) : msg;

    if (method === 'missed') {
      this.lastSeq = typeof params.seq === 'number' ? params.seq : null;

      const list = Array.isArray(params.terminals)
        ? (params.terminals as Array<Record<string, unknown>>)
        : [];

      this.applySnapshot(list);

      return;
    }

    const seq = typeof params.seq === 'number' ? params.seq : null;

    if (seq !== null && this.lastSeq !== null && seq <= this.lastSeq) {
      return;
    }

    if (seq !== null) {
      this.lastSeq = seq;
    }

    const type = typeof params.type === 'string' ? params.type : '';
    const addr = typeof params.terminal === 'string' ? params.terminal : '';

    if (!type || !addr) {
      return;
    }

    const data =
      params.data && typeof params.data === 'object'
        ? (params.data as Record<string, unknown>)
        : null;

    this.applyEvent(type, addr, data);
  }

  /** Applies one core event (exposed for offline replay tests). */
  applyEvent(type: string, addr: string, data: Record<string, unknown> | null): void {
    if (type === 'created' || type === 'restarted') {
      const source =
        data && typeof data.record === 'object' ? (data.record as Record<string, unknown>) : data;
      const raw = source ? normalizeRawTerminal(source, addr) : null;

      if (!raw) {
        return;
      }

      this.parked.delete(raw.address);

      let rec = this.recByAddr(addr);

      if (rec && rec.createdMs !== raw.createdMs) {
        this.removeRecord(rec);
        rec = undefined;
      }

      if (rec) {
        rec.raw = raw;
        rec.title = normalizeHerdrTitle(raw.title) || rec.title;
        rec.updatedAt = new Date().toISOString();
        this.flush([rec.blockId]);
      } else {
        const created = this.createRecord(raw);

        if (created) {
          this.flush([created.blockId]);
          this.maybeEmitSessions();
          this.scheduleLayout();
          void this.enrichOne(created);

          for (const waiter of this.createdWaiters.splice(0)) {
            waiter(created);
          }
        }
      }

      return;
    }

    const rec = this.recByAddr(addr);

    if (type === 'removed') {
      this.parked.delete(addr);

      if (rec) {
        this.removeRecord(rec);
        this.scheduleLayout();
      }

      return;
    }

    if (!rec || !data) {
      return;
    }

    switch (type) {
      case 'title': {
        const next = normalizeHerdrTitle(typeof data.title === 'string' ? data.title : '');

        if (next === rec.title) {
          // Spinner tick: no revision, no clone, no emit, updatedAt untouched.
          this.counters.spinnerTicksDropped += 1;

          return;
        }

        rec.title = next;
        this.markDirty(rec);

        return;
      }

      case 'labels': {
        const labels = data.labels && typeof data.labels === 'object' ? data.labels : null;

        if (labels) {
          rec.raw.labels = { ...(labels as Record<string, string>) };
        }

        this.markDirty(rec);
        this.scheduleLayout();

        return;
      }

      case 'size': {
        const nextCols =
          typeof data.cols === 'number' && data.cols > 0 ? Math.round(data.cols) : rec.raw.cols;
        const nextRows =
          typeof data.rows === 'number' && data.rows > 0 ? Math.round(data.rows) : rec.raw.rows;
        const changed = nextCols !== rec.raw.cols || nextRows !== rec.raw.rows;

        rec.raw.cols = nextCols;
        rec.raw.rows = nextRows;

        if (changed) {
          this.markDirty(rec);
        }

        this.handleOutOfBandSize(rec, nextCols, nextRows);

        return;
      }

      case 'foreground': {
        rec.raw.foreground = Object.keys(data).length > 0 ? { ...data } : null;
        this.transcripts.delete(rec.blockId);
        this.markDirty(rec);

        return;
      }

      case 'status': {
        const prev = mapHerdrState(rec.raw);

        rec.raw.status =
          data.status && typeof data.status === 'object' ? { ...(data.status as object) } : null;
        rec.raw.statusMs = Date.now();
        rec.updatedAt = new Date().toISOString();
        this.onStateEdge(rec, prev, mapHerdrState(rec.raw));
        this.flush([rec.blockId]);
        this.scheduleGit(rec);
        this.lookForLateTranscript(rec);

        return;
      }

      case 'turn': {
        if (typeof data.turn === 'number' && Number.isFinite(data.turn)) {
          rec.raw.turn = data.turn;
        }

        rec.updatedAt = new Date().toISOString();
        this.flush([rec.blockId]);
        this.scheduleGit(rec);
        this.lookForLateTranscript(rec);

        return;
      }

      case 'finished':

      case 'lost': {
        rec.raw.state = 'finished';
        rec.raw.exitCode = typeof data.exit_code === 'number' ? data.exit_code : rec.raw.exitCode;
        rec.raw.finishedMs = typeof data.finished_ms === 'number' ? data.finished_ms : Date.now();
        rec.raw.foreground = null;
        rec.prompt = null;
        rec.activity = null;
        this.paintCache.delete(rec.blockId);
        this.sentSizes.delete(rec.blockId);
        this.preTakeSize.delete(rec.blockId);

        if (!this.inRoster(rec.raw)) {
          this.retire(rec);

          return;
        }

        this.flush([rec.blockId]);
        // The window drops a closed tab a beat after core reports the exit; do not wait a poll.
        this.scheduleLayout();

        return;
      }

      default:
        return;
    }
  }

  private onStateEdge(rec: HerdrRecord, prev: string, next: string): void {
    if (next !== 'working') {
      // The caller flushes, so the cleared line goes out with the new state.
      rec.activity = null;
    } else if (prev !== 'working' && this.activityWatched.has(rec.blockId)) {
      void this.readActivity(rec);
    }

    if (next !== 'blocked') {
      if (rec.prompt) {
        rec.prompt = null;
        this.prompts.delete(rec.blockId);
      }

      return;
    }

    if (prev === 'blocked') {
      return;
    }

    if (this.clientCount > 0) {
      void this.readPrompt(rec);
    } else {
      this.pendingPromptReads.add(rec.blockId);
    }
  }

  /**
   * A blocked pane's menu moves without any core event: the cursor, a multi-question picker
   * stepping to its next tab, an answer typed on the Mac. Core only reports the edge into
   * `blocked`, so the screen is read again on a timer for as long as the pane stays there.
   * Otherwise a phone keeps a card for a menu that is gone, and every tap on it is refused.
   */
  private rereadBlockedPrompts(): void {
    if (this.clientCount === 0) {
      return;
    }

    for (const rec of this.records.values()) {
      if (mapHerdrState(rec.raw) === 'blocked') {
        void this.readPrompt(rec);
      }
    }
  }

  /** Plain `read(lines=0)` feeds prompt detection: on the `-> blocked` edge, then on the poll. */
  private async readPrompt(rec: HerdrRecord): Promise<void> {
    if (!this.conn.isLive || this.promptReadsInFlight.has(rec.blockId)) {
      return;
    }

    this.promptReadsInFlight.add(rec.blockId);

    try {
      const res = await this.conn.terminalRead(rec.addr);
      const state = mapHerdrState(rec.raw);
      const detected = detectPromptFromScreen(
        rec.blockId,
        res.text ?? '',
        state,
        mapBlockedKind(rec.raw, state),
        this.prompts.get(rec.blockId)?.card ?? null
      );

      if (this.records.get(rec.blockId) !== rec) {
        return;
      }

      if (detected) {
        this.prompts.set(rec.blockId, detected);
      } else {
        this.prompts.delete(rec.blockId);
      }

      // An unchanged menu keeps its id and paint time, so a quiet poll emits no upsert.
      rec.prompt = detected?.card ?? null;
      this.flush([rec.blockId]);
    } catch {
      // Prompt cards are best-effort; the pane still shows blocked.
    } finally {
      this.promptReadsInFlight.delete(rec.blockId);
    }
  }

  // ---- Live activity ----

  /**
   * Starts or stops reading a block's working line, the spinner row an agent draws while it
   * works. The engine turns it on while a client watches the block's transcript, so a block
   * nobody is looking at costs no screen reads.
   */
  setActivityWatch(blockId: string, on: boolean): void {
    const rec = this.records.get(blockId);

    if (!on) {
      this.activityWatched.delete(blockId);

      if (this.activityWatched.size === 0) {
        this.disarmActivityPoll();
      }

      if (rec) {
        this.clearActivity(rec);
      }

      return;
    }

    this.activityWatched.add(blockId);
    this.armActivityPoll();

    if (rec && this.clientCount > 0) {
      void this.readActivity(rec);
    }
  }

  private armActivityPoll(): void {
    const pollMs = this.opts.activityPollMs ?? DEFAULT_ACTIVITY_POLL_MS;
    const wanted = pollMs > 0 && this.clientCount > 0 && this.activityWatched.size > 0;

    if (!wanted || this.activityPoll) {
      return;
    }

    this.activityPoll = setInterval(() => this.rereadActivity(), pollMs);
    this.activityPoll.unref?.();
  }

  private disarmActivityPoll(): void {
    if (this.activityPoll) {
      clearInterval(this.activityPoll);
      this.activityPoll = null;
    }
  }

  private rereadActivity(): void {
    for (const blockId of this.activityWatched) {
      const rec = this.records.get(blockId);

      if (rec) {
        void this.readActivity(rec);
      }
    }
  }

  private clearActivity(rec: HerdrRecord): void {
    if (rec.activity === null) {
      return;
    }

    rec.activity = null;
    this.flush([rec.blockId]);
  }

  /** Reads the screen of a working pane and keeps the spinner line it shows, if any. */
  private async readActivity(rec: HerdrRecord): Promise<void> {
    if (mapHerdrState(rec.raw) !== 'working') {
      this.clearActivity(rec);

      return;
    }

    if (!this.conn.isLive || this.activityReadsInFlight.has(rec.blockId)) {
      return;
    }

    this.activityReadsInFlight.add(rec.blockId);

    try {
      const res = await this.conn.terminalRead(rec.addr);

      // The pane may have stopped, gone away or lost its watcher while the read was out.
      const current = this.records.get(rec.blockId) === rec;
      const stillWatched = this.activityWatched.has(rec.blockId);

      if (!current || !stillWatched || mapHerdrState(rec.raw) !== 'working') {
        return;
      }

      const next = parseAgentActivity(res.text ?? '', Date.now());

      // A steady `sinceMs` keeps a quiet poll from emitting an upsert.
      rec.activity = settleActivity(rec.activity, next);
      this.flush([rec.blockId]);
    } catch {
      // The working line is best-effort; the pane still shows working.
    } finally {
      this.activityReadsInFlight.delete(rec.blockId);
    }
  }

  private recByAddr(addr: string): HerdrRecord | undefined {
    const id = this.byAddr.get(addr);

    return id ? this.records.get(id) : undefined;
  }

  private placement(addr: string, machine: string | null) {
    const pane = this.layout?.byTerminal.get(addr) ?? null;
    const spaceId = pane?.spaceId ?? null;
    const tabId = pane?.tabId ?? null;
    let sessionId = encodeHerdrSessionId(spaceId, machine);
    let windowId = encodeHerdrWindowId(tabId, addr);

    if (sessionId === null) {
      this.rejects.reject(spaceId ?? '', 'space id');
      sessionId = encodeHerdrSessionId(null, machine) ?? encodeHerdrSessionId(null, null)!;
    }

    if (windowId === null) {
      this.rejects.reject(tabId ?? '', 'tab id');
      windowId = encodeHerdrWindowId(null, addr)!;
    }

    return {
      pane,
      sessionId,
      windowId,
      spaceId: sessionId.includes(':~') ? null : spaceId,
      tabId: windowId.includes(':~') ? null : tabId,
    };
  }

  /** A finished terminal belongs in the roster only while the Herdr window still shows it. */
  private inRoster(raw: HerdrRawTerminal): boolean {
    return raw.state === 'live' || this.layout?.byTerminal.has(raw.address) === true;
  }

  private park(raw: HerdrRawTerminal): void {
    // The last screen is dead weight for a pane nobody can open.
    this.parked.set(raw.address, { ...raw, screen: null });
  }

  /** Parks a finished terminal the window no longer shows and tells clients it is gone. */
  private retire(rec: HerdrRecord): void {
    this.park(rec.raw);
    this.removeRecord(rec);
  }

  /** Re-applies `inRoster` after a layout change: closed tabs leave, ones still shown return. */
  private reconcileRoster(): void {
    for (const rec of Array.from(this.records.values())) {
      if (!this.inRoster(rec.raw)) {
        this.retire(rec);
      }
    }

    const restored: HerdrRecord[] = [];

    for (const raw of Array.from(this.parked.values())) {
      if (!this.inRoster(raw)) {
        continue;
      }

      this.parked.delete(raw.address);

      const rec = this.createRecord(raw);

      if (rec) {
        restored.push(rec);
      }
    }

    this.flush(restored.map((rec) => rec.blockId));

    for (const rec of restored) {
      void this.enrichOne(rec);
    }
  }

  private createRecord(raw: HerdrRawTerminal): HerdrRecord | null {
    const blockId = encodeHerdrBlockId(raw.address);
    const parts = splitHerdrAddr(raw.address);

    if (!blockId || !parts) {
      this.rejects.reject(raw.address, 'terminal address');

      return null;
    }

    const place = this.placement(raw.address, parts.machine);
    const meta = this.store.getMeta(blockId);
    const rec: HerdrRecord = {
      blockId,
      addr: raw.address,
      createdMs: raw.createdMs,
      machine: parts.machine,
      localIo: parts.machine === null,
      raw,
      title: normalizeHerdrTitle(raw.title ?? raw.status?.title),
      sessionId: place.sessionId,
      windowId: place.windowId,
      spaceId: place.spaceId,
      tabId: place.tabId,
      sessionLabel: place.pane?.spaceName || parts.machine || 'Herdr',
      windowLabel: place.pane?.tabName || '',
      layoutApp: place.pane?.app ?? null,
      repo: null,
      branch: null,
      dirty: false,
      diffAdded: 0,
      diffRemoved: 0,
      hasTranscript: false,
      transcriptProfile: null,
      meta: {
        pinned: meta.pinned,
        muted: meta.muted,
        unread: meta.unread,
        unreadCount: meta.unreadCount,
      },
      customName: null,
      ownerClientId: HERDR_DESKTOP_OWNER,
      mode2004: false,
      altScreen: false,
      prompt: null,
      activity: null,
      updatedAt: initialUpdatedAt(raw, Date.now()),
      snapshotSeq: 0,
    };

    if (!rec.windowLabel) {
      rec.windowLabel = rec.title || friendlyTerminalName(raw.name, raw.cwd) || raw.address;
    }

    this.records.set(blockId, rec);
    this.byAddr.set(raw.address, blockId);

    return rec;
  }

  /** Removal always drops the meta entry: addresses are reused, pins must not migrate. */
  private removeRecord(rec: HerdrRecord, quiet = false): void {
    this.records.delete(rec.blockId);

    if (this.byAddr.get(rec.addr) === rec.blockId) {
      this.byAddr.delete(rec.addr);
    }

    this.lastWire.delete(rec.blockId);
    this.dirty.delete(rec.blockId);
    this.prompts.delete(rec.blockId);
    this.transcripts.delete(rec.blockId);
    this.paintCache.delete(rec.blockId);
    this.sentSizes.delete(rec.blockId);
    this.preTakeSize.delete(rec.blockId);
    this.sentSizes.delete(rec.blockId);
    this.ledger.clearBlock(rec.blockId);
    this.store.deleteMeta(rec.blockId);

    for (const sub of Array.from(this.subs.values())) {
      if (sub.blockId === rec.blockId) {
        this.safe(() =>
          sub.callbacks.onMeta({ blockId: rec.blockId, exited: { code: rec.raw.exitCode ?? 0 } })
        );
        this.closeSub(sub);
      }
    }

    if (!quiet) {
      this.events?.blockRemoved(
        { blockId: rec.blockId, sessionId: rec.sessionId, windowId: rec.windowId },
        this.clock.next()
      );
      this.maybeEmitSessions();
    }
  }

  /**
   * Applies a full terminal list (cold start, reconnect, `missed`). Small diffs are patched;
   * when changed + removed exceeds max(8, 50 %) clients get one full snapshot instead.
   */
  applySnapshot(list: Array<Record<string, unknown>>): void {
    const before = this.records.size;
    const fresh = new Map<string, HerdrRawTerminal>();

    this.parked.clear();

    for (const item of list) {
      const raw = normalizeRawTerminal(item);

      if (!raw) {
        continue;
      }

      if (this.inRoster(raw)) {
        fresh.set(raw.address, raw);
      } else {
        this.park(raw);
      }
    }

    const removed: HerdrRecord[] = [];
    const touched: string[] = [];

    for (const rec of this.records.values()) {
      const raw = fresh.get(rec.addr);

      if (!raw || raw.createdMs !== rec.createdMs) {
        removed.push(rec);
      }
    }

    for (const rec of removed) {
      this.removeRecord(rec, true);
    }

    for (const raw of fresh.values()) {
      const existing = this.recByAddr(raw.address);

      if (existing) {
        existing.raw = raw;
        existing.title = normalizeHerdrTitle(raw.title ?? raw.status?.title) || existing.title;
        touched.push(existing.blockId);
      } else {
        const rec = this.createRecord(raw);

        if (rec) {
          touched.push(rec.blockId);
        }
      }
    }

    let changed = 0;

    for (const id of touched) {
      const rec = this.records.get(id)!;
      const json = JSON.stringify(toWire(rec));

      if (this.lastWire.get(id)?.json !== json) {
        changed += 1;
      }
    }

    const threshold = Math.max(8, Math.floor(before * 0.5));

    if (changed + removed.length > threshold) {
      for (const id of touched) {
        const rec = this.records.get(id)!;
        const block = toWire(rec);

        this.lastWire.set(id, { json: JSON.stringify(block), block });
        this.dirty.delete(id);
      }

      this.maybeEmitSessions(true);
      this.events?.snapshotNeeded();

      return;
    }

    for (const rec of removed) {
      this.events?.blockRemoved(
        { blockId: rec.blockId, sessionId: rec.sessionId, windowId: rec.windowId },
        this.clock.next()
      );
    }

    this.flush(touched);
    this.maybeEmitSessions();
  }

  // ---- Coalescer (H7) ----

  private markDirty(rec: HerdrRecord): void {
    this.dirty.add(rec.blockId);
    this.armCoalescer();
  }

  /** One provider timer, leading and trailing at `coalesceMs`. Paused at 0 clients. */
  private armCoalescer(): void {
    if (this.clientCount === 0 || this.coalesceTimer !== null) {
      return;
    }

    const elapsed = Date.now() - this.lastFlushAt;

    if (elapsed >= this.coalesceMs) {
      this.flushDirty();

      return;
    }

    this.coalesceTimer = setTimeout(() => {
      this.coalesceTimer = null;
      this.flushDirty();
    }, this.coalesceMs - elapsed);
    this.coalesceTimer.unref?.();
  }

  private flushDirty(): void {
    if (this.dirty.size === 0) {
      return;
    }

    const ids = Array.from(this.dirty);

    this.dirty.clear();
    this.flush(ids);
  }

  /** Emits `block_upsert` only when the wire record actually changed (deep-equal via JSON). */
  flush(ids: Iterable<string>): void {
    for (const id of ids) {
      const rec = this.records.get(id);

      this.dirty.delete(id);

      if (!rec) {
        continue;
      }

      const block = toWire(rec);
      const json = JSON.stringify(block);
      const prev = this.lastWire.get(id);

      if (prev?.json === json) {
        continue;
      }

      if (prev && prev.block.title !== block.title) {
        this.counters.titleEmits += 1;
      }

      this.lastWire.set(id, { json, block });
      this.counters.revCount += 1;
      this.counters.upsertEmits += 1;
      this.events?.blockUpsert(block, this.clock.next());
    }

    this.lastFlushAt = Date.now();
  }

  // ---- Enrichment (H8/H10) ----

  private scheduleLayout(): void {
    if (!this.herdrApp || this.clientCount === 0 || this.layoutTimer) {
      return;
    }

    this.layoutTimer = setTimeout(() => {
      this.layoutTimer = null;
      void this.refreshLayout();
    }, this.opts.layoutDebounceMs ?? 300);
    this.layoutTimer.unref?.();
  }

  async refreshLayout(): Promise<void> {
    if (!this.herdrApp || this.clientCount === 0) {
      return;
    }

    this.counters.layoutRefreshes += 1;
    const layout = await this.herdrApp.ls().catch(() => null);

    if (!layout) {
      return;
    }

    this.layout = layout;
    this.reconcileRoster();

    for (const rec of this.records.values()) {
      const place = this.placement(rec.addr, rec.machine);
      const sessionLabel = place.pane?.spaceName || rec.machine || 'Herdr';
      const windowLabel = place.pane?.tabName || rec.windowLabel;
      const app = place.pane?.app ?? rec.layoutApp;

      if (
        rec.sessionId !== place.sessionId ||
        rec.windowId !== place.windowId ||
        rec.sessionLabel !== sessionLabel ||
        rec.windowLabel !== windowLabel ||
        rec.layoutApp !== app
      ) {
        rec.sessionId = place.sessionId;
        rec.windowId = place.windowId;
        rec.spaceId = place.spaceId;
        rec.tabId = place.tabId;
        rec.sessionLabel = sessionLabel;
        rec.windowLabel = windowLabel;
        rec.layoutApp = app;
        this.markDirty(rec);
      }
    }

    this.maybeEmitSessions();
  }

  private scheduleGit(rec: HerdrRecord): void {
    if (this.clientCount > 0 && rec.localIo && rec.raw.state === 'live') {
      void this.refreshGit(rec);
    }
  }

  private async refreshGit(rec: HerdrRecord): Promise<void> {
    const cwd = rec.raw.foreground?.cwd || rec.raw.cwd;

    if (!cwd) {
      return;
    }

    const info = await this.git.getInfo(cwd).catch(() => null);

    if (this.records.get(rec.blockId) !== rec) {
      return;
    }

    const next = {
      repo: info?.repo ?? null,
      branch: info?.branch ?? null,
      dirty: info?.dirty ?? false,
      diffAdded: info?.added ?? 0,
      diffRemoved: info?.removed ?? 0,
    };

    if (
      rec.repo !== next.repo ||
      rec.branch !== next.branch ||
      rec.dirty !== next.dirty ||
      rec.diffAdded !== next.diffAdded ||
      rec.diffRemoved !== next.diffRemoved
    ) {
      Object.assign(rec, next);
      this.markDirty(rec);
    }
  }

  private async enrichOne(rec: HerdrRecord): Promise<void> {
    // Finished and remote terminals are never probed on this Mac.
    if (this.clientCount === 0 || !rec.localIo || rec.raw.state !== 'live') {
      return;
    }

    await Promise.allSettled([this.refreshGit(rec), this.resolveTranscript(rec)]);
  }

  private async enrichAll(): Promise<void> {
    if (this.clientCount === 0) {
      return;
    }

    this.counters.enrichRuns += 1;

    // GitCache dedupes per toplevel, ProcPool caps children at 4.
    await Promise.allSettled(Array.from(this.records.values(), (rec) => this.enrichOne(rec)));
  }

  private async pollFocus(): Promise<void> {
    if (!this.herdrApp || !this.focusPolling) {
      return;
    }

    this.counters.focusPolls += 1;
    const status = await this.herdrApp.status().catch(() => null);

    if (!status) {
      return;
    }

    const blockId = status.terminal ? (this.byAddr.get(status.terminal) ?? null) : null;

    this.setFocused(blockId);
  }

  private setFocused(blockId: string | null): void {
    if (blockId === this.lastFocusBlockId) {
      return;
    }

    this.lastFocusBlockId = blockId;
    this.events?.focusChanged(blockId);
  }

  // ---- Streams (H4/H5/H6) ----

  async subscribeTerminal(
    blockId: string,
    opts: {
      mode: 'watch' | 'fit';
      cols?: number;
      rows?: number;
      replayLines?: number;
      history?: number;
    },
    callbacks: TerminalSubscriptionCallbacks
  ): Promise<() => void> {
    const rec = this.require(blockId);

    this.requireLive();

    // Observe is the only implicit mode: `fit` (and `.request`) never resizes a Herdr PTY.
    const sub: StreamSub = {
      id: this.nextSubId++,
      clientKey: callbacks.clientKey ?? 'anon',
      blockId,
      callbacks,
      sink: callbacks.sink ?? null,
      mode: 'observe',
      channel: null,
      history: clampHistory(opts.history ?? opts.replayLines),
      cols: clampDim(opts.cols, rec.raw.cols, 500),
      rows: clampDim(opts.rows, rec.raw.rows, 200),
      chain: Promise.resolve(),
      closed: false,
      headless: false,
      releasing: false,
      hasResizeNotifications: false,
      pendingCredit: 0,
      drainOff: null,
      tracker: new ModeTracker(),
    };

    this.subs.set(sub.id, sub);

    try {
      await this.enqueue(sub, () => this.attachObserve(sub));
    } catch (error) {
      this.closeSub(sub);

      throw this.mapError(error);
    }

    return () => this.closeSub(sub);
  }

  private enqueue<T>(sub: StreamSub, fn: () => Promise<T>): Promise<T> {
    const run = sub.chain.then(fn);

    sub.chain = run.then(
      () => undefined,
      () => undefined
    );

    return run;
  }

  private reserveChannelSlot(): () => void {
    if (this.channels.size + this.inFlightAttaches >= MAX_HERDR_CHANNELS) {
      throw new BridgeError(
        'conflict',
        `Herdr stream cap of ${MAX_HERDR_CHANNELS} channels reached.`,
        {
          details: { backend: 'herdr' },
        }
      );
    }

    this.inFlightAttaches += 1;
    let released = false;

    return () => {
      if (!released) {
        released = true;
        this.inFlightAttaches = Math.max(0, this.inFlightAttaches - 1);
      }
    };
  }

  private async attachObserve(sub: StreamSub): Promise<void> {
    if (sub.closed || this.stopping) {
      return;
    }

    const rec = this.require(sub.blockId);

    if (rec.raw.state !== 'live') {
      await this.emitFinishedSnapshot(sub, rec);

      return;
    }

    const releaseSlot = this.reserveChannelSlot();
    let res: HcAttachResult;

    try {
      res = await this.conn.terminalAttach({
        terminal: rec.addr,
        // Never send client viewport dimensions during implicit observe attaches.
        cols: rec.raw.cols,
        rows: rec.raw.rows,
        observe: true,
        resize_notifications: true,
        history: sub.history,
      });
    } finally {
      releaseSlot();
    }

    if (sub.closed || this.records.get(sub.blockId) !== rec) {
      this.conn.releaseChannel(res.channel);

      return;
    }

    this.adoptAttachSize(rec, res);

    const alt = isAltScreenAttach(res);

    sub.mode = 'observe';
    sub.channel = res.channel;
    sub.cols = rec.raw.cols;
    sub.rows = rec.raw.rows;
    sub.hasResizeNotifications = Boolean(res.resize_notifications);
    this.channels.set(res.channel, sub);
    this.emitReady(sub, rec, {
      altScreen: alt,
      historyLines: sub.history,
      hasMoreHistory: !alt && sub.history < MAX_HISTORY_LINES,
    });

    // terminal_ready goes out before any byte: claiming replays bytes buffered since the reply.
    this.conn.claimChannel(res.channel, this.channelHandler(sub, res.channel, 'observe'));
  }

  private adoptAttachSize(rec: HerdrRecord, res: HcAttachResult): void {
    const term = res.terminal ?? {};

    if (typeof term.cols === 'number' && term.cols > 0) {
      rec.raw.cols = Math.round(term.cols);
    }

    if (typeof term.rows === 'number' && term.rows > 0) {
      rec.raw.rows = Math.round(term.rows);
    }
  }

  private async emitFinishedSnapshot(sub: StreamSub, rec: HerdrRecord): Promise<void> {
    let text = '';

    try {
      text = (await this.conn.terminalRead(rec.addr)).text ?? '';
    } catch {
      text = '';
    }

    if (sub.closed || this.stopping) {
      return;
    }

    const exitSuffix = rec.raw.exitCode === null ? '' : ` (code ${rec.raw.exitCode})`;
    const normalized = text.replace(/\r?\n/g, '\r\n').replace(/(\r\n)+$/, '');
    const footer = `\x1b[2m[Herdr process exited${exitSuffix}]\x1b[0m\r\n`;
    const body = normalized ? `${normalized}\r\n\r\n${footer}` : footer;
    const payload = new TextEncoder().encode(body);

    sub.mode = 'observe';
    sub.channel = null;
    this.emitReady(sub, rec, { altScreen: false, historyLines: 0, hasMoreHistory: false }, payload);

    if (rec.raw.exitCode !== null) {
      this.safe(() =>
        sub.callbacks.onMeta({
          blockId: sub.blockId,
          exited: { code: rec.raw.exitCode as number },
        })
      );
    }
  }

  private emitReady(
    sub: StreamSub,
    rec: HerdrRecord,
    extra: { altScreen: boolean; historyLines: number; hasMoreHistory: boolean },
    initialReplay: Uint8Array = EMPTY
  ): void {
    rec.snapshotSeq += 1;

    const info: TerminalReadyInfo = {
      blockId: sub.blockId,
      cols: rec.raw.cols,
      rows: rec.raw.rows,
      mode2004: rec.mode2004,
      altScreen: extra.altScreen,
      ownerClientId: rec.ownerClientId,
      snapshotSeq: rec.snapshotSeq,
      reset: true,
      historyLines: extra.historyLines,
      hasMoreHistory: extra.hasMoreHistory,
    };

    this.safe(() => sub.callbacks.onReady(info, initialReplay));
  }

  private channelHandler(sub: StreamSub, channel: number, mode: 'observe' | 'take') {
    return {
      mode,
      onFrames: (frames: HcFrame[]) => this.onStreamFrames(sub, channel, frames),
      onClose: (reason: unknown) => this.onStreamClosed(sub, channel, reason),
    };
  }

  private onStreamFrames(sub: StreamSub, channel: number, frames: HcFrame[]): void {
    if (sub.channel !== channel || sub.closed) {
      return;
    }

    const rec = this.records.get(sub.blockId);
    const parts: Uint8Array[] = [];
    let total = 0;

    const flushParts = (): void => {
      if (total === 0) {
        return;
      }

      const bytes = concatBytes(parts, total);

      parts.length = 0;
      total = 0;

      if (rec && sub.tracker.push(bytes)) {
        this.onModesChanged(rec, sub.tracker);
      }

      this.deliver(sub, channel, bytes);
    };

    for (const frame of frames) {
      if (frame.kind === FrameKind.Data) {
        if (frame.payload.byteLength > 0) {
          parts.push(frame.payload);
          total += frame.payload.byteLength;
        }
      } else if (frame.kind === FrameKind.Resize && rec) {
        // Flush bytes produced before the Resize frame while the client is still at the old width.
        flushParts();

        if (sub.closed || sub.channel !== channel) {
          return;
        }

        try {
          const { cols, rows } = decodeSize(frame.payload);

          this.onInboundResize(sub, rec, cols, rows);
        } catch {
          // Malformed resize payload.
        }
      }
    }

    flushParts();
  }

  private onModesChanged(rec: HerdrRecord, tracker: ModeTracker): void {
    const mode2004 = tracker.mode2004 ?? rec.mode2004;
    const altScreen = tracker.altScreen ?? rec.altScreen;

    if (mode2004 === rec.mode2004 && altScreen === rec.altScreen) {
      return;
    }

    rec.mode2004 = mode2004;
    rec.altScreen = altScreen;
    this.markDirty(rec);

    for (const other of this.subs.values()) {
      if (other.blockId === rec.blockId && !other.closed) {
        this.safe(() => other.callbacks.onMeta({ blockId: rec.blockId, mode2004, altScreen }));
      }
    }
  }

  /**
   * Credit for N bytes returns only after the socket accepted them and its buffer is at or below
   * the high-water mark; otherwise it waits for `drain`. A dropped send closes the channel.
   */
  private deliver(sub: StreamSub, channel: number, bytes: Uint8Array): void {
    if (!sub.sink) {
      this.safe(() => sub.callbacks.onData(bytes));
      this.conn.sendCredit(channel, bytes.byteLength);

      return;
    }

    const result = sub.sink.write(bytes);

    if (result === 'dropped') {
      this.closeSub(sub);

      return;
    }

    if (result === 'backpressure' || sub.sink.bufferedAmount() > CREDIT_HIGH_WATER_BYTES) {
      sub.pendingCredit += bytes.byteLength;
      this.counters.creditWithheldBytes += bytes.byteLength;

      if (!sub.drainOff) {
        sub.drainOff = sub.sink.onDrain(() => this.flushPendingCredit(sub));
      }

      return;
    }

    const credit = sub.pendingCredit + bytes.byteLength;

    sub.pendingCredit = 0;
    this.conn.sendCredit(channel, credit);
  }

  private flushPendingCredit(sub: StreamSub): void {
    if (sub.closed || sub.channel === null || sub.pendingCredit === 0 || !sub.sink) {
      return;
    }

    if (sub.sink.bufferedAmount() > CREDIT_HIGH_WATER_BYTES) {
      return;
    }

    const credit = sub.pendingCredit;

    sub.pendingCredit = 0;
    this.conn.sendCredit(sub.channel, credit);
  }

  private onStreamClosed(sub: StreamSub, channel: number, reason: unknown): void {
    if (sub.channel !== channel) {
      return;
    }

    const wasTake = sub.mode === 'take';

    this.channels.delete(channel);
    sub.channel = null;
    sub.pendingCredit = 0;

    const lost = (reason as { reason?: unknown } | null)?.reason === 'core_lost';

    if (lost || sub.closed) {
      // Kept for re-attach with `terminal_ready{reset:true}` once core is Live again.
      return;
    }

    const rec = this.records.get(sub.blockId);

    if (wasTake) {
      sub.mode = 'observe';
      this.ledger.leave(sub.blockId, String(sub.id));

      if (this.takersOf(sub.blockId).length === 0) {
        this.sentSizes.delete(sub.blockId);
        this.preTakeSize.delete(sub.blockId);

        if (rec) {
          rec.ownerClientId = HERDR_DESKTOP_OWNER;
          this.flush([rec.blockId]);
        }
      }
    }

    if (rec && rec.raw.state !== 'live') {
      this.safe(() =>
        sub.callbacks.onMeta({ blockId: sub.blockId, exited: { code: rec.raw.exitCode ?? 0 } })
      );

      return;
    }

    if (rec && !this.stopping && !sub.headless && this.conn.isLive) {
      void this.enqueue(sub, () => this.attachObserve(sub)).catch(() => {});
    }
  }

  private rememberSent(blockId: string, cols: number, rows: number): void {
    const list = this.sentSizes.get(blockId) ?? [];

    list.push({ cols, rows });

    while (list.length > SENT_SIZE_MEMORY) {
      list.shift();
    }

    this.sentSizes.set(blockId, list);
  }

  private handleOutOfBandSize(rec: HerdrRecord, cols: number, rows: number): void {
    // Interactive (`observe: false`) hc channels report `resize_notifications: false`, so the
    // events-channel `size` notification is their authoritative signal when another client resizes.
    for (const sub of this.subs.values()) {
      if (sub.blockId !== rec.blockId || sub.closed || sub.channel === null) {
        continue;
      }

      if (sub.hasResizeNotifications) {
        continue;
      }

      if (sub.cols !== cols || sub.rows !== rows) {
        sub.cols = cols;
        sub.rows = rows;
        this.safe(() => sub.callbacks.onMeta({ blockId: rec.blockId, cols, rows }));
      }
    }

    const takers = this.takersOf(rec.blockId).filter(
      (s) => !s.hasResizeNotifications && !s.releasing
    );

    if (takers.length === 0) {
      return;
    }

    const ours = (this.sentSizes.get(rec.blockId) ?? []).some(
      (s) => s.cols === cols && s.rows === rows
    );

    if (ours) {
      return;
    }

    for (const taker of takers) {
      taker.releasing = true;
      void this.enqueue(taker, () => this.doRelease(taker, { foreign: true })).catch(() => {});
    }
  }

  private onInboundResize(sub: StreamSub, rec: HerdrRecord, cols: number, rows: number): void {
    const changed = rec.raw.cols !== cols || rec.raw.rows !== rows;

    rec.raw.cols = cols;
    rec.raw.rows = rows;
    sub.cols = cols;
    sub.rows = rows;
    this.safe(() => sub.callbacks.onMeta({ blockId: rec.blockId, cols, rows }));

    if (changed) {
      this.markDirty(rec);
    }

    // A size matching none of the last 4 we sent means another owner took over: yield, and
    // never re-assert from inside this handler.
    const takers = this.takersOf(rec.blockId);

    if (takers.length === 0) {
      return;
    }

    const ours = (this.sentSizes.get(rec.blockId) ?? []).some(
      (s) => s.cols === cols && s.rows === rows
    );

    if (ours) {
      return;
    }

    for (const taker of takers) {
      if (taker.releasing) {
        continue;
      }

      taker.releasing = true;
      void this.enqueue(taker, () => this.doRelease(taker, { foreign: true })).catch(() => {});
    }
  }

  private takersOf(blockId: string): StreamSub[] {
    return Array.from(this.subs.values()).filter(
      (s) => s.blockId === blockId && s.mode === 'take' && !s.closed
    );
  }

  private async doTake(sub: StreamSub, cols: number, rows: number): Promise<void> {
    if (sub.closed || this.stopping) {
      return;
    }

    const rec = this.require(sub.blockId);

    if (this.takersOf(rec.blockId).length === 0 && !this.preTakeSize.has(rec.blockId)) {
      this.preTakeSize.set(rec.blockId, { cols: rec.raw.cols, rows: rec.raw.rows });
    }

    this.ledger.enter(rec.blockId, String(sub.id), { cols, rows });

    if (sub.mode === 'take' && sub.channel !== null) {
      if (
        sub.cols === cols &&
        sub.rows === rows &&
        rec.raw.cols === cols &&
        rec.raw.rows === rows
      ) {
        return;
      }

      this.rememberSent(rec.blockId, cols, rows);
      sub.cols = cols;
      sub.rows = rows;
      rec.raw.cols = cols;
      rec.raw.rows = rows;
      // hc take channels have resize_notifications=false; notify the client before sending Resize
      // so the terminal emulator switches grid width ahead of the program's SIGWINCH redraw.
      this.safe(() => sub.callbacks.onMeta({ blockId: rec.blockId, cols, rows }));
      this.conn.sendResize(sub.channel, cols, rows);
      this.flush([rec.blockId]);

      return;
    }

    if (sub.channel !== null) {
      this.channels.delete(sub.channel);
      this.conn.releaseChannel(sub.channel);
      sub.channel = null;
      sub.pendingCredit = 0;
    }

    let res: HcAttachResult;

    try {
      const releaseSlot = this.reserveChannelSlot();

      this.rememberSent(rec.blockId, cols, rows);

      try {
        res = await this.conn.terminalAttach({
          terminal: rec.addr,
          cols,
          rows,
          observe: false,
          resize_notifications: false,
          history: 0,
        });
      } finally {
        releaseSlot();
      }
    } catch (error) {
      this.ledger.leave(rec.blockId, String(sub.id));

      if (this.takersOf(rec.blockId).length === 0) {
        this.sentSizes.delete(rec.blockId);
        this.preTakeSize.delete(rec.blockId);
      }

      if (!sub.closed && !this.stopping && !sub.headless && this.conn.isLive) {
        void this.attachObserve(sub).catch(() => {});
      }

      throw error;
    }

    if (sub.closed || this.stopping || this.records.get(sub.blockId) !== rec) {
      this.conn.releaseChannel(res.channel);
      this.ledger.leave(rec.blockId, String(sub.id));

      if (this.takersOf(rec.blockId).length === 0) {
        this.sentSizes.delete(rec.blockId);
        this.preTakeSize.delete(rec.blockId);
      }

      return;
    }

    const priorDesktop = this.preTakeSize.get(rec.blockId);

    this.adoptAttachSize(rec, res);
    const attachCols = rec.raw.cols;
    const attachRows = rec.raw.rows;

    // Only remember a clamped attach size when it differs from the desktop's pre-take size;
    // recording the desktop's own size would mask it when Sheprd regains focus and resizes back.
    if (!priorDesktop || attachCols !== priorDesktop.cols || attachRows !== priorDesktop.rows) {
      this.rememberSent(rec.blockId, attachCols, attachRows);
    }

    this.rememberSent(rec.blockId, cols, rows);
    sub.mode = 'take';
    sub.releasing = false;
    sub.channel = res.channel;
    sub.cols = attachCols;
    sub.rows = attachRows;
    sub.hasResizeNotifications = Boolean(res.resize_notifications);
    this.channels.set(res.channel, sub);
    rec.ownerClientId = HERDR_SELF_OWNER;
    // Match terminal_ready strictly to the dimensions of the queued first-paint snapshot.
    this.emitReady(sub, rec, {
      altScreen: isAltScreenAttach(res),
      historyLines: 0,
      hasMoreHistory: false,
    });
    this.conn.claimChannel(res.channel, this.channelHandler(sub, res.channel, 'take'));

    // Bail if claiming synchronously replayed a foreign resize or dropped the sink.
    if (sub.closed || sub.releasing || sub.channel !== res.channel) {
      return;
    }

    this.conn.sendFocus(res.channel, true);

    if (attachCols !== cols || attachRows !== rows) {
      sub.cols = cols;
      sub.rows = rows;
      rec.raw.cols = cols;
      rec.raw.rows = rows;
      this.safe(() => sub.callbacks.onMeta({ blockId: rec.blockId, cols, rows }));
      this.conn.sendResize(res.channel, cols, rows);
    }

    this.flush([rec.blockId]);
  }

  private async doRelease(sub: StreamSub, opts: { foreign?: boolean } = {}): Promise<void> {
    if (sub.mode !== 'take') {
      return;
    }

    const rec = this.records.get(sub.blockId);
    const channel = sub.channel;
    const otherTakers = this.takersOf(sub.blockId).filter((s) => s !== sub);
    const savedDesktop = this.preTakeSize.get(sub.blockId);

    if (channel !== null) {
      // Restore the desktop's pre-take dimensions when releasing voluntarily so Sheprd/Herdr
      // panes are not left stranded at this client's width.
      if (
        !opts.foreign &&
        otherTakers.length === 0 &&
        savedDesktop &&
        rec &&
        (rec.raw.cols !== savedDesktop.cols || rec.raw.rows !== savedDesktop.rows)
      ) {
        this.rememberSent(sub.blockId, savedDesktop.cols, savedDesktop.rows);
        rec.raw.cols = savedDesktop.cols;
        rec.raw.rows = savedDesktop.rows;
        this.safe(() => this.conn.sendResize(channel, savedDesktop.cols, savedDesktop.rows));
      }

      this.safe(() => this.conn.sendFocus(channel, false));
      this.channels.delete(channel);
      this.conn.releaseChannel(channel);
    }

    sub.channel = null;
    sub.pendingCredit = 0;
    sub.mode = 'observe';
    sub.releasing = false;

    const { fallbackSize } = this.ledger.leave(sub.blockId, String(sub.id));
    const remaining = this.takersOf(sub.blockId);

    if (opts.foreign) {
      for (const other of remaining) {
        if (other !== sub) {
          void this.enqueue(other, () => this.doRelease(other, { foreign: true })).catch(() => {});
        }
      }
    } else if (fallbackSize && remaining.length > 0) {
      // Leaving restores the next-newest taker's size.
      const next = remaining[remaining.length - 1]!;

      void this.enqueue(next, () => this.doTake(next, fallbackSize.cols, fallbackSize.rows)).catch(
        () => {}
      );
    }

    if (opts.foreign || remaining.length === 0) {
      this.sentSizes.delete(sub.blockId);
      this.preTakeSize.delete(sub.blockId);
    }

    if (rec && (opts.foreign || remaining.length === 0)) {
      rec.ownerClientId = HERDR_DESKTOP_OWNER;
      this.flush([rec.blockId]);
    }

    if (sub.headless) {
      sub.closed = true;
      this.subs.delete(sub.id);

      return;
    }

    if (!sub.closed && !this.stopping && rec) {
      await this.attachObserve(sub);
    }
  }

  private closeSub(sub: StreamSub): void {
    if (!this.subs.has(sub.id)) {
      return;
    }

    sub.closed = true;
    this.subs.delete(sub.id);
    sub.drainOff?.();
    sub.drainOff = null;

    void this.enqueue(sub, async () => {
      if (sub.mode === 'take') {
        await this.doRelease(sub);
      }

      if (sub.channel !== null) {
        this.channels.delete(sub.channel);
        this.conn.releaseChannel(sub.channel);
        sub.channel = null;
      }
    }).catch(() => {});
  }

  private reattachAll(): void {
    for (const sub of Array.from(this.subs.values())) {
      if (sub.closed) {
        continue;
      }

      if (sub.headless || !this.records.has(sub.blockId)) {
        if (!sub.headless) {
          this.safe(() => sub.callbacks.onError('Herdr terminal is gone.'));
        }

        this.closeSub(sub);
        continue;
      }

      // Take never resumes implicitly after a reconnect.
      if (sub.mode === 'take') {
        sub.mode = 'observe';
        this.ledger.clearBlock(sub.blockId);

        const rec = this.records.get(sub.blockId)!;

        rec.ownerClientId = HERDR_DESKTOP_OWNER;
        this.markDirty(rec);
      }

      sub.channel = null;
      sub.pendingCredit = 0;
      void this.enqueue(sub, () => this.attachObserve(sub)).catch((error) => {
        this.safe(() => sub.callbacks.onError(this.mapError(error).message));
      });
    }
  }

  async ownBlock(
    blockId: string,
    mode: 'take' | 'release',
    cols?: number,
    rows?: number
  ): Promise<{
    ok: true;
    blockId: string;
    owned: boolean;
    ownerClientId: string | null;
    cols: number;
    rows: number;
  }> {
    const rec = this.require(blockId);

    this.requireLive();

    if (mode === 'take') {
      const c = clampDim(cols, rec.raw.cols, 500);
      const r = clampDim(rows, rec.raw.rows, 200);
      const target = this.newestSub(blockId) ?? this.headlessSub(rec);

      try {
        await this.enqueue(target, () => this.doTake(target, c, r));
      } catch (error) {
        throw this.mapError(error);
      }

      return { ok: true, blockId, owned: true, ownerClientId: HERDR_SELF_OWNER, cols: c, rows: r };
    }

    for (const taker of this.takersOf(blockId)) {
      await this.enqueue(taker, () => this.doRelease(taker)).catch(() => {});
    }

    return {
      ok: true,
      blockId,
      owned: false,
      ownerClientId: rec.ownerClientId,
      cols: rec.raw.cols,
      rows: rec.raw.rows,
    };
  }

  private newestSub(blockId: string): StreamSub | null {
    let newest: StreamSub | null = null;

    for (const sub of this.subs.values()) {
      if (sub.blockId === blockId && !sub.closed && (!newest || sub.id > newest.id)) {
        newest = sub;
      }
    }

    return newest;
  }

  /** An HTTP take with no live viewer holds the size on a channel whose bytes are discarded. */
  private headlessSub(rec: HerdrRecord): StreamSub {
    const sub: StreamSub = {
      id: this.nextSubId++,
      clientKey: 'http-own',
      blockId: rec.blockId,
      callbacks: { onReady() {}, onData() {}, onMeta() {}, onError() {} },
      sink: null,
      mode: 'observe',
      channel: null,
      history: 0,
      cols: rec.raw.cols,
      rows: rec.raw.rows,
      chain: Promise.resolve(),
      closed: false,
      headless: true,
      releasing: false,
      hasResizeNotifications: false,
      pendingCredit: 0,
      drainOff: null,
      tracker: new ModeTracker(),
    };

    this.subs.set(sub.id, sub);

    return sub;
  }

  async resizeBlock(
    blockId: string,
    cols: number,
    rows: number
  ): Promise<{ ok: true; blockId: string; cols: number; rows: number }> {
    this.require(blockId);

    const takers = this.takersOf(blockId);

    if (takers.length === 0) {
      throw new BridgeError('conflict', 'Herdr panes resize only after an explicit take.', {
        details: { backend: 'herdr' },
      });
    }

    const c = clampDim(cols, 120, 500);
    const r = clampDim(rows, 36, 200);
    const taker = takers[takers.length - 1]!;

    await this.enqueue(taker, () => this.doTake(taker, c, r));

    return { ok: true, blockId, cols: c, rows: r };
  }

  // ---- Screen, draft capture, input (H12) ----

  /** Transient observe attach at `history: 0`: SGR-faithful first paint for the draft check. */
  captureFirstPaint(rec: HerdrRecord): Promise<string | null> {
    const cached = this.paintCache.get(rec.blockId);
    const cacheMs = this.opts.captureCacheMs ?? 250;

    if (cached && Date.now() - cached.at < cacheMs) {
      return Promise.resolve(cached.vt);
    }

    const running = this.paintInFlight.get(rec.blockId);

    if (running) {
      return running;
    }

    const run = this.doCapture(rec)
      .catch(() => null)
      .finally(() => {
        this.paintInFlight.delete(rec.blockId);
      });

    this.paintInFlight.set(rec.blockId, run);

    return run;
  }

  private async doCapture(rec: HerdrRecord): Promise<string | null> {
    if (!this.conn.isLive) {
      return null;
    }

    const idleMs = this.opts.captureIdleMs ?? 15;
    const capMs = this.opts.captureCapMs ?? 80;
    const res = await this.conn.terminalAttach({
      terminal: rec.addr,
      cols: rec.raw.cols,
      rows: rec.raw.rows,
      observe: true,
      resize_notifications: true,
      history: 0,
    });
    const chunks: Uint8Array[] = [];
    let total = 0;

    await new Promise<void>((resolve) => {
      let idleTimer: ReturnType<typeof setTimeout> | null = null;
      const capTimer = setTimeout(finish, capMs);

      function finish(): void {
        clearTimeout(capTimer);

        if (idleTimer) {
          clearTimeout(idleTimer);
        }

        resolve();
      }

      this.conn.claimChannel(res.channel, {
        mode: 'observe',
        onFrames: (frames) => {
          for (const frame of frames) {
            if (frame.kind === FrameKind.Data && frame.payload.byteLength > 0) {
              chunks.push(frame.payload.slice());
              total += frame.payload.byteLength;
              this.conn.sendCredit(res.channel, frame.payload.byteLength);
            }
          }

          if (idleTimer) {
            clearTimeout(idleTimer);
          }

          idleTimer = setTimeout(finish, idleMs);
        },
        onClose: finish,
      });
    });

    this.conn.releaseChannel(res.channel);

    if (total === 0) {
      return null;
    }

    const bytes = concatBytes(chunks, total);
    const tracker = new ModeTracker();

    tracker.push(bytes);

    if (tracker.mode2004 !== null || tracker.altScreen !== null) {
      this.onModesChanged(rec, tracker);
    }

    const vt = Buffer.from(bytes.buffer, bytes.byteOffset, bytes.byteLength).toString('utf8');

    this.paintCache.set(rec.blockId, { at: Date.now(), vt });

    return vt;
  }

  private invalidatePaint(blockId: string): void {
    this.paintCache.delete(blockId);
  }

  async getScreen(
    blockId: string,
    opts?: { format?: 'vt' | 'text'; lines?: number; unwrap?: boolean }
  ): Promise<ScreenResponse> {
    const rec = this.require(blockId);

    this.requireLive();

    const format = opts?.format === 'text' ? 'text' : 'vt';
    let content = '';

    try {
      if (format === 'vt') {
        content = (await this.captureFirstPaint(rec)) ?? '';
      }

      if (content === '') {
        content = (await this.conn.terminalRead(rec.addr)).text ?? '';
      }
    } catch (error) {
      throw this.mapError(error);
    }

    rec.snapshotSeq += 1;

    return {
      ok: true,
      blockId,
      format,
      cols: rec.raw.cols,
      rows: rec.raw.rows,
      cursorX: 0,
      cursorY: 0,
      cursorVisible: true,
      mode2004: rec.mode2004,
      altScreen: rec.altScreen,
      ownerClientId: rec.ownerClientId,
      snapshotSeq: rec.snapshotSeq,
      content,
    };
  }

  /** Per-terminal promise chain so guest keystrokes and sends land in order. */
  private chainInput<T>(blockId: string, fn: () => Promise<T>): Promise<T> {
    const prev = this.inputChains.get(blockId) ?? Promise.resolve();
    const run = prev.then(fn, fn);
    const settled = run.then(
      () => undefined,
      () => undefined
    );

    this.inputChains.set(blockId, settled);
    void settled.then(() => {
      if (this.inputChains.get(blockId) === settled) {
        this.inputChains.delete(blockId);
      }
    });

    return run;
  }

  async sendToBlock(blockId: string, req: SendRequest): Promise<SendResponse> {
    const rec = this.require(blockId);

    if (typeof req.text !== 'string') {
      throw new BridgeError('invalid_request', 'text must be a string.');
    }

    assertSendPayloadSize(req.text);

    const submit = req.submit !== false;
    const claim = this.store.checkIdempotency<SendResponse>('send', req.idempotencyKey, {
      blockId,
      text: req.text,
      submit,
      flattenNewlines: Boolean(req.flattenNewlines),
      allowUnsafeNewlines: Boolean(req.allowUnsafeNewlines),
    });

    if (claim.hit) {
      return { ...claim.response, status: 'deduped' };
    }

    if (mapHerdrState(rec.raw) === 'blocked') {
      throw new BridgeError(
        'agent_blocked',
        'Pane is blocked on a prompt; answer via /prompt/answer instead of blind send.'
      );
    }

    this.requireLive();

    const t0 = performance.now();
    let paint: string | null = null;
    let mode2004 = this.liveMode2004(rec);

    if (/[\r\n]/.test(req.text) && mode2004 === null) {
      paint = await this.captureFirstPaint(rec);
      mode2004 = this.liveMode2004(rec);
    }

    const payload = prepareSendPayload(req.text, mode2004 ?? false, {
      flattenNewlines: req.flattenNewlines,
      allowUnsafeNewlines: req.allowUnsafeNewlines,
    });
    let draftCheckMs = 0;

    if (!req.forceWhileTyping) {
      paint = paint ?? (await this.captureFirstPaint(rec));
      draftCheckMs = Math.round(performance.now() - t0);

      if (paint !== null) {
        const draft = inspectDraftColorAware(paint);

        if (draft.busy) {
          throw new BridgeError('input_busy', 'Someone appears to be typing in this pane.', {
            details: { draftPreview: draft.draftPreview ?? '', backend: 'herdr' },
          });
        }
      }
    }

    await this.chainInput(blockId, async () => {
      this.invalidatePaint(blockId);

      if (submit) {
        // Without `force`, core waits out a person's unfinished draft itself.
        await this.conn
          .terminalSend(rec.addr, payload, { timeoutMs: this.opts.sendTimeoutMs ?? 4_000 })
          .catch((error) => {
            throw this.mapSendError(error);
          });
      } else {
        await this.writeKeysOrData(rec, payload, textToSafeHcKeys(payload));
      }
    });

    const response: SendResponse = {
      ok: true,
      blockId,
      idempotencyKey: req.idempotencyKey,
      status: 'sent',
      bytesWritten: Buffer.byteLength(payload, 'utf8'),
      mode2004: mode2004 ?? false,
      draftCheckMs,
      sentAt: new Date().toISOString(),
    };

    this.store.saveIdempotency('send', req.idempotencyKey, claim.digest, response);

    return response;
  }

  /** DEC 2004 from a live channel's byte tracker, else what the last capture saw. */
  private liveMode2004(rec: HerdrRecord): boolean | null {
    for (const sub of this.subs.values()) {
      if (sub.blockId === rec.blockId && sub.channel !== null && sub.tracker.mode2004 !== null) {
        return sub.tracker.mode2004;
      }
    }

    return this.paintCache.has(rec.blockId) ? rec.mode2004 : null;
  }

  /**
   * Sends input through the active take channel when held. While observing, lossless lower-ASCII
   * and named navigation keys use `terminal.keys`; shifted punctuation, uppercase, UTF-8, and
   * unmapped key chords ride a short-lived same-size raw attach (`resumed: true`) so `hc keys`
   * neither rejects them (`unknown key`) nor strips Shift, and the desktop grid is never resized.
   */
  private async writeKeysOrData(
    rec: HerdrRecord,
    raw: string | Uint8Array,
    safeKeys: string[] | null
  ): Promise<void> {
    const taker = this.takersOf(rec.blockId).find((s) => s.channel !== null);
    const toBytes = () => (typeof raw === 'string' ? new TextEncoder().encode(raw) : raw);

    if (taker && taker.channel !== null) {
      this.conn.sendData(taker.channel, toBytes());

      return;
    }

    if (safeKeys !== null) {
      if (safeKeys.length === 0) {
        return;
      }

      await this.conn.terminalKeys(rec.addr, safeKeys).catch((error) => {
        throw this.mapError(error);
      });

      return;
    }

    await this.writeViaEphemeralAttach(rec, toBytes());
  }

  private async writeViaEphemeralAttach(rec: HerdrRecord, bytes: Uint8Array): Promise<void> {
    if (bytes.byteLength === 0) {
      return;
    }

    const cols = Math.max(1, Number(rec.raw.cols) || 120);
    const rows = Math.max(1, Number(rec.raw.rows) || 40);
    const attached = await this.conn
      .terminalAttach({
        terminal: rec.addr,
        cols,
        rows,
        observe: false,
        resize_notifications: false,
        history: 0,
        resumed: true,
      })
      .catch((error) => {
        throw this.mapError(error);
      });

    this.conn.claimChannel(attached.channel, { onFrames: () => {}, onClosed: () => {} });

    try {
      this.conn.sendData(attached.channel, bytes);
    } finally {
      this.conn.releaseChannel(attached.channel);
    }
  }

  async sendKey(
    blockId: string,
    rawKey: string,
    idempotencyKey?: string
  ): Promise<{ ok: true; blockId: string; key: string; bytesWritten: number }> {
    const rec = this.require(blockId);
    const key = assertAllowedNamedKey(rawKey);

    const run = async () => {
      this.requireLive();
      await this.chainInput(blockId, async () => {
        this.invalidatePaint(blockId);
        await this.conn.terminalKeys(rec.addr, [HERDR_KEY_MAP[key]]).catch((error) => {
          throw this.mapError(error);
        });
      });

      return { ok: true as const, blockId, key, bytesWritten: 1 };
    };

    if (!idempotencyKey) {
      return run();
    }

    const claim = this.store.checkIdempotency<{
      ok: true;
      blockId: string;
      key: string;
      bytesWritten: number;
    }>('key', idempotencyKey, { blockId, key });

    if (claim.hit) {
      return claim.response;
    }

    const flightKey = `key:${idempotencyKey}`;

    if (this.inFlightIdempotency.has(flightKey)) {
      throw new BridgeError('conflict', 'Key command with this idempotencyKey is already running.');
    }

    this.inFlightIdempotency.add(flightKey);

    try {
      const out = await run();

      this.store.saveIdempotency('key', idempotencyKey, claim.digest, out);

      return out;
    } finally {
      this.inFlightIdempotency.delete(flightKey);
    }
  }

  /** Guest typing. `bytes` carries input that is not valid UTF-8 (`bytesB64` on the wire). */
  async sendRawTerminalInput(blockId: string, data: string, bytes?: Uint8Array): Promise<void> {
    const rec = this.require(blockId);
    const size = bytes ? bytes.byteLength : Buffer.byteLength(data, 'utf8');

    if (size > MAX_RAW_INPUT_BYTES) {
      throw new BridgeError('payload_too_large', 'Raw terminal input exceeds 4 KiB limit.');
    }

    this.requireLive();

    const text = bytes ? Buffer.from(bytes).toString('utf8') : data;
    const isValidUtf8 = !bytes || !text.includes('\ufffd');

    await this.chainInput(blockId, async () => {
      const hasTaker = this.takersOf(rec.blockId).some((s) => s.channel !== null);
      const effectiveText = !hasTaker && isValidUtf8 ? stripObserveNoise(text) : text;

      if (!hasTaker && isValidUtf8 && effectiveText.length === 0) {
        return;
      }

      const raw =
        !hasTaker && isValidUtf8 && effectiveText !== text ? effectiveText : (bytes ?? data);

      this.invalidatePaint(blockId);

      // A person's typing always travels as attach data, never `terminal.keys`. Core treats
      // attach data as a person's draft and holds `terminal.keys` back about 3 s after it, so
      // mixing the two froze typing after every capital letter; `terminal.keys` also spaces its
      // keys about 31 ms apart. Measured 2026-12-11 against hc 0.1.23.
      await this.writeKeysOrData(rec, raw, null);
    });
  }

  async answerPrompt(blockId: string, req: PromptAnswerRequest): Promise<PromptAnswerResponse> {
    const rec = this.require(blockId);
    const claim = this.store.checkIdempotency<PromptAnswerResponse>('prompt', req.idempotencyKey, {
      blockId,
      promptId: req.promptId,
      optionId: req.optionId,
      fingerprint: req.fingerprint,
      confirmed: Boolean(req.confirmed),
      customText: req.customText ?? null,
    });

    if (claim.hit) {
      return { ...claim.response, status: 'deduped' };
    }

    const detected = this.prompts.get(blockId);

    if (!detected) {
      throw new BridgeError('not_found', 'No active prompt on this block.');
    }

    this.requireLive();

    const flightKey = `prompt:${req.idempotencyKey}`;

    if (this.inFlightIdempotency.has(flightKey)) {
      throw new BridgeError(
        'conflict',
        'Prompt answer with this idempotencyKey is already running.'
      );
    }

    this.inFlightIdempotency.add(flightKey);

    try {
      const result = await this.chainInput(blockId, () =>
        verifyAndAnswerPrompt({
          prompt: detected.card,
          promptId: req.promptId,
          optionId: req.optionId,
          fingerprint: req.fingerprint,
          confirmed: req.confirmed,
          customText: req.customText,
          readCurrentFingerprint: async () => {
            const state = mapHerdrState(rec.raw);

            if (state !== 'blocked') {
              return null;
            }

            const res = await this.conn.terminalRead(rec.addr);
            const afterState = mapHerdrState(rec.raw);

            if (afterState !== 'blocked') {
              return null;
            }

            const recheck = detectPromptFromScreen(
              blockId,
              res.text ?? '',
              afterState,
              mapBlockedKind(rec.raw, afterState),
              detected.card
            );

            return recheck?.card.fingerprint ?? null;
          },
          sendAnswer: async (option, customText) => {
            const out = promptAnswerParts(detected, option, customText);

            if (!out) {
              throw new BridgeError('not_found', `No key mapping for option ${option.optionId}`);
            }

            for (const part of out) {
              const p = part as { key?: string; text?: string; paste?: string };

              if (typeof p.key === 'string') {
                await this.conn.terminalKeys(rec.addr, [HERDR_KEY_MAP[p.key as NamedKey] ?? p.key]);
              } else {
                const chunk = typeof p.text === 'string' ? p.text : (p.paste ?? '');

                if (chunk.length > 0) {
                  await this.writeKeysOrData(rec, chunk, textToSafeHcKeys(chunk));
                }
              }
            }
          },
        })
      );

      const response: PromptAnswerResponse = {
        ok: true,
        blockId,
        promptId: req.promptId,
        optionId: req.optionId,
        status: 'accepted',
        verified: result.verified,
        waitMs: result.waitMs,
      };

      this.store.saveIdempotency('prompt', req.idempotencyKey, claim.digest, response);

      return response;
    } finally {
      this.inFlightIdempotency.delete(flightKey);
      // Answered or refused, the menu has likely moved: show the phone what is there now.
      void this.readPrompt(rec);
    }
  }

  // ---- Lifecycle verbs ----

  /** Spawns a new Herdr terminal inheriting cwd and remote host from an existing Herdr space. */
  createWindow(
    sessionId: string,
    req: {
      label?: string;
      cwd?: string;
      preset?: AgentKind;
      idempotencyKey?: string;
      size?: LaunchSizeInput;
    }
  ): Promise<CreateResult> {
    let matched: HerdrRecord | null = null;

    for (const rec of this.records.values()) {
      if (rec.sessionId !== sessionId) {
        continue;
      }

      if (!matched || (matched.raw.state !== 'live' && rec.raw.state === 'live')) {
        matched = rec;
      }
    }

    const fleetPrefix = 'herdr-space:~fleet~';
    const machine =
      matched?.machine ??
      (sessionId.startsWith(fleetPrefix)
        ? sessionId.slice(fleetPrefix.length) || undefined
        : undefined);

    if (!matched && !machine && sessionId !== 'herdr-space:~loose') {
      throw new BridgeError('not_found', `Unknown Herdr sessionId: ${sessionId}`);
    }

    const inheritedCwd = matched?.raw.cwd?.trim() || undefined;

    return this.createSession({
      ...req,
      cwd: req.cwd ?? inheritedCwd,
      ...(machine ? { machine } : {}),
    });
  }

  async createSession(req: {
    label?: string;
    cwd?: string;
    preset?: AgentKind;
    idempotencyKey?: string;
    size?: LaunchSizeInput;
    machine?: string;
  }): Promise<CreateResult> {
    const machine = req.machine?.trim() || null;

    if (machine !== null && splitHerdrAddr(`${machine}/t0`) === null) {
      throw new BridgeError('invalid_request', 'machine must be a plain Herdr machine name.');
    }

    // A remote folder cannot be stat'ed here.
    const cwd = validateLaunchCwd(req.cwd, { skipStat: machine !== null });
    const presetKey = req.preset ?? 'shell';
    const argv = Object.hasOwn(PRESET_ARGV, presetKey) ? PRESET_ARGV[presetKey] : PRESET_ARGV.shell;
    const payload = {
      label: req.label ?? null,
      cwd: cwd ?? null,
      preset: req.preset ?? null,
      machine,
    };
    const claim = req.idempotencyKey
      ? this.store.checkIdempotency<CreateResult>('create_session', req.idempotencyKey, payload)
      : null;

    if (claim?.hit) {
      return { ...claim.response, replayed: true };
    }

    this.requireLive();

    const flightKey = req.idempotencyKey ? `create_session:${req.idempotencyKey}` : null;

    if (flightKey && this.inFlightIdempotency.has(flightKey)) {
      throw new BridgeError('conflict', 'Session creation with this idempotencyKey is in flight.');
    }

    if (flightKey) {
      this.inFlightIdempotency.add(flightKey);
    }

    try {
      return await this.chainInput('__create__', async () => {
        let addr: string | null = null;
        const waitCreated = this.waitForCreated(3_000);

        if (machine === null && this.herdrApp) {
          let tabRes: unknown = null;
          let tabTimedOut = false;

          try {
            tabRes = await this.herdrApp.doVerb('tab.new', {
              ...(req.label ? { name: req.label } : {}),
              ...(cwd ? { folder: cwd } : {}),
              ...(argv ? { argv } : {}),
              focus: false,
            });
          } catch (error) {
            const msg = error instanceof Error ? error.message : String(error);

            if (/timed?\s*out/i.test(msg)) {
              tabTimedOut = true;
            }
          }

          if (tabRes || tabTimedOut) {
            addr = (tabRes ? findTerminalAddr(tabRes) : null) ?? (await waitCreated)?.addr ?? null;

            // Avoid spawning a duplicate via terminal.run when tab.new may already have fired.
            if (addr === null) {
              throw new BridgeError(
                'rex_unavailable',
                tabTimedOut
                  ? 'Herdr tab.new timed out before reporting its terminal.'
                  : 'Herdr made the tab but never reported its terminal.',
                {
                  details: {
                    backend: 'herdr',
                    reason: tabTimedOut ? 'tab_new_timeout' : 'tab_new_unreported',
                  },
                }
              );
            }
          }
        }

        if (addr === null) {
          const params: Record<string, unknown> = {};

          if (argv) {
            params.argv = argv;
          }

          if (cwd) {
            params.cwd = cwd;
          }

          if (req.label) {
            params.name = req.label;
          }

          if (machine) {
            params.on = machine;
          }

          const res = await this.conn.terminalRun(params).catch((error) => {
            throw this.mapError(error);
          });

          addr = typeof res.address === 'string' ? res.address : null;

          if (addr && machine && !addr.includes('/')) {
            addr = `${machine}/${addr}`;
          }
        }

        const blockId = addr ? encodeHerdrBlockId(addr) : null;

        if (!addr || !blockId) {
          throw new BridgeError('rex_unavailable', 'Herdr did not report the new terminal.', {
            details: { backend: 'herdr' },
          });
        }

        const rec = this.records.get(blockId) ?? (await this.waitForRecord(blockId, 2_000));
        const out: CreateResult = {
          ok: true,
          sessionId: rec?.sessionId ?? encodeHerdrSessionId(null, machine)!,
          windowId: rec?.windowId ?? encodeHerdrWindowId(null, addr)!,
          blockId,
        };

        if (claim && req.idempotencyKey) {
          this.store.saveIdempotency('create_session', req.idempotencyKey, claim.digest, out);
        }

        return out;
      });
    } finally {
      if (flightKey) {
        this.inFlightIdempotency.delete(flightKey);
      }
    }
  }

  private waitForCreated(timeoutMs: number): Promise<HerdrRecord | null> {
    return new Promise((resolve) => {
      const timer = setTimeout(() => {
        this.createdWaiters = this.createdWaiters.filter((w) => w !== waiter);
        resolve(null);
      }, timeoutMs);

      const waiter = (rec: HerdrRecord) => {
        clearTimeout(timer);
        resolve(rec);
      };

      timer.unref?.();
      this.createdWaiters.push(waiter);
    });
  }

  private async waitForRecord(blockId: string, timeoutMs: number): Promise<HerdrRecord | null> {
    const deadline = Date.now() + timeoutMs;

    while (Date.now() < deadline) {
      const rec = this.records.get(blockId);

      if (rec) {
        return rec;
      }

      await Bun.sleep(25);
    }

    return null;
  }

  async closeBlock(
    blockId: string,
    confirmed?: boolean
  ): Promise<{ ok: true; blockId: string; emptySessionRemaining: boolean }> {
    const rec = this.require(blockId);
    const state = mapHerdrState(rec.raw);

    if ((state === 'working' || state === 'blocked') && !confirmed) {
      throw new BridgeError('confirm_required', 'Pane is active; confirm to close it.', {
        details: { backend: 'herdr', state },
      });
    }

    this.requireLive();
    await this.conn.terminalKill(rec.addr).catch((error) => {
      throw this.mapError(error);
    });

    return { ok: true, blockId, emptySessionRemaining: false };
  }

  renameBlock(blockId: string, label: string): { ok: true; blockId: string; label: string } {
    const rec = this.require(blockId);

    // Local display name only: rex-bridge never writes herdr.* labels in core.
    rec.customName = label.trim() || null;
    this.flush([blockId]);

    return { ok: true, blockId, label };
  }

  /** `herdr-app do pane.focus {terminal}` (fallback `agent.focus`), argv only. */
  async focusMac(blockId: string): Promise<{ ok: true; blockId: string; clientId: string }> {
    const rec = this.require(blockId);

    if (!this.herdrApp) {
      throw new BridgeError('rex_unavailable', 'herdr-app is not available.', {
        details: { backend: 'herdr' },
      });
    }

    try {
      await this.herdrApp.doVerb('pane.focus', { terminal: rec.addr });
    } catch {
      await this.herdrApp.doVerb('agent.focus', { terminal: rec.addr });
    }

    this.setFocused(blockId);

    return { ok: true, blockId, clientId: 'herdr-app' };
  }

  firstBlockOf(match: (rec: HerdrRecord) => boolean): HerdrRecord | null {
    for (const rec of this.sortedRecords()) {
      if (match(rec)) {
        return rec;
      }
    }

    return null;
  }

  // ---- Files ----

  /** Only a running terminal has a file store in core. */
  checkFileTarget(blockId: string): void {
    const rec = this.require(blockId);

    if (rec.raw.state !== 'live') {
      throw new BridgeError('conflict', 'This terminal has exited and cannot take a file.', {
        details: { backend: 'herdr', reason: 'finished' },
      });
    }
  }

  /**
   * `hc put`: core copies the file beside the terminal, on the terminal's own machine, and
   * picks the final name. Its store is removed with the terminal, so nothing piles up here.
   */
  async putFile(blockId: string, upload: StagedUpload): Promise<UploadedFile> {
    this.checkFileTarget(blockId);

    const rec = this.require(blockId);
    const res = await this.opts.pool.run({
      argv: [this.opts.hcBin, 'put', '--json', '--', rec.addr, upload.path],
      timeoutMs: HC_PUT_TIMEOUT_MS,
      maxStdoutBytes: 16 * 1024,
    });
    const landed = res.ok ? parseHcPut(res.stdout) : null;

    if (!landed) {
      let reason = 'failed';

      if (res.timedOut) {
        reason = 'timeout';
      } else if (res.spawnError === 'ENOENT') {
        reason = 'hc_missing';
      }

      throw new BridgeError('rex_unavailable', 'Herdr could not store the file.', {
        details: { backend: 'herdr', reason },
      });
    }

    return {
      ok: true,
      blockId,
      name: basename(landed.path),
      bytes: landed.bytes,
      path: landed.path,
    };
  }

  // ---- Errors ----

  private mapSendError(error: unknown): BridgeError {
    if (error instanceof HcRpcError && error.kind === 'timeout') {
      return new BridgeError('input_busy', 'Herdr is still waiting on an unfinished draft.', {
        details: { backend: 'herdr' },
      });
    }

    if (error instanceof HcRpcError && error.kind === 'blocked') {
      return new BridgeError('agent_blocked', 'Terminal is waiting on a prompt.');
    }

    return this.mapError(error);
  }

  mapError(error: unknown): BridgeError {
    if (error instanceof BridgeError) {
      return error;
    }

    if (error instanceof HcProtocolError) {
      return new BridgeError('conflict', error.message, { details: { backend: 'herdr' } });
    }

    if (error instanceof HcRpcError) {
      if (error.kind === 'not_found' || error.kind === 'finished') {
        return new BridgeError('not_found', redactSecrets(error.message).slice(0, 200), {
          details: { backend: 'herdr' },
        });
      }

      if (error.kind === 'unavailable' || error.kind === 'timeout') {
        return new BridgeError('rex_unavailable', redactSecrets(error.message).slice(0, 200), {
          details: { backend: 'herdr', reason: error.kind },
        });
      }

      return new BridgeError('conflict', redactSecrets(error.message).slice(0, 200), {
        details: { backend: 'herdr', reason: error.kind ?? 'rpc' },
      });
    }

    return new BridgeError('rex_unavailable', 'Herdr request failed.', {
      details: { backend: 'herdr' },
    });
  }

  private safe(fn: () => void): void {
    try {
      fn();
    } catch {
      // Isolate subscriber callback failures.
    }
  }
}

function findTerminalAddr(res: Record<string, unknown>): string | null {
  for (const key of ['terminal', 'agent', 'address']) {
    const value = res[key];

    if (typeof value === 'string' && value !== '') {
      return value;
    }
  }

  return null;
}
