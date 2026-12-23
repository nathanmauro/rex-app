// Rich deterministic stateful --demo engine loaded from ../shared/fixtures/demo-*.json.
// Never touches live Rex or Bosun processes; supports full REST + WS binary streaming flows.

import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { assertAllowedAction, filterActions } from './actions.ts';
import type { BridgeConfig } from './config.ts';
import type { BridgeEngine, BroadcastListener, SearchStreamCallbacks } from './engine.ts';
import {
  assertAllowedNamedKey,
  assertSendPayloadSize,
  inspectDraftColorAware,
  prepareSendPayload,
  verifyAndAnswerPrompt,
} from './guard.ts';
import type { FileUploadEngine, StagedUpload, UploadedFile } from './routes-files.ts';
import { searchRoster } from './search.ts';
import { computeCounts, sortBlocksPulse } from './status.ts';
import { BridgeStore } from './store.ts';
import { LocalTranscriber } from './transcribe.ts';
import { buildMatchSnippet, paginateTurns } from './transcripts.ts';
import type {
  ActionsResponse,
  AgentKind,
  BlockDetail,
  BlockMeta,
  BlockActivity,
  BlockSummary,
  BridgeBroadcastEvent,
  DictateResponse,
  DiffResponse,
  HealthResponse,
  HostInfo,
  ListeningPort,
  OscStatusRecord,
  ProcessInfo,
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
  TranscriptTurn,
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
  generateRexId,
  redactSecrets,
  stripAnsi,
  truncateLastWords,
} from './types.ts';
import { validateVoiceIdentity, type VoiceTranscriptResponse } from './voice.ts';

interface DemoBlockDetailFixture {
  process: ProcessInfo;
  oscHistory: OscStatusRecord[];
  ports: ListeningPort[];
  modes: TerminalModes;
  size: TerminalSize;
}

interface DemoStateFixture {
  revision: number;
  generatedAt: string;
  host: HostInfo;
  sessions: SessionGroup[];
  blocks: BlockSummary[];
  voice: VoicePlaceState;
  voiceCaptions?: VoiceCaptionSegment[];
  blockDetails?: Record<string, DemoBlockDetailFixture>;
}

interface DemoTranscriptsFixture {
  byBlockId: Record<string, TranscriptPage>;
}

interface DemoScreensFixture {
  byBlockId: Record<string, ScreenResponse>;
}

interface DemoDiffsFixture {
  byBlockId: Record<string, DiffResponse>;
}

interface DemoActionsFixture {
  clientId: string | null;
  clientLabel: string | null;
  actions: RexActionItem[];
}

const DEMO_BRIDGE_CLIENT_ID = 'client:019af8a0-9002-7000-8000-000000000002';
const DEMO_MAC_CLIENT_ID = 'client:019af8a0-9001-7000-8000-000000000001';

/** The working fixture block whose first assistant turn carries the thinking sample. */
const DEMO_THINKING_BLOCK_ID = 'block:019af8a0-2002-7000-8000-000000000002';
const DEMO_THINKING_TEXT =
  'The failing test reads the transcript before the watcher has flushed. Waiting on the ' +
  'index update instead of a fixed sleep should make it deterministic.';

function loadJson<T>(filePath: string): T {
  return JSON.parse(readFileSync(filePath, 'utf8')) as T;
}

/** A working line like the one Claude Code draws, started a minute and a half ago. */
function demoActivity(): BlockActivity {
  return {
    verb: 'Pontificating',
    sinceMs: Date.now() - 83_000,
    detail: '↓ 12.4k tokens · thought for 6s',
  };
}

function makeDemoJwt(identity: string, room: string): string {
  const header = Buffer.from(JSON.stringify({ alg: 'HS256', typ: 'JWT' })).toString('base64url');
  const payload = Buffer.from(
    JSON.stringify({
      sub: identity,
      iss: 'rex-bridge-demo',
      video: { room, roomJoin: true },
      exp: Math.floor(Date.now() / 1000) + 86_400,
    })
  ).toString('base64url');
  const sig = Buffer.from('demo-signature-not-for-production').toString('base64url');

  return `${header}.${payload}.${sig}`;
}

export class DemoBridgeEngine implements BridgeEngine, FileUploadEngine {
  readonly mode = 'demo' as const;
  private readonly config: BridgeConfig;
  private readonly store: BridgeStore;
  private readonly transcriber: LocalTranscriber;
  private readonly startedAt = Date.now();
  private readonly encoder = new TextEncoder();
  private readonly listeners = new Set<BroadcastListener>();
  private readonly terminalSubs = new Map<string, Set<TerminalSubscriptionCallbacks>>();

  private revision = 1;
  private generatedAt = new Date().toISOString();
  private host!: HostInfo;
  private sessions: SessionGroup[] = [];
  private blocks = new Map<string, BlockSummary>();
  private details = new Map<string, DemoBlockDetailFixture>();
  private transcripts = new Map<string, TranscriptPage>();
  private screens = new Map<string, ScreenResponse>();
  private diffs = new Map<string, DiffResponse>();
  private actionsClientId: string | null = DEMO_MAC_CLIENT_ID;
  private actionsClientLabel: string | null = 'my-mac';
  private actions: RexActionItem[] = [];
  private voice!: VoicePlaceState;
  private voiceCaptions: VoiceCaptionSegment[] = [];
  private tickTimer: ReturnType<typeof setInterval> | null = null;
  private tickCounter = 0;

  constructor(config: BridgeConfig, opts?: { store?: BridgeStore }) {
    this.config = config;
    this.store = opts?.store ?? new BridgeStore(config.persistDemoState ? config.stateDir : null);
    this.transcriber = new LocalTranscriber({
      binPath: config.transcribeBin,
      stateDir: config.stateDir,
      timeoutSec: config.transcribeTimeoutSec,
      demo: true,
    });
    this.loadFixtures();
  }

  private loadFixtures(): void {
    const dir = this.config.fixturesDir;
    const state = loadJson<DemoStateFixture>(join(dir, 'demo-state.json'));
    const transcripts = loadJson<DemoTranscriptsFixture>(join(dir, 'demo-transcripts.json'));
    const screens = loadJson<DemoScreensFixture>(join(dir, 'demo-screens.json'));
    const diffs = loadJson<DemoDiffsFixture>(join(dir, 'demo-diffs.json'));
    const actions = loadJson<DemoActionsFixture>(join(dir, 'demo-actions.json'));

    this.revision = state.revision;
    this.generatedAt = state.generatedAt;
    this.host = structuredClone(state.host);
    this.sessions = structuredClone(state.sessions);
    this.voice = structuredClone(state.voice);
    this.voiceCaptions = structuredClone(state.voiceCaptions ?? []);
    this.actionsClientId = actions.clientId;
    this.actionsClientLabel = actions.clientLabel;
    this.actions = structuredClone(actions.actions);

    this.blocks.clear();

    for (const rawBlock of state.blocks) {
      const block = structuredClone(rawBlock);

      if (block.state === 'working') {
        block.activity = demoActivity();
      }

      if (this.store.hasMeta(block.blockId)) {
        const persisted = this.store.getMeta(block.blockId, block);

        block.pinned = persisted.pinned;
        block.muted = persisted.muted;
        block.unread = persisted.unread;
        block.unreadCount = persisted.unreadCount;
      }

      this.blocks.set(block.blockId, block);
    }

    this.injectHerdrDemoBlocks();

    this.details.clear();

    for (const [blockId, detail] of Object.entries(state.blockDetails ?? {})) {
      this.details.set(blockId, structuredClone(detail));
    }

    this.transcripts.clear();

    for (const [blockId, page] of Object.entries(transcripts.byBlockId ?? {})) {
      this.transcripts.set(blockId, structuredClone(page));
    }

    this.addDemoThinking();

    this.screens.clear();

    for (const [blockId, screen] of Object.entries(screens.byBlockId ?? {})) {
      this.screens.set(blockId, structuredClone(screen));
    }

    this.diffs.clear();

    for (const [blockId, diff] of Object.entries(diffs.byBlockId ?? {})) {
      this.diffs.set(blockId, structuredClone(diff));
    }
  }

  /**
   * The fixtures predate thinking, so one assistant turn of a working block gets a sample here
   * rather than in the shared fixture files the app tests also read.
   */
  private addDemoThinking(): void {
    const turn = this.transcripts
      .get(DEMO_THINKING_BLOCK_ID)
      ?.turns.find((t) => t.role === 'assistant');

    if (turn && turn.thinking === undefined) {
      turn.thinking = DEMO_THINKING_TEXT;
      turn.thinkingMs = 6_400;
    }
  }

  /**
   * Two Herdr panes (one local, one remote `m2/t9`) so demo and contract clients exercise the
   * unified wire: additive fields only, frozen enums, `flavor: 'terminal'`, `layer: 'tiled'`.
   */
  private injectHerdrDemoBlocks(): void {
    const template = this.blocks.values().next().value as BlockSummary | undefined;

    if (!template) {
      return;
    }

    this.host.herdrConnected = true;

    const make = (over: Partial<BlockSummary>): BlockSummary => ({
      ...structuredClone(template),
      pinned: false,
      muted: false,
      unread: false,
      unreadCount: 0,
      blockedKind: null,
      progress: null,
      prompt: null,
      voiceAttached: false,
      lastExit: null,
      elevatedChildStatus: false,
      flavor: 'terminal',
      ownerClientId: 'herdr',
      supportsGuestTyping: true,
      supportsResize: true,
      ...over,
    });
    const local = make({
      blockId: 'herdr:tdemo1',
      sessionId: 'herdr-space:spdemo',
      windowId: 'herdr-win:tbdemo',
      sessionLabel: 'herdr demo',
      windowLabel: 'Herdr demo tab',
      title: 'Herdr demo agent',
      agent: 'claude',
      agentApp: 'claude-code',
      state: 'working',
      activity: demoActivity(),
      lastWords: 'Reading the unified bridge spec',
      backend: 'herdr',
      remoteHost: null,
      herdrTerminalId: 'tdemo1',
      herdrSpaceId: 'spdemo',
      herdrTabId: 'tbdemo',
    });
    const remote = make({
      blockId: 'herdr:m2~t9',
      sessionId: 'herdr-space:~fleet~m2',
      windowId: 'herdr-win:~m2~t9',
      sessionLabel: 'm2',
      windowLabel: 'Remote shell',
      title: 'Remote shell on m2',
      agent: 'shell',
      agentApp: 'zsh',
      state: 'idle',
      lastWords: '',
      repo: null,
      branch: null,
      dirty: false,
      diffAdded: 0,
      diffRemoved: 0,
      ports: [],
      hasTranscript: false,
      transcriptProfile: null,
      backend: 'herdr',
      remoteHost: 'm2',
      herdrTerminalId: 'm2/t9',
    });

    for (const block of [local, remote]) {
      if (this.store.hasMeta(block.blockId)) {
        const persisted = this.store.getMeta(block.blockId, block);

        block.pinned = persisted.pinned;
        block.muted = persisted.muted;
        block.unread = persisted.unread;
        block.unreadCount = persisted.unreadCount;
      }

      this.blocks.set(block.blockId, block);
    }

    const pane = (b: BlockSummary): SessionGroup['windows'][number]['panes'][number] => ({
      blockId: b.blockId,
      layer: 'tiled',
      x: 0,
      y: 0,
      w: 1,
      h: 1,
      focused: true,
      state: b.state,
      agent: b.agent,
      title: b.title,
    });

    for (const b of [local, remote]) {
      this.sessions.push({
        sessionId: b.sessionId,
        label: b.sessionLabel,
        revision: this.revision,
        activeWindowId: b.windowId,
        windows: [
          {
            windowId: b.windowId,
            sessionId: b.sessionId,
            label: b.windowLabel,
            index: 0,
            focusedBlockId: b.blockId,
            panes: [pane(b)],
          },
        ],
        backend: 'herdr',
        remoteHost: b.remoteHost ?? null,
      });
    }
  }

  /** Test helper for simulating freshly painted prompts (<300 ms arming delay) or draft text. */
  setDemoPromptPaintedAt(blockId: string, iso: string): void {
    const block = this.blocks.get(blockId);

    if (block?.prompt) {
      block.prompt.paintedAt = iso;
    }
  }

  setDemoScreenContent(blockId: string, vtContent: string): void {
    const screen = this.screens.get(blockId);

    if (screen) {
      screen.content = vtContent;
      screen.snapshotSeq += 1;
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
        // Isolate subscriber errors.
      }
    }
  }

  private emitTerminalBytes(blockId: string, vtText: string): void {
    const screen = this.screens.get(blockId);

    if (screen) {
      screen.content += vtText;
      screen.snapshotSeq += 1;
    }

    const subs = this.terminalSubs.get(blockId);

    if (!subs || subs.size === 0) {
      return;
    }

    const bytes = this.encoder.encode(vtText);

    for (const sub of subs) {
      sub.onData(bytes);
    }
  }

  private syncPaneRect(block: BlockSummary): void {
    for (const session of this.sessions) {
      for (const win of session.windows) {
        for (const pane of win.panes) {
          if (pane.blockId === block.blockId) {
            pane.state = block.state;
            pane.agent = block.agent;
            pane.title = block.title;
          }
        }
      }
    }
  }

  private sortedBlocks(): BlockSummary[] {
    return sortBlocksPulse(Array.from(this.blocks.values()));
  }

  private broadcastBlockUpsert(block: BlockSummary, includeSessions = false): void {
    this.syncPaneRect(block);
    this.revision += 1;
    this.generatedAt = new Date().toISOString();
    const { attentionCount, counts } = computeCounts(this.sortedBlocks());

    this.emit({
      t: 'block_upsert',
      revision: this.revision,
      block: structuredClone(block),
      attentionCount,
      counts,
    });

    if (includeSessions) {
      this.emit({
        t: 'sessions_changed',
        revision: this.revision,
        sessions: structuredClone(this.sessions),
      });
    }
  }

  private requireBlock(blockId: string): BlockSummary {
    const block = this.blocks.get(blockId);

    if (!block) {
      throw new BridgeError('not_found', `Unknown blockId: ${blockId}`);
    }

    return block;
  }

  async start(): Promise<void> {
    if (this.config.demoTick && !this.tickTimer) {
      this.tickTimer = setInterval(() => this.runDemoTick(), this.config.demoTickIntervalMs);
    }
  }

  async stop(): Promise<void> {
    if (this.tickTimer) {
      clearInterval(this.tickTimer);
      this.tickTimer = null;
    }

    this.terminalSubs.clear();
  }

  private runDemoTick(): void {
    this.tickCounter += 1;
    const now = new Date().toISOString();

    for (const block of this.blocks.values()) {
      if (block.state === 'working') {
        const nextProgress = ((block.progress ?? 10) + 4) % 96;

        block.progress = Math.max(8, nextProgress);
        block.updatedAt = now;
        this.emitTerminalBytes(
          block.blockId,
          `\n\u001b[2m[tick ${this.tickCounter}]\u001b[0m \u001b[33m⠋\u001b[0m progress \u001b[1m${block.progress}%\u001b[0m`
        );
        this.broadcastBlockUpsert(block);
      }
    }

    if (this.voice.place === 'room' && this.tickCounter % 3 === 0) {
      const seg: VoiceCaptionSegment = {
        id: `seg:tick-${this.tickCounter}`,
        role: 'assistant',
        text: `Monitoring ${this.blocks.size} demo panes (${computeCounts(this.sortedBlocks()).attentionCount} waiting).`,
        closed: true,
        at: now,
        blockId: this.voice.mode === 'session' ? this.voice.attachedBlockId : null,
      };

      this.voiceCaptions.push(seg);
      this.emit({ t: 'voice_caption', segment: seg });
    }
  }

  async getHealth(): Promise<HealthResponse> {
    return {
      ok: true,
      protocolVersion: PROTOCOL_VERSION,
      version: BRIDGE_VERSION,
      mode: 'demo',
      rexConnected: true,
      rexApiRevision: REX_API_REVISION,
      rexServerVersion: this.host.rexServerVersion,
      bosunAvailable: true,
      sttAvailable: true,
      hostName: this.host.hostName,
      uptimeMs: Date.now() - this.startedAt,
      now: new Date().toISOString(),
      herdrConnected: true,
    };
  }

  getState(): StateSnapshot {
    const blocks = this.sortedBlocks().map((b) => structuredClone(b));
    const { attentionCount, counts } = computeCounts(blocks);

    return {
      protocolVersion: PROTOCOL_VERSION,
      mode: 'demo',
      revision: this.revision,
      generatedAt: this.generatedAt,
      host: structuredClone(this.host),
      attentionCount,
      counts,
      sessions: structuredClone(this.sessions),
      blocks,
      voice: structuredClone(this.voice),
    };
  }

  async getBlockDetail(blockId: string): Promise<BlockDetail> {
    const block = this.requireBlock(blockId);
    const detail = this.details.get(blockId) ?? {
      process: {
        lastExit: block.lastExit,
        home: '/Users/dev',
        child: null,
        foreground: {
          pid: 50000,
          name: block.agentApp,
          argv0: block.agentApp,
          path: `/bin/${block.agentApp}`,
          cwd: block.cwd,
        },
        ancestors: [],
      },
      oscHistory: [],
      ports: [],
      modes: {
        bracketedPaste2004: block.mode2004,
        altScreen: false,
        applicationCursor: false,
        focusEvents: false,
        mouseTracking: false,
        kittyKeyboard: false,
      },
      size: {
        cols: block.cols,
        rows: block.rows,
        cellWidthPx: 7,
        cellHeightPx: 14,
      },
    };

    return {
      ok: true,
      block: structuredClone(block),
      process: structuredClone(detail.process),
      oscHistory: structuredClone(detail.oscHistory),
      ports: structuredClone(detail.ports),
      modes: structuredClone(detail.modes),
      size: structuredClone(detail.size),
    };
  }

  async patchBlockMeta(
    blockId: string,
    patch: { pinned?: boolean; muted?: boolean; unread?: boolean }
  ): Promise<{ blockId: string; meta: BlockMeta }> {
    const block = this.requireBlock(blockId);
    const updated = this.store.patchMeta(blockId, patch, block);
    const meta: BlockMeta = {
      pinned: updated.pinned,
      muted: updated.muted,
      unread: updated.unread,
      unreadCount: updated.unreadCount,
    };

    block.pinned = meta.pinned;
    block.muted = meta.muted;
    block.unread = meta.unread;
    block.unreadCount = meta.unreadCount;

    this.revision += 1;
    this.emit({
      t: 'meta_updated',
      revision: this.revision,
      blockId,
      meta,
    });
    this.broadcastBlockUpsert(block);

    return { blockId, meta };
  }

  async getTranscript(
    blockId: string,
    opts?: { before?: string | null; limit?: number }
  ): Promise<TranscriptPage> {
    this.requireBlock(blockId);
    const stored = this.transcripts.get(blockId);

    if (!stored) {
      return {
        ok: true,
        blockId,
        source: 'none',
        profilePath: null,
        sessionFile: null,
        hasMore: false,
        nextCursor: null,
        totalTurns: 0,
        turns: [],
      };
    }

    const page = paginateTurns(stored.turns, opts?.before, opts?.limit);

    return {
      ok: true,
      blockId,
      source: stored.source,
      profilePath: stored.profilePath,
      sessionFile: stored.sessionFile,
      ...page,
      turns: structuredClone(page.turns),
    };
  }

  async getScreen(
    blockId: string,
    opts?: { format?: 'vt' | 'text'; lines?: number; unwrap?: boolean }
  ): Promise<ScreenResponse> {
    const block = this.requireBlock(blockId);
    const format = opts?.format === 'text' ? 'text' : 'vt';
    const lines = Math.max(1, Math.min(10_000, Math.floor(opts?.lines ?? 2000)));
    const stored = this.screens.get(blockId) ?? {
      ok: true as const,
      blockId,
      format: 'vt' as const,
      cols: block.cols,
      rows: block.rows,
      cursorX: 0,
      cursorY: 1,
      cursorVisible: true,
      mode2004: block.mode2004,
      altScreen: false,
      ownerClientId: block.ownerClientId,
      snapshotSeq: 1,
      content: `\u001b[36mdev@my-mac\u001b[0m ${block.repo ?? '~'} % `,
    };

    const raw = format === 'text' ? stripAnsi(stored.content) : stored.content;
    const split = raw.split('\n');
    const content = split.length > lines ? split.slice(split.length - lines).join('\n') : raw;

    return {
      ...structuredClone(stored),
      format,
      cols: block.cols,
      rows: block.rows,
      mode2004: block.mode2004,
      ownerClientId: block.ownerClientId,
      content,
    };
  }

  async checkFileTarget(blockId: string): Promise<void> {
    this.requireBlock(blockId);
  }

  /** Demo uploads go nowhere; the reply only has the shape of a real one. */
  async putFile(blockId: string, upload: StagedUpload): Promise<UploadedFile> {
    this.requireBlock(blockId);

    const name = upload.name.replace(/\s+/g, '_');

    return { ok: true, blockId, name, bytes: upload.bytes, path: `/demo/files/${name}` };
  }

  async sendToBlock(blockId: string, req: SendRequest): Promise<SendResponse> {
    const block = this.requireBlock(blockId);

    if (typeof req.text !== 'string') {
      throw new BridgeError('invalid_request', 'text must be a string.');
    }

    assertSendPayloadSize(req.text);
    const submit = req.submit !== false;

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

    if (block.state === 'blocked') {
      throw new BridgeError(
        'agent_blocked',
        'Pane is blocked on a prompt; answer via /prompt/answer instead of blind send.'
      );
    }

    const payload = prepareSendPayload(req.text, block.mode2004, {
      flattenNewlines: req.flattenNewlines,
      allowUnsafeNewlines: req.allowUnsafeNewlines,
    });

    const t0 = performance.now();

    if (!req.forceWhileTyping) {
      const screen = this.screens.get(blockId);
      const draft = inspectDraftColorAware(screen?.content ?? '');

      if (draft.busy) {
        throw new BridgeError('input_busy', 'Mac user appears to be typing in this pane.', {
          details: { draftPreview: draft.draftPreview ?? '' },
        });
      }
    }

    const draftCheckMs = Math.round(performance.now() - t0);
    const now = new Date().toISOString();
    const safeText = redactSecrets(payload);

    // Emit realistic ANSI VT output over subscribed terminal streams.
    const vtChunk =
      block.agent === 'shell'
        ? `${safeText}${submit ? `\n\u001b[32m✓\u001b[0m \u001b[2m(demo exec ok)\u001b[0m\n\u001b[36mdev@my-mac\u001b[0m ${block.repo ?? '~'} % ` : ''}`
        : `\n\u001b[1;34m>\u001b[0m ${safeText}${submit ? `\n\u001b[33m⠋\u001b[0m \u001b[2mProcessing demo turn…\u001b[0m\n\u001b[32m●\u001b[0m Acknowledged: \u001b[36m${safeText.slice(0, 80)}\u001b[0m\n\u001b[2m> Ask a follow-up…\u001b[0m` : ''}`;

    this.emitTerminalBytes(blockId, vtChunk);

    if (submit) {
      // Append transcript turn when block supports transcripts.
      const tx = this.transcripts.get(blockId);

      if (tx) {
        const userTurn: TranscriptTurn = {
          turnId: generateRexId('turn'),
          blockId,
          role: 'user',
          text: safeText,
          timestamp: now,
          streaming: false,
          model: null,
          tools: [],
          durationMs: null,
        };
        const replyTurn: TranscriptTurn = {
          turnId: generateRexId('turn'),
          blockId,
          role: 'assistant',
          text: `Demo bridge received your message (\`${safeText.slice(0, 60)}\`) with DEC mode 2004 ${block.mode2004 ? 'ON' : 'OFF'}.`,
          timestamp: now,
          streaming: false,
          model:
            block.agent === 'codex'
              ? 'gpt-5.3-codex'
              : block.agent === 'agy'
                ? 'gemini-4-neon'
                : 'claude-opus-4-6',
          tools: [],
          durationMs: 120,
        };

        tx.turns.push(userTurn, replyTurn);
        tx.totalTurns = tx.turns.length;
        this.emit({ t: 'transcript_append', blockId, turns: [userTurn, replyTurn] });
      }

      block.lastWords = truncateLastWords(safeText);
      block.updatedAt = now;

      if (block.agent !== 'shell' && (block.state === 'idle' || block.state === 'done')) {
        block.state = 'working';
        block.activity = demoActivity();
        block.progress = 15;
      }

      this.broadcastBlockUpsert(block, true);
    }

    const bytesWritten = Buffer.byteLength(payload, 'utf8') + (submit ? 1 : 0);
    const response: SendResponse = {
      ok: true,
      blockId,
      idempotencyKey: req.idempotencyKey,
      status: 'sent',
      bytesWritten,
      mode2004: block.mode2004,
      draftCheckMs,
      sentAt: now,
    };

    this.store.saveIdempotency('send', req.idempotencyKey, claim.digest, response);

    return response;
  }

  async sendKey(
    blockId: string,
    rawKey: string,
    idempotencyKey?: string
  ): Promise<{ ok: true; blockId: string; key: string; bytesWritten: number }> {
    const block = this.requireBlock(blockId);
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

      const res = this.applyDemoKey(block, key);

      this.store.saveIdempotency('key', idempotencyKey, claim.digest, res);

      return res;
    }

    return this.applyDemoKey(block, key);
  }

  private applyDemoKey(
    block: BlockSummary,
    key: string
  ): { ok: true; blockId: string; key: string; bytesWritten: number } {
    const now = new Date().toISOString();

    if (key === 'ctrl+c' || key === 'escape') {
      const label = key === 'ctrl+c' ? '^C' : '␛';

      this.emitTerminalBytes(
        block.blockId,
        `\n\u001b[33m${label}\u001b[0m \u001b[2m(interrupted)\u001b[0m\n\u001b[2m> Ready…\u001b[0m`
      );

      if (block.state === 'working') {
        block.state = 'idle';
        block.activity = null;
        block.progress = null;
        block.lastWords = `Interrupted via ${key}`;
        block.updatedAt = now;
        this.broadcastBlockUpsert(block, true);
      }
    } else if (key === 'enter') {
      this.emitTerminalBytes(block.blockId, '\n');
    } else {
      this.emitTerminalBytes(block.blockId, `\u001b[2m[${key}]\u001b[0m`);
    }

    return { ok: true, blockId: block.blockId, key, bytesWritten: key.length };
  }

  async sendRawTerminalInput(blockId: string, data: string): Promise<void> {
    this.requireBlock(blockId);

    if (Buffer.byteLength(data, 'utf8') > 4096) {
      throw new BridgeError('payload_too_large', 'Raw terminal input exceeds 4 KiB limit.');
    }

    if (data === '\x03') {
      await this.sendKey(blockId, 'ctrl+c');

      return;
    }

    if (data === '\x1b') {
      await this.sendKey(blockId, 'escape');

      return;
    }

    this.emitTerminalBytes(blockId, data === '\r' ? '\n' : data);
  }

  async answerPrompt(blockId: string, req: PromptAnswerRequest): Promise<PromptAnswerResponse> {
    const block = this.requireBlock(blockId);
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

    const prompt = block.prompt;

    if (!prompt || block.state !== 'blocked') {
      throw new BridgeError('not_found', 'No active prompt on this block.');
    }

    const result = await verifyAndAnswerPrompt({
      prompt,
      promptId: req.promptId,
      optionId: req.optionId,
      fingerprint: req.fingerprint,
      confirmed: req.confirmed,
      customText: req.customText,
      readCurrentFingerprint: async () => this.blocks.get(blockId)?.prompt?.fingerprint ?? null,
      sendAnswer: async (option, customText) => {
        const now = new Date().toISOString();
        const detailNote = customText?.trim() ? ` — ${redactSecrets(customText.trim())}` : '';

        block.prompt = null;
        block.blockedKind = null;
        block.elevatedChildStatus = false;
        block.state = option.style === 'danger' ? 'idle' : 'working';
        block.activity = block.state === 'working' ? demoActivity() : null;
        block.progress = block.state === 'working' ? 12 : null;
        block.lastWords = truncateLastWords(
          option.style === 'danger'
            ? `Denied: ${option.label}${detailNote}`
            : `Approved (${option.shortLabel})${detailNote} — resuming…`
        );
        block.updatedAt = now;

        const detail = this.details.get(blockId);

        if (detail) {
          detail.oscHistory.push({
            id: null,
            state: block.state,
            kind: null,
            app: block.agentApp,
            effectiveApp: block.agentApp,
            progress: block.progress,
            message: block.lastWords,
            updatedAt: now,
            ownerPid: detail.process.foreground?.pid ?? 41112,
            ownerName: detail.process.foreground?.name ?? block.agentApp,
            stale: false,
            elevated: false,
          });
        }

        this.emitTerminalBytes(
          blockId,
          `\n\u001b[32m✓\u001b[0m Selected: \u001b[1m${option.label}\u001b[0m${detailNote}\n\u001b[33m⠋\u001b[0m Resuming task…\n\u001b[2m> Working… press Esc to interrupt\u001b[0m`
        );

        const tx = this.transcripts.get(blockId);

        if (tx) {
          const lastTurn = tx.turns[tx.turns.length - 1];

          if (lastTurn) {
            for (const tool of lastTurn.tools) {
              if (tool.status === 'blocked') {
                tool.status = option.style === 'danger' ? 'error' : 'running';
                tool.outputPreview =
                  option.style === 'danger' ? 'Denied by user.' : 'Approved; running command…';
              }
            }

            this.emit({ t: 'transcript_update', blockId, turn: structuredClone(lastTurn) });
          }

          const followUp: TranscriptTurn = {
            turnId: generateRexId('turn'),
            blockId,
            role: 'assistant',
            text:
              option.style === 'danger'
                ? `Understood — cancelled after **${option.label}**${detailNote}.`
                : `Proceeding with **${option.label}**${detailNote}.`,
            timestamp: now,
            streaming: block.state === 'working',
            model: 'claude-opus-4-6',
            tools: [],
            durationMs: null,
          };

          tx.turns.push(followUp);
          tx.totalTurns = tx.turns.length;
          this.emit({ t: 'transcript_append', blockId, turns: [followUp] });
        }

        this.broadcastBlockUpsert(block, true);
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
    const block = this.requireBlock(blockId);
    const detail = this.details.get(blockId);

    if (mode === 'take') {
      block.ownerClientId = DEMO_BRIDGE_CLIENT_ID;

      if (cols && rows && cols >= 10 && rows >= 4) {
        block.cols = cols;
        block.rows = rows;

        if (detail) {
          detail.size.cols = cols;
          detail.size.rows = rows;
        }
      }
    } else {
      block.ownerClientId = DEMO_MAC_CLIENT_ID;
    }

    const subs = this.terminalSubs.get(blockId);

    if (subs) {
      for (const sub of subs) {
        sub.onMeta({
          blockId,
          ownerClientId: block.ownerClientId,
          cols: block.cols,
          rows: block.rows,
        });
      }
    }

    this.broadcastBlockUpsert(block);

    return {
      ok: true,
      blockId,
      owned: mode === 'take',
      ownerClientId: block.ownerClientId,
      cols: block.cols,
      rows: block.rows,
    };
  }

  async resizeBlock(
    blockId: string,
    cols: number,
    rows: number,
    cellWidthPx?: number,
    cellHeightPx?: number
  ): Promise<{ ok: true; blockId: string; cols: number; rows: number }> {
    const block = this.requireBlock(blockId);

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

    if (block.ownerClientId !== DEMO_BRIDGE_CLIENT_ID) {
      throw new BridgeError(
        'conflict',
        'Block is not owned by this client; take ownership (Fit mode) before resizing.'
      );
    }

    block.cols = cols;
    block.rows = rows;
    const detail = this.details.get(blockId);

    if (detail) {
      detail.size.cols = cols;
      detail.size.rows = rows;

      if (cellWidthPx) {
        detail.size.cellWidthPx = cellWidthPx;
      }

      if (cellHeightPx) {
        detail.size.cellHeightPx = cellHeightPx;
      }
    }

    const subs = this.terminalSubs.get(blockId);

    if (subs) {
      for (const sub of subs) {
        sub.onMeta({ blockId, cols, rows });
      }
    }

    return { ok: true, blockId, cols, rows };
  }

  async getDiff(blockId: string): Promise<DiffResponse> {
    this.requireBlock(blockId);
    const diff = this.diffs.get(blockId);

    if (!diff) {
      return {
        ok: true,
        blockId,
        git: null,
        truncated: false,
        files: [],
      };
    }

    return structuredClone(diff);
  }

  async focusMac(blockId: string): Promise<{ ok: true; blockId: string; clientId: string }> {
    const block = this.requireBlock(blockId);

    for (const session of this.sessions) {
      if (session.sessionId === block.sessionId) {
        session.activeWindowId = block.windowId;

        for (const win of session.windows) {
          if (win.windowId === block.windowId) {
            win.focusedBlockId = blockId;

            for (const pane of win.panes) {
              pane.focused = pane.blockId === blockId;
            }
          }
        }
      }
    }

    this.revision += 1;
    this.emit({
      t: 'sessions_changed',
      revision: this.revision,
      sessions: structuredClone(this.sessions),
    });

    return {
      ok: true,
      blockId,
      clientId: this.actionsClientId ?? DEMO_MAC_CLIENT_ID,
    };
  }

  async getActions(query?: string | null): Promise<ActionsResponse> {
    return {
      ok: true,
      clientId: this.actionsClientId,
      clientLabel: this.actionsClientLabel,
      actions: filterActions(this.actions, query),
    };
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
      catalog: this.actions,
    });

    if (item.name === 'session.select' && req.blockId) {
      await this.focusMac(req.blockId);
    } else if (item.name === 'pane.split.right' && req.blockId) {
      await this.splitBlock(req.blockId, { direction: 'right' });
    } else if (item.name === 'pane.split.down' && req.blockId) {
      await this.splitBlock(req.blockId, { direction: 'down' });
    } else if (item.name === 'pane.close' && req.blockId) {
      await this.closeBlock(req.blockId, req.confirmed);
    } else if (item.name === 'client.tab.mute' && req.blockId) {
      const b = this.requireBlock(req.blockId);

      await this.patchBlockMeta(req.blockId, { muted: !b.muted });
    } else if (item.name === 'client.tab.unread' && req.blockId) {
      const b = this.requireBlock(req.blockId);

      await this.patchBlockMeta(req.blockId, { unread: !b.unread });
    } else if (req.blockId) {
      this.requireBlock(req.blockId);
    }

    return {
      ok: true,
      action: item.name,
      performedAt: new Date().toISOString(),
    };
  }

  private createDemoBlock(params: {
    sessionId: string;
    sessionLabel: string;
    windowId: string;
    windowLabel: string;
    cwd?: string;
    preset?: AgentKind;
    title?: string;
  }): BlockSummary {
    const blockId = generateRexId('block');
    const agent: AgentKind = params.preset ?? 'shell';
    const agentApp =
      agent === 'claude'
        ? 'claude-code'
        : agent === 'codex'
          ? 'codex'
          : agent === 'agy'
            ? 'antigravity'
            : 'zsh';
    const cwd = params.cwd || '/Users/dev/Developer/proj/rex-app';
    const now = new Date().toISOString();
    const hasTranscript = agent !== 'shell';
    const title = params.title || `${agentApp} · ${params.windowLabel}`;

    const block: BlockSummary = {
      blockId,
      sessionId: params.sessionId,
      windowId: params.windowId,
      sessionLabel: params.sessionLabel,
      windowLabel: params.windowLabel,
      title,
      agent,
      agentApp,
      state: 'idle',
      blockedKind: null,
      progress: null,
      lastWords: hasTranscript ? `Ready (${agentApp})` : 'dev@my-mac %',
      cwd,
      repo: cwd.split('/').filter(Boolean).pop() ?? null,
      branch: 'main',
      dirty: false,
      diffAdded: 0,
      diffRemoved: 0,
      ports: [],
      hasTranscript,
      transcriptProfile:
        agent === 'claude'
          ? '~/.claude'
          : agent === 'codex'
            ? '~/.codex'
            : agent === 'agy'
              ? '~/.gemini'
              : null,
      voiceAttached: false,
      lastExit: 0,
      mode2004: true,
      cols: 120,
      rows: 36,
      ownerClientId: DEMO_MAC_CLIENT_ID,
      pinned: false,
      muted: false,
      unread: false,
      unreadCount: 0,
      updatedAt: now,
      prompt: null,
      elevatedChildStatus: false,
      flavor: 'terminal',
    };

    this.blocks.set(blockId, block);
    this.screens.set(blockId, {
      ok: true,
      blockId,
      format: 'vt',
      cols: block.cols,
      rows: block.rows,
      cursorX: 0,
      cursorY: 1,
      cursorVisible: true,
      mode2004: true,
      altScreen: false,
      ownerClientId: block.ownerClientId,
      snapshotSeq: 1,
      content: hasTranscript
        ? `\u001b[1m${agentApp}\u001b[0m \u001b[2m· ${cwd}\u001b[0m\n\u001b[2m> Ask a follow-up…\u001b[0m`
        : `\u001b[36mdev@my-mac\u001b[0m ${block.repo ?? '~'} % `,
    });

    if (hasTranscript) {
      this.transcripts.set(blockId, {
        ok: true,
        blockId,
        source: agent === 'claude' ? 'claude' : agent === 'codex' ? 'codex' : 'agy',
        profilePath: block.transcriptProfile,
        sessionFile: `${block.transcriptProfile}/demo-${blockId.slice(-8)}.jsonl`,
        hasMore: false,
        nextCursor: null,
        totalTurns: 0,
        turns: [],
      });
    }

    return block;
  }

  async createSession(req: {
    label?: string;
    cwd?: string;
    preset?: AgentKind;
  }): Promise<{ ok: true; sessionId: string; windowId: string; blockId: string }> {
    const sessionId = generateRexId('session');
    const windowId = generateRexId('window');
    const label = req.label?.trim() || `session-${this.sessions.length + 1}`;
    const windowLabel = 'Main';
    const block = this.createDemoBlock({
      sessionId,
      sessionLabel: label,
      windowId,
      windowLabel,
      cwd: req.cwd,
      preset: req.preset,
    });

    this.sessions.push({
      sessionId,
      label,
      revision: 1,
      activeWindowId: windowId,
      windows: [
        {
          windowId,
          sessionId,
          label: windowLabel,
          index: 0,
          focusedBlockId: block.blockId,
          panes: [
            {
              blockId: block.blockId,
              layer: 'tiled',
              x: 0,
              y: 0,
              w: 1,
              h: 1,
              focused: true,
              state: block.state,
              agent: block.agent,
              title: block.title,
            },
          ],
        },
      ],
    });

    this.broadcastBlockUpsert(block, true);

    return { ok: true, sessionId, windowId, blockId: block.blockId };
  }

  async createWindow(
    sessionId: string,
    req: { label?: string; cwd?: string; preset?: AgentKind }
  ): Promise<{ ok: true; sessionId: string; windowId: string; blockId: string }> {
    const session = this.sessions.find((s) => s.sessionId === sessionId);

    if (!session) {
      throw new BridgeError('not_found', `Unknown sessionId: ${sessionId}`);
    }

    const windowId = generateRexId('window');
    const index = session.windows.length;
    const windowLabel = req.label?.trim() || `Window ${index + 1}`;
    const block = this.createDemoBlock({
      sessionId,
      sessionLabel: session.label,
      windowId,
      windowLabel,
      cwd: req.cwd,
      preset: req.preset,
    });

    session.revision += 1;
    session.windows.push({
      windowId,
      sessionId,
      label: windowLabel,
      index,
      focusedBlockId: block.blockId,
      panes: [
        {
          blockId: block.blockId,
          layer: 'tiled',
          x: 0,
          y: 0,
          w: 1,
          h: 1,
          focused: true,
          state: block.state,
          agent: block.agent,
          title: block.title,
        },
      ],
    });

    this.broadcastBlockUpsert(block, true);

    return { ok: true, sessionId, windowId, blockId: block.blockId };
  }

  async splitBlock(
    blockId: string,
    req: { direction: 'right' | 'down'; cwd?: string; preset?: AgentKind }
  ): Promise<{ ok: true; sessionId: string; windowId: string; blockId: string }> {
    if (req.direction !== 'right' && req.direction !== 'down') {
      throw new BridgeError('invalid_request', 'direction must be "right" or "down".');
    }

    const anchor = this.requireBlock(blockId);
    const session = this.sessions.find((s) => s.sessionId === anchor.sessionId);
    const win = session?.windows.find((w) => w.windowId === anchor.windowId);
    const pane = win?.panes.find((p) => p.blockId === blockId);

    if (!session || !win || !pane) {
      throw new BridgeError('not_found', `Pane layout not found for ${blockId}`);
    }

    const created = this.createDemoBlock({
      sessionId: anchor.sessionId,
      sessionLabel: anchor.sessionLabel,
      windowId: anchor.windowId,
      windowLabel: anchor.windowLabel,
      cwd: req.cwd ?? anchor.cwd,
      preset: req.preset,
    });

    const newRect =
      req.direction === 'right'
        ? (() => {
            const half = Math.round((pane.w / 2) * 1000) / 1000;
            const rightX = Math.round((pane.x + half) * 1000) / 1000;
            const rightW = Math.round((pane.w - half) * 1000) / 1000;

            pane.w = half;

            return { x: rightX, y: pane.y, w: rightW, h: pane.h };
          })()
        : (() => {
            const half = Math.round((pane.h / 2) * 1000) / 1000;
            const bottomY = Math.round((pane.y + half) * 1000) / 1000;
            const bottomH = Math.round((pane.h - half) * 1000) / 1000;

            pane.h = half;

            return { x: pane.x, y: bottomY, w: pane.w, h: bottomH };
          })();

    session.revision += 1;
    win.panes.push({
      blockId: created.blockId,
      layer: 'tiled',
      ...newRect,
      focused: false,
      state: created.state,
      agent: created.agent,
      title: created.title,
    });

    this.broadcastBlockUpsert(created, true);

    return {
      ok: true,
      sessionId: created.sessionId,
      windowId: created.windowId,
      blockId: created.blockId,
    };
  }

  async closeBlock(
    blockId: string,
    confirmed?: boolean
  ): Promise<{ ok: true; blockId: string; emptySessionRemaining: boolean }> {
    const block = this.requireBlock(blockId);

    if ((block.state === 'working' || block.state === 'blocked') && !confirmed) {
      throw new BridgeError(
        'confirm_required',
        `Block is currently ${block.state}; pass confirmed: true to close it.`
      );
    }

    this.blocks.delete(blockId);
    this.details.delete(blockId);
    this.transcripts.delete(blockId);
    this.screens.delete(blockId);
    this.diffs.delete(blockId);
    this.store.deleteMeta(blockId);
    this.terminalSubs.delete(blockId);

    let emptySessionRemaining = false;
    const session = this.sessions.find((s) => s.sessionId === block.sessionId);

    if (session) {
      session.revision += 1;

      for (const win of session.windows) {
        win.panes = win.panes.filter((p) => p.blockId !== blockId);

        if (win.focusedBlockId === blockId) {
          win.focusedBlockId = win.panes[0]?.blockId ?? null;
        }
      }

      session.windows = session.windows.filter((w) => w.panes.length > 0);
      session.windows.forEach((w, idx) => {
        w.index = idx;
      });

      if (session.windows.length === 0) {
        // Matches Rex rev-37 quirk: closing the last block leaves an empty 0-window session.
        session.activeWindowId = null;
        emptySessionRemaining = true;
      } else if (!session.windows.some((w) => w.windowId === session.activeWindowId)) {
        session.activeWindowId = session.windows[0]!.windowId;
      }
    }

    this.revision += 1;
    this.generatedAt = new Date().toISOString();
    const { attentionCount, counts } = computeCounts(this.sortedBlocks());

    this.emit({
      t: 'block_removed',
      revision: this.revision,
      blockId,
      sessionId: block.sessionId,
      windowId: block.windowId,
      attentionCount,
      counts,
    });
    this.emit({
      t: 'sessions_changed',
      revision: this.revision,
      sessions: structuredClone(this.sessions),
    });

    return { ok: true, blockId, emptySessionRemaining };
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
    const limit = Math.max(1, Math.min(200, Math.floor(opts.limit ?? 50)));
    const query = opts.query.trim();
    const needle = query.toLowerCase();

    let rosterHits: RosterSearchHit[] = [];
    const transcriptHits: TranscriptSearchHit[] = [];
    let capped = false;

    if (scope === 'all' || scope === 'roster') {
      rosterHits = searchRoster(this.sortedBlocks(), query, limit);

      for (const hit of rosterHits) {
        if (opts.signal?.aborted) {
          break;
        }

        callbacks?.onRosterHit?.(hit);
      }
    }

    if (
      (scope === 'all' || scope === 'transcripts') &&
      needle.length > 0 &&
      !opts.signal?.aborted
    ) {
      for (const [blockId, page] of this.transcripts) {
        if (opts.signal?.aborted || capped) {
          break;
        }

        const block = this.blocks.get(blockId);

        if (!block) {
          continue;
        }

        for (const turn of page.turns) {
          if (opts.signal?.aborted) {
            break;
          }

          if (turn.role !== 'user' && turn.role !== 'assistant') {
            continue;
          }

          const idx = turn.text.toLowerCase().indexOf(needle);

          if (idx === -1) {
            continue;
          }

          const { snippet, matchStart, matchLength } = buildMatchSnippet(
            turn.text,
            idx,
            needle.length
          );
          const hit: TranscriptSearchHit = {
            blockId,
            turnId: turn.turnId,
            role: turn.role,
            title: block.title,
            agent: block.agent,
            timestamp: turn.timestamp,
            snippet,
            matchStart,
            matchLength,
          };

          transcriptHits.push(hit);
          callbacks?.onTranscriptHit?.(hit);

          if (transcriptHits.length >= limit) {
            capped = true;
            break;
          }
        }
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

  async subscribeTerminal(
    blockId: string,
    opts: { mode: 'watch' | 'fit'; cols?: number; rows?: number; replayLines?: number },
    callbacks: TerminalSubscriptionCallbacks
  ): Promise<() => void> {
    this.requireBlock(blockId);

    if (opts.mode === 'fit') {
      await this.ownBlock(blockId, 'take', opts.cols, opts.rows);
    }

    const screen = await this.getScreen(blockId, {
      format: 'vt',
      lines: opts.replayLines ?? 2000,
      unwrap: true,
    });
    const replayBytes = this.encoder.encode(screen.content);

    let set = this.terminalSubs.get(blockId);

    if (!set) {
      set = new Set();
      this.terminalSubs.set(blockId, set);
    }

    set.add(callbacks);

    callbacks.onReady(
      {
        blockId,
        cols: screen.cols,
        rows: screen.rows,
        mode2004: screen.mode2004,
        altScreen: screen.altScreen,
        ownerClientId: screen.ownerClientId,
        snapshotSeq: screen.snapshotSeq,
        reset: true,
      },
      replayBytes
    );

    let unsubscribed = false;

    return () => {
      if (unsubscribed) {
        return;
      }

      unsubscribed = true;
      const subs = this.terminalSubs.get(blockId);

      if (subs) {
        subs.delete(callbacks);

        if (subs.size === 0) {
          this.terminalSubs.delete(blockId);
        }
      }

      if (opts.mode === 'fit' && this.blocks.has(blockId)) {
        void this.ownBlock(blockId, 'release').catch(() => {});
      }
    };
  }

  subscribeTranscript(_blockId: string): () => void {
    // Demo transcript updates flow straight through emit('transcript_append' | 'transcript_update').
    return () => {};
  }

  async getVoicePlace(): Promise<VoicePlaceState> {
    return structuredClone(this.voice);
  }

  async getVoiceToken(
    deviceRaw: string | null,
    kindRaw: string | null
  ): Promise<VoiceTokenResponse> {
    const { device } = validateVoiceIdentity(deviceRaw, kindRaw);

    return {
      ok: true,
      url: this.voice.livekitUrl ?? this.config.livekitUrl,
      token: makeDemoJwt(device, this.voice.room),
      room: this.voice.room,
      identity: device,
      expiresInSec: 86_400,
      demo: true,
    };
  }

  async claimVoice(): Promise<VoiceClaimResponse> {
    this.voice.place = 'room';
    this.voice.call = 'live';
    this.voice.audio = 'phone';
    this.voice.helper = true;
    this.voice.active = this.voice.active || 'pixel-app';
    this.voice.transition = null;
    this.voice.error = null;
    this.emit({ t: 'voice_place', voice: structuredClone(this.voice) });

    const caption: VoiceCaptionSegment = {
      id: `seg:claim-${Date.now()}`,
      role: 'system',
      text: 'Demo voice connected to room bosun.',
      closed: true,
      at: new Date().toISOString(),
      blockId: this.voice.mode === 'session' ? this.voice.attachedBlockId : null,
    };

    this.voiceCaptions.push(caption);
    this.emit({ t: 'voice_caption', segment: caption });

    return {
      ok: true,
      via: 'demo',
      place: 'room',
      transition: null,
      reason: null,
    };
  }

  async wakeVoice(body?: { audio?: 'keep' }): Promise<VoiceClaimResponse> {
    if (body?.audio !== 'keep') {
      this.voice.audio = 'phone';
    }

    this.voice.place = 'room';
    this.voice.call = 'live';
    this.voice.helper = true;
    this.emit({ t: 'voice_place', voice: structuredClone(this.voice) });

    return {
      ok: true,
      via: 'demo',
      place: 'room',
      transition: null,
      reason: null,
    };
  }

  async attachVoice(req: VoiceAttachRequest): Promise<VoiceAttachResponse> {
    if (req.mode !== 'operator' && req.mode !== 'session') {
      throw new BridgeError('invalid_request', 'mode must be "operator" or "session".');
    }

    if (req.mode === 'operator') {
      this.voice.mode = 'operator';
      this.voice.attachedBlockId = null;
      this.voice.attachedSessionId = null;

      for (const block of this.blocks.values()) {
        if (block.voiceAttached) {
          block.voiceAttached = false;
          this.broadcastBlockUpsert(block);
        }
      }

      this.emit({ t: 'voice_place', voice: structuredClone(this.voice) });

      return {
        ok: true,
        status: 'started',
        mode: 'operator',
        blockId: null,
        sessionId: null,
        message: 'Demo voice routed to operator mode.',
      };
    }

    const targetBlock = req.blockId
      ? this.requireBlock(req.blockId)
      : req.sessionId
        ? Array.from(this.blocks.values()).find((b) => b.sessionId === req.sessionId)
        : undefined;

    if (!targetBlock) {
      throw new BridgeError('not_found', 'Target blockId or sessionId not found.');
    }

    const previousId = this.voice.attachedBlockId;

    if (
      previousId &&
      previousId !== targetBlock.blockId &&
      !req.take &&
      this.voice.mode === 'session'
    ) {
      return {
        ok: false,
        status: 'running_elsewhere',
        mode: 'session',
        blockId: previousId,
        sessionId: this.voice.attachedSessionId,
        current: `${previousId}:42155`,
        message: 'Voice is attached to another block; retry with take: true.',
      };
    }

    if (req.expect && previousId && req.expect !== `${previousId}:42155`) {
      return {
        ok: false,
        status: 'changed',
        mode: this.voice.mode,
        blockId: previousId,
        sessionId: this.voice.attachedSessionId,
        current: `${previousId}:42155`,
        message: 'Attached voice target changed since expect snapshot.',
      };
    }

    const status =
      this.voice.mode === 'session' && previousId === targetBlock.blockId
        ? 'already_running'
        : previousId && previousId !== targetBlock.blockId
          ? 'moved'
          : 'started';

    this.voice.mode = 'session';
    this.voice.attachedBlockId = targetBlock.blockId;
    this.voice.attachedSessionId = targetBlock.sessionId;

    for (const block of this.blocks.values()) {
      const next = block.blockId === targetBlock.blockId;

      if (block.voiceAttached !== next) {
        block.voiceAttached = next;
        this.broadcastBlockUpsert(block);
      }
    }

    this.emit({ t: 'voice_place', voice: structuredClone(this.voice) });

    return {
      ok: true,
      status,
      mode: 'session',
      blockId: targetBlock.blockId,
      sessionId: targetBlock.sessionId,
      message: `Demo voice attached to ${targetBlock.title}.`,
    };
  }

  async stopVoiceAgent(req: {
    blockId?: string;
    confirmed?: boolean;
  }): Promise<VoiceStopAgentResponse> {
    const target = req.blockId ?? this.voice.attachedBlockId;

    if (!target) {
      throw new BridgeError('not_found', 'No target blockId for stop-agent.');
    }

    await this.sendKey(target, 'escape');

    return {
      ok: true,
      blockId: target,
      action: 'guarded_esc',
      message: 'Sent guarded Escape key to demo agent pane.',
    };
  }

  async getVoiceTranscript(): Promise<VoiceTranscriptResponse> {
    return {
      ok: true,
      available: true,
      segments: structuredClone(this.voiceCaptions),
    };
  }

  getInitialVoiceCaptions(): VoiceCaptionSegment[] {
    return structuredClone(this.voiceCaptions);
  }

  dictate(request: Request): Promise<DictateResponse> {
    return this.transcriber.handleRequest(request);
  }
}
