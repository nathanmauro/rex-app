// §5.7 File upload: `POST /api/blocks/{blockId}/files?name=...`, raw bytes as the body.
// The body streams into a private staging folder, the engine copies it beside the block's
// terminal, and the staged copy is always removed before the response leaves.

import {
  copyFileSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readdirSync,
  rmSync,
  statSync,
} from 'node:fs';
import { basename, extname, join } from 'node:path';
import { BridgeError } from './types.ts';

export const MAX_UPLOAD_BYTES = 64 * 1024 * 1024;
export const MAX_UPLOAD_NAME_BYTES = 200;
export const BLOCK_FILES_CAPABILITY = 'block-files';

/** Files kept for backends with no store of their own are dropped after this long. */
export const LOCAL_FILE_TTL_MS = 30 * 24 * 60 * 60 * 1000;

const FILES_ROUTE_RE = /^\/api\/blocks\/([^/]+)\/files$/;
const NAME_CONTROL_CHAR_RE = /[\x00-\x1f\x7f]/g;
const MAX_EXTENSION_BYTES = 16;

export interface StagedUpload {
  /** Absolute path of the staged copy. It is deleted when the request ends. */
  path: string;
  name: string;
  bytes: number;
}

export interface UploadedFile {
  ok: true;
  blockId: string;
  /** The name on disk, which the receiving side may have sanitized or de-duplicated. */
  name: string;
  bytes: number;
  /** Absolute path on the machine that runs the block's terminal. */
  path: string;
}

export interface FileUploadEngine {
  /** Rejects before the body is read: an unknown block, or one that cannot take a file. */
  checkFileTarget(blockId: string): Promise<void>;

  /** Copies the staged file beside the block's terminal and reports where it landed. */
  putFile(blockId: string, upload: StagedUpload): Promise<UploadedFile>;
}

export function isFileUploadEngine(engine: object): engine is FileUploadEngine {
  const candidate = engine as Partial<FileUploadEngine>;

  return typeof candidate.checkFileTarget === 'function' && typeof candidate.putFile === 'function';
}

export function isFilesRoute(method: string, pathname: string): boolean {
  return method === 'POST' && FILES_ROUTE_RE.test(pathname);
}

function jsonOk(payload: unknown): Response {
  return new Response(JSON.stringify(payload), {
    status: 200,
    headers: { 'content-type': 'application/json; charset=utf-8', 'cache-control': 'no-store' },
  });
}

function decodeSegment(raw: string): string {
  try {
    return decodeURIComponent(raw);
  } catch {
    throw new BridgeError('invalid_request', 'Malformed percent-encoding in the request path.');
  }
}

/** Shortens a name to `maxBytes` of UTF-8 without splitting a character or losing the extension. */
function clampName(name: string, maxBytes: number): string {
  if (Buffer.byteLength(name, 'utf8') <= maxBytes) {
    return name;
  }

  const rawExtension = extname(name);
  const extension =
    Buffer.byteLength(rawExtension, 'utf8') <= MAX_EXTENSION_BYTES ? rawExtension : '';
  const stem = extension ? name.slice(0, -extension.length) : name;
  const budget = maxBytes - Buffer.byteLength(extension, 'utf8');
  let kept = '';
  let used = 0;

  for (const char of stem) {
    const size = Buffer.byteLength(char, 'utf8');

    if (used + size > budget) {
      break;
    }

    kept += char;
    used += size;
  }

  return kept + extension;
}

/** The last path component with control characters removed; never a path, `.` or `..`. */
export function safeUploadName(raw: string | null): string {
  const lastComponent = (raw ?? '').split(/[/\\]/).pop() ?? '';
  const name = lastComponent.replace(NAME_CONTROL_CHAR_RE, '').trim();

  if (name === '' || name === '.' || name === '..') {
    throw new BridgeError('invalid_request', 'Query parameter "name" must be a file name.');
  }

  return clampName(name, MAX_UPLOAD_NAME_BYTES);
}

function tooLarge(): BridgeError {
  return new BridgeError('payload_too_large', `File exceeds ${MAX_UPLOAD_BYTES} bytes.`);
}

/** Streams the request body to `path`, never holding more than one chunk in memory. */
async function stageBody(request: Request, path: string): Promise<number> {
  const declared = Number(request.headers.get('content-length') ?? 0);

  if (Number.isFinite(declared) && declared > MAX_UPLOAD_BYTES) {
    throw tooLarge();
  }

  const reader = request.body?.getReader();

  if (!reader) {
    throw new BridgeError('invalid_request', 'Request body is empty.');
  }

  const writer = Bun.file(path).writer();
  let total = 0;

  try {
    for (;;) {
      const { done, value } = await reader.read();

      if (done) {
        break;
      }

      total += value.byteLength;

      if (total > MAX_UPLOAD_BYTES) {
        void reader.cancel().catch(() => {});

        throw tooLarge();
      }

      writer.write(value);
      await writer.flush();
    }
  } finally {
    await writer.end();
  }

  if (total === 0) {
    throw new BridgeError('invalid_request', 'Request body is empty.');
  }

  return total;
}

/** Removes staged uploads a crashed or killed bridge left behind. */
export function sweepStaging(stagingRoot: string): void {
  rmSync(stagingRoot, { recursive: true, force: true });
}

export async function tryHandleFilesRoute(
  request: Request,
  url: URL,
  engine: FileUploadEngine,
  opts: { stagingRoot: string }
): Promise<Response | null> {
  const match = FILES_ROUTE_RE.exec(url.pathname);

  if (!match || request.method !== 'POST') {
    return null;
  }

  const blockId = decodeSegment(match[1]!);
  const name = safeUploadName(url.searchParams.get('name'));

  // Fail before the phone spends its data on a body nobody can take.
  await engine.checkFileTarget(blockId);

  mkdirSync(opts.stagingRoot, { recursive: true, mode: 0o700 });

  const dir = mkdtempSync(join(opts.stagingRoot, 'put-'));

  try {
    const path = join(dir, name);
    const bytes = await stageBody(request, path);

    return jsonOk(await engine.putFile(blockId, { path, name, bytes }));
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}

/** `photo.png`, then `photo-2.png`, `photo-3.png`: the first name not taken in `dir`. */
function freeName(dir: string, name: string): string {
  if (!existsSync(join(dir, name))) {
    return name;
  }

  const extension = extname(name);
  const stem = extension ? name.slice(0, -extension.length) : name;

  for (let n = 2; ; n += 1) {
    const candidate = `${stem}-${n}${extension}`;

    if (!existsSync(join(dir, candidate))) {
      return candidate;
    }
  }
}

function pruneOldFiles(root: string, nowMs: number): void {
  for (const blockDir of readdirSync(root)) {
    const dir = join(root, blockDir);

    for (const entry of readdirSync(dir)) {
      const file = join(dir, entry);

      if (nowMs - statSync(file).mtimeMs > LOCAL_FILE_TTL_MS) {
        rmSync(file, { force: true });
      }
    }

    if (readdirSync(dir).length === 0) {
      rmSync(dir, { recursive: true, force: true });
    }
  }
}

/**
 * Keeps an upload in the bridge's own state folder, for a backend that has no file store.
 * Each block gets a folder; anything older than `LOCAL_FILE_TTL_MS` is dropped on the way in.
 */
export function storeUploadLocally(
  root: string,
  blockId: string,
  upload: StagedUpload,
  nowMs = Date.now()
): UploadedFile {
  const dir = join(root, blockId.replace(/[^A-Za-z0-9._-]/g, '_'));

  mkdirSync(root, { recursive: true, mode: 0o700 });
  pruneOldFiles(root, nowMs);
  mkdirSync(dir, { recursive: true, mode: 0o700 });

  const name = freeName(dir, upload.name.replace(/\s+/g, '_'));
  const path = join(dir, name);

  copyFileSync(upload.path, path);

  return { ok: true, blockId, name: basename(path), bytes: upload.bytes, path };
}
