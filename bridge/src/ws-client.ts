// Zero-dependency uncompressed RFC 6455 WebSocket client over node:net (Unix + ws://) and node:tls (wss://).
// Bun 1.4.4's built-in WebSocket ignores `{ unix }`, and Rex requires uncompressed frames for both
// the <512B control handshake and rex.data.terminal.v1 binary streams.

import { createHash, randomBytes } from 'node:crypto';
import net from 'node:net';
import tls from 'node:tls';

const WS_GUID = '258EAFA5-E914-47DA-95CA-C5AB0DC85B11';
const DEFAULT_MAX_MESSAGE_BYTES = 2 * 1024 * 1024;
const DEFAULT_CONNECT_TIMEOUT_MS = 5000;

export interface RawWsConnectOptions {
  unixPath?: string;
  url?: string;
  path?: string;
  hostHeader?: string;
  protocols?: string[];
  headers?: Record<string, string>;
  maxMessageBytes?: number;
  connectTimeoutMs?: number;
  rejectUnauthorized?: boolean;
}

export interface RawWsHandlers {
  onText?: (text: string) => void;
  onBinary?: (data: Uint8Array) => void;
  onPong?: (data: Uint8Array) => void;
  onClose?: (code: number, reason: string, clean: boolean) => void;
  onError?: (error: Error) => void;
}

const OPCODE_CONTINUATION = 0x0;
const OPCODE_TEXT = 0x1;
const OPCODE_BINARY = 0x2;
const OPCODE_CLOSE = 0x8;
const OPCODE_PING = 0x9;
const OPCODE_PONG = 0xa;

export class RawWebSocket {
  private socket: net.Socket | tls.TLSSocket;
  private buffer: Buffer = Buffer.alloc(0);
  private fragOpcode: number | null = null;
  private fragChunks: Buffer[] = [];
  private fragTotal = 0;
  private closed = false;
  private closeSent = false;
  private closeReceived = false;
  private closeCode = 1006;
  private closeReason = '';
  private readonly maxMessageBytes: number;
  private readonly textDecoder = new TextDecoder('utf-8', { fatal: false });
  readonly protocol: string;
  handlers: RawWsHandlers = {};

  private constructor(
    socket: net.Socket | tls.TLSSocket,
    protocol: string,
    initialBytes: Buffer,
    maxMessageBytes: number
  ) {
    this.socket = socket;
    this.protocol = protocol;
    this.maxMessageBytes = maxMessageBytes;

    socket.on('data', (chunk: Buffer) => this.handleData(chunk));
    socket.on('error', (error: Error) => {
      if (!this.closed) {
        this.handlers.onError?.(error);
      }
    });
    socket.on('close', () => this.emitClose());

    if (initialBytes.length > 0) {
      queueMicrotask(() => {
        if (!this.closed) {
          this.handleData(initialBytes);
        }
      });
    }
  }

  get isOpen(): boolean {
    return !this.closed && !this.closeSent && !this.socket.destroyed;
  }

  static connect(options: RawWsConnectOptions): Promise<RawWebSocket> {
    const maxMessageBytes = options.maxMessageBytes ?? DEFAULT_MAX_MESSAGE_BYTES;
    const timeoutMs = options.connectTimeoutMs ?? DEFAULT_CONNECT_TIMEOUT_MS;
    const key = randomBytes(16).toString('base64');
    const expectedAccept = createHash('sha1').update(`${key}${WS_GUID}`).digest('base64');

    let requestPath = options.path ?? '/';
    let hostHeader = options.hostHeader ?? 'localhost';
    let socket: net.Socket | tls.TLSSocket;

    if (options.unixPath) {
      socket = net.createConnection({ path: options.unixPath });
    } else if (options.url) {
      const parsed = new URL(options.url);
      const isTls = parsed.protocol === 'wss:' || parsed.protocol === 'https:';
      const defaultPort = isTls ? 443 : 80;
      const port = parsed.port ? Number(parsed.port) : defaultPort;

      requestPath = `${parsed.pathname || '/'}${parsed.search}`;
      hostHeader = options.hostHeader ?? parsed.host;

      if (isTls) {
        socket = tls.connect({
          host: parsed.hostname,
          port,
          servername: parsed.hostname,
          rejectUnauthorized: options.rejectUnauthorized ?? true,
        });
      } else {
        socket = net.createConnection({ host: parsed.hostname, port });
      }
    } else {
      return Promise.reject(new Error('RawWebSocket.connect requires unixPath or url'));
    }

    socket.setNoDelay?.(true);

    return new Promise<RawWebSocket>((resolve, reject) => {
      let settled = false;
      let headerBuf = Buffer.alloc(0);

      const timer = setTimeout(() => {
        fail(new Error(`WebSocket connect timed out after ${timeoutMs}ms`));
      }, timeoutMs);

      const cleanup = () => {
        clearTimeout(timer);
        socket.removeListener('connect', onConnect);
        socket.removeListener('secureConnect', onConnect);
        socket.removeListener('data', onHandshakeData);
        socket.removeListener('error', onError);
        socket.removeListener('close', onPrematureClose);
      };

      const fail = (error: Error) => {
        if (settled) {
          return;
        }

        settled = true;
        cleanup();
        socket.destroy();
        reject(error);
      };

      const onConnect = () => {
        const lines = [
          `GET ${requestPath} HTTP/1.1`,
          `Host: ${hostHeader}`,
          'Upgrade: websocket',
          'Connection: Upgrade',
          `Sec-WebSocket-Key: ${key}`,
          'Sec-WebSocket-Version: 13',
        ];

        if (options.protocols && options.protocols.length > 0) {
          lines.push(`Sec-WebSocket-Protocol: ${options.protocols.join(', ')}`);
        }

        if (options.headers) {
          for (const [name, value] of Object.entries(options.headers)) {
            lines.push(`${name}: ${value}`);
          }
        }

        // Deliberately omit Sec-WebSocket-Extensions so frames remain uncompressed.
        lines.push('', '');
        socket.write(lines.join('\r\n'));
      };

      const onHandshakeData = (chunk: Buffer) => {
        headerBuf = headerBuf.length === 0 ? chunk : Buffer.concat([headerBuf, chunk]);
        const boundary = headerBuf.indexOf('\r\n\r\n');

        if (boundary === -1) {
          if (headerBuf.length > 16 * 1024) {
            fail(new Error('WebSocket handshake response headers too large'));
          }

          return;
        }

        const headerText = headerBuf.subarray(0, boundary).toString('latin1');
        const leftover = Buffer.from(headerBuf.subarray(boundary + 4));
        const headerLines = headerText.split('\r\n');
        const statusLine = headerLines[0] ?? '';
        const statusMatch = /^HTTP\/1\.[01]\s+(\d{3})/.exec(statusLine);
        const statusCode = statusMatch ? Number(statusMatch[1]) : 0;

        if (statusCode !== 101) {
          fail(new Error(`WebSocket upgrade failed with HTTP ${statusCode || 'unknown'}`));

          return;
        }

        const respHeaders = new Map<string, string>();

        for (let i = 1; i < headerLines.length; i += 1) {
          const line = headerLines[i]!;
          const colon = line.indexOf(':');

          if (colon > 0) {
            const name = line.slice(0, colon).trim().toLowerCase();
            const value = line.slice(colon + 1).trim();

            respHeaders.set(name, value);
          }
        }

        const accept = respHeaders.get('sec-websocket-accept');

        if (accept !== expectedAccept) {
          fail(new Error('Invalid Sec-WebSocket-Accept header in upgrade response'));

          return;
        }

        const negotiated = respHeaders.get('sec-websocket-protocol') ?? '';

        if (
          options.protocols &&
          options.protocols.length > 0 &&
          negotiated.length > 0 &&
          !options.protocols.includes(negotiated)
        ) {
          fail(new Error(`Unexpected WebSocket subprotocol: ${negotiated}`));

          return;
        }

        settled = true;
        cleanup();
        resolve(new RawWebSocket(socket, negotiated, leftover, maxMessageBytes));
      };

      const onError = (error: Error) => fail(error);
      const onPrematureClose = () => fail(new Error('Socket closed during WebSocket handshake'));

      if (socket instanceof tls.TLSSocket) {
        socket.once('secureConnect', onConnect);
      } else {
        socket.once('connect', onConnect);
      }

      socket.on('data', onHandshakeData);
      socket.once('error', onError);
      socket.once('close', onPrematureClose);
    });
  }

  sendText(text: string): void {
    const payload = Buffer.from(text, 'utf8');

    this.writeFrame(OPCODE_TEXT, payload);
  }

  sendBinary(data: Uint8Array): void {
    const payload = Buffer.isBuffer(data)
      ? data
      : Buffer.from(data.buffer, data.byteOffset, data.byteLength);

    this.writeFrame(OPCODE_BINARY, payload);
  }

  ping(data: Uint8Array = new Uint8Array(0)): void {
    const payload = Buffer.from(data.buffer, data.byteOffset, data.byteLength);

    this.writeFrame(OPCODE_PING, payload);
  }

  /** Clean RFC 6455 close handshake (only call with 1000 when truly unsubscribing). */
  close(code = 1000, reason = ''): void {
    if (this.closed || this.closeSent) {
      return;
    }

    this.closeSent = true;
    this.closeCode = code;
    this.closeReason = reason;

    const reasonBytes = Buffer.from(reason, 'utf8');
    const payload = Buffer.alloc(2 + reasonBytes.length);

    payload.writeUInt16BE(code, 0);
    reasonBytes.copy(payload, 2);

    try {
      this.writeFrame(OPCODE_CLOSE, payload);
      this.socket.end();
    } catch {
      this.socket.destroy();
    }
  }

  /** Unclean drop without sending a close frame (preserves Rex server resume window). */
  destroy(): void {
    if (this.closed) {
      return;
    }

    this.closeCode = 1006;
    this.closeReason = 'destroyed';
    this.socket.destroy();
    this.emitClose();
  }

  private writeFrame(opcode: number, payload: Buffer): void {
    if (this.closed || this.socket.destroyed) {
      throw new Error('Cannot write to closed WebSocket');
    }

    const length = payload.length;
    let headerSize = 2 + 4; // 2 base + 4 mask key

    if (length >= 126 && length <= 0xffff) {
      headerSize += 2;
    } else if (length > 0xffff) {
      headerSize += 8;
    }

    const frame = Buffer.allocUnsafe(headerSize + length);

    frame[0] = 0x80 | (opcode & 0x0f); // FIN=1, RSV=0

    let offset = 2;

    if (length < 126) {
      frame[1] = 0x80 | length;
    } else if (length <= 0xffff) {
      frame[1] = 0x80 | 126;
      frame.writeUInt16BE(length, 2);
      offset = 4;
    } else {
      frame[1] = 0x80 | 127;
      frame.writeBigUInt64BE(BigInt(length), 2);
      offset = 10;
    }

    const mask = randomBytes(4);

    frame[offset] = mask[0]!;
    frame[offset + 1] = mask[1]!;
    frame[offset + 2] = mask[2]!;
    frame[offset + 3] = mask[3]!;
    offset += 4;

    for (let i = 0; i < length; i += 1) {
      frame[offset + i] = payload[i]! ^ mask[i & 3]!;
    }

    this.socket.write(frame);
  }

  private handleData(chunk: Buffer): void {
    if (this.closed) {
      return;
    }

    this.buffer = this.buffer.length === 0 ? chunk : Buffer.concat([this.buffer, chunk]);

    while (this.buffer.length >= 2 && !this.closed) {
      const b0 = this.buffer[0]!;
      const b1 = this.buffer[1]!;
      const fin = (b0 & 0x80) !== 0;
      const rsv = b0 & 0x70;
      const opcode = b0 & 0x0f;
      const masked = (b1 & 0x80) !== 0;
      let payloadLen = b1 & 0x7f;
      let offset = 2;

      if (rsv !== 0) {
        this.failProtocol(1002, 'Unexpected non-zero RSV bits');

        return;
      }

      if (payloadLen === 126) {
        if (this.buffer.length < offset + 2) {
          return;
        }

        payloadLen = this.buffer.readUInt16BE(offset);
        offset += 2;
      } else if (payloadLen === 127) {
        if (this.buffer.length < offset + 8) {
          return;
        }

        const bigLen = this.buffer.readBigUInt64BE(offset);

        if (bigLen > BigInt(this.maxMessageBytes)) {
          this.failProtocol(1009, 'Frame exceeds maxMessageBytes');

          return;
        }

        payloadLen = Number(bigLen);
        offset += 8;
      }

      if (payloadLen > this.maxMessageBytes) {
        this.failProtocol(1009, 'Frame exceeds maxMessageBytes');

        return;
      }

      const maskLen = masked ? 4 : 0;

      if (this.buffer.length < offset + maskLen + payloadLen) {
        return;
      }

      let payload = Buffer.from(
        this.buffer.subarray(offset + maskLen, offset + maskLen + payloadLen)
      );

      if (masked) {
        const m0 = this.buffer[offset]!;
        const m1 = this.buffer[offset + 1]!;
        const m2 = this.buffer[offset + 2]!;
        const m3 = this.buffer[offset + 3]!;

        for (let i = 0; i < payload.length; i += 1) {
          const m = i % 4 === 0 ? m0 : i % 4 === 1 ? m1 : i % 4 === 2 ? m2 : m3;

          payload[i] = payload[i]! ^ m;
        }
      }

      this.buffer = this.buffer.subarray(offset + maskLen + payloadLen);
      this.dispatchFrame(fin, opcode, payload);
    }
  }

  private dispatchFrame(fin: boolean, opcode: number, payload: Buffer): void {
    // Control frames may be interleaved between fragmented data frames.
    if (opcode >= 0x8) {
      if (!fin || payload.length > 125) {
        this.failProtocol(1002, 'Invalid WebSocket control frame');

        return;
      }

      if (opcode === OPCODE_PING) {
        if (this.isOpen) {
          this.writeFrame(OPCODE_PONG, payload);
        }

        return;
      }

      if (opcode === OPCODE_PONG) {
        this.handlers.onPong?.(
          new Uint8Array(payload.buffer, payload.byteOffset, payload.byteLength)
        );

        return;
      }

      if (opcode === OPCODE_CLOSE) {
        this.closeReceived = true;

        if (payload.length >= 2) {
          this.closeCode = payload.readUInt16BE(0);
          this.closeReason = payload.subarray(2).toString('utf8');
        } else {
          this.closeCode = 1005;
          this.closeReason = '';
        }

        if (!this.closeSent && !this.socket.destroyed) {
          this.closeSent = true;

          try {
            this.writeFrame(OPCODE_CLOSE, payload);
          } catch {
            // Ignore write errors during remote close.
          }
        }

        this.socket.end();
        this.emitClose();

        return;
      }

      this.failProtocol(1002, `Unknown control opcode ${opcode}`);

      return;
    }

    if (opcode === OPCODE_TEXT || opcode === OPCODE_BINARY) {
      if (this.fragOpcode !== null) {
        this.failProtocol(1002, 'Unexpected new data frame during fragmented message');

        return;
      }

      if (fin) {
        this.deliverMessage(opcode, payload);

        return;
      }

      this.fragOpcode = opcode;
      this.fragChunks = [payload];
      this.fragTotal = payload.length;

      return;
    }

    if (opcode === OPCODE_CONTINUATION) {
      if (this.fragOpcode === null) {
        this.failProtocol(1002, 'Unexpected continuation frame');

        return;
      }

      this.fragTotal += payload.length;

      if (this.fragTotal > this.maxMessageBytes) {
        this.failProtocol(1009, 'Fragmented message exceeds maxMessageBytes');

        return;
      }

      this.fragChunks.push(payload);

      if (fin) {
        const combined = Buffer.concat(this.fragChunks, this.fragTotal);
        const messageOpcode = this.fragOpcode;

        this.fragOpcode = null;
        this.fragChunks = [];
        this.fragTotal = 0;
        this.deliverMessage(messageOpcode, combined);
      }

      return;
    }

    this.failProtocol(1002, `Unknown data opcode ${opcode}`);
  }

  private deliverMessage(opcode: number, payload: Buffer): void {
    if (opcode === OPCODE_TEXT) {
      this.handlers.onText?.(this.textDecoder.decode(payload));

      return;
    }

    const view = new Uint8Array(payload.buffer, payload.byteOffset, payload.byteLength);

    this.handlers.onBinary?.(view);
  }

  private failProtocol(code: number, message: string): void {
    this.handlers.onError?.(new Error(message));
    this.close(code, message);
    this.socket.destroy();
    this.emitClose();
  }

  private emitClose(): void {
    if (this.closed) {
      return;
    }

    this.closed = true;
    const clean = this.closeReceived;

    this.handlers.onClose?.(this.closeCode, this.closeReason, clean);
  }
}
