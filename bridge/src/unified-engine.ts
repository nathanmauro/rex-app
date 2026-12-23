// UnifiedEngine: one BridgeEngine over the Rex-only LiveBridgeEngine and the HerdrProvider,
// dispatching strictly by id prefix, with one revision clock, one store, and follow-focus.

import { join } from 'node:path';
import { backendOf, RevisionClock, type BackendKind } from './backend.ts';
import type { BridgeConfig } from './config.ts';
import {
  LiveBridgeEngine,
  type BridgeEngine,
  type BroadcastListener,
  type SearchStreamCallbacks,
} from './engine.ts';
import { GitCache } from './git.ts';
import { classifyAgentKind, mapHerdrState } from './herdr/map.ts';
import { HerdrProvider, type HerdrProviderStats } from './herdr/provider.ts';
import { defaultHcBin } from './herdr/hc-conn.ts';
import { defaultHerdrAppBin, HerdrAppClient } from './herdr/layout.ts';
import type { LaunchSizeInput } from './presets.ts';
import { sharedProcPool, type ProcPool } from './proc.ts';
import {
  storeUploadLocally,
  type FileUploadEngine,
  type StagedUpload,
  type UploadedFile,
} from './routes-files.ts';
import type { CreateResult, LifecycleEngine } from './routes-lifecycle.ts';
import { searchRoster } from './search.ts';
import { computeCounts, sortBlocksPulse } from './status.ts';
import { BridgeStore } from './store.ts';
import {
  DEFAULT_SEARCH_MAX_BYTES,
  DEFAULT_SEARCH_MAX_MS,
  readTranscriptPage,
  searchTranscriptFiles,
  watchTranscriptFile,
} from './transcripts.ts';
import type { BlockContext } from './types-lens.ts';
import type {
  ActionsResponse,
  ActiveFocusState,
  AgentKind,
  BlockDetail,
  BlockMeta,
  BlockSummary,
  BridgeBroadcastEvent,
  DictateResponse,
  DiffResponse,
  HealthResponse,
  PromptAnswerRequest,
  PromptAnswerResponse,
  ScreenResponse,
  SearchResponse,
  SendRequest,
  SendResponse,
  SessionGroup,
  StateSnapshot,
  TerminalSubscriptionCallbacks,
  TranscriptPage,
  VoiceAttachRequest,
  VoiceAttachResponse,
  VoiceCaptionSegment,
  VoiceClaimResponse,
  VoicePlaceState,
  VoiceStopAgentResponse,
  VoiceTokenResponse,
} from './types.ts';
import { BridgeError } from './types.ts';
import type { VoiceTranscriptResponse } from './voice.ts';

export const UNIFIED_CAPABILITIES = ['follow-focus', 'history-tiers'] as const;

function paneCount(session: SessionGroup): number {
  return (session.windows ?? []).reduce((total, win) => total + (win.panes?.length ?? 0), 0);
}

/**
 * Sessions that hold a pane keep their order and come first. Rex keeps sessions with no
 * windows around, and listed first they pushed every live Herdr space off the phone's screen.
 */
export function orderSessions(sessions: SessionGroup[]): SessionGroup[] {
  const live = sessions.filter((session) => paneCount(session) > 0);
  const empty = sessions.filter((session) => paneCount(session) === 0);

  return [...live, ...empty];
}

/** Folder under the state dir for files sent to panes whose backend has no file store. */
const LOCAL_FILES_DIR = 'block-files';

export const HERDR_CAPABILITY = 'herdr-backend';
export const RESERVED_HERDR_BRIDGE_PORTS: ReadonlySet<number> = new Set([7470, 8470]);

const EPOCH_ISO = new Date(0).toISOString();

/** Desktop focus per backend; every real change bumps `seq`, repeats are dropped. */
export class FocusTracker {
  private state: ActiveFocusState = {
    seq: 0,
    updatedAt: EPOCH_ISO,
    backend: null,
    blockId: null,
    byBackend: { rex: null, herdr: null },
  };
  private readonly listeners = new Set<(state: ActiveFocusState) => void>();

  get(): ActiveFocusState {
    return { ...this.state, byBackend: { ...this.state.byBackend } };
  }

  report(backend: BackendKind, blockId: string | null): boolean {
    if (this.state.byBackend[backend] === blockId) {
      return false;
    }

    this.state = {
      seq: this.state.seq + 1,
      updatedAt: new Date().toISOString(),
      backend,
      blockId,
      byBackend: { ...this.state.byBackend, [backend]: blockId },
    };

    const snapshot = this.get();

    for (const listener of this.listeners) {
      try {
        listener(snapshot);
      } catch {
        // Isolate listener failures.
      }
    }

    return true;
  }

  onChange(listener: (state: ActiveFocusState) => void): () => void {
    this.listeners.add(listener);

    return () => {
      this.listeners.delete(listener);
    };
  }
}

/** The slice of LiveBridgeEngine the unified engine relies on beyond `BridgeEngine`. */
export type RexEngine = BridgeEngine &
  LifecycleEngine & {
    getBlockSummaries(): BlockSummary[];
    getSessionGroups(): SessionGroup[];
    getCachedBlockContext(blockId: string): Promise<BlockContext | null>;
    attachVoice(
      req: VoiceAttachRequest,
      target?: { backend: 'rex' | 'herdr'; address?: string }
    ): Promise<VoiceAttachResponse>;
    readonly sharedGit?: GitCache;
  };

export interface UnifiedEngineParts {
  rex: RexEngine;
  herdr: HerdrProvider | null;
  clock: RevisionClock;
  store: BridgeStore;
  git: GitCache;
  focus?: FocusTracker;
}

type HerdrCreateRequest = {
  label?: string;
  cwd?: string;
  preset?: AgentKind;
  idempotencyKey?: string;
  size?: LaunchSizeInput;
  backend?: BackendKind;
  machine?: string;
};

export class UnifiedEngine implements BridgeEngine, LifecycleEngine, FileUploadEngine {
  readonly mode = 'live' as const;
  readonly clock: RevisionClock;
  readonly store: BridgeStore;
  readonly git: GitCache;
  readonly focus: FocusTracker;
  private readonly rex: RexEngine;
  private readonly herdr: HerdrProvider | null;
  private readonly listeners = new Set<BroadcastListener>();
  private readonly focusSubs = new Map<string, Set<BackendKind>>();
  private readonly transcriptWatchers = new Map<string, { unsub: () => void; refs: number }>();
  private clientCount = 0;
  private unsubRex: (() => void) | null = null;

  constructor(parts: UnifiedEngineParts) {
    this.rex = parts.rex;
    this.herdr = parts.herdr;
    this.clock = parts.clock;
    this.store = parts.store;
    this.git = parts.git;
    this.focus = parts.focus ?? new FocusTracker();
    this.unsubRex = this.rex.onEvent((event) => this.onRexEvent(event));
    this.herdr?.setEvents({
      blockUpsert: (block, revision) => this.emitUpsert(block, revision),
      blockRemoved: (info, revision) => this.emitRemoved(info, revision),
      metaUpdated: (blockId, meta, revision) =>
        this.emit({ t: 'meta_updated', revision, blockId, meta }),
      sessionsChanged: (revision) =>
        this.emit({ t: 'sessions_changed', revision, sessions: this.mergedSessions() }),
      snapshotNeeded: () => {
        if (this.clientCount > 0) {
          this.clock.next();
          this.emit({ t: 'snapshot', state: this.getState() });
        }
      },
      connectionChanged: () => {},
      focusChanged: (blockId) => {
        this.focus.report('herdr', blockId);
      },
    });
    this.focus.onChange((activeFocus) => this.emit({ t: 'focus_changed', activeFocus }));
  }

  get herdrProvider(): HerdrProvider | null {
    return this.herdr;
  }

  get sharedGit(): GitCache {
    return this.git;
  }

  // ---- Dispatch guard ----

  private isHerdr(id: string | undefined | null): boolean {
    return typeof id === 'string' && backendOf(id) === 'herdr';
  }

  private requireHerdr(): HerdrProvider {
    if (!this.herdr) {
      throw new BridgeError('not_found', 'The Herdr backend is disabled on this bridge.', {
        details: { backend: 'herdr' },
      });
    }

    return this.herdr;
  }

  /** No `herdr*` id ever reaches LiveBridgeEngine (hazard 1). */
  private rexId(id: string): string {
    if (backendOf(id) !== 'rex') {
      throw new BridgeError('internal_error', 'Herdr id routed to the Rex engine.');
    }

    return id;
  }

  private notAllowed(verb: string): never {
    throw new BridgeError('verb_not_allowed', `${verb} is not supported for Herdr panes.`, {
      details: { backend: 'herdr' },
    });
  }

  // ---- Events ----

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

  private mergedBlocks(): BlockSummary[] {
    const herdrBlocks = this.herdr?.getBlocks() ?? [];

    return sortBlocksPulse([...this.rex.getBlockSummaries(), ...herdrBlocks]);
  }

  private mergedSessions(): SessionGroup[] {
    return orderSessions([
      ...this.rex.getSessionGroups(),
      ...(this.herdr?.getSessionGroups() ?? []),
    ]);
  }

  private emitUpsert(block: BlockSummary, revision: number): void {
    const { attentionCount, counts } = computeCounts(this.mergedBlocks());

    this.emit({ t: 'block_upsert', revision, block, attentionCount, counts });
  }

  private emitRemoved(
    info: { blockId: string; sessionId: string; windowId: string },
    revision: number
  ): void {
    const { attentionCount, counts } = computeCounts(this.mergedBlocks());

    this.emit({ t: 'block_removed', revision, ...info, attentionCount, counts });
  }

  private onRexEvent(event: BridgeBroadcastEvent): void {
    // Rex computes counts over its own blocks only; re-derive them over the merged roster.
    if (event.t === 'block_upsert') {
      this.emitUpsert(event.block, event.revision);

      return;
    }

    if (event.t === 'block_removed') {
      this.emitRemoved(
        { blockId: event.blockId, sessionId: event.sessionId, windowId: event.windowId },
        event.revision
      );

      return;
    }

    if (event.t === 'sessions_changed') {
      this.emit({ ...event, sessions: this.mergedSessions() });

      return;
    }

    this.emit(event);
  }

  // ---- Lifecycle ----

  async start(): Promise<void> {
    // Neither backend waits on the other (U2).
    await Promise.allSettled([this.rex.start(), this.herdr?.start() ?? Promise.resolve()]);
  }

  async stop(): Promise<void> {
    this.unsubRex?.();
    this.unsubRex = null;

    for (const entry of this.transcriptWatchers.values()) {
      entry.unsub();
    }

    this.transcriptWatchers.clear();
    await Promise.allSettled([this.rex.stop(), this.herdr?.stop() ?? Promise.resolve()]);
  }

  /** Live WS client count; Herdr pauses every timer, poll and probe at zero. */
  setClientCount(count: number): void {
    this.clientCount = Math.max(0, count);
    this.herdr?.setClientCount(this.clientCount);
  }

  /** `null` backends unsubscribes. Herdr focus polls only while someone asks for `herdr`. */
  setFocusSubscription(key: string, backends: BackendKind[] | null): void {
    if (backends === null) {
      this.focusSubs.delete(key);
    } else {
      this.focusSubs.set(key, new Set(backends));
    }

    let wantsHerdr = false;

    for (const set of this.focusSubs.values()) {
      if (set.has('herdr')) {
        wantsHerdr = true;
        break;
      }
    }

    this.herdr?.setFocusPolling(wantsHerdr);
  }

  getActiveFocus(): ActiveFocusState {
    return this.focus.get();
  }

  /** Loopback `POST /api/focus`: an external hook reports focus. Deduped by the tracker. */
  reportFocus(backend: BackendKind, blockId: string | null): ActiveFocusState {
    if (blockId !== null && backendOf(blockId) !== backend) {
      throw new BridgeError('invalid_request', 'blockId does not belong to that backend.');
    }

    this.focus.report(backend, blockId);

    return this.focus.get();
  }

  herdrStats(): HerdrProviderStats | null {
    return this.herdr?.stats() ?? null;
  }

  // ---- Reads ----

  async getHealth(): Promise<HealthResponse> {
    const health = await this.rex.getHealth();
    const caps = new Set([...(health.capabilities ?? []), ...UNIFIED_CAPABILITIES]);

    if (this.herdr) {
      caps.add(HERDR_CAPABILITY);
    }

    return {
      ...health,
      herdrConnected: this.herdr?.connected ?? false,
      capabilities: Array.from(caps),
    };
  }

  getState(): StateSnapshot {
    const rex = this.rex.getState();
    const blocks = this.mergedBlocks();
    const { attentionCount, counts } = computeCounts(blocks);

    return {
      ...rex,
      revision: this.clock.current(),
      host: { ...rex.host, herdrConnected: this.herdr?.connected ?? false },
      attentionCount,
      counts,
      sessions: this.mergedSessions(),
      blocks,
      activeFocus: this.focus.get(),
    };
  }

  getBlockDetail(blockId: string): Promise<BlockDetail> {
    return this.isHerdr(blockId)
      ? this.requireHerdr().getBlockDetail(blockId)
      : this.rex.getBlockDetail(this.rexId(blockId));
  }

  /** Cached lens context for both backends; remote Herdr panes get an empty one. */
  async getBlockContext(blockId: string): Promise<BlockContext | null> {
    if (this.isHerdr(blockId)) {
      return this.herdr ? this.herdr.getBlockContext(blockId) : null;
    }

    return this.rex.getCachedBlockContext(this.rexId(blockId));
  }

  patchBlockMeta(
    blockId: string,
    patch: { pinned?: boolean; muted?: boolean; unread?: boolean }
  ): Promise<{ blockId: string; meta: BlockMeta }> {
    return this.isHerdr(blockId)
      ? this.requireHerdr().patchBlockMeta(blockId, patch)
      : this.rex.patchBlockMeta(this.rexId(blockId), patch);
  }

  async getTranscript(
    blockId: string,
    opts?: { before?: string | null; limit?: number }
  ): Promise<TranscriptPage> {
    if (!this.isHerdr(blockId)) {
      return this.rex.getTranscript(this.rexId(blockId), opts);
    }

    const ctx = await this.requireHerdr().getBlockContext(blockId);

    if (!ctx) {
      throw new BridgeError('not_found', `Unknown blockId: ${blockId}`);
    }

    return readTranscriptPage(blockId, ctx.transcript, opts);
  }

  getScreen(
    blockId: string,
    opts?: { format?: 'vt' | 'text'; lines?: number; unwrap?: boolean }
  ): Promise<ScreenResponse> {
    return this.isHerdr(blockId)
      ? this.requireHerdr().getScreen(blockId, opts)
      : this.rex.getScreen(this.rexId(blockId), opts);
  }

  async getDiff(blockId: string): Promise<DiffResponse> {
    if (!this.isHerdr(blockId)) {
      return this.rex.getDiff(this.rexId(blockId));
    }

    const ctx = await this.requireHerdr().getBlockContext(blockId);

    if (!ctx) {
      throw new BridgeError('not_found', `Unknown blockId: ${blockId}`);
    }

    if (!ctx.cwd) {
      return { ok: true, blockId, git: null, truncated: false, files: [] };
    }

    const result = await this.git.getDiff(ctx.cwd);

    return { ok: true, blockId, git: result.git, truncated: result.truncated, files: result.files };
  }

  // ---- Files ----

  async checkFileTarget(blockId: string): Promise<void> {
    if (this.isHerdr(blockId)) {
      this.requireHerdr().checkFileTarget(blockId);

      return;
    }

    await this.rex.getBlockDetail(this.rexId(blockId));
  }

  /** Herdr has its own per-terminal file store; a Rex pane gets a folder in ours. */
  async putFile(blockId: string, upload: StagedUpload): Promise<UploadedFile> {
    if (this.isHerdr(blockId)) {
      return this.requireHerdr().putFile(blockId, upload);
    }

    await this.rex.getBlockDetail(this.rexId(blockId));

    const stateDir = this.store.stateDir;

    if (!stateDir) {
      throw new BridgeError('verb_not_allowed', 'This bridge has nowhere to keep the file.');
    }

    return storeUploadLocally(join(stateDir, LOCAL_FILES_DIR), blockId, upload);
  }

  // ---- Input ----

  sendToBlock(blockId: string, req: SendRequest): Promise<SendResponse> {
    return this.isHerdr(blockId)
      ? this.requireHerdr().sendToBlock(blockId, req)
      : this.rex.sendToBlock(this.rexId(blockId), req);
  }

  sendKey(
    blockId: string,
    key: string,
    idempotencyKey?: string
  ): Promise<{ ok: true; blockId: string; key: string; bytesWritten: number }> {
    return this.isHerdr(blockId)
      ? this.requireHerdr().sendKey(blockId, key, idempotencyKey)
      : this.rex.sendKey(this.rexId(blockId), key, idempotencyKey);
  }

  sendRawTerminalInput(blockId: string, data: string, bytes?: Uint8Array): Promise<void> {
    if (this.isHerdr(blockId)) {
      return this.requireHerdr().sendRawTerminalInput(blockId, data, bytes);
    }

    const text = bytes ? Buffer.from(bytes).toString('utf8') : data;

    return this.rex.sendRawTerminalInput(this.rexId(blockId), text);
  }

  answerPrompt(blockId: string, req: PromptAnswerRequest): Promise<PromptAnswerResponse> {
    return this.isHerdr(blockId)
      ? this.requireHerdr().answerPrompt(blockId, req)
      : this.rex.answerPrompt(this.rexId(blockId), req);
  }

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
  }> {
    return this.isHerdr(blockId)
      ? this.requireHerdr().ownBlock(blockId, mode, cols, rows)
      : this.rex.ownBlock(this.rexId(blockId), mode, cols, rows);
  }

  resizeBlock(
    blockId: string,
    cols: number,
    rows: number,
    cellWidthPx?: number,
    cellHeightPx?: number
  ): Promise<{ ok: true; blockId: string; cols: number; rows: number }> {
    return this.isHerdr(blockId)
      ? this.requireHerdr().resizeBlock(blockId, cols, rows)
      : this.rex.resizeBlock(this.rexId(blockId), cols, rows, cellWidthPx, cellHeightPx);
  }

  async focusMac(blockId: string): Promise<{ ok: true; blockId: string; clientId: string }> {
    if (this.isHerdr(blockId)) {
      return this.requireHerdr().focusMac(blockId);
    }

    return this.rex.focusMac(this.rexId(blockId));
  }

  getActions(query?: string | null): Promise<ActionsResponse> {
    return this.rex.getActions(query);
  }

  async performAction(req: {
    action: string;
    sessionId?: string;
    windowId?: string;
    blockId?: string;
    confirmed?: boolean;
  }): Promise<{ ok: true; action: string; performedAt: string }> {
    const herdrTarget =
      this.isHerdr(req.blockId) || this.isHerdr(req.sessionId) || this.isHerdr(req.windowId);

    if (!herdrTarget) {
      return this.rex.performAction(req);
    }

    if (req.action === 'session.select' && req.blockId && this.isHerdr(req.blockId)) {
      await this.requireHerdr().focusMac(req.blockId);

      return { ok: true, action: req.action, performedAt: new Date().toISOString() };
    }

    return this.notAllowed(`Action ${req.action}`);
  }

  // ---- Lifecycle verbs ----

  createSession(req: HerdrCreateRequest): Promise<CreateResult> {
    if (req.backend === 'herdr') {
      return this.requireHerdr().createSession(req);
    }

    if (req.machine !== undefined) {
      throw new BridgeError('invalid_request', 'machine is only valid with backend "herdr".');
    }

    const { backend: _backend, machine: _machine, ...rexReq } = req;

    return this.rex.createSession(rexReq);
  }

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
    if (this.isHerdr(sessionId)) {
      return this.requireHerdr().createWindow(sessionId, req);
    }

    return this.rex.createWindow(this.rexId(sessionId), req);
  }

  splitBlock(
    blockId: string,
    req: {
      direction: 'right' | 'down';
      cwd?: string;
      preset?: AgentKind;
      idempotencyKey?: string;
      size?: LaunchSizeInput;
    }
  ): Promise<CreateResult> {
    if (this.isHerdr(blockId)) {
      return this.notAllowed('split');
    }

    return this.rex.splitBlock(this.rexId(blockId), req);
  }

  async renameSession(
    sessionId: string,
    label: string
  ): Promise<{ ok: true; sessionId: string; label: string }> {
    if (this.isHerdr(sessionId)) {
      return this.notAllowed('renameSession');
    }

    return this.rex.renameSession(this.rexId(sessionId), label);
  }

  async renameWindow(
    windowId: string,
    label: string,
    sessionId?: string
  ): Promise<{ ok: true; sessionId: string; windowId: string; label: string }> {
    if (this.isHerdr(windowId) || this.isHerdr(sessionId)) {
      return this.notAllowed('renameWindow');
    }

    return this.rex.renameWindow(this.rexId(windowId), label, sessionId);
  }

  async renameBlock(
    blockId: string,
    label: string
  ): Promise<{ ok: true; blockId: string; label: string }> {
    if (this.isHerdr(blockId)) {
      return this.requireHerdr().renameBlock(blockId, label);
    }

    return this.rex.renameBlock(this.rexId(blockId), label);
  }

  async focusSession(sessionId: string): Promise<{
    ok: true;
    sessionId: string;
    windowId: string | null;
    blockId: string | null;
  }> {
    if (!this.isHerdr(sessionId)) {
      return this.rex.focusSession(this.rexId(sessionId));
    }

    const rec = this.requireHerdr().firstBlockOf((r) => r.sessionId === sessionId);

    if (!rec) {
      throw new BridgeError('not_found', `Unknown sessionId: ${sessionId}`);
    }

    await this.requireHerdr().focusMac(rec.blockId);

    return { ok: true, sessionId, windowId: rec.windowId, blockId: rec.blockId };
  }

  async focusWindow(
    windowId: string,
    sessionId?: string
  ): Promise<{ ok: true; sessionId: string; windowId: string }> {
    if (!this.isHerdr(windowId)) {
      return this.rex.focusWindow(this.rexId(windowId), sessionId);
    }

    const rec = this.requireHerdr().firstBlockOf((r) => r.windowId === windowId);

    if (!rec) {
      throw new BridgeError('not_found', `Unknown windowId: ${windowId}`);
    }

    await this.requireHerdr().focusMac(rec.blockId);

    return { ok: true, sessionId: rec.sessionId, windowId };
  }

  async focusBlock(blockId: string): Promise<{ ok: true; sessionId: string; blockId: string }> {
    if (!this.isHerdr(blockId)) {
      return this.rex.focusBlock(this.rexId(blockId));
    }

    const herdr = this.requireHerdr();
    const rec = herdr.getRecord(blockId);

    if (!rec) {
      throw new BridgeError('not_found', `Unknown blockId: ${blockId}`);
    }

    await herdr.focusMac(blockId);

    return { ok: true, sessionId: rec.sessionId, blockId };
  }

  async destroySession(
    sessionId: string,
    opts?: { confirmed?: boolean; undoableForSecs?: number }
  ): Promise<{ ok: true; sessionId: string; undoableForSecs: number }> {
    if (this.isHerdr(sessionId)) {
      return this.notAllowed('destroySession');
    }

    return this.rex.destroySession(this.rexId(sessionId), opts);
  }

  async closeWindow(
    windowId: string,
    opts?: { sessionId?: string; confirmed?: boolean; undoableForSecs?: number }
  ): Promise<{ ok: true; sessionId: string; windowId: string; undoableForSecs: number }> {
    if (this.isHerdr(windowId) || this.isHerdr(opts?.sessionId)) {
      return this.notAllowed('closeWindow');
    }

    return this.rex.closeWindow(this.rexId(windowId), opts);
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
    if (this.isHerdr(blockId)) {
      return this.requireHerdr().closeBlock(blockId, confirmed);
    }

    return this.rex.closeBlock(this.rexId(blockId), confirmed, undoableForSecs);
  }

  undoClose(): Promise<{ ok: true; restored: Record<string, unknown> }> {
    return this.rex.undoClose();
  }

  // ---- Search ----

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
    const limit = Math.max(1, Math.min(200, Math.floor(opts.limit ?? 50)));
    const query = opts.query.trim();
    let rosterHits: SearchResponse['rosterHits'] = [];
    let transcriptHits: SearchResponse['transcriptHits'] = [];
    let capped = false;

    if (scope === 'all' || scope === 'roster') {
      rosterHits = searchRoster(this.mergedBlocks(), query, limit);

      for (const hit of rosterHits) {
        if (opts.signal?.aborted) {
          break;
        }

        callbacks?.onRosterHit?.(hit);
      }
    }

    if ((scope === 'all' || scope === 'transcripts') && !opts.signal?.aborted) {
      const rexResult = await this.rex.search(
        { query, scope: 'transcripts', limit, signal: opts.signal },
        { onTranscriptHit: callbacks?.onTranscriptHit }
      );

      transcriptHits = rexResult.transcriptHits;
      capped = rexResult.capped;

      const herdr = this.herdr;
      const sources = herdr
        ? herdr.getBlocks().flatMap((block) => {
            const t = herdr.getCachedTranscript(block.blockId);

            return t
              ? [
                  {
                    blockId: block.blockId,
                    title: block.title,
                    agent: block.agent,
                    source: t.source,
                    filePath: t.sessionFile,
                  },
                ]
              : [];
          })
        : [];

      if (sources.length > 0 && transcriptHits.length < limit && !opts.signal?.aborted) {
        const extra = await searchTranscriptFiles({
          query,
          sources,
          maxHits: limit - transcriptHits.length,
          maxBytes: DEFAULT_SEARCH_MAX_BYTES,
          maxMs: DEFAULT_SEARCH_MAX_MS,
          signal: opts.signal,
          onHit: callbacks?.onTranscriptHit,
        });

        transcriptHits = [...transcriptHits, ...extra.hits];
        capped = capped || extra.capped;
      }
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

  // ---- Streams ----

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
    if (this.isHerdr(blockId)) {
      return await this.requireHerdr().subscribeTerminal(blockId, opts, callbacks);
    }

    // Rex keeps its fenced splice and its own 2000-line default.
    return await this.rex.subscribeTerminal(
      this.rexId(blockId),
      {
        mode: opts.mode,
        cols: opts.cols,
        rows: opts.rows,
        replayLines: opts.replayLines ?? opts.history ?? 2000,
      },
      { ...callbacks, sink: undefined }
    );
  }

  subscribeTranscript(blockId: string): () => void {
    if (!this.isHerdr(blockId)) {
      return this.rex.subscribeTranscript(this.rexId(blockId));
    }

    const existing = this.transcriptWatchers.get(blockId);
    let entry: { unsub: () => void; refs: number };

    if (existing) {
      existing.refs += 1;
      entry = existing;
    } else {
      const transcript = this.herdr?.getCachedTranscript(blockId) ?? null;

      if (!transcript) {
        return () => {};
      }

      const unwatchFile = watchTranscriptFile(blockId, transcript, {
        onAppend: (turns) => this.emit({ t: 'transcript_append', blockId, turns }),
        onUpdate: (turn) => this.emit({ t: 'transcript_update', blockId, turn }),
      });

      // The working line rides on the block, but only someone reading the stream needs it.
      this.herdr?.setActivityWatch(blockId, true);

      const unsub = () => {
        unwatchFile();
        this.herdr?.setActivityWatch(blockId, false);
      };

      entry = { unsub, refs: 1 };
      this.transcriptWatchers.set(blockId, entry);
    }

    let released = false;

    return () => {
      if (released) {
        return;
      }

      released = true;
      entry.refs -= 1;

      if (entry.refs <= 0 && this.transcriptWatchers.get(blockId) === entry) {
        this.transcriptWatchers.delete(blockId);
        entry.unsub();
      }
    };
  }

  // ---- Voice (owned by the Rex engine's Bosun proxy) ----

  getVoicePlace(): Promise<VoicePlaceState> {
    return this.rex.getVoicePlace();
  }

  getVoiceToken(
    device: string | null,
    kind: string | null,
    requestHost?: string | null
  ): Promise<VoiceTokenResponse> {
    return this.rex.getVoiceToken(device, kind, requestHost);
  }

  claimVoice(): Promise<VoiceClaimResponse> {
    return this.rex.claimVoice();
  }

  wakeVoice(body?: { audio?: 'keep' }): Promise<VoiceClaimResponse> {
    return this.rex.wakeVoice(body);
  }

  async attachVoice(req: VoiceAttachRequest): Promise<VoiceAttachResponse> {
    const blockIsHerdr = this.isHerdr(req.blockId);
    const sessionIsHerdr = this.isHerdr(req.sessionId);

    if (req.mode !== 'session' || !(blockIsHerdr || sessionIsHerdr)) {
      return this.rex.attachVoice(req);
    }

    if (req.blockId && !blockIsHerdr) {
      throw new BridgeError('invalid_request', 'Cannot mix Rex blockId with Herdr sessionId.');
    }

    const rec = req.blockId ? this.herdr?.getRecord(req.blockId) : undefined;

    if (!rec?.addr) {
      throw new BridgeError('not_found', 'Herdr terminal not found for voice attach.');
    }

    // Resolved through the provider map; the handle is never parsed back into an address.
    return this.rex.attachVoice(req, { backend: 'herdr', address: rec.addr });
  }

  async stopVoiceAgent(req: {
    blockId?: string;
    confirmed?: boolean;
  }): Promise<VoiceStopAgentResponse> {
    if (req.blockId && this.isHerdr(req.blockId)) {
      const blockId = req.blockId;
      const herdr = this.requireHerdr();
      const rec = herdr.getRecord(blockId);

      if (!rec) {
        throw new BridgeError('not_found', `Unknown blockId: ${blockId}`);
      }

      const state = mapHerdrState(rec.raw);
      const { agent } = classifyAgentKind(rec.raw, rec.layoutApp);

      if (!req.confirmed && !(state === 'working' && agent !== 'shell')) {
        return {
          ok: false,
          blockId,
          action: 'guarded_esc',
          message: 'Confirmation required when pane is not a working agent session.',
        };
      }

      await herdr.sendKey(blockId, 'escape');

      return {
        ok: true,
        blockId,
        action: 'guarded_esc',
        message: 'Sent guarded Escape key to agent pane.',
      };
    }

    return await this.rex.stopVoiceAgent(req);
  }

  getVoiceTranscript(): Promise<VoiceTranscriptResponse> {
    return this.rex.getVoiceTranscript();
  }

  getInitialVoiceCaptions(): VoiceCaptionSegment[] {
    return this.rex.getInitialVoiceCaptions();
  }

  dictate(request: Request): Promise<DictateResponse> {
    return this.rex.dictate(request);
  }
}

export interface CreateUnifiedOptions {
  pool?: ProcPool;
}

/** Builds the shared clock, store and git cache and injects them into both backends. */
export function createUnifiedEngine(
  config: BridgeConfig,
  opts: CreateUnifiedOptions = {}
): UnifiedEngine {
  if (RESERVED_HERDR_BRIDGE_PORTS.has(config.port)) {
    throw new Error(`Port ${config.port} belongs to herdr-bridge; rex-bridge refuses to bind it.`);
  }

  const clock = new RevisionClock();
  const store = new BridgeStore(config.stateDir);
  const git = new GitCache();
  const pool = opts.pool ?? sharedProcPool;
  const focus = new FocusTracker();
  const rex = new LiveBridgeEngine(config, {
    clock,
    store,
    git,
    onFocusChanged: (blockId) => focus.report('rex', blockId),
  });
  const herdr =
    config.herdr === false
      ? null
      : new HerdrProvider({
          clock,
          store,
          git,
          pool,
          homeDir: config.homeDir,
          hcBin: config.hcBin ?? defaultHcBin(),
          hcSession: config.hcSession ?? null,
          herdrApp: new HerdrAppClient(config.herdrAppBin ?? defaultHerdrAppBin(), pool),
        });

  return new UnifiedEngine({ rex, herdr, clock, store, git, focus });
}
