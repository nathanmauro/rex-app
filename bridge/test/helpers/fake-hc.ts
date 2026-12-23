// In-memory stand-in for `hc connect`: answers the NDJSON hello, decodes framed RPCs from the
// bridge, and lets tests push recorded frames back. No process, no socket, no live core.

import {
  decodeSize,
  decodeU32,
  encodeFrame,
  encodeSize,
  FrameKind,
  HcFrameDecoder,
} from '../../src/herdr/hc-frames.ts';
import type { HcDuplex, HcSpawner } from '../../src/herdr/hc-conn.ts';

export interface RpcCall {
  method: string;
  params: Record<string, unknown>;
}

export type RpcHandler = (
  params: Record<string, unknown>,
  core: FakeHcCore
) => unknown | Promise<unknown>;

const encoder = new TextEncoder();
const decoder = new TextDecoder();

export function rawTerminal(
  addr: string,
  over: Record<string, unknown> = {}
): Record<string, unknown> {
  return {
    address: addr,
    name: null,
    title: 'Working',
    cwd: '/tmp',
    state: 'live',
    status: { state: 'idle', app: 'claude-code' },
    turn: 1,
    labels: {},
    cols: 120,
    rows: 40,
    created_ms: 1_700_000_000_000,
    pid: 4242,
    foreground: { pid: 4243, name: 'claude', argv: ['claude'], cwd: '/tmp' },
    ...over,
  };
}

export class FakeHcCore {
  readonly calls: RpcCall[] = [];
  readonly credits = new Map<number, number>();
  readonly closes: number[] = [];
  readonly resizes: Array<{ channel: number; cols: number; rows: number }> = [];
  readonly focus: Array<{ channel: number; gained: boolean }> = [];
  readonly dataIn: Array<{ channel: number; bytes: Uint8Array }> = [];
  readonly handlers = new Map<string, RpcHandler>();
  terminals: Array<Record<string, unknown>> = [];
  eventsChannel = 1;
  spawns = 0;
  helloError: string | null = null;
  /** Raw bytes appended right after the hello reply's newline, in the same chunk. */
  helloTrailer: Uint8Array | null = null;
  private nextChannel = 10;
  private controller: ReadableStreamDefaultController<Uint8Array> | null = null;
  private exitResolve: ((code: number) => void) | null = null;
  private helloSeen = false;
  private helloBuf = '';
  private frameDecoder = new HcFrameDecoder();
  private seq = 0;

  constructor() {
    this.handlers.set('events.subscribe', () => ({
      channel: this.eventsChannel,
      seq: this.seq,
      terminals: this.terminals,
    }));
    this.handlers.set('terminal.attach', (params) => ({
      channel: this.allocChannel(),
      terminal: { address: params.terminal, cols: params.cols, rows: params.rows, screen: 'exact' },
      // Matches live hc 0.1.23: only observe channels receive in-band FrameKind.Resize frames.
      resize_notifications: Boolean(params.observe && params.resize_notifications),
      automatic_input: false,
    }));
    this.handlers.set('terminal.read', () => ({ text: '', complete: true, how: 'screen' }));
    this.handlers.set('terminal.send', () => ({ turn: 2 }));
    this.handlers.set('terminal.keys', () => ({ turn: 2 }));
    this.handlers.set('terminal.kill', (params) => ({ address: params.terminal }));
    this.handlers.set('terminal.run', () => ({ address: 't99', created_ms: 1 }));
  }

  allocChannel(): number {
    const ch = this.nextChannel;

    this.nextChannel += 1;

    return ch;
  }

  readonly spawner: HcSpawner = () => this.spawn();

  spawn(): HcDuplex {
    this.spawns += 1;
    this.helloSeen = false;
    this.helloBuf = '';
    this.frameDecoder = new HcFrameDecoder();

    const readable = new ReadableStream<Uint8Array>({
      start: (controller) => {
        this.controller = controller;
      },
    });
    const exited = new Promise<number | null>((resolve) => {
      this.exitResolve = resolve;
    });

    return {
      readable,
      writable: { write: (bytes: Uint8Array) => this.onBridgeBytes(bytes) },
      exited,
      kill: () => this.exit(0),
    };
  }

  exit(code: number): void {
    const resolve = this.exitResolve;

    this.exitResolve = null;

    try {
      this.controller?.close();
    } catch {
      // Already closed.
    }

    this.controller = null;
    resolve?.(code);
  }

  push(bytes: Uint8Array): void {
    this.controller?.enqueue(bytes);
  }

  frame(channel: number, kind: number, payload: Uint8Array): Uint8Array {
    return encodeFrame(channel, kind, payload);
  }

  sendData(channel: number, bytes: Uint8Array | string): void {
    const payload = typeof bytes === 'string' ? encoder.encode(bytes) : bytes;

    this.push(encodeFrame(channel, FrameKind.Data, payload));
  }

  sendResize(channel: number, cols: number, rows: number): void {
    this.push(encodeFrame(channel, FrameKind.Resize, encodeSize(cols, rows)));
  }

  sendClose(channel: number): void {
    this.push(encodeFrame(channel, FrameKind.Close, new Uint8Array(0)));
  }

  sendEvent(type: string, terminal: string, data: Record<string, unknown> | null = {}): void {
    this.seq += 1;

    const line = JSON.stringify({
      method: 'event',
      params: { seq: this.seq, type, terminal, data },
    });

    this.sendData(this.eventsChannel, `${line}\n`);
  }

  creditFor(channel: number): number {
    return this.credits.get(channel) ?? 0;
  }

  callsTo(method: string): RpcCall[] {
    return this.calls.filter((c) => c.method === method);
  }

  private onBridgeBytes(bytes: Uint8Array): void {
    let chunk = bytes;

    if (!this.helloSeen) {
      this.helloBuf += decoder.decode(bytes);

      const nl = this.helloBuf.indexOf('\n');

      if (nl < 0) {
        return;
      }

      const hello = JSON.parse(this.helloBuf.slice(0, nl)) as { id: number; params: unknown };

      this.calls.push({ method: 'hello', params: hello.params as Record<string, unknown> });
      this.helloSeen = true;

      const reply = this.helloError
        ? { jsonrpc: '2.0', id: 0, error: { message: this.helloError } }
        : { jsonrpc: '2.0', id: 0, result: { generation: 1, version: 'fake' } };

      queueMicrotask(() => {
        const line = encoder.encode(`${JSON.stringify(reply)}\n`);
        const trailer = this.helloTrailer;

        if (!trailer) {
          this.push(line);

          return;
        }

        const joined = new Uint8Array(line.byteLength + trailer.byteLength);

        joined.set(line, 0);
        joined.set(trailer, line.byteLength);
        this.push(joined);
      });
      chunk = encoder.encode(this.helloBuf.slice(nl + 1));
      this.helloBuf = '';

      if (chunk.byteLength === 0) {
        return;
      }
    }

    for (const frame of this.frameDecoder.push(chunk)) {
      if (frame.channel === 0 && frame.kind === FrameKind.Data) {
        void this.onRpc(JSON.parse(decoder.decode(frame.payload)));
      } else if (frame.kind === FrameKind.Credit) {
        this.credits.set(frame.channel, this.creditFor(frame.channel) + decodeU32(frame.payload));
      } else if (frame.kind === FrameKind.Close) {
        this.closes.push(frame.channel);
      } else if (frame.kind === FrameKind.Resize) {
        this.resizes.push({ channel: frame.channel, ...decodeSize(frame.payload) });
      } else if (frame.kind === FrameKind.Focus) {
        this.focus.push({ channel: frame.channel, gained: frame.payload[0] === 1 });
      } else if (frame.kind === FrameKind.Data) {
        this.dataIn.push({ channel: frame.channel, bytes: frame.payload.slice() });
      }
    }
  }

  private async onRpc(msg: { id: number; method: string; params: Record<string, unknown> }) {
    this.calls.push({ method: msg.method, params: msg.params });

    const handler = this.handlers.get(msg.method);
    let reply: Record<string, unknown>;

    try {
      const result = handler ? await handler(msg.params, this) : {};

      reply = { jsonrpc: '2.0', id: msg.id, result };
    } catch (error) {
      reply = {
        jsonrpc: '2.0',
        id: msg.id,
        error: {
          message: String((error as Error).message),
          data: { kind: (error as { kind?: string }).kind },
        },
      };
    }

    this.push(encodeFrame(0, FrameKind.Data, encoder.encode(JSON.stringify(reply))));
  }
}

export async function waitFor(
  cond: () => boolean,
  timeoutMs = 2_000,
  label = 'condition'
): Promise<void> {
  const deadline = Date.now() + timeoutMs;

  while (!cond()) {
    if (Date.now() > deadline) {
      throw new Error(`Timed out waiting for ${label}`);
    }

    await Bun.sleep(5);
  }
}
