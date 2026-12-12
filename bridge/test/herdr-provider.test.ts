import { afterEach, describe, expect, test } from 'bun:test';
import { chmodSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import {
  RevisionClock,
  backendOf,
  encodeHerdrBlockId,
  encodeHerdrSessionId,
  encodeHerdrWindowId,
  type SinkWriteResult,
  type TerminalSink,
} from '../src/backend.ts';
import { GitCache } from '../src/git.ts';
import { FrameKind } from '../src/herdr/hc-frames.ts';
import { HerdrAppClient } from '../src/herdr/layout.ts';
import {
  HERDR_DESKTOP_OWNER,
  HERDR_SELF_OWNER,
  HerdrProvider,
  stripObserveNoise,
  textToSafeHcKeys,
} from '../src/herdr/provider.ts';
import {
  classifyAgentKind,
  mapHerdrState,
  normalizeHerdrTitle,
  normalizeRawTerminal,
} from '../src/herdr/map.ts';
import { ProcPool } from '../src/proc.ts';
import { BridgeStore } from '../src/store.ts';
import type { ResolvedTranscript } from '../src/transcripts.ts';
import type {
  BlockSummary,
  TerminalReadyInfo,
  TerminalSubscriptionCallbacks,
} from '../src/types.ts';
import { BosunVoiceProxy, buildBosunAttachEnv } from '../src/voice.ts';
import { FakeHcCore, rawTerminal, waitFor } from './helpers/fake-hc.ts';
import { PICKER_STEP_ONE, PICKER_STEP_TWO } from './helpers/picker-screens.ts';

const tempDirs: string[] = [];
const providers: HerdrProvider[] = [];

afterEach(async () => {
  for (const p of providers.splice(0)) {
    await p.stop();
  }

  for (const dir of tempDirs.splice(0)) {
    rmSync(dir, { recursive: true, force: true });
  }
});

function tempDir(prefix: string): string {
  const dir = mkdtempSync(join(tmpdir(), prefix));

  tempDirs.push(dir);

  return dir;
}

interface Harness {
  core: FakeHcCore;
  provider: HerdrProvider;
  store: BridgeStore;
  clock: RevisionClock;
  pool: ProcPool;
  spawned: string[][];
  upserts: BlockSummary[];
  removed: string[];
  resolverCalls: string[];
  attachChannels: Array<{ channel: number; params: Record<string, unknown> }>;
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

/** `ls` stands in for the Herdr window: it returns what `herdr-app ls` prints right now. */
async function makeHarness(
  terminals: Array<Record<string, unknown>>,
  opts: {
    clients?: number;
    fastReconnect?: boolean;
    ls?: () => string;
    /** Stands in for a one-shot `hc` command: its stdout and exit code. */
    hcCli?: (argv: string[]) => { stdout: string; code: number };
    /** Blocked-pane prompt re-read interval; off unless a test asks, so read counts stay exact. */
    promptPollMs?: number;
    /** Working-line re-read interval for watched blocks; off unless a test asks. */
    activityPollMs?: number;
    /** The second look for a transcript not yet found; long unless a test asks. */
    transcriptRetryMs?: number;
    /** What a transcript lookup finds right now; nothing unless a test says. */
    transcript?: () => ResolvedTranscript | null;
  } = {}
): Promise<Harness> {
  const core = new FakeHcCore();
  const dir = tempDir('rex-herdr-');
  const store = new BridgeStore(dir);
  const clock = new RevisionClock();
  const spawned: string[][] = [];
  const pool = new ProcPool({
    spawner: (argv) => {
      spawned.push(argv);

      if (!opts.hcCli) {
        throw Object.assign(new Error('no spawns in tests'), { code: 'ENOENT' });
      }

      const result = opts.hcCli(argv);

      return {
        stdout: new Response(result.stdout).body!,
        exited: Promise.resolve(result.code),
        kill() {},
      };
    },
  });
  const upserts: BlockSummary[] = [];
  const removed: string[] = [];
  const resolverCalls: string[] = [];
  const attachChannels: Harness['attachChannels'] = [];

  core.terminals = terminals;

  const defaultAttach = core.handlers.get('terminal.attach')!;

  core.handlers.set('terminal.attach', (params, c) => {
    const res = defaultAttach(params, c) as { channel: number };

    attachChannels.push({ channel: res.channel, params });

    return res;
  });

  const provider = new HerdrProvider({
    clock,
    store,
    git: new GitCache(),
    pool,
    homeDir: dir,
    hcBin: '/fake/hc',
    hcSpawner: core.spawner,
    connOptions: opts.fastReconnect ? { backoff: { baseMs: 5, capMs: 20 } } : undefined,
    herdrApp: opts.ls ? fakeHerdrApp(opts.ls) : null,
    layoutDebounceMs: 5,
    promptPollMs: opts.promptPollMs ?? 0,
    activityPollMs: opts.activityPollMs ?? 0,
    transcriptRetryMs: opts.transcriptRetryMs ?? 60_000,
    transcriptResolver: async (rec) => {
      resolverCalls.push(rec.blockId);

      return opts.transcript?.() ?? null;
    },
    log: () => {},
  });

  provider.setEvents({
    blockUpsert: (block) => upserts.push(block),
    blockRemoved: (info) => removed.push(info.blockId),
    metaUpdated: () => {},
    sessionsChanged: () => {},
    snapshotNeeded: () => {},
    connectionChanged: () => {},
    focusChanged: () => {},
  });
  providers.push(provider);
  await provider.start();
  await waitFor(() => provider.connected, 2_000, 'herdr live');

  if (opts.clients) {
    provider.setClientCount(opts.clients);
  }

  return {
    core,
    provider,
    store,
    clock,
    pool,
    spawned,
    upserts,
    removed,
    resolverCalls,
    attachChannels,
  };
}

function fakeHerdrApp(ls: () => string): HerdrAppClient {
  const pool = new ProcPool({
    spawner: (argv) => {
      const body = argv[1] === 'ls' ? ls() : '{}';

      return { stdout: new Response(body).body!, exited: Promise.resolve(0), kill() {} };
    },
  });

  return new HerdrAppClient('/fake/herdr-app', pool);
}

class FakeSink implements TerminalSink {
  writes: Uint8Array[] = [];
  result: SinkWriteResult = 'ok';
  buffered = 0;
  private listeners = new Set<() => void>();

  write(chunk: Uint8Array): SinkWriteResult {
    this.writes.push(chunk.slice());

    return this.result;
  }

  bufferedAmount(): number {
    return this.buffered;
  }

  onDrain(listener: () => void): () => void {
    this.listeners.add(listener);

    return () => this.listeners.delete(listener);
  }

  drain(): void {
    for (const l of this.listeners) {
      l();
    }
  }

  get totalBytes(): number {
    return this.writes.reduce((n, w) => n + w.byteLength, 0);
  }
}

function recorder(sink?: TerminalSink) {
  const ready: TerminalReadyInfo[] = [];
  const meta: Array<Record<string, unknown>> = [];
  const callbacks: TerminalSubscriptionCallbacks = {
    onReady: (info) => ready.push(info),
    onData: () => {},
    onMeta: (m) => meta.push(m as Record<string, unknown>),
    onError: () => {},
    sink,
  };

  return { ready, meta, callbacks };
}

describe('Herdr handle codec', () => {
  test('encodes t7 and m2/t7 slash-free and rejects ., .., ~ and malformed components', () => {
    expect(encodeHerdrBlockId('t7')).toBe('herdr:t7');
    expect(encodeHerdrBlockId('m2/t7')).toBe('herdr:m2~t7');

    for (const bad of ['.', '..', 'a~b', 'm2/..', 'a/b/c', '', 'x'.repeat(65), 't 7', 'm2/']) {
      expect(encodeHerdrBlockId(bad)).toBeNull();
    }

    expect(backendOf('herdr:m2~t7')).toBe('herdr');
    expect(backendOf('herdr-space:~loose')).toBe('herdr');
    expect(backendOf('herdr-win:tb1')).toBe('herdr');
    expect(backendOf('block:019a')).toBe('rex');
  });

  test('synthetic ~loose / ~fleet~ / ~tid ids can never collide with real space or tab ids', () => {
    expect(encodeHerdrSessionId('default', null)).toBe('herdr-space:default');
    expect(encodeHerdrSessionId(null, null)).toBe('herdr-space:~loose');
    expect(encodeHerdrSessionId(null, 'm2')).toBe('herdr-space:~fleet~m2');
    // A real space literally named like a synthetic id is rejected, not aliased.
    expect(encodeHerdrSessionId('~loose', null)).toBeNull();
    expect(encodeHerdrWindowId('t3', 't3')).toBe('herdr-win:t3');
    expect(encodeHerdrWindowId(null, 't3')).toBe('herdr-win:~t3');
    expect(encodeHerdrWindowId(null, 'm2/t3')).toBe('herdr-win:~m2~t3');
    expect(encodeHerdrWindowId('~t3', 't3')).toBeNull();
  });

  test('ingest maps m2/t7 to herdr:m2~t7 and counts rejected addresses', async () => {
    const h = await makeHarness([rawTerminal('t1'), rawTerminal('m2/t7'), rawTerminal('bad/../x')]);
    const ids = h.provider
      .getBlocks()
      .map((b) => b.blockId)
      .sort();

    expect(ids).toEqual(['herdr:m2~t7', 'herdr:t1']);
    expect(h.provider.stats().rejectedIds).toBe(1);

    const remote = h.provider.getBlocks().find((b) => b.blockId === 'herdr:m2~t7')!;

    expect(remote.remoteHost).toBe('m2');
    expect(remote.herdrTerminalId).toBe('m2/t7');
    expect(remote.sessionId).toBe('herdr-space:~fleet~m2');
    expect(remote.flavor).toBe('terminal');
  });
});

describe('pure mapping', () => {
  test('agent and state map onto frozen enums only', () => {
    const raw = (over: Record<string, unknown>) => normalizeRawTerminal(rawTerminal('t1', over))!;

    expect(classifyAgentKind(raw({ status: { state: 'idle', app: 'claude-code' } })).agent).toBe(
      'claude'
    );
    expect(classifyAgentKind(raw({ status: { state: 'idle', app: 'codex' } })).agent).toBe('codex');
    expect(classifyAgentKind(raw({ status: { state: 'idle', app: 'antigravity' } })).agent).toBe(
      'agy'
    );

    const other = classifyAgentKind(
      raw({ status: { state: 'idle', app: 'opencode' }, foreground: null, argv: [] })
    );

    expect(other).toEqual({ agent: 'shell', agentApp: 'opencode' });
    expect(mapHerdrState(raw({ status: { state: 'working' } }))).toBe('working');
    expect(mapHerdrState(raw({ status: { state: 'done' } }))).toBe('done');
    expect(mapHerdrState(raw({ status: { state: 'waiting' } }))).toBe('blocked');
    expect(mapHerdrState(raw({ status: null }))).toBe('idle');
    expect(mapHerdrState(raw({ state: 'finished', exit_code: 2 }))).toBe('idle');
    expect(mapHerdrState(raw({ state: 'finished', exit_code: 0 }))).toBe('idle');
    expect(mapHerdrState(raw({ status: { state: 'mystery' } }))).toBe('idle');
    expect(normalizeHerdrTitle('⠋  Working \u2819 hard ')).toBe('Working hard');
  });
});

describe('H7 title coalescer', () => {
  test('250 braille spinner title ticks cause 0 emits and leave updatedAt untouched', async () => {
    const h = await makeHarness([rawTerminal('t1', { title: '⠋ Working' })], { clients: 1 });
    const before = h.provider.getBlocks()[0]!;
    const emitsBefore = h.upserts.length;
    const revBefore = h.clock.current();
    const spinner = '⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏';

    for (let i = 0; i < 250; i += 1) {
      h.core.sendEvent('title', 't1', { title: `${spinner[i % spinner.length]} Working` });
    }

    await waitFor(() => h.provider.stats().spinnerTicksDropped === 250, 2_000, 'ticks');
    await Bun.sleep(300);

    expect(h.upserts.length).toBe(emitsBefore);
    expect(h.clock.current()).toBe(revBefore);
    expect(h.provider.getBlocks()[0]!.updatedAt).toBe(before.updatedAt);
    expect(h.provider.stats().titleEmits).toBe(0);
  });

  test('leading/trailing 250 ms coalescing; status flushes at once carrying the pending title', async () => {
    const h = await makeHarness([rawTerminal('t1', { title: 'Start' })], { clients: 1 });
    const updatedAt = h.provider.getBlocks()[0]!.updatedAt;

    await Bun.sleep(300);
    h.upserts.length = 0;

    h.provider.applyEvent('title', 't1', { title: 'A' });
    expect(h.upserts.map((b) => b.title)).toEqual(['A']);

    h.provider.applyEvent('title', 't1', { title: 'B' });
    h.provider.applyEvent('title', 't1', { title: 'C' });
    expect(h.upserts).toHaveLength(1);

    await waitFor(() => h.upserts.length === 2, 1_000, 'trailing flush');
    expect(h.upserts[1]!.title).toBe('C');
    expect(h.upserts.every((b) => b.updatedAt === updatedAt)).toBe(true);

    h.provider.applyEvent('title', 't1', { title: 'D' });
    h.provider.applyEvent('status', 't1', { status: { state: 'working', app: 'claude-code' } });

    const last = h.upserts[h.upserts.length - 1]!;

    expect(last.title).toBe('D');
    expect(last.state).toBe('working');
    expect(last.updatedAt).not.toBe(updatedAt);
  });
});

describe('identity', () => {
  test('a reused address with a new created_ms is remove + create and drops its meta entry', async () => {
    const h = await makeHarness([rawTerminal('t1', { created_ms: 1 })], { clients: 1 });

    await h.provider.patchBlockMeta('herdr:t1', { pinned: true });
    expect(h.store.hasMeta('herdr:t1')).toBe(true);

    h.provider.applyEvent('created', 't1', rawTerminal('t1', { created_ms: 2 }));

    expect(h.removed).toEqual(['herdr:t1']);
    expect(h.store.hasMeta('herdr:t1')).toBe(false);
    expect(h.provider.getBlocks()[0]!.pinned).toBe(false);
  });
});

describe('closed tabs', () => {
  const killed = (addr: string) =>
    rawTerminal(addr, { state: 'finished', exit_code: 1, status: null, foreground: null });
  const ids = (h: Harness) =>
    h.provider
      .getBlocks()
      .map((b) => b.blockId)
      .sort();

  // 2026-12-10, Nathan: "a whole bunch of sessions were close this morning ... they seemed to
  // still show up as empty terminals from the app even though i close them". Core kept 66
  // killed terminals as `finished`; the window showed none of them, the roster listed them all.
  test('finished terminals the Herdr window no longer shows stay out of the roster', async () => {
    const h = await makeHarness(
      [rawTerminal('t1'), killed('t2'), killed('t3'), rawTerminal('t4'), killed('t5')],
      { clients: 1, ls: () => lsShowing(['t1']) }
    );

    await waitFor(() => h.provider.getBlocks()[0]?.herdrTabId === 'tb1', 2_000, 'layout');

    // t4 is live with no tab (an `hc run` background terminal): still listed.
    expect(ids(h)).toEqual(['herdr:t1', 'herdr:t4']);
    expect(h.provider.getSessionGroups().flatMap((s) => s.windows)).toHaveLength(2);
  });

  test('with no window to ask, finished terminals are hidden like `hc ls` hides them', async () => {
    const h = await makeHarness([rawTerminal('t1'), killed('t2')], { clients: 1 });

    expect(ids(h)).toEqual(['herdr:t1']);
  });

  test('an exited pane stays while its tab is open and leaves when the tab closes', async () => {
    let shown = ['t1', 't2'];
    const h = await makeHarness([rawTerminal('t1'), killed('t2')], {
      clients: 1,
      ls: () => lsShowing(shown),
    });

    // Cold start parks t2 before the layout is known; the first layout brings it back.
    await waitFor(() => h.provider.has('herdr:t2'), 2_000, 'restore');

    const exited = h.provider.getBlocks().find((b) => b.blockId === 'herdr:t2')!;

    expect(exited.state).toBe('idle');
    expect(exited.lastExit).toBe(1);

    h.provider.applyEvent('finished', 't1', { exit_code: 0 });
    expect(h.provider.has('herdr:t1')).toBe(true);

    shown = [];
    await h.provider.refreshLayout();

    expect(ids(h)).toEqual([]);
    expect(h.removed.sort()).toEqual(['herdr:t1', 'herdr:t2']);
  });

  test('a finished event re-reads the layout so a closed tab leaves without the 30 s poll', async () => {
    let shown = ['t1'];
    const h = await makeHarness([rawTerminal('t1')], { clients: 1, ls: () => lsShowing(shown) });

    await waitFor(() => h.provider.getBlocks()[0]?.herdrTabId === 'tb1', 2_000, 'layout');

    shown = [];
    h.provider.applyEvent('finished', 't1', { exit_code: 0 });

    await waitFor(() => h.removed.includes('herdr:t1'), 2_000, 'retire');
    expect(h.provider.has('herdr:t1')).toBe(false);
  });

  test('a background terminal that exits leaves at once and ends its viewers', async () => {
    const h = await makeHarness([rawTerminal('t1')], { clients: 1, ls: () => lsShowing([]) });
    const rec = recorder();

    await h.provider.subscribeTerminal('herdr:t1', { mode: 'watch' }, rec.callbacks);
    h.provider.applyEvent('finished', 't1', { exit_code: 3 });

    expect(h.removed).toEqual(['herdr:t1']);
    expect(rec.meta).toContainEqual({ blockId: 'herdr:t1', exited: { code: 3 } });
  });

  test('a parked terminal that restarts in place is listed again', async () => {
    const h = await makeHarness([killed('t1')], { clients: 1, ls: () => lsShowing([]) });

    expect(ids(h)).toEqual([]);

    h.provider.applyEvent('restarted', 't1', rawTerminal('t1'));
    expect(ids(h)).toEqual(['herdr:t1']);

    // And a later layout must not resurrect the stale parked copy over the live one.
    await h.provider.refreshLayout();
    expect(h.provider.getBlocks()[0]!.supportsGuestTyping).toBe(true);
  });
});

describe('titles', () => {
  const untitledClaude = (addr: string) =>
    rawTerminal(addr, {
      title: '',
      status: null,
      foreground: { pid: 9, name: '2.1.341', argv: ['claude'], cwd: '/tmp' },
    });
  const titleOf = (h: Harness, blockId: string) =>
    h.provider.getBlocks().find((b) => b.blockId === blockId)!.title;

  // Seen 2026-12-10: a fresh Claude tab named "career-picker" listed as "2.1.341".
  test('an untitled pane goes by its tab, and an agent binary never becomes the title', async () => {
    const ls = JSON.stringify({
      spaces: [
        {
          id: 'sp1',
          name: 'job-scout',
          tabs: [{ id: 'tb1', name: 'career-picker', terminals: ['t1'] }],
        },
      ],
    });
    const h = await makeHarness([untitledClaude('t1'), untitledClaude('t2')], {
      clients: 1,
      ls: () => ls,
    });

    await waitFor(() => h.provider.getBlocks()[0]?.herdrTabId === 'tb1', 2_000, 'layout');

    expect(titleOf(h, 'herdr:t1')).toBe('career-picker');
    expect(titleOf(h, 'herdr:t2')).toBe('Claude');

    // The program's own title still wins once it sets one.
    h.provider.applyEvent('title', 't1', { title: 'Reviewing offers' });
    await waitFor(() => titleOf(h, 'herdr:t1') === 'Reviewing offers', 2_000, 'title');
  });

  test('a space drawer shell is named for its folder, not its hash', async () => {
    const h = await makeHarness([
      rawTerminal('t1', {
        name: 'drawer-dba920195cfa44c26e270f4f',
        title: '',
        cwd: '/Users/n/Developer/proj/cockpit',
        status: null,
        foreground: { pid: 9, name: 'zsh', argv: ['zsh'], cwd: '/Users/n/Developer/proj/cockpit' },
      }),
      rawTerminal('t2', { name: 'scratch-shell', title: '' }),
    ]);
    const blocks = h.provider.getBlocks();

    expect(blocks.find((b) => b.blockId === 'herdr:t1')).toMatchObject({
      title: 'Drawer · cockpit',
      windowLabel: 'Drawer · cockpit',
    });
    expect(titleOf(h, 'herdr:t2')).toBe('scratch-shell');
  });
});

describe('files', () => {
  const staged = { path: '/staging/put-abc/shot 1.png', name: 'shot 1.png', bytes: 6 };

  test('putFile runs `hc put` on the raw address and reports where core put the file', async () => {
    const landed = '/Users/n/.local/state/herdr-core/default/files/t7/shot_1-2.png';
    const h = await makeHarness([rawTerminal('t7'), rawTerminal('m2/t9')], {
      hcCli: () => ({ stdout: JSON.stringify({ bytes: 6, path: landed }), code: 0 }),
    });

    expect(await h.provider.putFile('herdr:t7', staged)).toEqual({
      ok: true,
      blockId: 'herdr:t7',
      name: 'shot_1-2.png',
      bytes: 6,
      path: landed,
    });
    expect(h.spawned).toEqual([['/fake/hc', 'put', '--json', '--', 't7', staged.path]]);

    // A remote terminal keeps its `machine/tid` address so core sends the file there.
    await h.provider.putFile('herdr:m2~t9', staged);
    expect(h.spawned[1]).toEqual(['/fake/hc', 'put', '--json', '--', 'm2/t9', staged.path]);
  });

  test('a failed or unparseable `hc put` is rex_unavailable, never a made-up path', async () => {
    let reply = { stdout: 'no such terminal', code: 1 };
    const h = await makeHarness([rawTerminal('t7')], { hcCli: () => reply });

    await expect(h.provider.putFile('herdr:t7', staged)).rejects.toMatchObject({
      code: 'rex_unavailable',
      details: { backend: 'herdr', reason: 'failed' },
    });

    reply = { stdout: '{"bytes":6,"path":"relative/path.png"}', code: 0 };
    await expect(h.provider.putFile('herdr:t7', staged)).rejects.toMatchObject({
      code: 'rex_unavailable',
    });
  });

  test('an unknown block is not_found and an exited terminal is a conflict', async () => {
    const h = await makeHarness(
      [
        rawTerminal('t1'),
        rawTerminal('t2', { state: 'finished', exit_code: 0, status: null, foreground: null }),
      ],
      { clients: 1, ls: () => lsShowing(['t1', 't2']), hcCli: () => ({ stdout: '{}', code: 0 }) }
    );

    await waitFor(() => h.provider.has('herdr:t2'), 2_000, 'restore');

    expect(() => h.provider.checkFileTarget('herdr:t1')).not.toThrow();
    expect(() => h.provider.checkFileTarget('herdr:nope')).toThrow(/Unknown blockId/);
    await expect(h.provider.putFile('herdr:t2', staged)).rejects.toMatchObject({
      code: 'conflict',
      details: { reason: 'finished' },
    });
    expect(h.spawned.filter((argv) => argv[1] === 'put')).toEqual([]);
  });
});

describe('H4/H5 streams and credit', () => {
  test('a stalled subscriber withholds its own credit without starving a healthy one', async () => {
    const h = await makeHarness([rawTerminal('t1')], { clients: 1 });
    const healthy = new FakeSink();
    const stalled = new FakeSink();

    stalled.result = 'backpressure';
    stalled.buffered = 1024 * 1024;

    await h.provider.subscribeTerminal('herdr:t1', { mode: 'watch' }, recorder(healthy).callbacks);
    await h.provider.subscribeTerminal('herdr:t1', { mode: 'watch' }, recorder(stalled).callbacks);

    const [chA, chB] = h.attachChannels.map((a) => a.channel);
    const chunk = new Uint8Array(4096).fill(0x41);

    for (let i = 0; i < 50; i += 1) {
      h.core.sendData(chA!, chunk);
      h.core.sendData(chB!, chunk);
    }

    await waitFor(() => healthy.totalBytes === 50 * 4096, 2_000, 'healthy bytes');
    await waitFor(() => h.core.creditFor(chA!) === 50 * 4096, 2_000, 'healthy credit');

    expect(h.core.creditFor(chB!)).toBe(0);
    expect(h.provider.stats().creditWithheldBytes).toBeGreaterThan(0);

    stalled.result = 'ok';
    stalled.buffered = 0;
    stalled.drain();
    await waitFor(() => h.core.creditFor(chB!) === stalled.totalBytes, 2_000, 'drain credit');
  });

  test('frames for one channel from one pipe read leave as one sink write', async () => {
    const h = await makeHarness([rawTerminal('t1')], { clients: 1 });
    const sink = new FakeSink();

    await h.provider.subscribeTerminal('herdr:t1', { mode: 'watch' }, recorder(sink).callbacks);

    const ch = h.attachChannels[0]!.channel;
    const enc = new TextEncoder();

    h.core.push(
      new Uint8Array([
        ...h.core.frame(ch, 0, enc.encode('ab')),
        ...h.core.frame(ch, 0, enc.encode('cd')),
      ])
    );
    await waitFor(() => sink.writes.length === 1);
    expect(new TextDecoder().decode(sink.writes[0])).toBe('abcd');
  });

  test('history tiers: default 200, alt-screen and 2000 report hasMoreHistory false', async () => {
    const h = await makeHarness([rawTerminal('t1'), rawTerminal('t2')], { clients: 1 });
    const def = recorder();

    await h.provider.subscribeTerminal('herdr:t1', { mode: 'watch' }, def.callbacks);
    expect(h.attachChannels[0]!.params).toMatchObject({ observe: true, history: 200 });
    expect(def.ready[0]).toMatchObject({ historyLines: 200, hasMoreHistory: true, reset: true });

    const max = recorder();

    await h.provider.subscribeTerminal('herdr:t1', { mode: 'watch', history: 5000 }, max.callbacks);
    expect(max.ready[0]).toMatchObject({ historyLines: 2000, hasMoreHistory: false });

    h.core.handlers.set('terminal.attach', (params, core) => ({
      channel: core.allocChannel(),
      terminal: { address: params.terminal, cols: 80, rows: 24, screen: 'alternate' },
    }));

    const alt = recorder();

    await h.provider.subscribeTerminal('herdr:t2', { mode: 'watch', history: 800 }, alt.callbacks);
    expect(alt.ready[0]).toMatchObject({ altScreen: true, hasMoreHistory: false });
  });
});

describe('H6 take / observe', () => {
  test('take swaps observe for an interactive channel; release does Focus(false), Close, observe', async () => {
    const h = await makeHarness([rawTerminal('t1')], { clients: 1 });
    const rec = recorder();

    await h.provider.subscribeTerminal(
      'herdr:t1',
      { mode: 'fit', cols: 90, rows: 20 },
      rec.callbacks
    );

    const observeCh = h.attachChannels[0]!.channel;

    // `fit` is observe too: no Resize frame.
    expect(h.attachChannels[0]!.params.observe).toBe(true);
    expect(h.core.resizes).toHaveLength(0);

    const res = await h.provider.ownBlock('herdr:t1', 'take', 100, 30);
    const takeCh = h.attachChannels[1]!.channel;

    expect(res).toMatchObject({
      owned: true,
      ownerClientId: HERDR_SELF_OWNER,
      cols: 100,
      rows: 30,
    });
    expect(h.core.closes).toContain(observeCh);
    expect(h.attachChannels[1]!.params).toMatchObject({
      observe: false,
      cols: 100,
      rows: 30,
      history: 0,
    });
    await waitFor(() => h.core.focus.length === 1);
    expect(h.core.focus[0]).toEqual({ channel: takeCh, gained: true });
    // Attach reply already matched 100x30, so no redundant second Resize/SIGWINCH fires.
    expect(h.core.resizes).toEqual([]);
    expect(rec.ready[1]).toMatchObject({
      reset: true,
      cols: 100,
      rows: 30,
      ownerClientId: HERDR_SELF_OWNER,
    });

    await h.provider.ownBlock('herdr:t1', 'release');
    await waitFor(() => h.attachChannels.length === 3);

    // Voluntary release restores the terminal's pre-take desktop dimensions (120x40) first.
    expect(h.core.resizes).toEqual([{ channel: takeCh, cols: 120, rows: 40 }]);
    expect(h.core.focus[1]).toEqual({ channel: takeCh, gained: false });
    expect(h.core.closes).toContain(takeCh);
    expect(h.attachChannels[2]!.params.observe).toBe(true);
    expect(rec.ready[2]).toMatchObject({ reset: true, ownerClientId: HERDR_DESKTOP_OWNER });
    expect(h.provider.stats().resizeFramesSent).toBe(1);
  });

  test('an inbound size matching none of our last 4 releases the take; our own echo does not', async () => {
    const h = await makeHarness([rawTerminal('t1')], { clients: 1 });
    const rec = recorder();

    await h.provider.subscribeTerminal('herdr:t1', { mode: 'watch' }, rec.callbacks);
    await h.provider.ownBlock('herdr:t1', 'take', 100, 30);

    const takeCh = h.attachChannels[1]!.channel;

    h.core.sendResize(takeCh, 100, 30);
    await Bun.sleep(30);
    expect(h.core.closes).not.toContain(takeCh);
    expect(rec.meta.some((m) => m.cols === 100 && m.rows === 30)).toBe(true);

    h.core.sendResize(takeCh, 140, 50);
    await waitFor(() => h.attachChannels.length === 3, 2_000, 'observe re-attach');

    expect(h.core.focus.at(-1)).toEqual({ channel: takeCh, gained: false });
    expect(h.core.closes).toContain(takeCh);
    expect(h.provider.getBlocks()[0]!.ownerClientId).toBe(HERDR_DESKTOP_OWNER);
    // Foreign preemption never re-asserts or overwrites the desktop's new size.
    expect(h.core.resizes).toHaveLength(0);
  });

  test('active take resize emits onMeta before hc Resize and out-of-band size event yields take', async () => {
    const h = await makeHarness([rawTerminal('t1', { cols: 131, rows: 47 })], { clients: 1 });
    const order: string[] = [];
    const rec = recorder();
    const wrapped = {
      ...rec.callbacks,
      onMeta: (m: { cols?: number; rows?: number; blockId: string }) => {
        if (m.cols && m.rows) {
          order.push(`meta:${m.cols}x${m.rows}:hcResizes=${h.core.resizes.length}`);
        }

        rec.callbacks.onMeta(m);
      },
    };

    await h.provider.subscribeTerminal('herdr:t1', { mode: 'watch' }, wrapped);
    await h.provider.ownBlock('herdr:t1', 'take', 124, 64);

    await h.provider.resizeBlock('herdr:t1', 180, 64);
    expect(order).toContain('meta:180x64:hcResizes=0');
    expect(h.core.resizes).toEqual([
      { channel: h.attachChannels[1]!.channel, cols: 180, rows: 64 },
    ]);
    expect(h.provider.getBlocks()[0]).toMatchObject({ cols: 180, rows: 64 });

    // Own echoed out-of-band size event keeps take ownership.
    h.provider.applyEvent('size', 't1', { cols: 180, rows: 64 });
    await Bun.sleep(25);
    expect(h.attachChannels).toHaveLength(2);

    // Foreign out-of-band size event (since hc sets resize_notifications: false on take) releases.
    h.provider.applyEvent('size', 't1', { cols: 131, rows: 47 });
    await waitFor(() => h.attachChannels.length === 3, 2_000, 'observe re-attach on size event');
    expect(h.provider.getBlocks()[0]).toMatchObject({
      cols: 131,
      rows: 47,
      ownerClientId: HERDR_DESKTOP_OWNER,
    });
    // Foreign release must not overwrite Sheprd's size with an extra Resize frame.
    expect(h.core.resizes).toHaveLength(1);
  });

  test('in-band Data before Resize flushes ahead of onMeta in the same frame batch', async () => {
    const h = await makeHarness([rawTerminal('t1', { cols: 131, rows: 47 })], { clients: 1 });
    const trace: string[] = [];

    await h.provider.subscribeTerminal(
      'herdr:t1',
      { mode: 'watch' },
      {
        onReady: () => {},
        onData: (chunk) => trace.push(`data:${new TextDecoder().decode(chunk)}`),
        onMeta: (m) => {
          if (m.cols && m.rows) {
            trace.push(`meta:${m.cols}x${m.rows}`);
          }
        },
        onError: () => {},
      }
    );

    const ch = h.attachChannels[0]!.channel;
    const sizePayload = new Uint8Array(4);
    const view = new DataView(sizePayload.buffer);

    view.setUint16(0, 100, true);
    view.setUint16(2, 40, true);
    h.core.push(
      Buffer.concat([
        h.core.frame(ch, FrameKind.Data, new TextEncoder().encode('before')),
        h.core.frame(ch, FrameKind.Resize, sizePayload),
        h.core.frame(ch, FrameKind.Data, new TextEncoder().encode('after')),
      ])
    );

    await waitFor(() => trace.includes('data:after'));
    expect(trace).toEqual(['data:before', 'meta:100x40', 'data:after']);
  });
});

describe('H11 remote terminals and H12 reads', () => {
  test('a remote pid equal to a live local Claude pid resolves nothing locally and spawns nothing', async () => {
    const h = await makeHarness(
      [
        rawTerminal('m2/t5', {
          pid: process.pid,
          foreground: { pid: process.pid, name: 'claude', argv: ['claude'], cwd: '/tmp' },
        }),
      ],
      { clients: 1 }
    );
    const ctx = await h.provider.getBlockContext('herdr:m2~t5');

    expect(ctx).toMatchObject({ transcript: null, process: null, cwd: '' });
    expect(h.resolverCalls).toEqual([]);
    expect(h.spawned).toEqual([]);
    expect(h.pool.stats().spawned).toBe(0);
    expect(h.provider.getRecord('herdr:m2~t5')!.localIo).toBe(false);

    // The local twin does resolve (once, then cached).
    const local = await makeHarness([rawTerminal('t5')], { clients: 1 });

    await local.provider.getBlockContext('herdr:t5');
    await local.provider.getBlockContext('herdr:t5');
    expect(local.resolverCalls).toEqual(['herdr:t5']);
  });

  test('every terminal.read is lines: 0, including the blocked-edge prompt read and screen reads', async () => {
    const h = await makeHarness([rawTerminal('t1')], { clients: 1 });

    h.core.handlers.set('terminal.read', () => ({
      text: 'Do you want to proceed?\n❯ 1. Yes\n  2. No\n',
      complete: true,
      how: 'screen',
    }));
    h.provider.applyEvent('status', 't1', {
      status: { state: 'blocked', kind: 'permission', app: 'claude-code' },
    });
    await waitFor(() => h.core.callsTo('terminal.read').length === 1);
    await h.provider.getScreen('herdr:t1', { format: 'text', lines: 2000 });

    const reads = h.core.callsTo('terminal.read');

    expect(reads.length).toBe(2);
    expect(reads.every((r) => r.params.lines === 0)).toBe(true);
    expect(h.provider.stats().readCalls).toBe(2);
  });

  test('observe mode drops mouse/terminal reports and types through a same-size raw attach', async () => {
    expect(stripObserveNoise('\x1b[<64;10;20M\x1b[<0;12;4m\x1b[I\x1b[O\x1b[?1;2c')).toBe('');
    expect(stripObserveNoise('\x1b[<64;10;20Mhi\x1b[A')).toBe('hi\x1b[A');
    expect(stripObserveNoise('\x1b')).toBe('\x1b');
    expect(textToSafeHcKeys('ls -la\r')).toEqual(['l', 's', 'space', '-', 'l', 'a', 'enter']);
    expect(textToSafeHcKeys('Hello')).toBeNull();
    expect(textToSafeHcKeys('<')).toBeNull();
    expect(textToSafeHcKeys('✓')).toBeNull();

    const h = await makeHarness([rawTerminal('t1', { cols: 132, rows: 44 })], { clients: 1 });

    // Pure mouse/focus packets arriving as text or raw UTF-8 bytes emit zero hc RPCs.
    await h.provider.sendRawTerminalInput('herdr:t1', '\x1b[<64;10;20M\x1b[I');
    await h.provider.sendRawTerminalInput(
      'herdr:t1',
      '',
      new TextEncoder().encode('\x1b[<0;15;8m\x1b[O')
    );
    expect(h.core.callsTo('terminal.keys')).toHaveLength(0);
    expect(h.core.callsTo('terminal.attach')).toHaveLength(0);

    // 2026-12-11: a person's typing never uses terminal.keys. Core holds terminal.keys back about
    // 3 s after attach data (its wait for "a person's unfinished draft"), so "Hi" showed H at once
    // and i three seconds later, and it spaces its keys 31 ms apart. Lowercase, capitals, UTF-8
    // and an autocorrect rewrite all ride the same-size raw attach, one write each.
    await h.provider.sendRawTerminalInput('herdr:t1', 'ls\r');
    await h.provider.sendRawTerminalInput('herdr:t1', 'Hi <ok>! ✓');
    await h.provider.sendRawTerminalInput('herdr:t1', '\x7f\x7fhe ');

    expect(h.core.callsTo('terminal.keys')).toHaveLength(0);

    const attaches = h.core.callsTo('terminal.attach');

    expect(attaches).toHaveLength(3);
    expect(attaches[0]!.params).toMatchObject({
      terminal: 't1',
      cols: 132,
      rows: 44,
      observe: false,
      resize_notifications: false,
      history: 0,
      resumed: true,
    });

    const typed = h.core.dataIn.map((frame) => new TextDecoder().decode(frame.bytes));

    expect(typed).toEqual(['ls\r', 'Hi <ok>! ✓', '\x7f\x7fhe ']);

    for (const [index, attach] of h.attachChannels.entries()) {
      expect(h.core.dataIn[index]!.channel).toBe(attach.channel);
      expect(h.core.closes).toContain(attach.channel);
    }

    // Once holding Take mode, SGR mouse packets pass straight through unchanged.
    const rec = recorder();
    const sub = await h.provider.subscribeTerminal('herdr:t1', { mode: 'watch' }, rec.callbacks);

    await h.provider.ownBlock('herdr:t1', 'take', 120, 40);
    await h.provider.sendRawTerminalInput('herdr:t1', '\x1b[<64;5;5M');
    expect(new TextDecoder().decode(h.core.dataIn.at(-1)!.bytes)).toBe('\x1b[<64;5;5M');
    sub();
  });

  // 2026-12-11: key bar chords (Ctrl+Up, Alt+b) reach an observed terminal as the bytes the phone
  // sent, on the same path as typed text, so a key pressed right after a typed word never waits
  // behind core's draft hold. Checked live in Claude Code: arrows, Enter and Esc all act.
  test('modified keys from the phone key bar travel as raw bytes while observing', async () => {
    const h = await makeHarness([rawTerminal('t1', { cols: 132, rows: 44 })], { clients: 1 });

    await h.provider.sendRawTerminalInput('herdr:t1', '\x1b[1;5A');
    await h.provider.sendRawTerminalInput('herdr:t1', '\x1bb');

    const typed = h.core.dataIn.map((frame) => new TextDecoder().decode(frame.bytes));

    expect(typed).toEqual(['\x1b[1;5A', '\x1bb']);
    expect(h.core.callsTo('terminal.keys')).toHaveLength(0);
  });

  test('sendToBlock returns integer draftCheckMs for strict Long/Int JSON decoders', async () => {
    const h = await makeHarness([rawTerminal('t1')], { clients: 1 });
    const origNow = performance.now;
    let tick = 100;

    performance.now = () => {
      tick += 17.3;

      return tick;
    };

    try {
      const res = await h.provider.sendToBlock('herdr:t1', {
        text: 'test',
        idempotencyKey: 'int-draft-check-ms',
        submit: true,
      });

      expect(Number.isInteger(res.draftCheckMs)).toBe(true);
      expect(res.draftCheckMs).toBe(17);
    } finally {
      performance.now = origNow;
    }
  });

  test('guest typing while observing lands in the order it was typed', async () => {
    const h = await makeHarness([rawTerminal('t1')], { clients: 1 });

    await Promise.all([
      h.provider.sendRawTerminalInput('herdr:t1', 'ls'),
      h.provider.sendRawTerminalInput('herdr:t1', '\r'),
      h.provider.sendRawTerminalInput('herdr:t1', '\x1b[A'),
    ]);

    const typed = h.core.dataIn.map((frame) => new TextDecoder().decode(frame.bytes));

    expect(typed).toEqual(['ls', '\r', '\x1b[A']);
    expect(h.core.callsTo('terminal.keys')).toHaveLength(0);
  });
});

// Nathan, 2026-12-10: a picker he had already started on the Mac could not be answered from the
// phone. Core reports only the edge into `blocked`, so the card was read once and went stale.
describe('blocked prompt re-reads', () => {
  const QUESTION_STATUS = { status: { state: 'blocked', kind: 'question', app: 'claude-code' } };

  function showScreen(h: Harness, text: string): void {
    h.core.handlers.set('terminal.read', () => ({ text, complete: true, how: 'screen' }));
  }

  function cardOf(h: Harness) {
    return h.provider.getRecord('herdr:t1')!.prompt;
  }

  test('a pane that stays blocked follows the picker to its next step', async () => {
    const h = await makeHarness([rawTerminal('t1')], { clients: 1, promptPollMs: 10 });

    showScreen(h, PICKER_STEP_ONE);
    h.provider.applyEvent('status', 't1', QUESTION_STATUS);
    await waitFor(() => cardOf(h)?.question.startsWith('Which fruit') === true);

    const upsertsAtStepOne = h.upserts.length;

    // Quiet polls of an unchanged menu emit nothing.
    await Bun.sleep(60);
    expect(h.upserts.length).toBe(upsertsAtStepOne);

    // Answered on the Mac: no core event arrives, only the screen changes.
    showScreen(h, PICKER_STEP_TWO);
    await waitFor(() => cardOf(h)?.question === 'Which color?');
    expect(h.upserts.at(-1)!.prompt!.options.map((opt) => opt.label)).toEqual(['Red', 'Green']);
  });

  test('the poll stops with the last client', async () => {
    const h = await makeHarness([rawTerminal('t1')], { clients: 1, promptPollMs: 10 });

    showScreen(h, PICKER_STEP_ONE);
    h.provider.applyEvent('status', 't1', QUESTION_STATUS);
    await waitFor(() => cardOf(h) !== null);
    h.provider.setClientCount(0);
    await Bun.sleep(20);

    const reads = h.core.callsTo('terminal.read').length;

    await Bun.sleep(60);
    expect(h.core.callsTo('terminal.read').length).toBe(reads);
  });

  test('an answer is followed at once by the next step, and a stale tap by the live one', async () => {
    const h = await makeHarness([rawTerminal('t1')], { clients: 1 });

    showScreen(h, PICKER_STEP_ONE);
    h.provider.applyEvent('status', 't1', QUESTION_STATUS);
    await waitFor(() => cardOf(h) !== null);

    const stepOne = cardOf(h)!;

    h.core.handlers.set('terminal.keys', () => {
      showScreen(h, PICKER_STEP_TWO);

      return { turn: 2 };
    });

    const answer = await h.provider.answerPrompt('herdr:t1', {
      promptId: stepOne.promptId,
      optionId: stepOne.options[1]!.optionId,
      fingerprint: stepOne.fingerprint,
      idempotencyKey: 'tap-1',
    });

    expect(answer.verified).toBe(true);
    expect(h.core.callsTo('terminal.keys').at(-1)!.params.keys).toEqual(['2']);
    await waitFor(() => cardOf(h)?.question === 'Which color?');

    // The picker moves on again behind the phone's back; its tap on the old card is refused,
    // and the refusal itself brings the current card.
    showScreen(h, PICKER_STEP_ONE);

    const stale = cardOf(h)!;

    await expect(
      h.provider.answerPrompt('herdr:t1', {
        promptId: stale.promptId,
        optionId: stale.options[0]!.optionId,
        fingerprint: stale.fingerprint,
        idempotencyKey: 'tap-2',
      })
    ).rejects.toMatchObject({ code: 'prompt_changed' });
    await waitFor(() => cardOf(h)?.question.startsWith('Which fruit') === true);
  });
});

describe('H1 reconnect', () => {
  test('core loss keeps the roster; Live again diffs the snapshot and re-attaches with reset', async () => {
    const h = await makeHarness([rawTerminal('t1'), rawTerminal('t2')], {
      clients: 1,
      fastReconnect: true,
    });
    const rec = recorder();

    await h.provider.subscribeTerminal('herdr:t1', { mode: 'watch' }, rec.callbacks);
    expect(rec.ready).toHaveLength(1);

    // t2 disappears while we are down.
    h.core.terminals = [rawTerminal('t1')];
    h.core.exit(1);
    await waitFor(() => h.core.spawns === 2 && h.provider.connected, 2_000, 'reconnect');
    await waitFor(() => rec.ready.length === 2, 2_000, 're-attach');

    expect(rec.ready[1]).toMatchObject({ reset: true, blockId: 'herdr:t1' });
    expect(h.removed).toEqual(['herdr:t2']);
    expect(h.provider.getBlocks().map((b) => b.blockId)).toEqual(['herdr:t1']);
  });
});

describe('voice per-spawn env', () => {
  test('Rex pins BOSUN_HERDR=rex; Herdr deletes BOSUN_HERDR, HERDR_ENV and HC_TERMINAL_ID', () => {
    const base = {
      BOSUN_HERDR: 'herdr',
      HERDR_ENV: '1',
      HC_TERMINAL_ID: 't3',
      REX_BLOCK: 'b',
      PATH: '/bin',
    };
    const rex = buildBosunAttachEnv(base, 'rex');
    const herdr = buildBosunAttachEnv(base, 'herdr');

    expect(rex.BOSUN_HERDR).toBe('rex');
    expect(rex.REX_BLOCK).toBeUndefined();
    expect('BOSUN_HERDR' in herdr).toBe(false);
    expect('HERDR_ENV' in herdr).toBe(false);
    expect('HC_TERMINAL_ID' in herdr).toBe(false);
    expect(herdr.PATH).toBe('/bin');
  });

  test('bosun attach gets the raw address for Herdr, never the herdr: handle', async () => {
    const dir = tempDir('rex-bosun-');
    const bin = join(dir, 'bosun');

    writeFileSync(
      bin,
      '#!/bin/sh\nprintf \'{"status":"started","message":"%s|%s|%s"}\\n\' "${BOSUN_HERDR:-unset}" "${HC_TERMINAL_ID:-unset}" "$3"\n'
    );
    chmodSync(bin, 0o755);

    const proxy = new BosunVoiceProxy({
      bosunUrl: 'http://127.0.0.1:1',
      bosunStateDir: dir,
      bosunBin: bin,
      livekitUrl: 'wss://x',
    });
    const prevId = process.env.HC_TERMINAL_ID;

    process.env.HC_TERMINAL_ID = 't-daemon';

    try {
      const herdr = await proxy.attach(
        { mode: 'session', blockId: 'herdr:m2~t7' },
        { backend: 'herdr', address: 'm2/t7' }
      );
      const rex = await proxy.attach({ mode: 'session', blockId: 'block:019a' });
      const unresolved = await proxy.attach(
        { mode: 'session', blockId: 'herdr:t1' },
        { backend: 'herdr' }
      );

      expect(herdr.message).toBe('unset|unset|m2/t7');
      expect(rex.message).toBe('rex|t-daemon|block:019a');
      expect(unresolved.status).toBe('failed');
    } finally {
      if (prevId === undefined) {
        delete process.env.HC_TERMINAL_ID;
      } else {
        process.env.HC_TERMINAL_ID = prevId;
      }
    }
  });
});

// Nathan, 2026-12-11, on the phone's Stream view: "the thinking and "pontificating" etc needs to
// show". The working line is read off the screen, and only while someone watches the stream.
describe('late transcripts', () => {
  const SHELL = {
    status: { state: 'idle' },
    foreground: { pid: 4243, name: 'zsh', argv: ['zsh'], cwd: '/tmp' },
  };
  const WORKING = { status: { state: 'working', app: 'claude-code' } };
  const FOUND: ResolvedTranscript = {
    source: 'claude',
    profilePath: '/tmp/profile',
    sessionFile: '/tmp/profile/projects/p/s.jsonl',
    displayFile: '~/profile/projects/p/s.jsonl',
    sessionId: 's',
  };

  test('an agent started idle gets its transcript when its first turn begins', async () => {
    let onDisk: ResolvedTranscript | null = null;

    const h = await makeHarness([rawTerminal('t1')], {
      clients: 1,
      transcript: () => onDisk,
    });

    // The lookup made when the pane appeared finds nothing, and that is remembered.
    await h.provider.getBlockContext('herdr:t1');
    expect(h.provider.getRecord('herdr:t1')!.hasTranscript).toBe(false);

    onDisk = FOUND;
    h.provider.applyEvent('status', 't1', WORKING);

    await waitFor(() => h.upserts.at(-1)?.hasTranscript === true, 2_000, 'hasTranscript');
    expect(h.provider.getCachedTranscript('herdr:t1')).toEqual(FOUND);
  });

  test('a first write that trails the event is caught by the second look', async () => {
    let onDisk: ResolvedTranscript | null = null;

    const h = await makeHarness([rawTerminal('t1')], {
      clients: 1,
      transcriptRetryMs: 30,
      transcript: () => onDisk,
    });

    // The lookup made when the pane appeared finds nothing, and that is remembered.
    await h.provider.getBlockContext('herdr:t1');

    const before = h.resolverCalls.length;

    h.provider.applyEvent('turn', 't1', { turn: 1 });
    await waitFor(() => h.resolverCalls.length > before, 2_000, 'the look on the turn');
    expect(h.provider.getRecord('herdr:t1')!.hasTranscript).toBe(false);

    onDisk = FOUND;
    await waitFor(() => h.upserts.at(-1)?.hasTranscript === true, 2_000, 'the second look');
  });

  test('a pane that has its transcript, and a shell, are never looked up again', async () => {
    const h = await makeHarness([rawTerminal('t1'), rawTerminal('t2', SHELL)], {
      clients: 1,
      transcriptRetryMs: 10,
      transcript: () => FOUND,
    });

    await waitFor(() => h.provider.getRecord('herdr:t1')!.hasTranscript, 2_000, 'found');

    const before = h.resolverCalls.length;

    h.provider.applyEvent('status', 't1', WORKING);
    h.provider.applyEvent('turn', 't1', { turn: 1 });
    h.provider.applyEvent('status', 't2', { status: { state: 'working' } });
    await Bun.sleep(40);

    expect(h.resolverCalls.length).toBe(before);
  });
});

describe('live activity', () => {
  const WORKING = { status: { state: 'working', app: 'claude-code' } };
  const DONE = { status: { state: 'done', app: 'claude-code' } };
  const SPINNER_SCREEN = [
    '⏺ Reading the bridge.',
    '',
    '✽ Seasoning… (8m 23s · ↓ 47.7k tokens · esc to interrupt)',
    '  ⎿  Tip: State an outcome instead of a task.',
    '❯ ',
  ].join('\n');

  function showScreen(h: Harness, text: string): void {
    h.core.handlers.set('terminal.read', () => ({ text, complete: true, how: 'screen' }));
  }

  function activityOf(h: Harness) {
    return h.provider.getRecord('herdr:t1')!.activity;
  }

  function reads(h: Harness): number {
    return h.core.callsTo('terminal.read').length;
  }

  test('an unwatched working pane is never read', async () => {
    const h = await makeHarness([rawTerminal('t1')], { clients: 1, activityPollMs: 10 });

    showScreen(h, SPINNER_SCREEN);
    h.provider.applyEvent('status', 't1', WORKING);
    await Bun.sleep(60);

    expect(reads(h)).toBe(0);
    expect(activityOf(h)).toBeNull();
  });

  test('a watched working pane shows its line, and quiet polls emit nothing', async () => {
    const h = await makeHarness([rawTerminal('t1')], { clients: 1, activityPollMs: 10 });

    showScreen(h, SPINNER_SCREEN);
    h.provider.applyEvent('status', 't1', WORKING);
    h.provider.setActivityWatch('herdr:t1', true);
    await waitFor(() => activityOf(h) !== null, 2_000, 'activity');

    const wire = h.upserts.at(-1)!;

    expect(wire.activity).toEqual({
      verb: 'Seasoning',
      sinceMs: expect.any(Number),
      detail: '↓ 47.7k tokens',
    });
    expect(Date.now() - wire.activity!.sinceMs!).toBeGreaterThanOrEqual(503_000);

    const upsertsAfterFirst = h.upserts.length;
    const readsAfterFirst = reads(h);

    await Bun.sleep(80);
    expect(reads(h)).toBeGreaterThan(readsAfterFirst);
    expect(h.upserts.length).toBe(upsertsAfterFirst);
  });

  test('leaving working clears the line at once and stops the reads', async () => {
    const h = await makeHarness([rawTerminal('t1')], { clients: 1, activityPollMs: 10 });

    showScreen(h, SPINNER_SCREEN);
    h.provider.applyEvent('status', 't1', WORKING);
    h.provider.setActivityWatch('herdr:t1', true);
    await waitFor(() => activityOf(h) !== null, 2_000, 'activity');

    h.provider.applyEvent('status', 't1', DONE);

    expect(activityOf(h)).toBeNull();
    expect(h.upserts.at(-1)!.state).toBe('done');
    expect(h.upserts.at(-1)!.activity).toBeNull();

    await Bun.sleep(20);

    const readsWhenDone = reads(h);

    await Bun.sleep(60);
    expect(reads(h)).toBe(readsWhenDone);
  });

  test('a working pane with no spinner line on screen has no activity', async () => {
    const h = await makeHarness([rawTerminal('t1')], { clients: 1, activityPollMs: 10 });

    showScreen(h, SPINNER_SCREEN);
    h.provider.applyEvent('status', 't1', WORKING);
    h.provider.setActivityWatch('herdr:t1', true);
    await waitFor(() => activityOf(h) !== null, 2_000, 'activity');

    showScreen(h, '⏺ Bash(ls)\n  ⎿  done\n❯ ');
    await waitFor(() => activityOf(h) === null, 2_000, 'activity cleared');
    expect(h.upserts.at(-1)!.activity).toBeNull();
  });

  test('ending the watch clears the line and stops the reads', async () => {
    const h = await makeHarness([rawTerminal('t1')], { clients: 1, activityPollMs: 10 });

    showScreen(h, SPINNER_SCREEN);
    h.provider.applyEvent('status', 't1', WORKING);
    h.provider.setActivityWatch('herdr:t1', true);
    await waitFor(() => activityOf(h) !== null, 2_000, 'activity');

    h.provider.setActivityWatch('herdr:t1', false);

    expect(activityOf(h)).toBeNull();
    expect(h.upserts.at(-1)!.activity).toBeNull();

    await Bun.sleep(20);

    const readsWhenUnwatched = reads(h);

    await Bun.sleep(60);
    expect(reads(h)).toBe(readsWhenUnwatched);
  });

  test('watching a pane that becomes working reads it on the edge', async () => {
    const h = await makeHarness([rawTerminal('t1')], { clients: 1 });

    showScreen(h, SPINNER_SCREEN);
    h.provider.setActivityWatch('herdr:t1', true);
    h.provider.applyEvent('status', 't1', WORKING);

    await waitFor(() => activityOf(h)?.verb === 'Seasoning', 2_000, 'activity on edge');
  });
});
