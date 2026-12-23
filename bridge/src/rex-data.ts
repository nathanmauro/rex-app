// Rex rev-37 terminal data stream client (rex.data.terminal.v1).
// Implements HELLO (17B), RESUME (25B), WELCOME (32B), REJECT (2B), exact byte counting across
// GHOSTSNP + APC + VT, and the §1.3 byte-exact authenticated APC automaton (`TerminalStreamFramer`):
//   ground -> prefix(1..6) -> nonce(d) -> body (MAX_APC_BYTES = 65536 after auth) -> bodyEsc.
// Rejected candidates flush and reprocess the offending byte in `ground`, guaranteeing
// chunk-partition invariance and zero false swallows on raw 0x1b 0x5f bytes inside GHOSTSNP.

import { buildRexControlUrl } from './rex-client.ts';
import { RawWebSocket } from './ws-client.ts';

export const REX_DATA_SUBPROTOCOL = 'rex.data.terminal.v1';

export const DATA_MSG_HELLO = 0x01;
export const DATA_MSG_RESUME = 0x02;
export const DATA_MSG_WELCOME = 0x81;
export const DATA_MSG_REJECT = 0x82;

export const REJECT_REASONS: Record<number, string> = {
  0x01: 'bad_or_expired_ticket_or_token',
  0x02: 'duplicate_stream',
  0x03: 'closed_or_undercount',
  0x04: 'rate_limited',
  0x05: 'malformed_or_overcount',
  0x06: 'internal_error',
  0x07: 'wrong_subprotocol',
};

const GHOSTSNP_MAGIC = new Uint8Array([0x47, 0x48, 0x4f, 0x53, 0x54, 0x53, 0x4e, 0x50]); // "GHOSTSNP"

// P := 1B 5F 72 65 78 31 3B ("ESC _ rex1;")
export const APC_PREFIX_BYTES = new Uint8Array([0x1b, 0x5f, 0x72, 0x65, 0x78, 0x31, 0x3b]);
const ESC = 0x1b;
const ST_TERM = 0x5c; // '\'
const SEMICOLON = 0x3b; // ';'
const ASCII_ZERO = 0x30;
const ASCII_NINE = 0x39;
const MAX_NONCE_DIGITS = 20;
const MAX_UINT64 = 18446744073709551615n;

export const MAX_APC_BYTES = 65_536;
export const MAX_RESUME_WINDOW_MS = 55_000;
export const DUPLICATE_STREAM_BACKOFF_MS: readonly number[] = [100, 200, 400, 800, 800];
const KNOWN_LIVE_APC_TYPES = new Set<string>(['resize', 'theme', 'child_exited']);

export interface DataWelcome {
  reconnectToken: Uint8Array; // 16 bytes
  resumeTtlMs: number;
  channelNonce: bigint;
}

export interface DataReject {
  reasonCode: number;
  reason: string;
}

export interface RexApcMessage {
  type: string;
  cols?: number;
  rows?: number;
  cell_width_px?: number;
  cell_height_px?: number;
  owner?: string | null;
  exit_code?: number;
  signal?: string;
  [key: string]: unknown;
}

export function decodeBase64UrlTicket(ticket: string): Uint8Array {
  const normalized = ticket.replace(/-/g, '+').replace(/_/g, '/');
  const padLen = (4 - (normalized.length % 4)) % 4;
  const padded = normalized + '='.repeat(padLen);
  const bytes = Buffer.from(padded, 'base64');

  if (bytes.length !== 16) {
    throw new Error(`Expected 16-byte Rex data ticket, got ${bytes.length} bytes`);
  }

  return new Uint8Array(bytes.buffer, bytes.byteOffset, 16);
}

/** Encodes HELLO (17 B): [0x01][16B ticket]. */
export function encodeDataHello(ticket: Uint8Array): Uint8Array {
  if (ticket.byteLength !== 16) {
    throw new Error(`HELLO ticket must be 16 bytes, got ${ticket.byteLength}`);
  }

  const out = new Uint8Array(17);

  out[0] = DATA_MSG_HELLO;
  out.set(ticket, 1);

  return out;
}

/** Encodes RESUME (25 B): [0x02][16B reconnect_token][u64le exact_bytes_consumed]. */
export function encodeDataResume(reconnectToken: Uint8Array, bytesConsumed: bigint): Uint8Array {
  if (reconnectToken.byteLength !== 16) {
    throw new Error(`RESUME token must be 16 bytes, got ${reconnectToken.byteLength}`);
  }

  const out = new Uint8Array(25);

  out[0] = DATA_MSG_RESUME;
  out.set(reconnectToken, 1);
  const view = new DataView(out.buffer, out.byteOffset, out.byteLength);

  view.setBigUint64(17, bytesConsumed, true);

  return out;
}

/** Decodes WELCOME (32 B) or REJECT (2 B). */
export function decodeDataHandshake(
  frame: Uint8Array
): { kind: 'welcome'; welcome: DataWelcome } | { kind: 'reject'; reject: DataReject } {
  if (frame.byteLength === 0) {
    throw new Error('Empty rex.data.terminal.v1 handshake frame');
  }

  const tag = frame[0]!;

  if (tag === DATA_MSG_WELCOME) {
    if (frame.byteLength !== 32) {
      throw new Error(`WELCOME frame must be 32 bytes, got ${frame.byteLength}`);
    }

    const view = new DataView(frame.buffer, frame.byteOffset, frame.byteLength);
    const reconnectToken = frame.slice(1, 17);
    const resumeTtlMs = view.getUint32(20, true);
    const channelNonce = view.getBigUint64(24, true);

    if (channelNonce === 0n) {
      throw new Error('WELCOME channel_nonce must be non-zero');
    }

    return {
      kind: 'welcome',
      welcome: { reconnectToken, resumeTtlMs, channelNonce },
    };
  }

  if (tag === DATA_MSG_REJECT) {
    if (frame.byteLength < 2) {
      throw new Error(`REJECT frame must be 2 bytes, got ${frame.byteLength}`);
    }

    const reasonCode = frame[1]!;

    return {
      kind: 'reject',
      reject: {
        reasonCode,
        reason: REJECT_REASONS[reasonCode] ?? `unknown_${reasonCode}`,
      },
    };
  }

  throw new Error(`Unexpected rex.data.terminal.v1 handshake tag: 0x${tag.toString(16)}`);
}

export interface StreamParserEvents {
  onVt: (chunk: Uint8Array) => void;
  onApc: (apc: RexApcMessage) => void;
  onDroppedApc?: (reason: string) => void;
  onUnknownApc?: (apc: RexApcMessage) => void;
  onProtocolViolation?: (reason: string) => void;
  onSnapshotSkipped?: (bytesSkipped: bigint) => void;
  onSnapshotBytes?: (chunk: Uint8Array) => void;
}

type FramerState = 'ground' | 'prefix' | 'nonce' | 'body' | 'bodyEsc';

export interface TerminalStreamFramerOptions {
  initialBytes?: bigint;
  alreadyLive?: boolean;
  maxApcBytes?: number;
}

/**
 * Byte-exact §1.3 stateful framer for post-WELCOME bytes on `rex.data.terminal.v1`.
 *
 * - Counts EVERY raw byte fed (including snapshot, held candidate bytes, APCs, and VT) for RESUME.
 * - Starts in `seeking` (unless `alreadyLive: true`), discarding bytes (or teeing to
 *   `onSnapshotBytes`) until the first authenticated `resize` APC. `GHOSTSNP` magic is recorded
 *   for telemetry only.
 * - Authenticates `ESC _ rex1;<nonce>;<json> ESC \` strictly against `epoch.nonces`, charging
 *   `MAX_APC_BYTES` (65,536) ONLY after nonce authentication succeeds.
 * - Reprocesses every offending byte in `ground` on rejection, guaranteeing chunk-partition
 *   invariance and passing unauthenticated look-alikes through verbatim in `live` mode.
 */
export class TerminalStreamFramer {
  private readonly nonces = new Set<bigint>();
  private readonly events: StreamParserEvents;
  private readonly decoder = new TextDecoder('utf-8', { fatal: false });
  private readonly maxApcBytes: number;

  private totalBytes = 0n;
  private phase: 'seeking' | 'live' = 'seeking';
  private state: FramerState = 'ground';
  private prefixLen = 0;
  private nonceDigits = '';
  private held: Uint8Array = new Uint8Array(64);
  private heldLen = 0;
  private bodyStart = 0;

  private magicChecked = 0;
  private magicMatches = true;
  private droppedApcCount = 0;
  private protocolViolated = false;

  constructor(
    channelNonce: bigint | Iterable<bigint>,
    events: StreamParserEvents,
    opts?: TerminalStreamFramerOptions
  ) {
    if (typeof channelNonce === 'bigint') {
      this.addNonce(channelNonce);
    } else {
      for (const n of channelNonce) {
        this.addNonce(n);
      }
    }

    if (this.nonces.size === 0) {
      throw new Error('At least one non-zero channelNonce is required');
    }

    const cap = opts?.maxApcBytes ?? MAX_APC_BYTES;

    if (!Number.isInteger(cap) || cap <= 0) {
      throw new Error(`maxApcBytes must be a positive integer (got ${cap})`);
    }

    this.maxApcBytes = cap;
    this.events = events;
    this.totalBytes = opts?.initialBytes ?? 0n;

    if (opts?.alreadyLive) {
      this.phase = 'live';
    }
  }

  /** Registers an additional epoch nonce (e.g. rotated across a RESUME WELCOME). */
  addNonce(nonce: bigint): void {
    if (nonce <= 0n || nonce > MAX_UINT64) {
      throw new Error('channelNonce must be a non-zero uint64');
    }

    this.nonces.add(nonce);
  }

  get bytesConsumed(): bigint {
    return this.totalBytes;
  }

  get isLive(): boolean {
    return this.phase === 'live';
  }

  get currentPhase(): 'seeking' | 'live' {
    return this.phase;
  }

  get sawGhostsnpMagic(): boolean {
    return this.magicChecked === GHOSTSNP_MAGIC.byteLength && this.magicMatches;
  }

  get droppedApcs(): number {
    return this.droppedApcCount;
  }

  get hasProtocolViolation(): boolean {
    return this.protocolViolated;
  }

  push(chunk: Uint8Array): void {
    if (chunk.byteLength === 0) {
      return;
    }

    // Telemetry check for leading GHOSTSNP magic (does not gate phase transition).
    if (this.magicChecked < GHOSTSNP_MAGIC.byteLength) {
      const toCheck = Math.min(chunk.byteLength, GHOSTSNP_MAGIC.byteLength - this.magicChecked);

      for (let i = 0; i < toCheck; i += 1) {
        if (chunk[i] !== GHOSTSNP_MAGIC[this.magicChecked + i]) {
          this.magicMatches = false;
        }
      }

      this.magicChecked += toCheck;
    }

    // Count EVERY byte received post-WELCOME, including held bytes, snapshot, APCs, and VT.
    this.totalBytes += BigInt(chunk.byteLength);

    if (this.protocolViolated) {
      return;
    }

    const outParts: Uint8Array[] = [];
    let outLen = 0;
    let outScratch: number[] = [];

    const flushScratch = () => {
      if (outScratch.length > 0) {
        outParts.push(new Uint8Array(outScratch));
        outLen += outScratch.length;
        outScratch = [];
      }
    };

    const flushOut = () => {
      flushScratch();

      if (outLen === 0) {
        return;
      }

      const combined = outParts.length === 1 ? outParts[0]! : concatByteList(outParts, outLen);

      outParts.length = 0;
      outLen = 0;

      if (this.phase === 'live') {
        this.events.onVt(combined);
      } else if (this.events.onSnapshotBytes) {
        this.events.onSnapshotBytes(combined);
      }
    };

    const emitSpan = (slice: Uint8Array) => {
      if (slice.byteLength === 0) {
        return;
      }

      if (this.phase === 'live' || this.events.onSnapshotBytes) {
        flushScratch();
        outParts.push(slice.slice());
        outLen += slice.byteLength;
      }
    };

    const emitByte = (b: number) => {
      if (this.phase === 'live' || this.events.onSnapshotBytes) {
        outScratch.push(b);
      }
    };

    const flushHeld = (count: number) => {
      if (count > 0 && (this.phase === 'live' || this.events.onSnapshotBytes)) {
        flushScratch();
        outParts.push(this.held.slice(0, count));
        outLen += count;
      }

      this.heldLen = 0;
      this.bodyStart = 0;
      this.prefixLen = 0;
      this.nonceDigits = '';
    };

    let idx = 0;

    while (idx < chunk.byteLength) {
      // Fast path in ground state: skip contiguous non-ESC spans in bulk.
      if (this.state === 'ground') {
        const escIdx = chunk.indexOf(ESC, idx);

        if (escIdx === -1) {
          emitSpan(chunk.subarray(idx));
          break;
        }

        if (escIdx > idx) {
          emitSpan(chunk.subarray(idx, escIdx));
        }

        this.ensureHeldCapacity(1);
        this.held[0] = ESC;
        this.heldLen = 1;
        this.prefixLen = 1;
        this.state = 'prefix';
        idx = escIdx + 1;
        continue;
      }

      const b = chunk[idx]!;

      idx += 1;

      for (;;) {
        if (this.state === 'ground') {
          if (b === ESC) {
            this.ensureHeldCapacity(1);
            this.held[0] = ESC;
            this.heldLen = 1;
            this.prefixLen = 1;
            this.state = 'prefix';
          } else {
            emitByte(b);
          }

          break;
        }

        if (this.state === 'prefix') {
          if (b === APC_PREFIX_BYTES[this.prefixLen]) {
            this.pushHeld(b);
            this.prefixLen += 1;

            if (this.prefixLen === APC_PREFIX_BYTES.length) {
              this.nonceDigits = '';
              this.state = 'nonce';
            }

            break;
          }

          flushHeld(this.heldLen);
          this.state = 'ground';
          continue;
        }

        if (this.state === 'nonce') {
          if (b >= ASCII_ZERO && b <= ASCII_NINE) {
            const isLeadingZero = this.nonceDigits.length === 0 && b === ASCII_ZERO;

            if (!isLeadingZero && this.nonceDigits.length < MAX_NONCE_DIGITS) {
              this.pushHeld(b);
              this.nonceDigits += String.fromCharCode(b);
              break;
            }

            this.droppedApcCount += 1;
            this.events.onDroppedApc?.('invalid_nonce_format');
            flushHeld(this.heldLen);
            this.state = 'ground';
            continue;
          }

          if (b === SEMICOLON && this.nonceDigits.length > 0) {
            const parsed = BigInt(this.nonceDigits);

            if (this.nonces.has(parsed)) {
              this.pushHeld(b);
              this.bodyStart = this.heldLen;
              this.state = 'body';
              break;
            }

            this.droppedApcCount += 1;
            this.events.onDroppedApc?.('nonce_mismatch');
            flushHeld(this.heldLen);
            this.state = 'ground';
            continue;
          }

          this.droppedApcCount += 1;
          this.events.onDroppedApc?.(b === SEMICOLON ? 'malformed_apc' : 'invalid_nonce_format');
          flushHeld(this.heldLen);
          this.state = 'ground';
          continue;
        }

        if (this.state === 'body') {
          if (b === ESC) {
            this.pushHeld(ESC);
            this.state = 'bodyEsc';
            break;
          }

          const bodyLen = this.heldLen - this.bodyStart;

          if (bodyLen < this.maxApcBytes) {
            this.pushHeld(b);
            break;
          }

          this.droppedApcCount += 1;
          this.events.onDroppedApc?.('apc_too_large');
          flushHeld(this.heldLen);
          this.state = 'ground';
          continue;
        }

        // state === 'bodyEsc'
        if (b === ST_TERM) {
          const bodyCopy = this.held.slice(this.bodyStart, this.heldLen - 1);

          this.heldLen = 0;
          this.bodyStart = 0;
          this.prefixLen = 0;
          this.nonceDigits = '';
          this.state = 'ground';
          // Preserve strict stream order between VT emitted before this APC and the APC itself.
          flushOut();
          this.finalize(bodyCopy);

          if (this.protocolViolated) {
            return;
          }

          break;
        }

        // Unterminated candidate: flush everything except the trailing ESC, then reprocess ESC and b.
        this.droppedApcCount += 1;
        this.events.onDroppedApc?.('unterminated_apc');
        flushHeld(this.heldLen - 1);
        this.ensureHeldCapacity(1);
        this.held[0] = ESC;
        this.heldLen = 1;
        this.prefixLen = 1;
        this.state = 'prefix';
        continue;
      }
    }

    flushOut();
  }

  private ensureHeldCapacity(needed: number): void {
    if (needed <= this.held.byteLength) {
      return;
    }

    const maxCap = APC_PREFIX_BYTES.byteLength + MAX_NONCE_DIGITS + 1 + this.maxApcBytes + 1;
    let nextCap = this.held.byteLength * 2;

    while (nextCap < needed) {
      nextCap *= 2;
    }

    const next = new Uint8Array(Math.min(maxCap, nextCap));

    if (this.heldLen > 0) {
      next.set(this.held.subarray(0, this.heldLen), 0);
    }

    this.held = next;
  }

  private pushHeld(b: number): void {
    this.ensureHeldCapacity(this.heldLen + 1);
    this.held[this.heldLen] = b;
    this.heldLen += 1;
  }

  private finalize(body: Uint8Array): void {
    const jsonText = this.decoder.decode(body);
    let parsed: RexApcMessage;

    try {
      const value = JSON.parse(jsonText) as unknown;

      if (!value || typeof value !== 'object' || Array.isArray(value)) {
        this.droppedApcCount += 1;
        this.events.onDroppedApc?.('apc_not_object');

        if (this.phase === 'seeking') {
          this.protocolViolated = true;
          this.events.onProtocolViolation?.('Authenticated APC body is not a JSON object');
        }

        return;
      }

      const rec = value as Record<string, unknown>;

      if (typeof rec.type !== 'string' || rec.type.length === 0) {
        this.droppedApcCount += 1;
        this.events.onDroppedApc?.('apc_missing_type');

        if (this.phase === 'seeking') {
          this.protocolViolated = true;
          this.events.onProtocolViolation?.('Authenticated APC body is missing "type"');
        }

        return;
      }

      parsed = value as RexApcMessage;
    } catch {
      this.droppedApcCount += 1;
      this.events.onDroppedApc?.('apc_invalid_json');

      if (this.phase === 'seeking') {
        this.protocolViolated = true;
        this.events.onProtocolViolation?.('Authenticated APC body contains invalid JSON');
      }

      return;
    }

    if (this.phase === 'seeking') {
      if (parsed.type === 'resize' && isValidResizeApc(parsed)) {
        this.phase = 'live';
        this.events.onApc(parsed);
        this.events.onSnapshotSkipped?.(this.totalBytes);

        return;
      }

      this.protocolViolated = true;
      this.droppedApcCount += 1;

      if (parsed.type === 'resize') {
        this.events.onDroppedApc?.('invalid_seeking_resize');
        this.events.onProtocolViolation?.(
          'Initial resize APC while seeking requires positive integer cols and rows'
        );
      } else {
        this.events.onDroppedApc?.('unexpected_seeking_apc');
        this.events.onProtocolViolation?.(
          `Unexpected authenticated APC "${parsed.type}" while seeking initial resize`
        );
      }

      return;
    }

    if (KNOWN_LIVE_APC_TYPES.has(parsed.type)) {
      this.events.onApc(parsed);

      return;
    }

    // Live unknown authenticated APC types are swallowed and logged.
    this.droppedApcCount += 1;
    this.events.onDroppedApc?.('unknown_apc_type');
    this.events.onUnknownApc?.(parsed);
  }
}

function isValidResizeApc(apc: RexApcMessage): boolean {
  return (
    typeof apc.cols === 'number' &&
    typeof apc.rows === 'number' &&
    Number.isInteger(apc.cols) &&
    Number.isInteger(apc.rows) &&
    apc.cols > 0 &&
    apc.rows > 0
  );
}

/** Backwards-compatible alias for `TerminalStreamFramer`. */
export const RexDataStreamParser = TerminalStreamFramer;

function concatByteList(parts: readonly Uint8Array[], totalLen: number): Uint8Array {
  const out = new Uint8Array(totalLen);
  let off = 0;

  for (const part of parts) {
    out.set(part, off);
    off += part.byteLength;
  }

  return out;
}

function defaultSleep(ms: number): Promise<void> {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

export interface RexTerminalStreamOptions {
  unixPath?: string;
  url?: string;
  fetchTicket: () => Promise<string>;
  onVt: (chunk: Uint8Array, consumedAfter: bigint) => void;
  onApc: (apc: RexApcMessage, consumedAfter: bigint) => void;
  onUnknownApc?: (apc: RexApcMessage) => void;
  onProtocolViolation?: (reason: string) => void;
  onSnapshotSkipped?: (bytesSkipped: bigint) => void;
  onError?: (error: Error) => void;
  onResumed?: () => void;
  onFreshConnect?: () => void;
  autoResume?: boolean;
  /** Backoff schedule (ms) used when Rex returns REJECT 0x02 duplicate_stream (default 100..800, 5 tries). */
  duplicateBackoffMs?: readonly number[];
  sleepFn?: (ms: number) => Promise<void>;
}

/**
 * Managed `rex.data.terminal.v1` stream for a single Rex block.
 * - Closes with WS `1000` ONLY on explicit `unsubscribe()`.
 * - Unclean drops while `live` attempt `RESUME` within `min(resume_ttl_ms, 55 s)` using the
 *   exact cumulative byte count and persisting the framer state across RESUME.
 * - Falls back to fresh `data.connect` on `REJECT 0x03` / `0x05`, seeking-phase drops, or
 *   protocol violations during snapshot seek.
 * - Retries `REJECT 0x02` (`duplicate_stream`) with 100–800 ms backoff (up to 5 tries).
 */
export class RexTerminalStream {
  private readonly options: RexTerminalStreamOptions;
  private readonly duplicateBackoffMs: readonly number[];
  private readonly sleepFn: (ms: number) => Promise<void>;
  private ws: RawWebSocket | null = null;
  private pendingWs: RawWebSocket | null = null;
  private parser: TerminalStreamFramer | null = null;
  private reconnectToken: Uint8Array | null = null;
  private resumeTtlMs = 60_000;
  private droppedAt: number | null = null;
  private unsubscribed = false;
  private generation = 0;
  private retryTimer: ReturnType<typeof setTimeout> | null = null;
  private retryAttempt = 0;

  constructor(options: RexTerminalStreamOptions) {
    this.options = options;
    this.duplicateBackoffMs = options.duplicateBackoffMs ?? DUPLICATE_STREAM_BACKOFF_MS;
    this.sleepFn = options.sleepFn ?? defaultSleep;
  }

  get bytesConsumed(): bigint {
    return this.parser?.bytesConsumed ?? 0n;
  }

  get isLive(): boolean {
    return this.parser?.isLive ?? false;
  }

  async start(): Promise<void> {
    this.unsubscribed = false;
    this.generation += 1;

    if (this.retryTimer) {
      clearTimeout(this.retryTimer);
      this.retryTimer = null;
    }

    const prevPending = this.pendingWs;

    this.pendingWs = null;

    if (prevPending) {
      prevPending.close(1000, 'superseded');
    }

    await this.connectFresh(this.generation);
  }

  private isStale(expectedGen: number): boolean {
    return this.unsubscribed || this.generation !== expectedGen;
  }

  private closeStaleSocket(ws: RawWebSocket): void {
    ws.handlers = {};
    ws.close(1000, 'unsubscribe');
  }

  /** Sends WS close 1000 to tell Rex server the stream is truly done. */
  unsubscribe(): void {
    this.unsubscribed = true;
    this.generation += 1;

    if (this.retryTimer) {
      clearTimeout(this.retryTimer);
      this.retryTimer = null;
    }

    const active = this.ws;

    this.ws = null;

    if (active) {
      active.handlers = {};
      active.close(1000, 'unsubscribe');
    }

    const pending = this.pendingWs;

    this.pendingWs = null;

    if (pending && pending !== active) {
      // Keep onClose attached so awaitHandshake clears its timeout as soon as the socket shuts.
      pending.close(1000, 'unsubscribe');
    }
  }

  /** Unclean drop preserving Rex's 60s buffer for RESUME. */
  dropUnclean(): void {
    const active = this.ws;

    if (active) {
      this.droppedAt = Date.now();
      active.destroy();
    }
  }

  private async openSocket(): Promise<RawWebSocket> {
    if (this.options.url) {
      return RawWebSocket.connect({
        url: buildRexControlUrl(this.options.url, '/api/data'),
        protocols: [REX_DATA_SUBPROTOCOL],
        maxMessageBytes: 2 * 1024 * 1024,
      });
    }

    if (!this.options.unixPath) {
      throw new Error('RexTerminalStream requires unixPath or url');
    }

    return RawWebSocket.connect({
      unixPath: this.options.unixPath,
      path: '/api/data',
      hostHeader: 'localhost',
      protocols: [REX_DATA_SUBPROTOCOL],
      maxMessageBytes: 2 * 1024 * 1024,
    });
  }

  private handleProtocolViolation(ws: RawWebSocket, reason: string): void {
    this.options.onProtocolViolation?.(reason);

    if (this.ws !== ws) {
      return;
    }

    this.generation += 1;
    this.ws = null;
    this.reconnectToken = null;
    this.parser = null;
    ws.handlers = {};
    ws.close(1000, 'protocol violation');

    if (!this.unsubscribed && this.options.autoResume !== false) {
      this.scheduleResume();
    }
  }

  private async connectFresh(expectedGen = this.generation): Promise<void> {
    const maxAttempts = this.duplicateBackoffMs.length;

    for (let attempt = 0; attempt <= maxAttempts; attempt += 1) {
      if (this.isStale(expectedGen)) {
        return;
      }

      let ticketStr: string;

      try {
        ticketStr = await this.options.fetchTicket();
      } catch (error) {
        if (this.isStale(expectedGen)) {
          return;
        }

        throw error;
      }

      if (this.isStale(expectedGen)) {
        return;
      }

      const ticket = decodeBase64UrlTicket(ticketStr);
      let ws: RawWebSocket;

      try {
        ws = await this.openSocket();
      } catch (error) {
        if (this.isStale(expectedGen)) {
          return;
        }

        throw error;
      }

      if (this.isStale(expectedGen)) {
        this.closeStaleSocket(ws);

        return;
      }

      this.pendingWs = ws;
      let result: Awaited<ReturnType<RexTerminalStream['awaitHandshake']>>;

      try {
        result = await this.awaitHandshake(ws, encodeDataHello(ticket));
      } catch (error) {
        if (this.isStale(expectedGen)) {
          this.closeStaleSocket(ws);

          return;
        }

        throw error;
      } finally {
        if (this.pendingWs === ws) {
          this.pendingWs = null;
        }
      }

      if (this.isStale(expectedGen)) {
        this.closeStaleSocket(ws);

        return;
      }

      const { handshake, trailing, wasClosed } = result;

      if (handshake.kind === 'reject') {
        ws.handlers = {};
        ws.destroy();

        if (
          handshake.reject.reasonCode === 0x02 &&
          attempt < maxAttempts &&
          !this.isStale(expectedGen)
        ) {
          const delayMs = this.duplicateBackoffMs[attempt] ?? 800;

          await this.sleepFn(delayMs);
          continue;
        }

        throw new Error(
          `Rex data HELLO rejected: ${handshake.reject.reason} (0x${handshake.reject.reasonCode.toString(16)})`
        );
      }

      this.reconnectToken = handshake.welcome.reconnectToken;
      this.resumeTtlMs = handshake.welcome.resumeTtlMs || 60_000;
      this.droppedAt = null;
      this.retryAttempt = 0;

      const framer = new TerminalStreamFramer(handshake.welcome.channelNonce, {
        onVt: (chunk) => this.options.onVt(chunk, framer.bytesConsumed),
        onApc: (apc) => this.options.onApc(apc, framer.bytesConsumed),
        onUnknownApc: (apc) => this.options.onUnknownApc?.(apc),
        onSnapshotSkipped: (skipped) => this.options.onSnapshotSkipped?.(skipped),
        onProtocolViolation: (reason) => this.handleProtocolViolation(ws, reason),
      });

      this.parser = framer;
      this.attachLiveHandlers(ws);

      for (const frame of trailing) {
        if (this.parser !== framer) {
          break;
        }

        framer.push(frame);
      }

      if (this.parser === framer) {
        this.options.onFreshConnect?.();
      }

      if ((wasClosed() || !ws.isOpen) && this.ws === ws) {
        this.handleLiveClose(ws);
      }

      return;
    }
  }

  private async connectResume(expectedGen = this.generation): Promise<void> {
    const token = this.reconnectToken;
    const prevParser = this.parser;
    const effectiveWindowMs = Math.min(this.resumeTtlMs, MAX_RESUME_WINDOW_MS);

    // Resume only from `live` phase within min(resume_ttl_ms, 55 s) (§1.3).
    if (
      !token ||
      !prevParser ||
      !prevParser.isLive ||
      (this.droppedAt !== null && Date.now() - this.droppedAt > effectiveWindowMs)
    ) {
      await this.connectFresh(expectedGen);

      return;
    }

    const maxAttempts = this.duplicateBackoffMs.length;

    for (let attempt = 0; attempt <= maxAttempts; attempt += 1) {
      if (this.isStale(expectedGen)) {
        return;
      }

      let ws: RawWebSocket;

      try {
        ws = await this.openSocket();
      } catch (error) {
        if (this.isStale(expectedGen)) {
          return;
        }

        throw error;
      }

      if (this.isStale(expectedGen)) {
        this.closeStaleSocket(ws);

        return;
      }

      const consumed = prevParser.bytesConsumed;

      this.pendingWs = ws;
      let result: Awaited<ReturnType<RexTerminalStream['awaitHandshake']>>;

      try {
        result = await this.awaitHandshake(ws, encodeDataResume(token, consumed));
      } catch (error) {
        if (this.isStale(expectedGen)) {
          this.closeStaleSocket(ws);

          return;
        }

        throw error;
      } finally {
        if (this.pendingWs === ws) {
          this.pendingWs = null;
        }
      }

      if (this.isStale(expectedGen)) {
        this.closeStaleSocket(ws);

        return;
      }

      const { handshake, trailing, wasClosed } = result;

      if (handshake.kind === 'reject') {
        ws.handlers = {};
        ws.destroy();
        const code = handshake.reject.reasonCode;

        if (code === 0x02 && attempt < maxAttempts && !this.isStale(expectedGen)) {
          const delayMs = this.duplicateBackoffMs[attempt] ?? 800;

          await this.sleepFn(delayMs);
          continue;
        }

        if (code === 0x01) {
          // Keep previous token for transient retry on 0x01 per protocol contract.
          throw new Error(`Rex data RESUME transient reject: ${handshake.reject.reason}`);
        }

        if (code === 0x03 || code === 0x05) {
          // Closed/undercount/overcount: fall back to fresh data.connect epoch.
          this.reconnectToken = null;
          this.parser = null;
          await this.connectFresh(expectedGen);

          return;
        }

        throw new Error(`Rex data RESUME rejected: ${handshake.reject.reason}`);
      }

      this.reconnectToken = handshake.welcome.reconnectToken;
      this.resumeTtlMs = handshake.welcome.resumeTtlMs || 60_000;
      this.droppedAt = null;
      this.retryAttempt = 0;

      // Persist the exact framer state across RESUME and accept any rotated epoch nonce (§1.3 / P1).
      prevParser.addNonce(handshake.welcome.channelNonce);
      this.parser = prevParser;
      this.attachLiveHandlers(ws);

      for (const frame of trailing) {
        if (this.parser !== prevParser) {
          break;
        }

        prevParser.push(frame);
      }

      if (this.parser === prevParser) {
        this.options.onResumed?.();
      }

      if ((wasClosed() || !ws.isOpen) && this.ws === ws) {
        this.handleLiveClose(ws);
      }

      return;
    }
  }

  private awaitHandshake(
    ws: RawWebSocket,
    outgoing: Uint8Array
  ): Promise<{
    handshake: ReturnType<typeof decodeDataHandshake>;
    trailing: Uint8Array[];
    wasClosed: () => boolean;
  }> {
    return new Promise((resolve, reject) => {
      let settled = false;
      let accepted = false;
      let closedAfterSettle = false;
      const trailing: Uint8Array[] = [];
      const timer = setTimeout(() => {
        if (!settled) {
          settled = true;
          ws.handlers = {};
          ws.destroy();
          reject(new Error('Rex data handshake timed out'));
        }
      }, 5000);

      ws.handlers = {
        onBinary: (data) => {
          if (settled) {
            if (accepted && !this.unsubscribed) {
              // Preserve data frames coalesced into the same socket read as WELCOME.
              trailing.push(data);
            }

            return;
          }

          settled = true;
          clearTimeout(timer);

          try {
            const handshake = decodeDataHandshake(data);

            accepted = handshake.kind === 'welcome';
            resolve({
              handshake,
              trailing,
              wasClosed: () => closedAfterSettle,
            });
          } catch (error) {
            ws.handlers = {};
            ws.destroy();
            reject(error instanceof Error ? error : new Error('Invalid data handshake'));
          }
        },
        onError: (error) => {
          if (!settled) {
            settled = true;
            clearTimeout(timer);
            ws.handlers = {};
            ws.destroy();
            reject(error);
          }
        },
        onClose: (code) => {
          if (!settled) {
            settled = true;
            clearTimeout(timer);
            ws.handlers = {};
            reject(new Error(`Rex data stream closed during handshake (${code})`));

            return;
          }

          if (accepted) {
            closedAfterSettle = true;
          }
        },
      };

      try {
        ws.sendBinary(outgoing);
      } catch (error) {
        if (!settled) {
          settled = true;
          clearTimeout(timer);
          ws.handlers = {};
          ws.destroy();
          reject(error instanceof Error ? error : new Error('Failed to send data handshake'));
        }
      }
    });
  }

  private handleLiveClose(ws: RawWebSocket): void {
    if (this.ws !== ws) {
      return;
    }

    this.ws = null;
    this.droppedAt = Date.now();

    if (!this.unsubscribed && this.options.autoResume !== false) {
      this.scheduleResume();
    }
  }

  private attachLiveHandlers(ws: RawWebSocket): void {
    this.ws = ws;
    ws.handlers = {
      onBinary: (chunk) => {
        this.parser?.push(chunk);
      },
      onError: (error) => {
        if (!this.unsubscribed) {
          this.options.onError?.(error);
        }
      },
      onClose: () => {
        this.handleLiveClose(ws);
      },
    };
  }

  private scheduleResume(): void {
    if (this.unsubscribed || this.retryTimer) {
      return;
    }

    const delay = Math.min(8_000, 300 * 2 ** this.retryAttempt);
    const scheduledGen = this.generation;

    this.retryAttempt += 1;

    this.retryTimer = setTimeout(() => {
      this.retryTimer = null;

      if (this.isStale(scheduledGen)) {
        return;
      }

      this.connectResume(scheduledGen).catch((error) => {
        if (this.isStale(scheduledGen)) {
          return;
        }

        this.options.onError?.(error instanceof Error ? error : new Error('Resume failed'));

        if (!this.isStale(scheduledGen)) {
          this.scheduleResume();
        }
      });
    }, delay);
  }
}
