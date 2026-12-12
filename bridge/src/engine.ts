// BridgeEngine interface and LiveBridgeEngine backed by persistent Rex rev-37 control + data WS.

import { assertAllowedAction, filterActions, intersectLiveActions } from './actions.ts';
import type { BridgeConfig } from './config.ts';
import { GitCache } from './git.ts';
import {
  assertAllowedNamedKey,
  assertSendPayloadSize,
  buildAtomicSendParts,
  detectPromptFromScreen,
  promptAnswerParts,
  inspectDraftColorAware,
  namedKeyToRexParts,
  prepareSendPayload,
  verifyAndAnswerPrompt,
  type DetectedPrompt,
} from './guard.ts';
import {
  RexClient,
  RexRpcError,
  collectBootstrapSessionIds,
  collectBootstrapViews,
  unwrapSessionView,
  type RexEventEnvelope,
  type RexSessionView,
} from './rex-client.ts';
import { RexTerminalStream, type RexApcMessage } from './rex-data.ts';
import {
  buildPresetLaunchOptions,
  presetToTerminalOptions,
  type LaunchSizeInput,
} from './presets.ts';
import {
  DEFAULT_UNDOABLE_FOR_SECS,
  type CreateResult,
  type LifecycleEngine,
} from './routes-lifecycle.ts';
import { searchRoster } from './search.ts';
import {
  computeCounts,
  extractLayerBlocks,
  isTerminalFlavor,
  normalizeProgramStatus,
  normalizeSessionGroup,
  sortBlocksPulse,
  type RawOscRecord,
} from './status.ts';
import { BridgeStore } from './store.ts';
import { LocalTranscriber } from './transcribe.ts';
import {
  DEFAULT_SEARCH_MAX_BYTES,
  DEFAULT_SEARCH_MAX_HITS,
  DEFAULT_SEARCH_MAX_MS,
  readTranscriptPage,
  resolveTranscriptForBlock,
  searchTranscriptFiles,
  watchTranscriptFile,
  type ResolvedTranscript,
  type TranscriptSearchSource,
} from './transcripts.ts';
import type {
  ActionsResponse,
  AgentKind,
  BlockDetail,
  BlockMeta,
  BlockSummary,
  BridgeBroadcastEvent,
  DictateResponse,
  DiffResponse,
  HealthResponse,
  ListeningPort,
  OscStatusRecord,
  ProcessInfo,
  ProcessNode,
  PromptAnswerRequest,
  PromptAnswerResponse,
  RexActionItem,
  RosterSearchHit,
  ScreenResponse,
  SearchResponse,
  SendRequest,
  SendResponse,
  SessionGroup,
  StateSnapshot,
  TerminalModes,
  TerminalSize,
  TerminalSubscriptionCallbacks,
  TranscriptPage,
  TranscriptSearchHit,
  VoiceAttachRequest,
  VoiceAttachResponse,
  VoiceCaptionSegment,
  VoiceClaimResponse,
  VoicePlaceState,
  VoiceStopAgentResponse,
  VoiceTokenResponse,
} from './types.ts';
import {
  BRIDGE_VERSION,
  BridgeError,
  PROTOCOL_VERSION,
  REX_API_REVISION,
  redactSecrets,
  stripAnsi,
  truncateLastWords,
} from './types.ts';
import { BosunVoiceProxy, type VoiceAttachTarget, type VoiceTranscriptResponse } from './voice.ts';
import { RevisionClock } from './backend.ts';
import { primeProcessProbes } from './transcripts-agy.ts';

export type BroadcastListener = (event: BridgeBroadcastEvent) => void;

export interface SearchStreamCallbacks {
  onRosterHit?: (hit: RosterSearchHit) => void;
  onTranscriptHit?: (hit: TranscriptSearchHit) => void;
}

export interface BridgeEngine {
  readonly mode: 'live' | 'demo';
  start(): Promise<void>;
  stop(): Promise<void>;
  onEvent(listener: BroadcastListener): () => void;

  getHealth(): Promise<HealthResponse>;
  getState(): StateSnapshot;
  getBlockDetail(blockId: string): Promise<BlockDetail>;
  patchBlockMeta(
    blockId: string,
    patch: { pinned?: boolean; muted?: boolean; unread?: boolean }
  ): Promise<{ blockId: string; meta: BlockMeta }>;
  getTranscript(
    blockId: string,
    opts?: { before?: string | null; limit?: number }
  ): Promise<TranscriptPage>;
  getScreen(
    blockId: string,
    opts?: { format?: 'vt' | 'text'; lines?: number; unwrap?: boolean }
  ): Promise<ScreenResponse>;

  sendToBlock(blockId: string, req: SendRequest): Promise<SendResponse>;
  sendKey(
    blockId: string,
    key: string,
    idempotencyKey?: string
  ): Promise<{ ok: true; blockId: string; key: string; bytesWritten: number }>;
  sendRawTerminalInput(blockId: string, data: string, bytes?: Uint8Array): Promise<void>;
  answerPrompt(blockId: string, req: PromptAnswerRequest): Promise<PromptAnswerResponse>;
  ownBlock(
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
  }>;
  resizeBlock(
    blockId: string,
    cols: number,
    rows: number,
    cellWidthPx?: number,
    cellHeightPx?: number
  ): Promise<{ ok: true; blockId: string; cols: number; rows: number }>;

  getDiff(blockId: string): Promise<DiffResponse>;
  focusMac(blockId: string): Promise<{ ok: true; blockId: string; clientId: string }>;
  getActions(query?: string | null): Promise<ActionsResponse>;
  performAction(req: {
    action: string;
    sessionId?: string;
    windowId?: string;
    blockId?: string;
    confirmed?: boolean;
  }): Promise<{ ok: true; action: string; performedAt: string }>;

  createSession(req: {
    label?: string;
    cwd?: string;
    preset?: AgentKind;
    idempotencyKey?: string;
    size?: LaunchSizeInput;
  }): Promise<CreateResult>;
  createWindow(
    sessionId: string,
    req: {
      label?: string;
      cwd?: string;
      preset?: AgentKind;
      idempotencyKey?: string;
      size?: LaunchSizeInput;
    }
  ): Promise<CreateResult>;
  splitBlock(
    blockId: string,
    req: {
      direction: 'right' | 'down';
      cwd?: string;
      preset?: AgentKind;
      idempotencyKey?: string;
      size?: LaunchSizeInput;
    }
  ): Promise<CreateResult>;
  closeBlock(
    blockId: string,
    confirmed?: boolean,
    undoableForSecs?: number
  ): Promise<{
    ok: true;
    blockId: string;
    emptySessionRemaining: boolean;
    undoableForSecs?: number;
  }>;

  search(
    opts: {
      query: string;
      scope?: 'all' | 'roster' | 'transcripts';
      limit?: number;
      signal?: AbortSignal;
    },
    callbacks?: SearchStreamCallbacks
  ): Promise<SearchResponse>;

  subscribeTerminal(
    blockId: string,
    opts: {
      mode: 'watch' | 'fit';
      cols?: number;
      rows?: number;
      replayLines?: number;
      history?: number;
    },
    callbacks: TerminalSubscriptionCallbacks
  ): Promise<() => void>;
  subscribeTranscript(blockId: string): () => void;

  getVoicePlace(): Promise<VoicePlaceState>;
  getVoiceToken(
    device: string | null,
    kind: string | null,
    requestHost?: string | null
  ): Promise<VoiceTokenResponse>;
  claimVoice(): Promise<VoiceClaimResponse>;
  wakeVoice(body?: { audio?: 'keep' }): Promise<VoiceClaimResponse>;
  attachVoice(req: VoiceAttachRequest): Promise<VoiceAttachResponse>;
  stopVoiceAgent(req: { blockId?: string; confirmed?: boolean }): Promise<VoiceStopAgentResponse>;
  getVoiceTranscript(): Promise<VoiceTranscriptResponse>;
  getInitialVoiceCaptions(): VoiceCaptionSegment[];
  dictate(request: Request): Promise<DictateResponse>;
}

interface LiveBlockRecord {
  summary: BlockSummary;
  process: ProcessInfo;
  oscHistory: OscStatusRecord[];
  ports: ListeningPort[];
  modes: TerminalModes;
  size: TerminalSize;
  transcript: ResolvedTranscript | null;
  detectedPrompt: DetectedPrompt | null;
  snapshotSeq: number;
}

export const BRIDGE_CORE_CAPABILITIES: readonly string[] = [
  'rev37-protocol',
  'lifecycle-v1',
  'presets-v1',
  'fit-ledger',
  'fenced-splice',
  'undo-close',
];

export const MAX_SPLICE_HOLD_BYTES = 8 * 1024 * 1024;
const DEFAULT_SPLICE_MAX_ATTEMPTS = 4;
const DEFAULT_SPLICE_QUIET_MS = 10;
const DEFAULT_SPLICE_RETRY_WAIT_MS = 250;
const DEFAULT_SPLICE_SEEK_TIMEOUT_MS = 5_000;
const MIN_SPLICE_FORMAT_LINES = 32;

export interface SpliceTimings {
  maxAttempts?: number;
  quietMs?: number;
  retryWaitMs?: number;
  seekTimeoutMs?: number;
  maxHoldBytes?: number;
  sleepFn?: (ms: number) => Promise<void>;
}

export interface FitDesiredSize {
  cols: number;
  rows: number;
}

interface FitEntry {
  size: FitDesiredSize | null;
  seq: number;
}

/**
 * Per-block multi-client `fit` mode ledger (§2.2).
 * Issues upstream `own_block([blockId], "take")` only on 0 -> 1 transition,
 * resizes to the newest subscriber, and `disown_block([blockId])` only on 1 -> 0.
 */
export class FitLedger {
  private readonly entries = new Map<string, Map<string, FitEntry>>();
  private nextSeq = 1;

  enter(
    blockId: string,
    clientId: string,
    size?: FitDesiredSize | null
  ): { shouldOwn: boolean; desiredSize: FitDesiredSize | null } {
    let map = this.entries.get(blockId);
    const wasEmpty = !map || map.size === 0;

    if (!map) {
      map = new Map<string, FitEntry>();
      this.entries.set(blockId, map);
    }

    const normalized =
      size && size.cols > 0 && size.rows > 0 ? { cols: size.cols, rows: size.rows } : null;

    map.set(clientId, { size: normalized, seq: this.nextSeq });
    this.nextSeq += 1;

    return {
      shouldOwn: wasEmpty,
      desiredSize: normalized,
    };
  }

  update(blockId: string, clientId: string, size: FitDesiredSize): FitDesiredSize {
    let map = this.entries.get(blockId);

    if (!map) {
      map = new Map<string, FitEntry>();
      this.entries.set(blockId, map);
    }

    const normalized = { cols: size.cols, rows: size.rows };

    map.set(clientId, { size: normalized, seq: this.nextSeq });
    this.nextSeq += 1;

    return normalized;
  }

  leave(
    blockId: string,
    clientId: string
  ): { shouldDisown: boolean; fallbackSize: FitDesiredSize | null } {
    const map = this.entries.get(blockId);

    if (!map || !map.has(clientId)) {
      return { shouldDisown: false, fallbackSize: null };
    }

    map.delete(clientId);

    if (map.size === 0) {
      this.entries.delete(blockId);

      return { shouldDisown: true, fallbackSize: null };
    }

    let newest: FitEntry | null = null;

    for (const entry of map.values()) {
      if (entry.size && (!newest || entry.seq > newest.seq)) {
        newest = entry;
      }
    }

    return {
      shouldDisown: false,
      fallbackSize: newest?.size ?? null,
    };
  }

  count(blockId: string): number {
    return this.entries.get(blockId)?.size ?? 0;
  }

  clearBlock(blockId: string): void {
    this.entries.delete(blockId);
  }
}

export type HeldStreamItem =
  | { kind: 'vt'; chunk: Uint8Array; offset: bigint }
  | { kind: 'apc'; apc: RexApcMessage; offset: bigint };

export interface FencedSpliceResult {
  seedContent: string;
  lines: number;
  modes: TerminalModes;
  cols: number;
  rows: number;
  ownerClientId: string | null;
  c0: bigint;
  attempts: number;
  fidelity: 'exact' | 'approximate_alt_screen' | 'approximate_busy';
  foldedExit: { code: number; signal?: string } | null;
  foldedTheme: RexApcMessage | null;
  tail: HeldStreamItem[];
}

function isTooLargeError(error: unknown): boolean {
  if (error instanceof RexRpcError) {
    return error.rexCode === 'too_large' || error.status === 413;
  }

  if (error instanceof BridgeError) {
    return error.code === 'payload_too_large' || error.status === 413;
  }

  return false;
}

function defaultSpliceSleep(ms: number): Promise<void> {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

/**
 * Executes the §1.4 post-`data.connect` fenced seed splice loop (up to 4 attempts).
 * Halves `lines` / `maxBytes` on `too_large`, waits for 10 ms quiet after the `size` fence,
 * folds typed APCs from the dropped prefix (`offset <= c0`), and returns held items `> c0`.
 */
export async function runFencedSplice(params: {
  initialLines: number;
  initialMaxBytes?: number;
  fallbackCols: number;
  fallbackRows: number;
  fallbackOwner: string | null;
  getConsumed: () => bigint;
  getHeld: () => readonly HeldStreamItem[];
  isOverflowed?: () => boolean;
  fetchFormat: (lines: number, maxBytes: number) => Promise<{ content: string }>;
  fetchModes: () => Promise<{
    screen?: string;
    modes?: Array<{ name?: string; number?: number; ansi?: boolean; set?: boolean }> | null;
  }>;
  fetchSize: () => Promise<{
    columns?: number;
    rows?: number;
    owner?: string | null;
  }>;
  timings?: SpliceTimings;
}): Promise<FencedSpliceResult> {
  const maxAttempts = params.timings?.maxAttempts ?? DEFAULT_SPLICE_MAX_ATTEMPTS;
  const quietMs = params.timings?.quietMs ?? DEFAULT_SPLICE_QUIET_MS;
  const retryWaitMs = params.timings?.retryWaitMs ?? DEFAULT_SPLICE_RETRY_WAIT_MS;
  const sleep = params.timings?.sleepFn ?? defaultSpliceSleep;

  let lines = Math.max(MIN_SPLICE_FORMAT_LINES, Math.min(10_000, Math.floor(params.initialLines)));
  let maxBytes = params.initialMaxBytes ?? 900_000;

  let lastC0 = params.getConsumed();
  let lastContent = '';
  let lastModes = defaultModes();
  let lastCols = params.fallbackCols;
  let lastRows = params.fallbackRows;
  let lastOwner = params.fallbackOwner;
  let wasQuiet = false;
  let attempts = 0;

  for (let attempt = 1; attempt <= maxAttempts; attempt += 1) {
    attempts = attempt;

    if (params.isOverflowed?.()) {
      throw new BridgeError('rex_unavailable', 'Terminal splice hold buffer exceeded 8 MiB.');
    }

    const c0 = params.getConsumed();
    let fmtRes: { content: string };

    for (;;) {
      try {
        fmtRes = await params.fetchFormat(lines, maxBytes);
        break;
      } catch (error) {
        if (isTooLargeError(error) && lines > MIN_SPLICE_FORMAT_LINES) {
          lines = Math.max(MIN_SPLICE_FORMAT_LINES, Math.floor(lines / 2));
          maxBytes = Math.max(16_384, Math.floor(maxBytes / 2));
          continue;
        }

        throw error;
      }
    }

    const modesRaw = await params.fetchModes();
    // terminal.size serves as a control-plane fence after format + modes.
    const sizeRaw = await params.fetchSize();

    if (quietMs > 0) {
      await sleep(quietMs);
    }

    if (params.isOverflowed?.()) {
      throw new BridgeError('rex_unavailable', 'Terminal splice hold buffer exceeded 8 MiB.');
    }

    lastC0 = c0;
    lastContent = fmtRes.content ?? '';
    lastModes = parseModes(modesRaw);
    lastCols = sizeRaw.columns ?? params.fallbackCols;
    lastRows = sizeRaw.rows ?? params.fallbackRows;
    lastOwner = sizeRaw.owner !== undefined ? sizeRaw.owner : params.fallbackOwner;

    if (params.getConsumed() === c0) {
      wasQuiet = true;
      break;
    }

    // Busy stream: wait up to 250 ms for quiet before next attempt.
    if (attempt < maxAttempts && retryWaitMs > 0) {
      const deadline = Date.now() + retryWaitMs;
      const stepMs = Math.max(1, Math.min(quietMs > 0 ? quietMs : 10, retryWaitMs));
      let seen = params.getConsumed();

      while (Date.now() < deadline) {
        await sleep(stepMs);

        if (params.isOverflowed?.()) {
          throw new BridgeError('rex_unavailable', 'Terminal splice hold buffer exceeded 8 MiB.');
        }

        const nowConsumed = params.getConsumed();

        if (nowConsumed === seen) {
          break;
        }

        seen = nowConsumed;
      }
    }
  }

  let foldedCols = lastCols;
  let foldedRows = lastRows;
  let foldedTheme: RexApcMessage | null = null;
  let foldedExit: { code: number; signal?: string } | null = null;
  const tail: HeldStreamItem[] = [];

  for (const item of params.getHeld()) {
    if (item.offset <= lastC0) {
      if (item.kind === 'apc') {
        if (item.apc.type === 'resize') {
          if (typeof item.apc.cols === 'number') {
            foldedCols = item.apc.cols;
          }

          if (typeof item.apc.rows === 'number') {
            foldedRows = item.apc.rows;
          }
        } else if (item.apc.type === 'theme') {
          foldedTheme = item.apc;
        } else if (item.apc.type === 'child_exited') {
          const code =
            typeof item.apc.exit_code === 'number' && Number.isFinite(item.apc.exit_code)
              ? item.apc.exit_code
              : 0;

          foldedExit = {
            code,
            ...(typeof item.apc.signal === 'string' ? { signal: item.apc.signal } : {}),
          };
        }
      }

      continue;
    }

    tail.push(item);
  }

  const fidelity: FencedSpliceResult['fidelity'] = !wasQuiet
    ? 'approximate_busy'
    : lastModes.altScreen
      ? 'approximate_alt_screen'
      : 'exact';

  return {
    seedContent: tailLines(lastContent, lines),
    lines,
    modes: lastModes,
    cols: foldedCols,
    rows: foldedRows,
    ownerClientId: lastOwner,
    c0: lastC0,
    attempts,
    fidelity,
    foldedExit,
    foldedTheme,
    tail,
  };
}

interface StreamSubscriberEntry {
  callbacks: TerminalSubscriptionCallbacks;
  mode: 'holding' | 'live';
  held: HeldStreamItem[];
  heldBytes: number;
  maxHoldBytes: number;
  overflowed: boolean;
}

interface ActiveUpstreamStream {
  stream: RexTerminalStream;
  subscribers: Set<StreamSubscriberEntry>;
  blockId: string;
  livePromise: Promise<void>;
  resolveLive: () => void;
  rejectLive: (error: Error) => void;
  liveSettled: boolean;
}

interface ActiveTranscriptWatcher {
  refCount: number;
  stop: () => void;
}

function defaultProcessInfo(): ProcessInfo {
  return {
    lastExit: null,
    home: null,
    child: null,
    foreground: null,
    ancestors: [],
  };
}

function defaultModes(): TerminalModes {
  return {
    bracketedPaste2004: false,
    altScreen: false,
    applicationCursor: false,
    focusEvents: false,
    mouseTracking: false,
    kittyKeyboard: false,
  };
}

function defaultSize(): TerminalSize {
  return {
    cols: 120,
    rows: 36,
    cellWidthPx: 7,
    cellHeightPx: 14,
  };
}

function parseProcessNode(raw: unknown): ProcessNode | null {
  if (!raw || typeof raw !== 'object') {
    return null;
  }

  const obj = raw as Record<string, unknown>;

  if (typeof obj.pid !== 'number') {
    return null;
  }

  return {
    pid: obj.pid,
    name: typeof obj.name === 'string' ? obj.name : '',
    argv0: typeof obj.argv0 === 'string' ? obj.argv0 : typeof obj.name === 'string' ? obj.name : '',
    path: typeof obj.path === 'string' ? obj.path : null,
    cwd: typeof obj.cwd === 'string' ? obj.cwd : null,
  };
}

export function parseProcessInfo(raw: Record<string, unknown>): ProcessInfo {
  const ancestors = Array.isArray(raw.ancestors)
    ? raw.ancestors.map(parseProcessNode).filter((n): n is ProcessNode => n !== null)
    : [];

  let lastExit: number | null = null;
  let lastExitError: string | null = null;

  if (raw.last_exit && typeof raw.last_exit === 'object' && !Array.isArray(raw.last_exit)) {
    const exitObj = raw.last_exit as Record<string, unknown>;

    if (typeof exitObj.exit_code === 'number' && Number.isFinite(exitObj.exit_code)) {
      lastExit = exitObj.exit_code;
    }

    if (typeof exitObj.error === 'string' && exitObj.error.length > 0) {
      lastExitError = redactSecrets(exitObj.error);
    }
  } else if (typeof raw.last_exit === 'number' && Number.isFinite(raw.last_exit)) {
    // Legacy numeric fallback for older fixtures/tests.
    lastExit = raw.last_exit;
  }

  return {
    lastExit,
    ...(lastExitError !== null ? { lastExitError } : {}),
    home: typeof raw.home === 'string' ? raw.home : null,
    child: parseProcessNode(raw.child),
    foreground: parseProcessNode(raw.foreground),
    ancestors,
  };
}

export interface IndexedTerminalModes {
  ansiByNumber: Map<number, boolean>;
  decByNumber: Map<number, boolean>;
  byName: Map<string, boolean>;
}

/** Separates ANSI (`ansi: true`) and DEC private (`ansi: false`) modes so mode numbers like 4 never collide. */
export function indexTerminalModes(
  modes:
    | ReadonlyArray<{ name?: string; number?: number; ansi?: boolean; set?: boolean }>
    | null
    | undefined
): IndexedTerminalModes {
  const list = Array.isArray(modes) ? modes : [];
  const ansiByNumber = new Map<number, boolean>();
  const decByNumber = new Map<number, boolean>();
  const byName = new Map<string, boolean>();

  for (const m of list) {
    const isSet = Boolean(m.set);

    if (typeof m.number === 'number') {
      if (m.ansi === true) {
        ansiByNumber.set(m.number, isSet);
      } else {
        decByNumber.set(m.number, isSet);
      }
    }

    if (typeof m.name === 'string') {
      byName.set(m.name.toLowerCase(), isSet);
    }
  }

  return { ansiByNumber, decByNumber, byName };
}

export function parseModes(raw: {
  screen?: string;
  modes?: Array<{ name?: string; number?: number; ansi?: boolean; set?: boolean }> | null;
}): TerminalModes {
  const { decByNumber, byName } = indexTerminalModes(raw.modes);

  return {
    bracketedPaste2004: decByNumber.get(2004) ?? byName.get('bracketed_paste') ?? false,
    altScreen:
      raw.screen === 'alternate' ||
      (decByNumber.get(1049) ?? decByNumber.get(1047) ?? decByNumber.get(47) ?? false),
    applicationCursor: decByNumber.get(1) ?? byName.get('cursor_keys') ?? false,
    focusEvents: decByNumber.get(1004) ?? byName.get('focus_event') ?? false,
    mouseTracking:
      (decByNumber.get(1000) ?? false) ||
      (decByNumber.get(1002) ?? false) ||
      (decByNumber.get(1003) ?? false),
    kittyKeyboard: byName.get('kitty_keyboard') ?? false,
  };
}

function parsePorts(raw: Record<string, unknown>, tailnetHostname: string): ListeningPort[] {
  const rawPorts = Array.isArray(raw.ports) ? raw.ports : [];
  const rawProcs = Array.isArray(raw.processes) ? raw.processes : [];
  const procNameByPid = new Map<number, string>();

  for (const p of rawProcs) {
    if (p && typeof p === 'object') {
      const obj = p as Record<string, unknown>;

      if (typeof obj.pid === 'number' && typeof obj.name === 'string') {
        procNameByPid.set(obj.pid, obj.name);
      }
    }
  }

  const out: ListeningPort[] = [];

  for (const item of rawPorts) {
    if (!item || typeof item !== 'object') {
      continue;
    }

    const obj = item as Record<string, unknown>;
    const port = typeof obj.port === 'number' ? obj.port : 0;

    if (port <= 0 || port > 65535) {
      continue;
    }

    const proto = String(obj.protocol ?? 'tcp').toLowerCase();

    if (proto !== 'tcp' && proto !== 'tcp4' && proto !== 'tcp6') {
      continue;
    }

    const pid = typeof obj.pid === 'number' ? obj.pid : 0;
    const address = typeof obj.address === 'string' ? obj.address : '127.0.0.1';
    const processName = procNameByPid.get(pid) ?? 'process';

    out.push({
      port,
      protocol: 'tcp',
      address,
      pid,
      processName,
      url: `http://${tailnetHostname}:${port}`,
    });
  }

  out.sort((a, b) => a.port - b.port);

  return out;
}

export function mapRexError(error: unknown): never {
  if (error instanceof BridgeError) {
    throw error;
  }

  if (error instanceof RexRpcError) {
    const details = { rexCode: error.rexCode };

    switch (error.rexCode) {
      case 'bad_request':
      case 'not_supported':
      case 'revision_too_low':
      case 'invalid_argument':
        throw new BridgeError('invalid_request', error.message, { status: 400, details });
      case 'refused':
        throw new BridgeError('verb_not_allowed', error.message, { status: 403, details });
      case 'not_found':
      case 'method_not_found':
      case 'session_not_found':
        throw new BridgeError('not_found', error.message, { status: 404, details });
      case 'conflict':
        throw new BridgeError('conflict', error.message, { status: 409, details });
      case 'client_unavailable':
        throw new BridgeError('conflict', error.message, {
          status: 409,
          retryable: true,
          details,
        });
      case 'too_large':
        throw new BridgeError('payload_too_large', error.message, { status: 413, details });
      case 'timeout':
        throw new BridgeError('rex_unavailable', error.message, {
          status: 504,
          retryable: true,
          details,
        });
      case 'internal':
      case 'internal_error':
        throw new BridgeError('internal_error', error.message, { status: 500, details });
      default:
        break;
    }

    if (error.status === 404) {
      throw new BridgeError('not_found', error.message, { details });
    }

    if (error.status === 409) {
      throw new BridgeError('conflict', error.message, { details });
    }

    if (error.status === 403) {
      throw new BridgeError('verb_not_allowed', error.message, { details });
    }

    if (error.status === 400) {
      throw new BridgeError('invalid_request', error.message, { details });
    }

    if (error.status === 413) {
      throw new BridgeError('payload_too_large', error.message, { details });
    }

    if (error.status === 504) {
      throw new BridgeError('rex_unavailable', error.message, {
        status: 504,
        retryable: true,
        details,
      });
    }

    throw new BridgeError('internal_error', error.message, { details });
  }

  throw new BridgeError(
    'rex_unavailable',
    error instanceof Error ? error.message : 'Rex request failed.'
  );
}

export { presetToTerminalOptions };

export function selectMacAppClient(
  clients: readonly Record<string, unknown>[],
  selfClientId: string | null
): { clientId: string; label: string | null } | null {
  let best: { clientId: string; label: string | null; score: number } | null = null;

  for (const c of clients) {
    const rawId =
      typeof c.client_id === 'string' && c.client_id.length > 0
        ? c.client_id
        : typeof c.id === 'string' && c.id.length > 0
          ? c.id
          : '';

    if (!rawId || rawId === selfClientId) {
      continue;
    }

    const info =
      c.info && typeof c.info === 'object' && !Array.isArray(c.info)
        ? (c.info as Record<string, unknown>)
        : {};
    const name =
      (typeof info.name === 'string' && info.name.trim()) ||
      (typeof c.name === 'string' && c.name.trim()) ||
      '';
    const label =
      (typeof info.label === 'string' && info.label.trim()) ||
      (typeof c.label === 'string' && c.label.trim()) ||
      '';
    const platform = (
      (typeof info.platform === 'string' && info.platform.trim()) ||
      (typeof c.platform === 'string' && c.platform.trim()) ||
      ''
    ).toLowerCase();
    const kind = (
      (typeof info.kind === 'string' && info.kind.trim()) ||
      (typeof c.kind === 'string' && c.kind.trim()) ||
      ''
    ).toLowerCase();
    const nameLower = name.toLowerCase();

    if (kind && kind !== 'app') {
      continue;
    }

    // Never target rex-bridge or our own native rex-cockpit macOS client.
    if (
      nameLower === 'rex-bridge' ||
      nameLower.startsWith('rex-bridge') ||
      nameLower === 'rex-cockpit' ||
      nameLower.startsWith('rex-cockpit')
    ) {
      continue;
    }

    const isRexDesktop = nameLower === 'rex' || nameLower === 'rex.app';
    let score = 0;

    if (platform === 'macos' && isRexDesktop) {
      score = 3;
    } else if (isRexDesktop && (!platform || platform === 'macos')) {
      score = 2;
    } else if (platform === 'macos' && nameLower.length > 0) {
      score = 1;
    }

    if (score === 0) {
      continue;
    }

    if (!best || score > best.score) {
      best = {
        clientId: rawId,
        label: label || name || null,
        score,
      };
    }
  }

  return best ? { clientId: best.clientId, label: best.label } : null;
}

function tailLines(content: string, lines: number): string {
  const split = content.split('\n');

  if (split.length <= lines) {
    return content;
  }

  return split.slice(split.length - lines).join('\n');
}

export function extractCreatedIds(
  payload: Record<string, unknown>,
  fallbackSessionId?: string,
  fallbackWindowId?: string
): { sessionId: string; windowId: string; blockId: string } {
  const sessionId =
    (typeof payload.session_id === 'string' ? payload.session_id : null) ??
    (typeof (payload.session as Record<string, unknown> | undefined)?.session_id === 'string'
      ? ((payload.session as Record<string, unknown>).session_id as string)
      : null) ??
    fallbackSessionId ??
    '';

  const initialWindows = Array.isArray(payload.initial_windows)
    ? (payload.initial_windows as Array<Record<string, unknown>>)
    : [];
  const firstInitialWindow =
    initialWindows[0] && typeof initialWindows[0] === 'object' ? initialWindows[0] : undefined;

  const windowId =
    (typeof payload.window_id === 'string' ? payload.window_id : null) ??
    (typeof (payload.window as Record<string, unknown> | undefined)?.window_id === 'string'
      ? ((payload.window as Record<string, unknown>).window_id as string)
      : null) ??
    (typeof firstInitialWindow?.window_id === 'string' ? firstInitialWindow.window_id : null) ??
    fallbackWindowId ??
    '';

  let blockId =
    (typeof payload.block_id === 'string' ? payload.block_id : null) ??
    (typeof (payload.block as Record<string, unknown> | undefined)?.block_id === 'string'
      ? ((payload.block as Record<string, unknown>).block_id as string)
      : null) ??
    '';

  if (!blockId && Array.isArray(payload.block_ids) && typeof payload.block_ids[0] === 'string') {
    blockId = payload.block_ids[0];
  }

  if (
    !blockId &&
    Array.isArray(firstInitialWindow?.block_ids) &&
    typeof firstInitialWindow.block_ids[0] === 'string'
  ) {
    blockId = firstInitialWindow.block_ids[0];
  }

  if (
    !blockId &&
    Array.isArray(payload.created_block_ids) &&
    typeof payload.created_block_ids[0] === 'string'
  ) {
    blockId = payload.created_block_ids[0];
  }

  return { sessionId, windowId, blockId };
}

export interface LiveBridgeEngineOptions {
  spliceTimings?: SpliceTimings;
  keepaliveIntervalMs?: number;
  duplicateBackoffMs?: readonly number[];
  /** Shared with every other backend so `revision` stays one monotonic sequence (U1). */
  clock?: RevisionClock;
  /** One `meta.json` writer per process. */
  store?: BridgeStore;
  git?: GitCache;
  /** Rex desktop focus changes, derived from session views at zero RPC cost. */
  onFocusChanged?: (blockId: string | null) => void;
}

export class LiveBridgeEngine implements BridgeEngine, LifecycleEngine {
  readonly mode = 'live' as const;
  private readonly config: BridgeConfig;
  private readonly engineOpts: LiveBridgeEngineOptions;
  private readonly store: BridgeStore;
  private readonly git: GitCache;
  private readonly voice: BosunVoiceProxy;
  private readonly transcriber: LocalTranscriber;
  private readonly rex: RexClient;
  private readonly fitLedger = new FitLedger();
  private readonly startedAt = Date.now();
  private readonly listeners = new Set<BroadcastListener>();

  private readonly clock: RevisionClock;
  private lastFocusedBlockId: string | null = null;
  private hostId = 'host:unknown';
  private rexServerVersion = 'unknown';
  private sessionViews = new Map<string, RexSessionView>();
  private blocks = new Map<string, LiveBlockRecord>();
  private cachedVoicePlace: VoicePlaceState;
  private upstreamStreams = new Map<string, ActiveUpstreamStream>();
  private transcriptWatchers = new Map<string, ActiveTranscriptWatcher>();
  private voicePollTimer: ReturnType<typeof setInterval> | null = null;
  private refreshTimers = new Map<string, ReturnType<typeof setTimeout>>();
  private viewRefreshInFlight = new Map<string, Promise<void>>();
  private pendingViewRevision = new Map<string, number>();
  private initialConnectActive = false;
  private bootstrapInFlight: Promise<void> | null = null;
  private nextFitSubscriberId = 1;

  constructor(config: BridgeConfig, opts: LiveBridgeEngineOptions = {}) {
    this.config = config;
    this.engineOpts = opts;
    this.clock = opts.clock ?? new RevisionClock();
    this.store = opts.store ?? new BridgeStore(config.stateDir);
    this.git = opts.git ?? new GitCache();
    this.voice = new BosunVoiceProxy({
      bosunUrl: config.bosunUrl,
      bosunStateDir: config.bosunStateDir,
      bosunBin: config.bosunBin,
      livekitUrl: config.livekitUrl,
    });
    this.transcriber = new LocalTranscriber({
      binPath: config.transcribeBin,
      stateDir: config.stateDir,
      timeoutSec: config.transcribeTimeoutSec,
      demo: false,
    });
    this.cachedVoicePlace = this.voice.offlinePlaceState(null);

    this.rex = new RexClient({
      unixPath: config.rexUrl ? undefined : config.rexUnix,
      url: config.rexUrl ?? undefined,
      autoReconnect: true,
      keepaliveIntervalMs: opts.keepaliveIntervalMs,
      onEvent: (event) => this.handleRexEvent(event),
      onConnected: ({ resumed }) => {
        if (!resumed && !this.initialConnectActive) {
          void this.bootstrapAll().catch(() => {});
        }
      },
      onResumedViews: (views) => {
        void this.applySessionViews(views);
      },
    });
  }

  get wireMismatchCount(): number {
    return this.rex.wireMismatchCount;
  }

  /** Additive health fields helper for `/api/health` (`wireMismatchCount`, `capabilities`). */
  getHealthExtensions(): { wireMismatchCount: number; capabilities: string[] } {
    return {
      wireMismatchCount: this.rex.wireMismatchCount,
      capabilities: [...BRIDGE_CORE_CAPABILITIES],
    };
  }

  private get tailnetHostname(): string {
    try {
      return new URL(this.config.tailnetUrl).hostname;
    } catch {
      return this.config.allowedHosts[0] ?? '127.0.0.1';
    }
  }

  onEvent(listener: BroadcastListener): () => void {
    this.listeners.add(listener);

    return () => {
      this.listeners.delete(listener);
    };
  }

  private emit(event: BridgeBroadcastEvent): void {
    for (const listener of this.listeners) {
      try {
        listener(event);
      } catch {
        // Isolate failing subscriber.
      }
    }
  }

  async start(): Promise<void> {
    this.transcriber.cleanupScratchRoot();

    this.initialConnectActive = true;

    try {
      const welcome = await this.rex.connect();

      if (welcome.client?.resumed !== true) {
        await this.bootstrapAll();
      }
    } catch {
      // Remain running in degraded mode (rexConnected: false); RexClient auto-reconnects.
    } finally {
      this.initialConnectActive = false;
    }

    this.cachedVoicePlace = await this.voice.getPlace();
    this.voicePollTimer = setInterval(() => {
      void this.pollVoicePlace();
    }, 5_000);
  }

  async stop(): Promise<void> {
    if (this.voicePollTimer) {
      clearInterval(this.voicePollTimer);
      this.voicePollTimer = null;
    }

    for (const timer of this.refreshTimers.values()) {
      clearTimeout(timer);
    }

    this.refreshTimers.clear();

    for (const active of this.upstreamStreams.values()) {
      active.stream.unsubscribe();
    }

    this.upstreamStreams.clear();

    for (const watcher of this.transcriptWatchers.values()) {
      watcher.stop();
    }

    this.transcriptWatchers.clear();
    this.rex.close(1000, 'bridge shutdown');
    this.transcriber.cleanupScratchRoot();
  }

  private async pollVoicePlace(): Promise<void> {
    const next = await this.voice.getPlace();

    if (JSON.stringify(next) !== JSON.stringify(this.cachedVoicePlace)) {
      this.cachedVoicePlace = next;
      this.emit({ t: 'voice_place', voice: next });
    }
  }

  private bootstrapAll(): Promise<void> {
    if (this.bootstrapInFlight) {
      return this.bootstrapInFlight;
    }

    const run = this.runBootstrapAll().finally(() => {
      if (this.bootstrapInFlight === run) {
        this.bootstrapInFlight = null;
      }
    });

    this.bootstrapInFlight = run;

    return run;
  }

  private async runBootstrapAll(): Promise<void> {
    if (!this.rex.connected) {
      return;
    }

    const { response, flushEvents } = await this.rex.bootstrap({ eventScope: 'all' });

    try {
      const status = response.payload.server_status;

      if (status && typeof status.host_id === 'string') {
        this.hostId = status.host_id;
      }

      const statusVer = status?.rex_version ?? status?.version;

      if (typeof statusVer === 'string' && statusVer.length > 0) {
        this.rexServerVersion = statusVer;
      } else {
        try {
          const ver = await this.rex.serverVersion();
          const rawVer = ver.payload.rex_version ?? ver.payload.version;

          if (typeof rawVer === 'string' && rawVer.length > 0) {
            this.rexServerVersion = rawVer;
          }
        } catch {
          // Optional version fetch.
        }
      }

      const views = collectBootstrapViews(response.payload);
      const attachedIds = new Set(views.map((v) => v.session_id));

      // Attach remaining sessions returned by attach_all/server_status so data.connect works on all blocks.
      for (const sid of collectBootstrapSessionIds(response.payload)) {
        if (!attachedIds.has(sid)) {
          try {
            const attached = await this.rex.sessionAttach(sid);
            const view = unwrapSessionView(attached.payload);

            if (view) {
              views.push(view);
            } else {
              const fetched = await this.rex.sessionView(sid);

              views.push(fetched.payload);
            }
          } catch {
            // Skip inaccessible/gone session.
          }
        }
      }

      await this.applySessionViews(views);
    } finally {
      flushEvents();
    }
  }

  private async applySessionViews(views: readonly RexSessionView[]): Promise<void> {
    const seenBlocks = new Set<string>();

    for (const view of views) {
      const prev = this.sessionViews.get(view.session_id);

      if (prev && view.revision < prev.revision) {
        continue;
      }

      this.sessionViews.set(view.session_id, view);
      this.rex.acceptSessionRevision(view.session_id, view.revision);
      this.noteViewFocus(prev, view);
    }

    const enrichTasks: Promise<void>[] = [];

    for (const view of this.sessionViews.values()) {
      const windows = Array.isArray(view.windows) ? view.windows : [];

      for (let wi = 0; wi < windows.length; wi += 1) {
        const win = windows[wi]!;
        const winLabel = win.label || `Window ${wi + 1}`;
        const layers = Array.isArray(win.layers) ? win.layers : [];

        for (const layer of layers) {
          for (const b of extractLayerBlocks(layer)) {
            seenBlocks.add(b.blockId);

            if (!isTerminalFlavor(b.flavor)) {
              continue;
            }

            enrichTasks.push(
              this.refreshBlock(
                view.session_id,
                view.label || view.session_id,
                win.window_id,
                winLabel,
                b.blockId,
                b.label,
                b.ownerClientId,
                false
              )
            );
          }
        }
      }
    }

    // Remove closed blocks.
    for (const [blockId, rec] of this.blocks) {
      if (!seenBlocks.has(blockId)) {
        this.blocks.delete(blockId);
        const revision = this.clock.next();
        const { attentionCount, counts } = computeCounts(this.sortedSummaries());

        this.emit({
          t: 'block_removed',
          revision,
          blockId,
          sessionId: rec.summary.sessionId,
          windowId: rec.summary.windowId,
          attentionCount,
          counts,
        });
      }
    }

    await Promise.allSettled(enrichTasks);
    this.emit({
      t: 'sessions_changed',
      revision: this.clock.next(),
      sessions: this.buildSessionGroups(),
    });
  }

  /** Emits only when a view's focused pane actually changed, so refreshes never steal focus. */
  private noteViewFocus(prev: RexSessionView | undefined, view: RexSessionView): void {
    const focusedOf = (v: RexSessionView | undefined): string | null => {
      const windows = Array.isArray(v?.windows) ? v.windows : [];
      const active = windows.find((w) => w.window_id === v?.active_window_id) ?? windows[0];

      return typeof active?.focused_block_id === 'string' ? active.focused_block_id : null;
    };

    const next = focusedOf(view);

    if (next !== null && next !== focusedOf(prev)) {
      this.reportFocus(next);
    }
  }

  private reportFocus(blockId: string | null): void {
    if (blockId === this.lastFocusedBlockId) {
      return;
    }

    this.lastFocusedBlockId = blockId;
    this.engineOpts.onFocusChanged?.(blockId);
  }

  /** Unsorted live summaries without cloning, for the unified merge. */
  getBlockSummaries(): BlockSummary[] {
    return Array.from(this.blocks.values(), (r) => r.summary);
  }

  getSessionGroups(): SessionGroup[] {
    return this.buildSessionGroups();
  }

  hasBlock(blockId: string): boolean {
    return this.blocks.has(blockId);
  }

  hasSession(sessionId: string): boolean {
    return this.sessionViews.has(sessionId);
  }

  get rexConnected(): boolean {
    return this.rex.connected;
  }

  get sharedGit(): GitCache {
    return this.git;
  }

  /**
   * Lens context from the cached record; resolves (async probes) and caches the transcript only
   * when the refresh path has not produced one yet.
   */
  async getCachedBlockContext(blockId: string): Promise<{
    blockId: string;
    agent: AgentKind;
    cwd: string;
    title: string;
    process: ProcessInfo;
    transcript: ResolvedTranscript | null;
  } | null> {
    const rec = this.blocks.get(blockId);

    if (!rec) {
      return null;
    }

    if (!rec.transcript) {
      await primeProcessProbes(rec.process);
      rec.transcript = resolveTranscriptForBlock(
        this.config.homeDir,
        rec.summary.agent,
        rec.process,
        rec.summary.cwd
      );
    }

    return {
      blockId,
      agent: rec.summary.agent,
      cwd: rec.process.foreground?.cwd ?? rec.summary.cwd ?? '',
      title: rec.summary.title,
      process: rec.process,
      transcript: rec.transcript,
    };
  }

  private scheduleBlockRefresh(sessionId: string, blockId: string): void {
    const existing = this.refreshTimers.get(blockId);

    if (existing) {
      return;
    }

    const timer = setTimeout(() => {
      this.refreshTimers.delete(blockId);
      const rec = this.blocks.get(blockId);

      if (!rec) {
        void this.refreshSessionView(sessionId);

        return;
      }

      void this.refreshBlock(
        rec.summary.sessionId,
        rec.summary.sessionLabel,
        rec.summary.windowId,
        rec.summary.windowLabel,
        blockId,
        rec.summary.title,
        rec.summary.ownerClientId,
        true
      );
    }, 80);

    this.refreshTimers.set(blockId, timer);
  }

  private refreshSessionView(sessionId: string, targetRevision?: number): Promise<void> {
    if (!this.rex.connected) {
      return Promise.resolve();
    }

    if (targetRevision !== undefined && Number.isSafeInteger(targetRevision)) {
      const prevPending = this.pendingViewRevision.get(sessionId) ?? -1;

      if (targetRevision > prevPending) {
        this.pendingViewRevision.set(sessionId, targetRevision);
      }
    }

    const existing = this.viewRefreshInFlight.get(sessionId);

    if (existing) {
      return existing;
    }

    const run = (async () => {
      for (;;) {
        const wanted = this.pendingViewRevision.get(sessionId);

        this.pendingViewRevision.delete(sessionId);

        if (!this.rex.connected) {
          return;
        }

        try {
          const res = await this.rex.sessionView(sessionId);

          if (this.rex.acceptSessionRevision(res.payload.session_id, res.payload.revision)) {
            await this.applySessionViews([res.payload]);
          }
        } catch {
          // Session may have been destroyed.
          this.pendingViewRevision.delete(sessionId);

          return;
        }

        const nextWanted = this.pendingViewRevision.get(sessionId);
        const currentKnown = this.rex.getSessionRevision(sessionId);

        if (nextWanted === undefined || nextWanted <= currentKnown || nextWanted === wanted) {
          this.pendingViewRevision.delete(sessionId);

          return;
        }
      }
    })().finally(() => {
      if (this.viewRefreshInFlight.get(sessionId) === run) {
        this.viewRefreshInFlight.delete(sessionId);
      }
    });

    this.viewRefreshInFlight.set(sessionId, run);

    return run;
  }

  private async attachAndApplySession(sessionId: string): Promise<void> {
    if (!this.rex.connected) {
      return;
    }

    const res = await this.rex.sessionAttach(sessionId);
    const view = unwrapSessionView(res.payload);

    if (view) {
      const newer = this.rex.acceptSessionRevision(view.session_id, view.revision);

      if (newer || !this.sessionViews.has(view.session_id)) {
        await this.applySessionViews([view]);
      }

      return;
    }

    await this.refreshSessionView(sessionId);
  }

  /**
   * Waits briefly for a newly created block to enter `this.blocks` so an immediate client
   * `openBlock(created.blockId)` right after HTTP 200 does not race into `404 Unknown blockId`.
   */
  private async waitForBlock(sessionId: string, blockId: string, timeoutMs = 2_000): Promise<void> {
    if (!sessionId || !blockId || this.blocks.has(blockId) || !this.rex.connected) {
      return;
    }

    const deadline = Date.now() + timeoutMs;

    while (!this.blocks.has(blockId) && this.rex.connected && Date.now() < deadline) {
      await new Promise((resolve) => setTimeout(resolve, 40));

      if (this.blocks.has(blockId) || !this.rex.connected) {
        return;
      }

      try {
        await this.refreshSessionView(sessionId);
      } catch {
        return;
      }
    }
  }

  private handleRexEvent(event: RexEventEnvelope): void {
    const outer = event.payload;
    const outerType = typeof outer.type === 'string' ? outer.type : '';

    if (
      outerType === 'client_prompt_requested' ||
      outerType === 'client_call_requested' ||
      outerType === 'client_perform_requested'
    ) {
      const inner = outer.payload as Record<string, unknown> | undefined;
      const callId = typeof inner?.call_id === 'string' ? inner.call_id : '';

      if (callId) {
        void this.rex
          .clientReply({
            callId,
            error: {
              code: 'not_supported',
              message: `rex-bridge does not handle ${outerType}.`,
            },
          })
          .catch(() => {});
      }

      return;
    }

    if (outerType === 'client_prompt_ended') {
      return;
    }

    if (outerType === 'event_dropped') {
      const inner = outer.payload as Record<string, unknown> | undefined;
      const sid = typeof inner?.session_id === 'string' ? inner.session_id : '';
      const bid = typeof inner?.block_id === 'string' ? inner.block_id : '';

      if (sid) {
        void this.refreshSessionView(sid);

        if (bid) {
          this.scheduleBlockRefresh(sid, bid);
        }
      }

      return;
    }

    if (outerType === 'session_created') {
      const inner = outer.payload as Record<string, unknown> | undefined;
      const nested =
        inner?.session && typeof inner.session === 'object' && !Array.isArray(inner.session)
          ? (inner.session as Record<string, unknown>)
          : undefined;
      const sid =
        (typeof nested?.session_id === 'string' && nested.session_id.length > 0
          ? nested.session_id
          : null) ??
        (typeof inner?.session_id === 'string' && inner.session_id.length > 0
          ? inner.session_id
          : null);

      if (sid) {
        void this.attachAndApplySession(sid).catch(() => {});
      }

      return;
    }

    if (outerType === 'session_destroyed') {
      const inner = outer.payload as Record<string, unknown> | undefined;
      const sid = typeof inner?.session_id === 'string' ? inner.session_id : null;

      if (sid) {
        this.rex.forgetSession(sid);

        if (this.sessionViews.delete(sid)) {
          void this.applySessionViews([]);
        }
      }

      return;
    }

    if (outerType !== 'session_event') {
      return;
    }

    const sessionPayload = outer.payload as Record<string, unknown> | undefined;
    const sessionId =
      typeof sessionPayload?.session_id === 'string' ? sessionPayload.session_id : '';
    const innerEvent = sessionPayload?.event as Record<string, unknown> | undefined;
    const evType = typeof innerEvent?.type === 'string' ? innerEvent.type : '';
    const evPayload = (innerEvent?.payload as Record<string, unknown> | undefined) ?? {};

    if (!sessionId) {
      return;
    }

    // Trust block_owner_changed over stale APC resize.owner (protocol.md line 661).
    if (evType === 'block_owner_changed') {
      const blockId = typeof evPayload.block_id === 'string' ? evPayload.block_id : '';
      const owner = typeof evPayload.owner === 'string' ? evPayload.owner : null;
      const rec = this.blocks.get(blockId);

      if (rec) {
        rec.summary.ownerClientId = owner;
        this.emitBlockUpsert(rec.summary);
        const active = this.upstreamStreams.get(blockId);

        if (active) {
          for (const sub of active.subscribers) {
            if (sub.mode === 'live') {
              sub.callbacks.onMeta({ blockId, ownerClientId: owner });
            }
          }
        }
      }

      return;
    }

    if (evType === 'block_event') {
      const blockId = typeof evPayload.block_id === 'string' ? evPayload.block_id : '';
      const eventName = typeof evPayload.name === 'string' ? evPayload.name : '';
      const blockEvData =
        evPayload.payload && typeof evPayload.payload === 'object'
          ? (evPayload.payload as Record<string, unknown>)
          : undefined;

      if (blockId && eventName === 'child_exited' && typeof blockEvData?.exit_code === 'number') {
        const rec = this.blocks.get(blockId);

        if (rec) {
          rec.process.lastExit = blockEvData.exit_code;
          rec.summary.lastExit = blockEvData.exit_code;

          if (typeof blockEvData.error === 'string' && blockEvData.error.length > 0) {
            rec.process.lastExitError = redactSecrets(blockEvData.error);
          }
        }
      }

      if (blockId) {
        this.scheduleBlockRefresh(sessionId, blockId);
      }

      return;
    }

    if (evType === 'session_view_changed') {
      const rev =
        typeof evPayload.revision === 'number' && Number.isSafeInteger(evPayload.revision)
          ? evPayload.revision
          : null;

      if (rev === null) {
        void this.refreshSessionView(sessionId);
      } else if (rev > this.rex.getSessionRevision(sessionId)) {
        void this.refreshSessionView(sessionId, rev);
      }

      return;
    }

    // Any layout/window/block lifecycle change refreshes the session view.
    if (
      evType.includes('window') ||
      evType.includes('block') ||
      evType.includes('layer') ||
      evType.includes('label') ||
      evType.includes('focus')
    ) {
      void this.refreshSessionView(sessionId);
    }
  }

  private async refreshBlock(
    sessionId: string,
    sessionLabel: string,
    windowId: string,
    windowLabel: string,
    blockId: string,
    fallbackLabel: string,
    fallbackOwner: string | null,
    broadcast: boolean
  ): Promise<void> {
    if (!this.rex.connected) {
      return;
    }

    const existing = this.blocks.get(blockId);
    const [procRes, statusRes, portsRes, modesRes, sizeRes, titleRes] = await Promise.allSettled([
      this.rex.terminalProcess(sessionId, blockId),
      this.rex.terminalProgramStatus(sessionId, blockId),
      this.rex.terminalPorts(sessionId, blockId),
      this.rex.terminalModes(sessionId, blockId),
      this.rex.terminalSize(sessionId, blockId),
      this.rex.terminalTitle(sessionId, blockId),
    ]);

    const processInfo =
      procRes.status === 'fulfilled'
        ? parseProcessInfo(procRes.value.payload)
        : (existing?.process ?? defaultProcessInfo());
    const rawRecords =
      statusRes.status === 'fulfilled' && Array.isArray(statusRes.value.payload.records)
        ? (statusRes.value.payload.records as RawOscRecord[])
        : [];
    const normalized = normalizeProgramStatus(rawRecords, processInfo);
    const ports =
      portsRes.status === 'fulfilled'
        ? parsePorts(portsRes.value.payload, this.tailnetHostname)
        : (existing?.ports ?? []);
    const modes =
      modesRes.status === 'fulfilled'
        ? parseModes(modesRes.value.payload)
        : (existing?.modes ?? defaultModes());
    const size: TerminalSize =
      sizeRes.status === 'fulfilled'
        ? {
            cols: sizeRes.value.payload.columns ?? existing?.size.cols ?? 120,
            rows: sizeRes.value.payload.rows ?? existing?.size.rows ?? 36,
            cellWidthPx: sizeRes.value.payload.cell_width_px ?? 7,
            cellHeightPx: sizeRes.value.payload.cell_height_px ?? 14,
          }
        : (existing?.size ?? defaultSize());
    const ownerClientId =
      sizeRes.status === 'fulfilled' && sizeRes.value.payload.owner !== undefined
        ? sizeRes.value.payload.owner
        : (existing?.summary.ownerClientId ?? fallbackOwner);
    const title =
      (titleRes.status === 'fulfilled' && titleRes.value.payload.title?.trim()) ||
      fallbackLabel ||
      existing?.summary.title ||
      'Terminal';

    // Prefer foreground cwd over OSC 7 pwd (Invariant #9).
    const cwd =
      processInfo.foreground?.cwd ||
      processInfo.child?.cwd ||
      existing?.summary.cwd ||
      processInfo.home ||
      '';

    const [gitInfo, transcript] = await Promise.all([
      cwd ? this.git.getInfo(cwd) : Promise.resolve(null),
      primeProcessProbes(processInfo).then(() =>
        resolveTranscriptForBlock(this.config.homeDir, normalized.agent, processInfo, cwd)
      ),
    ]);

    let detectedPrompt: DetectedPrompt | null = null;

    if (normalized.state === 'blocked') {
      try {
        const screen = await this.rex.terminalFormat(sessionId, blockId, {
          format: 'text',
          unwrap: false,
          maxBytes: 32_768,
        });

        detectedPrompt = detectPromptFromScreen(
          blockId,
          screen.payload.content ?? '',
          normalized.state,
          normalized.blockedKind,
          existing?.detectedPrompt?.card ?? null
        );
      } catch {
        detectedPrompt = existing?.detectedPrompt ?? null;
      }
    }

    const storedMeta = this.store.getMeta(blockId);
    const prevState = existing?.summary.state;

    // Auto-increment unread when transitioning into blocked / done / error.
    if (
      broadcast &&
      prevState &&
      prevState !== normalized.state &&
      (normalized.state === 'blocked' ||
        normalized.state === 'done' ||
        normalized.state === 'error')
    ) {
      const updated = this.store.patchMeta(blockId, {
        unread: true,
        unreadCount: storedMeta.unreadCount + 1,
      });

      storedMeta.unread = updated.unread;
      storedMeta.unreadCount = updated.unreadCount;
    }

    const attachment = this.voice.currentAttachment;
    const lastWords = truncateLastWords(
      normalized.message ||
        normalized.title ||
        detectedPrompt?.card.commandPreview ||
        detectedPrompt?.card.question ||
        existing?.summary.lastWords ||
        title
    );

    const summary: BlockSummary = {
      blockId,
      sessionId,
      windowId,
      sessionLabel,
      windowLabel,
      title: truncateLastWords(title, 120),
      agent: normalized.agent,
      agentApp: normalized.agentApp,
      state: normalized.state,
      blockedKind: normalized.blockedKind,
      progress: normalized.progress,
      lastWords,
      cwd,
      repo: gitInfo?.repo ?? null,
      branch: gitInfo?.branch ?? null,
      dirty: gitInfo?.dirty ?? false,
      diffAdded: gitInfo?.added ?? 0,
      diffRemoved: gitInfo?.removed ?? 0,
      ports: ports.map((p) => p.port),
      hasTranscript: transcript !== null,
      transcriptProfile: transcript?.profilePath ?? null,
      voiceAttached: attachment.mode === 'session' && attachment.attachedBlockId === blockId,
      lastExit: processInfo.lastExit,
      mode2004: modes.bracketedPaste2004,
      cols: size.cols,
      rows: size.rows,
      ownerClientId,
      pinned: storedMeta.pinned,
      muted: storedMeta.muted,
      unread: storedMeta.unread,
      unreadCount: storedMeta.unreadCount,
      updatedAt: normalized.updatedAt ?? existing?.summary.updatedAt ?? new Date().toISOString(),
      prompt: detectedPrompt?.card ?? null,
      elevatedChildStatus: normalized.elevatedChildStatus,
      flavor: 'terminal',
    };

    const nextSeq = (existing?.snapshotSeq ?? 0) + 1;

    this.blocks.set(blockId, {
      summary,
      process: processInfo,
      oscHistory: normalized.records,
      ports,
      modes,
      size,
      transcript,
      detectedPrompt,
      snapshotSeq: nextSeq,
    });

    if (broadcast) {
      this.emitBlockUpsert(summary);
    }
  }

  private emitBlockUpsert(block: BlockSummary): void {
    const revision = this.clock.next();
    const { attentionCount, counts } = computeCounts(this.sortedSummaries());

    this.emit({
      t: 'block_upsert',
      revision,
      block,
      attentionCount,
      counts,
    });
  }

  private sortedSummaries(): BlockSummary[] {
    return sortBlocksPulse(Array.from(this.blocks.values(), (r) => r.summary));
  }

  private buildSessionGroups(): SessionGroup[] {
    const lookup = new Map<string, BlockSummary>();

    for (const [id, rec] of this.blocks) {
      lookup.set(id, rec.summary);
    }

    return Array.from(this.sessionViews.values()).map((view) =>
      normalizeSessionGroup(view, lookup)
    );
  }

  private requireBlock(blockId: string): LiveBlockRecord {
    const rec = this.blocks.get(blockId);

    if (!rec) {
      throw new BridgeError('not_found', `Unknown blockId: ${blockId}`);
    }

    return rec;
  }

  async getHealth(): Promise<HealthResponse> {
    const bosunAvailable = await this.voice.isAvailable();
    const ext = this.getHealthExtensions();

    return {
      ok: true,
      protocolVersion: PROTOCOL_VERSION,
      version: BRIDGE_VERSION,
      mode: 'live',
      rexConnected: this.rex.connected,
      rexApiRevision: this.rex.apiRevision || REX_API_REVISION,
      rexServerVersion: this.rexServerVersion,
      bosunAvailable,
      sttAvailable: this.transcriber.isAvailable(),
      hostName: this.config.hostName,
      uptimeMs: Date.now() - this.startedAt,
      now: new Date().toISOString(),
      wireMismatchCount: ext.wireMismatchCount,
      capabilities: ext.capabilities,
    };
  }

  getState(): StateSnapshot {
    const blocks = this.sortedSummaries();
    const { attentionCount, counts } = computeCounts(blocks);

    return {
      protocolVersion: PROTOCOL_VERSION,
      mode: 'live',
      revision: this.clock.current(),
      generatedAt: new Date().toISOString(),
      host: {
        hostId: this.hostId,
        hostName: this.config.hostName,
        tailnetUrl: this.config.tailnetUrl,
        directRexUrl: this.config.directRexUrl,
        rexApiRevision: this.rex.apiRevision || REX_API_REVISION,
        rexServerVersion: this.rexServerVersion,
        rexConnected: this.rex.connected,
      },
      attentionCount,
      counts,
      sessions: this.buildSessionGroups(),
      blocks,
      voice: this.cachedVoicePlace,
    };
  }

  async getBlockDetail(blockId: string): Promise<BlockDetail> {
    const rec = this.requireBlock(blockId);

    return {
      ok: true,
      block: rec.summary,
      process: rec.process,
      oscHistory: rec.oscHistory,
      ports: rec.ports,
      modes: rec.modes,
      size: rec.size,
    };
  }

  async patchBlockMeta(
    blockId: string,
    patch: { pinned?: boolean; muted?: boolean; unread?: boolean }
  ): Promise<{ blockId: string; meta: BlockMeta }> {
    const rec = this.requireBlock(blockId);
    const updated = this.store.patchMeta(blockId, patch, rec.summary);
    const meta: BlockMeta = {
      pinned: updated.pinned,
      muted: updated.muted,
      unread: updated.unread,
      unreadCount: updated.unreadCount,
    };

    rec.summary.pinned = meta.pinned;
    rec.summary.muted = meta.muted;
    rec.summary.unread = meta.unread;
    rec.summary.unreadCount = meta.unreadCount;

    this.emit({
      t: 'meta_updated',
      revision: this.clock.next(),
      blockId,
      meta,
    });
    this.emitBlockUpsert(rec.summary);

    return { blockId, meta };
  }

  async getTranscript(
    blockId: string,
    opts?: { before?: string | null; limit?: number }
  ): Promise<TranscriptPage> {
    const rec = this.requireBlock(blockId);

    if (!rec.transcript) {
      await primeProcessProbes(rec.process);
    }

    const resolved =
      rec.transcript ??
      resolveTranscriptForBlock(
        this.config.homeDir,
        rec.summary.agent,
        rec.process,
        rec.summary.cwd
      );

    rec.transcript = resolved;

    return readTranscriptPage(blockId, resolved, opts);
  }

  async getScreen(
    blockId: string,
    opts?: { format?: 'vt' | 'text'; lines?: number; unwrap?: boolean }
  ): Promise<ScreenResponse> {
    const rec = this.requireBlock(blockId);
    const format = opts?.format === 'text' ? 'text' : 'vt';
    const lines = Math.max(1, Math.min(10_000, Math.floor(opts?.lines ?? 2000)));
    const unwrap = opts?.unwrap ?? true;

    try {
      const [fmtRes, modesRes, sizeRes] = await Promise.all([
        this.rex.terminalFormat(rec.summary.sessionId, blockId, {
          format,
          unwrap,
          maxBytes: 900_000,
        }),
        this.rex.terminalModes(rec.summary.sessionId, blockId),
        this.rex.terminalSize(rec.summary.sessionId, blockId),
      ]);
      const modes = parseModes(modesRes.payload);

      rec.modes = modes;
      rec.summary.mode2004 = modes.bracketedPaste2004;
      const cols = sizeRes.payload.columns ?? rec.size.cols;
      const rows = sizeRes.payload.rows ?? rec.size.rows;
      const ownerClientId = sizeRes.payload.owner ?? rec.summary.ownerClientId;

      rec.snapshotSeq += 1;

      return {
        ok: true,
        blockId,
        format,
        cols,
        rows,
        cursorX: 0,
        cursorY: Math.max(0, rows - 1),
        cursorVisible: true,
        mode2004: modes.bracketedPaste2004,
        altScreen: modes.altScreen,
        ownerClientId,
        snapshotSeq: rec.snapshotSeq,
        content: tailLines(fmtRes.payload.content ?? '', lines),
      };
    } catch (error) {
      mapRexError(error);
    }
  }

  async sendToBlock(blockId: string, req: SendRequest): Promise<SendResponse> {
    const rec = this.requireBlock(blockId);

    if (typeof req.text !== 'string') {
      throw new BridgeError('invalid_request', 'text must be a string.');
    }

    assertSendPayloadSize(req.text);
    const submit = req.submit !== false;

    // 1. Disk-backed idempotency check.
    const idemPayload = {
      blockId,
      text: req.text,
      submit,
      flattenNewlines: Boolean(req.flattenNewlines),
      allowUnsafeNewlines: Boolean(req.allowUnsafeNewlines),
    };
    const claim = this.store.checkIdempotency<SendResponse>(
      'send',
      req.idempotencyKey,
      idemPayload
    );

    if (claim.hit) {
      return { ...claim.response, status: 'deduped' };
    }

    // 2. Active prompt guard.
    if (rec.summary.state === 'blocked') {
      throw new BridgeError(
        'agent_blocked',
        'Pane is blocked on a prompt; answer via /prompt/answer instead of blind send.'
      );
    }

    const t0 = performance.now();

    try {
      // 3. Live DEC mode 2004 check.
      const modesRes = await this.rex.terminalModes(rec.summary.sessionId, blockId);
      const modes = parseModes(modesRes.payload);

      rec.modes = modes;
      rec.summary.mode2004 = modes.bracketedPaste2004;

      const payload = prepareSendPayload(req.text, modes.bracketedPaste2004, {
        flattenNewlines: req.flattenNewlines,
        allowUnsafeNewlines: req.allowUnsafeNewlines,
      });

      // 4. Color-aware pre-write draft check.
      let draftCheckMs = 0;

      if (!req.forceWhileTyping) {
        const fmt = await this.rex.terminalFormat(rec.summary.sessionId, blockId, {
          format: 'vt',
          unwrap: false,
          maxBytes: 64_000,
        });

        draftCheckMs = Math.round(performance.now() - t0);
        const draft = inspectDraftColorAware(fmt.payload.content ?? '');

        if (draft.busy) {
          throw new BridgeError('input_busy', 'Mac user appears to be typing in this pane.', {
            details: { draftPreview: draft.draftPreview ?? '' },
          });
        }
      }

      // 5. Single atomic terminal.input call (`enter`, never `return`).
      const parts = buildAtomicSendParts(payload, submit);
      const written = await this.rex.terminalInput(rec.summary.sessionId, blockId, parts);
      const response: SendResponse = {
        ok: true,
        blockId,
        idempotencyKey: req.idempotencyKey,
        status: 'sent',
        bytesWritten: written.payload.bytes_written ?? Buffer.byteLength(payload, 'utf8'),
        mode2004: modes.bracketedPaste2004,
        draftCheckMs,
        sentAt: new Date().toISOString(),
      };

      this.store.saveIdempotency('send', req.idempotencyKey, claim.digest, response);

      return response;
    } catch (error) {
      mapRexError(error);
    }
  }

  async sendKey(
    blockId: string,
    rawKey: string,
    idempotencyKey?: string
  ): Promise<{ ok: true; blockId: string; key: string; bytesWritten: number }> {
    const rec = this.requireBlock(blockId);
    const key = assertAllowedNamedKey(rawKey);

    if (idempotencyKey) {
      const claim = this.store.checkIdempotency<{
        ok: true;
        blockId: string;
        key: string;
        bytesWritten: number;
      }>('key', idempotencyKey, { blockId, key });

      if (claim.hit) {
        return claim.response;
      }

      try {
        const res = await this.rex.terminalInput(
          rec.summary.sessionId,
          blockId,
          namedKeyToRexParts(key)
        );
        const out = {
          ok: true as const,
          blockId,
          key,
          bytesWritten: res.payload.bytes_written ?? 1,
        };

        this.store.saveIdempotency('key', idempotencyKey, claim.digest, out);

        return out;
      } catch (error) {
        mapRexError(error);
      }
    }

    try {
      const res = await this.rex.terminalInput(
        rec.summary.sessionId,
        blockId,
        namedKeyToRexParts(key)
      );

      return {
        ok: true,
        blockId,
        key,
        bytesWritten: res.payload.bytes_written ?? 1,
      };
    } catch (error) {
      mapRexError(error);
    }
  }

  async sendRawTerminalInput(blockId: string, data: string): Promise<void> {
    const rec = this.requireBlock(blockId);

    if (Buffer.byteLength(data, 'utf8') > 4096) {
      throw new BridgeError('payload_too_large', 'Raw terminal input exceeds 4 KiB limit.');
    }

    try {
      await this.rex.terminalWrite(rec.summary.sessionId, blockId, data);
    } catch (error) {
      mapRexError(error);
    }
  }

  async answerPrompt(blockId: string, req: PromptAnswerRequest): Promise<PromptAnswerResponse> {
    const rec = this.requireBlock(blockId);
    const idemPayload = {
      blockId,
      promptId: req.promptId,
      optionId: req.optionId,
      fingerprint: req.fingerprint,
      confirmed: Boolean(req.confirmed),
      customText: req.customText ?? null,
    };
    const claim = this.store.checkIdempotency<PromptAnswerResponse>(
      'prompt',
      req.idempotencyKey,
      idemPayload
    );

    if (claim.hit) {
      return { ...claim.response, status: 'deduped' };
    }

    const detected = rec.detectedPrompt;

    if (!detected) {
      throw new BridgeError('not_found', 'No active prompt on this block.');
    }

    const readFp = async (): Promise<string | null> => {
      const [statusRes, fmtRes] = await Promise.all([
        this.rex.terminalProgramStatus(rec.summary.sessionId, blockId),
        this.rex.terminalFormat(rec.summary.sessionId, blockId, {
          format: 'text',
          unwrap: false,
          maxBytes: 32_768,
        }),
      ]);
      const norm = normalizeProgramStatus(
        (statusRes.payload.records as RawOscRecord[]) ?? [],
        rec.process
      );
      const recheck = detectPromptFromScreen(
        blockId,
        fmtRes.payload.content ?? '',
        norm.state,
        norm.blockedKind,
        detected.card
      );

      return recheck?.card.fingerprint ?? null;
    };

    const result = await verifyAndAnswerPrompt({
      prompt: detected.card,
      promptId: req.promptId,
      optionId: req.optionId,
      fingerprint: req.fingerprint,
      confirmed: req.confirmed,
      customText: req.customText,
      readCurrentFingerprint: readFp,
      sendAnswer: async (option, customText) => {
        const outParts = promptAnswerParts(detected, option, customText);

        if (!outParts) {
          throw new BridgeError('not_found', `No key mapping for option ${option.optionId}`);
        }

        await this.rex.terminalInput(rec.summary.sessionId, blockId, outParts);
      },
    });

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
    this.scheduleBlockRefresh(rec.summary.sessionId, blockId);

    return response;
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
    const rec = this.requireBlock(blockId);

    try {
      if (mode === 'take') {
        await this.rex.ownBlock(rec.summary.sessionId, blockId, 'take');

        if (cols && rows && cols > 0 && rows > 0) {
          await this.rex.terminalResize(rec.summary.sessionId, blockId, cols, rows);
          rec.size.cols = cols;
          rec.size.rows = rows;
          rec.summary.cols = cols;
          rec.summary.rows = rows;
        }

        rec.summary.ownerClientId = this.rex.currentClientId;
        this.emitBlockUpsert(rec.summary);

        return {
          ok: true,
          blockId,
          owned: true,
          ownerClientId: rec.summary.ownerClientId,
          cols: rec.size.cols,
          rows: rec.size.rows,
        };
      }

      await this.rex.disownBlock(rec.summary.sessionId, blockId);
      const sizeRes = await this.rex.terminalSize(rec.summary.sessionId, blockId);

      rec.summary.ownerClientId = sizeRes.payload.owner ?? null;
      rec.size.cols = sizeRes.payload.columns ?? rec.size.cols;
      rec.size.rows = sizeRes.payload.rows ?? rec.size.rows;
      rec.summary.cols = rec.size.cols;
      rec.summary.rows = rec.size.rows;
      this.emitBlockUpsert(rec.summary);

      return {
        ok: true,
        blockId,
        owned: false,
        ownerClientId: rec.summary.ownerClientId,
        cols: rec.size.cols,
        rows: rec.size.rows,
      };
    } catch (error) {
      mapRexError(error);
    }
  }

  async resizeBlock(
    blockId: string,
    cols: number,
    rows: number,
    cellWidthPx?: number,
    cellHeightPx?: number
  ): Promise<{ ok: true; blockId: string; cols: number; rows: number }> {
    const rec = this.requireBlock(blockId);

    if (
      !Number.isInteger(cols) ||
      !Number.isInteger(rows) ||
      cols < 10 ||
      cols > 500 ||
      rows < 4 ||
      rows > 200
    ) {
      throw new BridgeError('invalid_request', 'cols must be 10..500 and rows must be 4..200.');
    }

    if (this.rex.currentClientId && rec.summary.ownerClientId !== this.rex.currentClientId) {
      throw new BridgeError(
        'conflict',
        'Block is not owned by rex-bridge; call /own with mode="take" first.'
      );
    }

    try {
      await this.rex.terminalResize(
        rec.summary.sessionId,
        blockId,
        cols,
        rows,
        cellWidthPx,
        cellHeightPx
      );
      rec.size.cols = cols;
      rec.size.rows = rows;
      rec.summary.cols = cols;
      rec.summary.rows = rows;

      return { ok: true, blockId, cols, rows };
    } catch (error) {
      mapRexError(error);
    }
  }

  async getDiff(blockId: string): Promise<DiffResponse> {
    const rec = this.requireBlock(blockId);
    const result = await this.git.getDiff(rec.summary.cwd);

    return {
      ok: true,
      blockId,
      git: result.git,
      truncated: result.truncated,
      files: result.files,
    };
  }

  private async findMacAppClient(): Promise<{ clientId: string; label: string | null } | null> {
    const res = await this.rex.clientList(['app']);
    const list = Array.isArray(res.payload.clients) ? res.payload.clients : [];

    return selectMacAppClient(list, this.rex.currentClientId);
  }

  async focusMac(blockId: string): Promise<{ ok: true; blockId: string; clientId: string }> {
    const rec = this.requireBlock(blockId);

    try {
      const macClient = await this.findMacAppClient();

      if (!macClient) {
        throw new BridgeError('not_found', 'No desktop Rex.app client is currently connected.');
      }

      await this.selectBlockOnMac(macClient.clientId, rec.summary.sessionId, blockId);
      this.reportFocus(blockId);

      return { ok: true, blockId, clientId: macClient.clientId };
    } catch (error) {
      mapRexError(error);
    }
  }

  // Rex.app's session.select rejects calls without args { session_id, window_id } with a 400,
  // so skip it when the window is unknown and let session.focus_block pick the pane.
  private async selectBlockOnMac(
    clientId: string,
    sessionId: string,
    blockId: string,
    explicitWindowId?: string
  ): Promise<void> {
    const summaryWindowId = this.blocks.get(blockId)?.summary.windowId;
    const windowId =
      explicitWindowId || this.resolveBlockWindowId(sessionId, blockId, summaryWindowId);

    if (windowId) {
      await this.rex.clientPerform({
        clientId,
        action: 'session.select',
        sessionId,
        blockId,
        args: { session_id: sessionId, window_id: windowId },
      });
    }

    await this.rex.sessionFocusBlock(sessionId, blockId);
  }

  // Prefer the live session view (the block may have moved windows); fall back to the summary.
  private resolveBlockWindowId(
    sessionId: string,
    blockId: string,
    summaryWindowId: string | null | undefined
  ): string | null {
    const view = this.sessionViews.get(sessionId);
    const windows = Array.isArray(view?.windows) ? view.windows : [];

    for (const win of windows) {
      const layers = Array.isArray(win.layers) ? win.layers : [];
      const holdsBlock = layers.some((layer) =>
        extractLayerBlocks(layer).some((b) => b.blockId === blockId)
      );

      if (holdsBlock && typeof win.window_id === 'string' && win.window_id) {
        return win.window_id;
      }
    }

    if (typeof summaryWindowId === 'string' && summaryWindowId) {
      return summaryWindowId;
    }

    return null;
  }

  async getActions(query?: string | null): Promise<ActionsResponse> {
    if (!this.rex.connected) {
      return {
        ok: true,
        clientId: null,
        clientLabel: null,
        actions: filterActions(intersectLiveActions([]), query),
      };
    }

    try {
      const macClient = await this.findMacAppClient();
      let catalog: RexActionItem[] = intersectLiveActions([]);

      if (macClient) {
        try {
          const inspected = await this.rex.clientInspect(macClient.clientId);
          const rawActions = Array.isArray(inspected.payload.actions)
            ? (inspected.payload.actions as Array<string | { name?: string }>)
            : [];
          const names = rawActions
            .map((a) => (typeof a === 'string' ? a : (a?.name ?? '')))
            .filter(Boolean);

          catalog = intersectLiveActions(names);
        } catch {
          // Keep full narrow allowlist fallback.
        }
      }

      return {
        ok: true,
        clientId: macClient?.clientId ?? null,
        clientLabel: macClient?.label ?? null,
        actions: filterActions(catalog, query),
      };
    } catch (error) {
      mapRexError(error);
    }
  }

  async performAction(req: {
    action: string;
    sessionId?: string;
    windowId?: string;
    blockId?: string;
    confirmed?: boolean;
  }): Promise<{ ok: true; action: string; performedAt: string }> {
    const item = assertAllowedAction(req.action, {
      blockId: req.blockId,
      confirmed: req.confirmed,
    });

    const blockRec = req.blockId ? this.requireBlock(req.blockId) : null;
    const sessionId = req.sessionId ?? blockRec?.summary.sessionId;

    try {
      const macClient = await this.findMacAppClient();

      if (!macClient) {
        throw new BridgeError('not_found', 'No desktop Rex.app client is currently connected.');
      }

      // Validate against the desktop client's live declared actions intersection (§5.8 B12).
      try {
        const inspected = await this.rex.clientInspect(macClient.clientId);
        const rawActions = Array.isArray(inspected.payload.actions)
          ? (inspected.payload.actions as Array<string | { name?: string }>)
          : [];
        const names = rawActions
          .map((a) => (typeof a === 'string' ? a : (a?.name ?? '')))
          .filter(Boolean);

        if (names.length > 0 && !names.includes(item.name)) {
          throw new BridgeError(
            'verb_not_allowed',
            `Connected desktop client does not declare action "${item.name}".`
          );
        }
      } catch (inspectError) {
        if (inspectError instanceof BridgeError) {
          throw inspectError;
        }
        // Ignore transient client.inspect errors; let client.perform decide.
      }

      if (item.name === 'session.select' && sessionId && req.blockId) {
        await this.selectBlockOnMac(macClient.clientId, sessionId, req.blockId, req.windowId);
      } else {
        await this.rex.clientPerform({
          clientId: macClient.clientId,
          action: item.name,
          sessionId,
          blockId: req.blockId,
        });
      }

      return {
        ok: true,
        action: item.name,
        performedAt: new Date().toISOString(),
      };
    } catch (error) {
      mapRexError(error);
    }
  }

  private resolveWindowSessionId(windowId: string, explicitSessionId?: string): string {
    if (explicitSessionId) {
      const view = this.sessionViews.get(explicitSessionId);

      if (!view) {
        throw new BridgeError('not_found', `Unknown sessionId: ${explicitSessionId}`);
      }

      const found = (view.windows ?? []).some((w) => w.window_id === windowId);

      if (!found) {
        throw new BridgeError('not_found', `Unknown windowId: ${windowId}`);
      }

      return explicitSessionId;
    }

    for (const view of this.sessionViews.values()) {
      if ((view.windows ?? []).some((w) => w.window_id === windowId)) {
        return view.session_id;
      }
    }

    throw new BridgeError('not_found', `Unknown windowId: ${windowId}`);
  }

  async createSession(req: {
    label?: string;
    cwd?: string;
    preset?: AgentKind;
    idempotencyKey?: string;
    size?: LaunchSizeInput;
  }): Promise<CreateResult> {
    const options = buildPresetLaunchOptions({
      preset: req.preset,
      cwd: req.cwd,
      size: req.size,
    });

    if (req.idempotencyKey) {
      const claim = this.store.checkIdempotency<CreateResult>(
        'create_session',
        req.idempotencyKey,
        {
          label: req.label ?? null,
          cwd: options?.cwd ?? null,
          preset: req.preset ?? null,
          size: req.size ?? null,
        }
      );

      if (claim.hit) {
        return { ...claim.response, replayed: true };
      }

      try {
        const res = await this.rex.sessionCreate({
          label: req.label,
          options,
          idempotencyKey: req.idempotencyKey,
        });
        const ids = extractCreatedIds(res.payload);

        if (ids.sessionId) {
          await this.attachAndApplySession(ids.sessionId);
          await this.waitForBlock(ids.sessionId, ids.blockId);
        }

        const out: CreateResult = { ok: true, ...ids };

        this.store.saveIdempotency('create_session', req.idempotencyKey, claim.digest, out);

        return out;
      } catch (error) {
        mapRexError(error);
      }
    }

    try {
      const res = await this.rex.sessionCreate({
        label: req.label,
        options,
      });
      const ids = extractCreatedIds(res.payload);

      if (ids.sessionId) {
        // session.create does not auto-attach; attach before view/data.connect/own_block.
        await this.attachAndApplySession(ids.sessionId);
        await this.waitForBlock(ids.sessionId, ids.blockId);
      }

      return { ok: true, ...ids };
    } catch (error) {
      mapRexError(error);
    }
  }

  async createWindow(
    sessionId: string,
    req: {
      label?: string;
      cwd?: string;
      preset?: AgentKind;
      idempotencyKey?: string;
      size?: LaunchSizeInput;
    }
  ): Promise<CreateResult> {
    if (!this.sessionViews.has(sessionId)) {
      throw new BridgeError('not_found', `Unknown sessionId: ${sessionId}`);
    }

    const options = buildPresetLaunchOptions({
      preset: req.preset,
      cwd: req.cwd,
      size: req.size,
    });

    if (req.idempotencyKey) {
      const claim = this.store.checkIdempotency<CreateResult>('create_window', req.idempotencyKey, {
        sessionId,
        label: req.label ?? null,
        cwd: options?.cwd ?? null,
        preset: req.preset ?? null,
        size: req.size ?? null,
      });

      if (claim.hit) {
        return { ...claim.response, replayed: true };
      }

      try {
        const res = await this.rex.sessionNewWindow({
          sessionId,
          windowLabel: req.label,
          options,
          focus: false,
          idempotencyKey: req.idempotencyKey,
        });
        const ids = extractCreatedIds(res.payload, sessionId);

        await this.refreshSessionView(sessionId);
        await this.waitForBlock(sessionId, ids.blockId);
        const out: CreateResult = { ok: true, ...ids };

        this.store.saveIdempotency('create_window', req.idempotencyKey, claim.digest, out);

        return out;
      } catch (error) {
        mapRexError(error);
      }
    }

    try {
      const res = await this.rex.sessionNewWindow({
        sessionId,
        windowLabel: req.label,
        options,
        focus: false,
      });
      const ids = extractCreatedIds(res.payload, sessionId);

      await this.refreshSessionView(sessionId);
      await this.waitForBlock(sessionId, ids.blockId);

      return { ok: true, ...ids };
    } catch (error) {
      mapRexError(error);
    }
  }

  async splitBlock(
    blockId: string,
    req: {
      direction: 'right' | 'down';
      cwd?: string;
      preset?: AgentKind;
      idempotencyKey?: string;
      size?: LaunchSizeInput;
    }
  ): Promise<CreateResult> {
    const rec = this.requireBlock(blockId);

    if (req.direction !== 'right' && req.direction !== 'down') {
      throw new BridgeError('invalid_request', 'direction must be "right" or "down".');
    }

    // Validate caller-supplied cwd strictly; inherit block cwd without failing on remote/gone dir.
    const explicitOpts = buildPresetLaunchOptions({
      preset: req.preset,
      cwd: req.cwd,
      size: req.size,
    });
    const inheritedCwd = req.cwd === undefined && rec.summary.cwd ? rec.summary.cwd : undefined;
    const options =
      explicitOpts || inheritedCwd
        ? { ...(explicitOpts ?? {}), ...(inheritedCwd ? { cwd: inheritedCwd } : {}) }
        : undefined;

    if (req.idempotencyKey) {
      const claim = this.store.checkIdempotency<CreateResult>('split_block', req.idempotencyKey, {
        blockId,
        direction: req.direction,
        cwd: options?.cwd ?? null,
        preset: req.preset ?? null,
        size: req.size ?? null,
      });

      if (claim.hit) {
        return { ...claim.response, replayed: true };
      }

      try {
        const res = await this.rex.sessionNewSplit({
          sessionId: rec.summary.sessionId,
          anchorId: blockId,
          direction: req.direction,
          options,
          focus: false,
          idempotencyKey: req.idempotencyKey,
        });
        const ids = extractCreatedIds(res.payload, rec.summary.sessionId, rec.summary.windowId);

        await this.refreshSessionView(rec.summary.sessionId);
        await this.waitForBlock(rec.summary.sessionId, ids.blockId);
        const out: CreateResult = { ok: true, ...ids };

        this.store.saveIdempotency('split_block', req.idempotencyKey, claim.digest, out);

        return out;
      } catch (error) {
        mapRexError(error);
      }
    }

    try {
      const res = await this.rex.sessionNewSplit({
        sessionId: rec.summary.sessionId,
        anchorId: blockId,
        direction: req.direction,
        options,
        focus: false,
      });
      const ids = extractCreatedIds(res.payload, rec.summary.sessionId, rec.summary.windowId);

      await this.refreshSessionView(rec.summary.sessionId);
      await this.waitForBlock(rec.summary.sessionId, ids.blockId);

      return { ok: true, ...ids };
    } catch (error) {
      mapRexError(error);
    }
  }

  async renameSession(
    sessionId: string,
    label: string
  ): Promise<{ ok: true; sessionId: string; label: string }> {
    if (!this.sessionViews.has(sessionId)) {
      throw new BridgeError('not_found', `Unknown sessionId: ${sessionId}`);
    }

    try {
      await this.rex.sessionSetLabel(sessionId, label);
      await this.refreshSessionView(sessionId);

      return { ok: true, sessionId, label };
    } catch (error) {
      mapRexError(error);
    }
  }

  async renameWindow(
    windowId: string,
    label: string,
    explicitSessionId?: string
  ): Promise<{ ok: true; sessionId: string; windowId: string; label: string }> {
    const sessionId = this.resolveWindowSessionId(windowId, explicitSessionId);

    try {
      await this.rex.sessionSetWindowLabel(sessionId, windowId, label);
      await this.refreshSessionView(sessionId);

      return { ok: true, sessionId, windowId, label };
    } catch (error) {
      mapRexError(error);
    }
  }

  async renameBlock(
    blockId: string,
    label: string
  ): Promise<{ ok: true; blockId: string; label: string }> {
    const rec = this.requireBlock(blockId);

    try {
      await this.rex.sessionSetBlockLabel(rec.summary.sessionId, blockId, label);
      await this.refreshSessionView(rec.summary.sessionId);

      return { ok: true, blockId, label };
    } catch (error) {
      mapRexError(error);
    }
  }

  async focusSession(sessionId: string): Promise<{
    ok: true;
    sessionId: string;
    windowId: string | null;
    blockId: string | null;
  }> {
    const view = this.sessionViews.get(sessionId);

    if (!view) {
      throw new BridgeError('not_found', `Unknown sessionId: ${sessionId}`);
    }

    const windows = Array.isArray(view.windows) ? view.windows : [];
    const activeWin =
      windows.find((w) => w.window_id === view.active_window_id) ?? windows[0] ?? null;

    if (!activeWin) {
      return { ok: true, sessionId, windowId: null, blockId: null };
    }

    try {
      if (activeWin.focused_block_id) {
        await this.rex.sessionFocusBlock(sessionId, activeWin.focused_block_id);

        return {
          ok: true,
          sessionId,
          windowId: activeWin.window_id,
          blockId: activeWin.focused_block_id,
        };
      }

      await this.rex.sessionFocusWindow(sessionId, activeWin.window_id);

      return { ok: true, sessionId, windowId: activeWin.window_id, blockId: null };
    } catch (error) {
      mapRexError(error);
    }
  }

  async focusWindow(
    windowId: string,
    explicitSessionId?: string
  ): Promise<{ ok: true; sessionId: string; windowId: string }> {
    const sessionId = this.resolveWindowSessionId(windowId, explicitSessionId);

    try {
      await this.rex.sessionFocusWindow(sessionId, windowId);
      await this.refreshSessionView(sessionId);

      return { ok: true, sessionId, windowId };
    } catch (error) {
      mapRexError(error);
    }
  }

  async focusBlock(blockId: string): Promise<{ ok: true; sessionId: string; blockId: string }> {
    const rec = this.requireBlock(blockId);

    try {
      await this.rex.sessionFocusBlock(rec.summary.sessionId, blockId);
      await this.refreshSessionView(rec.summary.sessionId);
      this.reportFocus(blockId);

      return { ok: true, sessionId: rec.summary.sessionId, blockId };
    } catch (error) {
      mapRexError(error);
    }
  }

  async destroySession(
    sessionId: string,
    opts?: { confirmed?: boolean; undoableForSecs?: number }
  ): Promise<{ ok: true; sessionId: string; undoableForSecs: number }> {
    if (!this.sessionViews.has(sessionId)) {
      throw new BridgeError('not_found', `Unknown sessionId: ${sessionId}`);
    }

    const activeBusy = Array.from(this.blocks.values()).find(
      (b) =>
        b.summary.sessionId === sessionId &&
        (b.summary.state === 'working' || b.summary.state === 'blocked')
    );

    if (activeBusy && !opts?.confirmed) {
      throw new BridgeError(
        'confirm_required',
        `Session contains a ${activeBusy.summary.state} block (${activeBusy.summary.blockId}); pass confirmed: true to destroy it.`
      );
    }

    const undoableForSecs = opts?.undoableForSecs ?? DEFAULT_UNDOABLE_FOR_SECS;

    try {
      await this.rex.sessionDestroy(sessionId, undoableForSecs);
      this.rex.forgetSession(sessionId);
      this.sessionViews.delete(sessionId);

      for (const [bid, rec] of this.blocks) {
        if (rec.summary.sessionId === sessionId) {
          this.fitLedger.clearBlock(bid);
          this.store.deleteMeta(bid);
        }
      }

      await this.applySessionViews([]);

      return { ok: true, sessionId, undoableForSecs };
    } catch (error) {
      mapRexError(error);
    }
  }

  async closeWindow(
    windowId: string,
    opts?: { sessionId?: string; confirmed?: boolean; undoableForSecs?: number }
  ): Promise<{ ok: true; sessionId: string; windowId: string; undoableForSecs: number }> {
    const sessionId = this.resolveWindowSessionId(windowId, opts?.sessionId);
    const activeBusy = Array.from(this.blocks.values()).find(
      (b) =>
        b.summary.sessionId === sessionId &&
        b.summary.windowId === windowId &&
        (b.summary.state === 'working' || b.summary.state === 'blocked')
    );

    if (activeBusy && !opts?.confirmed) {
      throw new BridgeError(
        'confirm_required',
        `Window contains a ${activeBusy.summary.state} block (${activeBusy.summary.blockId}); pass confirmed: true to close it.`
      );
    }

    const undoableForSecs = opts?.undoableForSecs ?? DEFAULT_UNDOABLE_FOR_SECS;

    try {
      await this.rex.sessionCloseWindow(sessionId, windowId, undoableForSecs);
      await this.refreshSessionView(sessionId);

      return { ok: true, sessionId, windowId, undoableForSecs };
    } catch (error) {
      mapRexError(error);
    }
  }

  async undoClose(): Promise<{ ok: true; restored: Record<string, unknown> }> {
    try {
      const res = await this.rex.clientUndoClose();
      const restored = res.payload ?? {};
      const sid = typeof restored.session_id === 'string' ? restored.session_id : null;

      if (sid) {
        await this.attachAndApplySession(sid).catch(() => this.refreshSessionView(sid));
      }

      return { ok: true, restored };
    } catch (error) {
      if (
        error instanceof RexRpcError &&
        (error.rexCode === 'not_found' ||
          error.rexCode === 'conflict' ||
          error.status === 404 ||
          error.status === 409)
      ) {
        throw new BridgeError('nothing_to_undo', error.message || 'Nothing available to undo.');
      }

      mapRexError(error);
    }
  }

  async closeBlock(
    blockId: string,
    confirmed?: boolean,
    undoableForSecs?: number
  ): Promise<{
    ok: true;
    blockId: string;
    emptySessionRemaining: boolean;
    undoableForSecs?: number;
  }> {
    const rec = this.requireBlock(blockId);

    if ((rec.summary.state === 'working' || rec.summary.state === 'blocked') && !confirmed) {
      throw new BridgeError(
        'confirm_required',
        `Block is currently ${rec.summary.state}; pass confirmed: true to close it.`
      );
    }

    const sessionId = rec.summary.sessionId;
    const siblingCount = Array.from(this.blocks.values()).filter(
      (b) => b.summary.sessionId === sessionId
    ).length;
    const effectiveUndo = undoableForSecs ?? DEFAULT_UNDOABLE_FOR_SECS;

    try {
      await this.rex.blockClose(sessionId, blockId, effectiveUndo);
      this.fitLedger.clearBlock(blockId);
      this.store.deleteMeta(blockId);
      await this.refreshSessionView(sessionId);

      const remaining = Array.from(this.blocks.values()).filter(
        (b) => b.summary.sessionId === sessionId
      ).length;

      return {
        ok: true,
        blockId,
        emptySessionRemaining: remaining === 0 && siblingCount >= 1,
        undoableForSecs: effectiveUndo,
      };
    } catch (error) {
      mapRexError(error);
    }
  }

  async search(
    opts: {
      query: string;
      scope?: 'all' | 'roster' | 'transcripts';
      limit?: number;
      signal?: AbortSignal;
    },
    callbacks?: SearchStreamCallbacks
  ): Promise<SearchResponse> {
    const startedAt = performance.now();
    const scope = opts.scope ?? 'all';
    const limit = Math.max(1, Math.min(DEFAULT_SEARCH_MAX_HITS, Math.floor(opts.limit ?? 50)));
    const query = opts.query.trim();

    let rosterHits: RosterSearchHit[] = [];
    let transcriptHits: TranscriptSearchHit[] = [];
    let capped = false;

    if (scope === 'all' || scope === 'roster') {
      rosterHits = searchRoster(this.sortedSummaries(), query, limit);

      for (const hit of rosterHits) {
        if (opts.signal?.aborted) {
          break;
        }

        callbacks?.onRosterHit?.(hit);
      }
    }

    if ((scope === 'all' || scope === 'transcripts') && !opts.signal?.aborted) {
      const sources: TranscriptSearchSource[] = [];

      for (const rec of this.blocks.values()) {
        if (rec.transcript) {
          sources.push({
            blockId: rec.summary.blockId,
            title: rec.summary.title,
            agent: rec.summary.agent,
            source: rec.transcript.source,
            filePath: rec.transcript.sessionFile,
          });
        }
      }

      const txResult = await searchTranscriptFiles({
        query,
        sources,
        maxHits: limit,
        maxBytes: DEFAULT_SEARCH_MAX_BYTES,
        maxMs: DEFAULT_SEARCH_MAX_MS,
        signal: opts.signal,
        onHit: callbacks?.onTranscriptHit,
      });

      transcriptHits = txResult.hits;
      capped = txResult.capped;
    }

    return {
      ok: true,
      query,
      scope,
      capped,
      elapsedMs: Math.round(performance.now() - startedAt),
      rosterHits,
      transcriptHits,
    };
  }

  private dispatchApcToSubscriber(
    blockId: string,
    rec: LiveBlockRecord,
    callbacks: TerminalSubscriptionCallbacks,
    apc: RexApcMessage
  ): void {
    if (apc.type === 'resize') {
      const meta = {
        blockId,
        cols: typeof apc.cols === 'number' ? apc.cols : undefined,
        rows: typeof apc.rows === 'number' ? apc.rows : undefined,
      };

      if (meta.cols) {
        rec.size.cols = meta.cols;
        rec.summary.cols = meta.cols;
      }

      if (meta.rows) {
        rec.size.rows = meta.rows;
        rec.summary.rows = meta.rows;
      }

      // Ignore stale apc.owner in favor of control event block_owner_changed.
      callbacks.onMeta(meta);
    } else if (apc.type === 'child_exited') {
      const code =
        typeof apc.exit_code === 'number' && Number.isFinite(apc.exit_code) ? apc.exit_code : 0;

      callbacks.onMeta({
        blockId,
        exited: {
          code,
          ...(typeof apc.signal === 'string' ? { signal: apc.signal } : {}),
        },
      });
    }
  }

  private async acquireFitSubscriber(
    blockId: string,
    rec: LiveBlockRecord,
    subscriberId: string,
    cols?: number,
    rows?: number
  ): Promise<void> {
    const size = cols && rows && cols > 0 && rows > 0 ? { cols, rows } : null;
    const { shouldOwn, desiredSize } = this.fitLedger.enter(blockId, subscriberId, size);

    try {
      // Invariant O2: send resize BEFORE own_block so size switch coincides with ownership.
      if (desiredSize) {
        await this.rex.terminalResize(
          rec.summary.sessionId,
          blockId,
          desiredSize.cols,
          desiredSize.rows
        );
        rec.size.cols = desiredSize.cols;
        rec.size.rows = desiredSize.rows;
        rec.summary.cols = desiredSize.cols;
        rec.summary.rows = desiredSize.rows;
      }

      if (shouldOwn) {
        await this.rex.ownBlock(rec.summary.sessionId, blockId, 'take');
        rec.summary.ownerClientId = this.rex.currentClientId;
        this.emitBlockUpsert(rec.summary);
      }
    } catch (error) {
      this.fitLedger.leave(blockId, subscriberId);
      mapRexError(error);
    }
  }

  private async releaseFitSubscriber(
    blockId: string,
    sessionId: string,
    subscriberId: string
  ): Promise<void> {
    const { shouldDisown, fallbackSize } = this.fitLedger.leave(blockId, subscriberId);

    if (shouldDisown) {
      await this.ownBlock(blockId, 'release');

      return;
    }

    if (fallbackSize) {
      const rec = this.blocks.get(blockId);

      await this.rex.terminalResize(sessionId, blockId, fallbackSize.cols, fallbackSize.rows);

      if (rec) {
        rec.size.cols = fallbackSize.cols;
        rec.size.rows = fallbackSize.rows;
        rec.summary.cols = fallbackSize.cols;
        rec.summary.rows = fallbackSize.rows;
      }
    }
  }

  private async waitForStreamLive(active: ActiveUpstreamStream, timeoutMs: number): Promise<void> {
    if (active.stream.isLive) {
      return;
    }

    let timer: ReturnType<typeof setTimeout> | null = null;

    try {
      await Promise.race([
        active.livePromise,
        new Promise<void>((_resolve, reject) => {
          timer = setTimeout(() => {
            reject(new Error('Timed out waiting for initial resize APC on terminal data stream.'));
          }, timeoutMs);
        }),
      ]);
    } finally {
      if (timer) {
        clearTimeout(timer);
      }
    }
  }

  async subscribeTerminal(
    blockId: string,
    opts: { mode: 'watch' | 'fit'; cols?: number; rows?: number; replayLines?: number },
    callbacks: TerminalSubscriptionCallbacks
  ): Promise<() => void> {
    const rec = this.requireBlock(blockId);
    const fitSubId = opts.mode === 'fit' ? `fit:${this.nextFitSubscriberId++}` : null;
    const maxHoldBytes = this.engineOpts.spliceTimings?.maxHoldBytes ?? MAX_SPLICE_HOLD_BYTES;
    const seekTimeoutMs =
      this.engineOpts.spliceTimings?.seekTimeoutMs ?? DEFAULT_SPLICE_SEEK_TIMEOUT_MS;

    if (fitSubId) {
      await this.acquireFitSubscriber(blockId, rec, fitSubId, opts.cols, opts.rows);
    }

    const subEntry: StreamSubscriberEntry = {
      callbacks,
      mode: 'holding',
      held: [],
      heldBytes: 0,
      maxHoldBytes,
      overflowed: false,
    };

    const removeSubscriber = () => {
      const entry = this.upstreamStreams.get(blockId);

      if (!entry) {
        return;
      }

      entry.subscribers.delete(subEntry);

      if (entry.subscribers.size === 0) {
        this.upstreamStreams.delete(blockId);
        // Send WS close 1000 ONLY when last subscriber unsubscribes.
        entry.stream.unsubscribe();
      }
    };

    // §1.4 Splice step 1: open data.connect FIRST, before calling terminal.format.
    let active = this.upstreamStreams.get(blockId);

    if (!active) {
      const subscribers = new Set<StreamSubscriberEntry>();
      let resolveLive!: () => void;
      let rejectLive!: (error: Error) => void;
      const livePromise = new Promise<void>((resolve, reject) => {
        resolveLive = resolve;
        rejectLive = reject;
      });

      // Prevent unhandledRejection if stream.start() throws before waitForStreamLive awaits it.
      livePromise.catch(() => {});
      const entryRef: ActiveUpstreamStream = {
        stream: null as unknown as RexTerminalStream,
        subscribers,
        blockId,
        livePromise,
        resolveLive,
        rejectLive,
        liveSettled: false,
      };
      const stream = new RexTerminalStream({
        unixPath: this.config.rexUrl ? undefined : this.config.rexUnix,
        url: this.config.rexUrl ?? undefined,
        duplicateBackoffMs: this.engineOpts.duplicateBackoffMs,
        fetchTicket: async () => {
          const res = await this.rex.dataConnect(rec.summary.sessionId, blockId);

          return res.payload.ticket;
        },
        onVt: (chunk, consumedAfter) => {
          for (const sub of subscribers) {
            if (sub.mode === 'live') {
              sub.callbacks.onData(chunk);
            } else if (!sub.overflowed) {
              sub.heldBytes += chunk.byteLength;

              if (sub.heldBytes > sub.maxHoldBytes) {
                sub.overflowed = true;
                sub.held.length = 0;
              } else {
                sub.held.push({ kind: 'vt', chunk, offset: consumedAfter });
              }
            }
          }
        },
        onApc: (apc, consumedAfter) => {
          if (apc.type === 'resize' && !entryRef.liveSettled) {
            entryRef.liveSettled = true;
            entryRef.resolveLive();
          }

          if (apc.type === 'resize') {
            if (typeof apc.cols === 'number') {
              rec.size.cols = apc.cols;
              rec.summary.cols = apc.cols;
            }

            if (typeof apc.rows === 'number') {
              rec.size.rows = apc.rows;
              rec.summary.rows = apc.rows;
            }
          }

          for (const sub of subscribers) {
            if (sub.mode === 'live') {
              this.dispatchApcToSubscriber(blockId, rec, sub.callbacks, apc);
            } else if (!sub.overflowed) {
              sub.held.push({ kind: 'apc', apc, offset: consumedAfter });
            }
          }
        },
        onUnknownApc: (apc) => {
          this.rex.recordWireMismatch(`unknown_apc_type: ${apc.type}`);
        },
        onProtocolViolation: (reason) => {
          this.rex.recordWireMismatch(`data_protocol_violation: ${reason}`);
        },
        onError: (error) => {
          if (!entryRef.liveSettled) {
            entryRef.liveSettled = true;
            entryRef.rejectLive(error);
          }

          for (const sub of subscribers) {
            sub.callbacks.onError(error.message);
          }
        },
      });

      entryRef.stream = stream;
      active = entryRef;
      this.upstreamStreams.set(blockId, active);
      subscribers.add(subEntry);

      try {
        await stream.start();
      } catch (error) {
        removeSubscriber();

        if (fitSubId) {
          void this.releaseFitSubscriber(blockId, rec.summary.sessionId, fitSubId).catch(() => {});
        }

        throw new BridgeError(
          'rex_unavailable',
          error instanceof Error ? error.message : 'Failed to open terminal data stream.'
        );
      }
    } else {
      active.subscribers.add(subEntry);
    }

    try {
      // §1.4 Splice step 2: wait until framer has passed GHOSTSNP and seen initial resize APC.
      await this.waitForStreamLive(active, seekTimeoutMs);

      // §1.4 Splice step 3: up to 4 fenced format + modes + size + 10 ms quiet attempts.
      const splice = await runFencedSplice({
        initialLines: opts.replayLines ?? 2000,
        fallbackCols: rec.size.cols,
        fallbackRows: rec.size.rows,
        fallbackOwner: rec.summary.ownerClientId,
        getConsumed: () => active.stream.bytesConsumed,
        getHeld: () => subEntry.held,
        isOverflowed: () => subEntry.overflowed,
        fetchFormat: async (_lines, maxBytes) => {
          // Pin P5: use max_bytes (<= 983040) + safe extra_* flags (never extra_modes: true).
          const fmtRes = await this.rex.terminalFormat(rec.summary.sessionId, blockId, {
            format: 'vt',
            unwrap: true,
            maxBytes,
            extraCursor: true,
            extraScrollingRegion: true,
            extraStyle: true,
            extraModes: false,
          });

          return { content: fmtRes.payload.content ?? '' };
        },
        fetchModes: async () =>
          (await this.rex.terminalModes(rec.summary.sessionId, blockId)).payload,
        fetchSize: async () =>
          (await this.rex.terminalSize(rec.summary.sessionId, blockId)).payload,
        timings: this.engineOpts.spliceTimings,
      });

      rec.modes = splice.modes;
      rec.summary.mode2004 = splice.modes.bracketedPaste2004;
      rec.size.cols = splice.cols;
      rec.size.rows = splice.rows;
      rec.summary.cols = splice.cols;
      rec.summary.rows = splice.rows;
      rec.snapshotSeq += 1;

      // §1.4 Splice step 4: commit seed + held bytes/events strictly after c0, then go live.
      const initialBytes = new TextEncoder().encode(splice.seedContent);

      subEntry.held = [];
      subEntry.heldBytes = 0;

      callbacks.onReady(
        {
          blockId,
          cols: splice.cols,
          rows: splice.rows,
          mode2004: splice.modes.bracketedPaste2004,
          altScreen: splice.modes.altScreen,
          ownerClientId: splice.ownerClientId,
          snapshotSeq: rec.snapshotSeq,
          reset: true,
        },
        initialBytes
      );

      if (splice.foldedExit) {
        callbacks.onMeta({ blockId, exited: splice.foldedExit });
      }

      for (const item of splice.tail) {
        if (item.kind === 'vt') {
          callbacks.onData(item.chunk);
        } else {
          this.dispatchApcToSubscriber(blockId, rec, callbacks, item.apc);
        }
      }

      subEntry.mode = 'live';
    } catch (error) {
      removeSubscriber();

      if (fitSubId) {
        void this.releaseFitSubscriber(blockId, rec.summary.sessionId, fitSubId).catch(() => {});
      }

      mapRexError(error);
    }

    let cleaned = false;

    return () => {
      if (cleaned) {
        return;
      }

      cleaned = true;
      removeSubscriber();

      if (fitSubId) {
        void this.releaseFitSubscriber(blockId, rec.summary.sessionId, fitSubId).catch(() => {});
      }
    };
  }

  subscribeTranscript(blockId: string): () => void {
    const rec = this.blocks.get(blockId);

    if (!rec?.transcript) {
      return () => {};
    }

    let entry = this.transcriptWatchers.get(blockId);

    if (!entry) {
      const stop = watchTranscriptFile(blockId, rec.transcript, {
        onAppend: (turns) => {
          const last = turns[turns.length - 1];

          if (last?.text) {
            rec.summary.lastWords = truncateLastWords(last.text);
          }

          this.emit({ t: 'transcript_append', blockId, turns });
        },
        onUpdate: (turn) => {
          this.emit({ t: 'transcript_update', blockId, turn });
        },
      });

      entry = { refCount: 1, stop };
      this.transcriptWatchers.set(blockId, entry);
    } else {
      entry.refCount += 1;
    }

    let released = false;

    return () => {
      if (released) {
        return;
      }

      released = true;
      const current = this.transcriptWatchers.get(blockId);

      if (!current) {
        return;
      }

      current.refCount -= 1;

      if (current.refCount <= 0) {
        this.transcriptWatchers.delete(blockId);
        current.stop();
      }
    };
  }

  async getVoicePlace(): Promise<VoicePlaceState> {
    this.cachedVoicePlace = await this.voice.getPlace();

    return this.cachedVoicePlace;
  }

  getVoiceToken(
    device: string | null,
    kind: string | null,
    requestHost?: string | null
  ): Promise<VoiceTokenResponse> {
    return this.voice.getToken(device, kind, requestHost);
  }

  async claimVoice(): Promise<VoiceClaimResponse> {
    const res = await this.voice.claim();

    this.cachedVoicePlace = await this.voice.getPlace();
    this.emit({ t: 'voice_place', voice: this.cachedVoicePlace });

    return res;
  }

  async wakeVoice(body?: { audio?: 'keep' }): Promise<VoiceClaimResponse> {
    const res = await this.voice.wake(body);

    this.cachedVoicePlace = await this.voice.getPlace();
    this.emit({ t: 'voice_place', voice: this.cachedVoicePlace });

    return res;
  }

  async attachVoice(
    req: VoiceAttachRequest,
    target?: VoiceAttachTarget
  ): Promise<VoiceAttachResponse> {
    const res = await this.voice.attach(req, target);

    for (const rec of this.blocks.values()) {
      const attached = res.mode === 'session' && res.blockId === rec.summary.blockId;

      if (rec.summary.voiceAttached !== attached) {
        rec.summary.voiceAttached = attached;
        this.emitBlockUpsert(rec.summary);
      }
    }

    this.cachedVoicePlace = await this.voice.getPlace();
    this.emit({ t: 'voice_place', voice: this.cachedVoicePlace });

    return res;
  }

  async stopVoiceAgent(req: {
    blockId?: string;
    confirmed?: boolean;
  }): Promise<VoiceStopAgentResponse> {
    const targetBlockId = req.blockId ?? this.voice.currentAttachment.attachedBlockId;

    if (!targetBlockId) {
      throw new BridgeError('not_found', 'No attached blockId specified for stop-agent.');
    }

    await this.sendKey(targetBlockId, 'escape');

    return {
      ok: true,
      blockId: targetBlockId,
      action: 'guarded_esc',
      message: 'Sent guarded Escape key to agent pane.',
    };
  }

  getVoiceTranscript(): Promise<VoiceTranscriptResponse> {
    return this.voice.getTranscript();
  }

  getInitialVoiceCaptions(): VoiceCaptionSegment[] {
    return [];
  }

  dictate(request: Request): Promise<DictateResponse> {
    return this.transcriber.handleRequest(request);
  }
}

export function extractPlainTextTail(vt: string): string {
  const lines = stripAnsi(vt)
    .split('\n')
    .filter((l) => l.trim().length > 0);

  return lines[lines.length - 1]?.trim() ?? '';
}
