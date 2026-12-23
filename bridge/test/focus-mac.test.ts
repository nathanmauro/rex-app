import { afterEach, describe, expect, test } from 'bun:test';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { parseConfig } from '../src/config.ts';
import { LiveBridgeEngine } from '../src/engine.ts';

const SESSION = 'session:main';
const WINDOW = 'window:w1';
const BLOCK = 'block:b1';

type Call = { method: string; payload: Record<string, unknown> };

const tempDirs: string[] = [];

afterEach(() => {
  for (const dir of tempDirs.splice(0)) {
    rmSync(dir, { recursive: true, force: true });
  }
});

// A stand-in RexClient that records the RPCs focusMac makes, without a socket.
function fakeRex(calls: Call[]) {
  return {
    connected: true,
    currentClientId: 'client:bridge',
    async clientList() {
      return {
        payload: {
          clients: [
            { client_id: 'client:bridge', info: { kind: 'app', platform: 'other' } },
            { client_id: 'client:mac', info: { kind: 'app', platform: 'macos', name: 'Rex' } },
          ],
        },
      };
    },
    async clientInspect() {
      return { payload: { actions: ['session.select'] } };
    },
    async clientPerform(params: Record<string, unknown>) {
      calls.push({ method: 'client.perform', payload: params });

      const args = params.args as Record<string, unknown> | undefined;

      if (params.action === 'session.select' && (!args?.session_id || !args?.window_id)) {
        throw new Error('400 bad_request: session.select needs args');
      }

      return { payload: { performed_by: 'client:mac' } };
    },
    async sessionFocusBlock(sessionId: string, blockId: string) {
      calls.push({
        method: 'session.focus_block',
        payload: { session_id: sessionId, block_id: blockId },
      });

      return { payload: { revision: 2 } };
    },
  };
}

function makeEngine(opts: { summaryWindowId: string; liveWindowId?: string }) {
  const stateDir = mkdtempSync(join(tmpdir(), 'rex-focus-mac-'));

  tempDirs.push(stateDir);

  const config = parseConfig(['--state-dir', stateDir, '--bosun-url', 'http://127.0.0.1:1']);
  const engine = new LiveBridgeEngine(config, { keepaliveIntervalMs: 0 });
  const calls: Call[] = [];
  const internals = engine as unknown as {
    rex: unknown;
    blocks: Map<string, unknown>;
    sessionViews: Map<string, unknown>;
  };

  internals.rex = fakeRex(calls);
  internals.blocks.set(BLOCK, {
    summary: { blockId: BLOCK, sessionId: SESSION, windowId: opts.summaryWindowId },
  });

  if (opts.liveWindowId) {
    internals.sessionViews.set(SESSION, {
      session_id: SESSION,
      revision: 1,
      active_window_id: opts.liveWindowId,
      windows: [
        {
          window_id: opts.liveWindowId,
          layers: [{ kind: 'tiled', blocks: [{ block_id: BLOCK, flavor: 'terminal' }] }],
        },
      ],
    });
  }

  return { engine, calls };
}

describe('focusMac', () => {
  test('sends session.select with args { session_id, window_id } when the window is known', async () => {
    const { engine, calls } = makeEngine({ summaryWindowId: WINDOW });

    const res = await engine.focusMac(BLOCK);

    expect(res).toEqual({ ok: true, blockId: BLOCK, clientId: 'client:mac' });
    expect(calls[0]).toEqual({
      method: 'client.perform',
      payload: {
        clientId: 'client:mac',
        action: 'session.select',
        sessionId: SESSION,
        blockId: BLOCK,
        args: { session_id: SESSION, window_id: WINDOW },
      },
    });
  });

  test('prefers the live session view window over a stale summary window', async () => {
    const { engine, calls } = makeEngine({
      summaryWindowId: 'window:stale',
      liveWindowId: 'window:live',
    });

    await engine.focusMac(BLOCK);

    const select = calls.find((c) => c.payload.action === 'session.select');

    expect((select?.payload.args as Record<string, unknown>).window_id).toBe('window:live');
  });

  test('skips session.select cleanly when window_id is unknown (no doomed 400)', async () => {
    const { engine, calls } = makeEngine({ summaryWindowId: '' });

    const res = await engine.focusMac(BLOCK);

    expect(res.ok).toBe(true);
    expect(calls.some((c) => c.payload.action === 'session.select')).toBe(false);
    expect(calls.map((c) => c.method)).toEqual(['session.focus_block']);
  });

  test('dispatches session.focus_block for the exact pane after selecting', async () => {
    const { engine, calls } = makeEngine({ summaryWindowId: WINDOW });

    await engine.focusMac(BLOCK);

    expect(calls.map((c) => c.method)).toEqual(['client.perform', 'session.focus_block']);
    expect(calls[1]?.payload).toEqual({ session_id: SESSION, block_id: BLOCK });
  });

  test('performAction session.select routes through the same args-bearing path', async () => {
    const { engine, calls } = makeEngine({ summaryWindowId: WINDOW });

    await engine.performAction({ action: 'session.select', blockId: BLOCK });

    expect(calls.map((c) => c.method)).toEqual(['client.perform', 'session.focus_block']);
    expect(calls[0]?.payload.args).toEqual({ session_id: SESSION, window_id: WINDOW });
  });
});
