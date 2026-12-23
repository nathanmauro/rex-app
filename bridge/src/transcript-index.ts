// Incremental byte-offset JSONL transcript indexer and page reader (spec §5.7).
// Replaces full-file reads for large transcripts (50 MB+):
// - Identity tracked by (realpath, dev, ino); shrink or inode change bumps `generation`
//   so stale cursors fail cleanly with HTTP 409 `cursor_stale`.
// - Tail reads `[indexedBytes, size)` in 1 MiB chunks (`openSync`/`readSync`), consuming
//   complete `\n`-terminated lines only and dropping raw row bodies (never retaining base64).
// - Page fetches binary-search the index, `pread` at most 8 MiB per page, enforce 64 KiB text
//   and 16 KiB tool output caps (spilling overflow to kind-4 `mediaId`), and cache built pages
//   in a byte-bounded LRU (16 MiB default).

import { createHash } from 'node:crypto';
import { closeSync, openSync, readSync, realpathSync, statSync } from 'node:fs';
import { basename } from 'node:path';
import { redactSecrets } from './types.ts';
import type {
  ExtendedTranscriptToolCall,
  ExtendedTranscriptTurn,
  ImageAttachment,
  TranscriptCursor,
} from './types-lens.ts';
import { LensError } from './types-lens.ts';
import {
  estimateBase64DecodedBytes,
  isAllowedDeclaredImageMime,
  type MediaService,
  normalizeDeclaredImageMime,
} from './media.ts';
import {
  buildAgyMediaAttachments,
  decodeAgyToolArgs,
  MAX_TOOL_OUTPUT_BYTES,
  MAX_TURN_TEXT_BYTES,
  parseAgyGenericCommand,
  parseAgySystemStep,
  parseAgyUserStep,
  summarizeAgyToolCall,
  truncateUtf8Bytes,
} from './transcripts-agy.ts';

export const INDEX_CHUNK_BYTES = 1024 * 1024; // 1 MiB
export const DEFAULT_MAX_PAGE_READ_BYTES = 8 * 1024 * 1024; // 8 MiB
export const DEFAULT_PAGE_CACHE_MAX_BYTES = 16 * 1024 * 1024; // 16 MiB
const MAX_SINGLE_LINE_BYTES = 48 * 1024 * 1024; // Hard safety cap on malformed line
const DATA_URI_HEAD_RE = /^data:([^;,]+);base64,/i;
const UUID_RE = /[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/i;

export const CLAUDE_IGNORED_TYPES = new Set<string>([
  'file-history-snapshot',
  'file-history-delta',
  'session-owner',
  'mode',
  'permission-mode',
  'bridge-session',
  'atis-latch',
  'queue-operation',
  'tools-used',
  'derived-from',
  'continued-in',
  'frame-link',
  'summary',
  'pr-link',
  'progress',
  'system',
  'api-request-blob',
  'api-request',
  'api-request-route',
  'api-request-shape',
  'data-flow-records',
  'cost-state',
  'custom-title',
  'agent-name',
  'last-prompt',
  'attachment',
]);

export const CLAUDE_INJECTED_USER_PREFIXES = [
  '<task-notification>',
  '<system-reminder>',
  '<local-command-',
  '<command-name>',
  '<command-message>',
  '<command-stdout>',
  '<command-stderr>',
  '[Request interrupted',
] as const;

export const CODEX_INJECTED_USER_PREFIXES = [
  '# AGENTS.md instructions',
  '<environment_context>',
  '<turn_aborted>',
  '<codex_internal_context',
  '<recommended_plugins>',
  '<in-app-browser-context',
  '<no retained transcript delta entries>',
  '<skill>',
  '<heartbeat>',
  '<guardian_tool_descriptions>',
  '<external_codex_',
  '<image>',
  '</image>',
] as const;

export const REFUSED_RE =
  /doesn't want to (?:proceed|take)|tool use was rejected|needs approval|requires approval|approval required|has been denied|was denied|was blocked\b|^Blocked:|^Permission to use .+ denied/i;

const CLAUDE_EXIT_CODE_RE = /^(?:Error:\s*)?Exit code (-?\d+)$/m;
const CODEX_EXIT_CODE_RE = /Process exited with code (-?\d+)/;
const CODEX_WALL_TIME_RE = /^Wall time (\d+(?:\.\d+)?) seconds$/m;
const FAST_TYPE_RE = /"type"\s*:\s*"([^"]{1,48})"/;

export type TranscriptSourceKind = 'claude' | 'codex' | 'agy';

export interface LineSpan {
  offset: number;
  length: number;
}

export interface IndexedTurn {
  id: string;
  startOffset: number;
  endOffset: number;
  role: 'user' | 'assistant' | 'system';
  timestamp: string;
  lineSpans: LineSpan[];
  resultSpans: LineSpan[];
  modelHint: string | null;
  version: number;
}

export interface IndexUpdateDelta {
  reset: boolean;
  generation: string;
  bytesRead: number;
  addedIndices: number[];
  updatedIndices: number[];
}

export interface TranscriptIndexStats {
  realpath: string;
  dev: number;
  ino: number;
  generation: string;
  fileSize: number;
  indexedBytes: number;
  turnCount: number;
  totalIndexBytesRead: number;
  totalPageBytesRead: number;
  lastIndexBytesRead: number;
  lastPageBytesRead: number;
  indexChunksRead: number;
  pageReads: number;
  cacheHits: number;
  cacheMisses: number;
  cacheBytes: number;
}

export interface ReadIndexedPageOptions {
  blockId: string;
  before?: string | null;
  limit?: number;
  mediaService?: MediaService | null;
  maxPageReadBytes?: number;
}

export interface IndexedPageResult {
  turns: ExtendedTranscriptTurn[];
  hasMore: boolean;
  nextCursor: string | null;
  totalTurns: number;
  cursor: TranscriptCursor;
  bytesRead: number;
  cacheHit: boolean;
}

export function isInjectedText(text: string, prefixes: readonly string[]): boolean {
  const trimmed = text.trimStart();

  return prefixes.some((prefix) => trimmed.startsWith(prefix));
}

export function toIsoTimestamp(value: unknown): string {
  if (typeof value === 'string') {
    const ms = Date.parse(value);

    if (!Number.isNaN(ms)) {
      return new Date(ms).toISOString();
    }
  }

  if (typeof value === 'number' && Number.isFinite(value)) {
    return new Date(value).toISOString();
  }

  return new Date(0).toISOString();
}

export function summarizeToolInput(name: string, input: unknown): string {
  if (!input || typeof input !== 'object') {
    return name;
  }

  const obj = input as Record<string, unknown>;

  if (typeof obj.command === 'string') {
    return redactSecrets(obj.command.slice(0, 120));
  }

  if (typeof obj.cmd === 'string') {
    return redactSecrets(obj.cmd.slice(0, 120));
  }

  if (typeof obj.file_path === 'string') {
    return obj.file_path;
  }

  if (typeof obj.path === 'string') {
    return obj.path;
  }

  if (typeof obj.pattern === 'string') {
    return obj.pattern.slice(0, 100);
  }

  if (typeof obj.query === 'string') {
    return redactSecrets(obj.query.slice(0, 100));
  }

  return name;
}

function extractTextFromResultContent(content: unknown): string {
  if (typeof content === 'string') {
    return content;
  }

  if (Array.isArray(content)) {
    const parts: string[] = [];

    for (const part of content) {
      if (
        part &&
        typeof part === 'object' &&
        typeof (part as { text?: unknown }).text === 'string'
      ) {
        parts.push((part as { text: string }).text);
      }
    }

    return parts.join('\n');
  }

  return '';
}

function formatDocumentMarker(part: Record<string, unknown>): string {
  const src =
    part.source && typeof part.source === 'object'
      ? (part.source as Record<string, unknown>)
      : null;
  const mediaType =
    (typeof src?.media_type === 'string' && src.media_type) || 'application/octet-stream';
  const title = typeof part.title === 'string' && part.title.trim() ? part.title.trim() : null;

  return title ? `[Document: ${title} (${mediaType})]` : `[Document: ${mediaType}]`;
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

function makeClaudeImageDescriptor(
  blockId: string,
  filePath: string | null,
  span: LineSpan | null,
  ordinal: number,
  sourceObj: Record<string, unknown>,
  origin: 'user' | 'tool',
  toolCallId: string | null,
  label: string | null,
  metaHint: { byteSize: number | null; width: number | null; height: number | null } | null,
  mediaService?: MediaService | null
): ImageAttachment | null {
  if (sourceObj.type !== 'base64' || typeof sourceObj.data !== 'string') {
    return null;
  }

  const mimeRaw = typeof sourceObj.media_type === 'string' ? sourceObj.media_type : '';

  if (!isAllowedDeclaredImageMime(mimeRaw)) {
    return null;
  }

  const mimeType = normalizeDeclaredImageMime(mimeRaw);

  if (!mimeType) {
    return null;
  }

  const byteSize = metaHint?.byteSize ?? estimateBase64DecodedBytes(sourceObj.data);
  let mediaId = '';
  let url = '';

  if (mediaService && filePath && span) {
    const minted = mediaService.mintMediaId(
      blockId,
      1,
      filePath,
      span.offset,
      span.length,
      ordinal
    );

    if (!minted) {
      return null;
    }

    mediaId = minted;
    url = mediaService.buildMediaUrl(blockId, minted);
  }

  return {
    mediaId,
    url,
    mimeType,
    byteSize,
    width: metaHint?.width ?? null,
    height: metaHint?.height ?? null,
    label,
    origin,
    toolCallId,
  };
}

function makeCodexDataUriDescriptor(
  blockId: string,
  filePath: string | null,
  span: LineSpan | null,
  ordinal: number,
  dataUri: string,
  origin: 'user' | 'tool' | 'system',
  toolCallId: string | null,
  label: string | null,
  mediaService?: MediaService | null
): ImageAttachment | null {
  const head = DATA_URI_HEAD_RE.exec(dataUri);

  if (!head) {
    return null;
  }

  const mimeRaw = head[1]!;

  if (!isAllowedDeclaredImageMime(mimeRaw)) {
    return null;
  }

  const mimeType = normalizeDeclaredImageMime(mimeRaw);

  if (!mimeType) {
    return null;
  }

  const b64Part = dataUri.slice(head[0].length);
  const byteSize = estimateBase64DecodedBytes(b64Part);
  let mediaId = '';
  let url = '';

  if (mediaService && filePath && span) {
    const minted = mediaService.mintMediaId(
      blockId,
      2,
      filePath,
      span.offset,
      span.length,
      ordinal
    );

    if (!minted) {
      return null;
    }

    mediaId = minted;
    url = mediaService.buildMediaUrl(blockId, minted);
  }

  return {
    mediaId,
    url,
    mimeType,
    byteSize,
    width: null,
    height: null,
    label,
    origin,
    toolCallId,
  };
}

function readClaudeToolUseResultImageMeta(
  row: Record<string, unknown>
): { byteSize: number | null; width: number | null; height: number | null } | null {
  const tur = row.toolUseResult;

  if (!tur || typeof tur !== 'object' || Array.isArray(tur)) {
    return null;
  }

  const rec = tur as Record<string, unknown>;
  const file =
    rec.file && typeof rec.file === 'object' ? (rec.file as Record<string, unknown>) : null;

  if (!file) {
    return null;
  }

  const byteSize = typeof file.originalSize === 'number' ? file.originalSize : null;
  const dims =
    file.dimensions && typeof file.dimensions === 'object'
      ? (file.dimensions as Record<string, unknown>)
      : null;
  const width =
    typeof dims?.displayWidth === 'number'
      ? dims.displayWidth
      : typeof dims?.originalWidth === 'number'
        ? dims.originalWidth
        : null;
  const height =
    typeof dims?.displayHeight === 'number'
      ? dims.displayHeight
      : typeof dims?.originalHeight === 'number'
        ? dims.originalHeight
        : null;

  if (byteSize === null && width === null && height === null) {
    return null;
  }

  return { byteSize, width, height };
}

function shortHash(text: string): string {
  return createHash('sha256').update(text, 'utf8').digest('hex').slice(0, 16);
}

/** Encodes a generation-bound opaque byte cursor for binary-search pagination. */
export function formatByteCursor(
  generation: string,
  startOffset: number,
  turnIndex: number
): string {
  return `c:${generation}:${startOffset}:${turnIndex}`;
}

export function parseByteCursor(
  raw: string
): { generation: string; startOffset: number; turnIndex: number } | null {
  if (!raw.startsWith('c:')) {
    return null;
  }

  const parts = raw.split(':');

  if (parts.length !== 4) {
    return null;
  }

  const generation = parts[1]!;
  const startOffset = Number(parts[2]);
  const turnIndex = Number(parts[3]);

  if (
    !generation ||
    !Number.isSafeInteger(startOffset) ||
    startOffset < 0 ||
    !Number.isSafeInteger(turnIndex) ||
    turnIndex < 0
  ) {
    return null;
  }

  return { generation, startOffset, turnIndex };
}

function fastCheckIgnoredClaudeLine(buf: Buffer): boolean {
  const head = buf.subarray(0, Math.min(buf.byteLength, 320)).toString('utf8');
  const match = FAST_TYPE_RE.exec(head);

  if (!match) {
    return false;
  }

  return CLAUDE_IGNORED_TYPES.has(match[1]!);
}

function appendUniqueSpan(target: LineSpan[], span: LineSpan): boolean {
  const last = target[target.length - 1];

  if (last && last.offset === span.offset && last.length === span.length) {
    return false;
  }

  for (let i = target.length - 1; i >= 0; i -= 1) {
    if (target[i]!.offset === span.offset) {
      return false;
    }
  }

  target.push(span);

  return true;
}

/** The thinking gathered across the rows of one Claude assistant message. */
export interface ClaudeThinking {
  texts: string[];
  ms: number | null;
}

/**
 * Reads the thinking parts of one assistant row; null when it has none. The text is often
 * empty, since Claude Code keeps a short summary at most and `redacted_thinking` has none. The
 * duration sits on the row, not the message. The signature is never read.
 */
export function readClaudeRowThinking(
  row: Record<string, unknown>,
  content: unknown
): ClaudeThinking | null {
  if (!Array.isArray(content)) {
    return null;
  }

  const texts: string[] = [];
  let found = false;

  for (const item of content) {
    if (!item || typeof item !== 'object') {
      continue;
    }

    const part = item as Record<string, unknown>;

    if (part.type === 'redacted_thinking') {
      found = true;
    } else if (part.type === 'thinking') {
      found = true;

      const text = typeof part.thinking === 'string' ? part.thinking.trim() : '';

      if (text) {
        texts.push(text);
      }
    }
  }

  if (!found) {
    return null;
  }

  const ms = row.thinkingDurationMs;
  const validMs = typeof ms === 'number' && Number.isFinite(ms) && ms >= 0 ? ms : null;

  return { texts, ms: validMs };
}

/** Several thinking parts of one message join in order, and their durations add up. */
export function mergeClaudeThinking(
  into: ClaudeThinking | null,
  next: ClaudeThinking
): ClaudeThinking {
  if (!into) {
    return { texts: [...next.texts], ms: next.ms };
  }

  const ms = into.ms === null && next.ms === null ? null : (into.ms ?? 0) + (next.ms ?? 0);

  return { texts: [...into.texts, ...next.texts], ms };
}

/** The turn's wire fields: thinking text redacted and capped the way the turn text is. */
export function claudeThinkingFields(thinking: ClaudeThinking): {
  thinking: string | null;
  thinkingMs: number | null;
} {
  if (thinking.texts.length === 0) {
    return { thinking: null, thinkingMs: thinking.ms };
  }

  const redacted = redactSecrets(thinking.texts.join('\n\n'));
  const capped = truncateUtf8Bytes(redacted, MAX_TURN_TEXT_BYTES);

  return { thinking: capped.text, thinkingMs: thinking.ms };
}

interface PageCacheEntry {
  bytes: number;
  turns: ExtendedTranscriptTurn[];
}

/** Byte-bounded LRU cache for built transcript pages. */
export class ByteBoundedPageLru {
  private readonly maxBytes: number;
  private readonly entries = new Map<string, PageCacheEntry>();
  private currentBytes = 0;

  constructor(maxBytes = DEFAULT_PAGE_CACHE_MAX_BYTES) {
    this.maxBytes = Math.max(0, maxBytes);
  }

  get bytes(): number {
    return this.currentBytes;
  }

  clear(): void {
    this.entries.clear();
    this.currentBytes = 0;
  }

  get(key: string): ExtendedTranscriptTurn[] | null {
    const hit = this.entries.get(key);

    if (!hit) {
      return null;
    }

    // Refresh recency order in Map.
    this.entries.delete(key);
    this.entries.set(key, hit);

    return hit.turns;
  }

  set(key: string, turns: ExtendedTranscriptTurn[]): void {
    if (this.maxBytes <= 0) {
      return;
    }

    const estBytes = Math.max(64, Buffer.byteLength(JSON.stringify(turns), 'utf8'));

    if (estBytes > this.maxBytes) {
      return;
    }

    const existing = this.entries.get(key);

    if (existing) {
      this.currentBytes -= existing.bytes;
      this.entries.delete(key);
    }

    while (this.currentBytes + estBytes > this.maxBytes && this.entries.size > 0) {
      const oldestKey = this.entries.keys().next().value;

      if (oldestKey === undefined) {
        break;
      }

      const oldest = this.entries.get(oldestKey)!;

      this.entries.delete(oldestKey);
      this.currentBytes -= oldest.bytes;
    }

    this.entries.set(key, { bytes: estBytes, turns });
    this.currentBytes += estBytes;
  }
}

/**
 * Shared, incremental byte-offset index for a single JSONL transcript file.
 * Keeps only compact `{ id, startOffset, endOffset, role, timestamp, lineSpans, resultSpans }`
 * records in memory — row bodies and base64 images are dropped immediately after indexing.
 */
export class TranscriptIndex {
  readonly filePath: string;
  readonly source: TranscriptSourceKind;
  private resolvedRealpath: string;
  private dev = 0;
  private ino = 0;
  private genSeq = 0;
  private generation = 'g0';
  private fileSize = 0;
  private indexedBytes = 0;

  private turns: IndexedTurn[] = [];
  private turnIdToIndex = new Map<string, number>();
  private seq = 0;

  // Lightweight streaming reducer state (zero row/base64 payloads retained).
  private claudeAssistantByMsgId = new Map<string, number>();
  private toolIdToTurnIndex = new Map<string, number>();
  private codexSeenItemIds = new Set<string>();
  private codexModel: string | null = null;
  private codexLastUserTextHash: string | null = null;
  private agyPendingBatch: number[] = [];

  private readonly cache: ByteBoundedPageLru;

  // Read-budget instrumentation counters.
  private totalIndexBytesRead = 0;
  private totalPageBytesRead = 0;
  private lastIndexBytesRead = 0;
  private lastPageBytesRead = 0;
  private indexChunksRead = 0;
  private pageReads = 0;
  private cacheHits = 0;
  private cacheMisses = 0;

  constructor(
    filePath: string,
    source: TranscriptSourceKind,
    opts?: { maxCacheBytes?: number; sharedCache?: ByteBoundedPageLru }
  ) {
    this.filePath = filePath;
    this.source = source;
    this.resolvedRealpath = this.safeRealpath(filePath);
    this.cache = opts?.sharedCache ?? new ByteBoundedPageLru(opts?.maxCacheBytes);
  }

  private safeRealpath(p: string): string {
    try {
      return realpathSync(p);
    } catch {
      return p;
    }
  }

  get currentGeneration(): string {
    return this.generation;
  }

  get turnCount(): number {
    return this.turns.length;
  }

  getStats(): TranscriptIndexStats {
    return {
      realpath: this.resolvedRealpath,
      dev: this.dev,
      ino: this.ino,
      generation: this.generation,
      fileSize: this.fileSize,
      indexedBytes: this.indexedBytes,
      turnCount: this.turns.length,
      totalIndexBytesRead: this.totalIndexBytesRead,
      totalPageBytesRead: this.totalPageBytesRead,
      lastIndexBytesRead: this.lastIndexBytesRead,
      lastPageBytesRead: this.lastPageBytesRead,
      indexChunksRead: this.indexChunksRead,
      pageReads: this.pageReads,
      cacheHits: this.cacheHits,
      cacheMisses: this.cacheMisses,
      cacheBytes: this.cache.bytes,
    };
  }

  private resetState(realpath: string, dev: number, ino: number): void {
    this.genSeq += 1;
    this.resolvedRealpath = realpath;
    this.dev = dev;
    this.ino = ino;
    this.generation = `g${this.genSeq}-${ino}`;
    this.indexedBytes = 0;
    this.turns = [];
    this.turnIdToIndex.clear();
    this.seq = 0;
    this.claudeAssistantByMsgId.clear();
    this.toolIdToTurnIndex.clear();
    this.codexSeenItemIds.clear();
    this.codexModel = null;
    this.codexLastUserTextHash = null;
    this.agyPendingBatch = [];
    this.cache.clear();
  }

  private checkIdentity(): { reset: boolean; size: number; realpath: string } {
    const rp = this.safeRealpath(this.filePath);
    const st = statSync(rp);
    const identityChanged =
      this.genSeq === 0 ||
      rp !== this.resolvedRealpath ||
      st.dev !== this.dev ||
      st.ino !== this.ino ||
      st.size < this.indexedBytes;

    this.fileSize = st.size;

    if (identityChanged) {
      this.resetState(rp, st.dev, st.ino);

      return { reset: true, size: st.size, realpath: rp };
    }

    return { reset: false, size: st.size, realpath: rp };
  }

  /** Synchronously indexes newly appended complete `\n`-terminated lines in 1 MiB chunks. */
  update(): IndexUpdateDelta {
    const { reset, size, realpath } = this.checkIdentity();
    const addedSet: number[] = [];
    const updatedSet = new Set<number>();

    this.lastIndexBytesRead = 0;

    if (size <= this.indexedBytes) {
      return {
        reset,
        generation: this.generation,
        bytesRead: 0,
        addedIndices: addedSet,
        updatedIndices: [],
      };
    }

    const fd = openSync(realpath, 'r');

    try {
      const chunk = Buffer.allocUnsafe(Math.min(INDEX_CHUNK_BYTES, size - this.indexedBytes));
      let readPos = this.indexedBytes;
      let lineStart = this.indexedBytes;
      let carry: Buffer[] = [];
      let carryBytes = 0;
      let skippingOversized = false;

      while (readPos < size) {
        const toRead = Math.min(chunk.byteLength, size - readPos);
        const n = readSync(fd, chunk, 0, toRead, readPos);

        if (n <= 0) {
          break;
        }

        this.indexChunksRead += 1;
        this.totalIndexBytesRead += n;
        this.lastIndexBytesRead += n;

        let segStart = 0;

        for (let i = 0; i < n; i += 1) {
          if (chunk[i] !== 0x0a) {
            continue;
          }

          const lineEnd = readPos + i; // Exclusive of '\n'
          const lineLen = lineEnd - lineStart;

          if (!skippingOversized && lineLen > 0) {
            let lineBuf: Buffer;

            if (carry.length === 0) {
              lineBuf = chunk.subarray(segStart, i);
            } else {
              if (i > segStart) {
                carry.push(Buffer.from(chunk.subarray(segStart, i)));
                carryBytes += i - segStart;
              }

              lineBuf = Buffer.concat(carry, carryBytes);
            }

            this.indexLine(lineBuf, { offset: lineStart, length: lineLen }, addedSet, updatedSet);
          }

          carry = [];
          carryBytes = 0;
          skippingOversized = false;
          segStart = i + 1;
          lineStart = lineEnd + 1;
          this.indexedBytes = lineStart;
        }

        if (segStart < n && !skippingOversized) {
          const tailLen = n - segStart;

          if (carryBytes + tailLen > MAX_SINGLE_LINE_BYTES) {
            carry = [];
            carryBytes = 0;
            skippingOversized = true;
          } else {
            carry.push(Buffer.from(chunk.subarray(segStart, n)));
            carryBytes += tailLen;
          }
        }

        readPos += n;
      }
    } finally {
      closeSync(fd);
    }

    const addedLookup = new Set(addedSet);
    const updatedIndices = [...updatedSet].filter((idx) => !addedLookup.has(idx));

    return {
      reset,
      generation: this.generation,
      bytesRead: this.lastIndexBytesRead,
      addedIndices: addedSet,
      updatedIndices,
    };
  }

  /** Asynchronously indexes newly appended bytes in 1 MiB chunks, yielding between chunks. */
  async updateAsync(): Promise<IndexUpdateDelta> {
    const { reset, size, realpath } = this.checkIdentity();
    const addedSet: number[] = [];
    const updatedSet = new Set<number>();

    this.lastIndexBytesRead = 0;

    if (size <= this.indexedBytes) {
      return {
        reset,
        generation: this.generation,
        bytesRead: 0,
        addedIndices: addedSet,
        updatedIndices: [],
      };
    }

    const fd = openSync(realpath, 'r');

    try {
      const chunk = Buffer.allocUnsafe(Math.min(INDEX_CHUNK_BYTES, size - this.indexedBytes));
      let readPos = this.indexedBytes;
      let lineStart = this.indexedBytes;
      let carry: Buffer[] = [];
      let carryBytes = 0;
      let skippingOversized = false;

      while (readPos < size) {
        const toRead = Math.min(chunk.byteLength, size - readPos);
        const n = readSync(fd, chunk, 0, toRead, readPos);

        if (n <= 0) {
          break;
        }

        this.indexChunksRead += 1;
        this.totalIndexBytesRead += n;
        this.lastIndexBytesRead += n;

        let segStart = 0;

        for (let i = 0; i < n; i += 1) {
          if (chunk[i] !== 0x0a) {
            continue;
          }

          const lineEnd = readPos + i;
          const lineLen = lineEnd - lineStart;

          if (!skippingOversized && lineLen > 0) {
            let lineBuf: Buffer;

            if (carry.length === 0) {
              lineBuf = chunk.subarray(segStart, i);
            } else {
              if (i > segStart) {
                carry.push(Buffer.from(chunk.subarray(segStart, i)));
                carryBytes += i - segStart;
              }

              lineBuf = Buffer.concat(carry, carryBytes);
            }

            this.indexLine(lineBuf, { offset: lineStart, length: lineLen }, addedSet, updatedSet);
          }

          carry = [];
          carryBytes = 0;
          skippingOversized = false;
          segStart = i + 1;
          lineStart = lineEnd + 1;
          this.indexedBytes = lineStart;
        }

        if (segStart < n && !skippingOversized) {
          const tailLen = n - segStart;

          if (carryBytes + tailLen > MAX_SINGLE_LINE_BYTES) {
            carry = [];
            carryBytes = 0;
            skippingOversized = true;
          } else {
            carry.push(Buffer.from(chunk.subarray(segStart, n)));
            carryBytes += tailLen;
          }
        }

        readPos += n;

        if (readPos < size) {
          await new Promise<void>((resolve) => setImmediate(resolve));
        }
      }
    } finally {
      closeSync(fd);
    }

    const addedLookup = new Set(addedSet);
    const updatedIndices = [...updatedSet].filter((idx) => !addedLookup.has(idx));

    return {
      reset,
      generation: this.generation,
      bytesRead: this.lastIndexBytesRead,
      addedIndices: addedSet,
      updatedIndices,
    };
  }

  private pushTurn(turn: Omit<IndexedTurn, 'version'>, addedSet: number[]): number {
    const idx = this.turns.length;

    this.turns.push({ ...turn, version: 1 });
    this.turnIdToIndex.set(turn.id, idx);
    addedSet.push(idx);

    return idx;
  }

  private indexLine(
    lineBuf: Buffer,
    span: LineSpan,
    addedSet: number[],
    updatedSet: Set<number>
  ): void {
    if (this.source === 'claude' && fastCheckIgnoredClaudeLine(lineBuf)) {
      return;
    }

    const trimmed = lineBuf.toString('utf8').trim();

    if (trimmed.length === 0) {
      return;
    }

    let row: Record<string, unknown>;

    try {
      const parsed = JSON.parse(trimmed);

      if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) {
        return;
      }

      row = parsed as Record<string, unknown>;
    } catch {
      return;
    }

    if (this.source === 'claude') {
      this.reduceClaudeLine(row, span, addedSet, updatedSet);
    } else if (this.source === 'codex') {
      this.reduceCodexLine(row, span, addedSet, updatedSet);
    } else {
      this.reduceAgyLine(row, span, addedSet, updatedSet);
    }
  }

  private reduceClaudeLine(
    row: Record<string, unknown>,
    span: LineSpan,
    addedSet: number[],
    updatedSet: Set<number>
  ): void {
    const rowType = typeof row.type === 'string' ? row.type : '';

    if (!rowType || CLAUDE_IGNORED_TYPES.has(rowType) || row.isMeta === true) {
      return;
    }

    const timestamp = toIsoTimestamp(row.timestamp);
    const uuid = typeof row.uuid === 'string' ? row.uuid : null;
    const message =
      row.message && typeof row.message === 'object'
        ? (row.message as Record<string, unknown>)
        : null;

    if (rowType === 'user') {
      const msgContent = message?.content ?? row.content;

      if (typeof msgContent === 'string') {
        if (isInjectedText(msgContent, CLAUDE_INJECTED_USER_PREFIXES) || !msgContent.trim()) {
          return;
        }

        this.seq += 1;
        this.pushTurn(
          {
            id: uuid ? `turn:${uuid}` : `turn:claude-${this.seq}`,
            startOffset: span.offset,
            endOffset: span.offset + span.length,
            role: 'user',
            timestamp,
            lineSpans: [span],
            resultSpans: [],
            modelHint: null,
          },
          addedSet
        );

        return;
      }

      if (Array.isArray(msgContent)) {
        let hasUserContent = false;

        for (const item of msgContent) {
          if (!item || typeof item !== 'object') {
            continue;
          }

          const part = item as Record<string, unknown>;

          if (part.type === 'tool_result' && typeof part.tool_use_id === 'string') {
            const ownerIdx = this.toolIdToTurnIndex.get(part.tool_use_id);

            if (ownerIdx !== undefined) {
              const owner = this.turns[ownerIdx]!;

              if (appendUniqueSpan(owner.resultSpans, span)) {
                owner.version += 1;
                updatedSet.add(ownerIdx);
              }
            }
          } else if (part.type === 'text' && typeof part.text === 'string') {
            if (!isInjectedText(part.text, CLAUDE_INJECTED_USER_PREFIXES) && part.text.trim()) {
              hasUserContent = true;
            }
          } else if (part.type === 'image' && part.source && typeof part.source === 'object') {
            const src = part.source as Record<string, unknown>;

            if (
              src.type === 'base64' &&
              typeof src.data === 'string' &&
              isAllowedDeclaredImageMime(typeof src.media_type === 'string' ? src.media_type : null)
            ) {
              hasUserContent = true;
            }
          } else if (part.type === 'document') {
            hasUserContent = true;
          }
        }

        if (hasUserContent) {
          this.seq += 1;
          this.pushTurn(
            {
              id: uuid ? `turn:${uuid}` : `turn:claude-${this.seq}`,
              startOffset: span.offset,
              endOffset: span.offset + span.length,
              role: 'user',
              timestamp,
              lineSpans: [span],
              resultSpans: [],
              modelHint: null,
            },
            addedSet
          );
        }
      }

      return;
    }

    if (rowType === 'assistant' && message) {
      const msgId = typeof message.id === 'string' ? message.id : null;
      const msgContent = message.content;
      let hasText = false;
      const newToolIds: string[] = [];

      // A message that so far only thought still gets a turn, so a client can show it thinking.
      const hasThinking = readClaudeRowThinking(row, msgContent) !== null;

      if (typeof msgContent === 'string' && msgContent.trim()) {
        hasText = true;
      } else if (Array.isArray(msgContent)) {
        for (const item of msgContent) {
          if (!item || typeof item !== 'object') {
            continue;
          }

          const part = item as Record<string, unknown>;

          if (part.type === 'text' && typeof part.text === 'string' && part.text.trim()) {
            hasText = true;
          } else if (part.type === 'tool_use' && typeof part.name === 'string') {
            const toolId =
              typeof part.id === 'string' ? part.id : `tool:${this.seq}-${newToolIds.length}`;

            if (!this.toolIdToTurnIndex.has(toolId)) {
              newToolIds.push(toolId);
            }
          }
        }
      }

      if (!hasText && !hasThinking && newToolIds.length === 0) {
        return;
      }

      const existingIdx = msgId ? this.claudeAssistantByMsgId.get(msgId) : undefined;

      if (existingIdx !== undefined) {
        const existing = this.turns[existingIdx]!;

        if (appendUniqueSpan(existing.lineSpans, span)) {
          existing.endOffset = Math.max(existing.endOffset, span.offset + span.length);
          existing.timestamp = timestamp;
          existing.version += 1;
          updatedSet.add(existingIdx);
        }

        for (const tid of newToolIds) {
          this.toolIdToTurnIndex.set(tid, existingIdx);
        }
      } else {
        this.seq += 1;
        const turnId = msgId ? `turn:${msgId}` : uuid ? `turn:${uuid}` : `turn:claude-${this.seq}`;
        const idx = this.pushTurn(
          {
            id: turnId,
            startOffset: span.offset,
            endOffset: span.offset + span.length,
            role: 'assistant',
            timestamp,
            lineSpans: [span],
            resultSpans: [],
            modelHint: typeof message.model === 'string' ? message.model : null,
          },
          addedSet
        );

        if (msgId) {
          this.claudeAssistantByMsgId.set(msgId, idx);
        }

        for (const tid of newToolIds) {
          this.toolIdToTurnIndex.set(tid, idx);
        }
      }
    }
  }

  private reduceCodexLine(
    row: Record<string, unknown>,
    span: LineSpan,
    addedSet: number[],
    updatedSet: Set<number>
  ): void {
    const rowType = typeof row.type === 'string' ? row.type : '';
    const timestamp = toIsoTimestamp(row.timestamp);
    const payload =
      row.payload && typeof row.payload === 'object'
        ? (row.payload as Record<string, unknown>)
        : null;

    if (!payload) {
      return;
    }

    if (rowType === 'session_meta' || rowType === 'turn_context') {
      if (typeof payload.model === 'string' && payload.model.length > 0) {
        this.codexModel = payload.model;
      }

      return;
    }

    if (rowType === 'response_item') {
      const itemType = typeof payload.type === 'string' ? payload.type : '';
      const itemId = typeof payload.id === 'string' ? payload.id : null;

      if (itemType === 'message') {
        if (itemId && this.codexSeenItemIds.has(itemId)) {
          return;
        }

        const role =
          payload.role === 'user' ? 'user' : payload.role === 'assistant' ? 'assistant' : null;

        if (!role) {
          return;
        }

        const parts = Array.isArray(payload.content) ? payload.content : [];
        const texts: string[] = [];
        let hasImage = false;

        for (const rawPart of parts) {
          if (!rawPart || typeof rawPart !== 'object') {
            continue;
          }

          const part = rawPart as Record<string, unknown>;

          if (part.type === 'input_image') {
            const url = readImageUrlString(part.image_url);

            if (url && DATA_URI_HEAD_RE.test(url)) {
              const m = DATA_URI_HEAD_RE.exec(url);

              if (m && isAllowedDeclaredImageMime(m[1])) {
                hasImage = true;
              }
            }

            continue;
          }

          const text = typeof part.text === 'string' ? part.text : '';

          if (!text.trim()) {
            continue;
          }

          if (role === 'user' && isInjectedText(text, CODEX_INJECTED_USER_PREFIXES)) {
            continue;
          }

          texts.push(text.trim());
        }

        if (texts.length === 0 && !hasImage) {
          return;
        }

        if (itemId) {
          this.codexSeenItemIds.add(itemId);
        }

        this.seq += 1;
        this.codexLastUserTextHash =
          role === 'user' ? shortHash(redactSecrets(texts.join('\n\n'))) : null;
        this.pushTurn(
          {
            id: itemId ? `turn:${itemId}` : `turn:codex-${this.seq}`,
            startOffset: span.offset,
            endOffset: span.offset + span.length,
            role,
            timestamp,
            lineSpans: [span],
            resultSpans: [],
            modelHint: role === 'assistant' ? this.codexModel : null,
          },
          addedSet
        );
      } else if (itemType === 'function_call' || itemType === 'custom_tool_call') {
        const callId =
          typeof payload.call_id === 'string' ? payload.call_id : (itemId ?? `call-${this.seq}`);

        if (this.toolIdToTurnIndex.has(callId)) {
          return;
        }

        const lastIdx = this.turns.length - 1;
        const last = lastIdx >= 0 ? this.turns[lastIdx] : undefined;

        if (last && last.role === 'assistant') {
          if (appendUniqueSpan(last.lineSpans, span)) {
            last.endOffset = Math.max(last.endOffset, span.offset + span.length);
            last.version += 1;
            updatedSet.add(lastIdx);
          }

          this.toolIdToTurnIndex.set(callId, lastIdx);
        } else {
          this.seq += 1;
          this.codexLastUserTextHash = null;
          const idx = this.pushTurn(
            {
              id: `turn:codex-${this.seq}`,
              startOffset: span.offset,
              endOffset: span.offset + span.length,
              role: 'assistant',
              timestamp,
              lineSpans: [span],
              resultSpans: [],
              modelHint: this.codexModel,
            },
            addedSet
          );

          this.toolIdToTurnIndex.set(callId, idx);
        }
      } else if (itemType === 'function_call_output' || itemType === 'custom_tool_call_output') {
        const callId = typeof payload.call_id === 'string' ? payload.call_id : '';
        const ownerIdx = this.toolIdToTurnIndex.get(callId);

        if (ownerIdx !== undefined) {
          const owner = this.turns[ownerIdx]!;

          if (appendUniqueSpan(owner.resultSpans, span)) {
            owner.version += 1;
            updatedSet.add(ownerIdx);
          }
        }
      }

      return;
    }

    if (rowType === 'event_msg') {
      const evType = typeof payload.type === 'string' ? payload.type : '';

      if (evType === 'user_message') {
        const id = typeof payload.id === 'string' ? payload.id : null;

        if (id && this.codexSeenItemIds.has(id)) {
          return;
        }

        const msg = typeof payload.message === 'string' ? payload.message : '';
        const hasText = msg.trim().length > 0 && !isInjectedText(msg, CODEX_INJECTED_USER_PREFIXES);
        const hasImages =
          (Array.isArray(payload.images) && payload.images.length > 0) ||
          (Array.isArray(payload.local_images) && payload.local_images.length > 0);

        if (!hasText && !hasImages) {
          return;
        }

        if (id) {
          this.codexSeenItemIds.add(id);
        }

        const textHash = hasText ? shortHash(redactSecrets(msg.trim())) : null;
        const prev = this.turns[this.turns.length - 1];

        if (
          prev?.role === 'user' &&
          !hasImages &&
          textHash !== null &&
          this.codexLastUserTextHash === textHash
        ) {
          return;
        }

        this.seq += 1;
        this.codexLastUserTextHash = textHash;
        this.pushTurn(
          {
            id: id ? `turn:${id}` : `turn:codex-${this.seq}`,
            startOffset: span.offset,
            endOffset: span.offset + span.length,
            role: 'user',
            timestamp,
            lineSpans: [span],
            resultSpans: [],
            modelHint: null,
          },
          addedSet
        );
      } else if (evType === 'item_completed' && payload.item && typeof payload.item === 'object') {
        const item = payload.item as Record<string, unknown>;
        const id = typeof item.id === 'string' ? item.id : null;
        const itemType = typeof item.type === 'string' ? item.type : '';

        if (id && this.codexSeenItemIds.has(id)) {
          return;
        }

        if (itemType === 'agent_message' && typeof item.text === 'string' && item.text.trim()) {
          if (id) {
            this.codexSeenItemIds.add(id);
          }

          this.seq += 1;
          this.codexLastUserTextHash = null;
          this.pushTurn(
            {
              id: id ? `turn:${id}` : `turn:codex-${this.seq}`,
              startOffset: span.offset,
              endOffset: span.offset + span.length,
              role: 'assistant',
              timestamp,
              lineSpans: [span],
              resultSpans: [],
              modelHint: this.codexModel,
            },
            addedSet
          );
        }
      }
    }
  }

  private hasAgyImageMedia(rawMedia: unknown): boolean {
    if (!Array.isArray(rawMedia)) {
      return false;
    }

    for (const item of rawMedia) {
      if (item && typeof item === 'object') {
        const mime = (item as { mime_type?: unknown }).mime_type;

        if (typeof mime === 'string' && isAllowedDeclaredImageMime(mime)) {
          return true;
        }
      }
    }

    return false;
  }

  private reduceAgyLine(
    row: Record<string, unknown>,
    span: LineSpan,
    addedSet: number[],
    updatedSet: Set<number>
  ): void {
    const rowType = typeof row.type === 'string' ? row.type : '';
    const timestamp = toIsoTimestamp(row.created_at);
    const stepIdx = typeof row.step_index === 'number' ? row.step_index : this.seq + 1;

    if (rowType !== 'GENERIC' && this.agyPendingBatch.length > 0) {
      this.agyPendingBatch.length = 0;
    }

    if (rowType === 'USER_INPUT') {
      const parsed = parseAgyUserStep(typeof row.content === 'string' ? row.content : '');

      if (!parsed.text && !this.hasAgyImageMedia(row.media)) {
        return;
      }

      this.seq += 1;
      this.pushTurn(
        {
          id: `turn:agy-${stepIdx}`,
          startOffset: span.offset,
          endOffset: span.offset + span.length,
          role: 'user',
          timestamp,
          lineSpans: [span],
          resultSpans: [],
          modelHint: null,
        },
        addedSet
      );

      return;
    }

    if (rowType === 'PLANNER_RESPONSE') {
      const rawText = typeof row.content === 'string' ? row.content.trim() : '';
      const rawCalls = Array.isArray(row.tool_calls) ? row.tool_calls : [];

      if (!rawText && rawCalls.length === 0) {
        return;
      }

      this.seq += 1;
      const idx = this.pushTurn(
        {
          id: `turn:agy-${stepIdx}`,
          startOffset: span.offset,
          endOffset: span.offset + span.length,
          role: 'assistant',
          timestamp,
          lineSpans: [span],
          resultSpans: [],
          modelHint: typeof row.model === 'string' ? row.model : null,
        },
        addedSet
      );

      for (let i = 0; i < rawCalls.length; i += 1) {
        this.agyPendingBatch.push(idx);
      }

      return;
    }

    if (rowType === 'GENERIC') {
      const ownerIdx = this.agyPendingBatch.shift();

      if (ownerIdx !== undefined) {
        const owner = this.turns[ownerIdx]!;

        if (appendUniqueSpan(owner.resultSpans, span)) {
          owner.version += 1;
          updatedSet.add(ownerIdx);
        }
      } else if (this.hasAgyImageMedia(row.media)) {
        this.seq += 1;
        this.pushTurn(
          {
            id: `turn:agy-${stepIdx}`,
            startOffset: span.offset,
            endOffset: span.offset + span.length,
            role: 'system',
            timestamp,
            lineSpans: [span],
            resultSpans: [],
            modelHint: null,
          },
          addedSet
        );
      }

      return;
    }

    if (rowType === 'SYSTEM_MESSAGE') {
      const parsed = parseAgySystemStep(typeof row.content === 'string' ? row.content : '');

      if (!parsed && !this.hasAgyImageMedia(row.media)) {
        return;
      }

      this.seq += 1;
      this.pushTurn(
        {
          id: `turn:agy-${stepIdx}`,
          startOffset: span.offset,
          endOffset: span.offset + span.length,
          role: 'system',
          timestamp,
          lineSpans: [span],
          resultSpans: [],
          modelHint: null,
        },
        addedSet
      );

      return;
    }

    if (rowType === 'ERROR_MESSAGE') {
      const errText =
        (typeof row.error === 'string' && row.error) ||
        (typeof row.content === 'string' && row.content) ||
        '';

      if (!errText.trim()) {
        return;
      }

      this.seq += 1;
      this.pushTurn(
        {
          id: `turn:agy-${stepIdx}`,
          startOffset: span.offset,
          endOffset: span.offset + span.length,
          role: 'system',
          timestamp,
          lineSpans: [span],
          resultSpans: [],
          modelHint: null,
        },
        addedSet
      );

      return;
    }

    if (rowType === 'CHECKPOINT') {
      const text = typeof row.content === 'string' ? row.content.trim() : '';

      if (!text) {
        return;
      }

      this.seq += 1;
      this.pushTurn(
        {
          id: `turn:agy-${stepIdx}`,
          startOffset: span.offset,
          endOffset: span.offset + span.length,
          role: 'system',
          timestamp,
          lineSpans: [span],
          resultSpans: [],
          modelHint: null,
        },
        addedSet
      );
    }
  }

  /** Binary-searches `turns` by `startOffset` (monotonically non-decreasing). */
  private resolveBeforeIndex(before: string | null | undefined): number {
    if (!before) {
      return this.turns.length;
    }

    const parsed = parseByteCursor(before);

    if (parsed) {
      if (parsed.generation !== this.generation) {
        throw new LensError(
          'cursor_stale',
          'Transcript file rotated or truncated; reload from latest cursor.',
          { details: { generation: this.generation } }
        );
      }

      if (
        parsed.turnIndex < this.turns.length &&
        this.turns[parsed.turnIndex]!.startOffset === parsed.startOffset
      ) {
        return parsed.turnIndex;
      }

      // Binary search for the first turn with startOffset >= parsed.startOffset.
      let lo = 0;
      let hi = this.turns.length;

      while (lo < hi) {
        const mid = (lo + hi) >>> 1;

        if (this.turns[mid]!.startOffset < parsed.startOffset) {
          lo = mid + 1;
        } else {
          hi = mid;
        }
      }

      return lo;
    }

    // Legacy `turnId` cursor compatibility.
    const idx = this.turnIdToIndex.get(before);

    return idx !== undefined ? idx : this.turns.length;
  }

  /** Reads a specific subset of indexed turn indices via bounded offset `pread`. */
  buildTurnsByIndices(
    indices: readonly number[],
    blockId: string,
    mediaService?: MediaService | null
  ): { turns: ExtendedTranscriptTurn[]; bytesRead: number } {
    const valid = indices.filter((i) => i >= 0 && i < this.turns.length);

    if (valid.length === 0) {
      return { turns: [], bytesRead: 0 };
    }

    const uniqueSpans = new Map<number, LineSpan>();

    for (const i of valid) {
      const entry = this.turns[i]!;

      for (const s of entry.lineSpans) {
        uniqueSpans.set(s.offset, s);
      }

      for (const s of entry.resultSpans) {
        uniqueSpans.set(s.offset, s);
      }
    }

    const sortedSpans = [...uniqueSpans.values()].sort((a, b) => a.offset - b.offset);
    const parsedByOffset = new Map<number, Record<string, unknown>>();
    let bytesRead = 0;
    const fd = openSync(this.resolvedRealpath, 'r');

    try {
      for (const span of sortedSpans) {
        if (span.length <= 0 || span.length > MAX_SINGLE_LINE_BYTES) {
          continue;
        }

        const buf = Buffer.allocUnsafe(span.length);
        let got = 0;

        while (got < span.length) {
          const n = readSync(fd, buf, got, span.length - got, span.offset + got);

          if (n <= 0) {
            break;
          }

          got += n;
        }

        bytesRead += got;

        if (got !== span.length) {
          continue;
        }

        try {
          const obj = JSON.parse(buf.toString('utf8').trim());

          if (obj && typeof obj === 'object' && !Array.isArray(obj)) {
            parsedByOffset.set(span.offset, obj as Record<string, unknown>);
          }
        } catch {
          // Ignore malformed/raced line.
        }
      }
    } finally {
      closeSync(fd);
    }

    const built: ExtendedTranscriptTurn[] = [];

    for (const i of valid) {
      const entry = this.turns[i]!;
      const turn = this.materializeTurn(entry, i, blockId, parsedByOffset, mediaService);

      if (turn) {
        built.push(turn);
      }
    }

    return { turns: built, bytesRead };
  }

  /**
   * Updates the index incrementally, resolves cursor via binary search, checks the byte-bounded
   * LRU cache, and `pread`s at most `maxPageReadBytes` (8 MiB default) on miss.
   */
  readPage(opts: ReadIndexedPageOptions): IndexedPageResult {
    this.update();

    const limit = Math.max(1, Math.min(100, Math.floor(opts.limit ?? 40)));
    const maxPageBytes = opts.maxPageReadBytes ?? DEFAULT_MAX_PAGE_READ_BYTES;
    const endIndex = this.resolveBeforeIndex(opts.before);
    const minStart = Math.max(0, endIndex - limit);

    // Select indices walking backwards while respecting the 8 MiB per-page pread budget.
    const selected: number[] = [];
    const countedOffsets = new Set<number>();
    let plannedBytes = 0;

    for (let i = endIndex - 1; i >= minStart; i -= 1) {
      const entry = this.turns[i]!;
      let delta = 0;

      for (const s of entry.lineSpans) {
        if (!countedOffsets.has(s.offset)) {
          delta += s.length;
        }
      }

      for (const s of entry.resultSpans) {
        if (!countedOffsets.has(s.offset)) {
          delta += s.length;
        }
      }

      if (selected.length > 0 && plannedBytes + delta > maxPageBytes) {
        break;
      }

      for (const s of entry.lineSpans) {
        countedOffsets.add(s.offset);
      }

      for (const s of entry.resultSpans) {
        countedOffsets.add(s.offset);
      }

      plannedBytes += delta;
      selected.push(i);
    }

    selected.reverse();

    const startIndex = selected.length > 0 ? selected[0]! : endIndex;
    const hasMore = startIndex > 0;
    const versionSig = selected.map((i) => this.turns[i]!.version).join(',');
    const cacheKey = `${opts.blockId}\0${this.resolvedRealpath}\0${this.generation}\0${startIndex}:${endIndex}:${Boolean(opts.mediaService)}\0${versionSig}`;

    const cached = this.cache.get(cacheKey);

    if (cached) {
      this.cacheHits += 1;
      this.lastPageBytesRead = 0;

      const oldest = cached[0]?.byteCursor ?? null;
      const newest = cached[cached.length - 1]?.byteCursor ?? null;

      return {
        turns: cached,
        hasMore,
        nextCursor: hasMore ? oldest : null,
        totalTurns: this.turns.length,
        cursor: {
          oldest,
          newest,
          fileSize: this.fileSize,
          generation: this.generation,
        },
        bytesRead: 0,
        cacheHit: true,
      };
    }

    this.cacheMisses += 1;
    this.pageReads += 1;

    const { turns, bytesRead } = this.buildTurnsByIndices(
      selected,
      opts.blockId,
      opts.mediaService
    );

    this.totalPageBytesRead += bytesRead;
    this.lastPageBytesRead = bytesRead;
    this.cache.set(cacheKey, turns);

    const oldest = turns[0]?.byteCursor ?? null;
    const newest = turns[turns.length - 1]?.byteCursor ?? null;

    return {
      turns,
      hasMore,
      nextCursor: hasMore ? oldest : null,
      totalTurns: this.turns.length,
      cursor: {
        oldest,
        newest,
        fileSize: this.fileSize,
        generation: this.generation,
      },
      bytesRead,
      cacheHit: false,
    };
  }

  private materializeTurn(
    entry: IndexedTurn,
    turnIndex: number,
    blockId: string,
    rowsByOffset: Map<number, Record<string, unknown>>,
    mediaService?: MediaService | null
  ): ExtendedTranscriptTurn | null {
    const byteCursor = formatByteCursor(this.generation, entry.startOffset, turnIndex);

    if (this.source === 'claude') {
      return this.materializeClaudeTurn(entry, byteCursor, blockId, rowsByOffset, mediaService);
    }

    if (this.source === 'codex') {
      return this.materializeCodexTurn(entry, byteCursor, blockId, rowsByOffset, mediaService);
    }

    return this.materializeAgyTurn(entry, byteCursor, blockId, rowsByOffset, mediaService);
  }

  private materializeClaudeTurn(
    entry: IndexedTurn,
    byteCursor: string,
    blockId: string,
    rowsByOffset: Map<number, Record<string, unknown>>,
    mediaService?: MediaService | null
  ): ExtendedTranscriptTurn | null {
    if (entry.role === 'user') {
      const span = entry.lineSpans[0]!;
      const row = rowsByOffset.get(span.offset);

      if (!row) {
        return null;
      }

      const message =
        row.message && typeof row.message === 'object'
          ? (row.message as Record<string, unknown>)
          : null;
      const msgContent = message?.content ?? row.content;
      const textParts: string[] = [];
      const images: ImageAttachment[] = [];

      if (typeof msgContent === 'string') {
        textParts.push(msgContent.trim());
      } else if (Array.isArray(msgContent)) {
        let ordinal = 0;

        for (const item of msgContent) {
          if (!item || typeof item !== 'object') {
            continue;
          }

          const part = item as Record<string, unknown>;

          if (part.type === 'image' && part.source && typeof part.source === 'object') {
            const src = part.source as Record<string, unknown>;

            if (src.type === 'base64' && typeof src.data === 'string') {
              const desc = makeClaudeImageDescriptor(
                blockId,
                this.resolvedRealpath,
                span,
                ordinal,
                src,
                'user',
                null,
                null,
                null,
                mediaService
              );

              if (desc) {
                images.push(desc);
              }

              ordinal += 1;
            }
          } else if (part.type === 'tool_result' && Array.isArray(part.content)) {
            // Advance deterministic ordinal counter matching media.ts traversal.
            for (const subItem of part.content) {
              if (!subItem || typeof subItem !== 'object') {
                continue;
              }

              const sub = subItem as Record<string, unknown>;

              if (sub.type === 'image' && sub.source && typeof sub.source === 'object') {
                const src = sub.source as Record<string, unknown>;

                if (src.type === 'base64' && typeof src.data === 'string') {
                  ordinal += 1;
                }
              }
            }
          } else if (part.type === 'text' && typeof part.text === 'string') {
            if (!isInjectedText(part.text, CLAUDE_INJECTED_USER_PREFIXES) && part.text.trim()) {
              textParts.push(part.text.trim());
            }
          } else if (part.type === 'document') {
            textParts.push(formatDocumentMarker(part));
          }
        }
      }

      const rawText = redactSecrets(textParts.join('\n\n'));
      const capped = truncateUtf8Bytes(rawText, MAX_TURN_TEXT_BYTES);
      const turn: ExtendedTranscriptTurn = {
        turnId: entry.id,
        blockId,
        role: 'user',
        text: capped.text,
        timestamp: entry.timestamp,
        streaming: false,
        model: null,
        tools: [],
        durationMs: null,
        byteCursor,
      };

      if (images.length > 0) {
        turn.images = images;
      }

      if (capped.truncated) {
        turn.truncated = true;

        if (mediaService) {
          const textMediaId = mediaService.mintMediaId(
            blockId,
            4,
            this.resolvedRealpath,
            span.offset,
            span.length,
            0
          );

          if (textMediaId) {
            turn.textMediaId = textMediaId;
          }
        }
      }

      return turn;
    }

    // Assistant turn: combine all lineSpans + resolve linked tool results from resultSpans.
    const textParts: string[] = [];
    const tools: ExtendedTranscriptToolCall[] = [];
    const toolById = new Map<string, ExtendedTranscriptToolCall>();
    const toolLabelById = new Map<string, string>();
    const toolStartMsById = new Map<string, number>();
    const handoffs = new Set<string>();
    let model = entry.modelHint;
    let streaming = false;
    let durationMs: number | null = null;
    let lastTimestamp = entry.timestamp;
    let largestTextSpan: LineSpan | null = null;
    let largestTextLen = 0;
    let thinking: ClaudeThinking | null = null;

    for (const span of entry.lineSpans) {
      const row = rowsByOffset.get(span.offset);

      if (!row) {
        continue;
      }

      const message =
        row.message && typeof row.message === 'object'
          ? (row.message as Record<string, unknown>)
          : null;

      if (!message) {
        continue;
      }

      if (typeof message.model === 'string') {
        model = message.model;
      }

      if (typeof row.durationMs === 'number') {
        durationMs = row.durationMs;
      }

      lastTimestamp = toIsoTimestamp(row.timestamp);
      const rowStartMs = Date.parse(lastTimestamp) || 0;
      const msgContent = message.content;
      const chunkTexts: string[] = [];
      const rowThinking = readClaudeRowThinking(row, msgContent);

      if (rowThinking) {
        thinking = mergeClaudeThinking(thinking, rowThinking);
      }

      if (typeof msgContent === 'string' && msgContent.trim()) {
        chunkTexts.push(msgContent.trim());
      } else if (Array.isArray(msgContent)) {
        for (const item of msgContent) {
          if (!item || typeof item !== 'object') {
            continue;
          }

          const part = item as Record<string, unknown>;

          if (part.type === 'text' && typeof part.text === 'string' && part.text.trim()) {
            chunkTexts.push(part.text.trim());
          } else if (part.type === 'tool_use' && typeof part.name === 'string') {
            const toolId =
              typeof part.id === 'string' ? part.id : `tool:${entry.id}-${tools.length}`;

            if (!toolById.has(toolId)) {
              const inp =
                part.input && typeof part.input === 'object'
                  ? (part.input as Record<string, unknown>)
                  : null;
              const tool: ExtendedTranscriptToolCall = {
                toolId,
                name: part.name,
                summary: summarizeToolInput(part.name, part.input),
                status: 'running',
                outputPreview: null,
              };

              toolById.set(toolId, tool);
              tools.push(tool);
              toolStartMsById.set(toolId, rowStartMs);

              const fileLabel =
                typeof inp?.file_path === 'string'
                  ? basename(inp.file_path)
                  : typeof inp?.path === 'string'
                    ? basename(inp.path)
                    : part.name;

              toolLabelById.set(toolId, fileLabel);
            }
          }
        }
      }

      if (chunkTexts.length > 0) {
        const joined = chunkTexts.join('\n\n');

        textParts.push(joined);

        if (joined.length > largestTextLen) {
          largestTextLen = joined.length;
          largestTextSpan = span;
        }
      }

      const stopReason = typeof message.stop_reason === 'string' ? message.stop_reason : null;

      streaming = stopReason === null && tools.every((t) => t.status === 'running');
    }

    let truncated = false;

    for (const span of entry.resultSpans) {
      const row = rowsByOffset.get(span.offset);

      if (!row) {
        continue;
      }

      const message =
        row.message && typeof row.message === 'object'
          ? (row.message as Record<string, unknown>)
          : null;
      const msgContent = message?.content ?? row.content;

      if (!Array.isArray(msgContent)) {
        continue;
      }

      const resultTsMs = Date.parse(toIsoTimestamp(row.timestamp)) || 0;
      const turObj =
        row.toolUseResult &&
        typeof row.toolUseResult === 'object' &&
        !Array.isArray(row.toolUseResult)
          ? (row.toolUseResult as Record<string, unknown>)
          : null;
      const imageMetaHint = readClaudeToolUseResultImageMeta(row);

      let imgOrdinal = 0;
      let resultOrdinal = 0;

      for (const item of msgContent) {
        if (!item || typeof item !== 'object') {
          continue;
        }

        const part = item as Record<string, unknown>;

        if (part.type === 'image' && part.source && typeof part.source === 'object') {
          const src = part.source as Record<string, unknown>;

          if (src.type === 'base64' && typeof src.data === 'string') {
            imgOrdinal += 1;
          }

          continue;
        }

        if (part.type !== 'tool_result') {
          continue;
        }

        const currentResultOrdinal = resultOrdinal;

        resultOrdinal += 1;

        const toolUseId = typeof part.tool_use_id === 'string' ? part.tool_use_id : '';
        const existing = toolById.get(toolUseId);
        const resultImages: ImageAttachment[] = [];

        if (Array.isArray(part.content)) {
          for (const subItem of part.content) {
            if (!subItem || typeof subItem !== 'object') {
              continue;
            }

            const sub = subItem as Record<string, unknown>;

            if (sub.type === 'image' && sub.source && typeof sub.source === 'object') {
              const src = sub.source as Record<string, unknown>;

              if (src.type === 'base64' && typeof src.data === 'string') {
                if (existing) {
                  const desc = makeClaudeImageDescriptor(
                    blockId,
                    this.resolvedRealpath,
                    span,
                    imgOrdinal,
                    src,
                    'tool',
                    toolUseId,
                    toolLabelById.get(toolUseId) ?? existing.name,
                    resultImages.length === 0 ? imageMetaHint : null,
                    mediaService
                  );

                  if (desc) {
                    resultImages.push(desc);
                  }
                }

                imgOrdinal += 1;
              }
            }
          }
        }

        if (!existing) {
          continue;
        }

        const rawOut = extractTextFromResultContent(part.content);
        const isErr = part.is_error === true;
        const redactedOut = redactSecrets(rawOut).trim();
        const cappedOut = truncateUtf8Bytes(redactedOut, MAX_TOOL_OUTPUT_BYTES);

        existing.status = isErr ? (REFUSED_RE.test(rawOut) ? 'blocked' : 'error') : 'ok';
        existing.outputPreview = cappedOut.text.length > 0 ? cappedOut.text : null;

        if (existing.name === 'Bash') {
          if (isErr) {
            const exitMatch = CLAUDE_EXIT_CODE_RE.exec(rawOut.replace(/\r/g, ''));

            existing.exitCode = exitMatch ? Number(exitMatch[1]) : null;
          } else if (turObj && typeof turObj.backgroundTaskId === 'string') {
            existing.exitCode = null;
          } else if (turObj && typeof turObj.exitCode === 'number') {
            existing.exitCode = turObj.exitCode;
          } else {
            existing.exitCode = 0;
          }
        }

        const startMs = toolStartMsById.get(toolUseId) ?? 0;

        if (turObj && typeof turObj.totalDurationMs === 'number') {
          existing.durationMs = turObj.totalDurationMs;
        } else if (turObj && typeof turObj.durationMs === 'number') {
          existing.durationMs = turObj.durationMs;
        } else if (startMs > 0 && resultTsMs >= startMs) {
          existing.durationMs = resultTsMs - startMs;
        }

        if (turObj && typeof turObj.agentId === 'string' && turObj.agentId.length > 0) {
          const aid = `c.${turObj.agentId}`;

          existing.agentId = aid;
          handoffs.add(aid);
        }

        if (turObj && typeof turObj.runId === 'string' && turObj.runId.startsWith('wf_')) {
          handoffs.add(turObj.runId);
        }

        if (cappedOut.truncated) {
          truncated = true;

          if (mediaService) {
            const outId = mediaService.mintMediaId(
              blockId,
              4,
              this.resolvedRealpath,
              span.offset,
              span.length,
              currentResultOrdinal + 1
            );

            if (outId) {
              existing.outputMediaId = outId;
            }
          }
        }

        if (resultImages.length > 0) {
          existing.images = [...(existing.images ?? []), ...resultImages];
        }
      }
    }

    const rawText = redactSecrets(textParts.join('\n\n'));
    const cappedText = truncateUtf8Bytes(rawText, MAX_TURN_TEXT_BYTES);

    if (cappedText.truncated) {
      truncated = true;
    }

    if (tools.some((t) => t.status !== 'running')) {
      streaming = false;
    }

    const turn: ExtendedTranscriptTurn = {
      turnId: entry.id,
      blockId,
      role: 'assistant',
      text: cappedText.text,
      timestamp: lastTimestamp,
      streaming,
      model,
      tools,
      durationMs,
      byteCursor,
    };

    if (thinking) {
      Object.assign(turn, claudeThinkingFields(thinking));
    }

    if (handoffs.size > 0) {
      turn.handoffs = [...handoffs];
    }

    if (truncated) {
      turn.truncated = true;

      if (cappedText.truncated && mediaService && largestTextSpan) {
        const textMediaId = mediaService.mintMediaId(
          blockId,
          4,
          this.resolvedRealpath,
          largestTextSpan.offset,
          largestTextSpan.length,
          0
        );

        if (textMediaId) {
          turn.textMediaId = textMediaId;
        }
      }
    }

    return turn;
  }

  private materializeCodexTurn(
    entry: IndexedTurn,
    byteCursor: string,
    blockId: string,
    rowsByOffset: Map<number, Record<string, unknown>>,
    mediaService?: MediaService | null
  ): ExtendedTranscriptTurn | null {
    const textParts: string[] = [];
    const images: ImageAttachment[] = [];
    const tools: ExtendedTranscriptToolCall[] = [];
    const toolByCallId = new Map<string, ExtendedTranscriptToolCall>();
    const toolStartMsById = new Map<string, number>();
    let truncated = false;
    let firstTextSpan: LineSpan | null = null;

    for (const span of entry.lineSpans) {
      const row = rowsByOffset.get(span.offset);

      if (!row) {
        continue;
      }

      const rowType = typeof row.type === 'string' ? row.type : '';
      const payload =
        row.payload && typeof row.payload === 'object'
          ? (row.payload as Record<string, unknown>)
          : null;

      if (!payload) {
        continue;
      }

      const rowTsMs = Date.parse(toIsoTimestamp(row.timestamp)) || 0;

      if (rowType === 'response_item') {
        const itemType = typeof payload.type === 'string' ? payload.type : '';

        if (itemType === 'message' && Array.isArray(payload.content)) {
          let ordinal = 0;

          for (const rawPart of payload.content) {
            if (!rawPart || typeof rawPart !== 'object') {
              continue;
            }

            const part = rawPart as Record<string, unknown>;

            if (part.type === 'input_image') {
              const url = readImageUrlString(part.image_url);

              if (url && url.startsWith('data:')) {
                const desc = makeCodexDataUriDescriptor(
                  blockId,
                  this.resolvedRealpath,
                  span,
                  ordinal,
                  url,
                  entry.role === 'user' ? 'user' : 'system',
                  null,
                  null,
                  mediaService
                );

                if (desc) {
                  images.push(desc);
                }

                ordinal += 1;
              }

              continue;
            }

            const text = typeof part.text === 'string' ? part.text : '';

            if (!text.trim()) {
              continue;
            }

            if (entry.role === 'user' && isInjectedText(text, CODEX_INJECTED_USER_PREFIXES)) {
              continue;
            }

            textParts.push(text.trim());
            firstTextSpan ??= span;
          }
        } else if (itemType === 'function_call' || itemType === 'custom_tool_call') {
          const itemId = typeof payload.id === 'string' ? payload.id : null;
          const callId =
            typeof payload.call_id === 'string'
              ? payload.call_id
              : (itemId ?? `call-${entry.id}-${tools.length}`);

          if (toolByCallId.has(callId)) {
            continue;
          }

          const name = typeof payload.name === 'string' ? payload.name : 'tool';
          let parsedArgs: unknown = payload.arguments ?? payload.input;

          if (typeof parsedArgs === 'string') {
            try {
              parsedArgs = JSON.parse(parsedArgs);
            } catch {
              // Keep raw string summary.
            }
          }

          const tool: ExtendedTranscriptToolCall = {
            toolId: callId,
            name,
            summary:
              typeof parsedArgs === 'string'
                ? redactSecrets(parsedArgs.slice(0, 120))
                : summarizeToolInput(name, parsedArgs),
            status: 'running',
            outputPreview: null,
          };

          toolByCallId.set(callId, tool);
          toolStartMsById.set(callId, rowTsMs);
          tools.push(tool);
        }
      } else if (rowType === 'event_msg') {
        const evType = typeof payload.type === 'string' ? payload.type : '';

        if (evType === 'user_message') {
          if (
            typeof payload.message === 'string' &&
            payload.message.trim() &&
            !isInjectedText(payload.message, CODEX_INJECTED_USER_PREFIXES)
          ) {
            textParts.push(payload.message.trim());
            firstTextSpan ??= span;
          }

          if (Array.isArray(payload.images)) {
            let ordinal = 0;

            for (const entryUrl of payload.images) {
              if (typeof entryUrl === 'string' && entryUrl.startsWith('data:')) {
                const desc = makeCodexDataUriDescriptor(
                  blockId,
                  this.resolvedRealpath,
                  span,
                  ordinal,
                  entryUrl,
                  'user',
                  null,
                  null,
                  mediaService
                );

                if (desc) {
                  images.push(desc);
                }

                ordinal += 1;
              }
            }
          }

          if (Array.isArray(payload.local_images)) {
            const mapped = payload.local_images
              .filter((p): p is string => typeof p === 'string')
              .map((p) => {
                const lower = p.toLowerCase();
                const mime = lower.endsWith('.png')
                  ? 'image/png'
                  : lower.endsWith('.jpg') || lower.endsWith('.jpeg')
                    ? 'image/jpeg'
                    : lower.endsWith('.webp')
                      ? 'image/webp'
                      : lower.endsWith('.gif')
                        ? 'image/gif'
                        : '';

                return { mime_type: mime, uri: p };
              });

            images.push(...buildAgyMediaAttachments(mapped, blockId, 'user', null, mediaService));
          }
        } else if (
          evType === 'item_completed' &&
          payload.item &&
          typeof payload.item === 'object'
        ) {
          const item = payload.item as Record<string, unknown>;

          if (item.type === 'agent_message' && typeof item.text === 'string' && item.text.trim()) {
            textParts.push(item.text.trim());
            firstTextSpan ??= span;
          }
        }
      }
    }

    for (const span of entry.resultSpans) {
      const row = rowsByOffset.get(span.offset);

      if (!row || row.type !== 'response_item') {
        continue;
      }

      const payload =
        row.payload && typeof row.payload === 'object'
          ? (row.payload as Record<string, unknown>)
          : null;

      if (!payload) {
        continue;
      }

      const callId = typeof payload.call_id === 'string' ? payload.call_id : '';
      const tool = toolByCallId.get(callId);

      if (!tool) {
        continue;
      }

      const outTextParts: string[] = [];
      const outImages: ImageAttachment[] = [];

      if (typeof payload.output === 'string') {
        outTextParts.push(payload.output);
      } else if (Array.isArray(payload.output)) {
        let ordinal = 0;

        for (const item of payload.output) {
          if (!item || typeof item !== 'object') {
            continue;
          }

          const rec = item as Record<string, unknown>;

          if (rec.type === 'input_image') {
            const url = readImageUrlString(rec.image_url);

            if (url && url.startsWith('data:')) {
              const desc = makeCodexDataUriDescriptor(
                blockId,
                this.resolvedRealpath,
                span,
                ordinal,
                url,
                'tool',
                callId,
                tool.name,
                mediaService
              );

              if (desc) {
                outImages.push(desc);
              }

              ordinal += 1;
            }
          } else if (typeof rec.text === 'string') {
            outTextParts.push(rec.text);
          }
        }
      }

      const rawOut = outTextParts.join('\n');
      const exitMatch = CODEX_EXIT_CODE_RE.exec(rawOut);
      const exitCode = exitMatch ? Number(exitMatch[1]) : 0;

      tool.status = exitCode !== 0 ? 'error' : 'ok';
      tool.exitCode = exitMatch ? exitCode : /^Script completed\b/.test(rawOut) ? 0 : null;

      const wallMatch = CODEX_WALL_TIME_RE.exec(rawOut);
      const resultTsMs = Date.parse(toIsoTimestamp(row.timestamp)) || 0;
      const startMs = toolStartMsById.get(callId) ?? 0;

      if (wallMatch) {
        tool.durationMs = Math.round(Number(wallMatch[1]) * 1000);
      } else if (startMs > 0 && resultTsMs >= startMs) {
        tool.durationMs = resultTsMs - startMs;
      }

      const redactedOut = redactSecrets(rawOut).trim();
      const cappedOut = truncateUtf8Bytes(redactedOut, MAX_TOOL_OUTPUT_BYTES);

      tool.outputPreview = cappedOut.text.length > 0 ? cappedOut.text : null;

      if (cappedOut.truncated) {
        truncated = true;

        if (mediaService) {
          const outId = mediaService.mintMediaId(
            blockId,
            4,
            this.resolvedRealpath,
            span.offset,
            span.length,
            1
          );

          if (outId) {
            tool.outputMediaId = outId;
          }
        }
      }

      if (outImages.length > 0) {
        tool.images = [...(tool.images ?? []), ...outImages];
      }
    }

    const rawText = redactSecrets(textParts.join('\n\n'));
    const cappedText = truncateUtf8Bytes(rawText, MAX_TURN_TEXT_BYTES);

    if (cappedText.truncated) {
      truncated = true;
    }

    const turn: ExtendedTranscriptTurn = {
      turnId: entry.id,
      blockId,
      role: entry.role,
      text: cappedText.text,
      timestamp: entry.timestamp,
      streaming: false,
      model: entry.role === 'assistant' ? entry.modelHint : null,
      tools,
      durationMs: null,
      byteCursor,
    };

    if (images.length > 0) {
      turn.images = images;
    }

    if (truncated) {
      turn.truncated = true;

      if (cappedText.truncated && mediaService && firstTextSpan) {
        const textMediaId = mediaService.mintMediaId(
          blockId,
          4,
          this.resolvedRealpath,
          firstTextSpan.offset,
          firstTextSpan.length,
          0
        );

        if (textMediaId) {
          turn.textMediaId = textMediaId;
        }
      }
    }

    return turn;
  }

  private materializeAgyTurn(
    entry: IndexedTurn,
    byteCursor: string,
    blockId: string,
    rowsByOffset: Map<number, Record<string, unknown>>,
    mediaService?: MediaService | null
  ): ExtendedTranscriptTurn | null {
    const primarySpan = entry.lineSpans[0]!;
    const row = rowsByOffset.get(primarySpan.offset);

    if (!row) {
      return null;
    }

    const rowType = typeof row.type === 'string' ? row.type : '';
    const stepIdx = typeof row.step_index === 'number' ? row.step_index : 0;
    const hasTruncatedFields =
      Array.isArray(row.truncated_fields) && row.truncated_fields.length > 0;

    if (rowType === 'USER_INPUT') {
      const parsed = parseAgyUserStep(typeof row.content === 'string' ? row.content : '');
      const capped = truncateUtf8Bytes(redactSecrets(parsed.text), MAX_TURN_TEXT_BYTES);
      const images = buildAgyMediaAttachments(row.media, blockId, 'user', null, mediaService);
      const turn: ExtendedTranscriptTurn = {
        turnId: entry.id,
        blockId,
        role: 'user',
        text: capped.text,
        timestamp: entry.timestamp,
        streaming: false,
        model: null,
        tools: [],
        durationMs: null,
        byteCursor,
      };

      if (images.length > 0) {
        turn.images = images;
      }

      if (capped.truncated || hasTruncatedFields) {
        turn.truncated = true;

        if (capped.truncated && mediaService) {
          const textId = mediaService.mintMediaId(
            blockId,
            4,
            this.resolvedRealpath,
            primarySpan.offset,
            primarySpan.length,
            0
          );

          if (textId) {
            turn.textMediaId = textId;
          }
        }
      }

      return turn;
    }

    if (rowType === 'PLANNER_RESPONSE') {
      const rawText = typeof row.content === 'string' ? row.content.trim() : '';
      const capped = truncateUtf8Bytes(redactSecrets(rawText), MAX_TURN_TEXT_BYTES);
      const rawCalls = Array.isArray(row.tool_calls) ? row.tool_calls : [];
      const tools: ExtendedTranscriptToolCall[] = [];
      const handoffs: string[] = [];
      let truncated = capped.truncated || hasTruncatedFields;

      for (let i = 0; i < rawCalls.length; i += 1) {
        const rawCall = rawCalls[i];

        if (!rawCall || typeof rawCall !== 'object') {
          continue;
        }

        const tc = rawCall as Record<string, unknown>;
        const name = typeof tc.name === 'string' ? tc.name : 'tool';
        const args = decodeAgyToolArgs(tc.args);
        const tool: ExtendedTranscriptToolCall = {
          toolId: `agy-${stepIdx}-${i}`,
          name,
          summary: summarizeAgyToolCall(name, args),
          status: 'running',
          outputPreview: null,
        };

        if (name === 'swarm' && args.action === 'add' && typeof args.name === 'string') {
          handoffs.push(`swarm:${args.name}`);
        } else if (name === 'invoke_subagent' && typeof args.Name === 'string') {
          handoffs.push(`subagent:${args.Name}`);
        }

        tools.push(tool);
      }

      for (let i = 0; i < entry.resultSpans.length && i < tools.length; i += 1) {
        const resSpan = entry.resultSpans[i]!;
        const resRow = rowsByOffset.get(resSpan.offset);

        if (!resRow) {
          continue;
        }

        const tool = tools[i]!;
        const settled = parseAgyGenericCommand(resRow);
        const cappedOut = truncateUtf8Bytes(redactSecrets(settled.output), MAX_TOOL_OUTPUT_BYTES);
        const images = buildAgyMediaAttachments(
          resRow.media,
          blockId,
          'tool',
          tool.toolId,
          mediaService
        );

        tool.status = settled.blocked
          ? 'blocked'
          : settled.status === 'running'
            ? 'running'
            : settled.status === 'ok'
              ? 'ok'
              : 'error';
        tool.outputPreview = cappedOut.text.length > 0 ? cappedOut.text : null;

        if (tool.name === 'run_command' || settled.exitCode !== null) {
          tool.exitCode = settled.exitCode;
        }

        if (settled.durationMs !== null) {
          tool.durationMs = settled.durationMs;
        }

        if (cappedOut.truncated) {
          truncated = true;

          if (mediaService) {
            const outId = mediaService.mintMediaId(
              blockId,
              4,
              this.resolvedRealpath,
              resSpan.offset,
              resSpan.length,
              1
            );

            if (outId) {
              tool.outputMediaId = outId;
            }
          }
        } else if (Array.isArray(resRow.truncated_fields) && resRow.truncated_fields.length > 0) {
          truncated = true;
        }

        if (images.length > 0) {
          tool.images = [...(tool.images ?? []), ...images];
        }
      }

      const turn: ExtendedTranscriptTurn = {
        turnId: entry.id,
        blockId,
        role: 'assistant',
        text: capped.text,
        timestamp: entry.timestamp,
        streaming: row.status === 'RUNNING' && tools.every((t) => t.status === 'running'),
        model: typeof row.model === 'string' ? row.model : entry.modelHint,
        tools,
        durationMs: null,
        byteCursor,
      };

      if (handoffs.length > 0) {
        turn.handoffs = handoffs;
      }

      if (truncated) {
        turn.truncated = true;

        if (capped.truncated && mediaService) {
          const textId = mediaService.mintMediaId(
            blockId,
            4,
            this.resolvedRealpath,
            primarySpan.offset,
            primarySpan.length,
            0
          );

          if (textId) {
            turn.textMediaId = textId;
          }
        }
      }

      return turn;
    }

    if (rowType === 'SYSTEM_MESSAGE') {
      const parsed = parseAgySystemStep(typeof row.content === 'string' ? row.content : '');
      const capped = truncateUtf8Bytes(redactSecrets(parsed?.text ?? ''), MAX_TURN_TEXT_BYTES);
      const images = buildAgyMediaAttachments(row.media, blockId, 'system', null, mediaService);
      const turn: ExtendedTranscriptTurn = {
        turnId: entry.id,
        blockId,
        role: 'system',
        text: capped.text,
        timestamp: entry.timestamp,
        streaming: false,
        model: null,
        tools: [],
        durationMs: null,
        byteCursor,
      };

      if (images.length > 0) {
        turn.images = images;
      }

      if (parsed?.kind === 'report' && UUID_RE.test(parsed.sender)) {
        turn.handoffs = [`g.${parsed.sender}`];
      }

      if (capped.truncated || hasTruncatedFields) {
        turn.truncated = true;
      }

      return turn;
    }

    // GENERIC (orphan media), ERROR_MESSAGE, or CHECKPOINT
    const rawText =
      rowType === 'ERROR_MESSAGE'
        ? (typeof row.error === 'string' && row.error) ||
          (typeof row.content === 'string' && row.content) ||
          ''
        : rowType === 'CHECKPOINT' && typeof row.content === 'string'
          ? row.content.trim()
          : '';
    const capped = truncateUtf8Bytes(redactSecrets(rawText.trim()), MAX_TURN_TEXT_BYTES);
    const images =
      rowType === 'GENERIC'
        ? buildAgyMediaAttachments(row.media, blockId, 'tool', null, mediaService)
        : [];
    const turn: ExtendedTranscriptTurn = {
      turnId: entry.id,
      blockId,
      role: 'system',
      text: capped.text,
      timestamp: entry.timestamp,
      streaming: false,
      model: null,
      tools: [],
      durationMs: null,
      byteCursor,
    };

    if (images.length > 0) {
      turn.images = images;
    }

    if (capped.truncated) {
      turn.truncated = true;
    }

    return turn;
  }
}

/**
 * Bounded LRU registry of `TranscriptIndex` instances sharing one byte-bounded page cache.
 */
export class TranscriptIndexRegistry {
  private readonly maxFiles: number;
  private readonly sharedCache: ByteBoundedPageLru;
  private readonly byKey = new Map<string, TranscriptIndex>();

  constructor(opts?: { maxFiles?: number; maxCacheBytes?: number }) {
    this.maxFiles = opts?.maxFiles ?? 64;
    this.sharedCache = new ByteBoundedPageLru(opts?.maxCacheBytes ?? DEFAULT_PAGE_CACHE_MAX_BYTES);
  }

  get(filePath: string, source: TranscriptSourceKind): TranscriptIndex {
    let keyPath = filePath;

    try {
      keyPath = realpathSync(filePath);
    } catch {
      // Keep original path if temporarily missing.
    }

    const key = `${source}\0${keyPath}`;
    const existing = this.byKey.get(key);

    if (existing) {
      this.byKey.delete(key);
      this.byKey.set(key, existing);

      return existing;
    }

    while (this.byKey.size >= this.maxFiles) {
      const oldest = this.byKey.keys().next().value;

      if (oldest === undefined) {
        break;
      }

      this.byKey.delete(oldest);
    }

    const created = new TranscriptIndex(filePath, source, { sharedCache: this.sharedCache });

    this.byKey.set(key, created);

    return created;
  }

  clear(): void {
    this.byKey.clear();
    this.sharedCache.clear();
  }
}
