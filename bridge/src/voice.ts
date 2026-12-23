// Bosun LiveKit v2 proxy and attach router.
// Keeps all local attach daemon bearer tokens strictly server-side on Mac.

import { existsSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import type {
  BosunAttachStatus,
  VoiceAttachRequest,
  VoiceAttachResponse,
  VoiceCaptionSegment,
  VoiceClaimResponse,
  VoiceMode,
  VoicePlace,
  VoicePlaceState,
  VoiceTokenResponse,
} from './types.ts';
import { BOSUN_ATTACH_STATUSES, BridgeError, redactSecrets } from './types.ts';

// Exact allowlist enforced by live bosun/realtime/server.mjs.
export const BOSUN_DEVICE_RE = /^(?:(?:pixel|ipad|mac)-(?:web|flick|app)|test-[a-z0-9-]{1,24})$/;
export const BOSUN_KINDS = new Set(['web', 'flick', 'ipad', 'mac', 'android']);

const VALID_PLACES = new Set<VoicePlace>(['room', 'starting', 'mac', 'phone', 'other', 'off']);
const VALID_CALLS = new Set<VoicePlaceState['call']>(['live', 'asleep', 'closing', 'closed']);
const VALID_AUDIOS = new Set<VoicePlaceState['audio']>(['mac', 'phone', 'none']);

const DEFAULT_PLACE_TIMEOUT_MS = 2_000;
const DEFAULT_CLAIM_TIMEOUT_MS = 32_000;
const DEFAULT_ATTACH_TIMEOUT_MS = 15_000;
const HEALTH_CACHE_TTL_MS = 2_000;

/** Which backend a session attach targets; Herdr carries the raw core address (`t7`, `m2/t7`). */
export interface VoiceAttachTarget {
  backend: 'rex' | 'herdr';
  address?: string;
}

/**
 * Per-spawn env for `bosun attach`, never inherited blindly from the daemon: Rex pins
 * `BOSUN_HERDR=rex`; Herdr drops it along with the daemon's own Herdr pane identity.
 */
export function buildBosunAttachEnv(
  base: Record<string, string | undefined>,
  backend: 'rex' | 'herdr'
): Record<string, string | undefined> {
  const env: Record<string, string | undefined> = { ...base };

  delete env.REX_BLOCK;
  delete env.REX_WINDOW;
  delete env.REX_SESSION;

  if (backend === 'herdr') {
    delete env.BOSUN_HERDR;
    delete env.HERDR_ENV;
    delete env.HC_TERMINAL_ID;
  } else {
    env.BOSUN_HERDR = 'rex';
  }

  return env;
}

export function validateVoiceIdentity(
  device: string | null | undefined,
  kind: string | null | undefined
): { device: string; kind: string } {
  const cleanDevice = (device ?? '').trim();
  const cleanKind = (kind ?? 'web').trim();

  if (!BOSUN_DEVICE_RE.test(cleanDevice)) {
    throw new BridgeError(
      'invalid_request',
      'Invalid device identity; expected (pixel|ipad|mac)-(web|flick|app) or test-<slug>.'
    );
  }

  if (!BOSUN_KINDS.has(cleanKind)) {
    throw new BridgeError(
      'invalid_request',
      'Invalid device kind; expected one of web, flick, ipad, mac, android.'
    );
  }

  return { device: cleanDevice, kind: cleanKind };
}

export interface BosunVoiceProxyOptions {
  bosunUrl: string;
  bosunStateDir: string;
  bosunBin: string;
  livekitUrl: string;
  fetchFn?: typeof fetch;
  room?: string;
}

interface AttachDaemonConfig {
  url: string;
  token: string;
}

export interface VoiceTranscriptResponse {
  ok: true;
  available: boolean;
  segments: VoiceCaptionSegment[];
}

export class BosunVoiceProxy {
  private readonly bosunUrl: string;
  private readonly bosunStateDir: string;
  private readonly bosunBin: string;
  private readonly livekitUrl: string;
  private readonly fetchFn: typeof fetch;
  private readonly room: string;

  private mode: VoiceMode = 'operator';
  private attachedBlockId: string | null = null;
  private attachedSessionId: string | null = null;
  private availabilityCache: { at: number; available: boolean } = { at: 0, available: false };

  constructor(options: BosunVoiceProxyOptions) {
    this.bosunUrl = options.bosunUrl.replace(/\/+$/, '');
    this.bosunStateDir = options.bosunStateDir;
    this.bosunBin = options.bosunBin;
    this.livekitUrl = options.livekitUrl;
    this.fetchFn = options.fetchFn ?? fetch;
    this.room = options.room ?? 'bosun';
  }

  get currentAttachment(): {
    mode: VoiceMode;
    attachedBlockId: string | null;
    attachedSessionId: string | null;
  } {
    return {
      mode: this.mode,
      attachedBlockId: this.attachedBlockId,
      attachedSessionId: this.attachedSessionId,
    };
  }

  offlinePlaceState(error: string | null = 'bosun_unavailable'): VoicePlaceState {
    return {
      place: 'off',
      app: false,
      appBusy: false,
      daemon: false,
      call: 'closed',
      audio: 'none',
      other: null,
      transition: null,
      helper: false,
      active: '',
      error,
      mode: this.mode,
      attachedBlockId: this.attachedBlockId,
      attachedSessionId: this.attachedSessionId,
      room: this.room,
      livekitUrl: this.livekitUrl || null,
    };
  }

  private normalizePlacePayload(raw: Record<string, unknown>): VoicePlaceState {
    const place = VALID_PLACES.has(raw.place as VoicePlace) ? (raw.place as VoicePlace) : 'off';
    const call = VALID_CALLS.has(raw.call as VoicePlaceState['call'])
      ? (raw.call as VoicePlaceState['call'])
      : 'closed';
    const audio = VALID_AUDIOS.has(raw.audio as VoicePlaceState['audio'])
      ? (raw.audio as VoicePlaceState['audio'])
      : 'none';

    return {
      place,
      app: Boolean(raw.app),
      appBusy: Boolean(raw.appBusy),
      daemon: Boolean(raw.daemon),
      call,
      audio,
      other: typeof raw.other === 'string' && raw.other.length > 0 ? raw.other : null,
      transition:
        typeof raw.transition === 'string' && raw.transition.length > 0 ? raw.transition : null,
      helper: Boolean(raw.helper),
      active: typeof raw.active === 'string' ? raw.active : '',
      error:
        typeof raw.error === 'string' && raw.error.length > 0 ? redactSecrets(raw.error) : null,
      mode: this.mode,
      attachedBlockId: this.attachedBlockId,
      attachedSessionId: this.attachedSessionId,
      room: this.room,
      livekitUrl: this.livekitUrl || null,
    };
  }

  async isAvailable(): Promise<boolean> {
    const now = Date.now();

    if (now - this.availabilityCache.at < HEALTH_CACHE_TTL_MS) {
      return this.availabilityCache.available;
    }

    try {
      const resp = await this.fetchFn(`${this.bosunUrl}/voice/place`, {
        signal: AbortSignal.timeout(1_200),
      });
      const available = resp.ok;

      this.availabilityCache = { at: now, available };

      return available;
    } catch {
      this.availabilityCache = { at: now, available: false };

      return false;
    }
  }

  async getPlace(): Promise<VoicePlaceState> {
    try {
      const resp = await this.fetchFn(`${this.bosunUrl}/voice/place`, {
        signal: AbortSignal.timeout(DEFAULT_PLACE_TIMEOUT_MS),
      });

      if (!resp.ok) {
        this.availabilityCache = { at: Date.now(), available: false };

        return this.offlinePlaceState(`bosun_http_${resp.status}`);
      }

      const data = (await resp.json()) as Record<string, unknown>;

      this.availabilityCache = { at: Date.now(), available: true };

      return this.normalizePlacePayload(data);
    } catch {
      this.availabilityCache = { at: Date.now(), available: false };

      return this.offlinePlaceState('bosun_unavailable');
    }
  }

  async getToken(
    deviceRaw: string | null,
    kindRaw: string | null,
    requestHost?: string | null
  ): Promise<VoiceTokenResponse> {
    const { device, kind } = validateVoiceIdentity(deviceRaw, kindRaw);
    const params = new URLSearchParams({ device, kind });
    const headers: Record<string, string> = {};

    if (requestHost && requestHost.includes('.ts.net')) {
      headers['x-forwarded-host'] = requestHost;
    }

    let resp: Response;

    try {
      resp = await this.fetchFn(`${this.bosunUrl}/lk-token?${params.toString()}`, {
        headers,
        signal: AbortSignal.timeout(5_000),
      });
    } catch {
      throw new BridgeError('bosun_unavailable', 'Local bosun-realtime service is not reachable.');
    }

    if (resp.status === 400) {
      throw new BridgeError('invalid_request', 'Bosun rejected voice device or kind parameter.');
    }

    if (!resp.ok) {
      throw new BridgeError(
        'bosun_unavailable',
        `Bosun token endpoint returned HTTP ${resp.status}.`
      );
    }

    const body = (await resp.json()) as {
      url?: string;
      token?: string;
      room?: string;
      identity?: string;
    };

    if (!body.token || typeof body.token !== 'string') {
      throw new BridgeError('bosun_unavailable', 'Bosun returned an empty LiveKit token.');
    }

    const useTailnetUrl = Boolean(requestHost && requestHost.includes('.ts.net'));
    const url = body.url || (useTailnetUrl ? this.livekitUrl : 'ws://127.0.0.1:7880');

    return {
      ok: true,
      url,
      token: body.token,
      room: body.room || this.room,
      identity: body.identity || device,
      expiresInSec: 86_400,
      demo: false,
    };
  }

  /**
   * Proxies POST /voice/claim to bosun-realtime; if 404 (older server), falls back to POST /wake {}.
   * Never call automatically on connect/foreground — explicit user tap only (Invariant #10).
   */
  async claim(): Promise<VoiceClaimResponse> {
    try {
      const resp = await this.fetchFn(`${this.bosunUrl}/voice/claim`, {
        method: 'POST',
        headers: { 'content-type': 'application/json' },
        body: '{}',
        signal: AbortSignal.timeout(DEFAULT_CLAIM_TIMEOUT_MS),
      });

      if (resp.status === 404) {
        return await this.wake({});
      }

      if (!resp.ok) {
        return {
          ok: false,
          via: 'none',
          place: 'off',
          reason: `bosun_http_${resp.status}`,
        };
      }

      const data = (await resp.json()) as Record<string, unknown>;
      const viaRaw = data.via;
      const via: VoiceClaimResponse['via'] =
        viaRaw === 'app' || viaRaw === 'daemon' || viaRaw === 'demo' || viaRaw === 'none'
          ? viaRaw
          : 'none';
      const place = VALID_PLACES.has(data.place as VoicePlace) ? (data.place as VoicePlace) : 'off';

      return {
        ok: Boolean(data.ok),
        via,
        place,
        transition: typeof data.transition === 'string' ? data.transition : null,
        reason: typeof data.reason === 'string' ? redactSecrets(data.reason) : null,
      };
    } catch {
      return {
        ok: false,
        via: 'none',
        place: 'off',
        reason: 'bosun_unavailable',
      };
    }
  }

  async wake(body: { audio?: 'keep' } = {}): Promise<VoiceClaimResponse> {
    const payload = body.audio === 'keep' ? { audio: 'keep' } : {};

    try {
      const resp = await this.fetchFn(`${this.bosunUrl}/wake`, {
        method: 'POST',
        headers: { 'content-type': 'application/json' },
        body: JSON.stringify(payload),
        signal: AbortSignal.timeout(DEFAULT_CLAIM_TIMEOUT_MS),
      });

      if (!resp.ok) {
        return {
          ok: false,
          via: 'none',
          place: 'off',
          reason: `bosun_http_${resp.status}`,
        };
      }

      const data = (await resp.json()) as Record<string, unknown>;
      const ok = Boolean(data.ok);

      return {
        ok,
        via: ok ? 'daemon' : 'none',
        place: ok ? 'starting' : 'off',
        reason: typeof data.reason === 'string' ? redactSecrets(data.reason) : null,
      };
    } catch {
      return {
        ok: false,
        via: 'none',
        place: 'off',
        reason: 'bosun_unavailable',
      };
    }
  }

  /**
   * Reads local attach daemon URL and bearer token strictly server-side.
   * Token MUST never leave this Mac or appear in any log/response.
   */
  private readAttachDaemonConfig(): AttachDaemonConfig | null {
    const serverJson = join(this.bosunStateDir, 'server.json');

    if (!existsSync(serverJson)) {
      return null;
    }

    try {
      const parsed = JSON.parse(readFileSync(serverJson, 'utf8')) as {
        url?: string;
        token?: string;
      };

      if (
        typeof parsed.url === 'string' &&
        typeof parsed.token === 'string' &&
        parsed.url &&
        parsed.token
      ) {
        return { url: parsed.url.replace(/\/+$/, ''), token: parsed.token };
      }

      return null;
    } catch {
      return null;
    }
  }

  async getTranscript(): Promise<VoiceTranscriptResponse> {
    const daemon = this.readAttachDaemonConfig();

    if (daemon) {
      try {
        const resp = await this.fetchFn(`${daemon.url}/voice/transcript`, {
          headers: { authorization: `Bearer ${daemon.token}` },
          signal: AbortSignal.timeout(2_500),
        });

        if (resp.ok) {
          const raw = (await resp.json()) as unknown;

          return {
            ok: true,
            available: true,
            segments: normalizeCaptionSegments(raw, this.attachedBlockId),
          };
        }
      } catch {
        // Fall through to bosun-realtime /room/state.
      }
    }

    try {
      const resp = await this.fetchFn(`${this.bosunUrl}/room/state`, {
        signal: AbortSignal.timeout(2_000),
      });

      if (resp.ok) {
        const raw = (await resp.json()) as Record<string, unknown>;

        return {
          ok: true,
          available: true,
          segments: normalizeCaptionSegments(
            raw.transcript ?? raw.captions ?? raw.segments,
            this.attachedBlockId
          ),
        };
      }
    } catch {
      // Bosun stopped — return clean empty offline state.
    }

    return { ok: true, available: false, segments: [] };
  }

  /**
   * Wraps `BOSUN_HERDR=rex bosun attach --session <id> [--take --expect <cur>:<pid>] --json`.
   * Strips REX_BLOCK / REX_WINDOW / REX_SESSION from child env; never invokes a shell.
   */
  async attach(req: VoiceAttachRequest, target?: VoiceAttachTarget): Promise<VoiceAttachResponse> {
    if (req.mode !== 'operator' && req.mode !== 'session') {
      throw new BridgeError('invalid_request', 'mode must be "operator" or "session".');
    }

    if (req.mode === 'operator') {
      this.mode = 'operator';
      this.attachedBlockId = null;
      this.attachedSessionId = null;

      return {
        ok: true,
        status: 'started',
        mode: 'operator',
        blockId: null,
        sessionId: null,
        message: 'Switched voice target to operator mode.',
      };
    }

    const requested = (req.blockId || req.sessionId || '').trim();

    if (!requested) {
      throw new BridgeError('invalid_request', 'session mode requires blockId or sessionId.');
    }

    const backend = target?.backend ?? 'rex';

    // Herdr handles are never parsed back into addresses: the caller passes the raw address.
    if (backend === 'herdr' && !target?.address) {
      return {
        ok: false,
        status: 'failed',
        mode: this.mode,
        blockId: this.attachedBlockId,
        sessionId: this.attachedSessionId,
        message: 'Herdr voice attach needs a resolved terminal address.',
      };
    }

    const sessionTarget = backend === 'herdr' ? target!.address! : requested;
    const args = ['attach', '--session', sessionTarget];

    if (req.take) {
      args.push('--take');
    }

    if (req.expect && req.expect.trim().length > 0) {
      args.push('--expect', req.expect.trim());
    }

    args.push('--json');

    const childEnv = buildBosunAttachEnv(process.env, backend);

    let child: ReturnType<typeof Bun.spawn>;

    try {
      child = Bun.spawn([this.bosunBin, ...args], {
        env: childEnv,
        stdin: 'ignore',
        stdout: 'pipe',
        stderr: 'pipe',
      });
    } catch {
      return {
        ok: false,
        status: 'failed',
        mode: this.mode,
        blockId: this.attachedBlockId,
        sessionId: this.attachedSessionId,
        message: 'bosun binary is not available on this Mac.',
      };
    }

    const timer = setTimeout(() => {
      try {
        child.kill('SIGKILL');
      } catch {
        // Ignore already exited child.
      }
    }, DEFAULT_ATTACH_TIMEOUT_MS);

    try {
      const stdout = await new Response(child.stdout).text();

      await child.exited;

      let parsed: Record<string, unknown> = {};

      try {
        const line = stdout.trim().split('\n').filter(Boolean).pop() ?? '{}';

        parsed = JSON.parse(line) as Record<string, unknown>;
      } catch {
        return {
          ok: false,
          status: 'failed',
          mode: this.mode,
          blockId: this.attachedBlockId,
          sessionId: this.attachedSessionId,
          message: 'bosun attach did not return valid JSON output.',
        };
      }

      const rawStatus = typeof parsed.status === 'string' ? parsed.status : 'failed';
      const status: BosunAttachStatus = BOSUN_ATTACH_STATUSES.has(rawStatus as BosunAttachStatus)
        ? (rawStatus as BosunAttachStatus)
        : 'failed';
      const ok = status === 'started' || status === 'already_running' || status === 'moved';

      if (ok) {
        this.mode = 'session';
        this.attachedBlockId = req.blockId ?? null;
        this.attachedSessionId = req.sessionId ?? null;
      }

      return {
        ok,
        status,
        mode: ok ? 'session' : this.mode,
        blockId: ok ? (req.blockId ?? null) : this.attachedBlockId,
        sessionId: ok ? (req.sessionId ?? null) : this.attachedSessionId,
        current: typeof parsed.current === 'string' ? parsed.current : null,
        message: typeof parsed.message === 'string' ? redactSecrets(parsed.message) : null,
      };
    } finally {
      clearTimeout(timer);
    }
  }
}

function normalizeCaptionSegments(
  raw: unknown,
  fallbackBlockId: string | null
): VoiceCaptionSegment[] {
  const list = Array.isArray(raw)
    ? raw
    : raw && typeof raw === 'object' && Array.isArray((raw as { segments?: unknown }).segments)
      ? (raw as { segments: unknown[] }).segments
      : raw && typeof raw === 'object' && Array.isArray((raw as { turns?: unknown }).turns)
        ? (raw as { turns: unknown[] }).turns
        : [];

  const out: VoiceCaptionSegment[] = [];

  for (let i = 0; i < list.length; i += 1) {
    const item = list[i];

    if (!item || typeof item !== 'object') {
      continue;
    }

    const obj = item as Record<string, unknown>;
    const text = typeof obj.text === 'string' ? redactSecrets(obj.text.trim()) : '';

    if (!text) {
      continue;
    }

    const role =
      obj.role === 'user' || obj.role === 'assistant' || obj.role === 'system'
        ? obj.role
        : 'assistant';
    const atRaw = obj.at ?? obj.timestamp;
    const at =
      typeof atRaw === 'string'
        ? atRaw
        : typeof atRaw === 'number'
          ? new Date(atRaw).toISOString()
          : new Date().toISOString();

    out.push({
      id: typeof obj.id === 'string' ? obj.id : `seg:${i + 1}`,
      role,
      text,
      closed: obj.closed !== false,
      at,
      blockId: typeof obj.blockId === 'string' ? obj.blockId : fallbackBlockId,
    });
  }

  return out;
}

export function formatSseEvent(event: string, data: unknown): Uint8Array {
  return new TextEncoder().encode(`event: ${event}\ndata: ${JSON.stringify(data)}\n\n`);
}
