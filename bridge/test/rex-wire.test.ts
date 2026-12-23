import { afterEach, describe, expect, test } from 'bun:test';
import { createHash, randomBytes } from 'node:crypto';
import { mkdtempSync, rmSync } from 'node:fs';
import net from 'node:net';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { RexClient, buildHelloFrame } from '../src/rex-client.ts';
import {
  DATA_MSG_REJECT,
  DATA_MSG_WELCOME,
  RexDataStreamParser,
  RexTerminalStream,
  decodeBase64UrlTicket,
  decodeDataHandshake,
  encodeDataHello,
  encodeDataResume,
  type RexApcMessage,
} from '../src/rex-data.ts';

const WS_GUID = '258EAFA5-E914-47DA-95CA-C5AB0DC85B11';
const tempDirs: string[] = [];

function makeTempSock(name: string): string {
  const dir = mkdtempSync(join(tmpdir(), 'rex-ws-'));

  tempDirs.push(dir);

  return join(dir, name);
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
  } else {
    header = Buffer.alloc(4);
    header[0] = 0x80 | opcode;
    header[1] = 126;
    header.writeUInt16BE(payload.length, 2);
  }

  return Buffer.concat([header, payload]);
}

function createMockUnixWsServer(
  sockPath: string,
  onConn: (conn: {
    path: string;
    protocol: string;
    sendText: (t: string) => void;
    sendBinary: (b: Uint8Array) => void;
    sendRaw: (raw: Buffer) => void;
    destroy: () => void;
    onFrame: (cb: (opcode: number, payload: Buffer) => void) => void;
    onClose: (cb: () => void) => void;
  }) => void
): Promise<net.Server> {
  const server = net.createServer((socket) => {
    let upgraded = false;
    let buf = Buffer.alloc(0);
    let frameCb: ((opcode: number, payload: Buffer) => void) | null = null;
    let closeCb: (() => void) | null = null;

    socket.on('close', () => {
      closeCb?.();
    });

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
        const extLine = lines.find((l) => l.toLowerCase().startsWith('sec-websocket-extensions:'));

        expect(extLine).toBeUndefined(); // MUST be uncompressed!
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
          sendRaw: (raw) => socket.write(raw),
          destroy: () => socket.destroy(),
          onFrame: (cb) => {
            frameCb = cb;
            processWs();
          },
          onClose: (cb) => {
            closeCb = cb;
          },
        });

        return;
      }

      processWs();
    });
  });

  return new Promise((resolve) => {
    server.listen(sockPath, () => resolve(server));
  });
}

describe('rex.data.terminal.v1 binary wire & GHOSTSNP / APC parser', () => {
  test('encodes HELLO (17B), RESUME (25B), and decodes WELCOME (32B) / REJECT (2B)', () => {
    const rawTicket = randomBytes(16);
    const b64url = rawTicket.toString('base64url');

    expect(b64url.length).toBe(22);
    expect(decodeBase64UrlTicket(b64url)).toEqual(new Uint8Array(rawTicket));

    const hello = encodeDataHello(decodeBase64UrlTicket(b64url));

    expect(hello.byteLength).toBe(17);
    expect(hello[0]).toBe(0x01);

    const token = new Uint8Array(randomBytes(16));
    const resume = encodeDataResume(token, 123_456_789_012n);

    expect(resume.byteLength).toBe(25);
    expect(resume[0]).toBe(0x02);
    expect(new DataView(resume.buffer).getBigUint64(17, true)).toBe(123_456_789_012n);

    const welcomeBytes = makeWelcomeFrame(token, 60_000, 9876543210123456789n);
    const decoded = decodeDataHandshake(welcomeBytes);

    expect(decoded.kind).toBe('welcome');

    if (decoded.kind === 'welcome') {
      expect(decoded.welcome.resumeTtlMs).toBe(60_000);
      expect(decoded.welcome.channelNonce).toBe(9876543210123456789n);
      expect(decoded.welcome.reconnectToken).toEqual(token);
    }

    const rej = decodeDataHandshake(new Uint8Array([DATA_MSG_REJECT, 0x03]));

    expect(rej).toEqual({
      kind: 'reject',
      reject: { reasonCode: 0x03, reason: 'closed_or_undercount' },
    });
  });

  test('skips GHOSTSNP snapshot through initial resize APC, drops mismatched nonces, and counts every byte across split chunks', () => {
    const nonce = 1844674407370955161n;
    const vtChunks: string[] = [];
    const apcs: RexApcMessage[] = [];
    const dropped: string[] = [];

    const parser = new RexDataStreamParser(nonce, {
      onVt: (chunk) => vtChunks.push(Buffer.from(chunk).toString('utf8')),
      onApc: (apc) => apcs.push(apc),
      onDroppedApc: (reason) => dropped.push(reason),
    });

    const ghostHeader = Buffer.from('GHOSTSNP');
    const binarySnap = Buffer.from([0x01, 0x00, 0xff, 0x42, 0x1b, 0x41, 0xde, 0xad, 0xbe, 0xef]);
    const forgedResize = Buffer.from(
      `\x1b_rex1;999999;{"type":"resize","cols":10,"rows":10}\x1b\\`
    );
    const validResize = Buffer.from(
      `\x1b_rex1;${nonce.toString()};{"type":"resize","cols":120,"rows":40}\x1b\\`
    );
    const liveVt1 = Buffer.from('\x1b[32mhello\x1b[0m\n');
    const forgedLive = Buffer.from(
      `\x1b_rex1;${(nonce + 1n).toString()};{"type":"child_exited","exit_code":99}\x1b\\`
    );
    const badHexNonce = Buffer.from(`\x1b_rex1;0x123;{"type":"theme"}\x1b\\`);
    const validExit = Buffer.from(
      `\x1b_rex1;${nonce.toString()};{"type":"child_exited","exit_code":0}\x1b\\`
    );
    const liveVt2 = Buffer.from('soft-wrapped line without crlf');

    const full = Buffer.concat([
      ghostHeader,
      binarySnap,
      forgedResize,
      validResize,
      liveVt1,
      forgedLive,
      badHexNonce,
      validExit,
      liveVt2,
    ]);

    // Feed 3 bytes at a time to stress-test ESC _ and ESC \ splits across frame boundaries!
    for (let i = 0; i < full.length; i += 3) {
      parser.push(full.subarray(i, Math.min(full.length, i + 3)));
    }

    expect(parser.bytesConsumed).toBe(BigInt(full.length));
    expect(parser.isLive).toBe(true);
    expect(parser.sawGhostsnpMagic).toBe(true);
    expect(apcs).toEqual([
      { type: 'resize', cols: 120, rows: 40 },
      { type: 'child_exited', exit_code: 0 },
    ]);
    expect(dropped).toEqual(['nonce_mismatch', 'nonce_mismatch', 'invalid_nonce_format']);
    // Per §1.3, unauthenticated look-alikes in live phase pass through verbatim as VT data
    // without ever firing onApc, while forged resize during seeking is discarded.
    expect(vtChunks.join('')).toBe(
      `${liveVt1.toString('utf8')}${forgedLive.toString('utf8')}${badHexNonce.toString('utf8')}${liveVt2.toString('utf8')}`
    );
    expect(vtChunks.join('')).not.toContain('GHOSTSNP');
  });

  test('M7: seeking phase requires positive integer cols/rows on resize APC and stops immediately on seeking violation', () => {
    const nonce = 555111n;
    const badResizes = [
      '{"type":"resize"}',
      '{"type":"resize","cols":0,"rows":24}',
      '{"type":"resize","cols":80,"rows":-1}',
      '{"type":"resize","cols":80.5,"rows":24}',
      '{"type":"resize","cols":"80","rows":24}',
      '{"type":"theme","scheme":"dark"}',
    ];

    for (const badJson of badResizes) {
      const payload = Buffer.from(
        `GHOSTSNP\x1b_rex1;${nonce};${badJson}\x1b\\` +
          `\x1b_rex1;${nonce};{"type":"resize","cols":80,"rows":24}\x1b\\leaked-vt`
      );

      for (const step of [payload.length, 1]) {
        const vt: string[] = [];
        const apcs: RexApcMessage[] = [];
        const violations: string[] = [];
        const framer = new RexDataStreamParser(nonce, {
          onVt: (chunk) => vt.push(Buffer.from(chunk).toString('utf8')),
          onApc: (apc) => apcs.push(apc),
          onProtocolViolation: (reason) => violations.push(reason),
        });

        for (let i = 0; i < payload.length; i += step) {
          framer.push(payload.subarray(i, Math.min(payload.length, i + step)));
        }

        expect(framer.hasProtocolViolation).toBe(true);
        expect(framer.isLive).toBe(false);
        expect(violations).toHaveLength(1);
        expect(apcs).toEqual([]);
        expect(vt).toEqual([]);
        expect(framer.bytesConsumed).toBe(BigInt(payload.length));
      }
    }
  });
});

describe('RexClient & RexTerminalStream over Unix socket', () => {
  test('hello is <512B uncompressed, enforces sequential queue, seq reconciliation, and reconnect_token resume', async () => {
    const hello = buildHelloFrame({ clientName: 'rex-bridge', clientVersion: '0.1.0' });

    expect(Buffer.byteLength(hello, 'utf8')).toBeLessThan(512);

    const sockPath = makeTempSock('control.sock');
    const seenHellos: Array<Record<string, unknown>> = [];
    const seenRpcOrder: string[] = [];
    let viewRefetchedOnResume = false;
    let connCount = 0;

    const server = await createMockUnixWsServer(sockPath, (conn) => {
      connCount += 1;
      const myConn = connCount;

      conn.onFrame((opcode, payload) => {
        if (opcode !== 0x1) {
          return;
        }

        const msg = JSON.parse(payload.toString('utf8')) as Record<string, unknown>;

        if (msg.type === 'hello') {
          seenHellos.push(msg);
          expect(msg.api_revision).toBe(37);
          const resumed = msg.reconnect_token === 'tok_initial_secret';

          conn.sendText(
            JSON.stringify({
              type: 'welcome',
              protocol: 'rex.control.v1',
              api_revision: 37,
              api_server_revision: 37,
              limits: { max_message_bytes: 1048576 },
              client: {
                id: 'client:019af8a0-9999-7000-8000-000000000001',
                reconnect_token: resumed ? 'tok_rotated_secret' : 'tok_initial_secret',
                resumed,
              },
            })
          );

          return;
        }

        if (msg.type === 'request') {
          const id = msg.id as string;
          const method = msg.method as string;

          expect(typeof id).toBe('string');
          expect(id.length).toBeGreaterThan(0);
          seenRpcOrder.push(method);

          if (method === 'session.bootstrap') {
            // Send stale seq=4 event AND fresh seq=6 event before returning seq=5 bootstrap response.
            conn.sendText(JSON.stringify({ type: 'event', seq: 4, payload: { type: 'stale' } }));
            conn.sendText(JSON.stringify({ type: 'event', seq: 6, payload: { type: 'fresh' } }));
            conn.sendText(
              JSON.stringify({
                type: 'response',
                id,
                seq: 5,
                payload: {
                  selected_session: {
                    session_id: 'session:019af8a0-1',
                    label: 'demo',
                    revision: 10,
                    windows: [],
                  },
                },
              })
            );

            return;
          }

          if (method === 'session.focus_block') {
            setTimeout(() => {
              conn.sendText(
                JSON.stringify({ type: 'response', id, seq: 6, payload: { ok: true } })
              );
            }, 30);

            return;
          }

          if (method === 'session.view' && myConn === 2) {
            viewRefetchedOnResume = true;
            conn.sendText(
              JSON.stringify({
                type: 'response',
                id,
                seq: 7,
                payload: {
                  session_id: 'session:019af8a0-1',
                  label: 'demo',
                  revision: 11,
                  windows: [],
                },
              })
            );

            return;
          }

          conn.sendText(
            JSON.stringify({
              type: 'response',
              id,
              seq: 6,
              payload: { version: '1.0.2-preview.2' },
            })
          );
        }
      });
    });

    const receivedEvents: number[] = [];
    const client = new RexClient({
      unixPath: sockPath,
      autoReconnect: false,
      onEvent: (ev) => receivedEvents.push(ev.seq),
    });

    try {
      await client.connect();
      const { flushEvents } = await client.bootstrap({ eventScope: 'all' });

      flushEvents();
      expect(receivedEvents).toEqual([6]); // seq=4 dropped!
      expect(client.acceptSessionRevision('session:019af8a0-1', 10)).toBe(false);
      expect(client.acceptSessionRevision('session:019af8a0-1', 11)).toBe(true);

      // Sequential RPCs must not overlap on the wire.
      const orderLog: string[] = [];
      const p1 = client.rpc('session.focus_block', {}).then(() => orderLog.push('first'));
      const p2 = client.rpc('session.new_window', {}).then(() => orderLog.push('second'));

      await Promise.all([p1, p2]);
      expect(orderLog).toEqual(['first', 'second']);

      // Drop uncleanly and resume with reconnect_token -> re-fetches session.view.
      client.dropForResume();
      const welcome2 = await client.connect();

      expect(welcome2.client?.resumed).toBe(true);
      expect(seenHellos[1]?.reconnect_token).toBe('tok_initial_secret');
      await Bun.sleep(40);
      expect(viewRefetchedOnResume).toBe(true);
    } finally {
      client.close(1000);
      server.close();
    }
  });

  test('RexTerminalStream sends close 1000 only on explicit unsubscribe and resumes with exact byte count', async () => {
    const sockPath = makeTempSock('data.sock');
    const token = new Uint8Array(16).fill(7);
    const nonce = 424242n;
    const closeCodes: number[] = [];
    const seenTags: number[] = [];
    let resumeOffset = -1n;

    const server = await createMockUnixWsServer(sockPath, (conn) => {
      conn.onFrame((opcode, payload) => {
        if (opcode === 0x8 && payload.length >= 2) {
          closeCodes.push(payload.readUInt16BE(0));

          return;
        }

        if (opcode !== 0x2) {
          return;
        }

        const tag = payload[0]!;

        seenTags.push(tag);

        if (tag === 0x01) {
          conn.sendBinary(makeWelcomeFrame(token, 60_000, nonce));
          const initial = Buffer.from(
            `GHOSTSNP\x00\x01\x1b_rex1;${nonce};{"type":"resize","cols":80,"rows":24}\x1b\\first`
          );

          conn.sendBinary(initial);

          return;
        }

        if (tag === 0x02) {
          resumeOffset = payload.readBigUInt64LE(17);
          // Reject with 0x03 on first resume to verify fresh fallback.
          conn.sendBinary(new Uint8Array([DATA_MSG_REJECT, 0x03]));
        }
      });
    });

    const receivedVt: string[] = [];
    let ticketCalls = 0;
    const stream = new RexTerminalStream({
      unixPath: sockPath,
      autoResume: true,
      fetchTicket: async () => {
        ticketCalls += 1;

        return randomBytes(16).toString('base64url');
      },
      onVt: (chunk) => receivedVt.push(Buffer.from(chunk).toString('utf8')),
      onApc: () => {},
    });

    try {
      await stream.start();
      await Bun.sleep(40);
      expect(receivedVt).toEqual(['first']);
      const expectedBytes = stream.bytesConsumed;

      expect(expectedBytes).toBeGreaterThan(10n);

      // Unclean drop -> no close 1000 sent!
      stream.dropUnclean();
      expect(closeCodes).toEqual([]);

      // Wait for resume (rejected 0x03) -> automatic fresh HELLO fallback.
      await Bun.sleep(450);
      expect(resumeOffset).toBe(expectedBytes);
      expect(seenTags).toEqual([0x01, 0x02, 0x01]);
      expect(ticketCalls).toBe(2);

      // Explicit unsubscribe -> sends WS close 1000.
      stream.unsubscribe();
      await Bun.sleep(40);
      expect(closeCodes).toContain(1000);
    } finally {
      stream.unsubscribe();
      server.close();
    }
  });

  test('H7: unsubscribe during connectFresh and connectResume handshakes closes socket with 1000 without delivering VT', async () => {
    const sockPath = makeTempSock('h7.sock');
    const token = new Uint8Array(16).fill(9);
    const nonce = 777777n;
    const closeCodes: number[] = [];
    let releaseHello!: () => void;
    const helloSeen = new Promise<void>((r) => {
      releaseHello = r;
    });

    const server = await createMockUnixWsServer(sockPath, (conn) => {
      conn.onFrame((opcode, payload) => {
        if (opcode === 0x8 && payload.length >= 2) {
          closeCodes.push(payload.readUInt16BE(0));
          conn.destroy();

          return;
        }

        if (opcode === 0x2 && payload[0] === 0x01) {
          releaseHello();
          setTimeout(() => {
            try {
              conn.sendBinary(makeWelcomeFrame(token, 60_000, nonce));
              conn.sendBinary(
                Buffer.from(
                  `GHOSTSNP\x1b_rex1;${nonce};{"type":"resize","cols":80,"rows":24}\x1b\\zombie-vt`
                )
              );
            } catch {
              // Socket already closed by unsubscribe.
            }
          }, 30);
        }
      });
    });

    const receivedVt: string[] = [];
    let freshConnects = 0;
    const stream = new RexTerminalStream({
      unixPath: sockPath,
      autoResume: true,
      fetchTicket: async () => randomBytes(16).toString('base64url'),
      onVt: (chunk) => receivedVt.push(Buffer.from(chunk).toString('utf8')),
      onApc: () => {},
      onFreshConnect: () => {
        freshConnects += 1;
      },
    });

    try {
      const startPromise = stream.start();

      await helloSeen;
      stream.unsubscribe();
      await startPromise;
      await Bun.sleep(60);
      expect(closeCodes).toContain(1000);
      expect(receivedVt).toEqual([]);
      expect(freshConnects).toBe(0);
    } finally {
      stream.unsubscribe();
      server.close();
    }

    // Resume-path H7: unsubscribe while RESUME handshake is in flight.
    const resumeSock = makeTempSock('h7-resume.sock');
    const resumeCloseCodes: number[] = [];
    let markResumeSeen!: () => void;
    const resumeSeen = new Promise<void>((r) => {
      markResumeSeen = r;
    });

    const resumeServer = await createMockUnixWsServer(resumeSock, (conn) => {
      conn.onFrame((opcode, payload) => {
        if (opcode === 0x8 && payload.length >= 2) {
          resumeCloseCodes.push(payload.readUInt16BE(0));
          conn.destroy();

          return;
        }

        if (opcode !== 0x2) {
          return;
        }

        if (payload[0] === 0x01) {
          conn.sendBinary(makeWelcomeFrame(token, 60_000, nonce));
          conn.sendBinary(
            Buffer.from(
              `GHOSTSNP\x1b_rex1;${nonce};{"type":"resize","cols":80,"rows":24}\x1b\\init`
            )
          );
        } else if (payload[0] === 0x02) {
          markResumeSeen();
        }
      });
    });

    const resumeVt: string[] = [];
    let resumedCount = 0;
    const resumeStream = new RexTerminalStream({
      unixPath: resumeSock,
      autoResume: true,
      fetchTicket: async () => randomBytes(16).toString('base64url'),
      onVt: (chunk) => resumeVt.push(Buffer.from(chunk).toString('utf8')),
      onApc: () => {},
      onResumed: () => {
        resumedCount += 1;
      },
    });

    try {
      await resumeStream.start();
      await Bun.sleep(30);
      expect(resumeVt).toEqual(['init']);
      resumeStream.dropUnclean();
      await resumeSeen;
      resumeStream.unsubscribe();
      await Bun.sleep(40);
      expect(resumeCloseCodes).toContain(1000);
      expect(resumedCount).toBe(0);
      expect(resumeVt).toEqual(['init']);
    } finally {
      resumeStream.unsubscribe();
      resumeServer.close();
    }
  });

  test('M6: awaitHandshake destroys socket on decode error and handles close coalesced right after WELCOME', async () => {
    // 1. Decode error destroys socket immediately.
    const badSock = makeTempSock('m6-bad.sock');
    let serverSawClose = false;
    const badServer = await createMockUnixWsServer(badSock, (conn) => {
      conn.onClose(() => {
        serverSawClose = true;
      });
      conn.onFrame((opcode) => {
        if (opcode === 0x2) {
          // Coalesce bogus handshake tag + trailing garbage in one write.
          conn.sendRaw(
            Buffer.concat([
              makeServerWsFrame(0x2, Buffer.from([0x99, 0x01, 0x02])),
              makeServerWsFrame(0x2, Buffer.alloc(1024, 0x41)),
            ])
          );
        }
      });
    });

    const badStream = new RexTerminalStream({
      unixPath: badSock,
      autoResume: false,
      fetchTicket: async () => randomBytes(16).toString('base64url'),
      onVt: () => {},
      onApc: () => {},
    });

    try {
      await expect(badStream.start()).rejects.toThrow(/handshake/i);
      await Bun.sleep(40);
      expect(serverSawClose).toBe(true);
    } finally {
      badStream.unsubscribe();
      badServer.close();
    }

    // 2. Close coalesced into the exact same TCP read as WELCOME triggers reconnect instead of stalling.
    const raceSock = makeTempSock('m6-race.sock');
    const token = new Uint8Array(16).fill(3);
    const nonce1 = 111222n;
    const nonce2 = 333444n;
    let connCount = 0;

    const raceServer = await createMockUnixWsServer(raceSock, (conn) => {
      connCount += 1;
      const idx = connCount;

      conn.onFrame((opcode, payload) => {
        if (opcode !== 0x2) {
          return;
        }

        if (idx === 1 && payload[0] === 0x01) {
          const welcome = Buffer.from(makeWelcomeFrame(token, 60_000, nonce1));
          const initial = Buffer.from(
            `GHOSTSNP\x1b_rex1;${nonce1};{"type":"resize","cols":80,"rows":24}\x1b\\before-close`
          );
          const closePayload = Buffer.alloc(2);

          closePayload.writeUInt16BE(1012, 0);
          conn.sendRaw(
            Buffer.concat([
              makeServerWsFrame(0x2, welcome),
              makeServerWsFrame(0x2, initial),
              makeServerWsFrame(0x8, closePayload),
            ])
          );

          return;
        }

        if (idx === 2 && payload[0] === 0x02) {
          conn.sendBinary(makeWelcomeFrame(token, 60_000, nonce2));
          conn.sendBinary(Buffer.from('after-resume'));
        }
      });
    });

    const vt: string[] = [];
    let resumed = false;
    const raceStream = new RexTerminalStream({
      unixPath: raceSock,
      autoResume: true,
      fetchTicket: async () => randomBytes(16).toString('base64url'),
      onVt: (chunk) => vt.push(Buffer.from(chunk).toString('utf8')),
      onApc: () => {},
      onResumed: () => {
        resumed = true;
      },
    });

    try {
      await raceStream.start();
      await Bun.sleep(450);
      expect(vt.join('')).toBe('before-closeafter-resume');
      expect(resumed).toBe(true);
      expect(connCount).toBe(2);
    } finally {
      raceStream.unsubscribe();
      raceServer.close();
    }
  });
});
