// OSC 7501 program_status normalizer, canonical Pulse sort, counts, and Rex layout rect normalizer.

import type { RexLayerView, RexSessionView, RexWindowView } from './rex-client.ts';
import type {
  AgentKind,
  BlockState,
  BlockSummary,
  OscStatusRecord,
  PaneRect,
  ProcessInfo,
  ProcessNode,
  PromptKind,
  SessionGroup,
  StateCounts,
  WindowGroup,
} from './types.ts';
import { redactSecrets } from './types.ts';

export const STATE_URGENCY: Record<BlockState, number> = {
  blocked: 0,
  error: 1,
  working: 2,
  done: 3,
  idle: 4,
};

export interface RawOscRecord {
  id?: string | null;
  state?: string;
  kind?: string | null;
  app?: string;
  effective_app?: string;
  progress?: number | null;
  title?: string | null;
  msg?: string | null;
  /** Legacy fallback for older fixtures/tests; canonical rev-37 wire field is `msg`. */
  message?: string | null;
  updated_at?: string;
  owner?: {
    pid?: number;
    name?: string;
  } | null;
}

export interface NormalizedProgramStatus {
  state: BlockState;
  blockedKind: PromptKind | null;
  progress: number | null;
  agent: AgentKind;
  agentApp: string;
  title: string | null;
  message: string | null;
  updatedAt: string | null;
  elevatedChildStatus: boolean;
  records: OscStatusRecord[];
}

export function normalizeBlockState(raw: string | undefined): BlockState {
  switch (raw?.toLowerCase()) {
    case 'blocked':
      return 'blocked';
    case 'error':
    case 'failed':
      return 'error';
    case 'working':
    case 'running':
    case 'busy':
      return 'working';
    case 'done':
    case 'completed':
    case 'success':
      return 'done';
    default:
      return 'idle';
  }
}

export function normalizePromptKind(raw: string | null | undefined): PromptKind | null {
  switch (raw?.toLowerCase()) {
    case 'permission':
      return 'permission';
    case 'question':
      return 'question';
    case 'auth':
      return 'auth';
    default:
      return null;
  }
}

export function classifyAgentKind(
  app: string | null | undefined,
  processInfo?: ProcessInfo | null
): { agent: AgentKind; agentApp: string } {
  const candidates = [
    app,
    processInfo?.foreground?.argv0,
    processInfo?.foreground?.name,
    processInfo?.foreground?.path,
  ]
    .filter((v): v is string => typeof v === 'string' && v.trim().length > 0)
    .map((v) => v.trim());

  const combined = candidates.join(' ').toLowerCase();
  const primaryApp = (app && app.trim()) || processInfo?.foreground?.name || 'zsh';

  if (combined.includes('claude')) {
    return { agent: 'claude', agentApp: app?.trim() || 'claude-code' };
  }

  if (combined.includes('codex')) {
    return { agent: 'codex', agentApp: app?.trim() || 'codex' };
  }

  if (combined.includes('antigravity') || /\bagy\b/.test(combined) || combined.endsWith('/agy')) {
    return { agent: 'agy', agentApp: app?.trim() || 'antigravity' };
  }

  return { agent: 'shell', agentApp: primaryApp };
}

export function collectLiveOwners(processInfo: ProcessInfo | null | undefined): ProcessNode[] {
  if (!processInfo) {
    return [];
  }

  const nodes: ProcessNode[] = [];
  const seen = new Set<number>();

  const push = (node: ProcessNode | null | undefined) => {
    if (!node || typeof node.pid !== 'number' || node.pid <= 0 || seen.has(node.pid)) {
      return;
    }

    seen.add(node.pid);
    nodes.push(node);
  };

  push(processInfo.foreground);
  push(processInfo.child);

  for (const anc of processInfo.ancestors ?? []) {
    push(anc);
  }

  return nodes;
}

function ownerMatchesLiveTree(
  ownerPid: number,
  ownerName: string,
  liveOwners: readonly ProcessNode[]
): boolean {
  // When no live process snapshot is available, avoid falsely dropping records.
  if (liveOwners.length === 0) {
    return true;
  }

  if (ownerPid <= 0) {
    return false;
  }

  const match = liveOwners.find((node) => node.pid === ownerPid);

  if (!match) {
    return false;
  }

  if (!ownerName) {
    return true;
  }

  const normalizedOwner = ownerName.trim().toLowerCase();
  const names = [match.name, match.argv0]
    .filter((v): v is string => typeof v === 'string' && v.length > 0)
    .map((v) => v.replace(/^-/, '').trim().toLowerCase());

  if (names.length === 0) {
    return true;
  }

  return names.includes(normalizedOwner);
}

function parseTimestampMs(iso: string | null | undefined): number {
  if (!iso) {
    return 0;
  }

  const ms = Date.parse(iso);

  return Number.isNaN(ms) ? 0 : ms;
}

function toIsoUtc(raw: string | undefined, fallbackIso: string): string {
  if (!raw) {
    return fallbackIso;
  }

  const ms = Date.parse(raw);

  if (Number.isNaN(ms)) {
    return fallbackIso;
  }

  return new Date(ms).toISOString();
}

/**
 * Normalizes Rex `com.superlogical.terminal.program_status` (`{ records: [...] }`):
 * 1. Filters stale child records (`id` set) whose `owner.pid` / `owner.name` no longer match
 *    the live process tree (marking them `stale: true` in returned history).
 * 2. Also checks root record staleness when a completely different process took over the pane.
 * 3. Elevates any active `blocked` child record over an `idle` (or lower-urgency) root record.
 */
export function normalizeProgramStatus(
  rawRecords: readonly RawOscRecord[] | null | undefined,
  processInfo: ProcessInfo | null | undefined,
  fallbackNow = new Date().toISOString()
): NormalizedProgramStatus {
  const liveOwners = collectLiveOwners(processInfo);
  const input = Array.isArray(rawRecords) ? rawRecords : [];

  const records: OscStatusRecord[] = input.map((rec) => {
    const id = typeof rec.id === 'string' && rec.id.length > 0 ? rec.id : null;
    const ownerPid = typeof rec.owner?.pid === 'number' ? rec.owner.pid : 0;
    const ownerName = typeof rec.owner?.name === 'string' ? rec.owner.name : '';
    const app = typeof rec.app === 'string' ? rec.app : '';
    const effectiveApp =
      typeof rec.effective_app === 'string' && rec.effective_app ? rec.effective_app : app;
    const state = normalizeBlockState(rec.state);
    const kind = state === 'blocked' ? normalizePromptKind(rec.kind) : null;
    const progress =
      typeof rec.progress === 'number' && Number.isFinite(rec.progress)
        ? Math.max(0, Math.min(100, Math.round(rec.progress)))
        : null;
    const title =
      typeof rec.title === 'string' && rec.title.length > 0 ? redactSecrets(rec.title) : null;
    const rawMsg =
      typeof rec.msg === 'string' && rec.msg.length > 0
        ? rec.msg
        : typeof rec.message === 'string' && rec.message.length > 0
          ? rec.message
          : null;
    const message = rawMsg !== null ? redactSecrets(rawMsg) : null;
    const updatedAt = toIsoUtc(rec.updated_at, fallbackNow);

    // Child records (id !== null) lingering after owner exits MUST be flagged stale.
    // Root records with a dead/mismatched owner PID that claim working/blocked are also stale.
    let stale = false;

    if (liveOwners.length > 0 && ownerPid > 0) {
      const alive = ownerMatchesLiveTree(ownerPid, ownerName, liveOwners);

      if (!alive && (id !== null || state === 'working' || state === 'blocked')) {
        stale = true;
      }
    } else if (liveOwners.length > 0 && id !== null && ownerPid === 0) {
      stale = true;
    }

    return {
      id,
      state,
      kind,
      app,
      effectiveApp,
      progress,
      ...(title !== null ? { title } : {}),
      message,
      updatedAt,
      ownerPid,
      ownerName,
      stale,
      elevated: false,
    };
  });

  const active = records.filter((rec) => !rec.stale);
  const activeRoots = active
    .filter((rec) => rec.id === null)
    .sort((a, b) => parseTimestampMs(b.updatedAt) - parseTimestampMs(a.updatedAt));
  const activeChildren = active
    .filter((rec) => rec.id !== null)
    .sort((a, b) => {
      const urg = STATE_URGENCY[a.state] - STATE_URGENCY[b.state];

      if (urg !== 0) {
        return urg;
      }

      return parseTimestampMs(b.updatedAt) - parseTimestampMs(a.updatedAt);
    });

  const root = activeRoots[0] ?? null;
  const blockedChild = activeChildren.find((rec) => rec.state === 'blocked') ?? null;
  const errorChild = activeChildren.find((rec) => rec.state === 'error') ?? null;
  const workingChild = activeChildren.find((rec) => rec.state === 'working') ?? null;

  let winner: OscStatusRecord | null = root;
  let elevatedChildStatus = false;

  if (blockedChild && (!root || root.state !== 'blocked')) {
    winner = blockedChild;
    blockedChild.elevated = true;
    elevatedChildStatus = true;
  } else if (errorChild && (!root || STATE_URGENCY[root.state] > STATE_URGENCY.error)) {
    winner = errorChild;
    errorChild.elevated = true;
    elevatedChildStatus = true;
  } else if (workingChild && (!root || root.state === 'idle' || root.state === 'done')) {
    winner = workingChild;
    workingChild.elevated = true;
    elevatedChildStatus = true;
  } else if (!winner && activeChildren[0]) {
    winner = activeChildren[0];
  }

  if (!winner) {
    const inferredState: BlockState =
      typeof processInfo?.lastExit === 'number' && processInfo.lastExit !== 0 ? 'error' : 'idle';
    const classified = classifyAgentKind(null, processInfo);

    return {
      state: inferredState,
      blockedKind: null,
      progress: null,
      agent: classified.agent,
      agentApp: classified.agentApp,
      title: null,
      message: null,
      updatedAt: null,
      elevatedChildStatus: false,
      records,
    };
  }

  const classified = classifyAgentKind(winner.effectiveApp || winner.app, processInfo);

  return {
    state: winner.state,
    blockedKind: winner.state === 'blocked' ? winner.kind : null,
    progress: winner.progress,
    agent: classified.agent,
    agentApp: classified.agentApp,
    title: winner.title ?? null,
    message: winner.message,
    updatedAt: winner.updatedAt,
    elevatedChildStatus,
    records,
  };
}

/**
 * Canonical Pulse sort comparator:
 * 1. `pinned === true` first, ordered internally by urgency (`blocked -> error -> working -> done -> idle`),
 *    then `updatedAt` desc, then full `blockId` asc.
 * 2. Unpinned blocks in order `blocked -> error -> working -> done -> idle`,
 *    then `updatedAt` desc, then full `blockId` asc.
 */
export function compareBlocksPulse(a: BlockSummary, b: BlockSummary): number {
  if (a.pinned !== b.pinned) {
    return a.pinned ? -1 : 1;
  }

  const urgencyDiff = STATE_URGENCY[a.state] - STATE_URGENCY[b.state];

  if (urgencyDiff !== 0) {
    return urgencyDiff;
  }

  const timeDiff = parseTimestampMs(b.updatedAt) - parseTimestampMs(a.updatedAt);

  if (timeDiff !== 0) {
    return timeDiff;
  }

  // Tie-break on FULL blockId ascending — never truncated prefixes.
  if (a.blockId < b.blockId) {
    return -1;
  }

  if (a.blockId > b.blockId) {
    return 1;
  }

  return 0;
}

export function sortBlocksPulse(blocks: readonly BlockSummary[]): BlockSummary[] {
  return [...blocks].sort(compareBlocksPulse);
}

/**
 * Computes `attentionCount` (non-muted blocked blocks, including pinned) and `StateCounts`.
 */
export function computeCounts(blocks: readonly BlockSummary[]): {
  attentionCount: number;
  counts: StateCounts;
} {
  let pinned = 0;
  let blocked = 0;
  let error = 0;
  let working = 0;
  let done = 0;
  let idle = 0;
  let unread = 0;
  let attentionCount = 0;

  for (const block of blocks) {
    if (block.pinned) {
      pinned += 1;
    }

    if (block.unread) {
      unread += 1;
    }

    switch (block.state) {
      case 'blocked':
        blocked += 1;

        if (!block.muted) {
          attentionCount += 1;
        }

        break;
      case 'error':
        error += 1;
        break;
      case 'working':
        working += 1;
        break;
      case 'done':
        done += 1;
        break;
      case 'idle':
        idle += 1;
        break;
    }
  }

  return {
    attentionCount,
    counts: {
      all: blocks.length,
      pinned,
      needsYou: blocked + error,
      blocked,
      error,
      working,
      done,
      idle,
      unread,
    },
  };
}

interface Rect {
  x: number;
  y: number;
  w: number;
  h: number;
}

function roundRect(r: Rect): Rect {
  return {
    x: Math.round(r.x * 1000) / 1000,
    y: Math.round(r.y * 1000) / 1000,
    w: Math.round(r.w * 1000) / 1000,
    h: Math.round(r.h * 1000) / 1000,
  };
}

export function isTerminalFlavor(flavor: string | null | undefined): boolean {
  if (!flavor) {
    return true;
  }

  return flavor.toLowerCase().includes('terminal');
}

function parseRect(raw: unknown, fallback: Rect): Rect | null {
  // Canonical rev-37 wire shape: 4-element [x, y, w, h] array.
  if (Array.isArray(raw) && raw.length >= 4) {
    const [x, y, w, h] = raw;

    if (
      typeof x === 'number' &&
      Number.isFinite(x) &&
      typeof y === 'number' &&
      Number.isFinite(y) &&
      typeof w === 'number' &&
      Number.isFinite(w) &&
      typeof h === 'number' &&
      Number.isFinite(h)
    ) {
      return { x, y, w, h };
    }

    return null;
  }

  // Legacy object shape fallback for older fixtures/tests.
  if (raw && typeof raw === 'object' && !Array.isArray(raw)) {
    const obj = raw as Record<string, unknown>;
    const rx = typeof obj.x === 'number' && Number.isFinite(obj.x) ? obj.x : fallback.x;
    const ry = typeof obj.y === 'number' && Number.isFinite(obj.y) ? obj.y : fallback.y;
    const rw =
      typeof obj.w === 'number' && Number.isFinite(obj.w)
        ? obj.w
        : typeof obj.width === 'number' && Number.isFinite(obj.width)
          ? obj.width
          : fallback.w;
    const rh =
      typeof obj.h === 'number' && Number.isFinite(obj.h)
        ? obj.h
        : typeof obj.height === 'number' && Number.isFinite(obj.height)
          ? obj.height
          : fallback.h;

    return { x: rx, y: ry, w: rw, h: rh };
  }

  return null;
}

function collectLayoutRects(node: unknown, bounds: Rect, out: Map<string, Rect>): void {
  if (!node || typeof node !== 'object') {
    return;
  }

  const obj = node as Record<string, unknown>;

  if (typeof obj.block_id === 'string') {
    const explicit = parseRect(obj.rect, bounds);

    out.set(obj.block_id, roundRect(explicit ?? bounds));

    return;
  }

  if (obj.block && typeof obj.block === 'object') {
    const inner = obj.block as Record<string, unknown>;

    if (typeof inner.block_id === 'string') {
      const explicit = parseRect(inner.rect ?? obj.rect, bounds);

      out.set(inner.block_id, roundRect(explicit ?? bounds));

      return;
    }
  }

  const split = (obj.split && typeof obj.split === 'object' ? obj.split : obj) as Record<
    string,
    unknown
  >;
  const splitBounds = parseRect(split.rect ?? obj.rect, bounds) ?? bounds;

  if (split.before !== undefined && split.after !== undefined) {
    const rawRatio =
      typeof split.ratio === 'number' && split.ratio > 0 && split.ratio < 1 ? split.ratio : 0.5;
    const dir = String(split.direction ?? 'horizontal').toLowerCase();

    if (dir === 'vertical' || dir === 'v' || dir === 'down') {
      const h1 = splitBounds.h * rawRatio;

      collectLayoutRects(
        split.before,
        { x: splitBounds.x, y: splitBounds.y, w: splitBounds.w, h: h1 },
        out
      );
      collectLayoutRects(
        split.after,
        { x: splitBounds.x, y: splitBounds.y + h1, w: splitBounds.w, h: splitBounds.h - h1 },
        out
      );
    } else {
      const w1 = splitBounds.w * rawRatio;

      collectLayoutRects(
        split.before,
        { x: splitBounds.x, y: splitBounds.y, w: w1, h: splitBounds.h },
        out
      );
      collectLayoutRects(
        split.after,
        { x: splitBounds.x + w1, y: splitBounds.y, w: splitBounds.w - w1, h: splitBounds.h },
        out
      );
    }

    return;
  }

  if (Array.isArray(obj.children) && obj.children.length > 0) {
    const dir = String(obj.direction ?? 'horizontal').toLowerCase();
    const count = obj.children.length;

    for (let i = 0; i < count; i += 1) {
      const child = obj.children[i];
      const sub: Rect =
        dir === 'vertical'
          ? {
              x: splitBounds.x,
              y: splitBounds.y + (splitBounds.h * i) / count,
              w: splitBounds.w,
              h: splitBounds.h / count,
            }
          : {
              x: splitBounds.x + (splitBounds.w * i) / count,
              y: splitBounds.y,
              w: splitBounds.w / count,
              h: splitBounds.h,
            };

      collectLayoutRects(child, sub, out);
    }
  }
}

export function extractLayerBlocks(
  layer: RexLayerView
): Array<{ blockId: string; flavor: string; label: string; ownerClientId: string | null }> {
  const result: Array<{
    blockId: string;
    flavor: string;
    label: string;
    ownerClientId: string | null;
  }> = [];
  const raw = layer.blocks;

  if (Array.isArray(raw)) {
    for (const item of raw) {
      if (item && typeof item.block_id === 'string') {
        result.push({
          blockId: item.block_id,
          flavor: item.flavor ?? 'terminal',
          label: item.label || item.title || '',
          ownerClientId: item.owner_client_id ?? item.owner ?? null,
        });
      }
    }
  } else if (raw && typeof raw === 'object') {
    for (const [key, item] of Object.entries(raw)) {
      const blockId = item?.block_id ?? key;

      if (blockId) {
        result.push({
          blockId,
          flavor: item?.flavor ?? 'terminal',
          label: item?.label || item?.title || '',
          ownerClientId: item?.owner_client_id ?? item?.owner ?? null,
        });
      }
    }
  }

  return result;
}

export function normalizeSessionGroup(
  view: RexSessionView,
  blockLookup: ReadonlyMap<string, BlockSummary>
): SessionGroup {
  const rawWindows: RexWindowView[] = Array.isArray(view.windows) ? view.windows : [];
  const windows: WindowGroup[] = rawWindows.map((win, index) => {
    const panes: PaneRect[] = [];
    const nonTerminalIds = new Set<string>();
    const layers = Array.isArray(win.layers) ? win.layers : [];
    const defaultBounds: Rect = { x: 0, y: 0, w: 1, h: 1 };

    for (const layer of layers) {
      const isFloating = String(layer.kind ?? 'tiled').toLowerCase() !== 'tiled';
      const baseBounds = parseRect(layer.bounds, defaultBounds) ?? defaultBounds;
      const rects = new Map<string, Rect>();

      collectLayoutRects(layer.layout, baseBounds, rects);

      const blocks = extractLayerBlocks(layer);
      const terminalBlocks = blocks.filter((b) => {
        if (isTerminalFlavor(b.flavor)) {
          return true;
        }

        nonTerminalIds.add(b.blockId);

        return false;
      });
      const labelById = new Map(terminalBlocks.map((b) => [b.blockId, b.label]));
      const ids =
        blocks.length > 0
          ? terminalBlocks.map((b) => b.blockId)
          : Array.from(rects.keys()).filter((id) => {
              const summary = blockLookup.get(id);

              return !summary || isTerminalFlavor(summary.flavor);
            });

      for (let i = 0; i < ids.length; i += 1) {
        const blockId = ids[i]!;
        const rect =
          rects.get(blockId) ??
          roundRect({
            x: ids.length > 1 ? baseBounds.x + (baseBounds.w * i) / ids.length : baseBounds.x,
            y: baseBounds.y,
            w: ids.length > 1 ? baseBounds.w / ids.length : baseBounds.w,
            h: baseBounds.h,
          });
        const summary = blockLookup.get(blockId);
        const fallbackLabel = labelById.get(blockId) ?? '';

        panes.push({
          blockId,
          layer: isFloating ? 'floating' : 'tiled',
          x: rect.x,
          y: rect.y,
          w: rect.w,
          h: rect.h,
          focused: win.focused_block_id === blockId,
          state: summary?.state ?? 'idle',
          agent: summary?.agent ?? 'shell',
          title: summary?.title || fallbackLabel || 'Terminal',
        });
      }
    }

    const focusedBlockId =
      win.focused_block_id && !nonTerminalIds.has(win.focused_block_id)
        ? win.focused_block_id
        : null;

    return {
      windowId: win.window_id,
      sessionId: view.session_id,
      label: win.label || `Window ${index + 1}`,
      index,
      focusedBlockId,
      panes,
    };
  });

  return {
    sessionId: view.session_id,
    label: view.label || view.session_id,
    revision: view.revision,
    activeWindowId: view.active_window_id ?? windows[0]?.windowId ?? null,
    windows,
  };
}
