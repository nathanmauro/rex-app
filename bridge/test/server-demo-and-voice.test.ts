import { afterEach, describe, expect, test } from 'bun:test';
import { chmodSync, existsSync, mkdtempSync, readdirSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { parseConfig } from '../src/config.ts';
import { DemoBridgeEngine } from '../src/demo.ts';
import { startBridgeServer, type RunningBridgeServer } from '../src/server.ts';
import { LocalTranscriber } from '../src/transcribe.ts';
import { BINARY_FRAME_TERMINAL } from '../src/types.ts';
import { BosunVoiceProxy } from '../src/voice.ts';

const BLOCK_1_BLOCKED = 'block:019af8a0-2001-7000-8000-000000000001';
const BLOCK_2_WORKING = 'block:019af8a0-2002-7000-8000-000000000002';
const BLOCK_5_BLOCKED = 'block:019af8a0-2005-7000-8000-000000000005';
const BLOCK_7_NO2004 = 'block:019af8a0-2007-7000-8000-000000000007';
const BLOCK_8_DONE = 'block:019af8a0-2008-7000-8000-000000000008';

const tempDirs: string[] = [];
const runningServers: RunningBridgeServer[] = [];

function makeTempDir(): string {
  const dir = mkdtempSync(join(tmpdir(), 'rex-demo-'));

  tempDirs.push(dir);

  return dir;
}

afterEach(async () => {
  while (runningServers.length > 0) {
    await runningServers.pop()!.stop();
  }

  while (tempDirs.length > 0) {
    rmSync(tempDirs.pop()!, { recursive: true, force: true });
  }
});

async function startDemo(extraArgs: string[] = []): Promise<{
  srv: RunningBridgeServer;
  engine: DemoBridgeEngine;
}> {
  const config = parseConfig(['--demo', '--port', '0', ...extraArgs]);
  const engine = new DemoBridgeEngine(config);
  const srv = await startBridgeServer(config, { engine, sseHeartbeatMs: 120 });

  runningServers.push(srv);

  return { srv, engine };
}

async function postJson(url: string, body: unknown): Promise<{ status: number; json: any }> {
  const resp = await fetch(url, {
    method: 'POST',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify(body),
  });

  return { status: resp.status, json: await resp.json() };
}

describe('demo mode full REST + multiplexed WS binary flow', () => {
  test('serves health, state, block details (literal and percent-encoded IDs), meta patch, and diffs', async () => {
    const { srv } = await startDemo();

    const health = (await (await fetch(`${srv.url}/api/health`)).json()) as any;

    expect(health).toMatchObject({
      ok: true,
      protocolVersion: 'rex-bridge.v1',
      mode: 'demo',
      rexConnected: true,
      rexApiRevision: 37,
    });

    const state = (await (await fetch(`${srv.url}/api/state`)).json()) as any;

    expect(state.ok).toBe(true);
    // 8 Rex fixture blocks plus the 2 in-code Herdr demo panes (herdr:tdemo1, herdr:m2~t9).
    expect(state.blocks).toHaveLength(10);
    expect(state.blocks.filter((b: any) => b.backend === 'herdr')).toHaveLength(2);
    expect(state.attentionCount).toBe(2);

    // Both literal colon and %3A percent-encoded blockId must resolve accurately.
    const d1 = (await (await fetch(`${srv.url}/api/blocks/${BLOCK_5_BLOCKED}`)).json()) as any;
    const d2 = (await (
      await fetch(`${srv.url}/api/blocks/${encodeURIComponent(BLOCK_5_BLOCKED)}`)
    ).json()) as any;

    expect(d1.ok).toBe(true);
    expect(d1.block.elevatedChildStatus).toBe(true);
    expect(d2.block.blockId).toBe(BLOCK_5_BLOCKED);

    // Muting blocked block 2005 drops attentionCount from 2 -> 1.
    const muted = (await (
      await fetch(`${srv.url}/api/blocks/${encodeURIComponent(BLOCK_5_BLOCKED)}/meta`, {
        method: 'PATCH',
        headers: { 'content-type': 'application/json' },
        body: JSON.stringify({ muted: true, unread: false }),
      })
    ).json()) as any;

    expect(muted.meta).toMatchObject({ muted: true, unread: false, unreadCount: 0 });
    const stateAfterMute = (await (await fetch(`${srv.url}/api/state`)).json()) as any;

    expect(stateAfterMute.attentionCount).toBe(1);

    const diff = (await (
      await fetch(`${srv.url}/api/blocks/${BLOCK_1_BLOCKED}/diff`)
    ).json()) as any;

    expect(diff.ok).toBe(true);
    expect(diff.git.repo).toBe('rex-app');
    expect(diff.files.length).toBeGreaterThan(0);
  });

  test('enforces guarded send checks, idempotency, and streams binary VT + transcript append over WS /ws', async () => {
    const { srv, engine } = await startDemo();

    const ws = new WebSocket(srv.wsUrl);

    ws.binaryType = 'arraybuffer';
    const jsonMsgs: any[] = [];
    const binaryFrames: Array<{ kind: number; streamId: number; text: string }> = [];

    await new Promise<void>((resolve, reject) => {
      ws.addEventListener('open', () => resolve());
      ws.addEventListener('error', (e) => reject(e));
    });

    ws.addEventListener('message', (ev) => {
      if (typeof ev.data === 'string') {
        jsonMsgs.push(JSON.parse(ev.data));
      } else {
        const bytes = new Uint8Array(ev.data as ArrayBuffer);

        binaryFrames.push({
          kind: bytes[0]!,
          streamId: bytes[1]!,
          text: new TextDecoder().decode(bytes.subarray(2)),
        });
      }
    });

    ws.send(
      JSON.stringify({ t: 'hello', clientName: 'test', clientVersion: '0.1', platform: 'other' })
    );
    ws.send(JSON.stringify({ t: 'ping', ts: 12345 }));
    ws.send(
      JSON.stringify({ t: 'subscribe_terminal', blockId: BLOCK_8_DONE, streamId: 7, mode: 'watch' })
    );
    ws.send(JSON.stringify({ t: 'subscribe_transcript', blockId: BLOCK_8_DONE }));
    ws.send(JSON.stringify({ t: 'subscribe_voice' }));

    await Bun.sleep(60);
    expect(jsonMsgs.some((m) => m.t === 'welcome' && m.mode === 'demo')).toBe(true);
    expect(jsonMsgs.some((m) => m.t === 'snapshot')).toBe(true);
    expect(jsonMsgs.some((m) => m.t === 'pong' && m.ts === 12345)).toBe(true);
    expect(
      jsonMsgs.some((m) => m.t === 'terminal_ready' && m.streamId === 7 && m.reset === true)
    ).toBe(true);
    expect(
      binaryFrames.some(
        (f) =>
          f.kind === BINARY_FRAME_TERMINAL &&
          f.streamId === 7 &&
          f.text.includes('Antigravity Swarm')
      )
    ).toBe(true);

    // 1. Blocked pane rejects blind send with 409 agent_blocked.
    const blockedSend = await postJson(`${srv.url}/api/blocks/${BLOCK_1_BLOCKED}/send`, {
      text: 'hi',
      idempotencyKey: 'k-blocked',
    });

    expect(blockedSend.status).toBe(409);
    expect(blockedSend.json.error.code).toBe('agent_blocked');

    // 2. DEC mode 2004 OFF pane rejects multi-line paste with 409 mode_2004_off.
    const badPaste = await postJson(`${srv.url}/api/blocks/${BLOCK_7_NO2004}/send`, {
      text: 'echo a\necho b',
      idempotencyKey: 'k-ml-1',
    });

    expect(badPaste.status).toBe(409);
    expect(badPaste.json.error.code).toBe('mode_2004_off');

    // flattenNewlines succeeds on mode2004=false pane.
    const flatPaste = await postJson(`${srv.url}/api/blocks/${BLOCK_7_NO2004}/send`, {
      text: 'echo a\necho b',
      flattenNewlines: true,
      idempotencyKey: 'k-ml-2',
    });

    expect(flatPaste.status).toBe(200);
    expect(flatPaste.json.status).toBe('sent');

    // 3. Normal send on subscribed block 2008 appends transcript + emits binary VT frame!
    const countBefore = binaryFrames.length;
    const sent = await postJson(`${srv.url}/api/blocks/${BLOCK_8_DONE}/send`, {
      text: 'verify nightly backup hash',
      idempotencyKey: 'k-send-8',
    });

    expect(sent.status).toBe(200);
    expect(sent.json.status).toBe('sent');

    // Duplicate idempotency key with same payload -> 200 deduped.
    const deduped = await postJson(`${srv.url}/api/blocks/${BLOCK_8_DONE}/send`, {
      text: 'verify nightly backup hash',
      idempotencyKey: 'k-send-8',
    });

    expect(deduped.status).toBe(200);
    expect(deduped.json.status).toBe('deduped');

    // Duplicate idempotency key with mismatched payload -> 409 duplicate_idempotency_key.
    const mismatch = await postJson(`${srv.url}/api/blocks/${BLOCK_8_DONE}/send`, {
      text: 'something else entirely',
      idempotencyKey: 'k-send-8',
    });

    expect(mismatch.status).toBe(409);
    expect(mismatch.json.error.code).toBe('duplicate_idempotency_key');

    await Bun.sleep(50);
    expect(binaryFrames.length).toBeGreaterThan(countBefore);
    expect(
      binaryFrames
        .slice(countBefore)
        .some((f) => f.streamId === 7 && f.text.includes('verify nightly backup hash'))
    ).toBe(true);
    expect(
      jsonMsgs.some(
        (m) =>
          m.t === 'transcript_append' &&
          m.blockId === BLOCK_8_DONE &&
          m.turns.some((t: any) => t.text.includes('verify nightly backup hash'))
      )
    ).toBe(true);

    // 4. Color-aware draft check triggers input_busy when active text is typed on screen.
    engine.setDemoScreenContent(BLOCK_8_DONE, '> partial mac draft');
    const busySend = await postJson(`${srv.url}/api/blocks/${BLOCK_8_DONE}/send`, {
      text: 'new message',
      idempotencyKey: 'k-busy-1',
    });

    expect(busySend.status).toBe(409);
    expect(busySend.json.error.code).toBe('input_busy');
    expect(busySend.json.error.details.draftPreview).toBe('partial mac draft');

    // Answering prompt with freshly paintedAt enforces real 300ms arming wait and decrements attentionCount.
    engine.setDemoPromptPaintedAt(BLOCK_1_BLOCKED, new Date().toISOString());
    const badFp = await postJson(`${srv.url}/api/blocks/${BLOCK_1_BLOCKED}/prompt/answer`, {
      promptId: 'prompt:019af8a0-5001-7000-8000-000000000001',
      optionId: 'opt_allow_once',
      fingerprint: 'fp_stale',
      idempotencyKey: 'p-1',
    });

    expect(badFp.status).toBe(409);
    expect(badFp.json.error.code).toBe('prompt_changed');

    const needsConfirm = await postJson(`${srv.url}/api/blocks/${BLOCK_1_BLOCKED}/prompt/answer`, {
      promptId: 'prompt:019af8a0-5001-7000-8000-000000000001',
      optionId: 'opt_allow_session',
      fingerprint: 'fp_9b2c4e18a7f031d6',
      idempotencyKey: 'p-2',
    });

    expect(needsConfirm.status).toBe(409);
    expect(needsConfirm.json.error.code).toBe('confirm_required');

    const t0 = performance.now();
    const answered = await postJson(`${srv.url}/api/blocks/${BLOCK_1_BLOCKED}/prompt/answer`, {
      promptId: 'prompt:019af8a0-5001-7000-8000-000000000001',
      optionId: 'opt_allow_once',
      fingerprint: 'fp_9b2c4e18a7f031d6',
      idempotencyKey: 'p-3',
    });
    const elapsed = performance.now() - t0;

    expect(answered.status).toBe(200);
    expect(answered.json.verified).toBe(true);
    expect(answered.json.waitMs).toBeGreaterThan(150);
    expect(elapsed).toBeGreaterThanOrEqual(200);

    const afterAnswer = (await (await fetch(`${srv.url}/api/state`)).json()) as any;

    expect(afterAnswer.attentionCount).toBe(1);
    const updatedB1 = afterAnswer.blocks.find((b: any) => b.blockId === BLOCK_1_BLOCKED);

    expect(updatedB1.state).toBe('working');
    expect(updatedB1.prompt).toBeNull();

    // Streamed WS search
    ws.send(
      JSON.stringify({ t: 'search_start', searchId: 's-1', query: 'idempotency', scope: 'all' })
    );
    await Bun.sleep(50);
    expect(jsonMsgs.some((m) => m.t === 'search_hit' && m.searchId === 's-1')).toBe(true);
    expect(jsonMsgs.some((m) => m.t === 'search_done' && m.searchId === 's-1')).toBe(true);

    ws.close();
  });

  test('supports lifecycle (new session/window/split/close), own/resize, keys, actions, and demo voice + SSE', async () => {
    const { srv } = await startDemo();

    // Unowned resize -> 409 conflict; take -> resize succeeds; release.
    const unowned = await postJson(`${srv.url}/api/blocks/${BLOCK_2_WORKING}/resize`, {
      cols: 90,
      rows: 30,
    });

    expect(unowned.status).toBe(409);
    const owned = await postJson(`${srv.url}/api/blocks/${BLOCK_2_WORKING}/own`, {
      mode: 'take',
      cols: 90,
      rows: 30,
    });

    expect(owned.status).toBe(200);
    expect(owned.json.owned).toBe(true);
    const resized = await postJson(`${srv.url}/api/blocks/${BLOCK_2_WORKING}/resize`, {
      cols: 88,
      rows: 28,
    });

    expect(resized.status).toBe(200);
    expect(resized.json).toMatchObject({ cols: 88, rows: 28 });

    // Keys: invalid rejected 403, ctrl+c interrupts working block.
    const badKey = await postJson(`${srv.url}/api/blocks/${BLOCK_2_WORKING}/key`, {
      key: 'return',
    });

    expect(badKey.status).toBe(403);
    const interrupt = await postJson(`${srv.url}/api/blocks/${BLOCK_2_WORKING}/key`, {
      key: 'ctrl+c',
    });

    expect(interrupt.status).toBe(200);

    // Actions allowlist ("Balance split sizes" also matches "split")
    const actions = (await (await fetch(`${srv.url}/api/actions?q=split`)).json()) as any;

    expect(actions.actions.map((a: any) => a.name).sort()).toEqual([
      'pane.balance',
      'pane.split.down',
      'pane.split.right',
    ]);
    const badAction = await postJson(`${srv.url}/api/actions/perform`, { action: 'evil.exec' });

    expect(badAction.status).toBe(403);

    // Lifecycle: create session -> add window -> split -> close all -> emptySessionRemaining: true
    const created = await postJson(`${srv.url}/api/sessions`, {
      label: 'scratch',
      preset: 'claude',
    });

    expect(created.status).toBe(200);
    const win = await postJson(`${srv.url}/api/sessions/${created.json.sessionId}/windows`, {
      label: 'Logs',
    });

    expect(win.status).toBe(200);
    const split = await postJson(`${srv.url}/api/blocks/${created.json.blockId}/split`, {
      direction: 'right',
    });

    expect(split.status).toBe(200);

    await postJson(`${srv.url}/api/blocks/${win.json.blockId}/close`, {});
    await postJson(`${srv.url}/api/blocks/${split.json.blockId}/close`, {});
    const lastClose = await postJson(`${srv.url}/api/blocks/${created.json.blockId}/close`, {});

    expect(lastClose.status).toBe(200);
    expect(lastClose.json.emptySessionRemaining).toBe(true);

    // Active working/blocked close requires confirmed: true
    const closeBlocked = await postJson(`${srv.url}/api/blocks/${BLOCK_1_BLOCKED}/close`, {});

    expect(closeBlocked.status).toBe(409);
    expect(closeBlocked.json.error.code).toBe('confirm_required');

    // Voice identity allowlist (matches live bosun/realtime/server.mjs)
    const tokOk = (await (
      await fetch(`${srv.url}/api/voice/token?device=pixel-app&kind=android`)
    ).json()) as any;

    expect(tokOk).toMatchObject({ ok: true, room: 'bosun', identity: 'pixel-app', demo: true });
    const tokTest = (await (
      await fetch(`${srv.url}/api/voice/token?device=test-ios-rex&kind=ipad`)
    ).json()) as any;

    expect(tokTest.ok).toBe(true);
    const tokBad = await fetch(`${srv.url}/api/voice/token?device=iphone-app&kind=ios`);

    expect(tokBad.status).toBe(400);

    const claim = await postJson(`${srv.url}/api/voice/claim`, {});

    expect(claim.json).toMatchObject({ ok: true, via: 'demo', place: 'room' });

    const attach1 = await postJson(`${srv.url}/api/voice/attach`, {
      mode: 'session',
      blockId: BLOCK_8_DONE,
    });

    expect(attach1.json.ok).toBe(true);
    const attachConflict = await postJson(`${srv.url}/api/voice/attach`, {
      mode: 'session',
      blockId: BLOCK_2_WORKING,
    });

    expect(attachConflict.json.status).toBe('running_elsewhere');
    const attachTake = await postJson(`${srv.url}/api/voice/attach`, {
      mode: 'session',
      blockId: BLOCK_2_WORKING,
      take: true,
    });

    expect(attachTake.json.status).toBe('moved');

    const stopAgent = await postJson(`${srv.url}/api/voice/stop-agent`, {});

    expect(stopAgent.json).toMatchObject({
      ok: true,
      action: 'guarded_esc',
      blockId: BLOCK_2_WORKING,
    });

    // SSE /api/voice/events emits voice_place + heartbeat
    const ac = new AbortController();
    const sseResp = await fetch(`${srv.url}/api/voice/events`, { signal: ac.signal });

    expect(sseResp.headers.get('content-type')).toContain('text/event-stream');
    const reader = sseResp.body!.getReader();
    let sseText = '';

    while (!sseText.includes('event: heartbeat')) {
      const { done, value } = await reader.read();

      if (done) {
        break;
      }

      sseText += new TextDecoder().decode(value);
    }

    ac.abort();
    expect(sseText).toContain('event: voice_place');
    expect(sseText).toContain('event: heartbeat');

    // Both /api/voice/dictate and /api/transcribe alias work in demo mode
    for (const path of ['/api/voice/dictate', '/api/transcribe']) {
      const resp = await fetch(`${srv.url}${path}`, {
        method: 'POST',
        headers: { 'content-type': 'audio/wav' },
        body: new Uint8Array([1, 2, 3, 4]),
      });

      expect(resp.status).toBe(200);
      const data = (await resp.json()) as any;

      expect(data.ok).toBe(true);
      expect(data.engine).toBe('demo');
    }
  });
});

describe('demo thinking and activity', () => {
  test('a working block shows a working line and its stream has a thinking sample', async () => {
    const { srv, engine } = await startDemo();
    const state = (await (await fetch(`${srv.url}/api/state`)).json()) as any;
    const working = state.blocks.find(
      (b: any) => b.blockId === 'block:019af8a0-2002-7000-8000-000000000002'
    );
    const herdrWorking = state.blocks.find((b: any) => b.blockId === 'herdr:tdemo1');
    const idle = state.blocks.find((b: any) => b.state === 'idle');

    expect(working.activity).toMatchObject({ verb: 'Pontificating', detail: expect.any(String) });
    expect(Date.now() - working.activity.sinceMs).toBeGreaterThanOrEqual(83_000);
    expect(herdrWorking.activity.verb).toBe('Pontificating');
    expect(idle.activity ?? null).toBeNull();

    const page = await engine.getTranscript('block:019af8a0-2002-7000-8000-000000000002');
    const assistant = page.turns.find((t) => t.role === 'assistant')!;

    expect(assistant.thinking).toContain('watcher');
    expect(assistant.thinkingMs).toBe(6_400);
  });
});

describe('BosunVoiceProxy offline fallback & token isolation', () => {
  test('returns graceful offline state when bosun-realtime is stopped', async () => {
    const proxy = new BosunVoiceProxy({
      bosunUrl: 'http://127.0.0.1:1',
      bosunStateDir: makeTempDir(),
      bosunBin: '/nonexistent/bosun',
      livekitUrl: 'wss://my-mac.example.ts.net:8495',
      fetchFn: (async () => {
        throw new Error('ECONNREFUSED');
      }) as unknown as typeof fetch,
    });

    const place = await proxy.getPlace();

    expect(place.place).toBe('off');
    expect(place.daemon).toBe(false);
    expect(place.error).toBe('bosun_unavailable');

    const claim = await proxy.claim();

    expect(claim).toMatchObject({
      ok: false,
      via: 'none',
      place: 'off',
      reason: 'bosun_unavailable',
    });

    const tx = await proxy.getTranscript();

    expect(tx).toEqual({ ok: true, available: false, segments: [] });

    await expect(proxy.getToken('pixel-app', 'android')).rejects.toMatchObject({
      code: 'bosun_unavailable',
      status: 503,
    });
  });

  test('falls back from 404 /voice/claim to /wake and keeps attach daemon bearer token server-side', async () => {
    const stateDir = makeTempDir();
    const secretToken = 'daemon_bearer_super_secret_xyz';

    writeFileSync(
      join(stateDir, 'server.json'),
      JSON.stringify({ url: 'http://127.0.0.1:19999', token: secretToken })
    );

    const calls: Array<{ url: string; auth: string | null }> = [];
    const proxy = new BosunVoiceProxy({
      bosunUrl: 'http://127.0.0.1:7496',
      bosunStateDir: stateDir,
      bosunBin: 'bosun',
      livekitUrl: 'wss://my-mac.example.ts.net:8495',
      fetchFn: (async (input: string | URL | Request, init?: RequestInit) => {
        const url = String(input);
        const auth = new Headers(init?.headers).get('authorization');

        calls.push({ url, auth });

        if (url.endsWith('/voice/claim')) {
          return new Response('not found', { status: 404 });
        }

        if (url.endsWith('/wake')) {
          return Response.json({ ok: true });
        }

        if (url.startsWith('http://127.0.0.1:19999/voice/transcript')) {
          expect(auth).toBe(`Bearer ${secretToken}`);

          return Response.json({ segments: [{ id: '1', role: 'user', text: 'status report' }] });
        }

        return new Response('nope', { status: 404 });
      }) as unknown as typeof fetch,
    });

    const claimed = await proxy.claim();

    expect(claimed).toMatchObject({ ok: true, via: 'daemon', place: 'starting' });
    expect(calls.map((c) => c.url)).toEqual([
      'http://127.0.0.1:7496/voice/claim',
      'http://127.0.0.1:7496/wake',
    ]);

    const tx = await proxy.getTranscript();

    expect(tx.available).toBe(true);
    expect(tx.segments[0]!.text).toBe('status report');
    expect(JSON.stringify(tx)).not.toContain(secretToken);
  });
});

describe('LocalTranscriber isolated TMPDIR & detached pgrp kill', () => {
  test('runs transcribe inside isolated TMPDIR and cleans up folder afterward', async () => {
    const dir = makeTempDir();
    const stateDir = join(dir, 'state');
    const stub = join(dir, 'fake-transcribe.sh');

    writeFileSync(
      stub,
      [
        '#!/usr/bin/env bash',
        'set -euo pipefail',
        'out=""',
        'while [[ $# -gt 0 ]]; do',
        '  if [[ "$1" == "-o" ]]; then out="$2"; shift 2; else shift; fi',
        'done',
        'test -d "$TMPDIR"',
        'printf \'{"turns":[{"text":"hello"},{"text":"rex"}]}\' > "$out/clip.transcript.json"',
      ].join('\n')
    );
    chmodSync(stub, 0o755);

    const transcriber = new LocalTranscriber({ binPath: stub, stateDir, timeoutSec: 10 });
    const req = new Request('http://127.0.0.1:7460/api/voice/dictate', {
      method: 'POST',
      headers: { 'content-type': 'audio/webm' },
      body: new Uint8Array([0x1a, 0x45, 0xdf, 0xa3]),
    });

    const res = await transcriber.handleRequest(req);

    expect(res.ok).toBe(true);
    expect(res.engine).toBe('parakeet');
    expect(res.text).toBe('hello rex');

    // Scratch request folder MUST be removed after completion.
    const voiceRoot = join(stateDir, 'voice');

    expect(existsSync(voiceRoot) ? readdirSync(voiceRoot) : []).toEqual([]);
  });

  test('kills detached process group on abort and removes scratch folder', async () => {
    const dir = makeTempDir();
    const stateDir = join(dir, 'state');
    const childPidFile = join(dir, 'child.pid');
    const stub = join(dir, 'hang-transcribe.sh');

    writeFileSync(
      stub,
      ['#!/usr/bin/env bash', 'sleep 30 &', `echo $! > "${childPidFile}"`, 'wait'].join('\n')
    );
    chmodSync(stub, 0o755);

    const transcriber = new LocalTranscriber({ binPath: stub, stateDir, timeoutSec: 10 });
    const ac = new AbortController();
    const req = new Request('http://127.0.0.1:7460/api/transcribe', {
      method: 'POST',
      headers: { 'content-type': 'audio/wav' },
      body: new Uint8Array([1, 2, 3, 4]),
      signal: ac.signal,
    });

    const promise = transcriber.handleRequest(req);

    // Wait until grandchild sleep writes its PID.
    for (let i = 0; i < 40 && !existsSync(childPidFile); i += 1) {
      await Bun.sleep(25);
    }

    const grandchildPid = Number((await Bun.file(childPidFile).text()).trim());

    expect(grandchildPid).toBeGreaterThan(0);

    ac.abort();
    await expect(promise).rejects.toMatchObject({ code: 'invalid_request' });

    await Bun.sleep(50);
    // Grandchild must also be dead because we killed -pid!
    let alive = true;

    try {
      process.kill(grandchildPid, 0);
    } catch {
      alive = false;
    }

    expect(alive).toBe(false);

    const voiceRoot = join(stateDir, 'voice');

    expect(existsSync(voiceRoot) ? readdirSync(voiceRoot) : []).toEqual([]);
  });
});
