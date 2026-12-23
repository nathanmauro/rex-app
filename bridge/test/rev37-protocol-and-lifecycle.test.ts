import { afterEach, describe, expect, test } from 'bun:test';
import { createHash, randomBytes } from 'node:crypto';
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import net from 'node:net';
import { tmpdir } from 'node:os';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { ALLOWLISTED_ACTIONS, assertAllowedAction, intersectLiveActions } from '../src/actions.ts';
import { parseConfig } from '../src/config.ts';
import {
  BRIDGE_CORE_CAPABILITIES,
  FitLedger,
  LiveBridgeEngine,
  extractCreatedIds,
  indexTerminalModes,
  mapRexError,
  parseModes,
  parseProcessInfo,
  runFencedSplice,
  selectMacAppClient,
  type HeldStreamItem,
} from '../src/engine.ts';
import {
  buildPresetLaunchOptions,
  presetToTerminalOptions,
  validateLaunchCwd,
  validateLaunchSize,
} from '../src/presets.ts';
import {
  REX_CONTROL_SUBPROTOCOL,
  RexClient,
  RexRpcError,
  SEQUENTIAL_METHODS,
  buildHelloFrame,
} from '../src/rex-client.ts';
import {
  DATA_MSG_REJECT,
  DATA_MSG_WELCOME,
  MAX_APC_BYTES,
  RexTerminalStream,
  TerminalStreamFramer,
  type RexApcMessage,
} from '../src/rex-data.ts';
import { tryHandleLifecycleRoute } from '../src/routes-lifecycle.ts';
import { normalizeProgramStatus, normalizeSessionGroup } from '../src/status.ts';
import { BridgeError, type BlockSummary } from '../src/types.ts';

const WS_GUID = '258EAFA5-E914-47DA-95CA-C5AB0DC85B11';
const tempDirs: string[] = [];

function makeTempDir(prefix = 'rex-rev37-'): string {
  const dir = mkdtempSync(join(tmpdir(), prefix));

  tempDirs.push(dir);

  return dir;
}

afterEach(() => {
  while (tempDirs.length > 0) {
    rmSync(tempDirs.pop()!, { recursive: true, force: true });
  }
});

function makeWelcomeFrame(token: Uint8Array, ttlMs: number, nonce: bigint): Uint8Array {
  const buf = new Uint8Array(32);

  buf[0] = DATA_MSG_WELCOME;
  buf.set(token, 1);
  const view = new DataView(buf.buffer);

  view.setUint32(20, ttlMs, true);
  view.setBigUint64(24, nonce, true);

  return buf;
}

function makeServerWsFrame(opcode: number, payload: Buffer): Buffer {
  let header: Buffer;

  if (payload.length < 126) {
    header = Buffer.from([0x80 | opcode, payload.length]);
  } else if (payload.length < 65_536) {
    header = Buffer.alloc(4);
    header[0] = 0x80 | opcode;
    header[1] = 126;
    header.writeUInt16BE(payload.length, 2);
  } else {
    header = Buffer.alloc(10);
    header[0] = 0x80 | opcode;
    header[1] = 127;
    header.writeBigUInt64BE(BigInt(payload.length), 2);
  }

  return Buffer.concat([header, payload]);
}

interface MockWsConn {
  path: string;
  protocol: string;
  sendText: (t: string) => void;
  sendBinary: (b: Uint8Array) => void;
  destroy: () => void;
  onFrame: (cb: (opcode: number, payload: Buffer) => void) => void;
}

function createMockUnixWsServer(
  sockPath: string,
  onConn: (conn: MockWsConn) => void
): Promise<net.Server> {
  const server = net.createServer((socket) => {
    let upgraded = false;
    let buf = Buffer.alloc(0);
    let frameCb: ((opcode: number, payload: Buffer) => void) | null = null;

    const processWs = () => {
      while (buf.length >= 2) {
        const opcode = buf[0]! & 0x0f;
        const masked = (buf[1]! & 0x80) !== 0;
        let len = buf[1]! & 0x7f;
        let off = 2;

        if (len === 126) {
          if (buf.length < 4) {
            return;
          }

          len = buf.readUInt16BE(2);
          off = 4;
        } else if (len === 127) {
          if (buf.length < 10) {
            return;
          }

          len = Number(buf.readBigUInt64BE(2));
          off = 10;
        }

        const maskLen = masked ? 4 : 0;

        if (buf.length < off + maskLen + len) {
          return;
        }

        const payload = Buffer.from(buf.subarray(off + maskLen, off + maskLen + len));

        if (masked) {
          const mask = buf.subarray(off, off + 4);

          for (let i = 0; i < payload.length; i += 1) {
            payload[i] = payload[i]! ^ mask[i & 3]!;
          }
        }

        buf = buf.subarray(off + maskLen + len);
        frameCb?.(opcode, payload);
      }
    };

    socket.on('data', (chunk) => {
      buf = Buffer.concat([buf, chunk]);

      if (!upgraded) {
        const idx = buf.indexOf('\r\n\r\n');

        if (idx === -1) {
          return;
        }

        const head = buf.subarray(0, idx).toString('latin1');

        buf = buf.subarray(idx + 4);
        const lines = head.split('\r\n');
        const path = lines[0]?.split(' ')[1] ?? '/';
        const keyLine = lines.find((l) => l.toLowerCase().startsWith('sec-websocket-key:'));
        const protoLine = lines.find((l) => l.toLowerCase().startsWith('sec-websocket-protocol:'));
        const key = keyLine!.split(':').slice(1).join(':').trim();
        const protocol = protoLine
          ? protoLine.split(':').slice(1).join(':').trim().split(',')[0]!.trim()
          : '';
        const accept = createHash('sha1').update(`${key}${WS_GUID}`).digest('base64');
        const resp = [
          'HTTP/1.1 101 Switching Protocols',
          'Upgrade: websocket',
          'Connection: Upgrade',
          `Sec-WebSocket-Accept: ${accept}`,
          ...(protocol ? [`Sec-WebSocket-Protocol: ${protocol}`] : []),
          '',
          '',
        ].join('\r\n');

        socket.write(resp);
        upgraded = true;
        onConn({
          path,
          protocol,
          sendText: (t) => socket.write(makeServerWsFrame(0x1, Buffer.from(t, 'utf8'))),
          sendBinary: (b) => socket.write(makeServerWsFrame(0x2, Buffer.from(b))),
          destroy: () => socket.destroy(),
          onFrame: (cb) => {
            frameCb = cb;
            processWs();
          },
        });

        return;
      }

      processWs();
    });
  });

  return new Promise((resolvePromise) => {
    server.listen(sockPath, () => resolvePromise(server));
  });
}

function makeLcg(seed: number): () => number {
  let state = seed >>> 0;

  return () => {
    state = (Math.imul(1664525, state) + 1013904223) >>> 0;

    return state;
  };
}

describe('§1.3 TerminalStreamFramer golden vectors & B10 regressions', () => {
  const vectorsPath = resolve(
    dirname(fileURLToPath(import.meta.url)),
    '../../shared/wire-vectors/terminal-framer.json'
  );
  const vectorFile = JSON.parse(readFileSync(vectorsPath, 'utf8')) as {
    schemaVersion: number;
    defaultMaxApcBytes: number;
    vectors: Array<{
      name: string;
      nonces: string[];
      initialPhase: 'seeking' | 'live';
      maxApcBytes?: number;
      inputBase64: string;
      partitions: number[][];
      expected: {
        phase: 'seeking' | 'live';
        bytesConsumed: string;
        sawGhostsnpMagic: boolean;
        vtBase64: string;
        events: RexApcMessage[];
        protocolViolation: boolean;
      };
    }>;
  };

  test('passes all 14 shared golden vectors across single, 1-byte, declared, and random chunk partitions', () => {
    expect(vectorFile.schemaVersion).toBe(1);
    expect(vectorFile.defaultMaxApcBytes).toBe(MAX_APC_BYTES);
    expect(vectorFile.vectors.length).toBeGreaterThanOrEqual(14);

    const rand = makeLcg(0x5eed1234);

    for (const vec of vectorFile.vectors) {
      const input = Buffer.from(vec.inputBase64, 'base64');

      const runWithSizes = (sizes: number[] | null) => {
        const vt: Buffer[] = [];
        const events: RexApcMessage[] = [];
        let protocolViolation = false;
        const framer = new TerminalStreamFramer(
          vec.nonces.map((n) => BigInt(n)),
          {
            onVt: (chunk) => vt.push(Buffer.from(chunk)),
            onApc: (apc) => events.push(apc),
            onProtocolViolation: () => {
              protocolViolation = true;
            },
          },
          {
            alreadyLive: vec.initialPhase === 'live',
            maxApcBytes: vec.maxApcBytes,
          }
        );

        if (!sizes) {
          framer.push(input);
        } else {
          let pos = 0;
          let idx = 0;

          while (pos < input.length) {
            const step = Math.max(1, sizes[idx % sizes.length]!);

            idx += 1;
            framer.push(input.subarray(pos, Math.min(input.length, pos + step)));
            pos += step;
          }
        }

        expect(framer.currentPhase).toBe(vec.expected.phase);
        expect(framer.bytesConsumed.toString()).toBe(vec.expected.bytesConsumed);
        expect(framer.sawGhostsnpMagic).toBe(vec.expected.sawGhostsnpMagic);
        expect(Buffer.concat(vt).toString('base64')).toBe(vec.expected.vtBase64);
        expect(events).toEqual(vec.expected.events);
        expect(protocolViolation).toBe(vec.expected.protocolViolation);
      };

      runWithSizes(null);
      runWithSizes([1]);
      runWithSizes([3]);

      for (const part of vec.partitions) {
        runWithSizes(part);
      }

      // 20 random partitions per vector for partition-invariance coverage.
      for (let trial = 0; trial < 20; trial += 1) {
        const sizes: number[] = [];

        for (let k = 0; k < 16; k += 1) {
          sizes.push((rand() % 11) + 1);
        }

        runWithSizes(sizes);
      }
    }
  });

  test('enforces real 65536-byte MAX_APC_BYTES cap only after auth and survives literal 0x1b 0x5f split across chunks', () => {
    const nonce = 9007199254740999n;
    const apcs: RexApcMessage[] = [];
    const vt: Buffer[] = [];
    const framer = new TerminalStreamFramer(nonce, {
      onVt: (chunk) => vt.push(Buffer.from(chunk)),
      onApc: (apc) => apcs.push(apc),
    });

    // Huge unauthenticated GHOSTSNP (> 65,536 bytes) starting with literal 0x1b 0x5f must NOT trip cap.
    const bigSnap = Buffer.alloc(MAX_APC_BYTES + 1024, 0x2a);

    bigSnap[0] = 0x1b;
    bigSnap[1] = 0x5f;
    bigSnap[MAX_APC_BYTES - 1] = 0x1b;
    bigSnap[MAX_APC_BYTES] = 0x5f;

    // Authenticated body exceeding 65,536 bytes trips cap, then immediately followed by valid resize.
    const overCapAuth = Buffer.from(`\x1b_rex1;${nonce};${'z'.repeat(MAX_APC_BYTES + 1)}`);
    const validResize = Buffer.from(
      `\x1b_rex1;${nonce};{"type":"resize","cols":132,"rows":43}\x1b\\`
    );

    // Exact 65,536-byte live authenticated APC succeeds.
    const tPrefix = '{"type":"theme","p":"';
    const tSuffix = '"}';
    const exactBody = `${tPrefix}${'q'.repeat(MAX_APC_BYTES - tPrefix.length - tSuffix.length)}${tSuffix}`;

    expect(Buffer.byteLength(exactBody, 'utf8')).toBe(MAX_APC_BYTES);
    const exactTheme = Buffer.from(`\x1b_rex1;${nonce};${exactBody}\x1b\\`);
    const liveTail = Buffer.from('ready');

    const full = Buffer.concat([
      Buffer.from('GHOSTSNP'),
      bigSnap,
      overCapAuth,
      validResize,
      exactTheme,
      liveTail,
    ]);

    // Split directly across the first 0x1b | 0x5f boundary and across the real marker.
    const splitPoints = [
      9, // splits bigSnap[0] (0x1b) | bigSnap[1] (0x5f)
      8 + MAX_APC_BYTES, // splits second 0x1b | 0x5f
      8 + bigSnap.length + overCapAuth.length + 4, // splits inside validResize prefix
      8 + bigSnap.length + overCapAuth.length + 14, // splits inside validResize nonce
      full.length,
    ];
    let prev = 0;

    for (const end of splitPoints) {
      framer.push(full.subarray(prev, end));
      prev = end;
    }

    expect(framer.isLive).toBe(true);
    expect(framer.bytesConsumed).toBe(BigInt(full.length));
    expect(apcs).toHaveLength(2);
    expect(apcs[0]).toEqual({ type: 'resize', cols: 132, rows: 43 });
    expect(apcs[1]?.type).toBe('theme');
    expect(Buffer.concat(vt).toString('utf8')).toBe('ready');
  });

  test('RexTerminalStream backs off on 0x02 duplicate_stream and preserves framer + rotated nonce across RESUME', async () => {
    const dir = makeTempDir();
    const sockPath = join(dir, 'data.sock');
    const token1 = new Uint8Array(16).fill(1);
    const token2 = new Uint8Array(16).fill(2);
    const nonce1 = 111111n;
    const nonce2 = 222222n;
    let helloCount = 0;
    let resumeCount = 0;
    let resumeOffset = -1n;

    const server = await createMockUnixWsServer(sockPath, (conn) => {
      conn.onFrame((opcode, payload) => {
        if (opcode !== 0x2) {
          return;
        }

        const tag = payload[0]!;

        if (tag === 0x01) {
          helloCount += 1;

          // First two HELLO attempts get REJECT 0x02 duplicate_stream -> must back off and retry!
          if (helloCount <= 2) {
            conn.sendBinary(new Uint8Array([DATA_MSG_REJECT, 0x02]));

            return;
          }

          conn.sendBinary(makeWelcomeFrame(token1, 60_000, nonce1));
          // Send snapshot + resize + first half of a live APC split right across RESUME drop!
          conn.sendBinary(
            Buffer.from(
              `GHOSTSNP\x1b_rex1;${nonce1};{"type":"resize","cols":80,"rows":24}\x1b\\hi-\x1b_rex1;${nonce1};{"type":"child_`
            )
          );

          return;
        }

        if (tag === 0x02) {
          resumeCount += 1;
          resumeOffset = payload.readBigUInt64LE(17);
          // Rotate nonce across RESUME (Pin P1) and finish the split APC + emit another using nonce2.
          conn.sendBinary(makeWelcomeFrame(token2, 60_000, nonce2));
          conn.sendBinary(
            Buffer.from(
              `exited","exit_code":7}\x1b\\\x1b_rex1;${nonce2};{"type":"child_exited","exit_code":0}\x1b\\done`
            )
          );
        }
      });
    });

    const sleepLog: number[] = [];
    const vt: string[] = [];
    const apcs: RexApcMessage[] = [];
    let resumedFlag = false;
    const stream = new RexTerminalStream({
      unixPath: sockPath,
      autoResume: true,
      duplicateBackoffMs: [5, 10, 20, 40, 40],
      sleepFn: async (ms) => {
        sleepLog.push(ms);
        await Bun.sleep(1);
      },
      fetchTicket: async () => randomBytes(16).toString('base64url'),
      onVt: (chunk) => vt.push(Buffer.from(chunk).toString('utf8')),
      onApc: (apc) => apcs.push(apc),
      onResumed: () => {
        resumedFlag = true;
      },
    });

    try {
      await stream.start();
      await Bun.sleep(30);
      expect(helloCount).toBe(3);
      expect(sleepLog).toEqual([5, 10]);
      const bytesBeforeDrop = stream.bytesConsumed;

      stream.dropUnclean();
      await Bun.sleep(420);
      expect(resumeCount).toBe(1);
      expect(resumedFlag).toBe(true);
      expect(resumeOffset).toBe(bytesBeforeDrop);
      expect(apcs).toEqual([
        { type: 'resize', cols: 80, rows: 24 },
        { type: 'child_exited', exit_code: 7 },
        { type: 'child_exited', exit_code: 0 },
      ]);
      expect(vt.join('')).toBe('hi-done');
    } finally {
      stream.unsubscribe();
      server.close();
    }
  });
});

describe('Unit regressions: B2, B3, B6, B7, B11, B12, modes, errors, FitLedger, splice, presets', () => {
  test('B2: program_status reads canonical rec.msg and optional rec.title (plus legacy rec.message fallback)', () => {
    const res = normalizeProgramStatus(
      [
        {
          id: null,
          state: 'done',
          app: 'claude-code',
          title: 'Xcode Build',
          msg: 'Opened RexApp.xcodeproj with Bearer sk-ant-secret1234567890.',
          updated_at: '2026-12-08T18:00:00Z',
        },
      ],
      null
    );

    expect(res.title).toBe('Xcode Build');
    expect(res.message).toContain('Opened RexApp.xcodeproj');
    expect(res.message).not.toContain('sk-ant-secret1234567890');
    expect(res.records[0]?.title).toBe('Xcode Build');
    expect(res.records[0]?.message).toBe(res.message);

    // Title without msg preserves title and keeps message null.
    const titleOnly = normalizeProgramStatus(
      [{ id: null, state: 'working', app: 'codex', title: 'Indexing repo' }],
      null
    );

    expect(titleOnly.title).toBe('Indexing repo');
    expect(titleOnly.message).toBeNull();

    // Legacy rec.message fallback still works when rec.msg absent.
    const legacy = normalizeProgramStatus(
      [{ id: null, state: 'working', app: 'zsh', message: 'Legacy fixture text' }],
      null
    );

    expect(legacy.message).toBe('Legacy fixture text');
  });

  test('B3: parseProcessInfo parses rev-37 { exit_code, error } object and drives error state inference', () => {
    const failed = parseProcessInfo({
      last_exit: { exit_code: 1, error: 'exit status 1' },
      home: '/Users/dev',
    });

    expect(failed.lastExit).toBe(1);
    expect(failed.lastExitError).toBe('exit status 1');
    expect(normalizeProgramStatus([], failed).state).toBe('error');

    const signaled = parseProcessInfo({
      last_exit: { exit_code: -1, error: 'signal: killed' },
    });

    expect(signaled.lastExit).toBe(-1);
    expect(normalizeProgramStatus([], signaled).state).toBe('error');

    const ok = parseProcessInfo({ last_exit: { exit_code: 0 } });

    expect(ok.lastExit).toBe(0);
    expect(ok.lastExitError).toBeUndefined();
    expect(normalizeProgramStatus([], ok).state).toBe('idle');

    const running = parseProcessInfo({ last_exit: null });

    expect(running.lastExit).toBeNull();
    expect(normalizeProgramStatus([], running).state).toBe('idle');

    const legacyNum = parseProcessInfo({ last_exit: 2 });

    expect(legacyNum.lastExit).toBe(2);
  });

  test('B7: extractCreatedIds handles session.create initial_windows[0] plus new_window/new_split', () => {
    expect(
      extractCreatedIds({
        session_id: 'session:s1',
        initial_windows: [
          {
            window_id: 'window:w1',
            block_ids: ['block:b1', 'block:b2'],
            revision: 4_000_000_126,
          },
        ],
      })
    ).toEqual({
      sessionId: 'session:s1',
      windowId: 'window:w1',
      blockId: 'block:b1',
    });

    expect(
      extractCreatedIds({ window_id: 'window:w2', block_ids: ['block:b3'] }, 'session:s1')
    ).toEqual({
      sessionId: 'session:s1',
      windowId: 'window:w2',
      blockId: 'block:b3',
    });
  });

  test('B11: parses [x, y, w, h] arrays for layout.rect and layer.bounds and filters non-terminal ghost panes', () => {
    const termId = 'block:term-1';
    const floatId = 'block:term-float';
    const onboardId = 'block:onboard-1';
    const fsId = 'block:fs-1';
    const makeSummary = (id: string, title: string): BlockSummary => ({
      blockId: id,
      sessionId: 'session:1',
      windowId: 'window:1',
      sessionLabel: 'Main',
      windowLabel: 'W1',
      title,
      agent: 'claude',
      agentApp: 'claude-code',
      state: 'working',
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
      mode2004: true,
      cols: 120,
      rows: 40,
      ownerClientId: null,
      pinned: false,
      muted: false,
      unread: false,
      unreadCount: 0,
      updatedAt: '2026-12-08T18:00:00Z',
      prompt: null,
      elevatedChildStatus: false,
      flavor: 'com.superlogical.terminal.shell',
    });

    const lookup = new Map<string, BlockSummary>([
      [termId, makeSummary(termId, 'Shell')],
      [floatId, makeSummary(floatId, 'Float')],
    ]);

    const group = normalizeSessionGroup(
      {
        session_id: 'session:1',
        label: 'Main',
        revision: 4_000_000_126,
        active_window_id: 'window:1',
        windows: [
          {
            window_id: 'window:1',
            label: 'Mixed',
            focused_block_id: termId,
            layers: [
              {
                kind: 'tiled',
                bounds: [0, 0, 1, 1],
                layout: {
                  split: {
                    direction: 'horizontal',
                    ratio: 0.5,
                    before: { block_id: termId, rect: [0, 0, 0.35, 1] },
                    after: { block_id: onboardId, rect: [0.35, 0, 0.65, 1] },
                  },
                },
                blocks: [
                  { block_id: termId, flavor: 'com.superlogical.terminal.shell' },
                  { block_id: onboardId, flavor: 'com.superlogical.onboarding.onboarding' },
                  { block_id: fsId, flavor: 'com.superlogical.fs.fs' },
                ],
              },
              {
                kind: 'floating',
                bounds: [0.15, 0.2, 0.7, 0.6],
                layout: { block_id: floatId },
                blocks: [{ block_id: floatId, flavor: 'com.superlogical.terminal.shell' }],
              },
            ],
          },
          {
            window_id: 'window:2',
            label: 'Onboarding Only',
            focused_block_id: onboardId,
            layers: [
              {
                kind: 'tiled',
                bounds: [0, 0, 1, 1],
                layout: { block_id: onboardId, rect: [0, 0, 1, 1] },
                blocks: [{ block_id: onboardId, flavor: 'com.superlogical.onboarding.onboarding' }],
              },
            ],
          },
        ],
      },
      lookup
    );

    expect(group.revision).toBe(4_000_000_126);
    expect(group.windows[0]!.panes).toHaveLength(2);
    expect(group.windows[0]!.panes[0]).toMatchObject({
      blockId: termId,
      layer: 'tiled',
      x: 0,
      y: 0,
      w: 0.35,
      h: 1,
    });
    expect(group.windows[0]!.panes[1]).toMatchObject({
      blockId: floatId,
      layer: 'floating',
      x: 0.15,
      y: 0.2,
      w: 0.7,
      h: 0.6,
    });
    // Onboarding-only window must emit zero ghost panes and clear dangling focusedBlockId.
    expect(group.windows[1]!.panes).toEqual([]);
    expect(group.windows[1]!.focusedBlockId).toBeNull();
  });

  test('B12: updated 4 action names, rejects stale names, and selectMacAppClient reads client.info.* without targeting rex-bridge/rex-cockpit', () => {
    expect(ALLOWLISTED_ACTIONS).toHaveLength(14);

    for (const valid of ['client.tab.new', 'pane.zoom', 'pane.balance', 'client.scroll.bottom']) {
      expect(intersectLiveActions([valid]).map((a) => a.name)).toEqual([valid]);
    }

    for (const stale of [
      'session.new_window',
      'pane.zoom.toggle',
      'pane.equalize',
      'pane.scroll.bottom',
    ]) {
      expect(() => assertAllowedAction(stale, { blockId: 'block:1' })).toThrow(BridgeError);
    }

    const clients = [
      {
        client_id: 'client:bridge-self',
        info: { kind: 'app', platform: 'other', name: 'rex-bridge', version: '0.1.0' },
      },
      {
        client_id: 'client:bridge-other',
        info: { kind: 'app', platform: 'macos', name: 'rex-bridge', label: 'secondary' },
      },
      {
        client_id: 'client:unnamed',
        info: {},
      },
      {
        client_id: 'client:cockpit',
        info: { kind: 'app', platform: 'macos', name: 'rex-cockpit', label: 'cockpit' },
      },
      {
        client_id: 'client:headless',
        info: { kind: 'app', platform: 'other', name: 'automation-bot', label: 'bot' },
      },
      {
        client_id: 'client:rex-desktop',
        info: {
          kind: 'app',
          platform: 'macos',
          name: 'Rex',
          version: '1.0.1-snapshot.2336',
          label: 'my-mac',
        },
      },
    ];

    expect(selectMacAppClient(clients, 'client:bridge-self')).toEqual({
      clientId: 'client:rex-desktop',
      label: 'my-mac',
    });
    // Without Rex.app, must NOT fall back to rex-cockpit, rex-bridge, unnamed, or headless bot.
    expect(selectMacAppClient(clients.slice(0, 5), 'client:bridge-self')).toBeNull();
  });

  test('ANSI vs DEC private mode maps separate modes 4 (insert vs slow_scroll), 12 (SRM vs cursor blink), and 1 (Pin P6)', () => {
    const rawModes = [
      { name: 'insert', number: 4, ansi: true, set: true },
      { name: 'slow_scroll', number: 4, ansi: false, set: false },
      { name: 'send_receive', number: 12, ansi: true, set: false },
      { name: 'cursor_blink', number: 12, ansi: false, set: true },
      { name: 'guarded_area', number: 1, ansi: true, set: true },
      { name: 'cursor_keys', number: 1, ansi: false, set: false },
      { name: 'bracketed_paste', number: 2004, ansi: false, set: true },
      { name: 'alt_screen', number: 1049, ansi: false, set: true },
    ];
    const indexed = indexTerminalModes(rawModes);

    expect(indexed.ansiByNumber.get(4)).toBe(true);
    expect(indexed.decByNumber.get(4)).toBe(false);
    expect(indexed.ansiByNumber.get(12)).toBe(false);
    expect(indexed.decByNumber.get(12)).toBe(true);
    expect(indexed.ansiByNumber.get(1)).toBe(true);
    expect(indexed.decByNumber.get(1)).toBe(false);

    const parsed = parseModes({ screen: 'normal', modes: rawModes });

    expect(parsed.applicationCursor).toBe(false); // ANSI mode 1 must NOT pollute DEC ?1
    expect(parsed.bracketedPaste2004).toBe(true);
    expect(parsed.altScreen).toBe(true);
  });

  test('SEQUENTIAL_METHODS matches exact 28 rev-37 ordered methods and mapRexError covers all 12 codes', () => {
    expect(SEQUENTIAL_METHODS.size).toBe(28);
    expect(SEQUENTIAL_METHODS.has('focus_history.reverse')).toBe(true);
    expect(SEQUENTIAL_METHODS.has('client.undo_close')).toBe(true);
    expect(SEQUENTIAL_METHODS.has('session.transfer_window')).toBe(true);

    // Unordered methods removed:
    for (const unordered of [
      'session.create',
      'session.destroy',
      'session.new_block',
      'session.resize_pane',
      'session.set_label',
      'session.set_window_label',
      'session.set_block_label',
    ]) {
      expect(SEQUENTIAL_METHODS.has(unordered)).toBe(false);
    }

    const cases: Array<[string, string, number]> = [
      ['bad_request', 'invalid_request', 400],
      ['not_supported', 'invalid_request', 400],
      ['revision_too_low', 'invalid_request', 400],
      ['refused', 'verb_not_allowed', 403],
      ['not_found', 'not_found', 404],
      ['method_not_found', 'not_found', 404],
      ['session_not_found', 'not_found', 404],
      ['conflict', 'conflict', 409],
      ['client_unavailable', 'conflict', 409],
      ['too_large', 'payload_too_large', 413],
      ['timeout', 'rex_unavailable', 504],
      ['internal', 'internal_error', 500],
    ];

    for (const [rexCode, bridgeCode, status] of cases) {
      let caught: BridgeError | null = null;

      try {
        mapRexError(new RexRpcError(rexCode, `err:${rexCode}`, status));
      } catch (e) {
        caught = e as BridgeError;
      }

      expect(caught).toBeInstanceOf(BridgeError);
      expect(caught?.code).toBe(bridgeCode as BridgeError['code']);
      expect(caught?.status).toBe(status);
      expect(caught?.details?.rexCode).toBe(rexCode);
    }
  });

  test('FitLedger owns on 0->1, resizes to newest, restores fallback on leave, disowns only on 1->0', () => {
    const ledger = new FitLedger();

    expect(ledger.enter('block:1', 'phone-a', { cols: 60, rows: 30 })).toEqual({
      shouldOwn: true,
      desiredSize: { cols: 60, rows: 30 },
    });
    expect(ledger.enter('block:1', 'phone-b', { cols: 48, rows: 24 })).toEqual({
      shouldOwn: false,
      desiredSize: { cols: 48, rows: 24 },
    });
    expect(ledger.count('block:1')).toBe(2);

    // Phone B leaves -> do NOT disown, restore Phone A's size.
    expect(ledger.leave('block:1', 'phone-b')).toEqual({
      shouldDisown: false,
      fallbackSize: { cols: 60, rows: 30 },
    });
    // Phone A leaves -> now empty, disown!
    expect(ledger.leave('block:1', 'phone-a')).toEqual({
      shouldDisown: true,
      fallbackSize: null,
    });
    expect(ledger.count('block:1')).toBe(0);
    // Double leave is a no-op.
    expect(ledger.leave('block:1', 'phone-a')).toEqual({
      shouldDisown: false,
      fallbackSize: null,
    });
  });

  test('§1.4 runFencedSplice halves lines on too_large, folds prefix events, drops <= c0, and falls back on busy stream', async () => {
    const requestedLines: number[] = [];
    let consumed = 100n;
    const held: HeldStreamItem[] = [
      { kind: 'vt', chunk: Buffer.from('stale-pre-c0'), offset: 80n },
      { kind: 'apc', apc: { type: 'resize', cols: 110, rows: 35 }, offset: 90n },
      { kind: 'apc', apc: { type: 'child_exited', exit_code: 42 }, offset: 100n },
      { kind: 'vt', chunk: Buffer.from('post-c0-a'), offset: 120n },
      { kind: 'apc', apc: { type: 'resize', cols: 112, rows: 36 }, offset: 130n },
    ];

    const res = await runFencedSplice({
      initialLines: 2000,
      fallbackCols: 80,
      fallbackRows: 24,
      fallbackOwner: null,
      getConsumed: () => consumed,
      getHeld: () => held,
      fetchFormat: async (lines) => {
        requestedLines.push(lines);

        if (lines > 500) {
          throw new RexRpcError('too_large', 'too big', 413);
        }

        return { content: 'line1\nline2' };
      },
      fetchModes: async () => ({
        screen: 'normal',
        modes: [{ number: 2004, ansi: false, set: true }],
      }),
      fetchSize: async () => ({ columns: 100, rows: 30, owner: 'client:mac' }),
      timings: { quietMs: 0, retryWaitMs: 0 },
    });

    expect(requestedLines).toEqual([2000, 1000, 500]);
    expect(res.fidelity).toBe('exact');
    expect(res.attempts).toBe(1);
    expect(res.cols).toBe(110);
    expect(res.rows).toBe(35);
    expect(res.foldedExit).toEqual({ code: 42 });
    expect(res.tail).toHaveLength(2);
    expect(res.tail[0]).toMatchObject({ kind: 'vt', offset: 120n });
    expect(res.tail[1]).toMatchObject({ kind: 'apc', offset: 130n });

    // Busy stream (consumed bumps on every attempt) -> retries 4 times and returns approximate_busy.
    let busyConsumed = 10n;
    const busy = await runFencedSplice({
      initialLines: 200,
      fallbackCols: 80,
      fallbackRows: 24,
      fallbackOwner: null,
      getConsumed: () => busyConsumed,
      getHeld: () => [],
      fetchFormat: async () => {
        busyConsumed += 5n;

        return { content: 'busy' };
      },
      fetchModes: async () => ({ screen: 'normal', modes: [] }),
      fetchSize: async () => ({ columns: 80, rows: 24 }),
      timings: { maxAttempts: 4, quietMs: 0, retryWaitMs: 0 },
    });

    expect(busy.attempts).toBe(4);
    expect(busy.fidelity).toBe('approximate_busy');
  });

  test('presets.ts resolves fixed login-shell initial_input and validates cwd and size', () => {
    const dir = makeTempDir();
    const file = join(dir, 'not-a-dir.txt');

    writeFileSync(file, 'x');

    expect(presetToTerminalOptions('claude')).toEqual({
      login: true,
      initial_input: 'claude\n',
    });
    expect(presetToTerminalOptions('codex')?.initial_input).toBe('codex\n');
    expect(presetToTerminalOptions('agy')?.initial_input).toBe('agy\n');
    expect(presetToTerminalOptions('shell')).toBeUndefined();

    expect(validateLaunchCwd(dir)).toBe(dir);
    expect(() => validateLaunchCwd('relative/path')).toThrow(BridgeError);
    expect(() => validateLaunchCwd(join(dir, 'missing-dir'))).toThrow(BridgeError);
    expect(() => validateLaunchCwd(file)).toThrow(BridgeError);

    expect(validateLaunchSize({ cols: 100, rows: 32 })).toEqual({ columns: 100, rows: 32 });
    expect(() => validateLaunchSize({ cols: 5, rows: 32 })).toThrow(BridgeError);

    expect(
      buildPresetLaunchOptions({ preset: 'claude', cwd: dir, size: { cols: 90, rows: 28 } })
    ).toEqual({
      login: true,
      initial_input: 'claude\n',
      cwd: dir,
      size: { columns: 90, rows: 28 },
    });
    expect(validateLaunchCwd('~')).toBe(process.env.HOME);
    expect(() => validateLaunchCwd('~', { skipStat: true })).toThrow(BridgeError);

    // M6: prototype properties must not pass preset check; skipCwdStat still trims and requires absolute cwd.
    for (const protoKey of ['constructor', 'toString', '__proto__', 'hasOwnProperty']) {
      expect(() => presetToTerminalOptions(protoKey as any)).toThrow(BridgeError);
    }

    expect(() => buildPresetLaunchOptions({ cwd: 'relative/path', skipCwdStat: true })).toThrow(
      BridgeError
    );
    expect(
      buildPresetLaunchOptions({ cwd: '  /nonexistent/abs/path  ', skipCwdStat: true })
    ).toEqual({ cwd: '/nonexistent/abs/path' });
    expect(buildPresetLaunchOptions({ cwd: '   ', skipCwdStat: true })).toBeUndefined();
  });

  test('routes-lifecycle H2/M1/M6: exact Content-Type, chunked body cap, handleCreateAndClose gating, and create label validation', async () => {
    const calls: string[] = [];
    const stubEngine = {
      createSession: async (req: { label?: string }) => {
        calls.push(`createSession:${req.label ?? ''}`);

        return { ok: true as const, sessionId: 's1', windowId: 'w1', blockId: 'b1' };
      },
      createWindow: async (sid: string, req: { label?: string }) => {
        calls.push(`createWindow:${sid}:${req.label ?? ''}`);

        return { ok: true as const, sessionId: sid, windowId: 'w2', blockId: 'b2' };
      },
      splitBlock: async () => {
        calls.push('splitBlock');

        return { ok: true as const, sessionId: 's1', windowId: 'w1', blockId: 'b3' };
      },
      renameSession: async (sid: string, label: string) => {
        calls.push(`renameSession:${sid}:${label}`);

        return { ok: true as const, sessionId: sid, label };
      },
      renameWindow: async (wid: string, label: string) => {
        calls.push(`renameWindow:${wid}:${label}`);

        return { ok: true as const, sessionId: 's1', windowId: wid, label };
      },
      renameBlock: async (bid: string, label: string) => {
        calls.push(`renameBlock:${bid}:${label}`);

        return { ok: true as const, blockId: bid, label };
      },
      focusSession: async (sid: string) => {
        calls.push(`focusSession:${sid}`);

        return { ok: true as const, sessionId: sid, windowId: 'w1', blockId: 'b1' };
      },
      focusWindow: async (wid: string) => {
        calls.push(`focusWindow:${wid}`);

        return { ok: true as const, sessionId: 's1', windowId: wid };
      },
      focusBlock: async (bid: string) => {
        calls.push(`focusBlock:${bid}`);

        return { ok: true as const, sessionId: 's1', blockId: bid };
      },
      destroySession: async (sid: string) => {
        calls.push(`destroySession:${sid}`);

        return { ok: true as const, sessionId: sid, undoableForSecs: 30 };
      },
      closeWindow: async (wid: string) => {
        calls.push(`closeWindow:${wid}`);

        return { ok: true as const, sessionId: 's1', windowId: wid, undoableForSecs: 30 };
      },
      closeBlock: async (bid: string) => {
        calls.push(`closeBlock:${bid}`);

        return { ok: true as const, blockId: bid, emptySessionRemaining: false };
      },
      undoClose: async () => {
        calls.push('undoClose');

        return { ok: true as const, restored: {} };
      },
    };

    // M1: handleCreateAndClose: false gates destroySession and both window close routes.
    for (const gatedPath of [
      '/api/sessions',
      '/api/sessions/s1/destroy',
      '/api/sessions/s1/windows',
      '/api/sessions/s1/windows/w1/close',
      '/api/windows/w1/close',
      '/api/blocks/b1/split',
      '/api/blocks/b1/close',
    ]) {
      const resp = await tryHandleLifecycleRoute(
        new Request(`http://127.0.0.1${gatedPath}`, { method: 'POST' }),
        gatedPath,
        stubEngine,
        { handleCreateAndClose: false }
      );

      expect(resp).toBeNull();
    }

    expect(calls).toEqual([]);

    // Non-gated rename/focus routes still succeed with handleCreateAndClose: false.
    const focusRes = await tryHandleLifecycleRoute(
      new Request('http://127.0.0.1/api/windows/w1/focus', { method: 'POST' }),
      '/api/windows/w1/focus',
      stubEngine,
      { handleCreateAndClose: false }
    );

    expect(focusRes?.status).toBe(200);
    expect(calls).toEqual(['focusWindow:w1']);

    // H2: reject CORS-simple Content-Type spoofing (text/plain;application/json).
    await expect(
      tryHandleLifecycleRoute(
        new Request('http://127.0.0.1/api/sessions', {
          method: 'POST',
          headers: { 'content-type': 'text/plain;application/json' },
          body: '{"preset":"shell"}',
        }),
        '/api/sessions',
        stubEngine
      )
    ).rejects.toMatchObject({ code: 'invalid_request', status: 400 });

    // H2: streaming/chunked body exceeding MAX_LIFECYCLE_BODY_BYTES stops reading early.
    let pulledChunks = 0;
    let canceled = false;
    const hugeStream = new ReadableStream<Uint8Array>({
      pull(controller) {
        pulledChunks += 1;

        if (pulledChunks > 200) {
          controller.close();

          return;
        }

        controller.enqueue(new Uint8Array(8 * 1024).fill(0x61));
      },
      cancel() {
        canceled = true;
      },
    });

    await expect(
      tryHandleLifecycleRoute(
        new Request('http://127.0.0.1/api/sessions', {
          method: 'POST',
          headers: { 'content-type': 'application/json' },
          body: hugeStream,
        }),
        '/api/sessions',
        stubEngine
      )
    ).rejects.toMatchObject({ code: 'payload_too_large', status: 413 });

    expect(canceled).toBe(true);
    expect(pulledChunks).toBeLessThanOrEqual(12);

    // M6: optional label validation on createSession and createWindow.
    for (const createPath of ['/api/sessions', '/api/sessions/s1/windows']) {
      for (const badLabel of [
        'a'.repeat(129),
        'bad\x00null',
        'bad\nnewline',
        'bad\x1besc',
        'bad\x7fdel',
      ]) {
        await expect(
          tryHandleLifecycleRoute(
            new Request(`http://127.0.0.1${createPath}`, {
              method: 'POST',
              headers: { 'content-type': 'application/json; charset=utf-8' },
              body: JSON.stringify({ label: badLabel }),
            }),
            createPath,
            stubEngine
          )
        ).rejects.toMatchObject({ code: 'invalid_request', status: 400 });
      }
    }

    const okCreate = await tryHandleLifecycleRoute(
      new Request('http://127.0.0.1/api/sessions', {
        method: 'POST',
        headers: { 'content-type': 'application/json; charset=utf-8' },
        body: JSON.stringify({ label: `  ${'z'.repeat(128)}  ` }),
      }),
      '/api/sessions',
      stubEngine
    );

    expect(okCreate?.status).toBe(200);
    expect(calls[calls.length - 1]).toBe(`createSession:${'z'.repeat(128)}`);
  });
});

describe('End-to-end mock Unix socket: B1, B4, B5, B6, B7, B8, B9, splice order, FitLedger, replies, lifecycle', () => {
  test('hello sends api_min_revision, rejects wrong welcome.protocol, guards maxMessageBytes, resets lastAppliedSeq on reconnect, and drops on seq gap', async () => {
    const hello = JSON.parse(buildHelloFrame({ clientName: 'rex-bridge', clientVersion: '0.1.0' }));

    expect(hello.api_revision).toBe(37);
    expect(hello.api_min_revision).toBe(16);
    expect(Buffer.byteLength(JSON.stringify(hello), 'utf8')).toBeLessThan(512);

    const dir = makeTempDir();
    const badSock = join(dir, 'bad.sock');
    const badServer = await createMockUnixWsServer(badSock, (conn) => {
      conn.onFrame((op) => {
        if (op === 0x1) {
          conn.sendText(
            JSON.stringify({
              type: 'welcome',
              protocol: 'wrong.proto.v9',
              api_revision: 37,
              client: { id: 'client:bad' },
            })
          );
        }
      });
    });

    const badClient = new RexClient({
      unixPath: badSock,
      autoReconnect: false,
      keepaliveIntervalMs: 0,
    });

    try {
      await expect(badClient.connect()).rejects.toThrow(/Unexpected Rex control protocol/);
      expect(badClient.wireMismatchCount).toBe(1);
    } finally {
      badClient.close();
      badServer.close();
    }

    // Now test B5 (lastAppliedSeq reset on reconnect), maxMessageBytes guard, B6 creation payloads, and seq gap.
    const sock = join(dir, 'ctrl.sock');
    let connNum = 0;
    let activeConn: MockWsConn | null = null;
    const seenHellos: Array<Record<string, unknown>> = [];
    const seenRequests: Array<{ method: string; payload: Record<string, unknown> }> = [];

    const server = await createMockUnixWsServer(sock, (conn) => {
      connNum += 1;
      const myConn = connNum;

      activeConn = conn;
      conn.onFrame((op, payload) => {
        if (op !== 0x1) {
          return;
        }

        const msg = JSON.parse(payload.toString('utf8')) as Record<string, unknown>;

        if (msg.type === 'hello') {
          seenHellos.push(msg);

          if (myConn === 2) {
            // Simulate drop BEFORE welcome so previous reconnect_token MUST survive!
            conn.destroy();

            return;
          }

          conn.sendText(
            JSON.stringify({
              type: 'welcome',
              protocol: REX_CONTROL_SUBPROTOCOL,
              api_revision: 37,
              limits: { max_message_bytes: 512 },
              client: {
                id: 'client:c1',
                reconnect_token: myConn === 1 ? 'tok_v1' : 'tok_v2',
                resumed: myConn === 3,
              },
            })
          );

          return;
        }

        if (msg.type === 'request') {
          seenRequests.push({
            method: msg.method as string,
            payload: msg.payload as Record<string, unknown>,
          });
          conn.sendText(
            JSON.stringify({
              type: 'response',
              id: msg.id,
              seq: 0,
              payload: { ok: true },
            })
          );
        }
      });
    });

    const events: Array<{ seq: number; tag: string }> = [];
    const gaps: Array<{ expected: number; received: number }> = [];
    const client = new RexClient({
      unixPath: sock,
      autoReconnect: false,
      keepaliveIntervalMs: 0,
      onEvent: (ev) => events.push({ seq: ev.seq, tag: String(ev.payload.tag ?? '') }),
      onSeqGap: (g) => gaps.push(g),
    });

    try {
      await client.connect();
      activeConn!.sendText(JSON.stringify({ type: 'event', seq: 1, payload: { tag: 'c1-1' } }));
      activeConn!.sendText(JSON.stringify({ type: 'event', seq: 2, payload: { tag: 'c1-2' } }));
      await Bun.sleep(20);
      expect(client.currentSeq).toBe(2);

      // Oversized RPC rejected locally before sending (no socket drop!), including JSON-escaped expansion (Pin P7).
      await expect(client.rpc('test.huge', { blob: 'x'.repeat(600) })).rejects.toMatchObject({
        code: 'payload_too_large',
        status: 413,
      });
      // 100 raw ESC bytes expand to 600 bytes (`\u001b` * 100) after JSON escaping -> exceeds 512 limit!
      await expect(
        client.terminalWrite('session:1', 'block:1', '\x1b'.repeat(100))
      ).rejects.toMatchObject({
        code: 'payload_too_large',
        status: 413,
      });
      expect(client.connected).toBe(true);

      // Pin P3: downgradeBlockOwnership executes disown_block then own_block(request) with explicit block_ids.
      const beforeDowngrade = seenRequests.length;

      await client.downgradeBlockOwnership('session:1', 'block:1');
      expect(seenRequests.slice(beforeDowngrade)).toEqual([
        {
          method: 'session.disown_block',
          payload: { session_id: 'session:1', block_ids: ['block:1'] },
        },
        {
          method: 'session.own_block',
          payload: { session_id: 'session:1', block_ids: ['block:1'], mode: 'request' },
        },
      ]);

      // Invariant O1: empty blockId rejected.
      await expect(client.ownBlock('session:1', '')).rejects.toMatchObject({
        code: 'invalid_request',
      });
      await expect(client.disownBlock('session:1', '')).rejects.toMatchObject({
        code: 'invalid_request',
      });

      // B6: all 5 creation RPCs send cwd/options inside options (NOT top-level cwd) and validate idempotency_key <= 128 B.
      await client.sessionCreate({
        label: 's',
        cwd: '/tmp',
        options: { login: true, initial_input: 'claude\n' },
        idempotencyKey: 'idem-create',
      });
      await client.sessionNewWindow({
        sessionId: 'session:1',
        cwd: '/tmp',
        idempotencyKey: 'idem-win',
      });
      await client.sessionNewSplit({
        sessionId: 'session:1',
        anchorId: 'block:1',
        direction: 'right',
        cwd: '/tmp',
        idempotencyKey: 'idem-split',
      });
      await client.sessionNewBlock({
        sessionId: 'session:1',
        cwd: '/tmp',
        idempotencyKey: 'idem-block',
      });
      await client.sessionNewLayer({
        sessionId: 'session:1',
        bounds: [0.1, 0.1, 0.8, 0.8],
        cwd: '/tmp',
        idempotencyKey: 'idem-layer',
      });
      expect(() => client.sessionCreate({ idempotencyKey: 'k'.repeat(129) })).toThrow(BridgeError);

      const createReq = seenRequests.find((r) => r.method === 'session.create')!.payload;
      const createBlock = ((createReq.initial_windows as any[])[0].layout as any).block;

      expect(createBlock.cwd).toBeUndefined();
      expect(createBlock.options).toEqual({
        cwd: '/tmp',
        login: true,
        initial_input: 'claude\n',
      });
      expect(createReq.idempotency_key).toBe('idem-create');
      expect(
        (seenRequests.find((r) => r.method === 'session.new_window')!.payload.layout as any).block
          .cwd
      ).toBeUndefined();
      expect(
        (seenRequests.find((r) => r.method === 'session.new_window')!.payload.layout as any).block
          .options.cwd
      ).toBe('/tmp');
      expect(
        (seenRequests.find((r) => r.method === 'session.new_split')!.payload.layout as any).block
          .options.cwd
      ).toBe('/tmp');
      expect(seenRequests.find((r) => r.method === 'session.new_block')!.payload.options).toEqual({
        cwd: '/tmp',
      });
      expect(seenRequests.find((r) => r.method === 'session.new_layer')!.payload.bounds).toEqual([
        0.1, 0.1, 0.8, 0.8,
      ]);

      // Drop for resume -> conn #2 drops before welcome -> conn #3 MUST still present tok_v1!
      client.dropForResume();
      await expect(client.connect()).rejects.toThrow();
      const w3 = await client.connect();

      expect(w3.client?.resumed).toBe(true);
      expect(seenHellos[2]?.reconnect_token).toBe('tok_v1');
      // B5: seq reset to 0 on reconnect, so seq=1 on conn #3 is NOT dropped!
      expect(client.currentSeq).toBe(0);
      activeConn!.sendText(JSON.stringify({ type: 'event', seq: 1, payload: { tag: 'c3-1' } }));
      await Bun.sleep(20);
      expect(events).toEqual([
        { seq: 1, tag: 'c1-1' },
        { seq: 2, tag: 'c1-2' },
        { seq: 1, tag: 'c3-1' },
      ]);

      // Seq gap (1 -> 5) triggers mismatch, clears reconnect token, and closes socket!
      activeConn!.sendText(JSON.stringify({ type: 'event', seq: 5, payload: { tag: 'gap' } }));
      await Bun.sleep(20);
      expect(gaps).toEqual([{ expected: 2, received: 5 }]);
      expect(client.connected).toBe(false);
      expect(client.wireMismatchCount).toBe(1);

      // Next connect has NO reconnect_token (forces fresh bootstrap after seq gap).
      await client.connect();
      expect(seenHellos[3]?.reconnect_token).toBeUndefined();
    } finally {
      client.close();
      server.close();
    }
  });

  test('LiveBridgeEngine: B8 single bootstrap, B1 64-bit session_view_changed, B4 session_created attach, B7 createSession attach, B9 exit_code, §1.4 splice order, FitLedger, client.reply, lifecycle routes', async () => {
    const dir = makeTempDir();
    const stateDir = join(dir, 'state');
    const launchCwd = makeTempDir('rex-cwd-');
    const sockPath = join(dir, 'rex.sock');

    const rpcLog: Array<{ method: string; payload: Record<string, unknown> }> = [];
    let controlConn: MockWsConn | null = null;
    let bootstrapCount = 0;
    let undoAvailable = true;
    const views = new Map<string, Record<string, unknown>>([
      [
        'session:main',
        {
          session_id: 'session:main',
          label: 'zsh-drop-vim-mode',
          revision: 4_000_000_107,
          active_window_id: 'window:w1',
          windows: [
            {
              window_id: 'window:w1',
              label: 'Main',
              focused_block_id: 'block:b1',
              layers: [
                {
                  kind: 'tiled',
                  bounds: [0, 0, 1, 1],
                  layout: { block_id: 'block:b1', rect: [0, 0, 1, 1] },
                  blocks: [
                    {
                      block_id: 'block:b1',
                      flavor: 'com.superlogical.terminal.shell',
                      label: 'b1',
                    },
                    { block_id: 'block:onb', flavor: 'com.superlogical.onboarding.onboarding' },
                  ],
                },
              ],
            },
          ],
        },
      ],
    ]);

    const nonce = 555555555n;
    const server = await createMockUnixWsServer(sockPath, (conn) => {
      if (conn.path === '/api/data') {
        conn.onFrame((op, payload) => {
          if (op === 0x2 && payload[0] === 0x01) {
            conn.sendBinary(makeWelcomeFrame(new Uint8Array(16).fill(9), 60_000, nonce));
            conn.sendBinary(
              Buffer.from(
                `GHOSTSNP\x1b_garbage\x1b_rex1;${nonce};{"type":"resize","cols":90,"rows":30}\x1b\\pre-c0`
              )
            );
            setTimeout(() => {
              conn.sendBinary(
                Buffer.from(
                  `\x1b_rex1;${nonce};{"type":"child_exited","exit_code":137}\x1b\\live-after`
                )
              );
            }, 60);
          }
        });

        return;
      }

      controlConn = conn;
      conn.onFrame((op, payload) => {
        if (op !== 0x1) {
          return;
        }

        const msg = JSON.parse(payload.toString('utf8')) as Record<string, unknown>;

        if (msg.type === 'hello') {
          conn.sendText(
            JSON.stringify({
              type: 'welcome',
              protocol: REX_CONTROL_SUBPROTOCOL,
              api_revision: 37,
              api_server_revision: 37,
              client: { id: 'client:bridge', reconnect_token: 'tok_eng' },
            })
          );

          return;
        }

        if (msg.type !== 'request') {
          return;
        }

        const id = msg.id as string;
        const method = msg.method as string;
        const p = (msg.payload as Record<string, unknown>) ?? {};

        rpcLog.push({ method, payload: p });

        const reply = (out: unknown, seq = 0) =>
          conn.sendText(JSON.stringify({ type: 'response', id, seq, payload: out }));
        const replyErr = (code: string, message: string, status: number) =>
          conn.sendText(JSON.stringify({ type: 'response', id, error: { code, message, status } }));

        switch (method) {
          case 'server.version':
            reply({ version: '1.0.2-preview.2' });

            return;
          case 'session.bootstrap':
            bootstrapCount += 1;
            reply({
              client_id: 'client:bridge',
              server_status: { host_id: 'host:test', version: '1.0.2-preview.2' },
              selected_session: views.get('session:main'),
            });

            return;

          case 'session.view': {
            const v = views.get(String(p.session_id));

            if (v) {
              reply(v);
            } else {
              replyErr('session_not_found', 'missing', 404);
            }

            return;
          }

          case 'session.attach': {
            const v = views.get(String(p.session_id));

            reply(v ? { view: v } : {});

            return;
          }

          case 'session.create': {
            const newView = {
              session_id: 'session:created',
              label: p.label ?? 'created',
              revision: 1,
              active_window_id: 'window:cw1',
              windows: [
                {
                  window_id: 'window:cw1',
                  label: 'W1',
                  focused_block_id: 'block:cb1',
                  layers: [
                    {
                      kind: 'tiled',
                      bounds: [0, 0, 1, 1],
                      layout: { block_id: 'block:cb1', rect: [0, 0, 1, 1] },
                      blocks: [
                        { block_id: 'block:cb1', flavor: 'com.superlogical.terminal.shell' },
                      ],
                    },
                  ],
                },
              ],
            };

            views.set('session:created', newView);
            reply({
              session_id: 'session:created',
              initial_windows: [{ window_id: 'window:cw1', block_ids: ['block:cb1'], revision: 1 }],
            });

            return;
          }

          case 'data.connect':
            reply({ ticket: randomBytes(16).toString('base64url'), expires_in_ms: 60_000 });

            return;
          case 'client.list':
            reply({
              clients: [
                {
                  client_id: 'client:bridge',
                  info: { kind: 'app', platform: 'other', name: 'rex-bridge' },
                },
                {
                  client_id: 'client:cockpit',
                  info: { kind: 'app', platform: 'macos', name: 'rex-cockpit' },
                },
                {
                  client_id: 'client:mac',
                  info: { kind: 'app', platform: 'macos', name: 'Rex', label: 'my-mac' },
                },
              ],
            });

            return;
          case 'client.inspect':
            reply({ actions: ['pane.zoom', 'client.tab.new', 'pane.balance'] });

            return;
          case 'client.undo_close':
            if (undoAvailable) {
              undoAvailable = false;
              reply({ restored: true });
            } else {
              replyErr('not_found', 'undo stack empty', 404);
            }

            return;
          case 'com.superlogical.terminal.process':
            reply({
              last_exit: { exit_code: 0 },
              home: launchCwd,
              foreground: { pid: 100, name: 'zsh', argv0: '-zsh', cwd: launchCwd },
            });

            return;
          case 'com.superlogical.terminal.program_status':
            reply({
              records: [
                {
                  id: null,
                  state: 'done',
                  app: 'claude-code',
                  title: 'Spec',
                  msg: 'Opened RexApp.xcodeproj in Xcode 27.',
                  owner: { pid: 100, name: 'zsh' },
                },
              ],
            });

            return;
          case 'com.superlogical.terminal.ports':
            reply({ ports: [], processes: [] });

            return;
          case 'com.superlogical.terminal.modes':
            reply({ screen: 'normal', modes: [{ number: 2004, ansi: false, set: true }] });

            return;
          case 'com.superlogical.terminal.size':
            reply({ columns: 90, rows: 30, owner: 'client:mac' });

            return;
          case 'com.superlogical.terminal.title':
            reply({ title: 'shell' });

            return;
          case 'com.superlogical.terminal.format':
            reply({ content: 'seed-screen-vt' });

            return;
          default:
            reply({ ok: true });

            return;
        }
      });
    });

    const config = parseConfig([
      '--rex-unix',
      sockPath,
      '--state-dir',
      stateDir,
      '--bosun-url',
      'http://127.0.0.1:1',
    ]);
    const engine = new LiveBridgeEngine(config, {
      keepaliveIntervalMs: 0,
      spliceTimings: { quietMs: 5, retryWaitMs: 20 },
    });

    try {
      await engine.start();

      // B8: EXACTLY ONE session.bootstrap on cold start!
      expect(bootstrapCount).toBe(1);

      // B2 + B11: lastWords populated from rec.msg; onboarding ghost pane filtered out!
      const state0 = engine.getState();

      expect(state0.blocks).toHaveLength(1);
      expect(state0.blocks[0]?.lastWords).toBe('Opened RexApp.xcodeproj in Xcode 27.');
      expect(state0.sessions[0]?.windows[0]?.panes).toHaveLength(1);

      // Health exposes additive wireMismatchCount + capabilities.
      const health = await engine.getHealth();

      expect(health.wireMismatchCount).toBe(0);
      expect(health.capabilities).toEqual([...BRIDGE_CORE_CAPABILITIES]);

      // B12: live action catalog + clientLabel from client.info.label + live intersection validation on perform.
      const actions = await engine.getActions();

      expect(actions.clientId).toBe('client:mac');
      expect(actions.clientLabel).toBe('my-mac');
      expect(actions.actions.map((a) => a.name)).toEqual([
        'client.tab.new',
        'pane.zoom',
        'pane.balance',
      ]);
      await expect(
        engine.performAction({ action: 'client.scroll.bottom', blockId: 'block:b1' })
      ).rejects.toMatchObject({ code: 'verb_not_allowed', status: 403 });

      // B1: session_view_changed with 64-bit revision > Int32.max refreshes session.view!
      views.set('session:main', {
        ...views.get('session:main')!,
        revision: 4_000_000_126,
        windows: [
          {
            ...(views.get('session:main')!.windows as any[])[0],
            focused_block_id: 'block:b1',
            label: 'Updated-126',
          },
        ],
      });
      controlConn!.sendText(
        JSON.stringify({
          type: 'event',
          seq: 1,
          payload: {
            type: 'session_event',
            payload: {
              session_id: 'session:main',
              event: { type: 'session_view_changed', payload: { revision: 4_000_000_126 } },
            },
          },
        })
      );
      await Bun.sleep(40);
      expect(engine.getState().sessions[0]?.revision).toBe(4_000_000_126);
      expect(engine.getState().sessions[0]?.windows[0]?.label).toBe('Updated-126');

      // B4: session_created with { session: { session_id, label } } attaches + adds session live!
      views.set('session:ext', {
        session_id: 'session:ext',
        label: 'external',
        revision: 2,
        active_window_id: 'window:ew1',
        windows: [],
      });
      controlConn!.sendText(
        JSON.stringify({
          type: 'event',
          seq: 2,
          payload: {
            type: 'session_created',
            payload: { session: { session_id: 'session:ext', label: 'external' } },
          },
        })
      );
      await Bun.sleep(40);
      expect(engine.getState().sessions.some((s) => s.sessionId === 'session:ext')).toBe(true);

      // client_prompt_requested -> replies not_supported via client.reply!
      controlConn!.sendText(
        JSON.stringify({
          type: 'event',
          seq: 3,
          payload: {
            type: 'client_prompt_requested',
            payload: { call_id: 'call-prompt-1', prompt: {}, timeout_ms: 5000 },
          },
        })
      );
      // event_dropped -> refreshes session.view when session_id present.
      views.set('session:main', {
        ...views.get('session:main')!,
        revision: 4_000_000_127,
      });
      controlConn!.sendText(
        JSON.stringify({
          type: 'event',
          seq: 4,
          payload: {
            type: 'event_dropped',
            payload: {
              event_type: 'session_view_changed',
              session_id: 'session:main',
              size: 2_000_000,
            },
          },
        })
      );
      await Bun.sleep(40);
      const promptReply = rpcLog.find((r) => r.method === 'client.reply');

      expect(promptReply?.payload).toEqual({
        call_id: 'call-prompt-1',
        error: {
          code: 'not_supported',
          message: 'rex-bridge does not handle client_prompt_requested.',
        },
      });
      expect(engine.getState().sessions.find((s) => s.sessionId === 'session:main')?.revision).toBe(
        4_000_000_127
      );

      // B7 + §5.6: createSession extracts initial_windows[0], calls session.attach, passes preset initial_input inside options!
      const created = await engine.createSession({
        label: 'agents',
        cwd: launchCwd,
        preset: 'claude',
        idempotencyKey: 'idem-s-1',
        size: { cols: 100, rows: 30 },
      });

      expect(created).toEqual({
        ok: true,
        sessionId: 'session:created',
        windowId: 'window:cw1',
        blockId: 'block:cb1',
      });
      // Replay with same idempotencyKey returns replayed: true without duplicate session.create.
      const replayed = await engine.createSession({
        label: 'agents',
        cwd: launchCwd,
        preset: 'claude',
        idempotencyKey: 'idem-s-1',
        size: { cols: 100, rows: 30 },
      });

      expect(replayed.replayed).toBe(true);
      expect(
        rpcLog.some(
          (r) => r.method === 'session.attach' && r.payload.session_id === 'session:created'
        )
      ).toBe(true);

      // §1.4 Splice ordering + FitLedger + B9 exit_code over live data stream!
      const markIdx = rpcLog.length;
      const readySeeds: string[] = [];
      const liveData: string[] = [];
      const metas: Array<Record<string, unknown>> = [];

      const unsubA = await engine.subscribeTerminal(
        'block:b1',
        { mode: 'fit', cols: 72, rows: 28 },
        {
          onReady: (_info, bytes) => readySeeds.push(Buffer.from(bytes).toString('utf8')),
          onData: (chunk) => liveData.push(Buffer.from(chunk).toString('utf8')),
          onMeta: (m) => metas.push(m as unknown as Record<string, unknown>),
          onError: () => {},
        }
      );

      const sliceA = rpcLog.slice(markIdx).map((r) => r.method);
      const resizeIdx = sliceA.indexOf('com.superlogical.terminal.resize');
      const ownIdx = sliceA.indexOf('session.own_block');
      const dataConnIdx = sliceA.indexOf('data.connect');
      const formatIdx = sliceA.indexOf('com.superlogical.terminal.format');

      // Invariant O2: resize precedes own_block; §1.4: data.connect precedes format!
      expect(resizeIdx).toBeGreaterThanOrEqual(0);
      expect(resizeIdx).toBeLessThan(ownIdx);
      expect(dataConnIdx).toBeGreaterThanOrEqual(0);
      expect(dataConnIdx).toBeLessThan(formatIdx);
      // Pin P5: terminal.format uses max_bytes + extra_* flags (extra_modes: false), no `lines` param.
      const fmtArgs = (rpcLog[markIdx + formatIdx]?.payload.args ?? {}) as Record<string, unknown>;

      expect(fmtArgs.lines).toBeUndefined();
      expect(fmtArgs.max_bytes).toBeLessThanOrEqual(983_040);
      expect(fmtArgs.extra_cursor).toBe(true);
      expect(fmtArgs.extra_scrolling_region).toBe(true);
      expect(fmtArgs.extra_style).toBe(true);
      expect(fmtArgs.extra_modes).toBe(false);
      expect(readySeeds).toEqual(['seed-screen-vt']);
      // pre-c0 bytes were dropped because they arrived before c0!
      expect(liveData.join('')).not.toContain('pre-c0');

      // Second fit subscriber does NOT emit a second own_block; releasing first does NOT emit disown_block!
      const unsubB = await engine.subscribeTerminal(
        'block:b1',
        { mode: 'fit', cols: 54, rows: 22 },
        {
          onReady: () => {},
          onData: () => {},
          onMeta: () => {},
          onError: () => {},
        }
      );

      await Bun.sleep(90);
      expect(metas.some((m) => (m.exited as any)?.code === 137)).toBe(true);
      expect(liveData.join('')).toContain('live-after');

      const ownCount = rpcLog.filter((r) => r.method === 'session.own_block').length;

      expect(ownCount).toBe(1);
      unsubA();
      await Bun.sleep(20);
      expect(rpcLog.filter((r) => r.method === 'session.disown_block')).toHaveLength(0);
      unsubB();
      await Bun.sleep(20);
      const disowns = rpcLog.filter((r) => r.method === 'session.disown_block');

      expect(disowns).toHaveLength(1);
      expect(disowns[0]?.payload.block_ids).toEqual(['block:b1']);

      // §5.6 routes-lifecycle.ts dispatch checks (including raw argv rejection & undo-close 409 nothing_to_undo).
      const post = (path: string, body?: unknown) =>
        tryHandleLifecycleRoute(
          new Request(`http://127.0.0.1${path}`, {
            method: 'POST',
            headers: body !== undefined ? { 'content-type': 'application/json' } : {},
            body: body !== undefined ? JSON.stringify(body) : '',
          }),
          path,
          engine
        );

      await expect(post('/api/sessions', { command: ['rm', '-rf', '/'] })).rejects.toMatchObject({
        code: 'invalid_request',
        status: 400,
      });

      const renamed = await post('/api/sessions/session:main/rename', { label: 'renamed-s' });

      expect(renamed?.status).toBe(200);
      expect(
        rpcLog.some(
          (r) =>
            r.method === 'session.set_label' &&
            r.payload.session_id === 'session:main' &&
            r.payload.label === 'renamed-s'
        )
      ).toBe(true);

      const focused = await post('/api/sessions/session:main/focus', {});

      expect(focused?.status).toBe(200);
      expect(rpcLog.some((r) => r.method === 'session.focus_block')).toBe(true);

      const winRename = await post('/api/windows/window:w1/rename', { label: 'TabA' });

      expect(winRename?.status).toBe(200);
      const blkRename = await post('/api/blocks/block:b1/rename', { label: 'PaneA' });

      expect(blkRename?.status).toBe(200);

      const destroyed = await post('/api/sessions/session:ext/destroy', { undoableForSecs: 45 });

      expect(destroyed?.status).toBe(200);
      expect(
        rpcLog.some(
          (r) =>
            r.method === 'session.destroy' &&
            r.payload.session_id === 'session:ext' &&
            r.payload.undoable_for_secs === 45
        )
      ).toBe(true);

      const undoOk = await post('/api/undo-close', {});

      expect(undoOk?.status).toBe(200);
      await expect(post('/api/undo-close', {})).rejects.toMatchObject({
        code: 'nothing_to_undo',
        status: 409,
      });
    } finally {
      await engine.stop();
      server.close();
    }
  });
});
