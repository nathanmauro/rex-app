// Persistent Rex Server rev-37 control client (rex.control.v1).
// Supports both local Unix socket and ws:// / wss:// URLs, enforces uncompressed <512B hello,
// unique non-empty string RPC IDs, sequential ordering for layout/focus/input RPCs,
// seq reconciliation, monotonic revision tracking, and reconnect_token resume within 55s.

import {
  BRIDGE_VERSION,
  BridgeError,
  REX_API_MIN_REVISION,
  REX_API_REVISION,
  redactSecrets,
} from './types.ts';
import { RawWebSocket } from './ws-client.ts';

export const REX_CONTROL_SUBPROTOCOL = 'rex.control.v1';
export const MAX_HELLO_BYTES = 512;
export const MAX_IDEMPOTENCY_KEY_BYTES = 128;
export const MAX_BOOTSTRAP_DATA_TICKETS = 8;
export const DEFAULT_RESUME_TTL_MS = 55_000;
export const DEFAULT_KEEPALIVE_INTERVAL_MS = 30_000;
const DEFAULT_RPC_TIMEOUT_MS = 10_000;
const HANDSHAKE_TIMEOUT_MS = 5_000;

// Exact 28 Rex rev-37 ordered RPC methods executed sequentially per connection.
export const SEQUENTIAL_METHODS = new Set<string>([
  'block.close',
  'block.event',
  'client.action',
  'client.key',
  'client.undo_close',
  'focus_history.reverse',
  'session.close_layer',
  'session.close_window',
  'session.detach_block',
  'session.disown_block',
  'session.float_block',
  'session.focus_block',
  'session.focus_direction',
  'session.focus_next_pane',
  'session.focus_next_window',
  'session.focus_previous_pane',
  'session.focus_previous_window',
  'session.focus_window',
  'session.move_block',
  'session.move_window',
  'session.new_layer',
  'session.new_split',
  'session.new_window',
  'session.own_block',
  'session.set_layer_state',
  'session.swap_blocks',
  'session.transfer_window',
  'session.zoom_block',
]);

export interface RexWelcome {
  type: 'welcome';
  protocol: string;
  limits?: { max_message_bytes?: number };
  client?: {
    id: string;
    reconnect_token?: string;
    resumed?: boolean;
  };
  api_revision: number;
  api_server_revision?: number;
}

export interface RexEventEnvelope {
  type: 'event';
  seq: number;
  payload: Record<string, unknown>;
}

export interface RexRpcErrorPayload {
  code?: string;
  message?: string;
  status?: number;
}

export interface RexResponseResult<T> {
  seq: number;
  payload: T;
}

export interface RexSessionView {
  revision: number;
  session_id: string;
  label: string;
  active_window_id?: string | null;
  windows?: RexWindowView[] | null;
}

export interface RexWindowView {
  window_id: string;
  label?: string;
  focused_block_id?: string | null;
  zoomed_block_id?: string | null;
  tiled_zoomed_block_id?: string | null;
  layers?: RexLayerView[] | null;
}

export type RexRectLike =
  | readonly [number, number, number, number]
  | { x?: number; y?: number; width?: number; height?: number; w?: number; h?: number };

export interface RexLayerView {
  layer_id?: string;
  kind?: string;
  state?: string;
  bounds?: RexRectLike | null;
  layout?: unknown;
  blocks?: RexBlockView[] | Record<string, RexBlockView> | null;
}

export interface RexBlockView {
  block_id: string;
  flavor?: string;
  label?: string;
  title?: string;
  owner?: string | null;
  owner_client_id?: string | null;
  data_refs?: Array<{ id?: string; subprotocol?: string }>;
  bounds?: RexRectLike | null;
}

export interface RexAttachedSessionEnvelope {
  session?: { session_id?: string; label?: string; [key: string]: unknown };
  view?: RexSessionView | null;
  session_id?: string;
  revision?: number;
  label?: string;
  active_window_id?: string | null;
  windows?: RexWindowView[] | null;
}

export interface RexBootstrapDataTicketRequest {
  creator_name: string;
  data_ref_id: string;
  subprotocol?: string;
}

export interface RexBootstrapDataTicket {
  session_id: string;
  block_id: string;
  data_ref_id: string;
  subprotocol?: string;
  ticket: string;
  expires_in_ms: number;
}

export interface RexTerminalLaunchOptions {
  cwd?: string;
  command?: string[];
  shell?: string;
  path_prepend?: string[];
  env?: Record<string, string | number | null | false>;
  initial_input?: string;
  login?: boolean;
  interactive?: boolean;
  size?: {
    columns: number;
    rows: number;
    cell_width_px?: number;
    cell_height_px?: number;
  };
  theme?: Record<string, unknown>;
  exit?: {
    on_completion?: boolean;
    quick_exit_threshold_ms?: number;
  };
}

export interface RexBootstrapResponse {
  client_id?: string;
  server_status?: {
    version?: string;
    rex_version?: string;
    host_id?: string;
    session_count?: number;
    sessions?: Array<{
      session_id: string;
      label?: string;
      revision?: number;
      window_count?: number;
      block_count?: number;
    }>;
    [key: string]: unknown;
  };
  attach_all?: {
    sessions?: Array<{ session_id: string; label?: string; [key: string]: unknown }>;
    [key: string]: unknown;
  };
  selected_session?: RexAttachedSessionEnvelope | null;
  attached_sessions?: RexAttachedSessionEnvelope[] | null;
  data_tickets?: RexBootstrapDataTicket[] | null;
}

export interface RexTerminalInputPart {
  text?: string;
  paste?: string;
  key?: string;
}

export interface RexClientOptions {
  unixPath?: string;
  url?: string;
  clientName?: string;
  clientVersion?: string;
  autoReconnect?: boolean;
  resumeTtlMs?: number;
  rpcTimeoutMs?: number;
  keepaliveIntervalMs?: number;
  onEvent?: (event: RexEventEnvelope) => void;
  onConnected?: (info: { clientId: string | null; resumed: boolean; apiRevision: number }) => void;
  onDisconnected?: (reason: string) => void;
  onResumedViews?: (views: RexSessionView[]) => void;
  onSeqGap?: (info: { expected: number; received: number }) => void;
  onWireMismatch?: (reason: string) => void;
}

interface PendingRpc {
  method: string;
  resolve: (result: RexResponseResult<unknown>) => void;
  reject: (error: Error) => void;
  timer: ReturnType<typeof setTimeout>;
}

export class RexRpcError extends Error {
  readonly rexCode: string;
  readonly status: number;

  constructor(code: string, message: string, status = 500) {
    super(redactSecrets(message));
    this.name = 'RexRpcError';
    this.rexCode = code;
    this.status = status;
  }
}

export function buildRexControlUrl(baseUrl: string, suffix: '/api/control' | '/api/data'): string {
  const parsed = new URL(baseUrl);

  if (parsed.protocol === 'http:') {
    parsed.protocol = 'ws:';
  } else if (parsed.protocol === 'https:') {
    parsed.protocol = 'wss:';
  }

  const trimmedPath = parsed.pathname.replace(/\/+$/, '');

  if (trimmedPath.endsWith(suffix)) {
    return parsed.toString();
  }

  parsed.pathname = `${trimmedPath}${suffix}`;

  return parsed.toString();
}

function validateUndoableSecs(secs: number): number {
  if (!Number.isInteger(secs) || secs < 0 || secs > 600) {
    throw new BridgeError('invalid_request', 'undoable_for_secs must be an integer in 0..600.');
  }

  return secs;
}

function validateIdempotencyKey(key: string | undefined): string | undefined {
  if (key === undefined) {
    return undefined;
  }

  if (key.length === 0) {
    throw new BridgeError('invalid_request', 'idempotency_key must not be empty.');
  }

  if (Buffer.byteLength(key, 'utf8') > MAX_IDEMPOTENCY_KEY_BYTES) {
    throw new BridgeError(
      'invalid_request',
      `idempotency_key must be <= ${MAX_IDEMPOTENCY_KEY_BYTES} bytes.`
    );
  }

  return key;
}

function buildTerminalOptions(
  cwd: string | undefined,
  options: RexTerminalLaunchOptions | undefined
): Record<string, unknown> | undefined {
  const merged: Record<string, unknown> = {};

  if (options) {
    if (options.shell !== undefined) {
      merged.shell = options.shell;
    }

    if (options.command !== undefined) {
      merged.command = options.command;
    }

    if (options.login !== undefined) {
      merged.login = options.login;
    }

    if (options.interactive !== undefined) {
      merged.interactive = options.interactive;
    }

    if (options.cwd !== undefined) {
      merged.cwd = options.cwd;
    }

    if (options.path_prepend !== undefined) {
      merged.path_prepend = options.path_prepend;
    }

    if (options.env !== undefined) {
      merged.env = options.env;
    }

    if (options.size !== undefined) {
      merged.size = options.size;
    }

    if (options.theme !== undefined) {
      merged.theme = options.theme;
    }

    if (options.initial_input !== undefined) {
      merged.initial_input = options.initial_input;
    }

    if (options.exit !== undefined) {
      merged.exit = options.exit;
    }
  }

  if (cwd) {
    merged.cwd = cwd;
  }

  return Object.keys(merged).length > 0 ? merged : undefined;
}

function buildBlockSpec(params: {
  flavor?: string;
  label?: string;
  cwd?: string;
  options?: RexTerminalLaunchOptions;
}): Record<string, unknown> {
  const spec: Record<string, unknown> = {
    flavor: params.flavor ?? 'com.superlogical.terminal.shell',
  };
  const opts = buildTerminalOptions(params.cwd, params.options);

  if (opts) {
    spec.options = opts;
  }

  if (params.label) {
    spec.label = params.label;
  }

  return spec;
}

export function buildHelloFrame(opts: {
  clientName: string;
  clientVersion: string;
  reconnectToken?: string | null;
  apiMinRevision?: number;
}): string {
  const payload: Record<string, unknown> = {
    type: 'hello',
    api_revision: REX_API_REVISION,
    api_min_revision: opts.apiMinRevision ?? REX_API_MIN_REVISION,
    client: {
      kind: 'app',
      platform: 'other',
      name: opts.clientName,
      version: opts.clientVersion,
    },
  };

  if (opts.reconnectToken) {
    payload.reconnect_token = opts.reconnectToken;
  }

  const encoded = JSON.stringify(payload);
  const byteLen = Buffer.byteLength(encoded, 'utf8');

  if (byteLen >= MAX_HELLO_BYTES) {
    throw new Error(`Rex hello frame must be < ${MAX_HELLO_BYTES} bytes (got ${byteLen})`);
  }

  return encoded;
}

export class RexClient {
  private readonly options: RexClientOptions;
  private ws: RawWebSocket | null = null;
  private nextRpcId = 1;
  private pending = new Map<string, PendingRpc>();
  private sequentialChain: Promise<void> = Promise.resolve();
  private blockInputChains = new Map<string, Promise<void>>();

  private reconnectToken: string | null = null;
  private disconnectedAt: number | null = null;
  private reconnectTimer: ReturnType<typeof setTimeout> | null = null;
  private keepaliveTimer: ReturnType<typeof setInterval> | null = null;
  private reconnectAttempt = 0;
  private stopped = false;

  private clientId: string | null = null;
  private serverApiRevision: number = REX_API_REVISION;
  private maxMessageBytes = 1024 * 1024;
  private lastAppliedSeq = 0;
  private mismatchCount = 0;
  private sessionRevisions = new Map<string, number>();
  private bufferingEvents = false;
  private eventBuffer: RexEventEnvelope[] = [];
  private attachedSessionIds = new Set<string>();

  constructor(options: RexClientOptions) {
    this.options = options;
  }

  get connected(): boolean {
    return this.ws?.isOpen === true;
  }

  get currentClientId(): string | null {
    return this.clientId;
  }

  get apiRevision(): number {
    return this.serverApiRevision;
  }

  get currentSeq(): number {
    return this.lastAppliedSeq;
  }

  get wireMismatchCount(): number {
    return this.mismatchCount;
  }

  recordWireMismatch(reason: string): void {
    this.mismatchCount += 1;
    const safeReason = redactSecrets(reason);

    console.warn(`[rex-client] wire mismatch (#${this.mismatchCount}): ${safeReason}`);
    this.options.onWireMismatch?.(safeReason);
  }

  getSessionRevision(sessionId: string): number {
    return this.sessionRevisions.get(sessionId) ?? -1;
  }

  /** Returns true if view is strictly newer than last tracked revision and updates it. */
  acceptSessionRevision(sessionId: string, revision: number): boolean {
    if (!Number.isFinite(revision)) {
      return false;
    }

    const prev = this.sessionRevisions.get(sessionId) ?? -1;

    if (revision <= prev) {
      return false;
    }

    this.sessionRevisions.set(sessionId, revision);

    return true;
  }

  forgetSession(sessionId: string): void {
    this.attachedSessionIds.delete(sessionId);
    this.sessionRevisions.delete(sessionId);
  }

  async connect(): Promise<RexWelcome> {
    this.stopped = false;

    if (this.reconnectTimer) {
      clearTimeout(this.reconnectTimer);
      this.reconnectTimer = null;
    }

    const useResumeToken = this.usableReconnectToken();
    const ws = await this.openSocket();
    const { welcome, trailing } = await this.performHandshake(ws, useResumeToken);

    const resumed = welcome.client?.resumed === true;

    this.ws = ws;
    this.reconnectAttempt = 0;
    this.disconnectedAt = null;
    // Rex resets control `seq` to 1 on every new or resumed connection.
    this.lastAppliedSeq = 0;
    this.bufferingEvents = false;
    this.eventBuffer = [];
    this.clientId = welcome.client?.id ?? this.clientId;
    this.serverApiRevision = welcome.api_server_revision ?? welcome.api_revision;

    if (
      typeof welcome.limits?.max_message_bytes === 'number' &&
      Number.isFinite(welcome.limits.max_message_bytes) &&
      welcome.limits.max_message_bytes > 0
    ) {
      this.maxMessageBytes = welcome.limits.max_message_bytes;
    }

    // Rotate only after a valid welcome so a drop mid-handshake retains the previous token.
    if (welcome.client?.reconnect_token) {
      this.reconnectToken = welcome.client.reconnect_token;
    } else if (!resumed) {
      this.reconnectToken = null;
    }

    ws.handlers = {
      onText: (text) => this.handleMessage(text),
      onError: () => {
        // Error is followed by close; never leak raw token fields.
      },
      onClose: (_code, reason) => this.handleDisconnect(ws, reason || 'socket closed'),
    };
    this.startKeepalive(ws);

    for (const msg of trailing) {
      if (this.ws !== ws) {
        break;
      }

      this.handleMessage(msg);
    }

    if (this.ws !== ws) {
      return welcome;
    }

    this.options.onConnected?.({
      clientId: this.clientId,
      resumed,
      apiRevision: this.serverApiRevision,
    });

    if (resumed && this.attachedSessionIds.size > 0) {
      void this.refreshAttachedViews();
    }

    return welcome;
  }

  /** Cleanly closes the control connection (stops reconnect loop). */
  close(code = 1000, reason = 'shutdown'): void {
    this.stopped = true;
    this.stopKeepalive();

    if (this.reconnectTimer) {
      clearTimeout(this.reconnectTimer);
      this.reconnectTimer = null;
    }

    const active = this.ws;

    this.ws = null;
    this.rejectAllPending(new BridgeError('rex_unavailable', 'Rex control connection closed.'));

    if (active) {
      active.handlers = {};
      active.close(code, reason);
    }
  }

  private startKeepalive(ws: RawWebSocket): void {
    this.stopKeepalive();
    const intervalMs = this.options.keepaliveIntervalMs ?? DEFAULT_KEEPALIVE_INTERVAL_MS;

    if (intervalMs <= 0) {
      return;
    }

    const timer = setInterval(() => {
      if (this.ws !== ws || !ws.isOpen) {
        this.stopKeepalive();

        return;
      }

      try {
        ws.ping();
      } catch {
        // Socket close handler triggers reconnect.
      }
    }, intervalMs);

    timer.unref?.();
    this.keepaliveTimer = timer;
  }

  private stopKeepalive(): void {
    if (this.keepaliveTimer) {
      clearInterval(this.keepaliveTimer);
      this.keepaliveTimer = null;
    }
  }

  private handleSeqGap(expected: number, received: number): void {
    this.recordWireMismatch(`control_seq_gap: expected ${expected}, got ${received}`);
    // Clear reconnect_token so the next connect forces a fresh non-resumed bootstrap.
    this.reconnectToken = null;
    this.options.onSeqGap?.({ expected, received });

    const active = this.ws;

    if (active) {
      this.disconnectedAt = Date.now();
      active.destroy();
    }
  }

  /** Simulates/performs an unclean drop, preserving reconnect_token for resume within 55s. */
  dropForResume(): void {
    const active = this.ws;

    if (!active) {
      return;
    }

    this.disconnectedAt = Date.now();
    active.destroy();
  }

  private usableReconnectToken(): string | null {
    if (!this.reconnectToken) {
      return null;
    }

    const ttlMs = this.options.resumeTtlMs ?? DEFAULT_RESUME_TTL_MS;

    if (this.disconnectedAt !== null && Date.now() - this.disconnectedAt > ttlMs) {
      this.reconnectToken = null;

      return null;
    }

    return this.reconnectToken;
  }

  private async openSocket(): Promise<RawWebSocket> {
    if (this.options.url) {
      return RawWebSocket.connect({
        url: buildRexControlUrl(this.options.url, '/api/control'),
        protocols: [REX_CONTROL_SUBPROTOCOL],
        maxMessageBytes: this.maxMessageBytes,
        connectTimeoutMs: HANDSHAKE_TIMEOUT_MS,
      });
    }

    if (!this.options.unixPath) {
      throw new BridgeError('rex_unavailable', 'No Rex Unix socket or URL configured.');
    }

    return RawWebSocket.connect({
      unixPath: this.options.unixPath,
      path: '/api/control',
      hostHeader: 'localhost',
      protocols: [REX_CONTROL_SUBPROTOCOL],
      maxMessageBytes: this.maxMessageBytes,
      connectTimeoutMs: HANDSHAKE_TIMEOUT_MS,
    });
  }

  private performHandshake(
    ws: RawWebSocket,
    reconnectToken: string | null
  ): Promise<{ welcome: RexWelcome; trailing: string[] }> {
    const hello = buildHelloFrame({
      clientName: this.options.clientName ?? 'rex-bridge',
      clientVersion: this.options.clientVersion ?? BRIDGE_VERSION,
      reconnectToken,
    });

    return new Promise((resolve, reject) => {
      let settled = false;
      const trailing: string[] = [];

      const timer = setTimeout(() => {
        if (settled) {
          return;
        }

        settled = true;
        ws.destroy();
        reject(new BridgeError('rex_unavailable', 'Rex hello handshake timed out.'));
      }, HANDSHAKE_TIMEOUT_MS);

      ws.handlers = {
        onText: (text) => {
          if (settled) {
            // Preserve control frames coalesced into the same socket read as welcome.
            trailing.push(text);

            return;
          }

          try {
            const parsed = JSON.parse(text) as Record<string, unknown>;

            if (parsed.type === 'welcome') {
              settled = true;
              clearTimeout(timer);

              if (parsed.protocol !== REX_CONTROL_SUBPROTOCOL) {
                this.recordWireMismatch(
                  `welcome_protocol_mismatch: got ${String(parsed.protocol ?? 'missing')}`
                );
                ws.destroy();
                reject(
                  new BridgeError(
                    'rex_unavailable',
                    `Unexpected Rex control protocol: ${String(parsed.protocol ?? 'missing')}`
                  )
                );

                return;
              }

              resolve({ welcome: parsed as unknown as RexWelcome, trailing });

              return;
            }

            if (parsed.type === 'error') {
              settled = true;
              clearTimeout(timer);
              ws.destroy();
              const msg = String(parsed.message ?? 'Rex handshake rejected');

              reject(new BridgeError('rex_unavailable', msg));
            }
          } catch (error) {
            settled = true;
            clearTimeout(timer);
            ws.destroy();
            reject(error instanceof Error ? error : new Error('Invalid welcome JSON'));
          }
        },
        onError: (error) => {
          if (settled) {
            return;
          }

          settled = true;
          clearTimeout(timer);
          reject(new BridgeError('rex_unavailable', `Rex handshake error: ${error.message}`));
        },
        onClose: (code) => {
          if (settled) {
            return;
          }

          settled = true;
          clearTimeout(timer);
          reject(new BridgeError('rex_unavailable', `Rex closed during handshake (${code}).`));
        },
      };

      ws.sendText(hello);
    });
  }

  private handleDisconnect(ws: RawWebSocket, reason: string): void {
    if (this.ws !== ws) {
      return;
    }

    this.stopKeepalive();
    this.ws = null;
    this.disconnectedAt = Date.now();
    this.rejectAllPending(new BridgeError('rex_unavailable', `Rex disconnected: ${reason}`));
    this.options.onDisconnected?.(redactSecrets(reason));

    if (!this.stopped && this.options.autoReconnect) {
      this.scheduleReconnect();
    }
  }

  private scheduleReconnect(): void {
    if (this.stopped || this.reconnectTimer) {
      return;
    }

    const base = Math.min(10_000, 500 * 2 ** this.reconnectAttempt);

    this.reconnectAttempt += 1;
    const jitter = base * (0.8 + Math.random() * 0.4);

    this.reconnectTimer = setTimeout(() => {
      this.reconnectTimer = null;

      if (this.stopped) {
        return;
      }

      this.connect().catch(() => {
        if (!this.stopped && this.options.autoReconnect) {
          this.scheduleReconnect();
        }
      });
    }, Math.round(jitter));
  }

  private async refreshAttachedViews(): Promise<void> {
    const views: RexSessionView[] = [];

    for (const sessionId of this.attachedSessionIds) {
      try {
        const res = await this.sessionView(sessionId);

        this.acceptSessionRevision(res.payload.session_id, res.payload.revision);
        views.push(res.payload);
      } catch {
        // Session may have been destroyed while disconnected.
      }
    }

    if (views.length > 0) {
      this.options.onResumedViews?.(views);
    }
  }

  private handleMessage(raw: string): void {
    let parsed: Record<string, unknown>;

    try {
      parsed = JSON.parse(raw) as Record<string, unknown>;
    } catch {
      this.recordWireMismatch('control_malformed_json');

      return;
    }

    if (parsed.type === 'response') {
      const id = typeof parsed.id === 'string' ? parsed.id : '';
      const entry = this.pending.get(id);

      if (!entry) {
        return;
      }

      this.pending.delete(id);
      clearTimeout(entry.timer);

      const errorObj = parsed.error as RexRpcErrorPayload | undefined;

      if (errorObj) {
        entry.reject(
          new RexRpcError(
            errorObj.code ?? 'internal',
            errorObj.message ?? `Rex RPC ${entry.method} failed`,
            errorObj.status ?? 500
          )
        );

        return;
      }

      const seq = typeof parsed.seq === 'number' ? parsed.seq : 0;

      entry.resolve({ seq, payload: parsed.payload });

      return;
    }

    if (parsed.type === 'event') {
      const seq = typeof parsed.seq === 'number' ? parsed.seq : 0;
      const envelope: RexEventEnvelope = {
        type: 'event',
        seq,
        payload: (parsed.payload as Record<string, unknown>) ?? {},
      };

      if (this.bufferingEvents) {
        this.eventBuffer.push(envelope);

        return;
      }

      if (seq > 0 && seq <= this.lastAppliedSeq) {
        return;
      }

      if (seq > 0 && seq > this.lastAppliedSeq + 1) {
        this.handleSeqGap(this.lastAppliedSeq + 1, seq);

        return;
      }

      if (seq > this.lastAppliedSeq) {
        this.lastAppliedSeq = seq;
      }

      this.options.onEvent?.(envelope);
    }
  }

  private rejectAllPending(error: Error): void {
    for (const [id, entry] of this.pending) {
      clearTimeout(entry.timer);
      entry.reject(error);
      this.pending.delete(id);
    }
  }

  private nextUniqueId(): string {
    for (;;) {
      const candidate = String(this.nextRpcId);

      this.nextRpcId += 1;

      if (!this.pending.has(candidate)) {
        return candidate;
      }
    }
  }

  private sendRawRpc<T>(
    method: string,
    payload: Record<string, unknown>,
    timeoutMs: number
  ): Promise<RexResponseResult<T>> {
    const ws = this.ws;

    if (!ws || !ws.isOpen) {
      return Promise.reject(new BridgeError('rex_unavailable', 'Not connected to Rex server.'));
    }

    const id = this.nextUniqueId();
    const frame = JSON.stringify({ type: 'request', id, method, payload });
    const frameBytes = Buffer.byteLength(frame, 'utf8');

    if (frameBytes > this.maxMessageBytes) {
      return Promise.reject(
        new BridgeError(
          'payload_too_large',
          `Rex RPC ${method} exceeds max_message_bytes (${frameBytes} > ${this.maxMessageBytes}).`
        )
      );
    }

    return new Promise<RexResponseResult<T>>((resolve, reject) => {
      const timer = setTimeout(() => {
        this.pending.delete(id);
        reject(new BridgeError('rex_unavailable', `Rex RPC ${method} timed out.`));
      }, timeoutMs);

      this.pending.set(id, {
        method,
        resolve: resolve as (result: RexResponseResult<unknown>) => void,
        reject,
        timer,
      });

      try {
        ws.sendText(frame);
      } catch (error) {
        this.pending.delete(id);
        clearTimeout(timer);
        reject(
          new BridgeError(
            'rex_unavailable',
            error instanceof Error ? error.message : 'Failed to write Rex RPC frame'
          )
        );
      }
    });
  }

  /**
   * Sends a Rex RPC, queueing sequential layout/focus/input RPCs in FIFO order.
   */
  rpc<T = Record<string, unknown>>(
    method: string,
    payload: Record<string, unknown> = {},
    opts?: { timeoutMs?: number; sequential?: boolean }
  ): Promise<RexResponseResult<T>> {
    const timeoutMs = opts?.timeoutMs ?? this.options.rpcTimeoutMs ?? DEFAULT_RPC_TIMEOUT_MS;
    const mustSerialize = opts?.sequential ?? SEQUENTIAL_METHODS.has(method);

    if (!mustSerialize) {
      return this.sendRawRpc<T>(method, payload, timeoutMs);
    }

    const run = this.sequentialChain.then(() => this.sendRawRpc<T>(method, payload, timeoutMs));

    this.sequentialChain = run.then(
      () => undefined,
      () => undefined
    );

    return run;
  }

  /** Serializes concurrent terminal.input / terminal.write calls targeting the same blockId. */
  private enqueueBlockInput<T>(blockId: string, fn: () => Promise<T>): Promise<T> {
    const prev = this.blockInputChains.get(blockId) ?? Promise.resolve();
    const run = prev.then(fn);
    const cleanup = run.then(
      () => {
        if (this.blockInputChains.get(blockId) === cleanup) {
          this.blockInputChains.delete(blockId);
        }
      },
      () => {
        if (this.blockInputChains.get(blockId) === cleanup) {
          this.blockInputChains.delete(blockId);
        }
      }
    );

    this.blockInputChains.set(blockId, cleanup);

    return run;
  }

  /**
   * Executes session.bootstrap in 1 RTT with strict seq reconciliation:
   * buffers inbound events during bootstrap, returns response view first,
   * drops buffered events with seq <= response.seq, then flushes seq > response.seq.
   */
  async bootstrap(
    params: {
      eventScope?: 'session' | 'all';
      preferredSessionId?: string;
      attachSessionIds?: string[];
      dataTickets?: RexBootstrapDataTicketRequest[];
    } = {}
  ): Promise<{ response: RexResponseResult<RexBootstrapResponse>; flushEvents: () => void }> {
    if (params.dataTickets && params.dataTickets.length > MAX_BOOTSTRAP_DATA_TICKETS) {
      throw new BridgeError(
        'invalid_request',
        `data_tickets may contain at most ${MAX_BOOTSTRAP_DATA_TICKETS} entries.`
      );
    }

    this.bufferingEvents = true;
    this.eventBuffer = [];

    const payload: Record<string, unknown> = {
      event_scope: params.eventScope ?? 'all',
    };

    if (params.preferredSessionId) {
      payload.preferred_session_id = params.preferredSessionId;
    }

    if (params.attachSessionIds && params.attachSessionIds.length > 0) {
      payload.attach_session_ids = params.attachSessionIds;
    }

    if (params.dataTickets && params.dataTickets.length > 0) {
      payload.data_tickets = params.dataTickets;
    }

    try {
      const response = await this.rpc<RexBootstrapResponse>('session.bootstrap', payload);
      const baselineSeq = response.seq;

      if (baselineSeq > this.lastAppliedSeq) {
        this.lastAppliedSeq = baselineSeq;
      }

      const views = collectBootstrapViews(response.payload);

      for (const view of views) {
        if (view.session_id) {
          this.attachedSessionIds.add(view.session_id);
          this.sessionRevisions.set(view.session_id, view.revision);
        }
      }

      const flushEvents = () => {
        const queued = this.eventBuffer;

        this.eventBuffer = [];
        this.bufferingEvents = false;

        for (const ev of queued) {
          if (ev.seq > 0 && ev.seq <= baselineSeq) {
            continue;
          }

          if (ev.seq > 0 && ev.seq > this.lastAppliedSeq + 1) {
            this.handleSeqGap(this.lastAppliedSeq + 1, ev.seq);

            return;
          }

          if (ev.seq > this.lastAppliedSeq) {
            this.lastAppliedSeq = ev.seq;
          }

          this.options.onEvent?.(ev);
        }
      };

      return { response, flushEvents };
    } catch (error) {
      this.bufferingEvents = false;
      this.eventBuffer = [];
      throw error;
    }
  }

  serverVersion(): Promise<
    RexResponseResult<{ rex_version?: string; version?: string; [key: string]: unknown }>
  > {
    return this.rpc('server.version', {});
  }

  sessionAttach(sessionId: string): Promise<RexResponseResult<RexAttachedSessionEnvelope>> {
    this.attachedSessionIds.add(sessionId);

    return this.rpc<RexAttachedSessionEnvelope>('session.attach', { session_id: sessionId });
  }

  sessionView(sessionId: string): Promise<RexResponseResult<RexSessionView>> {
    return this.rpc<RexSessionView>('session.view', { session_id: sessionId });
  }

  sessionCreate(params: {
    label?: string;
    cwd?: string;
    windowLabel?: string;
    blockLabel?: string;
    options?: RexTerminalLaunchOptions;
    idempotencyKey?: string;
  }): Promise<RexResponseResult<Record<string, unknown>>> {
    const idempotencyKey = validateIdempotencyKey(params.idempotencyKey);
    const blockSpec = buildBlockSpec({
      label: params.blockLabel,
      cwd: params.cwd,
      options: params.options,
    });

    const payload: Record<string, unknown> = {
      initial_windows: [
        {
          ...(params.windowLabel ? { window_label: params.windowLabel } : {}),
          layout: { block: blockSpec },
        },
      ],
    };

    if (params.label) {
      payload.label = params.label;
    }

    if (idempotencyKey) {
      payload.idempotency_key = idempotencyKey;
    }

    return this.rpc('session.create', payload);
  }

  sessionNewWindow(params: {
    sessionId: string;
    windowLabel?: string;
    blockLabel?: string;
    cwd?: string;
    options?: RexTerminalLaunchOptions;
    focus?: boolean;
    idempotencyKey?: string;
  }): Promise<RexResponseResult<Record<string, unknown>>> {
    const idempotencyKey = validateIdempotencyKey(params.idempotencyKey);
    const blockSpec = buildBlockSpec({
      label: params.blockLabel,
      cwd: params.cwd,
      options: params.options,
    });

    const payload: Record<string, unknown> = {
      session_id: params.sessionId,
      layout: { block: blockSpec },
      focus: params.focus ?? false,
    };

    if (params.windowLabel) {
      payload.window_label = params.windowLabel;
    }

    if (idempotencyKey) {
      payload.idempotency_key = idempotencyKey;
    }

    return this.rpc('session.new_window', payload);
  }

  sessionNewSplit(params: {
    sessionId: string;
    anchorId: string;
    direction: 'right' | 'down';
    side?: 'before' | 'after';
    ratio?: number;
    blockLabel?: string;
    cwd?: string;
    options?: RexTerminalLaunchOptions;
    focus?: boolean;
    idempotencyKey?: string;
  }): Promise<RexResponseResult<Record<string, unknown>>> {
    const idempotencyKey = validateIdempotencyKey(params.idempotencyKey);
    const blockSpec = buildBlockSpec({
      label: params.blockLabel,
      cwd: params.cwd,
      options: params.options,
    });
    const payload: Record<string, unknown> = {
      session_id: params.sessionId,
      anchor_id: params.anchorId,
      direction: params.direction === 'right' ? 'horizontal' : 'vertical',
      side: params.side ?? 'after',
      layout: { block: blockSpec },
      focus: params.focus ?? false,
    };

    if (params.ratio !== undefined) {
      payload.ratio = params.ratio;
    }

    if (idempotencyKey) {
      payload.idempotency_key = idempotencyKey;
    }

    return this.rpc('session.new_split', payload);
  }

  sessionNewBlock(params: {
    sessionId: string;
    flavor?: string;
    label?: string;
    cwd?: string;
    options?: RexTerminalLaunchOptions;
    idempotencyKey?: string;
  }): Promise<RexResponseResult<Record<string, unknown>>> {
    const idempotencyKey = validateIdempotencyKey(params.idempotencyKey);
    const opts = buildTerminalOptions(params.cwd, params.options);
    const payload: Record<string, unknown> = {
      session_id: params.sessionId,
      flavor: params.flavor ?? 'com.superlogical.terminal.shell',
    };

    if (opts) {
      payload.options = opts;
    }

    if (params.label) {
      payload.label = params.label;
    }

    if (idempotencyKey) {
      payload.idempotency_key = idempotencyKey;
    }

    return this.rpc('session.new_block', payload);
  }

  sessionNewLayer(params: {
    sessionId: string;
    windowId?: string;
    bounds?: readonly [number, number, number, number];
    blockLabel?: string;
    cwd?: string;
    options?: RexTerminalLaunchOptions;
    layout?: Record<string, unknown>;
    focus?: boolean;
    idempotencyKey?: string;
  }): Promise<RexResponseResult<Record<string, unknown>>> {
    const idempotencyKey = validateIdempotencyKey(params.idempotencyKey);
    const layout =
      params.layout ??
      ({
        block: buildBlockSpec({
          label: params.blockLabel,
          cwd: params.cwd,
          options: params.options,
        }),
      } as Record<string, unknown>);
    const payload: Record<string, unknown> = {
      session_id: params.sessionId,
      layout,
      focus: params.focus ?? false,
    };

    if (params.windowId) {
      payload.window_id = params.windowId;
    }

    if (params.bounds) {
      payload.bounds = [...params.bounds];
    }

    if (idempotencyKey) {
      payload.idempotency_key = idempotencyKey;
    }

    return this.rpc('session.new_layer', payload);
  }

  sessionSetLabel(
    sessionId: string,
    label: string
  ): Promise<RexResponseResult<Record<string, unknown>>> {
    return this.rpc('session.set_label', { session_id: sessionId, label });
  }

  sessionSetWindowLabel(
    sessionId: string,
    windowId: string,
    label: string
  ): Promise<RexResponseResult<Record<string, unknown>>> {
    return this.rpc('session.set_window_label', {
      session_id: sessionId,
      window_id: windowId,
      label,
    });
  }

  sessionSetBlockLabel(
    sessionId: string,
    blockId: string,
    label: string
  ): Promise<RexResponseResult<Record<string, unknown>>> {
    return this.rpc('session.set_block_label', {
      session_id: sessionId,
      block_id: blockId,
      label,
    });
  }

  sessionFocusWindow(
    sessionId: string,
    windowId: string
  ): Promise<RexResponseResult<Record<string, unknown>>> {
    return this.rpc('session.focus_window', {
      session_id: sessionId,
      window_id: windowId,
    });
  }

  sessionFocusBlock(
    sessionId: string,
    blockId: string
  ): Promise<RexResponseResult<Record<string, unknown>>> {
    return this.rpc('session.focus_block', {
      session_id: sessionId,
      block_id: blockId,
    });
  }

  sessionDestroy(
    sessionId: string,
    undoableForSecs?: number
  ): Promise<RexResponseResult<Record<string, unknown>>> {
    const payload: Record<string, unknown> = { session_id: sessionId };

    if (undoableForSecs !== undefined) {
      payload.undoable_for_secs = validateUndoableSecs(undoableForSecs);
    }

    return this.rpc('session.destroy', payload);
  }

  sessionCloseWindow(
    sessionId: string,
    windowId: string,
    undoableForSecs?: number
  ): Promise<RexResponseResult<Record<string, unknown>>> {
    const payload: Record<string, unknown> = {
      session_id: sessionId,
      window_id: windowId,
    };

    if (undoableForSecs !== undefined) {
      payload.undoable_for_secs = validateUndoableSecs(undoableForSecs);
    }

    return this.rpc('session.close_window', payload);
  }

  blockClose(
    sessionId: string,
    blockId: string,
    undoableForSecs?: number
  ): Promise<RexResponseResult<Record<string, unknown>>> {
    const payload: Record<string, unknown> = {
      session_id: sessionId,
      block_id: blockId,
    };

    if (undoableForSecs !== undefined) {
      payload.undoable_for_secs = validateUndoableSecs(undoableForSecs);
    }

    return this.rpc('block.close', payload);
  }

  clientUndoClose(): Promise<RexResponseResult<Record<string, unknown>>> {
    return this.rpc('client.undo_close', {});
  }

  /**
   * Claims block ownership with explicit non-empty `block_ids: [blockId]` (invariant O1).
   * Note (Pin P3): `mode: "request"` never preempts an active owner and never downgrades an
   * existing `"take"` claim on the same client; use `downgradeBlockOwnership` for `take -> request`.
   */
  ownBlock(
    sessionId: string,
    blockId: string,
    mode: 'request' | 'take' = 'take'
  ): Promise<RexResponseResult<Record<string, unknown>>> {
    if (!blockId || blockId.trim().length === 0) {
      // Invariant O1: omitting block_ids claims every open block in the session.
      return Promise.reject(
        new BridgeError('invalid_request', 'ownBlock requires a non-empty blockId.')
      );
    }

    return this.rpc('session.own_block', {
      session_id: sessionId,
      block_ids: [blockId],
      mode,
    });
  }

  /** Downgrades an existing `"take"` claim to `"request"` via `disown_block` then `own_block` (Pin P3). */
  async downgradeBlockOwnership(
    sessionId: string,
    blockId: string
  ): Promise<RexResponseResult<Record<string, unknown>>> {
    await this.disownBlock(sessionId, blockId);

    return this.ownBlock(sessionId, blockId, 'request');
  }

  disownBlock(
    sessionId: string,
    blockId: string
  ): Promise<RexResponseResult<Record<string, unknown>>> {
    if (!blockId || blockId.trim().length === 0) {
      // Invariant O1: omitting block_ids disowns every open block in the session.
      return Promise.reject(
        new BridgeError('invalid_request', 'disownBlock requires a non-empty blockId.')
      );
    }

    return this.rpc('session.disown_block', {
      session_id: sessionId,
      block_ids: [blockId],
    });
  }

  dataConnect(
    sessionId: string,
    blockId: string,
    dataRefId = 'terminal'
  ): Promise<RexResponseResult<{ ticket: string; expires_in_ms?: number }>> {
    return this.rpc('data.connect', {
      session_id: sessionId,
      block_id: blockId,
      data_ref_id: dataRefId,
      subprotocol: 'rex.data.terminal.v1',
    });
  }

  clientList(
    kinds?: string[]
  ): Promise<RexResponseResult<{ clients?: Array<Record<string, unknown>> }>> {
    return this.rpc('client.list', kinds ? { kinds } : {});
  }

  clientInspect(clientId: string): Promise<RexResponseResult<Record<string, unknown>>> {
    return this.rpc('client.inspect', { client_id: clientId });
  }

  clientPerform(params: {
    clientId: string;
    action: string;
    sessionId?: string;
    blockId?: string;
    args?: Record<string, unknown>;
  }): Promise<RexResponseResult<Record<string, unknown>>> {
    const payload: Record<string, unknown> = {
      client_id: params.clientId,
      action: params.action,
      origin: 'rex-bridge',
    };

    if (params.sessionId) {
      payload.session_id = params.sessionId;
    }

    if (params.blockId) {
      payload.block_id = params.blockId;
    }

    if (params.args) {
      payload.args = params.args;
    }

    return this.rpc('client.perform', payload);
  }

  clientReply(params: {
    callId: string;
    result?: unknown;
    error?: { code: string; message: string };
  }): Promise<RexResponseResult<Record<string, unknown>>> {
    const payload: Record<string, unknown> = {
      call_id: params.callId,
    };

    if (params.error) {
      payload.error = params.error;
    } else {
      payload.result = params.result ?? null;
    }

    return this.rpc('client.reply', payload);
  }

  terminalMethod<T = Record<string, unknown>>(
    methodSuffix: string,
    sessionId: string,
    blockId: string,
    args: Record<string, unknown> = {}
  ): Promise<RexResponseResult<T>> {
    return this.rpc<T>(`com.superlogical.terminal.${methodSuffix}`, {
      session_id: sessionId,
      block_id: blockId,
      args,
    });
  }

  terminalInput(
    sessionId: string,
    blockId: string,
    parts: RexTerminalInputPart[]
  ): Promise<RexResponseResult<{ bytes_written: number }>> {
    return this.enqueueBlockInput(blockId, () =>
      this.terminalMethod<{ bytes_written: number }>('input', sessionId, blockId, { parts })
    );
  }

  terminalWrite(
    sessionId: string,
    blockId: string,
    data: string
  ): Promise<RexResponseResult<{ bytes_written: number }>> {
    return this.enqueueBlockInput(blockId, () =>
      this.terminalMethod<{ bytes_written: number }>('write', sessionId, blockId, { data })
    );
  }

  terminalFormat(
    sessionId: string,
    blockId: string,
    opts: {
      format?: 'vt' | 'text' | 'html';
      unwrap?: boolean;
      area?: Record<string, unknown>;
      maxBytes?: number;
      extraCursor?: boolean;
      extraScrollingRegion?: boolean;
      extraStyle?: boolean;
      extraKittyKeyboard?: boolean;
      extraModes?: boolean;
    } = {}
  ): Promise<RexResponseResult<{ content: string; total?: number; eof?: boolean }>> {
    // Pin P5: terminal.format accepts max_bytes (<= 983040) and extra_* flags, NOT `lines`.
    const args: Record<string, unknown> = {
      format: opts.format ?? 'vt',
      unwrap: opts.unwrap ?? true,
    };

    if (opts.area) {
      args.area = opts.area;
    }

    if (opts.maxBytes !== undefined) {
      args.max_bytes = Math.min(983_040, Math.max(1, Math.floor(opts.maxBytes)));
    }

    if (opts.extraCursor !== undefined) {
      args.extra_cursor = opts.extraCursor;
    }

    if (opts.extraScrollingRegion !== undefined) {
      args.extra_scrolling_region = opts.extraScrollingRegion;
    }

    if (opts.extraStyle !== undefined) {
      args.extra_style = opts.extraStyle;
    }

    if (opts.extraKittyKeyboard !== undefined) {
      args.extra_kitty_keyboard = opts.extraKittyKeyboard;
    }

    if (opts.extraModes !== undefined) {
      args.extra_modes = opts.extraModes;
    }

    return this.terminalMethod('format', sessionId, blockId, args);
  }

  terminalModes(
    sessionId: string,
    blockId: string
  ): Promise<
    RexResponseResult<{
      screen?: string;
      modes?: Array<{ name?: string; number?: number; ansi?: boolean; set?: boolean }> | null;
    }>
  > {
    return this.terminalMethod('modes', sessionId, blockId);
  }

  terminalProgramStatus(
    sessionId: string,
    blockId: string
  ): Promise<RexResponseResult<{ records?: Array<Record<string, unknown>> | null }>> {
    return this.terminalMethod('program_status', sessionId, blockId);
  }

  terminalProcess(
    sessionId: string,
    blockId: string
  ): Promise<RexResponseResult<Record<string, unknown>>> {
    return this.terminalMethod('process', sessionId, blockId);
  }

  terminalPorts(
    sessionId: string,
    blockId: string
  ): Promise<RexResponseResult<Record<string, unknown>>> {
    return this.terminalMethod('ports', sessionId, blockId);
  }

  terminalSize(
    sessionId: string,
    blockId: string
  ): Promise<
    RexResponseResult<{
      columns?: number;
      rows?: number;
      cell_width_px?: number;
      cell_height_px?: number;
      owner?: string | null;
    }>
  > {
    return this.terminalMethod('size', sessionId, blockId);
  }

  terminalResize(
    sessionId: string,
    blockId: string,
    cols: number,
    rows: number,
    cellWidthPx?: number,
    cellHeightPx?: number
  ): Promise<RexResponseResult<Record<string, unknown>>> {
    const args: Record<string, unknown> = {
      columns: cols,
      rows,
    };

    if (cellWidthPx !== undefined) {
      args.cell_width_px = cellWidthPx;
    }

    if (cellHeightPx !== undefined) {
      args.cell_height_px = cellHeightPx;
    }

    return this.terminalMethod('resize', sessionId, blockId, args);
  }

  terminalTitle(
    sessionId: string,
    blockId: string
  ): Promise<RexResponseResult<{ title?: string; owner?: string | null }>> {
    return this.terminalMethod('title', sessionId, blockId);
  }
}

export function unwrapSessionView(
  entry: RexAttachedSessionEnvelope | RexSessionView | null | undefined
): RexSessionView | null {
  if (!entry || typeof entry !== 'object') {
    return null;
  }

  const candidate =
    'view' in entry && entry.view && typeof entry.view === 'object'
      ? entry.view
      : (entry as RexSessionView);

  if (typeof candidate.session_id !== 'string' || typeof candidate.revision !== 'number') {
    return null;
  }

  return candidate;
}

export function collectBootstrapSessionIds(bootstrap: RexBootstrapResponse): string[] {
  const ids = new Set<string>();

  for (const s of bootstrap.attach_all?.sessions ?? []) {
    if (s && typeof s.session_id === 'string') {
      ids.add(s.session_id);
    }
  }

  for (const s of bootstrap.server_status?.sessions ?? []) {
    if (s && typeof s.session_id === 'string') {
      ids.add(s.session_id);
    }
  }

  for (const view of collectBootstrapViews(bootstrap)) {
    ids.add(view.session_id);
  }

  return Array.from(ids);
}

export function collectBootstrapViews(bootstrap: RexBootstrapResponse): RexSessionView[] {
  const byId = new Map<string, RexSessionView>();

  const add = (raw: RexAttachedSessionEnvelope | RexSessionView | null | undefined) => {
    const view = unwrapSessionView(raw);

    if (!view) {
      return;
    }

    const prev = byId.get(view.session_id);

    if (!prev || view.revision >= prev.revision) {
      byId.set(view.session_id, view);
    }
  };

  add(bootstrap.selected_session);

  if (Array.isArray(bootstrap.attached_sessions)) {
    for (const entry of bootstrap.attached_sessions) {
      add(entry);
    }
  }

  return Array.from(byId.values());
}
