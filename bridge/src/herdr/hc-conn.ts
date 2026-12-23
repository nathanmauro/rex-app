// One `hc connect` child: spawn, NDJSON hello, framed demux, per-channel credit, a typed RPC
// allowlist, and reconnect with jittered backoff. The duplex is injectable so tests replay frames.

import { existsSync } from 'node:fs';
import { homedir } from 'node:os';
import { join } from 'node:path';
import {
  FrameKind,
  FrameWriter,
  HcFrameDecoder,
  HcProtocolError,
  type ByteWriter,
  type ChannelMode,
  type HcFrame,
} from './hc-frames.ts';

export type HcState = 'Down' | 'Spawning' | 'Hello' | 'Subscribing' | 'Live';

export interface HcDuplex {
  readable: ReadableStream<Uint8Array>;
  writable: ByteWriter;
  exited: Promise<number | null>;
  kill(signal?: NodeJS.Signals | number): void;
}

export type HcSpawner = (argv: string[], env: Record<string, string | undefined>) => HcDuplex;

/** Every RPC rex-bridge may issue. No `server.*`, no `machine.*` mutation, no label writes. */
export const HC_RPC_ALLOWLIST: ReadonlySet<string> = new Set([
  'hello',
  'events.subscribe',
  'terminal.get',
  'terminal.read',
  'terminal.attach',
  'terminal.send',
  'terminal.keys',
  'terminal.interrupt',
  'terminal.run',
  'terminal.kill',
  'machine.list',
]);

export const HC_GENERATION = 1;
const STRIPPED_ENV = ['HC_TERMINAL_SOCKET', 'HC_TERMINAL_ID', 'HC_SCOPE'] as const;
const MAX_HELLO_LINE_BYTES = 256 * 1024;
const MAX_UNCLAIMED_CHANNELS = 64;
const MAX_UNCLAIMED_FRAMES_PER_CHANNEL = 256;
const MAX_UNCLAIMED_TOTAL_BYTES = 4 * 1024 * 1024;
const textEncoder = new TextEncoder();

export class HcRpcError extends Error {
  readonly kind?: string;
  readonly hint?: string;

  constructor(message: string, kind?: string, hint?: string) {
    super(message);
    this.name = 'HcRpcError';
    this.kind = kind;
    this.hint = hint;
  }
}

export interface ChannelHandler {
  mode: ChannelMode;
  /** Every non-Close frame for this channel demuxed from one pipe read, in order. */
  onFrames(frames: HcFrame[]): void;
  /** Peer `Close` (with its JSON reason) or connection loss (`{ reason: 'core_lost' }`). */
  onClose(reason: unknown): void;
}

export interface HcSubscribeResult {
  channel: number | null;
  seq: number;
  terminals: Array<Record<string, unknown>>;
}

export interface HcAttachParams {
  terminal: string;
  cols: number;
  rows: number;
  observe: boolean;
  resize_notifications: boolean;
  history: number;
  resumed?: boolean;
}

export interface HcAttachResult {
  channel: number;
  terminal: Record<string, unknown>;
  resize_notifications?: boolean;
  automatic_input?: boolean;
  [key: string]: unknown;
}

export interface HcReadResult {
  text: string;
  complete?: boolean;
  how?: string;
  why?: string | null;
}

export interface HcBackoffOptions {
  baseMs?: number;
  capMs?: number;
  jitter?: number;
  resetAfterMs?: number;
  missingBinMs?: number;
}

export interface HcConnectionOptions {
  hcBin: string;
  session?: string | null;
  env?: Record<string, string | undefined>;
  spawner?: HcSpawner;
  helloTimeoutMs?: number;
  silenceTimeoutMs?: number;
  rpcTimeoutMs?: number;
  closingGraceMs?: number;
  backoff?: HcBackoffOptions;
  autoReconnect?: boolean;
  random?: () => number;
  subscribeParams?: Record<string, unknown>;
  onState?: (state: HcState, prev: HcState) => void;
  onLive?: (snapshot: HcSubscribeResult) => void;
  onMessage?: (msg: Record<string, unknown>) => void;
  onDown?: (error: Error) => void;
}

export interface HcConnectionStats {
  state: HcState;
  connects: number;
  failures: number;
  lastError: string | null;
  readCalls: number;
  resizeFramesSent: number;
  framesIn: number;
  zeroCopyFrames: number;
  copiedFrames: number;
  droppedClosingFrames: number;
  activeChannels: number;
}

interface PendingCall {
  method: string;
  resolve: (value: unknown) => void;
  reject: (error: Error) => void;
  timer: ReturnType<typeof setTimeout> | null;
}

class SpawnFailure extends Error {
  readonly longBackoff: boolean;

  constructor(message: string, longBackoff: boolean) {
    super(message);
    this.longBackoff = longBackoff;
  }
}

export function buildHcEnv(
  base: Record<string, string | undefined> = process.env
): Record<string, string | undefined> {
  const env: Record<string, string | undefined> = { ...base };

  for (const key of STRIPPED_ENV) {
    delete env[key];
  }

  return env;
}

export function defaultHcBin(env: Record<string, string | undefined> = process.env): string {
  if (env.REX_HC_BIN && env.REX_HC_BIN.trim() !== '') {
    return env.REX_HC_BIN.trim();
  }

  const local = join(env.HOME || homedir(), '.local/bin/hc');

  return existsSync(local) ? local : 'hc';
}

function isRealDefaultHc(bin: string): boolean {
  const home = process.env.HOME || homedir();

  return bin === 'hc' || bin === join(home, '.local/bin/hc') || bin.endsWith('/bin/hc');
}

function enoent(bin: string): Error {
  return Object.assign(new Error(`hc binary not found: ${bin}`), { code: 'ENOENT' });
}

export const bunHcSpawner: HcSpawner = (argv, env) => {
  const bin = argv[0] ?? 'hc';

  // Never touch the live core from the test runner unless explicitly allowed.
  if (process.env.NODE_ENV === 'test' && !env.REX_BRIDGE_ALLOW_REAL_HC && isRealDefaultHc(bin)) {
    throw enoent(bin);
  }

  if (bin.includes('/') ? !existsSync(bin) : Bun.which(bin) === null) {
    throw enoent(bin);
  }

  const child = Bun.spawn(argv, { env, stdin: 'pipe', stdout: 'pipe', stderr: 'ignore' });

  return {
    readable: child.stdout as ReadableStream<Uint8Array>,
    writable: child.stdin as unknown as ByteWriter,
    exited: child.exited,
    kill: (signal) => child.kill(signal),
  };
};

export class HcConnection {
  private readonly opts: HcConnectionOptions;
  private readonly spawner: HcSpawner;
  private readonly helloTimeoutMs: number;
  private readonly silenceTimeoutMs: number;
  private readonly rpcTimeoutMs: number;
  private readonly closingGraceMs: number;
  private readonly backoff: Required<HcBackoffOptions>;
  private readonly random: () => number;

  private stateValue: HcState = 'Down';
  private generation = 0;
  private stopped = true;
  private duplex: HcDuplex | null = null;
  private writer: FrameWriter | null = null;
  private decoder = new HcFrameDecoder();
  private helloBuf: Uint8Array = new Uint8Array(0);
  private helloResolve: ((ok: true) => void) | null = null;
  private helloReject: ((error: Error) => void) | null = null;
  private nextId = 1;
  private pending = new Map<number, PendingCall>();
  private timedOutAttachIds = new Set<number>();
  private handlers = new Map<number, ChannelHandler>();
  private unclaimed = new Map<number, HcFrame[]>();
  private unclaimedBytes = 0;
  private closing = new Map<number, ReturnType<typeof setTimeout>>();
  private reconnectTimer: ReturnType<typeof setTimeout> | null = null;
  private silenceTimer: ReturnType<typeof setTimeout> | null = null;
  private lastRxAt = 0;
  private liveSince: number | null = null;
  private attempt = 0;
  private eventsChannel: number | null = null;
  private eventsPartial = '';
  private eventsDecoder = new TextDecoder();

  private connects = 0;
  private failures = 0;
  private lastError: string | null = null;
  private readCalls = 0;
  private framesIn = 0;
  private droppedClosingFrames = 0;
  private resizeFramesTotal = 0;

  constructor(opts: HcConnectionOptions) {
    this.opts = opts;
    this.spawner = opts.spawner ?? bunHcSpawner;
    this.helloTimeoutMs = opts.helloTimeoutMs ?? 2_000;
    this.silenceTimeoutMs = opts.silenceTimeoutMs ?? 40_000;
    this.rpcTimeoutMs = opts.rpcTimeoutMs ?? 15_000;
    this.closingGraceMs = opts.closingGraceMs ?? 2_000;
    this.backoff = {
      baseMs: opts.backoff?.baseMs ?? 250,
      capMs: opts.backoff?.capMs ?? 10_000,
      jitter: opts.backoff?.jitter ?? 0.2,
      resetAfterMs: opts.backoff?.resetAfterMs ?? 30_000,
      missingBinMs: opts.backoff?.missingBinMs ?? 60_000,
    };
    this.random = opts.random ?? Math.random;
  }

  get state(): HcState {
    return this.stateValue;
  }

  get isLive(): boolean {
    return this.stateValue === 'Live';
  }

  stats(): HcConnectionStats {
    return {
      state: this.stateValue,
      connects: this.connects,
      failures: this.failures,
      lastError: this.lastError,
      readCalls: this.readCalls,
      resizeFramesSent: this.resizeFramesTotal + (this.writer?.stats.resizeFramesSent ?? 0),
      framesIn: this.framesIn,
      zeroCopyFrames: this.decoder.stats.zeroCopyFrames,
      copiedFrames: this.decoder.stats.copiedFrames,
      droppedClosingFrames: this.droppedClosingFrames,
      activeChannels: this.handlers.size - (this.eventsChannel !== null ? 1 : 0),
    };
  }

  start(): void {
    if (!this.stopped) {
      return;
    }

    this.stopped = false;
    void this.connectOnce();
  }

  async stop(): Promise<void> {
    this.stopped = true;

    if (this.reconnectTimer) {
      clearTimeout(this.reconnectTimer);
      this.reconnectTimer = null;
    }

    this.teardown(new Error('hc connection stopped'));
    this.setState('Down');
  }

  // ---- Typed RPC wrappers (the only way callers reach core) ----

  terminalGet(terminal: string): Promise<Record<string, unknown>> {
    return this.call('terminal.get', { terminal });
  }

  /** Always `lines: 0`: core's screen only, never a history scroll (no alt-screen stalls). */
  terminalRead(terminal: string): Promise<HcReadResult> {
    this.readCalls += 1;

    return this.call<HcReadResult>('terminal.read', { terminal, lines: 0 });
  }

  terminalAttach(params: HcAttachParams): Promise<HcAttachResult> {
    return this.call<HcAttachResult>('terminal.attach', { ...params });
  }

  terminalSend(
    terminal: string,
    text: string,
    opts: { timeoutMs?: number } = {}
  ): Promise<Record<string, unknown>> {
    return this.call('terminal.send', { terminal, text }, opts.timeoutMs);
  }

  terminalKeys(terminal: string, keys: string[]): Promise<Record<string, unknown>> {
    return this.call('terminal.keys', { terminal, keys });
  }

  terminalInterrupt(terminal: string): Promise<Record<string, unknown>> {
    return this.call('terminal.interrupt', { terminal });
  }

  terminalRun(params: Record<string, unknown>): Promise<Record<string, unknown>> {
    return this.call('terminal.run', params);
  }

  terminalKill(terminal: string): Promise<Record<string, unknown>> {
    return this.call('terminal.kill', { terminal });
  }

  machineList(): Promise<Record<string, unknown>> {
    return this.call('machine.list', {});
  }

  // ---- Channel plumbing ----

  claimChannel(channel: number, handler: ChannelHandler): void {
    const closingTimer = this.closing.get(channel);

    if (closingTimer !== undefined) {
      clearTimeout(closingTimer);
      this.closing.delete(channel);
    }

    this.handlers.set(channel, handler);
    const queued = this.unclaimed.get(channel);

    if (queued) {
      this.unclaimed.delete(channel);

      for (const frame of queued) {
        this.unclaimedBytes = Math.max(0, this.unclaimedBytes - frame.payload.byteLength);
      }

      this.deliver(channel, queued);
    }
  }

  /** Sends `Close` and drops late frames until the peer's `Close` or the grace period ends. */
  releaseChannel(channel: number): void {
    this.handlers.delete(channel);
    this.dropUnclaimed(channel);

    if (!this.isLive || this.closing.has(channel)) {
      return;
    }

    const timer = setTimeout(() => this.closing.delete(channel), this.closingGraceMs);

    timer.unref?.();
    this.closing.set(channel, timer);

    try {
      this.writer?.close(channel);
    } catch {
      // Core already gone.
    }
  }

  isClosing(channel: number): boolean {
    return this.closing.has(channel);
  }

  sendData(channel: number, bytes: Uint8Array): void {
    if (bytes.byteLength === 0) {
      return;
    }

    if (!this.isLive || !this.writer) {
      throw new HcRpcError('hc connection is not live', 'core_lost');
    }

    this.writer.data(channel, bytes);
  }

  sendCredit(channel: number, bytes: number): void {
    if (this.isLive && bytes > 0 && this.handlers.has(channel)) {
      try {
        this.writer?.credit(channel, bytes);
      } catch {
        // Core died between read and credit.
      }
    }
  }

  sendFocus(channel: number, gained: boolean): void {
    if (this.isLive) {
      this.writer?.focus(channel, gained);
    }
  }

  /** Throws `HcProtocolError` unless the channel is a registered take channel. */
  sendResize(channel: number, cols: number, rows: number): void {
    if (this.isLive) {
      this.writer?.resize(channel, cols, rows);
    }
  }

  // ---- Lifecycle ----

  private setState(next: HcState): void {
    const prev = this.stateValue;

    if (prev === next) {
      return;
    }

    this.stateValue = next;
    this.opts.onState?.(next, prev);
  }

  private async connectOnce(): Promise<void> {
    if (this.stopped) {
      return;
    }

    this.generation += 1;
    const gen = this.generation;

    this.setState('Spawning');

    const argv = [this.opts.hcBin, 'connect'];

    if (this.opts.session) {
      argv.push('--session', this.opts.session);
    }

    let duplex: HcDuplex;

    try {
      duplex = this.spawner(argv, buildHcEnv(this.opts.env ?? process.env));
    } catch (error) {
      const code = (error as { code?: unknown })?.code;
      const message = error instanceof Error ? error.message : String(error);

      this.fail(gen, new SpawnFailure(message, code === 'ENOENT'));

      return;
    }

    this.connects += 1;
    this.duplex = duplex;
    this.decoder = new HcFrameDecoder();
    this.helloBuf = new Uint8Array(0);
    this.writer = new FrameWriter(duplex.writable, (ch) => this.modeOf(ch));
    this.setState('Hello');

    const helloDone = new Promise<true>((resolve, reject) => {
      this.helloResolve = resolve;
      this.helloReject = reject;
    });
    const helloTimer = setTimeout(() => {
      this.helloReject?.(new Error(`hc hello timed out after ${this.helloTimeoutMs}ms`));
    }, this.helloTimeoutMs);

    helloTimer.unref?.();
    void this.pump(duplex.readable, gen);
    void duplex.exited.then((code) => {
      this.fail(gen, new Error(`hc connect exited with code ${code}`));
    });

    try {
      const hello = {
        jsonrpc: '2.0',
        id: 0,
        method: 'hello',
        params: { framed: true, generation: HC_GENERATION },
      };

      this.writer.writeRaw(textEncoder.encode(`${JSON.stringify(hello)}\n`));
      await helloDone;
    } catch (error) {
      this.fail(gen, error instanceof Error ? error : new Error(String(error)));

      return;
    } finally {
      clearTimeout(helloTimer);
      this.helloResolve = null;
      this.helloReject = null;
    }

    if (gen !== this.generation) {
      return;
    }

    this.setState('Subscribing');

    let snapshot: HcSubscribeResult;

    try {
      const res = await this.call<Record<string, unknown>>(
        'events.subscribe',
        this.opts.subscribeParams ?? {}
      );

      snapshot = {
        channel: typeof res.channel === 'number' ? res.channel : null,
        seq: typeof res.seq === 'number' ? res.seq : 0,
        terminals: Array.isArray(res.terminals)
          ? (res.terminals as Array<Record<string, unknown>>)
          : [],
      };
    } catch (error) {
      this.fail(gen, error instanceof Error ? error : new Error(String(error)));

      return;
    }

    if (gen !== this.generation) {
      return;
    }

    if (snapshot.channel !== null) {
      this.eventsChannel = snapshot.channel;
      this.eventsPartial = '';
      this.claimChannel(snapshot.channel, {
        mode: 'events',
        onFrames: (frames) => this.handleEventFrames(snapshot.channel!, frames),
        onClose: () => {
          this.fail(gen, new Error('events channel closed by core'));
        },
      });
    }

    this.liveSince = Date.now();
    this.setState('Live');
    this.opts.onLive?.(snapshot);
  }

  private modeOf(channel: number): ChannelMode | undefined {
    if (channel === 0) {
      return 'control';
    }

    return this.handlers.get(channel)?.mode;
  }

  private armSilenceTimer(gen: number): void {
    if (this.silenceTimer !== null) {
      return;
    }

    const wait = Math.max(10, this.lastRxAt + this.silenceTimeoutMs - Date.now());

    this.silenceTimer = setTimeout(() => {
      this.silenceTimer = null;

      if (gen !== this.generation || this.stateValue === 'Down') {
        return;
      }

      if (Date.now() - this.lastRxAt >= this.silenceTimeoutMs) {
        this.fail(gen, new Error(`hc silent for ${this.silenceTimeoutMs}ms`));
      } else {
        this.armSilenceTimer(gen);
      }
    }, wait);
    this.silenceTimer.unref?.();
  }

  private async pump(readable: ReadableStream<Uint8Array>, gen: number): Promise<void> {
    const reader = readable.getReader();

    this.lastRxAt = Date.now();
    this.armSilenceTimer(gen);

    try {
      for (;;) {
        const { done, value } = await reader.read();

        if (gen !== this.generation) {
          await reader.cancel().catch(() => {});

          return;
        }

        if (done) {
          this.fail(gen, new Error('hc connect stdout closed (EOF)'));

          return;
        }

        if (value && value.byteLength > 0) {
          this.lastRxAt = Date.now();
          this.onBytes(value, gen);
        }
      }
    } catch (error) {
      this.fail(gen, error instanceof Error ? error : new Error(String(error)));
    }
  }

  private onBytes(chunk: Uint8Array, gen: number): void {
    if (this.stateValue === 'Hello') {
      const joined = new Uint8Array(this.helloBuf.byteLength + chunk.byteLength);

      joined.set(this.helloBuf, 0);
      joined.set(chunk, this.helloBuf.byteLength);

      const nl = joined.indexOf(10);

      if (nl < 0) {
        if (joined.byteLength > MAX_HELLO_LINE_BYTES) {
          this.helloReject?.(new Error('hc hello reply exceeded maximum line size'));
        }

        this.helloBuf = joined;

        return;
      }

      this.helloBuf = new Uint8Array(0);

      try {
        const reply = JSON.parse(new TextDecoder().decode(joined.subarray(0, nl))) as {
          error?: { message?: string; data?: { kind?: string } };
        };

        if (reply.error) {
          // A generation reject is not transient: back off like a missing binary.
          this.helloReject?.(new SpawnFailure(reply.error.message ?? 'hello rejected', true));

          return;
        }
      } catch {
        this.helloReject?.(new Error('hc hello reply was not JSON'));

        return;
      }

      this.helloResolve?.(true);

      // Bytes after the reply's first newline are already frames.
      const rest = joined.subarray(nl + 1);

      if (rest.byteLength > 0) {
        this.decodeAndDispatch(rest, gen);
      }

      return;
    }

    this.decodeAndDispatch(chunk, gen);
  }

  private decodeAndDispatch(chunk: Uint8Array, gen: number): void {
    let frames: HcFrame[];

    try {
      frames = this.decoder.push(chunk);
    } catch (error) {
      this.fail(gen, error instanceof HcProtocolError ? error : new Error(String(error)));

      return;
    }

    this.framesIn += frames.length;

    // Group by channel for same-tick coalescing; replies on channel 0 are handled in order.
    const batches = new Map<number, HcFrame[]>();

    for (const frame of frames) {
      if (frame.channel === 0) {
        if (frame.kind === FrameKind.Data) {
          this.handleReply(frame.payload);
        }

        continue;
      }

      let list = batches.get(frame.channel);

      if (!list) {
        list = [];
        batches.set(frame.channel, list);
      }

      list.push(frame);
    }

    for (const [channel, list] of batches) {
      if (this.closing.has(channel)) {
        this.droppedClosingFrames += list.length;

        if (list.some((f) => f.kind === FrameKind.Close)) {
          clearTimeout(this.closing.get(channel)!);
          this.closing.delete(channel);
        }

        continue;
      }

      if (this.handlers.has(channel)) {
        this.deliver(channel, list);
      } else {
        this.enqueueUnclaimed(channel, list);
      }
    }
  }

  private deliver(channel: number, frames: HcFrame[]): void {
    const handler = this.handlers.get(channel);

    if (!handler) {
      return;
    }

    let run: HcFrame[] = [];

    for (const frame of frames) {
      if (frame.kind !== FrameKind.Close) {
        run.push(frame);
        continue;
      }

      if (run.length > 0) {
        safeCall(() => handler.onFrames(run));
        run = [];
      }

      this.handlers.delete(channel);
      safeCall(() => handler.onClose(parseCloseReason(frame.payload)));

      return;
    }

    if (run.length > 0) {
      safeCall(() => handler.onFrames(run));
    }
  }

  private enqueueUnclaimed(channel: number, frames: HcFrame[]): void {
    let queued = this.unclaimed.get(channel);

    if (!queued) {
      if (this.unclaimed.size >= MAX_UNCLAIMED_CHANNELS) {
        const oldest = this.unclaimed.keys().next().value;

        if (oldest !== undefined) {
          this.dropUnclaimed(oldest);
        }
      }

      queued = [];
      this.unclaimed.set(channel, queued);
    }

    for (const frame of frames) {
      if (
        queued.length >= MAX_UNCLAIMED_FRAMES_PER_CHANNEL ||
        this.unclaimedBytes + frame.payload.byteLength > MAX_UNCLAIMED_TOTAL_BYTES
      ) {
        return;
      }

      // Unclaimed payloads outlive this pipe read, so detach them from the chunk.
      queued.push({ ...frame, payload: frame.payload.slice() });
      this.unclaimedBytes += frame.payload.byteLength;
    }
  }

  private dropUnclaimed(channel: number): void {
    const queued = this.unclaimed.get(channel);

    if (!queued) {
      return;
    }

    for (const frame of queued) {
      this.unclaimedBytes = Math.max(0, this.unclaimedBytes - frame.payload.byteLength);
    }

    this.unclaimed.delete(channel);
  }

  private handleEventFrames(channel: number, frames: HcFrame[]): void {
    for (const frame of frames) {
      if (frame.kind !== FrameKind.Data || frame.payload.byteLength === 0) {
        continue;
      }

      // The events channel is credited on receipt and is never tied to a WS client.
      this.sendCredit(channel, frame.payload.byteLength);
      this.eventsPartial += this.eventsDecoder.decode(frame.payload, { stream: true });

      const lines = this.eventsPartial.split('\n');

      this.eventsPartial = lines.pop() ?? '';

      for (const line of lines) {
        const trimmed = line.trim();

        if (!trimmed) {
          continue;
        }

        let msg: unknown;

        try {
          msg = JSON.parse(trimmed);
        } catch {
          continue;
        }

        if (msg && typeof msg === 'object') {
          safeCall(() => this.opts.onMessage?.(msg as Record<string, unknown>));
        }
      }
    }
  }

  private call<T = Record<string, unknown>>(
    method: string,
    params: Record<string, unknown>,
    timeoutMs: number = this.rpcTimeoutMs
  ): Promise<T> {
    if (!HC_RPC_ALLOWLIST.has(method)) {
      return Promise.reject(new HcRpcError(`hc RPC '${method}' is not allowlisted`, 'forbidden'));
    }

    const writable = this.stateValue === 'Live' || this.stateValue === 'Subscribing';

    if (!writable || !this.writer) {
      return Promise.reject(new HcRpcError('hc connection is not live', 'unavailable'));
    }

    const id = this.nextId++;
    const payload = textEncoder.encode(JSON.stringify({ jsonrpc: '2.0', id, method, params }));

    return new Promise<T>((resolve, reject) => {
      let timer: ReturnType<typeof setTimeout> | null = null;

      if (timeoutMs > 0 && Number.isFinite(timeoutMs)) {
        timer = setTimeout(() => {
          if (this.pending.delete(id)) {
            if (method === 'terminal.attach') {
              this.timedOutAttachIds.add(id);

              if (this.timedOutAttachIds.size > 256) {
                const oldest = this.timedOutAttachIds.values().next().value;

                if (oldest !== undefined) {
                  this.timedOutAttachIds.delete(oldest);
                }
              }
            }

            reject(new HcRpcError(`hc RPC '${method}' timed out after ${timeoutMs}ms`, 'timeout'));
          }
        }, timeoutMs);
        timer.unref?.();
      }

      this.pending.set(id, {
        method,
        resolve: resolve as (value: unknown) => void,
        reject,
        timer,
      });

      try {
        this.writer!.data(0, payload);
      } catch (error) {
        if (timer) {
          clearTimeout(timer);
        }

        this.pending.delete(id);
        reject(error instanceof Error ? error : new Error(String(error)));
      }
    });
  }

  private handleReply(payload: Uint8Array): void {
    let message: {
      id?: number | null;
      result?: unknown;
      error?: { message?: string; data?: { kind?: string; hint?: string } };
    };

    try {
      message = JSON.parse(new TextDecoder().decode(payload));
    } catch {
      return;
    }

    if (typeof message.id !== 'number') {
      return;
    }

    const pending = this.pending.get(message.id);

    if (!pending) {
      if (this.timedOutAttachIds.delete(message.id) && message.result) {
        const lateChannel = (message.result as { channel?: unknown }).channel;

        if (typeof lateChannel === 'number' && Number.isInteger(lateChannel)) {
          this.releaseChannel(lateChannel);
        }
      }

      return;
    }

    this.pending.delete(message.id);

    if (pending.timer) {
      clearTimeout(pending.timer);
    }

    if (message.error) {
      pending.reject(
        new HcRpcError(
          message.error.message ?? `${pending.method} failed`,
          message.error.data?.kind,
          message.error.data?.hint
        )
      );
    } else {
      pending.resolve(message.result ?? {});
    }
  }

  private teardown(error: Error): void {
    const duplex = this.duplex;

    this.duplex = null;

    if (this.writer) {
      this.resizeFramesTotal += this.writer.stats.resizeFramesSent;
      this.writer = null;
    }

    this.helloReject?.(error);

    if (duplex) {
      try {
        duplex.kill();
      } catch {
        // Already exited.
      }
    }

    if (this.silenceTimer !== null) {
      clearTimeout(this.silenceTimer);
      this.silenceTimer = null;
    }

    for (const pending of this.pending.values()) {
      if (pending.timer) {
        clearTimeout(pending.timer);
      }

      pending.reject(new HcRpcError(error.message, 'unavailable'));
    }

    this.pending.clear();
    this.timedOutAttachIds.clear();

    for (const timer of this.closing.values()) {
      clearTimeout(timer);
    }

    this.closing.clear();
    this.unclaimed.clear();
    this.unclaimedBytes = 0;
    this.decoder.reset();
    this.eventsChannel = null;
    this.eventsPartial = '';
    this.eventsDecoder = new TextDecoder();

    const handlers = Array.from(this.handlers.values());

    this.handlers.clear();

    for (const handler of handlers) {
      if (handler.mode !== 'events') {
        safeCall(() => handler.onClose({ reason: 'core_lost' }));
      }
    }
  }

  private fail(gen: number, error: Error): void {
    if (gen !== this.generation || this.stateValue === 'Down') {
      return;
    }

    // Invalidate this generation so late pump/exit callbacks are ignored.
    this.generation += 1;
    this.failures += 1;
    this.lastError = error.message;

    const liveFor = this.liveSince === null ? 0 : Date.now() - this.liveSince;

    this.liveSince = null;
    this.teardown(error);
    this.setState('Down');
    safeCall(() => this.opts.onDown?.(error));

    if (this.stopped || this.opts.autoReconnect === false) {
      return;
    }

    let delay: number;

    if (error instanceof SpawnFailure && error.longBackoff) {
      delay = this.backoff.missingBinMs;
    } else {
      if (liveFor >= this.backoff.resetAfterMs) {
        this.attempt = 0;
      }

      const raw = Math.min(this.backoff.capMs, this.backoff.baseMs * 2 ** this.attempt);
      const jitter = 1 + (this.random() * 2 - 1) * this.backoff.jitter;

      delay = Math.max(0, Math.round(raw * jitter));
      this.attempt += 1;
    }

    this.reconnectTimer = setTimeout(() => {
      this.reconnectTimer = null;
      void this.connectOnce();
    }, delay);
    this.reconnectTimer.unref?.();
  }

  /** Exposed for tests: the delay the next failure would schedule (without jitter). */
  nextBackoffBaseMs(): number {
    return Math.min(this.backoff.capMs, this.backoff.baseMs * 2 ** this.attempt);
  }
}

function safeCall(fn: () => void): void {
  try {
    fn();
  } catch {
    // Isolate handler failures from the demux loop.
  }
}

function parseCloseReason(payload: Uint8Array): unknown {
  if (payload.byteLength === 0) {
    return null;
  }

  try {
    return JSON.parse(new TextDecoder().decode(payload));
  } catch {
    return null;
  }
}
