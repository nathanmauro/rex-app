// Block-scoped HMAC-SHA256 opaque mediaId minting and lazy byte-offset serving (spec §5.3).
// Token format:
//   b64url(ver | kind | fileKey[8] | uvarint(offset) | uvarint(length) | uvarint(ordinal))
//   "." b64url(HMAC-SHA256(K, "rex-media.v1\0" | blockId | "\0" | body)[0..12])
// Kinds:
//   1 = Claude base64 image on JSONL line
//   2 = Codex data-URI image on JSONL line
//   3 = File-backed image (Antigravity / Codex local image / demo fixture)
//   4 = Text overflow (>64 KiB turn text or >16 KiB tool output / overflow .txt file)

import { createHash, createHmac, randomBytes, timingSafeEqual } from 'node:crypto';
import {
  chmodSync,
  closeSync,
  constants,
  existsSync,
  fstatSync,
  mkdirSync,
  openSync,
  readdirSync,
  readFileSync,
  readSync,
  realpathSync,
  renameSync,
  statSync,
  writeFileSync,
} from 'node:fs';
import { dirname, join } from 'node:path';
import { redactSecrets } from './types.ts';
import { LensError } from './types-lens.ts';

export const MEDIA_TOKEN_VERSION = 1;
export const MAX_MEDIA_DECODE_BYTES = 16 * 1024 * 1024; // 16 MiB
const MAX_LINE_READ_BYTES = 48 * 1024 * 1024; // Covers 16 MiB base64 + duplicate toolUseResult
const MAC_TAG_BYTES = 12;
const FILE_KEY_BYTES = 8;
const MAX_MEDIA_ID_CHARS = 256;
const MEDIA_ID_RE = /^[A-Za-z0-9_-]{16,180}\.[A-Za-z0-9_-]{16}$/;
const HMAC_DOMAIN = 'rex-media.v1\0';
const DATA_URI_RE = /^data:([^;,]+);base64,([A-Za-z0-9+/=\s]+)$/i;

export type MediaKind = 1 | 2 | 3 | 4;

export type AllowedImageMime = 'image/png' | 'image/jpeg' | 'image/webp' | 'image/gif';

export interface DecodedMediaToken {
  version: number;
  kind: MediaKind;
  fileKeyHex: string;
  offset: number;
  length: number;
  ordinal: number;
}

export interface ServedMedia {
  bytes: Uint8Array;
  contentType: string;
}

export interface MediaServiceOptions {
  homeDir: string;
  stateDir?: string;
  extraAllowedRoots?: readonly string[];
}

interface FilesRegistryDisk {
  version: 1;
  files: Record<string, string>;
}

export const MEDIA_SECURITY_HEADERS: Readonly<Record<string, string>> = {
  'X-Content-Type-Options': 'nosniff',
  'Cache-Control': 'private, max-age=31536000, immutable',
  'Content-Security-Policy': "default-src 'none'; sandbox",
};

function encodeUvarint(value: number): number[] {
  if (!Number.isSafeInteger(value) || value < 0) {
    throw new RangeError(`Invalid uvarint value: ${value}`);
  }

  let n = BigInt(value);
  const out: number[] = [];

  while (n >= 0x80n) {
    out.push(Number((n & 0x7fn) | 0x80n));
    n >>= 7n;
  }

  out.push(Number(n));

  return out;
}

function decodeUvarint(buf: Uint8Array, start: number): { value: number; next: number } | null {
  let result = 0n;
  let shift = 0n;
  let idx = start;

  while (idx < buf.length) {
    const byte = buf[idx]!;

    idx += 1;

    // Limit to 53-bit safe integers (max 8 bytes = 56 bits).
    if (shift > 56n) {
      return null;
    }

    // Reject non-canonical trailing zero byte in multi-byte varint.
    if (byte === 0 && shift > 0n) {
      return null;
    }

    result |= BigInt(byte & 0x7f) << shift;

    if ((byte & 0x80) === 0) {
      if (result > BigInt(Number.MAX_SAFE_INTEGER)) {
        return null;
      }

      return { value: Number(result), next: idx };
    }

    shift += 7n;
  }

  return null;
}

function toBase64Url(buf: Uint8Array): string {
  return Buffer.from(buf).toString('base64url');
}

function fromBase64Url(str: string): Buffer | null {
  if (!/^[A-Za-z0-9_-]+$/.test(str)) {
    return null;
  }

  try {
    const buf = Buffer.from(str, 'base64url');

    // Enforce canonical encoding with no stray non-zero pad bits.
    if (buf.toString('base64url') !== str) {
      return null;
    }

    return buf;
  } catch {
    return null;
  }
}

/**
 * Estimates decoded byte length of a base64 string without allocating the decoded buffer.
 */
export function estimateBase64DecodedBytes(b64: string): number {
  const trimmed = b64.replace(/\s+/g, '');
  const len = trimmed.length;

  if (len === 0) {
    return 0;
  }

  let pad = 0;

  if (trimmed.endsWith('==')) {
    pad = 2;
  } else if (trimmed.endsWith('=')) {
    pad = 1;
  }

  return Math.max(0, Math.floor((len * 3) / 4) - pad);
}

/**
 * Sniffs strict magic bytes for raster image types only.
 * SVG, XML, HTML, PDF, and arbitrary binaries always return null.
 */
export function sniffImageMime(bytes: Uint8Array): AllowedImageMime | null {
  if (bytes.length >= 8) {
    if (
      bytes[0] === 0x89 &&
      bytes[1] === 0x50 &&
      bytes[2] === 0x4e &&
      bytes[3] === 0x47 &&
      bytes[4] === 0x0d &&
      bytes[5] === 0x0a &&
      bytes[6] === 0x1a &&
      bytes[7] === 0x0a
    ) {
      return 'image/png';
    }
  }

  if (bytes.length >= 3) {
    if (bytes[0] === 0xff && bytes[1] === 0xd8 && bytes[2] === 0xff) {
      return 'image/jpeg';
    }
  }

  if (bytes.length >= 6) {
    const isGifHeader =
      bytes[0] === 0x47 &&
      bytes[1] === 0x49 &&
      bytes[2] === 0x46 &&
      bytes[3] === 0x38 &&
      (bytes[4] === 0x37 || bytes[4] === 0x39) &&
      bytes[5] === 0x61;

    if (isGifHeader) {
      return 'image/gif';
    }
  }

  if (bytes.length >= 12) {
    const isRiff = bytes[0] === 0x52 && bytes[1] === 0x49 && bytes[2] === 0x46 && bytes[3] === 0x46;
    const isWebp =
      bytes[8] === 0x57 && bytes[9] === 0x45 && bytes[10] === 0x42 && bytes[11] === 0x50;

    if (isRiff && isWebp) {
      return 'image/webp';
    }
  }

  return null;
}

/** Returns true if a declared MIME type is one of the 4 allowed raster image types. */
export function isAllowedDeclaredImageMime(mime: string | null | undefined): boolean {
  if (!mime) {
    return false;
  }

  const normalized = mime.trim().toLowerCase();

  if (normalized.includes('svg')) {
    return false;
  }

  return (
    normalized === 'image/png' ||
    normalized === 'image/jpeg' ||
    normalized === 'image/jpg' ||
    normalized === 'image/webp' ||
    normalized === 'image/gif'
  );
}

export function normalizeDeclaredImageMime(
  mime: string | null | undefined
): AllowedImageMime | null {
  if (!mime) {
    return null;
  }

  const normalized = mime.trim().toLowerCase();

  if (normalized === 'image/png') {
    return 'image/png';
  }

  if (normalized === 'image/jpeg' || normalized === 'image/jpg') {
    return 'image/jpeg';
  }

  if (normalized === 'image/webp') {
    return 'image/webp';
  }

  if (normalized === 'image/gif') {
    return 'image/gif';
  }

  return null;
}

export function isPathInsideRoot(candidateReal: string, rootReal: string): boolean {
  if (candidateReal === rootReal) {
    return true;
  }

  const prefix = rootReal.endsWith('/') ? rootReal : `${rootReal}/`;

  return candidateReal.startsWith(prefix);
}

function tryRealpath(p: string): string | null {
  try {
    return realpathSync(p);
  } catch {
    return null;
  }
}

function atomicWriteFile(filePath: string, data: Uint8Array | string, mode = 0o600): void {
  const dir = dirname(filePath);

  mkdirSync(dir, { recursive: true });
  const tmp = `${filePath}.tmp-${process.pid}-${randomBytes(4).toString('hex')}`;

  writeFileSync(tmp, data, { mode });
  chmodSync(tmp, mode);
  renameSync(tmp, filePath);
}

const SAFE_OPEN_FLAGS =
  constants.O_RDONLY | (constants.O_NONBLOCK ?? 0) | (constants.O_NOFOLLOW ?? 0);

function preadExact(filePath: string, offset: number, length: number): Buffer {
  if (offset < 0 || length <= 0 || length > MAX_LINE_READ_BYTES) {
    throw new LensError('media_gone', 'Media span is invalid or exceeds line read cap.');
  }

  let fd: number;

  try {
    fd = openSync(filePath, SAFE_OPEN_FLAGS);
  } catch {
    throw new LensError('media_gone', 'Backing media file is no longer accessible.');
  }

  try {
    const st = fstatSync(fd);

    if (!st.isFile() || offset > st.size || length > st.size - offset) {
      throw new LensError('media_gone', 'Backing media file was truncated or rewritten.');
    }

    const buf = Buffer.allocUnsafe(length);
    let total = 0;

    while (total < length) {
      const n = readSync(fd, buf, total, length - total, offset + total);

      if (n <= 0) {
        throw new LensError('media_gone', 'Unexpected EOF reading backing media file.');
      }

      total += n;
    }

    return buf;
  } finally {
    closeSync(fd);
  }
}

function extractTextFromClaudeContent(content: unknown): string {
  if (typeof content === 'string') {
    return content;
  }

  if (Array.isArray(content)) {
    const parts: string[] = [];

    for (const part of content) {
      if (part && typeof part === 'object') {
        const rec = part as Record<string, unknown>;

        if (rec.type === 'text' && typeof rec.text === 'string') {
          parts.push(rec.text);
        }
      }
    }

    return parts.join('\n');
  }

  return '';
}

function extractTextFromCodexOutput(output: unknown): string {
  if (typeof output === 'string') {
    return output;
  }

  if (Array.isArray(output)) {
    const parts: string[] = [];

    for (const item of output) {
      if (item && typeof item === 'object') {
        const rec = item as Record<string, unknown>;

        if (typeof rec.text === 'string') {
          parts.push(rec.text);
        }
      }
    }

    return parts.join('\n');
  }

  return '';
}

function extractClaudeBase64AtOrdinal(
  row: Record<string, unknown>,
  ordinal: number
): string | null {
  // Never serve api-request-blob or toolUseResult.file.base64 duplicates.
  if (row.type !== 'user') {
    return null;
  }

  const message =
    row.message && typeof row.message === 'object'
      ? (row.message as Record<string, unknown>)
      : null;
  const content = message?.content ?? row.content;

  if (!Array.isArray(content)) {
    return null;
  }

  let idx = 0;

  for (const item of content) {
    if (!item || typeof item !== 'object') {
      continue;
    }

    const part = item as Record<string, unknown>;

    if (part.type === 'image' && part.source && typeof part.source === 'object') {
      const src = part.source as Record<string, unknown>;

      if (src.type === 'base64' && typeof src.data === 'string') {
        if (idx === ordinal) {
          return src.data;
        }

        idx += 1;
      }
    } else if (part.type === 'tool_result' && Array.isArray(part.content)) {
      for (const subItem of part.content) {
        if (!subItem || typeof subItem !== 'object') {
          continue;
        }

        const sub = subItem as Record<string, unknown>;

        if (sub.type === 'image' && sub.source && typeof sub.source === 'object') {
          const src = sub.source as Record<string, unknown>;

          if (src.type === 'base64' && typeof src.data === 'string') {
            if (idx === ordinal) {
              return src.data;
            }

            idx += 1;
          }
        }
      }
    }
  }

  return null;
}

function readImageUrlString(raw: unknown): string | null {
  if (typeof raw === 'string') {
    return raw;
  }

  if (raw && typeof raw === 'object' && typeof (raw as { url?: unknown }).url === 'string') {
    return (raw as { url: string }).url;
  }

  return null;
}

function extractCodexDataUriAtOrdinal(
  row: Record<string, unknown>,
  ordinal: number
): string | null {
  const payload =
    row.payload && typeof row.payload === 'object'
      ? (row.payload as Record<string, unknown>)
      : null;

  if (!payload) {
    return null;
  }

  let idx = 0;

  if (row.type === 'response_item') {
    const pType = payload.type;

    if (
      (pType === 'custom_tool_call_output' || pType === 'function_call_output') &&
      Array.isArray(payload.output)
    ) {
      for (const item of payload.output) {
        if (!item || typeof item !== 'object') {
          continue;
        }

        const rec = item as Record<string, unknown>;

        if (rec.type === 'input_image') {
          const url = readImageUrlString(rec.image_url);

          if (url && url.startsWith('data:')) {
            if (idx === ordinal) {
              return url;
            }

            idx += 1;
          }
        }
      }
    } else if (pType === 'message' && Array.isArray(payload.content)) {
      for (const item of payload.content) {
        if (!item || typeof item !== 'object') {
          continue;
        }

        const rec = item as Record<string, unknown>;

        if (rec.type === 'input_image') {
          const url = readImageUrlString(rec.image_url);

          if (url && url.startsWith('data:')) {
            if (idx === ordinal) {
              return url;
            }

            idx += 1;
          }
        }
      }
    }
  } else if (row.type === 'event_msg' && payload.type === 'user_message') {
    if (Array.isArray(payload.images)) {
      for (const entry of payload.images) {
        if (typeof entry === 'string' && entry.startsWith('data:')) {
          if (idx === ordinal) {
            return entry;
          }

          idx += 1;
        }
      }
    }
  }

  return null;
}

function extractOverflowTextFromJsonRow(
  row: Record<string, unknown>,
  ordinal: number
): string | null {
  const rowType = typeof row.type === 'string' ? row.type : '';

  // Antigravity row shapes
  if (
    rowType === 'USER_INPUT' ||
    rowType === 'PLANNER_RESPONSE' ||
    rowType === 'GENERIC' ||
    rowType === 'SYSTEM_MESSAGE' ||
    rowType === 'ERROR_MESSAGE'
  ) {
    if (ordinal === 0) {
      return typeof row.content === 'string' ? row.content : String(row.error ?? '');
    }

    if (ordinal === 1 && rowType === 'GENERIC') {
      const content = typeof row.content === 'string' ? row.content : '';
      const err = typeof row.error === 'string' ? row.error : '';

      return content || err;
    }

    return null;
  }

  // Claude row shapes
  if (rowType === 'user' || rowType === 'assistant') {
    const message =
      row.message && typeof row.message === 'object'
        ? (row.message as Record<string, unknown>)
        : null;
    const content = message?.content ?? row.content;

    if (ordinal === 0) {
      if (typeof content === 'string') {
        return content;
      }

      if (Array.isArray(content)) {
        return extractTextFromClaudeContent(content);
      }

      return null;
    }

    if (Array.isArray(content)) {
      let resultIdx = 0;

      for (const item of content) {
        if (!item || typeof item !== 'object') {
          continue;
        }

        const part = item as Record<string, unknown>;

        if (part.type === 'tool_result') {
          if (resultIdx === ordinal - 1) {
            const tur =
              row.toolUseResult && typeof row.toolUseResult === 'object'
                ? (row.toolUseResult as Record<string, unknown>)
                : null;

            if (tur && (typeof tur.stdout === 'string' || typeof tur.stderr === 'string')) {
              const combined = [tur.stdout, tur.stderr]
                .filter((s): s is string => typeof s === 'string' && s.length > 0)
                .join('\n');

              if (combined.length > 0) {
                return combined;
              }
            }

            return extractTextFromClaudeContent(part.content);
          }

          resultIdx += 1;
        }
      }
    }

    return null;
  }

  // Codex row shapes
  const payload =
    row.payload && typeof row.payload === 'object'
      ? (row.payload as Record<string, unknown>)
      : null;

  if (!payload) {
    return null;
  }

  if (rowType === 'response_item') {
    const pType = payload.type;

    if (pType === 'message' && ordinal === 0 && Array.isArray(payload.content)) {
      return payload.content
        .filter((p): p is { text: string } =>
          Boolean(p && typeof p === 'object' && typeof (p as { text?: unknown }).text === 'string')
        )
        .map((p) => p.text)
        .join('\n\n');
    }

    if (
      (pType === 'function_call_output' || pType === 'custom_tool_call_output') &&
      (ordinal === 0 || ordinal === 1)
    ) {
      return extractTextFromCodexOutput(payload.output);
    }
  } else if (rowType === 'event_msg') {
    if (payload.type === 'user_message' && ordinal === 0 && typeof payload.message === 'string') {
      return payload.message;
    }

    if (payload.type === 'item_completed' && payload.item && typeof payload.item === 'object') {
      const item = payload.item as Record<string, unknown>;

      if (item.type === 'agent_message' && ordinal === 0 && typeof item.text === 'string') {
        return item.text;
      }

      if (
        item.type === 'CommandExecution' &&
        (ordinal === 0 || ordinal === 1) &&
        typeof item.aggregated_output === 'string'
      ) {
        return item.aggregated_output;
      }
    }
  }

  return null;
}

export class MediaService {
  private readonly homeDir: string;
  private readonly stateDir: string | null;
  private readonly extraAllowedRoots: string[];
  private readonly key: Buffer;
  private readonly filesByKey = new Map<string, string>();
  private readonly keyByRealpath = new Map<string, string>();

  constructor(options: MediaServiceOptions) {
    this.homeDir = options.homeDir;
    this.stateDir = options.stateDir ?? null;
    this.extraAllowedRoots = [...(options.extraAllowedRoots ?? [])];
    this.key = this.loadOrCreateKey();
    this.loadRegistry();
  }

  private loadOrCreateKey(): Buffer {
    if (!this.stateDir) {
      return randomBytes(32);
    }

    const keyPath = join(this.stateDir, 'media.key');

    if (existsSync(keyPath)) {
      try {
        const raw = readFileSync(keyPath);

        if (raw.byteLength === 32) {
          chmodSync(keyPath, 0o600);

          return raw;
        }
      } catch {
        // Regenerate if unreadable/corrupt.
      }
    }

    const fresh = randomBytes(32);

    atomicWriteFile(keyPath, fresh, 0o600);

    return fresh;
  }

  private get registryPath(): string | null {
    return this.stateDir ? join(this.stateDir, 'files.json') : null;
  }

  private loadRegistry(): void {
    const regPath = this.registryPath;

    if (!regPath || !existsSync(regPath)) {
      return;
    }

    try {
      const parsed = JSON.parse(readFileSync(regPath, 'utf8')) as Partial<FilesRegistryDisk>;

      if (parsed && parsed.files && typeof parsed.files === 'object') {
        for (const [k, v] of Object.entries(parsed.files)) {
          if (/^[0-9a-f]{16}$/.test(k) && typeof v === 'string' && v.startsWith('/')) {
            this.filesByKey.set(k, v);
            this.keyByRealpath.set(v, k);
          }
        }
      }
    } catch {
      // Ignore corrupt registry; future registrations rewrite it atomically.
    }
  }

  private saveRegistry(): void {
    const regPath = this.registryPath;

    if (!regPath) {
      return;
    }

    const files: Record<string, string> = {};

    for (const [k, v] of this.filesByKey.entries()) {
      files[k] = v;
    }

    const payload: FilesRegistryDisk = { version: 1, files };

    atomicWriteFile(regPath, JSON.stringify(payload, null, 2), 0o600);
  }

  /**
   * Computes realpath-normalized allowed directory roots:
   * - ~/.claude*\/{projects,uploads}
   * - ~/.codex*\/{sessions,archived_sessions}
   * - ~/.gemini/antigravity*\/brain
   * - plus any explicitly configured extra directories.
   * Rejects non-directories and any home-discovered root whose realpath escapes `homeDir`.
   */
  getAllowedRoots(): string[] {
    const roots = new Set<string>();

    const isDirectoryReal = (rp: string): boolean => {
      try {
        return statSync(rp).isDirectory();
      } catch {
        return false;
      }
    };

    const addDirectory = (p: string, requiredParentReal: string | null) => {
      const rp = tryRealpath(p);

      if (!rp) {
        return;
      }

      if (
        requiredParentReal !== null &&
        (rp === requiredParentReal || !isPathInsideRoot(rp, requiredParentReal))
      ) {
        return;
      }

      if (!isDirectoryReal(rp)) {
        return;
      }

      roots.add(rp);
    };

    const homeReal = this.homeDir ? tryRealpath(this.homeDir) : null;

    if (homeReal && isDirectoryReal(homeReal)) {
      try {
        for (const entry of readdirSync(homeReal, { withFileTypes: true })) {
          const isClaude = entry.name.startsWith('.claude');
          const isCodex = entry.name.startsWith('.codex');

          if (!isClaude && !isCodex) {
            continue;
          }

          const baseReal = tryRealpath(join(homeReal, entry.name));

          if (!baseReal || baseReal === homeReal || !isPathInsideRoot(baseReal, homeReal)) {
            continue;
          }

          if (!isDirectoryReal(baseReal)) {
            continue;
          }

          if (isClaude) {
            addDirectory(join(baseReal, 'projects'), homeReal);
            addDirectory(join(baseReal, 'uploads'), homeReal);
          } else {
            addDirectory(join(baseReal, 'sessions'), homeReal);
            addDirectory(join(baseReal, 'archived_sessions'), homeReal);
          }
        }
      } catch {
        // Ignore unreadable home dir.
      }

      const geminiReal = tryRealpath(join(homeReal, '.gemini'));

      if (
        geminiReal &&
        geminiReal !== homeReal &&
        isPathInsideRoot(geminiReal, homeReal) &&
        isDirectoryReal(geminiReal)
      ) {
        try {
          for (const entry of readdirSync(geminiReal, { withFileTypes: true })) {
            if (!entry.name.startsWith('antigravity')) {
              continue;
            }

            const agyBaseReal = tryRealpath(join(geminiReal, entry.name));

            if (
              !agyBaseReal ||
              agyBaseReal === homeReal ||
              !isPathInsideRoot(agyBaseReal, homeReal) ||
              !isDirectoryReal(agyBaseReal)
            ) {
              continue;
            }

            addDirectory(join(agyBaseReal, 'brain'), homeReal);
          }
        } catch {
          // Ignore unreadable .gemini dir.
        }
      }
    }

    for (const extra of this.extraAllowedRoots) {
      addDirectory(extra, null);
    }

    return [...roots];
  }

  /** Verifies that `filePath` exists and its realpath sits inside an allowed root. */
  resolveAllowedRealpath(filePath: string): string | null {
    const rp = tryRealpath(filePath);

    if (!rp) {
      return null;
    }

    const roots = this.getAllowedRoots();

    for (const root of roots) {
      if (isPathInsideRoot(rp, root)) {
        return rp;
      }
    }

    return null;
  }

  /** Registers an indexed file in `files.json` and returns its 8-byte key hex (16 chars). */
  registerFile(filePath: string): string | null {
    const rp = this.resolveAllowedRealpath(filePath);

    if (!rp) {
      return null;
    }

    const existingKey = this.keyByRealpath.get(rp);

    if (existingKey) {
      return existingKey;
    }

    const keyHex = createHash('sha256')
      .update(rp, 'utf8')
      .digest()
      .subarray(0, FILE_KEY_BYTES)
      .toString('hex');
    const prevPath = this.filesByKey.get(keyHex);

    if (prevPath && prevPath !== rp) {
      // Fail closed on hypothetical 64-bit hash collision.
      return null;
    }

    this.filesByKey.set(keyHex, rp);
    this.keyByRealpath.set(rp, keyHex);
    this.saveRegistry();

    return keyHex;
  }

  private computeMac(blockId: string, body: Uint8Array): Buffer {
    const hmac = createHmac('sha256', this.key);

    hmac.update(HMAC_DOMAIN, 'utf8');
    hmac.update(blockId, 'utf8');
    hmac.update('\0', 'utf8');
    hmac.update(body);

    return hmac.digest().subarray(0, MAC_TAG_BYTES);
  }

  /** Mints a block-scoped opaque `mediaId` for an allowed file, or returns null if outside roots. */
  mintMediaId(
    blockId: string,
    kind: MediaKind,
    filePath: string,
    offset: number,
    length: number,
    ordinal: number
  ): string | null {
    const fileKeyHex = this.registerFile(filePath);

    if (!fileKeyHex) {
      return null;
    }

    const fileKey = Buffer.from(fileKeyHex, 'hex');
    const bodyBytes = Uint8Array.from([
      MEDIA_TOKEN_VERSION,
      kind,
      ...fileKey,
      ...encodeUvarint(offset),
      ...encodeUvarint(length),
      ...encodeUvarint(ordinal),
    ]);
    const mac = this.computeMac(blockId, bodyBytes);

    return `${toBase64Url(bodyBytes)}.${toBase64Url(mac)}`;
  }

  /** Builds the canonical relative URL for a minted `mediaId`. */
  buildMediaUrl(blockId: string, mediaId: string): string {
    return `/api/blocks/${encodeURIComponent(blockId)}/media/${encodeURIComponent(mediaId)}`;
  }

  /** Constant-time HMAC verification and binary token decoding. Returns null on any failure. */
  verifyToken(blockId: string, mediaId: string): DecodedMediaToken | null {
    if (!blockId || !mediaId || mediaId.length > MAX_MEDIA_ID_CHARS || !MEDIA_ID_RE.test(mediaId)) {
      return null;
    }

    const dot = mediaId.indexOf('.');

    if (dot === -1 || mediaId.indexOf('.', dot + 1) !== -1) {
      return null;
    }

    const bodyPart = mediaId.slice(0, dot);
    const macPart = mediaId.slice(dot + 1);
    const body = fromBase64Url(bodyPart);
    const providedMac = fromBase64Url(macPart);

    if (!body || !providedMac || providedMac.byteLength !== MAC_TAG_BYTES) {
      return null;
    }

    const expectedMac = this.computeMac(blockId, body);

    if (!timingSafeEqual(expectedMac, providedMac)) {
      return null;
    }

    // Minimum length: ver(1) + kind(1) + fileKey(8) + 3 single-byte varints(3) = 13.
    if (body.byteLength < 13) {
      return null;
    }

    const version = body[0]!;
    const kind = body[1]!;

    if (version !== MEDIA_TOKEN_VERSION) {
      return null;
    }

    if (kind !== 1 && kind !== 2 && kind !== 3 && kind !== 4) {
      return null;
    }

    const fileKeyHex = body.subarray(2, 2 + FILE_KEY_BYTES).toString('hex');
    const offDec = decodeUvarint(body, 2 + FILE_KEY_BYTES);

    if (!offDec) {
      return null;
    }

    const lenDec = decodeUvarint(body, offDec.next);

    if (!lenDec) {
      return null;
    }

    const ordDec = decodeUvarint(body, lenDec.next);

    if (!ordDec || ordDec.next !== body.byteLength) {
      return null;
    }

    return {
      version,
      kind,
      fileKeyHex,
      offset: offDec.value,
      length: lenDec.value,
      ordinal: ordDec.value,
    };
  }

  /** Resolves, verifies, reads, sniffs, and returns bytes + contentType or throws 404 media_gone. */
  readMedia(blockId: string, mediaId: string): ServedMedia {
    const token = this.verifyToken(blockId, mediaId);

    if (!token) {
      throw new LensError('media_gone', 'Media token is invalid or unavailable.');
    }

    let registeredPath = this.filesByKey.get(token.fileKeyHex);

    if (!registeredPath) {
      this.loadRegistry();
      registeredPath = this.filesByKey.get(token.fileKeyHex);
    }

    if (!registeredPath) {
      throw new LensError('media_gone', 'Media file is not indexed.');
    }

    // Re-verify realpath against allowed roots on every serve.
    const allowedReal = this.resolveAllowedRealpath(registeredPath);

    if (!allowedReal || allowedReal !== registeredPath) {
      throw new LensError('media_gone', 'Media file moved outside allowed roots.');
    }

    if (token.kind === 3) {
      return this.readKind3ImageFile(allowedReal, token);
    }

    if (token.kind === 4) {
      return this.readKind4TextOverflow(allowedReal, token);
    }

    const rawLine = preadExact(allowedReal, token.offset, token.length).toString('utf8').trim();
    let row: Record<string, unknown>;

    try {
      const parsed = JSON.parse(rawLine);

      if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) {
        throw new Error('not an object');
      }

      row = parsed as Record<string, unknown>;
    } catch {
      throw new LensError('media_gone', 'Backing transcript line was rewritten.');
    }

    let b64: string | null = null;

    if (token.kind === 1) {
      b64 = extractClaudeBase64AtOrdinal(row, token.ordinal);
    } else {
      const dataUri = extractCodexDataUriAtOrdinal(row, token.ordinal);

      if (dataUri) {
        const match = DATA_URI_RE.exec(dataUri);

        if (!match) {
          throw new LensError('media_gone', 'Malformed image data URI.');
        }

        const declaredMime = match[1]!.toLowerCase();

        if (declaredMime.includes('svg')) {
          throw new LensError('media_gone', 'SVG media is not allowed.');
        }

        b64 = match[2]!;
      }
    }

    if (!b64) {
      throw new LensError('media_gone', 'Indexed image block no longer present at offset.');
    }

    return this.decodeAndSniffBase64Image(b64);
  }

  private decodeAndSniffBase64Image(b64: string): ServedMedia {
    const est = estimateBase64DecodedBytes(b64);

    if (est === 0 || est > MAX_MEDIA_DECODE_BYTES) {
      throw new LensError('media_gone', 'Image payload exceeds 16 MiB cap or is empty.');
    }

    const bytes = Buffer.from(b64, 'base64');

    if (bytes.byteLength === 0 || bytes.byteLength > MAX_MEDIA_DECODE_BYTES) {
      throw new LensError('media_gone', 'Decoded image exceeds 16 MiB cap or is empty.');
    }

    const mime = sniffImageMime(bytes);

    if (!mime) {
      throw new LensError('media_gone', 'Disallowed or unrecognized image magic bytes.');
    }

    return { bytes, contentType: mime };
  }

  private readKind3ImageFile(filePath: string, token: DecodedMediaToken): ServedMedia {
    let fd: number;

    try {
      fd = openSync(filePath, SAFE_OPEN_FLAGS);
    } catch {
      throw new LensError('media_gone', 'Image file no longer exists.');
    }

    let bytes: Buffer;

    try {
      const st = fstatSync(fd);

      if (!st.isFile() || st.size === 0 || st.size > MAX_MEDIA_DECODE_BYTES) {
        throw new LensError('media_gone', 'Image file is empty or exceeds 16 MiB cap.');
      }

      if (token.length > 0 && st.size !== token.length) {
        throw new LensError('media_gone', 'Image file was modified since indexing.');
      }

      bytes = Buffer.allocUnsafe(st.size);
      let total = 0;

      while (total < st.size) {
        const n = readSync(fd, bytes, total, st.size - total, total);

        if (n <= 0) {
          throw new LensError('media_gone', 'Unexpected EOF reading image file.');
        }

        total += n;
      }
    } finally {
      closeSync(fd);
    }

    const mime = sniffImageMime(bytes);

    if (!mime) {
      throw new LensError('media_gone', 'Disallowed or unrecognized image magic bytes.');
    }

    return { bytes, contentType: mime };
  }

  private readKind4TextOverflow(filePath: string, token: DecodedMediaToken): ServedMedia {
    const rawBuf = preadExact(filePath, token.offset, token.length);
    const rawStr = rawBuf.toString('utf8');
    let text: string;

    if (filePath.endsWith('.jsonl')) {
      let row: Record<string, unknown>;

      try {
        const parsed = JSON.parse(rawStr.trim());

        if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) {
          throw new Error('not object');
        }

        row = parsed as Record<string, unknown>;
      } catch {
        throw new LensError('media_gone', 'Backing transcript line was rewritten.');
      }

      const extracted = extractOverflowTextFromJsonRow(row, token.ordinal);

      if (extracted === null) {
        throw new LensError('media_gone', 'Indexed text block no longer present at offset.');
      }

      text = redactSecrets(extracted);
    } else {
      text = redactSecrets(rawStr);
    }

    let bytes = Buffer.from(text, 'utf8');

    if (bytes.byteLength > MAX_MEDIA_DECODE_BYTES) {
      bytes = bytes.subarray(0, MAX_MEDIA_DECODE_BYTES);
    }

    return {
      bytes,
      contentType: 'text/plain; charset=utf-8',
    };
  }

  /** Creates a complete HTTP `Response` with mandatory security headers. */
  createMediaResponse(blockId: string, mediaId: string): Response {
    const served = this.readMedia(blockId, mediaId);

    return new Response(new Uint8Array(served.bytes), {
      status: 200,
      headers: {
        'Content-Type': served.contentType,
        'Content-Length': String(served.bytes.byteLength),
        ...MEDIA_SECURITY_HEADERS,
      },
    });
  }
}
