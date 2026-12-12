// Herdr core framed mode: [channel u32 LE][kind u8][len u32 LE][payload], parsed as a stream.

export const FrameKind = {
  Data: 0,
  Credit: 1,
  Close: 2,
  Resize: 3,
  Focus: 4,
  Facts: 5,
  AutomaticInput: 6,
} as const;

export type FrameKindValue = (typeof FrameKind)[keyof typeof FrameKind];

export const FRAME_HEADER_BYTES = 9;
export const MAX_FRAME_PAYLOAD_BYTES = 4 * 1024 * 1024;
const MAX_KNOWN_KIND = FrameKind.AutomaticInput;
const EMPTY = new Uint8Array(0);

export interface HcFrame {
  channel: number;
  kind: number;
  payload: Uint8Array;
}

export class HcProtocolError extends Error {
  constructor(message: string) {
    super(message);
    this.name = 'HcProtocolError';
  }
}

export function encodeFrame(channel: number, kind: number, payload: Uint8Array): Uint8Array {
  if (payload.byteLength > MAX_FRAME_PAYLOAD_BYTES) {
    throw new HcProtocolError(`Frame payload of ${payload.byteLength} bytes exceeds limit`);
  }

  const out = new Uint8Array(FRAME_HEADER_BYTES + payload.byteLength);
  const view = new DataView(out.buffer);

  view.setUint32(0, channel >>> 0, true);
  view.setUint8(4, kind & 0xff);
  view.setUint32(5, payload.byteLength >>> 0, true);
  out.set(payload, FRAME_HEADER_BYTES);

  return out;
}

export function encodeU32(value: number): Uint8Array {
  const out = new Uint8Array(4);

  new DataView(out.buffer).setUint32(0, value >>> 0, true);

  return out;
}

export function decodeU32(payload: Uint8Array): number {
  if (payload.byteLength < 4) {
    throw new HcProtocolError('u32 payload too short');
  }

  return new DataView(payload.buffer, payload.byteOffset, 4).getUint32(0, true);
}

export function encodeSize(cols: number, rows: number): Uint8Array {
  const out = new Uint8Array(4);
  const view = new DataView(out.buffer);

  view.setUint16(0, cols & 0xffff, true);
  view.setUint16(2, rows & 0xffff, true);

  return out;
}

export function decodeSize(payload: Uint8Array): { cols: number; rows: number } {
  if (payload.byteLength < 4) {
    throw new HcProtocolError(`Resize payload must be at least 4 bytes, got ${payload.byteLength}`);
  }

  const view = new DataView(payload.buffer, payload.byteOffset, payload.byteLength);

  return { cols: view.getUint16(0, true), rows: view.getUint16(2, true) };
}

export function encodeFocus(gained: boolean): Uint8Array {
  return new Uint8Array([gained ? 1 : 0]);
}

export interface DecoderStats {
  zeroCopyFrames: number;
  copiedFrames: number;
  skippedUnknown: number;
}

interface PartialFrame {
  channel: number;
  kind: number;
  len: number;
  /** `null` while skipping an unknown kind: its bytes are consumed, never buffered. */
  buf: Uint8Array | null;
  fill: number;
}

/**
 * Streaming decoder. A payload wholly inside one chunk is returned as a `subarray` view of that
 * chunk; only a payload straddling chunks is copied, once, into its own buffer.
 */
export class HcFrameDecoder {
  private readonly header = new Uint8Array(FRAME_HEADER_BYTES);
  private headerFill = 0;
  private partial: PartialFrame | null = null;
  readonly stats: DecoderStats = { zeroCopyFrames: 0, copiedFrames: 0, skippedUnknown: 0 };

  push(chunk: Uint8Array): HcFrame[] {
    const frames: HcFrame[] = [];
    let off = 0;

    while (off < chunk.byteLength) {
      if (this.partial === null) {
        let channel: number;
        let kind: number;
        let len: number;

        if (this.headerFill === 0 && chunk.byteLength - off >= FRAME_HEADER_BYTES) {
          const view = new DataView(chunk.buffer, chunk.byteOffset + off, FRAME_HEADER_BYTES);

          channel = view.getUint32(0, true);
          kind = view.getUint8(4);
          len = view.getUint32(5, true);
          off += FRAME_HEADER_BYTES;
        } else {
          const take = Math.min(FRAME_HEADER_BYTES - this.headerFill, chunk.byteLength - off);

          this.header.set(chunk.subarray(off, off + take), this.headerFill);
          this.headerFill += take;
          off += take;

          if (this.headerFill < FRAME_HEADER_BYTES) {
            break;
          }

          const view = new DataView(this.header.buffer);

          channel = view.getUint32(0, true);
          kind = view.getUint8(4);
          len = view.getUint32(5, true);
          this.headerFill = 0;
        }

        if (len > MAX_FRAME_PAYLOAD_BYTES) {
          this.reset();
          throw new HcProtocolError(`Frame of ${len} bytes exceeds the 4 MiB protocol limit`);
        }

        const known = kind <= MAX_KNOWN_KIND;

        if (len === 0) {
          if (known) {
            frames.push({ channel, kind, payload: EMPTY });
          } else {
            this.stats.skippedUnknown += 1;
          }

          continue;
        }

        if (chunk.byteLength - off >= len) {
          if (known) {
            frames.push({ channel, kind, payload: chunk.subarray(off, off + len) });
            this.stats.zeroCopyFrames += 1;
          } else {
            this.stats.skippedUnknown += 1;
          }

          off += len;
          continue;
        }

        this.partial = { channel, kind, len, buf: known ? new Uint8Array(len) : null, fill: 0 };
      }

      const cur = this.partial;
      const take = Math.min(cur.len - cur.fill, chunk.byteLength - off);

      if (cur.buf !== null) {
        cur.buf.set(chunk.subarray(off, off + take), cur.fill);
      }

      cur.fill += take;
      off += take;

      if (cur.fill === cur.len) {
        if (cur.buf !== null) {
          frames.push({ channel: cur.channel, kind: cur.kind, payload: cur.buf });
          this.stats.copiedFrames += 1;
        } else {
          this.stats.skippedUnknown += 1;
        }

        this.partial = null;
      }
    }

    return frames;
  }

  reset(): void {
    this.headerFill = 0;
    this.partial = null;
  }

  get bufferedBytes(): number {
    return this.headerFill + (this.partial?.fill ?? 0);
  }
}

export type ChannelMode = 'observe' | 'take' | 'events' | 'control';

/** The stdin half of `hc connect`: anything with a sync `write` (Bun FileSink, test arrays). */
export interface ByteWriter {
  write(bytes: Uint8Array): unknown;
  flush?(): unknown;
  end?(): unknown;
}

export interface FrameWriterStats {
  framesSent: number;
  bytesSent: number;
  resizeFramesSent: number;
  creditFramesSent: number;
}

/**
 * Sole owner of `hc connect` stdin. Each frame is encoded into one buffer and written with one
 * sync call, so frames never interleave; every write flushes immediately so input is not delayed.
 */
export class FrameWriter {
  private readonly out: ByteWriter;
  private readonly modeOf: (channel: number) => ChannelMode | undefined;
  readonly stats: FrameWriterStats = {
    framesSent: 0,
    bytesSent: 0,
    resizeFramesSent: 0,
    creditFramesSent: 0,
  };

  constructor(out: ByteWriter, modeOf: (channel: number) => ChannelMode | undefined) {
    this.out = out;
    this.modeOf = modeOf;
  }

  writeRaw(bytes: Uint8Array): void {
    this.out.write(bytes);
    this.out.flush?.();
    this.stats.bytesSent += bytes.byteLength;
  }

  frame(channel: number, kind: number, payload: Uint8Array): void {
    if (kind === FrameKind.Resize && this.modeOf(channel) !== 'take') {
      throw new HcProtocolError(`Resize refused on channel ${channel}: not a take channel`);
    }

    this.writeRaw(encodeFrame(channel, kind, payload));
    this.stats.framesSent += 1;

    if (kind === FrameKind.Resize) {
      this.stats.resizeFramesSent += 1;
    } else if (kind === FrameKind.Credit) {
      this.stats.creditFramesSent += 1;
    }
  }

  data(channel: number, bytes: Uint8Array): void {
    this.frame(channel, FrameKind.Data, bytes);
  }

  credit(channel: number, bytes: number): void {
    if (bytes > 0) {
      this.frame(channel, FrameKind.Credit, encodeU32(Math.floor(bytes)));
    }
  }

  close(channel: number): void {
    this.frame(channel, FrameKind.Close, EMPTY);
  }

  resize(channel: number, cols: number, rows: number): void {
    this.frame(channel, FrameKind.Resize, encodeSize(cols, rows));
  }

  focus(channel: number, gained: boolean): void {
    this.frame(channel, FrameKind.Focus, encodeFocus(gained));
  }
}
