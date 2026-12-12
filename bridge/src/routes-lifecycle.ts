// §5.6 Session / Window / Block lifecycle route handlers.
// Kept self-contained for minimal mounting inside `server.ts` during integration.

import { MAX_IDEMPOTENCY_KEY_BYTES } from './rex-client.ts';
import type { LaunchSizeInput } from './presets.ts';
import { BridgeError, type AgentKind } from './types.ts';

export const DEFAULT_UNDOABLE_FOR_SECS = 30;
export const MAX_UNDOABLE_FOR_SECS = 600;
export const MAX_LABEL_CHARS = 128;
const MAX_LIFECYCLE_BODY_BYTES = 64 * 1024;
const LABEL_CONTROL_CHAR_RE = /[\x00-\x1f\x7f]/;

export interface CreateResult {
  ok: true;
  sessionId: string;
  windowId: string;
  blockId: string;
  replayed?: boolean;
}

export interface LifecycleEngine {
  createSession(req: {
    label?: string;
    cwd?: string;
    preset?: AgentKind;
    idempotencyKey?: string;
    size?: LaunchSizeInput;
    backend?: 'rex' | 'herdr';
    machine?: string;
  }): Promise<CreateResult>;
  createWindow(
    sessionId: string,
    req: {
      label?: string;
      cwd?: string;
      preset?: AgentKind;
      idempotencyKey?: string;
      size?: LaunchSizeInput;
    }
  ): Promise<CreateResult>;
  splitBlock(
    blockId: string,
    req: {
      direction: 'right' | 'down';
      cwd?: string;
      preset?: AgentKind;
      idempotencyKey?: string;
      size?: LaunchSizeInput;
    }
  ): Promise<CreateResult>;
  renameSession(
    sessionId: string,
    label: string
  ): Promise<{ ok: true; sessionId: string; label: string }>;
  renameWindow(
    windowId: string,
    label: string,
    sessionId?: string
  ): Promise<{ ok: true; sessionId: string; windowId: string; label: string }>;
  renameBlock(
    blockId: string,
    label: string
  ): Promise<{ ok: true; blockId: string; label: string }>;
  focusSession(sessionId: string): Promise<{
    ok: true;
    sessionId: string;
    windowId: string | null;
    blockId: string | null;
  }>;
  focusWindow(
    windowId: string,
    sessionId?: string
  ): Promise<{ ok: true; sessionId: string; windowId: string }>;
  focusBlock(blockId: string): Promise<{ ok: true; sessionId: string; blockId: string }>;
  destroySession(
    sessionId: string,
    opts?: { confirmed?: boolean; undoableForSecs?: number }
  ): Promise<{ ok: true; sessionId: string; undoableForSecs: number }>;
  closeWindow(
    windowId: string,
    opts?: { sessionId?: string; confirmed?: boolean; undoableForSecs?: number }
  ): Promise<{ ok: true; sessionId: string; windowId: string; undoableForSecs: number }>;
  closeBlock(
    blockId: string,
    confirmed?: boolean,
    undoableForSecs?: number
  ): Promise<{
    ok: true;
    blockId: string;
    emptySessionRemaining: boolean;
    undoableForSecs?: number;
  }>;
  undoClose(): Promise<{ ok: true; restored: Record<string, unknown> }>;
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

async function readBoundedBodyText(request: Request, maxBytes: number): Promise<string> {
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

async function readJsonBody(
  request: Request,
  opts?: { allowEmpty?: boolean }
): Promise<Record<string, unknown>> {
  const text = await readBoundedBodyText(request, MAX_LIFECYCLE_BODY_BYTES);

  if (text.trim().length === 0) {
    if (opts?.allowEmpty) {
      return {};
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

  return parsed as Record<string, unknown>;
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

function requireLabel(obj: Record<string, unknown>): string {
  const val = obj.label;

  if (typeof val !== 'string') {
    throw new BridgeError('invalid_request', 'Field "label" must be a string.');
  }

  if (LABEL_CONTROL_CHAR_RE.test(val)) {
    throw new BridgeError('invalid_request', 'Field "label" must not contain control characters.');
  }

  const trimmed = val.trim();

  if (trimmed.length === 0) {
    throw new BridgeError('invalid_request', 'Field "label" must not be empty.');
  }

  if (trimmed.length > MAX_LABEL_CHARS) {
    throw new BridgeError(
      'invalid_request',
      `Field "label" must be at most ${MAX_LABEL_CHARS} characters.`
    );
  }

  return trimmed;
}

export function optionalLabel(obj: Record<string, unknown>): string | undefined {
  const val = optionalString(obj, 'label');

  if (val === undefined) {
    return undefined;
  }

  if (LABEL_CONTROL_CHAR_RE.test(val)) {
    throw new BridgeError('invalid_request', 'Field "label" must not contain control characters.');
  }

  const trimmed = val.trim();

  if (trimmed.length === 0) {
    return undefined;
  }

  if (trimmed.length > MAX_LABEL_CHARS) {
    throw new BridgeError(
      'invalid_request',
      `Field "label" must be at most ${MAX_LABEL_CHARS} characters.`
    );
  }

  return trimmed;
}

export function parseUndoableForSecs(obj: Record<string, unknown>): number {
  const raw = obj.undoableForSecs;

  if (raw === undefined || raw === null) {
    return DEFAULT_UNDOABLE_FOR_SECS;
  }

  if (typeof raw !== 'number' || !Number.isInteger(raw) || raw < 0 || raw > MAX_UNDOABLE_FOR_SECS) {
    throw new BridgeError(
      'invalid_request',
      `Field "undoableForSecs" must be an integer between 0 and ${MAX_UNDOABLE_FOR_SECS}.`
    );
  }

  return raw;
}

function parseOptionalIdempotencyKey(obj: Record<string, unknown>): string | undefined {
  const key = optionalString(obj, 'idempotencyKey');

  if (key === undefined) {
    return undefined;
  }

  if (key.length === 0) {
    throw new BridgeError('invalid_request', 'Field "idempotencyKey" must not be empty.');
  }

  if (Buffer.byteLength(key, 'utf8') > MAX_IDEMPOTENCY_KEY_BYTES) {
    throw new BridgeError(
      'invalid_request',
      `Field "idempotencyKey" must be <= ${MAX_IDEMPOTENCY_KEY_BYTES} bytes.`
    );
  }

  return key;
}

function parseOptionalSize(obj: Record<string, unknown>): LaunchSizeInput | undefined {
  const raw = obj.size;

  if (raw === undefined || raw === null) {
    return undefined;
  }

  if (typeof raw !== 'object' || Array.isArray(raw)) {
    throw new BridgeError('invalid_request', 'Field "size" must be an object with cols and rows.');
  }

  const rec = raw as Record<string, unknown>;

  if (typeof rec.cols !== 'number' || typeof rec.rows !== 'number') {
    throw new BridgeError('invalid_request', 'Field "size" requires integer cols and rows.');
  }

  return { cols: rec.cols, rows: rec.rows };
}

function optionalAgentKind(obj: Record<string, unknown>): AgentKind | undefined {
  const val = optionalString(obj, 'preset');

  if (val === undefined) {
    return undefined;
  }

  if (val !== 'claude' && val !== 'codex' && val !== 'agy' && val !== 'shell') {
    throw new BridgeError('invalid_request', 'Invalid preset: expected claude|codex|agy|shell.');
  }

  return val;
}

function parseOptionalBackend(obj: Record<string, unknown>): 'rex' | 'herdr' | undefined {
  const val = obj.backend;

  if (val === undefined || val === null) {
    return undefined;
  }

  if (val !== 'rex' && val !== 'herdr') {
    throw new BridgeError('invalid_request', 'Invalid backend: expected rex|herdr.');
  }

  return val;
}

function rejectRawArgv(obj: Record<string, unknown>): void {
  if ('command' in obj || 'argv' in obj || 'shell' in obj || 'initial_input' in obj) {
    throw new BridgeError(
      'invalid_request',
      'Raw command/argv/shell/initial_input fields are not accepted; use "preset".'
    );
  }
}

/**
 * Handles §5.6 lifecycle POST endpoints. Returns `null` when `pathname` does not match a lifecycle
 * route so `server.ts` can delegate in a single call before its remaining routes.
 *
 * Integration note for `server.ts`:
 * ```ts
 * const lifecycleResp = await tryHandleLifecycleRoute(request, pathname, engine);
 * if (lifecycleResp) return lifecycleResp;
 * ```
 */
export async function tryHandleLifecycleRoute(
  request: Request,
  pathname: string,
  engine: LifecycleEngine,
  opts?: { handleCreateAndClose?: boolean }
): Promise<Response | null> {
  if (request.method !== 'POST') {
    return null;
  }

  const handleCreateAndClose = opts?.handleCreateAndClose ?? true;

  if (pathname === '/api/undo-close') {
    await readJsonBody(request, { allowEmpty: true });

    return jsonOk(await engine.undoClose());
  }

  if (handleCreateAndClose && pathname === '/api/sessions') {
    const body = await readJsonBody(request, { allowEmpty: true });

    rejectRawArgv(body);

    const backend = parseOptionalBackend(body);
    const machine = optionalString(body, 'machine');

    if (machine !== undefined && backend !== 'herdr') {
      throw new BridgeError('invalid_request', 'machine is only valid with backend "herdr".');
    }

    return jsonOk(
      await engine.createSession({
        label: optionalLabel(body),
        cwd: optionalString(body, 'cwd'),
        preset: optionalAgentKind(body),
        idempotencyKey: parseOptionalIdempotencyKey(body),
        size: parseOptionalSize(body),
        ...(backend !== undefined ? { backend } : {}),
        ...(machine !== undefined ? { machine } : {}),
      })
    );
  }

  const sessionRenameMatch = /^\/api\/sessions\/([^/]+)\/rename$/.exec(pathname);

  if (sessionRenameMatch) {
    const sessionId = decodeSegment(sessionRenameMatch[1]!);
    const body = await readJsonBody(request);

    return jsonOk(await engine.renameSession(sessionId, requireLabel(body)));
  }

  const sessionFocusMatch = /^\/api\/sessions\/([^/]+)\/focus$/.exec(pathname);

  if (sessionFocusMatch) {
    const sessionId = decodeSegment(sessionFocusMatch[1]!);

    await readJsonBody(request, { allowEmpty: true });

    return jsonOk(await engine.focusSession(sessionId));
  }

  const sessionDestroyMatch = /^\/api\/sessions\/([^/]+)\/destroy$/.exec(pathname);

  if (handleCreateAndClose && sessionDestroyMatch) {
    const sessionId = decodeSegment(sessionDestroyMatch[1]!);
    const body = await readJsonBody(request, { allowEmpty: true });

    return jsonOk(
      await engine.destroySession(sessionId, {
        confirmed: optionalBool(body, 'confirmed'),
        undoableForSecs: parseUndoableForSecs(body),
      })
    );
  }

  const sessionWinCreateMatch = /^\/api\/sessions\/([^/]+)\/windows$/.exec(pathname);

  if (handleCreateAndClose && sessionWinCreateMatch) {
    const sessionId = decodeSegment(sessionWinCreateMatch[1]!);
    const body = await readJsonBody(request, { allowEmpty: true });

    rejectRawArgv(body);

    return jsonOk(
      await engine.createWindow(sessionId, {
        label: optionalLabel(body),
        cwd: optionalString(body, 'cwd'),
        preset: optionalAgentKind(body),
        idempotencyKey: parseOptionalIdempotencyKey(body),
        size: parseOptionalSize(body),
      })
    );
  }

  const scopedWinMatch = /^\/api\/sessions\/([^/]+)\/windows\/([^/]+)\/(rename|focus|close)$/.exec(
    pathname
  );

  if (scopedWinMatch) {
    const sessionId = decodeSegment(scopedWinMatch[1]!);
    const windowId = decodeSegment(scopedWinMatch[2]!);
    const verb = scopedWinMatch[3]!;

    if (verb === 'rename') {
      const body = await readJsonBody(request);

      return jsonOk(await engine.renameWindow(windowId, requireLabel(body), sessionId));
    }

    if (verb === 'focus') {
      await readJsonBody(request, { allowEmpty: true });

      return jsonOk(await engine.focusWindow(windowId, sessionId));
    }

    if (!handleCreateAndClose) {
      return null;
    }

    const body = await readJsonBody(request, { allowEmpty: true });

    return jsonOk(
      await engine.closeWindow(windowId, {
        sessionId,
        confirmed: optionalBool(body, 'confirmed'),
        undoableForSecs: parseUndoableForSecs(body),
      })
    );
  }

  const winMatch = /^\/api\/windows\/([^/]+)\/(rename|focus|close)$/.exec(pathname);

  if (winMatch) {
    const windowId = decodeSegment(winMatch[1]!);
    const verb = winMatch[2]!;

    if (verb === 'rename') {
      const body = await readJsonBody(request);

      return jsonOk(await engine.renameWindow(windowId, requireLabel(body)));
    }

    if (verb === 'focus') {
      await readJsonBody(request, { allowEmpty: true });

      return jsonOk(await engine.focusWindow(windowId));
    }

    if (!handleCreateAndClose) {
      return null;
    }

    const body = await readJsonBody(request, { allowEmpty: true });

    return jsonOk(
      await engine.closeWindow(windowId, {
        confirmed: optionalBool(body, 'confirmed'),
        undoableForSecs: parseUndoableForSecs(body),
      })
    );
  }

  const blockMatch = /^\/api\/blocks\/([^/]+)\/(rename|focus|split|close)$/.exec(pathname);

  if (blockMatch) {
    const blockId = decodeSegment(blockMatch[1]!);
    const verb = blockMatch[2]!;

    if (verb === 'rename') {
      const body = await readJsonBody(request);

      return jsonOk(await engine.renameBlock(blockId, requireLabel(body)));
    }

    if (verb === 'focus') {
      await readJsonBody(request, { allowEmpty: true });

      return jsonOk(await engine.focusBlock(blockId));
    }

    if (!handleCreateAndClose) {
      return null;
    }

    if (verb === 'split') {
      const body = await readJsonBody(request);

      rejectRawArgv(body);
      const direction = optionalString(body, 'direction');

      if (direction !== 'right' && direction !== 'down') {
        throw new BridgeError('invalid_request', 'direction must be "right" or "down".');
      }

      return jsonOk(
        await engine.splitBlock(blockId, {
          direction,
          cwd: optionalString(body, 'cwd'),
          preset: optionalAgentKind(body),
          idempotencyKey: parseOptionalIdempotencyKey(body),
          size: parseOptionalSize(body),
        })
      );
    }

    const body = await readJsonBody(request, { allowEmpty: true });

    return jsonOk(
      await engine.closeBlock(blockId, optionalBool(body, 'confirmed'), parseUndoableForSecs(body))
    );
  }

  return null;
}
