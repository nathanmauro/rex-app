import { describe, expect, test } from 'bun:test';
import {
  FRAME_HEADER_BYTES,
  FrameKind,
  FrameWriter,
  HcFrameDecoder,
  HcProtocolError,
  MAX_FRAME_PAYLOAD_BYTES,
  decodeSize,
  decodeU32,
  encodeFrame,
  encodeSize,
  type ChannelMode,
} from '../src/herdr/hc-frames.ts';
import { HC_RPC_ALLOWLIST, HcConnection } from '../src/herdr/hc-conn.ts';
import { FakeHcCore, waitFor } from './helpers/fake-hc.ts';

const enc = new TextEncoder();

function concat(...parts: Uint8Array[]): Uint8Array {
  const total = parts.reduce((n, p) => n + p.byteLength, 0);
  const out = new Uint8Array(total);
  let off = 0;

  for (const p of parts) {
    out.set(p, off);
    off += p.byteLength;
  }

  return out;
}

function header(channel: number, kind: number, len: number): Uint8Array {
  const out = new Uint8Array(FRAME_HEADER_BYTES);
  const view = new DataView(out.buffer);

  view.setUint32(0, channel, true);
  view.setUint8(4, kind);
  view.setUint32(5, len, true);

  return out;
}

describe('HcFrameDecoder', () => {
  test('decodes identically across every chunk boundary partition', () => {
    const stream = concat(
      encodeFrame(3, FrameKind.Data, enc.encode('hello')),
      encodeFrame(0, FrameKind.Data, enc.encode('{"id":1}')),
      encodeFrame(3, FrameKind.Resize, encodeSize(100, 30)),
      encodeFrame(7, FrameKind.Close, new Uint8Array(0)),
      encodeFrame(3, FrameKind.Credit, new Uint8Array([1, 0, 0, 0]))
    );
    const expected = new HcFrameDecoder().push(stream).map((f) => ({
      channel: f.channel,
      kind: f.kind,
      payload: Array.from(f.payload),
    }));

    expect(expected).toHaveLength(5);

    for (let split = 1; split < stream.byteLength; split += 1) {
      const d = new HcFrameDecoder();
      const got = [...d.push(stream.subarray(0, split)), ...d.push(stream.subarray(split))];

      expect(
        got.map((f) => ({ channel: f.channel, kind: f.kind, payload: Array.from(f.payload) }))
      ).toEqual(expected);
    }

    // One byte at a time.
    const d = new HcFrameDecoder();
    const bytewise = [];

    for (let i = 0; i < stream.byteLength; i += 1) {
      bytewise.push(...d.push(stream.subarray(i, i + 1)));
    }

    expect(bytewise.map((f) => Array.from(f.payload))).toEqual(expected.map((f) => f.payload));
    expect(decodeSize(new HcFrameDecoder().push(stream)[2]!.payload)).toEqual({
      cols: 100,
      rows: 30,
    });
  });

  test('payloads inside one chunk are zero-copy subarray views; straddlers are copied once', () => {
    const chunk = concat(
      encodeFrame(5, FrameKind.Data, enc.encode('abc')),
      encodeFrame(5, FrameKind.Data, enc.encode('defgh'))
    );
    const d = new HcFrameDecoder();
    const frames = d.push(chunk);

    expect(frames[0]!.payload.buffer).toBe(chunk.buffer);
    expect(frames[1]!.payload.buffer).toBe(chunk.buffer);
    expect(frames[1]!.payload.byteOffset).toBe(FRAME_HEADER_BYTES * 2 + 3);
    expect(d.stats.zeroCopyFrames).toBe(2);

    const straddler = encodeFrame(5, FrameKind.Data, enc.encode('0123456789'));
    const a = straddler.slice(0, 12);
    const b = straddler.slice(12);
    const d2 = new HcFrameDecoder();

    expect(d2.push(a)).toHaveLength(0);

    const [out] = d2.push(b);

    expect(new TextDecoder().decode(out!.payload)).toBe('0123456789');
    expect(out!.payload.buffer).not.toBe(a.buffer);
    expect(out!.payload.buffer).not.toBe(b.buffer);
    expect(d2.stats.copiedFrames).toBe(1);
  });

  test('a length above 4 MiB is a protocol error', () => {
    const d = new HcFrameDecoder();

    expect(() => d.push(header(1, FrameKind.Data, MAX_FRAME_PAYLOAD_BYTES + 1))).toThrow(
      HcProtocolError
    );
    expect(d.bufferedBytes).toBe(0);
    expect(() => encodeFrame(1, 0, new Uint8Array(MAX_FRAME_PAYLOAD_BYTES + 1))).toThrow(
      HcProtocolError
    );
  });

  test('an unknown kind skips exactly len bytes, even when straddling, without buffering', () => {
    const unknown = concat(header(9, 42, 6), enc.encode('XXXXXX'));
    const stream = concat(unknown, encodeFrame(9, FrameKind.Data, enc.encode('ok')));
    const d = new HcFrameDecoder();
    const got = [...d.push(stream.subarray(0, 11)), ...d.push(stream.subarray(11))];

    expect(got).toHaveLength(1);
    expect(new TextDecoder().decode(got[0]!.payload)).toBe('ok');
    expect(d.stats.skippedUnknown).toBe(1);
  });
});

describe('FrameWriter', () => {
  test('refuses Resize on a channel that is not in take mode', () => {
    const written: Uint8Array[] = [];
    const modes = new Map<number, ChannelMode>([
      [4, 'observe'],
      [5, 'take'],
    ]);
    const w = new FrameWriter({ write: (b) => written.push(b) }, (ch) => modes.get(ch));

    expect(() => w.resize(4, 80, 24)).toThrow(HcProtocolError);
    expect(() => w.resize(99, 80, 24)).toThrow(HcProtocolError);
    expect(written).toHaveLength(0);

    w.resize(5, 80, 24);
    w.credit(4, 512);

    const frames = new HcFrameDecoder().push(concat(...written));

    expect(frames.map((f) => f.kind)).toEqual([FrameKind.Resize, FrameKind.Credit]);
    expect(decodeU32(frames[1]!.payload)).toBe(512);
    expect(w.stats.resizeFramesSent).toBe(1);
  });
});

describe('HcConnection over a replayed duplex', () => {
  test('hello, subscribe, Live; bytes after the hello newline are frames; closing set drops late frames', async () => {
    const core = new FakeHcCore();
    const states: string[] = [];
    const conn = new HcConnection({
      hcBin: '/fake/hc',
      spawner: core.spawner,
      onState: (s) => states.push(s),
      closingGraceMs: 200,
    });

    conn.start();
    await waitFor(() => conn.isLive, 2_000, 'live');

    expect(states).toEqual(['Spawning', 'Hello', 'Subscribing', 'Live']);
    expect(core.calls[0]).toEqual({ method: 'hello', params: { framed: true, generation: 1 } });

    const received: string[] = [];

    conn.claimChannel(20, {
      mode: 'observe',
      onFrames: (frames) =>
        received.push(...frames.map((f) => new TextDecoder().decode(f.payload))),
      onClose: () => {},
    });
    core.sendData(20, 'a');
    await waitFor(() => received.length === 1);

    conn.releaseChannel(20);
    expect(conn.isClosing(20)).toBe(true);
    core.sendData(20, 'late');
    await Bun.sleep(20);
    expect(received).toEqual(['a']);
    expect(conn.stats().droppedClosingFrames).toBe(1);
    expect(core.closes).toContain(20);

    // The peer's Close ends the closing window early.
    core.sendClose(20);
    await waitFor(() => !conn.isClosing(20));

    await conn.stop();
  });

  test('bytes after the hello reply newline enter the frame decoder immediately', async () => {
    const core = new FakeHcCore();

    core.helloTrailer = encodeFrame(77, FrameKind.Data, enc.encode('early'));

    const conn = new HcConnection({ hcBin: '/fake/hc', spawner: core.spawner });
    const got: string[] = [];

    conn.start();
    await waitFor(() => conn.isLive);
    conn.claimChannel(77, {
      mode: 'observe',
      onFrames: (frames) => got.push(...frames.map((f) => new TextDecoder().decode(f.payload))),
      onClose: () => {},
    });

    expect(got).toEqual(['early']);
    await conn.stop();
  });

  test('terminal.read always sends lines: 0 and non-allowlisted RPCs are refused', async () => {
    const core = new FakeHcCore();
    const conn = new HcConnection({ hcBin: '/fake/hc', spawner: core.spawner });

    conn.start();
    await waitFor(() => conn.isLive);
    await conn.terminalRead('t7');

    expect(core.callsTo('terminal.read')[0]!.params).toEqual({ terminal: 't7', lines: 0 });
    expect(HC_RPC_ALLOWLIST.has('server.stop')).toBe(false);
    expect(HC_RPC_ALLOWLIST.has('terminal.label')).toBe(false);

    const call = (
      conn as unknown as { call: (m: string, p: object) => Promise<unknown> }
    ).call.bind(conn);

    await expect(call('server.stop', {})).rejects.toThrow(/not allowlisted/);
    await conn.stop();
  });

  test('a >4 MiB frame drops the connection to Down and backoff grows; ENOENT backs off 60 s', async () => {
    const core = new FakeHcCore();
    const downs: string[] = [];
    const conn = new HcConnection({
      hcBin: '/fake/hc',
      spawner: core.spawner,
      random: () => 0.5,
      backoff: { baseMs: 10_000 },
      onDown: (e) => downs.push(e.message),
    });

    conn.start();
    await waitFor(() => conn.isLive);
    core.push(header(30, FrameKind.Data, MAX_FRAME_PAYLOAD_BYTES + 1));
    await waitFor(() => conn.state === 'Down');

    expect(downs[0]).toMatch(/4 MiB/);
    expect(conn.nextBackoffBaseMs()).toBe(10_000);
    await conn.stop();

    let missingDelay = 0;
    const realSetTimeout = globalThis.setTimeout;
    const missing = new HcConnection({
      hcBin: '/nope/hc',
      spawner: () => {
        throw Object.assign(new Error('missing'), { code: 'ENOENT' });
      },
    });

    globalThis.setTimeout = ((fn: () => void, ms?: number) => {
      missingDelay = Math.max(missingDelay, ms ?? 0);

      return realSetTimeout(() => {}, 0);
    }) as typeof setTimeout;

    try {
      missing.start();
      await Bun.sleep(0);
    } finally {
      globalThis.setTimeout = realSetTimeout;
    }

    expect(missing.state).toBe('Down');
    expect(missingDelay).toBe(60_000);
    await missing.stop();
  });
});
