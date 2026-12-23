// Disk-backed state store for synced block metadata (pinned, muted, unread, lastReadAt)
// and send/prompt idempotency claims. Uses atomic temp-file + rename writes and FULL blockId keys.

import { createHash } from 'node:crypto';
import { existsSync, mkdirSync, readFileSync, renameSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import type { BlockMeta } from './types.ts';
import { BridgeError } from './types.ts';

export interface StoredBlockMeta extends BlockMeta {
  lastReadAt: string | null;
}

export interface IdempotencyRecord<T = unknown> {
  key: string;
  scope: string;
  digest: string;
  createdAt: string;
  response: T;
}

interface MetaFileShape {
  version: 1;
  blocks: Record<string, StoredBlockMeta>;
}

interface IdempotencyFileShape {
  version: 1;
  records: Record<string, IdempotencyRecord>;
}

const MAX_IDEMPOTENCY_RECORDS = 5_000;
const IDEMPOTENCY_TTL_MS = 7 * 24 * 60 * 60 * 1000; // 7 days

function stableStringify(value: unknown): string {
  if (value === null || typeof value !== 'object') {
    return JSON.stringify(value);
  }

  if (Array.isArray(value)) {
    return `[${value.map((item) => stableStringify(item)).join(',')}]`;
  }

  const entries = Object.entries(value as Record<string, unknown>)
    .filter(([, v]) => v !== undefined)
    .sort(([a], [b]) => a.localeCompare(b));

  return `{${entries.map(([k, v]) => `${JSON.stringify(k)}:${stableStringify(v)}`).join(',')}}`;
}

export function payloadDigest(payload: unknown): string {
  return createHash('sha256').update(stableStringify(payload)).digest('hex');
}

function writeJsonAtomic(filePath: string, data: unknown): void {
  const tempPath = `${filePath}.${process.pid}.${Date.now()}.${Math.random().toString(16).slice(2)}.tmp`;

  writeFileSync(tempPath, `${JSON.stringify(data, null, 2)}\n`, { mode: 0o600 });
  renameSync(tempPath, filePath);
}

export class BridgeStore {
  private readonly persistDir: string | null;
  private readonly metaPath: string | null;
  private readonly idempotencyPath: string | null;
  private meta = new Map<string, StoredBlockMeta>();
  private idempotency = new Map<string, IdempotencyRecord>();

  /** Where this store persists, or `null` for an in-memory (demo) store. */
  get stateDir(): string | null {
    return this.persistDir;
  }

  constructor(stateDir: string | null) {
    this.persistDir = stateDir;

    if (stateDir) {
      mkdirSync(stateDir, { recursive: true, mode: 0o700 });
      this.metaPath = join(stateDir, 'meta.json');
      this.idempotencyPath = join(stateDir, 'idempotency.json');
      this.loadFromDisk();
    } else {
      this.metaPath = null;
      this.idempotencyPath = null;
    }
  }

  private loadFromDisk(): void {
    if (this.metaPath && existsSync(this.metaPath)) {
      try {
        const parsed = JSON.parse(readFileSync(this.metaPath, 'utf8')) as Partial<MetaFileShape>;

        if (parsed.blocks && typeof parsed.blocks === 'object') {
          for (const [blockId, entry] of Object.entries(parsed.blocks)) {
            if (entry && typeof entry === 'object') {
              this.meta.set(blockId, {
                pinned: Boolean(entry.pinned),
                muted: Boolean(entry.muted),
                unread: Boolean(entry.unread),
                unreadCount:
                  typeof entry.unreadCount === 'number' && entry.unreadCount >= 0
                    ? Math.floor(entry.unreadCount)
                    : 0,
                lastReadAt: typeof entry.lastReadAt === 'string' ? entry.lastReadAt : null,
              });
            }
          }
        }
      } catch {
        // Start clean if meta file was corrupted externally.
      }
    }

    if (this.idempotencyPath && existsSync(this.idempotencyPath)) {
      try {
        const parsed = JSON.parse(
          readFileSync(this.idempotencyPath, 'utf8')
        ) as Partial<IdempotencyFileShape>;

        if (parsed.records && typeof parsed.records === 'object') {
          const cutoff = Date.now() - IDEMPOTENCY_TTL_MS;

          for (const [composite, rec] of Object.entries(parsed.records)) {
            if (!rec || typeof rec !== 'object' || typeof rec.digest !== 'string') {
              continue;
            }

            const createdMs = Date.parse(rec.createdAt);

            if (!Number.isNaN(createdMs) && createdMs < cutoff) {
              continue;
            }

            this.idempotency.set(composite, rec);
          }
        }
      } catch {
        // Start clean if idempotency file was corrupted externally.
      }
    }
  }

  private flushMeta(): void {
    if (!this.metaPath || !this.persistDir) {
      return;
    }

    const blocks: Record<string, StoredBlockMeta> = {};

    for (const [blockId, value] of this.meta) {
      blocks[blockId] = value;
    }

    writeJsonAtomic(this.metaPath, { version: 1, blocks } satisfies MetaFileShape);
  }

  private flushIdempotency(): void {
    if (!this.idempotencyPath || !this.persistDir) {
      return;
    }

    this.pruneIdempotency();
    const records: Record<string, IdempotencyRecord> = {};

    for (const [key, value] of this.idempotency) {
      records[key] = value;
    }

    writeJsonAtomic(this.idempotencyPath, { version: 1, records } satisfies IdempotencyFileShape);
  }

  private pruneIdempotency(): void {
    if (this.idempotency.size <= MAX_IDEMPOTENCY_RECORDS) {
      return;
    }

    const entries = Array.from(this.idempotency.entries()).sort(
      ([, a], [, b]) => Date.parse(a.createdAt) - Date.parse(b.createdAt)
    );
    const dropCount = entries.length - MAX_IDEMPOTENCY_RECORDS;

    for (let i = 0; i < dropCount; i += 1) {
      this.idempotency.delete(entries[i]![0]);
    }
  }

  hasMeta(blockId: string): boolean {
    return this.meta.has(blockId);
  }

  getMeta(blockId: string, fallback?: Partial<BlockMeta>): StoredBlockMeta {
    const existing = this.meta.get(blockId);

    if (existing) {
      return { ...existing };
    }

    return {
      pinned: fallback?.pinned ?? false,
      muted: fallback?.muted ?? false,
      unread: fallback?.unread ?? false,
      unreadCount: fallback?.unreadCount ?? 0,
      lastReadAt: null,
    };
  }

  patchMeta(
    blockId: string,
    patch: { pinned?: boolean; muted?: boolean; unread?: boolean; unreadCount?: number },
    fallback?: Partial<BlockMeta>,
    nowIso = new Date().toISOString()
  ): StoredBlockMeta {
    const current = this.getMeta(blockId, fallback);

    if (patch.pinned !== undefined) {
      current.pinned = patch.pinned;
    }

    if (patch.muted !== undefined) {
      current.muted = patch.muted;
    }

    if (patch.unread === false) {
      current.unread = false;
      current.unreadCount = 0;
      current.lastReadAt = nowIso;
    } else if (patch.unread === true) {
      current.unread = true;
      current.unreadCount = Math.max(1, patch.unreadCount ?? (current.unreadCount || 1));
    } else if (patch.unreadCount !== undefined) {
      current.unreadCount = Math.max(0, Math.floor(patch.unreadCount));
      current.unread = current.unreadCount > 0;
    }

    this.meta.set(blockId, current);
    this.flushMeta();

    return { ...current };
  }

  deleteMeta(blockId: string): void {
    if (this.meta.delete(blockId)) {
      this.flushMeta();
    }
  }

  /**
   * Checks whether an idempotency key has already been recorded.
   * - Same scope + key + identical digest -> returns cached response (`hit: true`).
   * - Same scope + key + different digest -> throws 409 `duplicate_idempotency_key`.
   * - Unknown key -> returns `{ hit: false, digest }`.
   */
  checkIdempotency<T>(
    scope: string,
    key: string,
    payload: unknown
  ): { hit: true; response: T; digest: string } | { hit: false; digest: string } {
    const trimmed = key.trim();

    if (trimmed.length === 0 || trimmed.length > 256) {
      throw new BridgeError(
        'invalid_request',
        'idempotencyKey must be a non-empty string (<= 256 chars).'
      );
    }

    const digest = payloadDigest(payload);
    const composite = `${scope}:${trimmed}`;
    const existing = this.idempotency.get(composite);

    if (!existing) {
      return { hit: false, digest };
    }

    if (existing.digest !== digest) {
      throw new BridgeError(
        'duplicate_idempotency_key',
        'idempotencyKey was already used with a different request payload.'
      );
    }

    return { hit: true, response: existing.response as T, digest };
  }

  saveIdempotency<T>(scope: string, key: string, digest: string, response: T): void {
    const composite = `${scope}:${key.trim()}`;

    this.idempotency.set(composite, {
      key: key.trim(),
      scope,
      digest,
      createdAt: new Date().toISOString(),
      response,
    });
    this.flushIdempotency();
  }
}
