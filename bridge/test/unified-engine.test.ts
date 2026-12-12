import { afterEach, describe, expect, test } from 'bun:test';
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { RevisionClock } from '../src/backend.ts';
import { parseConfig } from '../src/config.ts';
import { LiveBridgeEngine } from '../src/engine.ts';
import { GitCache } from '../src/git.ts';
import { HerdrAppClient } from '../src/herdr/layout.ts';
import { HerdrProvider } from '../src/herdr/provider.ts';
import { ProcPool } from '../src/proc.ts';
import { startBridgeServer, type RunningBridgeServer } from '../src/server.ts';
import { BridgeStore } from '../src/store.ts';
import type { BlockSummary, BridgeBroadcastEvent } from '../src/types.ts';
import { FocusTracker, UnifiedEngine, orderSessions } from '../src/unified-engine.ts';
import { FakeHcCore, rawTerminal, waitFor } from './helpers/fake-hc.ts';

const tempDirs: string[] = [];
const cleanups: Array<() => Promise<void> | void> = [];

afterEach(async () => {
  for (const fn of cleanups.splice(0).reverse()) {
    await fn();
  }

  for (const dir of tempDirs.splice(0)) {
    rmSync(dir, { recursive: true, force: true });
  }
});

function rexSummary(blockId: string, over: Partial<BlockSummary> = {}): BlockSummary {
  return {
    blockId,
    sessionId: 'session:s1',
    windowId: 'window:w1',
    sessionLabel: 'rex',
    windowLabel: 'w1',
    title: 'rex pane',
    agent: 'shell',
    agentApp: 'zsh',
    state: 'idle',
    blockedKind: null,
    progress: null,
    lastWords: '',
    cwd: '/tmp',
    repo: null,
    branch: null,
    dirty: false,
    diffAdded: 0,
    diffRemoved: 0,
    ports: [],
    hasTranscript: false,
    transcriptProfile: null,
    voiceAttached: false,
    lastExit: null,
    mode2004: false,
    cols: 80,
    rows: 24,
    ownerClientId: null,
    updatedAt: new Date().toISOString(),
    prompt: null,
    elevatedChildStatus: false,
    flavor: 'terminal',
    pinned: false,
    muted: false,
    unread: false,
    unreadCount: 0,
    ...over,
  };
}

interface Built {
  unified: UnifiedEngine;
  live: LiveBridgeEngine;
  herdr: HerdrProvider;
  core: FakeHcCore;
  clock: RevisionClock;
  events: BridgeBroadcastEvent[];
  appSpawns: string[][];
  setFocusAddr: (addr: string | null) => void;
  dir: string;
}

/** `herdr-app ls` output that shows each address in its own tab of one space. */
function lsShowing(addrs: string[]): string {
  return JSON.stringify({
    spaces: [
      {
        id: 'sp1',
        name: 'Space',
        tabs: addrs.map((addr, i) => ({ id: `tb${i + 1}`, name: addr, terminals: [addr] })),
      },
    ],
  });
}

/** `shown` lists terminals the Herdr window still has in a tab; finished ones need it to stay. */
async function build(
  terminals: Array<Record<string, unknown>>,
  opts: { shown?: string[] } = {}
): Promise<Built> {
  const dir = mkdtempSync(join(tmpdir(), 'rex-unified-'));

  tempDirs.push(dir);

  const config = parseConfig([
    '--state-dir',
    dir,
    '--bosun-url',
    'http://127.0.0.1:1',
    '--rex-unix',
    join(dir, 'no-rex.sock'),
  ]);
  const clock = new RevisionClock();
  const store = new BridgeStore(dir);
  const git = new GitCache();
  const focus = new FocusTracker();
  const live = new LiveBridgeEngine(config, {
    keepaliveIntervalMs: 0,
    clock,
    store,
    git,
    onFocusChanged: (id) => focus.report('rex', id),
  });
  const core = new FakeHcCore();
  const appSpawns: string[][] = [];
  let focusAddr: string | null = null;
  const appPool = new ProcPool({
    spawner: (argv) => {
      appSpawns.push(argv);

      if (argv[1] === 'do' && argv[2] === 'tab.new') {
        // The desktop makes the tab; core reports its terminal as a created event.
        queueMicrotask(() =>
          core.sendEvent('created', 't77', rawTerminal('t77', { created_ms: 7 }))
        );
      }

      let body = '{}';

      if (argv[1] === 'status') {
        body = JSON.stringify({ agent: focusAddr });
      } else if (argv[1] === 'ls' && opts.shown) {
        body = lsShowing(opts.shown);
      }

      return { stdout: new Response(body).body!, exited: Promise.resolve(0), kill() {} };
    },
  });

  core.terminals = terminals;
  core.handlers.set('terminal.run', (params, c) => {
    const addr = params.on ? 't5' : 't99';
    const full = params.on ? `${params.on}/${addr}` : addr;

    queueMicrotask(() => c.sendEvent('created', full, rawTerminal(full, { created_ms: 5 })));

    return { address: addr, created_ms: 5 };
  });

  const herdr = new HerdrProvider({
    clock,
    store,
    git,
    pool: new ProcPool({
      spawner: () => {
        throw Object.assign(new Error('none'), { code: 'ENOENT' });
      },
    }),
    homeDir: dir,
    hcBin: '/fake/hc',
    hcSpawner: core.spawner,
    herdrApp: new HerdrAppClient('/fake/herdr-app', appPool),
    focusPollMs: 20,
    transcriptResolver: async () => null,
    log: () => {},
  });
  const unified = new UnifiedEngine({ rex: live, herdr, clock, store, git, focus });
  const events: BridgeBroadcastEvent[] = [];

  unified.onEvent((e) => events.push(e));

  // Fake Rex client: never touches a socket.
  (live as unknown as { rex: unknown }).rex = {
    connected: false,
    currentClientId: null,
    apiRevision: 37,
    wireMismatchCount: 0,
    acceptSessionRevision() {},
    close() {},
  };

  await herdr.start();
  await waitFor(() => herdr.connected, 2_000, 'herdr live');
  cleanups.push(() => herdr.stop());

  if (opts.shown) {
    // The layout is only read while a client is connected.
    const shown = opts.shown;

    unified.setClientCount(1);
    await waitFor(() => shown.every((addr) => herdr.has(`herdr:${addr}`)), 2_000, 'layout');
  }

  return {
    unified,
    live,
    herdr,
    core,
    clock,
    events,
    appSpawns,
    setFocusAddr: (addr) => {
      focusAddr = addr;
    },
    dir,
  };
}

function manyTerminals(n: number): Array<Record<string, unknown>> {
  return Array.from({ length: n }, (_, i) => rawTerminal(`t${i + 1}`, { created_ms: 100 + i }));
}

describe('session order', () => {
  // Seen 2026-12-10: four pane-less Rex sessions filled the first screen of Spaces.
  test('sessions without panes sink below the ones holding work, order otherwise kept', () => {
    const session = (sessionId: string, panes: number[]) =>
      ({
        sessionId,
        windows: panes.map((count, i) => ({
          windowId: `${sessionId}-w${i}`,
          panes: Array.from({ length: count }, (_, p) => ({ blockId: `${sessionId}-${i}-${p}` })),
        })),
      }) as unknown as Parameters<typeof orderSessions>[0][number];
    const ordered = orderSessions([
      session('rex-empty', []),
      session('rex-window-no-panes', [0]),
      session('rex-live', [1]),
      session('herdr-a', [2, 1]),
      session('herdr-b', [1]),
    ]);

    expect(ordered.map((s) => s.sessionId)).toEqual([
      'rex-live',
      'herdr-a',
      'herdr-b',
      'rex-empty',
      'rex-window-no-panes',
    ]);
  });
});

describe('UnifiedEngine roster', () => {
  test('a Rex session_view_changed eviction leaves all 46 Herdr blocks in place', async () => {
    const b = await build(manyTerminals(46));
    const internals = b.live as unknown as {
      blocks: Map<string, unknown>;
      applySessionViews(views: unknown[]): Promise<void>;
    };

    internals.blocks.set('block:r1', { summary: rexSummary('block:r1') });
    expect(b.unified.getState().blocks).toHaveLength(47);

    await internals.applySessionViews([]);

    const state = b.unified.getState();

    expect(state.blocks).toHaveLength(46);
    expect(state.blocks.every((x) => x.backend === 'herdr')).toBe(true);
    expect(internals.blocks.size).toBe(0);
    expect(Array.from(internals.blocks.keys()).some((id) => id.startsWith('herdr'))).toBe(false);

    const removedEvent = b.events.find((e) => e.t === 'block_removed');

    expect(removedEvent && removedEvent.t === 'block_removed' && removedEvent.counts.all).toBe(46);
  });

  test('both backends share one monotonic RevisionClock', async () => {
    const b = await build([rawTerminal('t1')]);
    const internals = b.live as unknown as { blocks: Map<string, unknown> };

    internals.blocks.set('block:r1', { summary: rexSummary('block:r1') });
    b.herdr.setClientCount(1);

    await b.unified.patchBlockMeta('block:r1', { pinned: true });
    b.herdr.applyEvent('status', 't1', { status: { state: 'working', app: 'claude-code' } });
    await b.unified.patchBlockMeta('herdr:t1', { muted: true });
    b.herdr.applyEvent('turn', 't1', { turn: 9 });

    const revisions = b.events
      .map((e) => ('revision' in e ? e.revision : null))
      .filter((r): r is number => r !== null);

    expect(revisions.length).toBeGreaterThanOrEqual(6);

    for (let i = 1; i < revisions.length; i += 1) {
      expect(revisions[i]!).toBeGreaterThan(revisions[i - 1]!);
    }

    expect(b.unified.getState().revision).toBe(b.clock.current());
    expect(b.unified.getState().revision).toBe(revisions.at(-1)!);
  });

  test('every block and pane stays inside the frozen closed enums', async () => {
    const b = await build(
      [
        rawTerminal('t1', { status: { state: 'needs_approval', kind: 'weird', app: 'aider' } }),
        rawTerminal('t2', {
          status: { state: 'compiling', app: 'opencode' },
          foreground: null,
          argv: [],
        }),
        rawTerminal('t3', { state: 'finished', exit_code: 137, status: null }),
        rawTerminal('m9/t4', { status: { state: 'done', app: 'antigravity' } }),
      ],
      { shown: ['t3'] }
    );
    const types = readFileSync(join(import.meta.dir, '../src/types.ts'), 'utf8');
    const frozen: Array<[string, string]> = [
      ['AgentKind', "'claude' | 'codex' | 'agy' | 'shell'"],
      ['BlockState', "'blocked' | 'error' | 'working' | 'done' | 'idle'"],
      ['PromptKind', "'permission' | 'question' | 'auth'"],
      ['VoiceMode', "'operator' | 'session'"],
      ['VoicePlace', "'room' | 'starting' | 'mac' | 'phone' | 'other' | 'off'"],
    ];

    for (const [name, union] of frozen) {
      expect(types).toContain(`export type ${name} = ${union};`);
    }

    expect(types).toContain("style: 'primary' | 'default' | 'warning' | 'danger';");
    expect(types).toContain("layer: 'tiled' | 'floating';");
    expect(types).toContain("call: 'live' | 'asleep' | 'closing' | 'closed';");
    expect(types).toContain("audio: 'mac' | 'phone' | 'none';");
    expect(types).toContain("source: 'claude' | 'codex' | 'agy' | 'demo' | 'none';");
    expect(types).toContain("status: 'running' | 'ok' | 'error' | 'blocked';");
    expect(types.match(/export type NamedKey =([\s\S]*?);/)![1]!.match(/\| '/g)).toHaveLength(25);
    expect(types.match(/export type ErrorCode =([\s\S]*?);/)![1]!.match(/\| '/g)).toHaveLength(22);
    expect(
      types.match(/export type BosunAttachStatus =([\s\S]*?);/)![1]!.match(/\| '/g)
    ).toHaveLength(8);

    const agents = new Set(['claude', 'codex', 'agy', 'shell']);
    const states = new Set(['blocked', 'error', 'working', 'done', 'idle']);
    const state = b.unified.getState();

    for (const block of state.blocks) {
      expect(agents.has(block.agent)).toBe(true);
      expect(states.has(block.state)).toBe(true);
      expect([null, 'permission', 'question', 'auth']).toContain(block.blockedKind);
      expect(block.flavor).toBe('terminal');
      expect(block.blockId.includes('/')).toBe(false);
    }

    for (const session of state.sessions) {
      for (const win of session.windows) {
        for (const pane of win.panes) {
          expect(pane.layer).toBe('tiled');
        }
      }
    }

    const finished = state.blocks.find((x) => x.blockId === 'herdr:t3')!;

    expect(finished.state).toBe('idle');
    expect(finished.lastExit).toBe(137);
    expect(finished.supportsGuestTyping).toBe(false);
    expect(finished.supportsResize).toBe(false);
    expect(state.blocks.find((x) => x.blockId === 'herdr:t2')!.agentApp).toBe('opencode');
  });
});

describe('UnifiedEngine transcript watch', () => {
  test('watches the working line while a client follows the transcript, refcounted', async () => {
    const b = await build([rawTerminal('t1')]);
    const sessionFile = join(b.dir, 'watch.jsonl');
    const watchCalls: string[] = [];
    const setWatch = b.herdr.setActivityWatch.bind(b.herdr);

    writeFileSync(sessionFile, '');

    // Stands in for a transcript the provider resolved during enrichment.
    (b.herdr as unknown as { transcripts: Map<string, unknown> }).transcripts.set('herdr:t1', {
      source: 'claude',
      profilePath: '~/.claude',
      sessionFile,
      displayFile: '~/.claude/projects/watch.jsonl',
      sessionId: 'watch',
    });

    b.herdr.setActivityWatch = (blockId, on) => {
      watchCalls.push(`${blockId}:${on}`);
      setWatch(blockId, on);
    };

    const first = b.unified.subscribeTranscript('herdr:t1');
    const second = b.unified.subscribeTranscript('herdr:t1');

    expect(watchCalls).toEqual(['herdr:t1:true']);

    first();
    expect(watchCalls).toEqual(['herdr:t1:true']);

    second();
    expect(watchCalls).toEqual(['herdr:t1:true', 'herdr:t1:false']);
  });
});

describe('UnifiedEngine over HTTP + WS', () => {
  async function serve(b: Built): Promise<RunningBridgeServer> {
    const config = parseConfig([
      '--port',
      '0',
      '--state-dir',
      b.dir,
      '--bosun-url',
      'http://127.0.0.1:1',
      '--rex-unix',
      join(b.dir, 'no-rex.sock'),
    ]);
    const srv = await startBridgeServer(config, { engine: b.unified });

    cleanups.push(() => srv.stop());

    return srv;
  }

  const json = (body: unknown) => ({
    method: 'POST',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify(body),
  });

  test('routes herdr:m2~t7 literally and percent-encoded; unsupported verbs are verb_not_allowed', async () => {
    const b = await build([
      rawTerminal('t1'),
      rawTerminal('m2/t7', { status: { state: 'working' } }),
    ]);
    const srv = await serve(b);
    const literal = (await (await fetch(`${srv.url}/api/blocks/herdr:m2~t7`)).json()) as any;
    const encoded = (await (
      await fetch(`${srv.url}/api/blocks/${encodeURIComponent('herdr:m2~t7')}`)
    ).json()) as any;

    expect(literal.block.blockId).toBe('herdr:m2~t7');
    expect(literal.block.remoteHost).toBe('m2');
    expect(encoded.block.blockId).toBe('herdr:m2~t7');

    const screen = (await (
      await fetch(`${srv.url}/api/blocks/herdr:m2~t7/screen?format=text`)
    ).json()) as any;

    expect(screen.ok).toBe(true);
    expect(b.core.callsTo('terminal.read').at(-1)!.params).toEqual({ terminal: 'm2/t7', lines: 0 });

    const split = await fetch(
      `${srv.url}/api/blocks/herdr:m2~t7/split`,
      json({ direction: 'right' })
    );

    expect(split.status).toBe(403);
    expect(((await split.json()) as any).error.code).toBe('verb_not_allowed');

    const rename = await fetch(
      `${srv.url}/api/sessions/herdr-space:~fleet~m2/rename`,
      json({ label: 'x' })
    );

    expect(rename.status).toBe(403);

    const diff = (await (await fetch(`${srv.url}/api/blocks/herdr:m2~t7/diff`)).json()) as any;

    expect(diff.git).toBeNull();

    const health = (await (await fetch(`${srv.url}/api/health`)).json()) as any;

    expect(health.herdrConnected).toBe(true);
    expect(health.rexConnected).toBe(false);
    expect(health.capabilities).toEqual(
      expect.arrayContaining(['herdr-backend', 'follow-focus', 'history-tiers'])
    );

    const debug = (await (await fetch(`${srv.url}/api/debug/herdr`)).json()) as any;

    expect(debug.herdr.totalBlocks).toBe(2);
    expect(debug.herdr.connectionState).toBe('Live');

    const newWin = await fetch(
      `${srv.url}/api/sessions/herdr-space:~fleet~m2/windows`,
      json({ preset: 'shell' })
    );

    expect(newWin.status).toBe(200);
    expect(b.core.callsTo('terminal.run').at(-1)!.params).toMatchObject({ on: 'm2' });
  });

  test('POST /api/sessions with backend herdr goes through routes-lifecycle (local and remote)', async () => {
    const b = await build([]);
    const srv = await serve(b);

    // The unified engine is a lifecycle engine, so routes-lifecycle owns the POST.
    expect(typeof b.unified.renameSession).toBe('function');
    expect(typeof b.unified.undoClose).toBe('function');

    b.core.handlers.set('terminal.run', (params, c) => {
      const full = params.on ? `${params.on}/t5` : 't99';

      queueMicrotask(() => c.sendEvent('created', full, rawTerminal(full, { created_ms: 5 })));

      return { address: params.on ? 't5' : 't99' };
    });

    // Local creates go through `herdr-app do tab.new` with focus false, never terminal.run.
    const local = (await (
      await fetch(
        `${srv.url}/api/sessions`,
        json({ backend: 'herdr', preset: 'claude', cwd: b.dir })
      )
    ).json()) as any;

    expect(local.blockId).toBe('herdr:t77');

    const tabNew = b.appSpawns.find((a) => a[2] === 'tab.new')!;

    expect(JSON.parse(tabNew[3]!)).toEqual({ folder: b.dir, argv: ['claude'], focus: false });
    expect(b.core.callsTo('terminal.run')).toHaveLength(0);

    const remote = (await (
      await fetch(
        `${srv.url}/api/sessions`,
        json({ backend: 'herdr', machine: 'm2', cwd: '/only/on/the/remote', preset: 'shell' })
      )
    ).json()) as any;

    expect(remote.blockId).toBe('herdr:m2~t5');
    expect(remote.sessionId).toBe('herdr-space:~fleet~m2');

    const runs = b.core.callsTo('terminal.run');

    expect(runs).toHaveLength(1);
    expect(runs[0]!.params).toEqual({ cwd: '/only/on/the/remote', on: 'm2' });

    const bad = await fetch(`${srv.url}/api/sessions`, json({ machine: 'm2' }));

    expect(bad.status).toBe(400);

    const raw = await fetch(`${srv.url}/api/sessions`, json({ backend: 'herdr', argv: ['rm'] }));

    expect(raw.status).toBe(400);
  });

  test('WS subscribe_terminal on a Herdr pane: terminal_ready first, then [0x01][streamId] bytes, credit returned', async () => {
    const b = await build([rawTerminal('t1')]);
    const srv = await serve(b);
    const ws = new WebSocket(srv.wsUrl);
    const texts: any[] = [];
    const binaries: Uint8Array[] = [];

    ws.binaryType = 'arraybuffer';

    ws.onmessage = (ev) => {
      if (typeof ev.data === 'string') {
        texts.push(JSON.parse(ev.data));
      } else {
        binaries.push(new Uint8Array(ev.data as ArrayBuffer));
      }
    };

    await new Promise((resolve) => (ws.onopen = resolve));
    ws.send(
      JSON.stringify({ t: 'subscribe_terminal', blockId: 'herdr:t1', streamId: 7, history: 800 })
    );
    await waitFor(() => texts.some((t) => t.t === 'terminal_ready'), 2_000, 'ready');

    const ready = texts.find((t) => t.t === 'terminal_ready');

    expect(ready).toMatchObject({
      streamId: 7,
      reset: true,
      historyLines: 800,
      hasMoreHistory: true,
    });

    // FakeHcCore allocates attach channels from 10; this is the first attach.
    const ch = b.core.callsTo('terminal.attach').length === 1 ? 10 : -1;

    b.core.sendData(ch, 'hello herdr');
    await waitFor(() => binaries.length > 0, 2_000, 'binary');
    expect(binaries[0]![0]).toBe(0x01);
    expect(binaries[0]![1]).toBe(7);
    expect(new TextDecoder().decode(binaries[0]!.subarray(2))).toBe('hello herdr');
    await waitFor(() => b.core.creditFor(ch) === 11, 2_000, 'credit');
    expect(b.herdr.stats().clientCount).toBe(1);

    ws.close();
    await waitFor(() => b.core.closes.includes(ch), 2_000, 'close on ws close');
    await waitFor(() => b.herdr.stats().clientCount === 0);
  });

  test('follow-focus: no Herdr spawns unless a subscriber asks for herdr; changes are deduped', async () => {
    const b = await build([rawTerminal('t1'), rawTerminal('t2')]);
    const srv = await serve(b);

    b.setFocusAddr('t1');
    await Bun.sleep(80);
    expect(b.appSpawns.filter((a) => a[1] === 'status')).toHaveLength(0);

    b.unified.setFocusSubscription('rex-only', ['rex']);
    await Bun.sleep(60);
    expect(b.appSpawns.filter((a) => a[1] === 'status')).toHaveLength(0);

    const ws = new WebSocket(srv.wsUrl);
    const focusMsgs: any[] = [];

    ws.onmessage = (ev) => {
      const msg = JSON.parse(String(ev.data));

      if (msg.t === 'focus_changed') {
        focusMsgs.push(msg.activeFocus);
      }
    };

    await new Promise((resolve) => (ws.onopen = resolve));
    ws.send(JSON.stringify({ t: 'subscribe_focus', backends: ['herdr'] }));

    await waitFor(
      () => focusMsgs.some((f) => f.byBackend.herdr === 'herdr:t1'),
      2_000,
      'herdr focus'
    );
    await Bun.sleep(100);

    // Polling continues at 1 Hz-equivalent, but an unchanged focus emits nothing new.
    const herdrMsgs = focusMsgs.filter((f) => f.byBackend.herdr === 'herdr:t1');

    expect(herdrMsgs).toHaveLength(1);
    expect(b.appSpawns.filter((a) => a[1] === 'status').length).toBeGreaterThan(1);

    b.setFocusAddr('t2');
    await waitFor(
      () => focusMsgs.some((f) => f.byBackend.herdr === 'herdr:t2'),
      2_000,
      'focus move'
    );

    const seqs = focusMsgs.map((f) => f.seq);

    expect([...seqs].sort((x, y) => x - y)).toEqual(seqs);
    expect(new Set(seqs).size).toBe(seqs.length);

    // Loopback POST /api/focus is deduped too.
    const post = (blockId: string) =>
      fetch(`${srv.url}/api/focus`, json({ backend: 'rex', blockId }));

    await post('block:r9');
    await post('block:r9');

    const focus = (await (await fetch(`${srv.url}/api/focus`)).json()) as any;

    expect(focus.activeFocus.byBackend).toEqual({ rex: 'block:r9', herdr: 'herdr:t2' });

    await waitFor(() => focusMsgs.some((f) => f.byBackend.rex === 'block:r9'));
    expect(
      focusMsgs.filter((f) => f.byBackend.rex === 'block:r9' && f.backend === 'rex')
    ).toHaveLength(1);

    const mismatched = await fetch(
      `${srv.url}/api/focus`,
      json({ backend: 'rex', blockId: 'herdr:t1' })
    );

    expect(mismatched.status).toBe(400);

    ws.send(JSON.stringify({ t: 'unsubscribe_focus' }));
    await Bun.sleep(40);
    b.unified.setFocusSubscription('rex-only', null);

    const settled = b.appSpawns.length;

    await Bun.sleep(100);
    expect(b.appSpawns.length).toBe(settled);
    ws.close();
  });

  test('shared/fixtures/herdr-state.json matches unified wire contract', () => {
    const raw = readFileSync(
      join(import.meta.dir, '../../shared/fixtures/herdr-state.json'),
      'utf8'
    );
    const snap = JSON.parse(raw) as StateSnapshot;
    const allowedAgents = new Set(['claude', 'codex', 'agy', 'shell']);
    const allowedStates = new Set(['blocked', 'error', 'working', 'done', 'idle']);

    expect(snap.protocolVersion).toBe('rex-bridge.v1');
    expect(snap.host.herdrConnected).toBe(true);
    expect(snap.activeFocus?.blockId).toBe('herdr:t7');
    expect(snap.blocks).toHaveLength(3);

    for (const block of snap.blocks) {
      expect(allowedAgents.has(block.agent)).toBe(true);
      expect(allowedStates.has(block.state)).toBe(true);
      expect(block.blockId.includes('/')).toBe(false);
    }
  });

  test('Herdr attachVoice fails closed on unknown/mixed IDs and stopVoiceAgent guards non-working panes', async () => {
    const b = await build(
      [
        rawTerminal('t1', { status: { state: 'idle', app: 'claude-code' } }),
        rawTerminal('t2', { state: 'finished', exit_code: 1, status: null }),
      ],
      { shown: ['t2'] }
    );

    await expect(
      b.unified.attachVoice({ mode: 'session', blockId: 'block:r1', sessionId: 'herdr-space:sp1' })
    ).rejects.toThrow(/mix Rex blockId/);
    await expect(
      b.unified.attachVoice({ mode: 'session', blockId: 'herdr:missing' })
    ).rejects.toThrow(/not found/);

    const guarded = await b.unified.stopVoiceAgent({ blockId: 'herdr:t1' });

    expect(guarded.ok).toBe(false);

    const confirmed = await b.unified.stopVoiceAgent({ blockId: 'herdr:t1', confirmed: true });

    expect(confirmed.ok).toBe(true);

    let readyPayload: Uint8Array | null = null;
    let exitedCode: number | null = null;
    const unsub = await b.unified.subscribeTerminal(
      'herdr:t2',
      { mode: 'watch', history: 200 },
      {
        onReady: (_info, initial) => {
          readyPayload = initial;
        },
        onData: () => {},
        onMeta: (meta) => {
          if (meta.exited) {
            exitedCode = meta.exited.code;
          }
        },
        onError: () => {
          throw new Error('finished pane should emit snapshot, not error');
        },
      }
    );

    expect(exitedCode).toBe(1);
    expect(new TextDecoder().decode(readyPayload ?? new Uint8Array())).toContain('exited (code 1)');
    unsub();
  });
});
