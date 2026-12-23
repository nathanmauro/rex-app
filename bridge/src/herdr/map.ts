// Pure hc-to-wire mapping: raw core terminals in, frozen-enum `BlockSummary` records out.

import type { BackendKind } from '../backend.ts';
import type {
  AgentKind,
  BlockActivity,
  BlockMeta,
  BlockState,
  BlockSummary,
  PromptCard,
  PromptKind,
} from '../types.ts';
import { truncateLastWords } from '../types.ts';

export interface HerdrRawStatus {
  state?: string;
  app?: string;
  msg?: string;
  title?: string;
  kind?: string | null;
  progress?: number | null;
}

export interface HerdrRawForeground {
  pid?: number;
  name?: string;
  argv?: string[];
  cwd?: string;
}

export interface HerdrRawTerminal {
  address: string;
  name: string | null;
  title: string | null;
  cwd: string;
  state: string;
  status: HerdrRawStatus | null;
  statusMs: number | null;
  turn: number;
  labels: Record<string, string>;
  cols: number;
  rows: number;
  createdMs: number;
  finishedMs: number | null;
  exitCode: number | null;
  pid: number | null;
  foreground: HerdrRawForeground | null;
  argv: string[];
  screen: string | null;
}

function asObject(value: unknown): Record<string, unknown> | null {
  return value && typeof value === 'object' && !Array.isArray(value)
    ? (value as Record<string, unknown>)
    : null;
}

function asString(value: unknown): string | null {
  return typeof value === 'string' ? value : null;
}

function asNumber(value: unknown): number | null {
  return typeof value === 'number' && Number.isFinite(value) ? value : null;
}

export function normalizeRawTerminal(
  raw: Record<string, unknown>,
  fallbackAddr?: string
): HerdrRawTerminal | null {
  const address = asString(raw.address) || asString(raw.terminal) || fallbackAddr || '';

  if (!address) {
    return null;
  }

  const status = asObject(raw.status);
  const foreground = asObject(raw.foreground);
  const labelsRaw = asObject(raw.labels) ?? {};
  const labels: Record<string, string> = {};

  for (const [key, value] of Object.entries(labelsRaw)) {
    if (typeof value === 'string') {
      labels[key] = value;
    }
  }

  return {
    address,
    name: asString(raw.name),
    title: asString(raw.title),
    cwd: asString(raw.cwd) ?? '',
    state: asString(raw.state) ?? 'live',
    status: status ? ({ ...status } as HerdrRawStatus) : null,
    statusMs: asNumber(raw.status_ms),
    turn: asNumber(raw.turn) ?? 0,
    labels,
    cols: (asNumber(raw.cols) ?? 0) > 0 ? Math.round(raw.cols as number) : 120,
    rows: (asNumber(raw.rows) ?? 0) > 0 ? Math.round(raw.rows as number) : 36,
    createdMs: asNumber(raw.created_ms) ?? 0,
    finishedMs: asNumber(raw.finished_ms),
    exitCode: asNumber(raw.exit_code),
    pid: asNumber(raw.pid),
    foreground: foreground ? ({ ...foreground } as HerdrRawForeground) : null,
    argv: Array.isArray(raw.argv) ? raw.argv.filter((a): a is string => typeof a === 'string') : [],
    screen: asString(raw.screen),
  };
}

/** Strips braille spinner glyphs and collapses whitespace so spinner ticks compare equal. */
export function normalizeHerdrTitle(raw: string | null | undefined): string {
  return (raw ?? '')
    .replace(/[\u2800-\u28FF]/g, '')
    .replace(/\s+/g, ' ')
    .trim();
}

function baseName(token: string): string {
  const trimmed = token.trim().toLowerCase();
  const slash = trimmed.lastIndexOf('/');

  return slash >= 0 ? trimmed.slice(slash + 1) : trimmed;
}

const SEMVER_BIN_RE = /^\d+\.\d+\.\d+(?:[-+][\w.-]+)?$/;

/** Maps a Herdr app/process token onto the frozen `AgentKind`; `null` when it is not an agent. */
export function classifyHerdrApp(token: string | null | undefined): AgentKind | null {
  if (!token) {
    return null;
  }

  const base = baseName(token);

  if (base === 'claude-code' || base === 'claude' || SEMVER_BIN_RE.test(base)) {
    return 'claude';
  }

  if (base === 'codex' || base.startsWith('codex-')) {
    return 'codex';
  }

  if (base === 'antigravity' || base === 'agy' || base === 'antigravity-cli') {
    return 'agy';
  }

  return null;
}

/**
 * `claude-code -> claude`, `codex -> codex`, `antigravity -> agy`, anything else `shell`
 * with the raw name preserved in `agentApp`.
 */
export function classifyAgentKind(
  raw: HerdrRawTerminal,
  layoutApp?: string | null
): { agent: AgentKind; agentApp: string } {
  const candidates = [raw.status?.app, layoutApp, raw.foreground?.name, raw.argv[0]];

  for (const candidate of candidates) {
    const agent = classifyHerdrApp(candidate);

    if (agent) {
      return { agent, agentApp: candidate!.trim() };
    }
  }

  const display =
    raw.status?.app?.trim() ||
    layoutApp?.trim() ||
    raw.foreground?.name?.trim() ||
    (raw.argv[0] ? baseName(raw.argv[0]) : '') ||
    'shell';

  return { agent: 'shell', agentApp: display };
}

/** Total state mapper ending in `idle`; never invents a `BlockState` case. */
export function mapHerdrState(raw: HerdrRawTerminal): BlockState {
  if (raw.state !== 'live') {
    // Exited terminals retain `lastExit` without flooding `Needs You` with closed-tab history.
    return 'idle';
  }

  const word = raw.status?.state?.trim().toLowerCase() ?? '';

  switch (word) {
    case 'working':
    case 'running':
    case 'busy':
      return 'working';
    case 'done':
      return 'done';
    case 'blocked':
    case 'waiting':
    case 'permission':
    case 'needs_approval':
      return 'blocked';
    case 'error':
    case 'failed':
      return 'error';
    default:
      return 'idle';
  }
}

export function mapBlockedKind(raw: HerdrRawTerminal, state: BlockState): PromptKind | null {
  if (state !== 'blocked') {
    return null;
  }

  const kind = raw.status?.kind?.trim().toLowerCase();

  if (kind === 'permission' || kind === 'question' || kind === 'auth') {
    return kind;
  }

  return raw.status?.state?.toLowerCase() === 'permission' ? 'permission' : null;
}

/** Everything the provider keeps per terminal. Handles are fields here, never parsed back. */
export interface HerdrRecord {
  blockId: string;
  addr: string;
  createdMs: number;
  machine: string | null;
  localIo: boolean;
  raw: HerdrRawTerminal;
  /** Normalized title (spinner glyphs removed). */
  title: string;
  sessionId: string;
  windowId: string;
  spaceId: string | null;
  tabId: string | null;
  sessionLabel: string;
  windowLabel: string;
  layoutApp: string | null;
  repo: string | null;
  branch: string | null;
  dirty: boolean;
  diffAdded: number;
  diffRemoved: number;
  hasTranscript: boolean;
  transcriptProfile: string | null;
  meta: BlockMeta;
  customName: string | null;
  ownerClientId: string | null;
  mode2004: boolean;
  altScreen: boolean;
  prompt: PromptCard | null;
  /** The spinner line last read off a watched, working pane. */
  activity: BlockActivity | null;
  updatedAt: string;
  snapshotSeq: number;
}

export const HERDR_BACKEND: BackendKind = 'herdr';

function safeLastWords(raw: HerdrRawTerminal): string {
  const status = raw.status;

  if (!status) {
    return '';
  }

  if (status.kind === 'auth') {
    return 'waiting';
  }

  return truncateLastWords(status.msg ?? '');
}

const DRAWER_NAME_RE = /^drawer-[0-9a-f]{12,}$/;

/** Herdr names a space's drawer shell `drawer-<hash>`; say which folder it belongs to instead. */
export function friendlyTerminalName(name: string | null | undefined, cwd: string): string {
  const trimmed = name?.trim() ?? '';

  if (!DRAWER_NAME_RE.test(trimmed)) {
    return trimmed;
  }

  const folder = cwd.split('/').filter(Boolean).pop();

  return folder ? `Drawer · ${folder}` : 'Drawer';
}

const AGENT_TITLES: Partial<Record<AgentKind, string>> = {
  claude: 'Claude',
  codex: 'Codex',
  agy: 'Antigravity',
};

/** An agent's process name is no title: Claude's binary is its version number (`2.1.341`). */
function processTitle(name: string | null | undefined): string {
  const agent = classifyHerdrApp(name);

  return (agent && AGENT_TITLES[agent]) || name?.trim() || '';
}

/** Until the program sets a title, a pane in a tab goes by the tab's name. */
export function displayTitle(rec: HerdrRecord): string {
  return (
    rec.customName ||
    friendlyTerminalName(rec.raw.name, rec.raw.cwd) ||
    rec.title ||
    normalizeHerdrTitle(rec.raw.status?.title) ||
    (rec.tabId ? rec.windowLabel : '') ||
    processTitle(rec.raw.foreground?.name) ||
    rec.addr
  );
}

/** Builds the wire record. Field order is fixed so JSON comparison is a valid deep-equal. */
export function toWire(rec: HerdrRecord): BlockSummary {
  const state = mapHerdrState(rec.raw);
  const { agent, agentApp } = classifyAgentKind(rec.raw, rec.layoutApp);
  const progress = rec.raw.status?.progress;

  return {
    blockId: rec.blockId,
    sessionId: rec.sessionId,
    windowId: rec.windowId,
    sessionLabel: rec.sessionLabel,
    windowLabel: rec.windowLabel,
    title: displayTitle(rec),
    agent,
    agentApp,
    state,
    blockedKind: mapBlockedKind(rec.raw, state),
    progress: typeof progress === 'number' && Number.isFinite(progress) ? progress : null,
    lastWords: safeLastWords(rec.raw),
    cwd: rec.raw.foreground?.cwd || rec.raw.cwd,
    repo: rec.repo,
    branch: rec.branch,
    dirty: rec.dirty,
    diffAdded: rec.diffAdded,
    diffRemoved: rec.diffRemoved,
    ports: [],
    hasTranscript: rec.hasTranscript,
    transcriptProfile: rec.transcriptProfile,
    voiceAttached: false,
    lastExit: rec.raw.exitCode,
    mode2004: rec.mode2004,
    cols: rec.raw.cols,
    rows: rec.raw.rows,
    ownerClientId: rec.ownerClientId,
    updatedAt: rec.updatedAt,
    prompt: rec.prompt,
    elevatedChildStatus: false,
    flavor: 'terminal',
    pinned: rec.meta.pinned,
    muted: rec.meta.muted,
    unread: rec.meta.unread,
    unreadCount: rec.meta.unreadCount,
    backend: HERDR_BACKEND,
    remoteHost: rec.machine,
    herdrTerminalId: rec.addr,
    herdrSpaceId: rec.spaceId ?? undefined,
    herdrTabId: rec.tabId ?? undefined,
    supportsGuestTyping: rec.raw.state === 'live',
    supportsResize: rec.raw.state === 'live',
    // A pane that stopped working between reads must not keep showing its last line.
    activity: state === 'working' ? rec.activity : null,
  };
}

/** Initial `updatedAt`: the last time core says something meaningful happened. */
export function initialUpdatedAt(raw: HerdrRawTerminal, nowMs: number): string {
  const ms = raw.finishedMs ?? raw.statusMs ?? (raw.createdMs > 0 ? raw.createdMs : nowMs);

  return new Date(ms).toISOString();
}
