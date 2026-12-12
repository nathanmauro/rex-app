// HTTP + Multiplexed WS /ws server implementing the complete rex-bridge.v1 protocol.

import { tmpdir } from 'node:os';
import { join } from 'node:path';
import type { Server, ServerWebSocket } from 'bun';
import { authorizeRequest } from './auth.ts';
import type { BackendKind, SinkWriteResult, TerminalSink } from './backend.ts';
import type { BridgeConfig } from './config.ts';
import { DemoBridgeEngine } from './demo.ts';
import type { BridgeEngine } from './engine.ts';
import {
  BLOCK_FILES_CAPABILITY,
  MAX_UPLOAD_BYTES,
  isFileUploadEngine,
  isFilesRoute,
  sweepStaging,
  tryHandleFilesRoute,
} from './routes-files.ts';
import { createLensRouter, type BlockContext } from './routes-lens.ts';
import {
  optionalLabel,
  tryHandleLifecycleRoute,
  type LifecycleEngine,
} from './routes-lifecycle.ts';
import { resolveTranscriptForBlock } from './transcripts.ts';
import { primeProcessProbes } from './transcripts-agy.ts';
import { LensError } from './types-lens.ts';
import type {
  ActiveFocusState,
  AgentKind,
  BridgeBroadcastEvent,
  PromptAnswerRequest,
  SendRequest,
  VoiceAttachRequest,
} from './types.ts';
import {
  BRIDGE_VERSION,
  BridgeError,
  PROTOCOL_VERSION,
  encodeTerminalBinaryFrame,
} from './types.ts';
import { createUnifiedEngine, RESERVED_HERDR_BRIDGE_PORTS } from './unified-engine.ts';
import type { GitCache } from './git.ts';
import { formatSseEvent } from './voice.ts';

const BINARY_CHUNK_SIZE = 32 * 1024;
// Herdr streams keep each downstream frame ([0x01][streamId] + payload) within 32 KiB.
const HERDR_SLICE_BYTES = 32_766;
const SSE_HEARTBEAT_MS = 15_000;
const LINEAGE_POLL_MS = 2_000;
const MAX_JSON_BODY_BYTES = 512 * 1024;
const SERVER_LENS_CAPABILITIES = [
  'lineage',
  'stage_transcripts',
  'media_hmac',
  'commands',
  'branch_diff',
  'lifecycle_v2',
  'agy_transcripts',
  'incremental_transcript_index',
] as const;

function isLifecycleEngine(engine: BridgeEngine): engine is BridgeEngine & LifecycleEngine {
  return (
    typeof (engine as Partial<LifecycleEngine>).renameSession === 'function' &&
    typeof (engine as Partial<LifecycleEngine>).undoClose === 'function'
  );
}

/** Optional unified-engine hooks, feature-detected so Demo and bare Live engines still work. */
interface UnifiedHooks {
  setClientCount?(count: number): void;
  setFocusSubscription?(key: string, backends: BackendKind[] | null): void;
  getActiveFocus?(): ActiveFocusState;
  reportFocus?(backend: BackendKind, blockId: string | null): ActiveFocusState;
  herdrStats?(): unknown;
  getBlockContext?(blockId: string): Promise<BlockContext | null>;
  readonly sharedGit?: GitCache;
}

const ALL_FOCUS_BACKENDS: BackendKind[] = ['rex', 'herdr'];
const DEMO_UNIFIED_CAPABILITIES = ['herdr-backend', 'follow-focus', 'history-tiers'] as const;

function parseFocusBackends(raw: unknown): BackendKind[] {
  if (raw === undefined || raw === null) {
    return ALL_FOCUS_BACKENDS;
  }

  if (!Array.isArray(raw) || raw.some((b) => b !== 'rex' && b !== 'herdr')) {
    throw new BridgeError('invalid_request', 'backends must be an array of "rex" | "herdr".');
  }

  return Array.from(new Set(raw as BackendKind[]));
}

function decodeBytesB64(raw: unknown): Uint8Array | undefined {
  if (raw === undefined || raw === null) {
    return undefined;
  }

  if (typeof raw !== 'string' || !/^[A-Za-z0-9+/]*={0,2}$/.test(raw)) {
    throw new BridgeError('invalid_request', 'bytesB64 must be standard base64.');
  }

  const bytes = new Uint8Array(Buffer.from(raw, 'base64'));

  if (bytes.byteLength > 4096) {
    throw new BridgeError('payload_too_large', 'Raw terminal input exceeds 4 KiB limit.');
  }

  return bytes;
}

interface ActiveSocketStream {
  blockId: string;
  streamId: number;
  mode: 'watch' | 'fit';
  unsubscribe: () => void;
}

interface WsClientData {
  id: number;
  helloReceived: boolean;
  voiceSubscribed: boolean;
  transcriptSubs: Map<string, () => void>;
  lineageSubs: Map<string, { timer: ReturnType<typeof setInterval>; lastEtag: string | null }>;
  terminalStreams: Map<number, ActiveSocketStream>;
  searches: Map<string, AbortController>;
  focusBackends: BackendKind[] | null;
  lastFocusSeq: number;
  drainListeners: Set<() => void>;
}

interface SseClient {
  send: (event: string, data: unknown) => void;
  close: () => void;
}

class MutationRateLimiter {
  private readonly max: number;
  private readonly windowMs: number;
  private buckets = new Map<string, number[]>();

  constructor(max: number, windowMs: number) {
    this.max = max;
    this.windowMs = windowMs;
  }

  check(key: string): void {
    if (this.max <= 0) {
      return;
    }

    const now = Date.now();
    const cutoff = now - this.windowMs;
    const timestamps = (this.buckets.get(key) ?? []).filter((t) => t > cutoff);

    if (timestamps.length >= this.max) {
      this.buckets.set(key, timestamps);
      throw new BridgeError('rate_limited', 'Too many mutating requests; retry shortly.');
    }

    timestamps.push(now);
    this.buckets.set(key, timestamps);
  }
}

function jsonOk(payload: unknown, status = 200): Response {
  return Response.json(payload, {
    status,
    headers: { 'cache-control': 'no-store' },
  });
}

function decodeSegment(raw: string): string {
  try {
    return decodeURIComponent(raw);
  } catch {
    throw new BridgeError('invalid_request', 'Malformed percent-encoding in URL path.');
  }
}

async function readBoundedText(request: Request, maxBytes: number): Promise<string> {
  const declaredLen = Number(request.headers.get('content-length') ?? 0);

  if (Number.isFinite(declaredLen) && declaredLen > maxBytes) {
    throw new BridgeError('payload_too_large', 'JSON request body exceeds size limit.');
  }

  const stream = request.body;

  if (!stream) {
    return '';
  }

  const reader = stream.getReader();
  const chunks: Uint8Array[] = [];
  let total = 0;

  try {
    for (;;) {
      const { done, value } = await reader.read();

      if (done) {
        break;
      }

      total += value.byteLength;

      if (total > maxBytes) {
        await reader.cancel().catch(() => {});
        throw new BridgeError('payload_too_large', 'JSON request body exceeds size limit.');
      }

      chunks.push(value);
    }
  } finally {
    reader.releaseLock();
  }

  if (total === 0) {
    return '';
  }

  return Buffer.concat(chunks, total).toString('utf8');
}

async function readJsonBody<T extends Record<string, unknown>>(
  request: Request,
  opts?: { allowEmpty?: boolean }
): Promise<T> {
  const text = await readBoundedText(request, MAX_JSON_BODY_BYTES);

  if (text.trim().length === 0) {
    if (opts?.allowEmpty) {
      return {} as T;
    }

    throw new BridgeError('invalid_request', 'Expected a JSON request body.');
  }

  const contentType = (request.headers.get('content-type') ?? '').toLowerCase();

  if (contentType.split(';')[0]!.trim() !== 'application/json') {
    throw new BridgeError(
      'invalid_request',
      'Content-Type: application/json is required for JSON bodies.'
    );
  }

  let parsed: unknown;

  try {
    parsed = JSON.parse(text);
  } catch {
    throw new BridgeError('invalid_request', 'Malformed JSON request body.');
  }

  if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) {
    throw new BridgeError('invalid_request', 'JSON request body must be an object.');
  }

  return parsed as T;
}

function requireString(obj: Record<string, unknown>, field: string): string {
  const val = obj[field];

  if (typeof val !== 'string' || val.trim().length === 0) {
    throw new BridgeError('invalid_request', `Field "${field}" must be a non-empty string.`);
  }

  return val;
}

function optionalBool(obj: Record<string, unknown>, field: string): boolean | undefined {
  const val = obj[field];

  if (val === undefined) {
    return undefined;
  }

  if (typeof val !== 'boolean') {
    throw new BridgeError('invalid_request', `Field "${field}" must be a boolean.`);
  }

  return val;
}

function optionalString(obj: Record<string, unknown>, field: string): string | undefined {
  const val = obj[field];

  if (val === undefined || val === null) {
    return undefined;
  }

  if (typeof val !== 'string') {
    throw new BridgeError('invalid_request', `Field "${field}" must be a string.`);
  }

  return val;
}

function optionalInt(obj: Record<string, unknown>, field: string): number | undefined {
  const val = obj[field];

  if (val === undefined || val === null) {
    return undefined;
  }

  if (typeof val !== 'number' || !Number.isInteger(val)) {
    throw new BridgeError('invalid_request', `Field "${field}" must be an integer.`);
  }

  return val;
}

function optionalAgentKind(obj: Record<string, unknown>, field: string): AgentKind | undefined {
  const val = optionalString(obj, field);

  if (val === undefined) {
    return undefined;
  }

  if (val !== 'claude' && val !== 'codex' && val !== 'agy' && val !== 'shell') {
    throw new BridgeError('invalid_request', `Invalid ${field}: expected claude|codex|agy|shell.`);
  }

  return val;
}

function sendWsJson(ws: ServerWebSocket<WsClientData>, payload: unknown): void {
  try {
    ws.sendText(JSON.stringify(payload));
  } catch {
    // Ignore sends to closing sockets.
  }
}

function sendWsBinaryChunked(
  ws: ServerWebSocket<WsClientData>,
  streamId: number,
  bytes: Uint8Array
): void {
  if (bytes.byteLength === 0) {
    return;
  }

  for (let offset = 0; offset < bytes.byteLength; offset += BINARY_CHUNK_SIZE) {
    const slice = bytes.subarray(offset, Math.min(bytes.byteLength, offset + BINARY_CHUNK_SIZE));

    try {
      ws.sendBinary(encodeTerminalBinaryFrame(streamId, slice));
    } catch {
      return;
    }
  }
}

function socketBufferedAmount(ws: ServerWebSocket<WsClientData>): number {
  const probe = ws as unknown as { getBufferedAmount?: () => number };

  return typeof probe.getBufferedAmount === 'function' ? probe.getBufferedAmount() : 0;
}

/** Backpressure-aware byte path: reports Bun's send status so the provider can gate credit. */
function createTerminalSink(ws: ServerWebSocket<WsClientData>, streamId: number): TerminalSink {
  return {
    write(bytes: Uint8Array): SinkWriteResult {
      let result: SinkWriteResult = 'ok';

      for (let offset = 0; offset < bytes.byteLength; offset += HERDR_SLICE_BYTES) {
        const slice = bytes.subarray(
          offset,
          Math.min(bytes.byteLength, offset + HERDR_SLICE_BYTES)
        );
        let status: number;

        try {
          status = ws.sendBinary(encodeTerminalBinaryFrame(streamId, slice));
        } catch {
          return 'dropped';
        }

        if (status === 0) {
          return 'dropped';
        }

        if (status === -1) {
          result = 'backpressure';
        }
      }

      return result;
    },
    bufferedAmount: () => socketBufferedAmount(ws),
    onDrain(listener: () => void): () => void {
      ws.data.drainListeners.add(listener);

      return () => {
        ws.data.drainListeners.delete(listener);
      };
    },
  };
}

export interface RunningBridgeServer {
  readonly server: Server<WsClientData>;
  readonly engine: BridgeEngine;
  readonly port: number;
  readonly host: string;
  readonly url: string;
  readonly wsUrl: string;
  stop(): Promise<void>;
}

export async function startBridgeServer(
  config: BridgeConfig,
  opts?: { engine?: BridgeEngine; sseHeartbeatMs?: number }
): Promise<RunningBridgeServer> {
  const engine: BridgeEngine =
    opts?.engine ?? (config.demo ? new DemoBridgeEngine(config) : createUnifiedEngine(config));
  const hooks = engine as unknown as UnifiedHooks;

  if (!config.demo && RESERVED_HERDR_BRIDGE_PORTS.has(config.port)) {
    throw new Error(`Port ${config.port} belongs to herdr-bridge; rex-bridge refuses to bind it.`);
  }

  const rateLimiter = new MutationRateLimiter(config.rateLimitMax, config.rateLimitWindowMs);
  const sseHeartbeatMs = opts?.sseHeartbeatMs ?? SSE_HEARTBEAT_MS;

  const wsClients = new Set<ServerWebSocket<WsClientData>>();
  const sseClients = new Set<SseClient>();
  let nextClientId = 1;

  const unsubscribeEngine = engine.onEvent((event: BridgeBroadcastEvent) => {
    if (event.t === 'voice_place' || event.t === 'voice_caption' || event.t === 'voice_warning') {
      const ssePayload =
        event.t === 'voice_place'
          ? event.voice
          : event.t === 'voice_caption'
            ? event.segment
            : event;

      for (const sse of sseClients) {
        sse.send(event.t, ssePayload);
      }

      for (const ws of wsClients) {
        if (ws.data.voiceSubscribed) {
          sendWsJson(ws, event);
        }
      }

      return;
    }

    if (event.t === 'transcript_append' || event.t === 'transcript_update') {
      for (const ws of wsClients) {
        if (ws.data.transcriptSubs.has(event.blockId)) {
          sendWsJson(ws, event);
        }
      }

      return;
    }

    if (event.t === 'focus_changed') {
      for (const ws of wsClients) {
        sendFocus(ws, event.activeFocus);
      }

      return;
    }

    for (const ws of wsClients) {
      sendWsJson(ws, event);
    }
  });

  await engine.start();

  const stagingRoot = config.demo
    ? join(tmpdir(), `rex-bridge-demo-uploads-${process.pid}`)
    : join(config.stateDir, 'upload-staging');

  sweepStaging(stagingRoot);

  const lensRouter = createLensRouter({
    homeDir: config.homeDir,
    stateDir: config.demo ? undefined : config.stateDir,
    fixturesDir: config.fixturesDir,
    git: hooks.sharedGit,
    blocks: {
      async getBlockContext(blockId: string): Promise<BlockContext | null> {
        // Unified engines answer from the cached record (and an empty lens for remote panes).
        if (!config.demo && typeof hooks.getBlockContext === 'function') {
          return await hooks.getBlockContext(blockId);
        }

        try {
          const detail = await engine.getBlockDetail(blockId);

          if (!config.demo) {
            await primeProcessProbes(detail.process);
          }

          const transcript = config.demo
            ? null
            : resolveTranscriptForBlock(
                config.homeDir,
                detail.block.agent,
                detail.process,
                detail.block.cwd
              );

          return {
            blockId: detail.block.blockId,
            agent: detail.block.agent,
            cwd: detail.process?.foreground?.cwd ?? detail.block.cwd ?? '',
            title: detail.block.title,
            process: detail.process,
            transcript,
          };
        } catch (error) {
          if (error instanceof BridgeError && error.code === 'not_found') {
            return null;
          }

          throw error;
        }
      },
      getHostName(): string {
        return config.hostName;
      },
      isDemoMode(): boolean {
        return config.demo;
      },
      async getDemoDiff(blockId: string) {
        return await engine.getDiff(blockId);
      },
    },
  });

  const sendFocus = (ws: ServerWebSocket<WsClientData>, focus: ActiveFocusState): void => {
    if (ws.data.focusBackends === null || focus.seq <= ws.data.lastFocusSeq) {
      return;
    }

    ws.data.lastFocusSeq = focus.seq;
    sendWsJson(ws, { t: 'focus_changed', activeFocus: focus });
  };

  const currentFocus = (): ActiveFocusState => {
    if (typeof hooks.getActiveFocus === 'function') {
      return hooks.getActiveFocus();
    }

    return {
      seq: 0,
      updatedAt: new Date(0).toISOString(),
      backend: null,
      blockId: null,
      byBackend: { rex: null, herdr: null },
    };
  };

  const cleanupWsClient = (ws: ServerWebSocket<WsClientData>) => {
    const wasMember = wsClients.delete(ws);

    if (wasMember) {
      hooks.setClientCount?.(wsClients.size);
    }

    if (ws.data.focusBackends !== null) {
      ws.data.focusBackends = null;
      hooks.setFocusSubscription?.(`ws:${ws.data.id}`, null);
    }

    ws.data.drainListeners.clear();

    for (const stream of ws.data.terminalStreams.values()) {
      try {
        stream.unsubscribe();
      } catch {
        // Ignore cleanup errors.
      }
    }

    ws.data.terminalStreams.clear();

    for (const unsub of ws.data.transcriptSubs.values()) {
      try {
        unsub();
      } catch {
        // Ignore cleanup errors.
      }
    }

    ws.data.transcriptSubs.clear();

    for (const sub of ws.data.lineageSubs.values()) {
      clearInterval(sub.timer);
    }

    ws.data.lineageSubs.clear();

    for (const controller of ws.data.searches.values()) {
      controller.abort();
    }

    ws.data.searches.clear();
  };

  const handleWsMessage = async (
    ws: ServerWebSocket<WsClientData>,
    raw: string | Buffer
  ): Promise<void> => {
    const text = typeof raw === 'string' ? raw : raw.toString('utf8');
    let msg: Record<string, unknown>;

    try {
      const parsed = JSON.parse(text) as unknown;

      if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) {
        sendWsJson(ws, {
          t: 'error',
          code: 'invalid_request',
          message: 'Expected JSON object frame.',
        });

        return;
      }

      msg = parsed as Record<string, unknown>;
    } catch {
      sendWsJson(ws, { t: 'error', code: 'invalid_request', message: 'Malformed JSON frame.' });

      return;
    }

    const type = typeof msg.t === 'string' ? msg.t : '';

    try {
      switch (type) {
        case 'hello': {
          ws.data.helloReceived = true;
          const state = engine.getState();

          sendWsJson(ws, {
            t: 'welcome',
            protocolVersion: PROTOCOL_VERSION,
            mode: engine.mode,
            serverVersion: BRIDGE_VERSION,
            hostName: state.host.hostName,
            rexConnected: state.host.rexConnected,
            rexApiRevision: state.host.rexApiRevision,
            ...(state.host.herdrConnected !== undefined
              ? { herdrConnected: state.host.herdrConnected }
              : {}),
          });

          const lastRevision = typeof msg.lastRevision === 'number' ? msg.lastRevision : null;

          if (lastRevision === null || lastRevision !== state.revision) {
            sendWsJson(ws, { t: 'snapshot', state });
          }

          return;
        }

        case 'ping': {
          const ts = typeof msg.ts === 'number' ? msg.ts : Date.now();

          sendWsJson(ws, { t: 'pong', ts, serverTs: Date.now() });

          return;
        }

        case 'subscribe_terminal': {
          const blockId = requireString(msg, 'blockId');
          const streamId = msg.streamId;

          if (
            typeof streamId !== 'number' ||
            !Number.isInteger(streamId) ||
            streamId < 1 ||
            streamId > 255
          ) {
            throw new BridgeError('invalid_request', 'streamId must be an integer in 1..255.');
          }

          const modeRaw = msg.mode ?? 'watch';

          if (modeRaw !== 'watch' && modeRaw !== 'fit') {
            throw new BridgeError('invalid_request', 'mode must be "watch" or "fit".');
          }

          const cols = optionalInt(msg, 'cols');
          const rows = optionalInt(msg, 'rows');
          // Absent means "backend default": Rex keeps 2000, Herdr starts at the 200-line tier.
          const replayLines = optionalInt(msg, 'replayLines');
          const history = optionalInt(msg, 'history');

          // Replace any existing subscription bound to this streamId.
          const existing = ws.data.terminalStreams.get(streamId);

          if (existing) {
            existing.unsubscribe();
            ws.data.terminalStreams.delete(streamId);
          }

          try {
            const unsubscribe = await engine.subscribeTerminal(
              blockId,
              { mode: modeRaw, cols, rows, replayLines, history },
              {
                clientKey: `ws:${ws.data.id}`,
                sink: createTerminalSink(ws, streamId),
                onReady: (info, initialReplay) => {
                  sendWsJson(ws, {
                    t: 'terminal_ready',
                    ...info,
                    streamId,
                    reset: true,
                  });
                  sendWsBinaryChunked(ws, streamId, initialReplay);
                },
                onData: (chunk) => {
                  sendWsBinaryChunked(ws, streamId, chunk);
                },
                onMeta: (meta) => {
                  sendWsJson(ws, {
                    t: 'terminal_meta',
                    ...meta,
                    streamId,
                  });
                },
                onError: (message) => {
                  sendWsJson(ws, {
                    t: 'terminal_error',
                    blockId,
                    streamId,
                    error: message,
                  });
                },
              }
            );

            if (!wsClients.has(ws)) {
              unsubscribe();

              return;
            }

            ws.data.terminalStreams.set(streamId, {
              blockId,
              streamId,
              mode: modeRaw,
              unsubscribe,
            });
          } catch (error) {
            const message =
              error instanceof Error ? error.message : 'Failed to subscribe terminal.';

            sendWsJson(ws, {
              t: 'terminal_error',
              blockId,
              streamId,
              error: message,
            });
          }

          return;
        }

        case 'unsubscribe_terminal': {
          const streamId = typeof msg.streamId === 'number' ? msg.streamId : null;
          const blockId = typeof msg.blockId === 'string' ? msg.blockId : null;

          if (streamId !== null) {
            const existing = ws.data.terminalStreams.get(streamId);

            if (existing) {
              ws.data.terminalStreams.delete(streamId);
              existing.unsubscribe();
            }
          } else if (blockId !== null) {
            for (const [id, entry] of ws.data.terminalStreams) {
              if (entry.blockId === blockId) {
                ws.data.terminalStreams.delete(id);
                entry.unsubscribe();
              }
            }
          }

          return;
        }

        case 'terminal_resize': {
          const blockId = requireString(msg, 'blockId');
          const cols = optionalInt(msg, 'cols');
          const rows = optionalInt(msg, 'rows');

          if (cols === undefined || rows === undefined) {
            throw new BridgeError(
              'invalid_request',
              'terminal_resize requires integer cols and rows.'
            );
          }

          const fitEntry = Array.from(ws.data.terminalStreams.values()).find(
            (s) => s.blockId === blockId && s.mode === 'fit'
          );

          if (!fitEntry) {
            throw new BridgeError(
              'conflict',
              'terminal_resize is only permitted while subscribed in "fit" mode.'
            );
          }

          await engine.resizeBlock(blockId, cols, rows);

          return;
        }

        case 'terminal_input_raw': {
          const blockId = requireString(msg, 'blockId');
          const bytes = decodeBytesB64(msg.bytesB64);
          const data = typeof msg.data === 'string' ? msg.data : null;

          if (data === null && bytes === undefined) {
            throw new BridgeError(
              'invalid_request',
              'terminal_input_raw requires string data or bytesB64.'
            );
          }

          if (bytes !== undefined) {
            await engine.sendRawTerminalInput(blockId, data ?? '', bytes);
          } else {
            await engine.sendRawTerminalInput(blockId, data!);
          }

          return;
        }

        case 'subscribe_focus': {
          const backends = parseFocusBackends(msg.backends);

          ws.data.focusBackends = backends;
          hooks.setFocusSubscription?.(`ws:${ws.data.id}`, backends);
          // Hydrate at once; later changes arrive deduped by seq.
          ws.data.lastFocusSeq = -1;
          sendFocus(ws, currentFocus());

          return;
        }

        case 'unsubscribe_focus': {
          if (ws.data.focusBackends !== null) {
            ws.data.focusBackends = null;
            hooks.setFocusSubscription?.(`ws:${ws.data.id}`, null);
          }

          return;
        }

        case 'subscribe_transcript': {
          const blockId = requireString(msg, 'blockId');

          if (!ws.data.transcriptSubs.has(blockId)) {
            ws.data.transcriptSubs.set(blockId, engine.subscribeTranscript(blockId));
          }

          return;
        }

        case 'unsubscribe_transcript': {
          const blockId = requireString(msg, 'blockId');
          const unsub = ws.data.transcriptSubs.get(blockId);

          if (unsub) {
            ws.data.transcriptSubs.delete(blockId);
            unsub();
          }

          return;
        }

        case 'subscribe_lineage': {
          const blockId = requireString(msg, 'blockId');

          if (!ws.data.lineageSubs.has(blockId)) {
            const initialEtag = await lensRouter.getLineageEtag(blockId).catch(() => null);

            if (!wsClients.has(ws) || ws.data.lineageSubs.has(blockId)) {
              return;
            }

            const entry = {
              lastEtag: initialEtag,
              timer: setInterval(() => {
                if (!wsClients.has(ws)) {
                  return;
                }

                void lensRouter
                  .getLineageEtag(blockId)
                  .then((etag) => {
                    if (etag && etag !== entry.lastEtag && wsClients.has(ws)) {
                      entry.lastEtag = etag;
                      sendWsJson(ws, { t: 'lineage_update', blockId, etag });
                    }
                  })
                  .catch(() => {
                    // Ignore transient poll errors for vanished blocks.
                  });
              }, LINEAGE_POLL_MS),
            };

            ws.data.lineageSubs.set(blockId, entry);

            if (initialEtag) {
              sendWsJson(ws, { t: 'lineage_update', blockId, etag: initialEtag });
            }
          }

          return;
        }

        case 'unsubscribe_lineage': {
          const blockId = requireString(msg, 'blockId');
          const sub = ws.data.lineageSubs.get(blockId);

          if (sub) {
            clearInterval(sub.timer);
            ws.data.lineageSubs.delete(blockId);
          }

          return;
        }

        case 'subscribe_voice': {
          ws.data.voiceSubscribed = true;
          const place = await engine.getVoicePlace();

          sendWsJson(ws, { t: 'voice_place', voice: place });

          return;
        }

        case 'unsubscribe_voice': {
          ws.data.voiceSubscribed = false;

          return;
        }

        case 'search_start': {
          const searchId = requireString(msg, 'searchId');
          const query = typeof msg.query === 'string' ? msg.query : '';
          const scopeRaw = msg.scope ?? 'all';

          if (scopeRaw !== 'all' && scopeRaw !== 'roster' && scopeRaw !== 'transcripts') {
            throw new BridgeError('invalid_request', 'scope must be all|roster|transcripts.');
          }

          const limit = optionalInt(msg, 'limit') ?? 50;

          ws.data.searches.get(searchId)?.abort();
          const controller = new AbortController();

          ws.data.searches.set(searchId, controller);

          let totalHits = 0;

          void engine
            .search(
              { query, scope: scopeRaw, limit, signal: controller.signal },
              {
                onRosterHit: (hit) => {
                  if (!controller.signal.aborted && wsClients.has(ws)) {
                    totalHits += 1;
                    sendWsJson(ws, { t: 'search_hit', searchId, kind: 'roster', hit });
                  }
                },
                onTranscriptHit: (hit) => {
                  if (!controller.signal.aborted && wsClients.has(ws)) {
                    totalHits += 1;
                    sendWsJson(ws, { t: 'search_hit', searchId, kind: 'transcript', hit });
                  }
                },
              }
            )
            .then((result) => {
              ws.data.searches.delete(searchId);

              if (!controller.signal.aborted && wsClients.has(ws)) {
                sendWsJson(ws, {
                  t: 'search_done',
                  searchId,
                  capped: result.capped,
                  elapsedMs: result.elapsedMs,
                  totalHits,
                });
              }
            })
            .catch((error) => {
              ws.data.searches.delete(searchId);

              if (!controller.signal.aborted && wsClients.has(ws)) {
                sendWsJson(ws, {
                  t: 'error',
                  code: error instanceof BridgeError ? error.code : 'internal_error',
                  message: error instanceof Error ? error.message : 'Search failed.',
                  refType: 'search_start',
                });
              }
            });

          return;
        }

        case 'search_cancel': {
          const searchId = requireString(msg, 'searchId');
          const controller = ws.data.searches.get(searchId);

          if (controller) {
            ws.data.searches.delete(searchId);
            controller.abort();
          }

          return;
        }

        default:
          sendWsJson(ws, {
            t: 'error',
            code: 'invalid_request',
            message: `Unknown WS message type: ${type || '(missing)'}`,
            refType: type || undefined,
          });
      }
    } catch (error) {
      if (error instanceof BridgeError) {
        sendWsJson(ws, {
          t: 'error',
          code: error.code,
          message: error.message,
          refType: type || undefined,
        });

        return;
      }

      sendWsJson(ws, {
        t: 'error',
        code: 'internal_error',
        message: 'Unexpected server error handling WS message.',
        refType: type || undefined,
      });
    }
  };

  const handleVoiceSse = async (request: Request, srv: Server<WsClientData>): Promise<Response> => {
    srv.timeout(request, 0);
    const initialPlace = await engine.getVoicePlace();
    const initialCaptions = engine.getInitialVoiceCaptions();

    let heartbeatTimer: ReturnType<typeof setInterval> | null = null;
    let clientHandle: SseClient | null = null;
    let closed = false;

    const stream = new ReadableStream<Uint8Array>({
      start(controller) {
        const safeEnqueue = (bytes: Uint8Array) => {
          if (closed) {
            return;
          }

          try {
            controller.enqueue(bytes);
          } catch {
            cleanup();
          }
        };

        const cleanup = () => {
          if (closed) {
            return;
          }

          closed = true;

          if (heartbeatTimer) {
            clearInterval(heartbeatTimer);
            heartbeatTimer = null;
          }

          if (clientHandle) {
            sseClients.delete(clientHandle);
          }

          try {
            controller.close();
          } catch {
            // Already closed.
          }
        };

        clientHandle = {
          send: (event, data) => safeEnqueue(formatSseEvent(event, data)),
          close: cleanup,
        };
        sseClients.add(clientHandle);

        safeEnqueue(formatSseEvent('voice_place', initialPlace));

        for (const seg of initialCaptions.slice(-10)) {
          safeEnqueue(formatSseEvent('voice_caption', seg));
        }

        heartbeatTimer = setInterval(() => {
          safeEnqueue(formatSseEvent('heartbeat', { ts: Date.now() }));
        }, sseHeartbeatMs);

        request.signal.addEventListener('abort', cleanup, { once: true });
      },
      cancel() {
        clientHandle?.close();
      },
    });

    return new Response(stream, {
      status: 200,
      headers: {
        'content-type': 'text/event-stream; charset=utf-8',
        'cache-control': 'no-cache, no-store',
        connection: 'keep-alive',
        'x-accel-buffering': 'no',
      },
    });
  };

  const routeHttp = async (request: Request, srv: Server<WsClientData>): Promise<Response> => {
    const peerIp = srv.requestIP(request)?.address ?? null;
    const auth = authorizeRequest(
      request,
      {
        owner: config.owner,
        allowedHosts: config.allowedHosts,
      },
      peerIp
    );

    const url = new URL(request.url);
    const pathname = url.pathname;
    const method = request.method.toUpperCase();

    if (method === 'GET' && pathname === '/ws') {
      const upgraded = srv.upgrade(request, {
        data: {
          id: nextClientId++,
          helloReceived: false,
          voiceSubscribed: false,
          transcriptSubs: new Map(),
          lineageSubs: new Map(),
          terminalStreams: new Map(),
          searches: new Map(),
          focusBackends: null,
          lastFocusSeq: -1,
          drainListeners: new Set(),
        },
      });

      if (upgraded) {
        return new Response(null, { status: 101 });
      }

      throw new BridgeError('invalid_request', 'WebSocket upgrade required on /ws.');
    }

    if (method === 'POST' || method === 'PATCH' || method === 'DELETE') {
      rateLimiter.check(auth.identity ?? peerIp ?? 'unknown');
    }

    // Health & State
    if (method === 'GET' && pathname === '/api/health') {
      const health = await engine.getHealth();
      const existingCaps = Array.isArray(health.capabilities) ? health.capabilities : [];
      const demoCaps = config.demo ? DEMO_UNIFIED_CAPABILITIES : [];
      const fileCaps = isFileUploadEngine(engine) ? [BLOCK_FILES_CAPABILITY] : [];
      const capabilities = Array.from(
        new Set([...existingCaps, ...SERVER_LENS_CAPABILITIES, ...demoCaps, ...fileCaps])
      );

      return jsonOk({ ...health, capabilities });
    }

    if (method === 'GET' && pathname === '/api/state') {
      return jsonOk({ ok: true, ...engine.getState() });
    }

    // Follow-focus: reads are open to authorized clients, writes are loopback-only.
    if (method === 'GET' && pathname === '/api/focus') {
      return jsonOk({ ok: true, activeFocus: currentFocus() });
    }

    if (method === 'POST' && pathname === '/api/focus') {
      if (auth.viaProxy) {
        throw new BridgeError('verb_not_allowed', 'POST /api/focus is loopback-only.');
      }

      const body = await readJsonBody(request);
      const backend = requireString(body, 'backend');

      if (backend !== 'rex' && backend !== 'herdr') {
        throw new BridgeError('invalid_request', 'backend must be "rex" or "herdr".');
      }

      const blockId = body.blockId === null ? null : requireString(body, 'blockId');

      if (typeof hooks.reportFocus !== 'function') {
        throw new BridgeError('verb_not_allowed', 'Focus reports need the unified engine.');
      }

      return jsonOk({ ok: true, activeFocus: hooks.reportFocus(backend, blockId) });
    }

    if (method === 'GET' && pathname === '/api/debug/herdr') {
      if (auth.viaProxy) {
        throw new BridgeError('verb_not_allowed', '/api/debug/herdr is loopback-only.');
      }

      return jsonOk({ ok: true, herdr: hooks.herdrStats?.() ?? null });
    }

    // Actions & Search
    if (method === 'GET' && pathname === '/api/actions') {
      return jsonOk(await engine.getActions(url.searchParams.get('q')));
    }

    if (method === 'POST' && pathname === '/api/actions/perform') {
      const body = await readJsonBody(request);

      return jsonOk(
        await engine.performAction({
          action: requireString(body, 'action'),
          sessionId: optionalString(body, 'sessionId'),
          windowId: optionalString(body, 'windowId'),
          blockId: optionalString(body, 'blockId'),
          confirmed: optionalBool(body, 'confirmed'),
        })
      );
    }

    if (method === 'GET' && pathname === '/api/search') {
      const query = url.searchParams.get('q') ?? '';
      const scopeParam = url.searchParams.get('scope') ?? 'all';

      if (scopeParam !== 'all' && scopeParam !== 'roster' && scopeParam !== 'transcripts') {
        throw new BridgeError('invalid_request', 'scope must be all|roster|transcripts.');
      }

      const limitRaw = url.searchParams.get('limit');
      const limit = limitRaw ? Number(limitRaw) : 50;

      if (!Number.isFinite(limit) || limit < 1 || limit > 200) {
        throw new BridgeError('invalid_request', 'limit must be between 1 and 200.');
      }

      return jsonOk(
        await engine.search({
          query,
          scope: scopeParam,
          limit,
          signal: request.signal,
        })
      );
    }

    // Voice & Dictation
    if (method === 'GET' && pathname === '/api/voice/place') {
      return jsonOk({ ok: true, ...(await engine.getVoicePlace()) });
    }

    if (method === 'GET' && pathname === '/api/voice/token') {
      return jsonOk(
        await engine.getVoiceToken(
          url.searchParams.get('device'),
          url.searchParams.get('kind'),
          request.headers.get('x-forwarded-host') ?? request.headers.get('host')
        )
      );
    }

    if (method === 'POST' && pathname === '/api/voice/claim') {
      await readJsonBody(request, { allowEmpty: true });

      return jsonOk(await engine.claimVoice());
    }

    if (method === 'POST' && pathname === '/api/voice/wake') {
      const body = await readJsonBody(request, { allowEmpty: true });
      const audio = body.audio === 'keep' ? 'keep' : undefined;

      return jsonOk(await engine.wakeVoice({ audio }));
    }

    if (method === 'POST' && pathname === '/api/voice/attach') {
      const body = await readJsonBody(request);
      const mode = requireString(body, 'mode');

      if (mode !== 'operator' && mode !== 'session') {
        throw new BridgeError('invalid_request', 'mode must be "operator" or "session".');
      }

      const req: VoiceAttachRequest = {
        mode,
        sessionId: optionalString(body, 'sessionId'),
        blockId: optionalString(body, 'blockId'),
        take: optionalBool(body, 'take'),
        expect: optionalString(body, 'expect'),
      };

      return jsonOk(await engine.attachVoice(req));
    }

    if (method === 'POST' && pathname === '/api/voice/stop-agent') {
      const body = await readJsonBody(request, { allowEmpty: true });

      return jsonOk(
        await engine.stopVoiceAgent({
          blockId: optionalString(body, 'blockId'),
          confirmed: optionalBool(body, 'confirmed'),
        })
      );
    }

    if (method === 'GET' && pathname === '/api/voice/transcript') {
      return jsonOk(await engine.getVoiceTranscript());
    }

    if (method === 'GET' && pathname === '/api/voice/events') {
      return await handleVoiceSse(request, srv);
    }

    if (
      method === 'POST' &&
      (pathname === '/api/voice/dictate' || pathname === '/api/transcribe')
    ) {
      srv.timeout(request, 0);

      return jsonOk(await engine.dictate(request));
    }

    // Lens & enhanced diff routes (§5.1–§5.5)
    const lensResponse = await lensRouter.handleRequest(request, url);

    if (lensResponse) {
      return lensResponse;
    }

    // File upload (§5.7)
    if (isFilesRoute(method, pathname) && isFileUploadEngine(engine)) {
      // A photo over a weak signal takes longer than Bun's idle timeout allows.
      srv.timeout(request, 0);

      const filesResponse = await tryHandleFilesRoute(request, url, engine, { stagingRoot });

      if (filesResponse) {
        return filesResponse;
      }
    }

    // Extended lifecycle routes (§5.6)
    if (isLifecycleEngine(engine)) {
      const lifecycleResponse = await tryHandleLifecycleRoute(request, pathname, engine);

      if (lifecycleResponse) {
        return lifecycleResponse;
      }
    }

    // Sessions lifecycle
    if (method === 'POST' && pathname === '/api/sessions') {
      const body = await readJsonBody(request, { allowEmpty: true });

      return jsonOk(
        await engine.createSession({
          label: optionalLabel(body),
          cwd: optionalString(body, 'cwd'),
          preset: optionalAgentKind(body, 'preset'),
        })
      );
    }

    const sessionWinMatch = /^\/api\/sessions\/([^/]+)\/windows$/.exec(pathname);

    if (method === 'POST' && sessionWinMatch) {
      const sessionId = decodeSegment(sessionWinMatch[1]!);
      const body = await readJsonBody(request, { allowEmpty: true });

      return jsonOk(
        await engine.createWindow(sessionId, {
          label: optionalLabel(body),
          cwd: optionalString(body, 'cwd'),
          preset: optionalAgentKind(body, 'preset'),
        })
      );
    }

    // Block routes (accept both literal `block:019a...` and percent-encoded `block%3A019a...`)
    const blockMatch = /^\/api\/blocks\/([^/]+)(?:\/(.+))?$/.exec(pathname);

    if (blockMatch) {
      const blockId = decodeSegment(blockMatch[1]!);
      const sub = blockMatch[2] ?? '';

      if (method === 'GET' && sub === '') {
        return jsonOk(await engine.getBlockDetail(blockId));
      }

      if (method === 'PATCH' && sub === 'meta') {
        const body = await readJsonBody(request);
        const result = await engine.patchBlockMeta(blockId, {
          pinned: optionalBool(body, 'pinned'),
          muted: optionalBool(body, 'muted'),
          unread: optionalBool(body, 'unread'),
        });

        return jsonOk({ ok: true, ...result });
      }

      if (method === 'GET' && sub === 'transcript') {
        const before = url.searchParams.get('before');
        const limitRaw = url.searchParams.get('limit');
        const limit = limitRaw ? Number(limitRaw) : 40;

        if (!Number.isFinite(limit) || limit < 1 || limit > 100) {
          throw new BridgeError('invalid_request', 'limit must be between 1 and 100.');
        }

        if (!config.demo) {
          return jsonOk(await lensRouter.getBlockTranscript(blockId, { before, limit }));
        }

        return jsonOk(await engine.getTranscript(blockId, { before, limit }));
      }

      if (method === 'GET' && sub === 'screen') {
        const formatRaw = url.searchParams.get('format') ?? 'vt';

        if (formatRaw !== 'vt' && formatRaw !== 'text') {
          throw new BridgeError('invalid_request', 'format must be "vt" or "text".');
        }

        const linesRaw = url.searchParams.get('lines');
        const lines = linesRaw ? Number(linesRaw) : 2000;

        if (!Number.isFinite(lines) || lines < 1 || lines > 10_000) {
          throw new BridgeError('invalid_request', 'lines must be between 1 and 10000.');
        }

        const unwrapRaw = url.searchParams.get('unwrap');
        const unwrap = unwrapRaw === null ? true : unwrapRaw !== 'false';

        return jsonOk(await engine.getScreen(blockId, { format: formatRaw, lines, unwrap }));
      }

      if (method === 'POST' && sub === 'send') {
        const body = await readJsonBody(request);

        if (typeof body.text !== 'string') {
          throw new BridgeError('invalid_request', 'Field "text" must be a string.');
        }

        const req: SendRequest = {
          text: body.text,
          submit: optionalBool(body, 'submit'),
          idempotencyKey: requireString(body, 'idempotencyKey'),
          forceWhileTyping: optionalBool(body, 'forceWhileTyping'),
          allowUnsafeNewlines: optionalBool(body, 'allowUnsafeNewlines'),
          flattenNewlines: optionalBool(body, 'flattenNewlines'),
        };

        return jsonOk(await engine.sendToBlock(blockId, req));
      }

      if (method === 'POST' && sub === 'key') {
        const body = await readJsonBody(request);

        return jsonOk(
          await engine.sendKey(
            blockId,
            requireString(body, 'key'),
            optionalString(body, 'idempotencyKey')
          )
        );
      }

      if (method === 'POST' && sub === 'prompt/answer') {
        const body = await readJsonBody(request);
        const req: PromptAnswerRequest = {
          promptId: requireString(body, 'promptId'),
          optionId: requireString(body, 'optionId'),
          fingerprint: requireString(body, 'fingerprint'),
          confirmed: optionalBool(body, 'confirmed'),
          customText: optionalString(body, 'customText'),
          idempotencyKey: requireString(body, 'idempotencyKey'),
        };

        return jsonOk(await engine.answerPrompt(blockId, req));
      }

      if (method === 'POST' && sub === 'own') {
        const body = await readJsonBody(request);
        const mode = requireString(body, 'mode');

        if (mode !== 'take' && mode !== 'release') {
          throw new BridgeError('invalid_request', 'mode must be "take" or "release".');
        }

        return jsonOk(
          await engine.ownBlock(blockId, mode, optionalInt(body, 'cols'), optionalInt(body, 'rows'))
        );
      }

      if (method === 'POST' && sub === 'resize') {
        const body = await readJsonBody(request);
        const cols = optionalInt(body, 'cols');
        const rows = optionalInt(body, 'rows');

        if (cols === undefined || rows === undefined) {
          throw new BridgeError('invalid_request', 'cols and rows must be integers.');
        }

        return jsonOk(
          await engine.resizeBlock(
            blockId,
            cols,
            rows,
            optionalInt(body, 'cellWidthPx'),
            optionalInt(body, 'cellHeightPx')
          )
        );
      }

      if (method === 'GET' && sub === 'diff') {
        return jsonOk(await engine.getDiff(blockId));
      }

      if (method === 'POST' && sub === 'focus-mac') {
        await readJsonBody(request, { allowEmpty: true });

        return jsonOk(await engine.focusMac(blockId));
      }

      if (method === 'POST' && sub === 'split') {
        const body = await readJsonBody(request);
        const direction = requireString(body, 'direction');

        if (direction !== 'right' && direction !== 'down') {
          throw new BridgeError('invalid_request', 'direction must be "right" or "down".');
        }

        return jsonOk(
          await engine.splitBlock(blockId, {
            direction,
            cwd: optionalString(body, 'cwd'),
            preset: optionalAgentKind(body, 'preset'),
          })
        );
      }

      if (method === 'POST' && sub === 'close') {
        const body = await readJsonBody(request, { allowEmpty: true });

        return jsonOk(await engine.closeBlock(blockId, optionalBool(body, 'confirmed')));
      }
    }

    throw new BridgeError('not_found', `Route not found: ${method} ${pathname}`);
  };

  const server = Bun.serve<WsClientData>({
    hostname: config.host,
    port: config.port,
    // Every route bounds its own body; this only has to clear the largest one, a file upload.
    maxRequestBodySize: MAX_UPLOAD_BYTES + 1024 * 1024,
    fetch(request, srv) {
      return routeHttp(request, srv).catch((error) => {
        if (error instanceof BridgeError || error instanceof LensError) {
          return error.toResponse();
        }

        return new BridgeError('internal_error', 'Unexpected internal error.').toResponse();
      });
    },
    websocket: {
      maxPayloadLength: 1024 * 1024,
      idleTimeout: 120,
      open(ws) {
        wsClients.add(ws);
        hooks.setClientCount?.(wsClients.size);
      },
      message(ws, message) {
        void handleWsMessage(ws, message);
      },
      drain(ws) {
        // Return withheld upstream credit once the socket has room again.
        for (const listener of Array.from(ws.data.drainListeners)) {
          try {
            listener();
          } catch {
            // Isolate listener failures.
          }
        }
      },
      close(ws) {
        cleanupWsClient(ws);
      },
    },
  });

  const boundPort = server.port ?? config.port;
  const displayHost = config.host.includes(':') ? `[${config.host}]` : config.host;
  let stopped = false;

  return {
    server,
    engine,
    port: boundPort,
    host: config.host,
    url: `http://${displayHost}:${boundPort}`,
    wsUrl: `ws://${displayHost}:${boundPort}/ws`,
    async stop() {
      if (stopped) {
        return;
      }

      stopped = true;
      unsubscribeEngine();

      for (const sse of Array.from(sseClients)) {
        sse.close();
      }

      sseClients.clear();

      for (const ws of Array.from(wsClients)) {
        cleanupWsClient(ws);

        try {
          ws.close(1001, 'server shutdown');
        } catch {
          // Ignore.
        }
      }

      server.stop(true);
      await engine.stop();
    },
  };
}
