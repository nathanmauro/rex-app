// Dual-root Antigravity (~/.gemini/antigravity-cli, ~/.gemini/antigravity) transcript resolver,
// JSONL parser, media normalizer, and shared 3s-cached `lsof` open-file probe.

import { Database } from 'bun:sqlite';
import { existsSync, realpathSync, statSync } from 'node:fs';
import { basename, extname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import type { ProcessInfo } from './types.ts';
import { redactSecrets } from './types.ts';
import { sharedProcPool, type ProcPool } from './proc.ts';
import type {
  ExtendedTranscriptToolCall,
  ExtendedTranscriptTurn,
  ImageAttachment,
  ResolvedTranscriptRef,
} from './types-lens.ts';
import {
  isAllowedDeclaredImageMime,
  type MediaService,
  normalizeDeclaredImageMime,
} from './media.ts';

export const MAX_TURN_TEXT_BYTES = 64 * 1024; // 64 KiB
export const MAX_TOOL_OUTPUT_BYTES = 16 * 1024; // 16 KiB

const OPEN_FILES_TTL_MS = 3_000;
const PROBE_TIMEOUT_MS = 3_000;
const LSOF_KILL_MS = 2_500;
const PROBE_MAX_STDOUT_BYTES = 256 * 1024;

const UUID_RE = /[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/i;
const AGY_LOCK_RE = /^n(.*\/antigravity(?:-cli)?)\/presence\/([0-9a-f-]{36})\.lock$/i;
const AGY_DB_RE = /^n(.*\/antigravity(?:-cli)?)\/conversations\/([0-9a-f-]{36})\.db$/i;

const USER_REQUEST_RE = /<USER_REQUEST>\s*([\s\S]*?)\s*<\/USER_REQUEST>/;
const VOICE_INSTRUCTIONS_RE = /<voice_instructions>[\s\S]*?<\/voice_instructions>\s*/g;
const TALKER_CONTEXT_RE = /<talker_agent_context>\s*([\s\S]*?)\s*<\/talker_agent_context>/;
const TALKER_USER_LINE_RE = /\]\s*user:\s*"((?:[^"\\]|\\.)*)"/g;
const SYSTEM_BLOCK_RE = /<SYSTEM_MESSAGE>\s*([\s\S]*?)\s*<\/SYSTEM_MESSAGE>/;
const SYSTEM_MSG_RE =
  /^\[Message\]\s+timestamp=\S+\s+sender=(\S+)\s+priority=\S+\s+content=([\s\S]*)$/;

const CREATED_AT_RE = /^Created At:\s*(\S+)/m;
const COMPLETED_AT_RE = /^Completed At:\s*(\S+)/m;
const EXIT_CODE_RE = /^Command exited with code (-?\d+)\./m;
const COMMAND_OUTPUT_RE = /Command output:\n([\s\S]*)$/;
const LOG_OUTPUT_RE = /Log output:\n([\s\S]*)$/;
const BG_TASK_RE = /Tool is running as a background task with task id:\s*([^\s.]+)/;
const DENIED_RE = /user denied permission|permission check failed/i;
const INTERRUPTED_RE = /\b(?:interrupted|cancelled|canceled|aborted)\b/i;

const AUDIO_EXTENSIONS = new Set(['.wav', '.mp3', '.m4a', '.ogg', '.flac', '.aac', '.opus']);

export interface ProcessProbeOptions {
  openFilesProvider?: (pids: number[]) => Map<number, string[]>;
  argvProvider?: (pid: number) => string[];
  now?: () => number;
}

interface CachedProbe<T> {
  at: number;
  value: T;
}

const openFilesCache = new Map<number, CachedProbe<string[]>>();
const argvCache = new Map<number, CachedProbe<string[]>>();

export function clearProcessProbeCaches(): void {
  openFilesCache.clear();
  argvCache.clear();
}

export function collectProcessPids(processInfo: ProcessInfo | null | undefined): number[] {
  const pids: number[] = [];

  const add = (pid: number | undefined | null) => {
    if (typeof pid === 'number' && Number.isInteger(pid) && pid > 0 && !pids.includes(pid)) {
      pids.push(pid);
    }
  };

  add(processInfo?.foreground?.pid);
  add(processInfo?.child?.pid);

  for (const anc of processInfo?.ancestors ?? []) {
    add(anc.pid);
  }

  return pids;
}

function parseLsofOutput(out: string): Map<number, string[]> {
  const byPid = new Map<number, string[]>();
  let currentPid: number | null = null;

  for (const line of out.split('\n')) {
    if (line.startsWith('p')) {
      const parsed = Number(line.slice(1));

      currentPid = Number.isInteger(parsed) && parsed > 0 ? parsed : null;

      if (currentPid !== null && !byPid.has(currentPid)) {
        byPid.set(currentPid, []);
      }
    } else if (currentPid !== null && line.startsWith('n')) {
      byPid.get(currentPid)!.push(line);
    }
  }

  return byPid;
}

async function runLsofBatch(pids: number[]): Promise<Map<number, string[]>> {
  const valid = pids.filter((p) => Number.isInteger(p) && p > 0);

  if (valid.length === 0) {
    return new Map();
  }

  // Lower soft fd limit so lsof avoids ~250k close() syscalls under large launchd limits.
  const res = await probePool.run({
    argv: ['sh', '-c', 'ulimit -n 256 && exec lsof -b -w -p "$1" -Fn', 'sh', valid.join(',')],
    timeoutMs: LSOF_KILL_MS,
    maxStdoutBytes: PROBE_MAX_STDOUT_BYTES,
  });

  // lsof exits 1 when some PIDs vanished; its partial output is still valid.
  return parseLsofOutput(res.stdout);
}

let probePool: ProcPool = sharedProcPool;
let lsofChain: Promise<void> = Promise.resolve();
const argvInFlight = new Map<number, Promise<void>>();

/** Test seam: route probe subprocesses through another pool. */
export function setProbeProcPool(pool: ProcPool): void {
  probePool = pool;
}

/**
 * Refreshes the 3-second open-files cache for a batch of PIDs with one async `lsof`.
 * Runs are chained so at most one `lsof` is in flight; a queued run re-checks staleness first.
 */
export function primeOpenFilesAsync(pids: number[], opts?: ProcessProbeOptions): Promise<void> {
  if (opts?.openFilesProvider) {
    return Promise.resolve();
  }

  const run = lsofChain.then(async () => {
    const now = opts?.now?.() ?? Date.now();
    const unique = [...new Set(pids.filter((p) => Number.isInteger(p) && p > 0))];
    const stale = unique.filter((pid) => {
      const entry = openFilesCache.get(pid);

      return !entry || now - entry.at >= OPEN_FILES_TTL_MS;
    });

    if (stale.length === 0) {
      return;
    }

    const batch = await runLsofBatch(stale);
    const at = opts?.now?.() ?? Date.now();

    for (const pid of stale) {
      openFilesCache.set(pid, { at, value: batch.get(pid) ?? [] });
    }
  });

  lsofChain = run.catch(() => {});

  return run;
}

/** Fills the argv cache for one PID with an async `ps` (deduped per PID). */
export function primeProcessArgvAsync(pid: number, opts?: ProcessProbeOptions): Promise<void> {
  if (!Number.isInteger(pid) || pid <= 0 || opts?.argvProvider) {
    return Promise.resolve();
  }

  const now = opts?.now?.() ?? Date.now();
  const cached = argvCache.get(pid);

  if (cached && now - cached.at < OPEN_FILES_TTL_MS) {
    return Promise.resolve();
  }

  const existing = argvInFlight.get(pid);

  if (existing) {
    return existing;
  }

  const run = probePool
    .run({
      argv: ['ps', '-o', 'args=', '-p', String(pid)],
      timeoutMs: PROBE_TIMEOUT_MS,
      maxStdoutBytes: 64 * 1024,
    })
    .then((res) => {
      const text = res.stdout.trim();

      argvCache.set(pid, { at: opts?.now?.() ?? Date.now(), value: text ? text.split(/\s+/) : [] });
    })
    .finally(() => {
      argvInFlight.delete(pid);
    });

  argvInFlight.set(pid, run);

  return run;
}

function hasInlineArgv(processInfo: ProcessInfo | null | undefined, pid: number): boolean {
  const nodes = [processInfo?.foreground, processInfo?.child, ...(processInfo?.ancestors ?? [])];

  return nodes.some(
    (node) => node?.pid === pid && Array.isArray((node as { argv?: unknown }).argv)
  );
}

/**
 * Warms every probe the sync resolvers read (`lsof` open files, `ps` argv) without blocking the
 * event loop. Await this before `resolveTranscriptForBlock` to get fresh results.
 */
export async function primeProcessProbes(
  processInfo: ProcessInfo | null | undefined,
  opts?: ProcessProbeOptions
): Promise<void> {
  const pids = collectProcessPids(processInfo);

  if (pids.length === 0) {
    return;
  }

  await Promise.allSettled([
    primeOpenFilesAsync(pids, opts),
    ...pids
      .filter((pid) => !hasInlineArgv(processInfo, pid))
      .map((pid) => primeProcessArgvAsync(pid, opts)),
  ]);
}

/**
 * Sync warm-up kept for the resolver call sites: schedules an async refresh for stale PIDs and
 * returns at once. Callers that need fresh data await `primeProcessProbes` first.
 */
export function primeOpenFiles(pids: number[], opts?: ProcessProbeOptions): void {
  if (opts?.openFilesProvider) {
    return;
  }

  const now = opts?.now?.() ?? Date.now();
  const stale = pids.some((pid) => {
    const entry = openFilesCache.get(pid);

    return Number.isInteger(pid) && pid > 0 && (!entry || now - entry.at >= OPEN_FILES_TTL_MS);
  });

  if (stale) {
    void primeOpenFilesAsync(pids, opts).catch(() => {});
  }
}

/** Returns `lsof -Fn` lines (prefixed with `n`) for a PID, cached for 3 seconds. */
export function getOpenFilesForPid(pid: number, opts?: ProcessProbeOptions): string[] {
  if (!Number.isInteger(pid) || pid <= 0) {
    return [];
  }

  if (opts?.openFilesProvider) {
    return opts.openFilesProvider([pid]).get(pid) ?? [];
  }

  primeOpenFiles([pid], opts);

  return openFilesCache.get(pid)?.value ?? [];
}

/** Returns tokenized argv for a PID (checking inline `node.argv`, override provider, or `ps`). */
export function getProcessArgv(
  pid: number,
  processInfo?: ProcessInfo | null,
  opts?: ProcessProbeOptions
): string[] {
  if (!Number.isInteger(pid) || pid <= 0) {
    return [];
  }

  const nodes = [processInfo?.foreground, processInfo?.child, ...(processInfo?.ancestors ?? [])];

  for (const node of nodes) {
    if (node && node.pid === pid) {
      const maybeArgv = (node as { argv?: unknown }).argv;

      if (Array.isArray(maybeArgv)) {
        return maybeArgv.filter((a): a is string => typeof a === 'string');
      }
    }
  }

  if (opts?.argvProvider) {
    return opts.argvProvider(pid);
  }

  const now = opts?.now?.() ?? Date.now();
  const cached = argvCache.get(pid);

  if (cached && now - cached.at < OPEN_FILES_TTL_MS) {
    return cached.value;
  }

  // Never block on `ps`: refresh in the background and serve the last known value.
  void primeProcessArgvAsync(pid, opts).catch(() => {});

  return cached?.value ?? [];
}

/** Truncates a UTF-8 string cleanly so its byte length stays <= `maxBytes`. */
export function truncateUtf8Bytes(
  input: string,
  maxBytes: number
): { text: string; truncated: boolean } {
  const totalBytes = Buffer.byteLength(input, 'utf8');

  if (totalBytes <= maxBytes) {
    return { text: input, truncated: false };
  }

  const ellipsis = '…';
  const budget = Math.max(0, maxBytes - Buffer.byteLength(ellipsis, 'utf8'));

  if (budget === 0) {
    return { text: '', truncated: true };
  }

  const buf = Buffer.from(input, 'utf8');
  let end = budget;

  // Walk back past UTF-8 continuation bytes (10xxxxxx) to avoid splitting a multi-byte char.
  while (end > 0 && (buf[end]! & 0xc0) === 0x80) {
    end -= 1;
  }

  // Verify the leading byte at `end` isn't part of a partial sequence.
  let sliced = buf.subarray(0, end).toString('utf8');

  // Avoid dangling high surrogate on UTF-16 boundary.
  if (sliced.length > 0) {
    const lastCode = sliced.charCodeAt(sliced.length - 1);

    if (lastCode >= 0xd800 && lastCode <= 0xdbff) {
      sliced = sliced.slice(0, -1);
    }
  }

  return { text: `${sliced}${ellipsis}`, truncated: true };
}

function formatDisplayPathLocal(absPath: string, homeDir: string): string {
  if (absPath === homeDir) {
    return '~';
  }

  if (absPath.startsWith(`${homeDir}/`)) {
    return `~/${absPath.slice(homeDir.length + 1)}`;
  }

  return absPath;
}

/**
 * Discovers Antigravity roots under `<homeDir>/.gemini/` in canonical priority order:
 * CLI first (`~/.gemini/antigravity-cli`), then Desktop (`~/.gemini/antigravity`).
 * Deduplicates by `realpath`.
 */
export function discoverAntigravityRoots(homeDir: string): string[] {
  const candidates = [
    join(homeDir, '.gemini', 'antigravity-cli'),
    join(homeDir, '.gemini', 'antigravity'),
  ];
  const roots: string[] = [];
  const seenReal = new Set<string>();

  for (const dir of candidates) {
    if (!existsSync(dir)) {
      continue;
    }

    try {
      const rp = realpathSync(dir);

      if (seenReal.has(rp)) {
        continue;
      }

      if (statSync(rp).isDirectory()) {
        seenReal.add(rp);
        roots.push(dir);
      }
    } catch {
      // Ignore broken links or unreadable dirs.
    }
  }

  return roots;
}

interface AgySummaryRow {
  conversation_id: string;
  title?: string | null;
  workspace_uris?: string | null;
  parent_conversation_id?: string | null;
  last_modified_time?: string | number | null;
}

function queryAgySummary(rootDir: string, convId: string): AgySummaryRow | null {
  const dbPath = join(rootDir, 'conversation_summaries.db');

  if (!existsSync(dbPath)) {
    return null;
  }

  let db: Database | null = null;

  try {
    db = new Database(dbPath, { readonly: true });
    const row = db
      .query(
        'SELECT conversation_id, title, workspace_uris, parent_conversation_id, last_modified_time FROM conversation_summaries WHERE conversation_id = ? LIMIT 1'
      )
      .get(convId) as AgySummaryRow | null;

    return row ?? null;
  } catch {
    return null;
  } finally {
    db?.close();
  }
}

function normalizeWorkspacePath(raw: string): string | null {
  const trimmed = raw.trim();

  if (!trimmed) {
    return null;
  }

  let abs: string;

  if (trimmed.startsWith('file://')) {
    try {
      abs = fileURLToPath(trimmed);
    } catch {
      try {
        abs = decodeURIComponent(trimmed.replace(/^file:\/\/(?:localhost)?/, ''));
      } catch {
        return null;
      }
    }
  } else if (trimmed.startsWith('/')) {
    abs = trimmed;
  } else {
    return null;
  }

  return abs.length > 1 ? abs.replace(/\/+$/, '') : abs;
}

function parseWorkspaceUris(raw: string | null | undefined): string[] {
  if (!raw) {
    return [];
  }

  try {
    const parsed = JSON.parse(raw);

    if (!Array.isArray(parsed)) {
      return [];
    }

    return parsed
      .filter((u): u is string => typeof u === 'string')
      .map(normalizeWorkspacePath)
      .filter((p): p is string => p !== null);
  } catch {
    return [];
  }
}

function findAgyTranscriptPath(
  roots: readonly string[],
  convId: string,
  preferredRoot?: string | null
): { rootDir: string; sessionFile: string } | null {
  const ordered = preferredRoot
    ? [preferredRoot, ...roots.filter((r) => r !== preferredRoot)]
    : roots;

  for (const rootDir of ordered) {
    const p = join(rootDir, 'brain', convId, '.system_generated', 'logs', 'transcript.jsonl');

    if (existsSync(p)) {
      return { rootDir, sessionFile: p };
    }
  }

  return null;
}

function buildResolvedAgy(
  homeDir: string,
  rootDir: string,
  sessionFile: string,
  convId: string,
  summary: AgySummaryRow | null
): ResolvedTranscriptRef {
  const uris = parseWorkspaceUris(summary?.workspace_uris);

  return {
    source: 'agy',
    profilePath: formatDisplayPathLocal(rootDir, homeDir),
    sessionFile,
    displayFile: formatDisplayPathLocal(sessionFile, homeDir),
    sessionId: convId,
    rootDir,
    title: summary?.title ?? null,
    cwd: uris[0] ?? null,
  };
}

function extractArgvConversationId(argv: readonly string[]): string | null {
  for (let i = 0; i < argv.length; i += 1) {
    const arg = argv[i]!;

    if (arg === '--conversation' || arg === '-c') {
      const next = argv[i + 1];

      if (next) {
        const match = UUID_RE.exec(next);

        if (match) {
          return match[0];
        }
      }
    } else if (arg.startsWith('--conversation=')) {
      const match = UUID_RE.exec(arg.slice('--conversation='.length));

      if (match) {
        return match[0];
      }
    }
  }

  return null;
}

/**
 * Resolves an Antigravity (`agy`) root conversation transcript across dual roots:
 *   1. Open `presence/<uuid>.lock` via `lsof` (stays on root even while subagent DBs are open)
 *   2. Argv `--conversation <uuid>` / `--conversation=<uuid>`
 *   3. Open `conversations/<uuid>.db` (preferring `parent_conversation_id == ''` in summaries DB)
 *   4. Fallback by `cwd` matching `conversation_summaries.workspace_uris`
 */
export function resolveAntigravityTranscript(
  homeDir: string,
  processInfo: ProcessInfo | null | undefined,
  cwdFallback?: string | null,
  opts?: ProcessProbeOptions
): ResolvedTranscriptRef | null {
  const roots = discoverAntigravityRoots(homeDir);

  if (roots.length === 0) {
    return null;
  }

  const pids = collectProcessPids(processInfo);

  if (pids.length > 0) {
    primeOpenFiles(pids, opts);

    // 1. presence/<uuid>.lock
    for (const pid of pids) {
      for (const line of getOpenFilesForPid(pid, opts)) {
        const lockMatch = AGY_LOCK_RE.exec(line);

        if (lockMatch) {
          const lockRoot = lockMatch[1]!;
          const convId = lockMatch[2]!;
          const found = findAgyTranscriptPath(roots, convId, lockRoot);

          if (found) {
            return buildResolvedAgy(
              homeDir,
              found.rootDir,
              found.sessionFile,
              convId,
              queryAgySummary(found.rootDir, convId)
            );
          }
        }
      }
    }

    // 2. argv --conversation <uuid>
    for (const pid of pids) {
      const argv = getProcessArgv(pid, processInfo, opts);
      const convId = extractArgvConversationId(argv);

      if (convId) {
        const found = findAgyTranscriptPath(roots, convId);

        if (found) {
          return buildResolvedAgy(
            homeDir,
            found.rootDir,
            found.sessionFile,
            convId,
            queryAgySummary(found.rootDir, convId)
          );
        }
      }
    }

    // 3. open conversations/<uuid>.db (prefer root where parent_conversation_id == '')
    const dbCandidates: Array<{ rootHint: string; convId: string }> = [];
    const seenConv = new Set<string>();

    for (const pid of pids) {
      for (const line of getOpenFilesForPid(pid, opts)) {
        const dbMatch = AGY_DB_RE.exec(line);

        if (dbMatch) {
          const convId = dbMatch[2]!;

          if (!seenConv.has(convId)) {
            seenConv.add(convId);
            dbCandidates.push({ rootHint: dbMatch[1]!, convId });
          }
        }
      }
    }

    if (dbCandidates.length > 0) {
      // First pass: strict root conversations (empty/null parent_conversation_id).
      for (const cand of dbCandidates) {
        const found = findAgyTranscriptPath(roots, cand.convId, cand.rootHint);

        if (!found) {
          continue;
        }

        const summary = queryAgySummary(found.rootDir, cand.convId);

        if (summary && (!summary.parent_conversation_id || summary.parent_conversation_id === '')) {
          return buildResolvedAgy(homeDir, found.rootDir, found.sessionFile, cand.convId, summary);
        }
      }

      // Second pass: walk up parent_conversation_id if only a child db was open.
      for (const cand of dbCandidates) {
        const rootDir = existsSync(cand.rootHint) ? cand.rootHint : roots[0]!;
        let cur = cand.convId;
        const visited = new Set<string>();

        for (let depth = 0; depth < 8 && !visited.has(cur); depth += 1) {
          visited.add(cur);
          const summary = queryAgySummary(rootDir, cur);

          if (!summary?.parent_conversation_id) {
            break;
          }

          cur = summary.parent_conversation_id;
        }

        const found = findAgyTranscriptPath(roots, cur, cand.rootHint);

        if (found) {
          return buildResolvedAgy(
            homeDir,
            found.rootDir,
            found.sessionFile,
            cur,
            queryAgySummary(found.rootDir, cur)
          );
        }
      }
    }
  }

  // 4. Fallback: match cwd against conversation_summaries.workspace_uris (newest root).
  const targetCwd = normalizeWorkspacePath(processInfo?.foreground?.cwd ?? cwdFallback ?? '');

  if (!targetCwd) {
    return null;
  }

  let best: {
    mtimeKey: string | number;
    resolved: ResolvedTranscriptRef;
  } | null = null;

  for (const rootDir of roots) {
    const dbPath = join(rootDir, 'conversation_summaries.db');

    if (!existsSync(dbPath)) {
      continue;
    }

    let db: Database | null = null;

    try {
      db = new Database(dbPath, { readonly: true });
      const rows = db
        .query(
          `SELECT conversation_id, title, workspace_uris, parent_conversation_id, last_modified_time
           FROM conversation_summaries
           WHERE parent_conversation_id IS NULL OR parent_conversation_id = ''
           ORDER BY last_modified_time DESC
           LIMIT 200`
        )
        .all() as AgySummaryRow[];

      for (const row of rows) {
        const workspaces = parseWorkspaceUris(row.workspace_uris);

        if (!workspaces.includes(targetCwd)) {
          continue;
        }

        const found = findAgyTranscriptPath([rootDir], row.conversation_id);

        if (!found) {
          continue;
        }

        const resolved = buildResolvedAgy(
          homeDir,
          found.rootDir,
          found.sessionFile,
          row.conversation_id,
          row
        );
        const key = row.last_modified_time ?? 0;

        if (!best || String(key).localeCompare(String(best.mtimeKey)) > 0) {
          best = { mtimeKey: key, resolved };
        }

        break;
      }
    } catch {
      // Ignore unreadable or schema-mismatched summaries DB.
    } finally {
      db?.close();
    }
  }

  return best?.resolved ?? null;
}

/**
 * Antigravity serializes each tool argument value as a JSON literal string in `transcript.jsonl`.
 * Decodes per-key via `JSON.parse` with raw-string fallback.
 */
export function decodeAgyToolArgs(raw: unknown): Record<string, unknown> {
  if (!raw || typeof raw !== 'object' || Array.isArray(raw)) {
    return {};
  }

  const out: Record<string, unknown> = {};

  for (const [key, value] of Object.entries(raw as Record<string, unknown>)) {
    if (typeof value !== 'string') {
      out[key] = value;
      continue;
    }

    try {
      out[key] = JSON.parse(value);
    } catch {
      out[key] = value;
    }
  }

  return out;
}

/**
 * Normalizes an Antigravity `media[].uri`:
 * - Strips `file://` (including `file://localhost`) and URL-decodes percent escapes
 * - Accepts bare absolute paths (`/Users/...`)
 * - Rejects relative paths, http(s), data URIs, and NUL bytes
 */
export function normalizeAgyMediaUri(uri: string): string | null {
  if (typeof uri !== 'string' || uri.length === 0 || uri.includes('\0')) {
    return null;
  }

  const trimmed = uri.trim();

  if (trimmed.startsWith('file://')) {
    try {
      const decoded = fileURLToPath(trimmed);

      return decoded.startsWith('/') && !decoded.includes('\0') ? decoded : null;
    } catch {
      try {
        const stripped = trimmed.replace(/^file:\/\/(?:localhost)?/i, '');
        const decoded = decodeURIComponent(stripped);

        return decoded.startsWith('/') && !decoded.includes('\0') ? decoded : null;
      } catch {
        return null;
      }
    }
  }

  if (trimmed.startsWith('/')) {
    return trimmed;
  }

  return null;
}

/**
 * Filters and converts Antigravity `row.media[]` items into kind-3 `ImageAttachment` descriptors.
 * Strictly requires `mime_type.startsWith('image/')`, excludes SVG and audio files (`.wav`/`.mp3`).
 */
export function buildAgyMediaAttachments(
  rawMedia: unknown,
  blockId: string,
  origin: 'user' | 'tool' | 'system',
  toolCallId: string | null,
  mediaService?: MediaService | null
): ImageAttachment[] {
  if (!Array.isArray(rawMedia) || rawMedia.length === 0) {
    return [];
  }

  const attachments: ImageAttachment[] = [];

  for (const entry of rawMedia) {
    if (!entry || typeof entry !== 'object') {
      continue;
    }

    const item = entry as Record<string, unknown>;
    const mimeRaw = typeof item.mime_type === 'string' ? item.mime_type : '';
    const uriRaw = typeof item.uri === 'string' ? item.uri : '';

    if (!mimeRaw.toLowerCase().startsWith('image/') || !isAllowedDeclaredImageMime(mimeRaw)) {
      continue;
    }

    const absPath = normalizeAgyMediaUri(uriRaw);

    if (!absPath) {
      continue;
    }

    const ext = extname(absPath).toLowerCase();

    if (AUDIO_EXTENSIONS.has(ext) || ext === '.svg' || ext === '.svgz') {
      continue;
    }

    const mimeType = normalizeDeclaredImageMime(mimeRaw);

    if (!mimeType) {
      continue;
    }

    let byteSize: number | null = null;

    if (existsSync(absPath)) {
      try {
        const st = statSync(absPath);

        if (!st.isFile()) {
          continue;
        }

        byteSize = st.size;
      } catch {
        continue;
      }
    } else if (mediaService) {
      // Do not mint tokens for missing files on disk.
      continue;
    }

    let mediaId = '';
    let url = '';

    if (mediaService) {
      const minted = mediaService.mintMediaId(blockId, 3, absPath, 0, byteSize ?? 0, 0);

      if (!minted) {
        continue;
      }

      mediaId = minted;
      url = mediaService.buildMediaUrl(blockId, minted);
    }

    attachments.push({
      mediaId,
      url,
      mimeType,
      byteSize,
      width: null,
      height: null,
      label: basename(absPath),
      origin,
      toolCallId,
    });
  }

  return attachments;
}

export function parseAgyUserStep(content: string): { text: string } {
  const raw = String(content ?? '');
  const body = USER_REQUEST_RE.exec(raw)?.[1] ?? raw;
  const talker = TALKER_CONTEXT_RE.exec(body);

  if (talker) {
    const utterances = [...talker[1]!.matchAll(TALKER_USER_LINE_RE)].map((m) => m[1]!.trim());
    const lastSpoken = utterances.filter(Boolean).pop() ?? '';
    const remainder = body.replace(VOICE_INSTRUCTIONS_RE, '').replace(TALKER_CONTEXT_RE, '').trim();
    const cleanedTalker = talker[1]!
      .split('\n')
      .map((line) => line.replace(/^\[[^\]]+\]\s*/, '').trim())
      .filter(Boolean)
      .join('\n');

    return { text: remainder || lastSpoken || cleanedTalker };
  }

  return { text: body.replace(VOICE_INSTRUCTIONS_RE, '').trim() };
}

export function parseAgySystemStep(
  content: string
): { kind: 'notice' | 'done' | 'report'; sender: string; text: string } | null {
  const block = SYSTEM_BLOCK_RE.exec(String(content ?? ''))?.[1] ?? String(content ?? '');
  const match = SYSTEM_MSG_RE.exec(block.trim());

  if (!match) {
    const trimmed = block.trim();

    return trimmed ? { kind: 'notice', sender: 'system', text: trimmed } : null;
  }

  const sender = match[1]!;
  const body = match[2]!.trim();
  const firstLine =
    body
      .split('\n')
      .find((l) => l.trim())
      ?.trim() ?? '';

  if (sender === 'system') {
    return { kind: 'notice', sender, text: firstLine || body };
  }

  if (sender.includes('/task-')) {
    const taskName = sender.split('/').pop() ?? sender;

    return {
      kind: 'done',
      sender,
      text: firstLine ? `${taskName}: ${firstLine}` : `${taskName} finished`,
    };
  }

  const shortSender = sender.slice(0, 8);

  return {
    kind: 'report',
    sender,
    text: firstLine
      ? `subagent ${shortSender}: ${firstLine}`
      : `subagent ${shortSender} reported back`,
  };
}

export interface ParsedAgyGenericCommand {
  status: 'running' | 'ok' | 'error' | 'interrupted';
  blocked: boolean;
  background: boolean;
  exitCode: number | null;
  durationMs: number | null;
  output: string;
}

export function parseAgyGenericCommand(row: Record<string, unknown>): ParsedAgyGenericCommand {
  const content = typeof row.content === 'string' ? row.content : '';
  const errorText = typeof row.error === 'string' ? row.error : '';
  const rowStatus = typeof row.status === 'string' ? row.status : '';

  const createdMs = Date.parse(CREATED_AT_RE.exec(content)?.[1] ?? '') || 0;
  const completedMs = Date.parse(COMPLETED_AT_RE.exec(content)?.[1] ?? '') || 0;
  const durationMs = createdMs && completedMs ? Math.max(0, completedMs - createdMs) : null;
  const bgTask = BG_TASK_RE.exec(content)?.[1] ?? '';

  if (rowStatus === 'RUNNING' || bgTask.length > 0) {
    const logOut = LOG_OUTPUT_RE.exec(content)?.[1] ?? '';

    return {
      status: 'running',
      blocked: false,
      background: true,
      exitCode: null,
      durationMs: null,
      output: logOut.replace(/\r\n/g, '\n').trimEnd(),
    };
  }

  const exitMatch = EXIT_CODE_RE.exec(content);
  const parsedExit = exitMatch ? Number(exitMatch[1]) : null;

  if (rowStatus === 'ERROR' || errorText.length > 0) {
    const combined = `${errorText}\n${content}`;

    if (DENIED_RE.test(combined)) {
      return {
        status: 'error',
        blocked: true,
        background: false,
        exitCode: parsedExit,
        durationMs,
        output: (errorText || content).replace(/\r\n/g, '\n').trimEnd(),
      };
    }

    if (INTERRUPTED_RE.test(combined)) {
      return {
        status: 'interrupted',
        blocked: false,
        background: false,
        exitCode: parsedExit,
        durationMs,
        output: (errorText || content).replace(/\r\n/g, '\n').trimEnd(),
      };
    }

    return {
      status: 'error',
      blocked: false,
      background: false,
      exitCode: parsedExit,
      durationMs,
      output: (errorText || COMMAND_OUTPUT_RE.exec(content)?.[1] || content)
        .replace(/\r\n/g, '\n')
        .trimEnd(),
    };
  }

  const cmdOut = COMMAND_OUTPUT_RE.exec(content)?.[1] ?? content;

  if (parsedExit !== null) {
    return {
      status: parsedExit === 0 ? 'ok' : 'error',
      blocked: false,
      background: false,
      exitCode: parsedExit,
      durationMs,
      output: cmdOut.replace(/\r\n/g, '\n').trimEnd(),
    };
  }

  return {
    status: 'ok',
    blocked: false,
    background: false,
    exitCode: null,
    durationMs,
    output: cmdOut.replace(/\r\n/g, '\n').trimEnd(),
  };
}

export function summarizeAgyToolCall(name: string, decodedArgs: Record<string, unknown>): string {
  const str = (key: string): string =>
    typeof decodedArgs[key] === 'string' ? (decodedArgs[key] as string) : '';

  const cmd = str('CommandLine') || str('command');

  if (cmd) {
    return redactSecrets(cmd.replace(/\s+/g, ' ').trim().slice(0, 120));
  }

  const summary = str('toolSummary');

  if (summary) {
    return redactSecrets(summary.slice(0, 120));
  }

  const filePath =
    str('Path') || str('TargetFile') || str('AbsolutePath') || str('File') || str('path');

  if (filePath) {
    return filePath;
  }

  const query = str('query') || str('Query') || str('Pattern');

  if (query) {
    return redactSecrets(query.slice(0, 100));
  }

  const brief = str('name') || str('Role') || str('brief') || str('Description');

  if (brief) {
    return redactSecrets(brief.replace(/\s+/g, ' ').trim().slice(0, 100));
  }

  return name;
}

function toIsoTs(value: unknown): string {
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

export interface ParseAgyOptions {
  mediaService?: MediaService | null;
  filePath?: string;
}

/**
 * Parses Antigravity `brain/<uuid>/.system_generated/logs/transcript.jsonl` into normalized turns.
 */
export function parseAntigravityJsonl(
  content: string,
  blockId: string,
  opts?: ParseAgyOptions
): ExtendedTranscriptTurn[] {
  const turns: ExtendedTranscriptTurn[] = [];
  const pendingTools: Array<{ turn: ExtendedTranscriptTurn; tool: ExtendedTranscriptToolCall }> =
    [];
  let seq = 0;
  let byteOffset = 0;

  const rawLines = content.split('\n');

  for (let li = 0; li < rawLines.length; li += 1) {
    const line = rawLines[li]!;
    const lineByteLen = Buffer.byteLength(line, 'utf8');
    const currentOffset = byteOffset;

    byteOffset += lineByteLen + (li < rawLines.length - 1 ? 1 : 0);

    const trimmed = line.trim();

    if (!trimmed) {
      continue;
    }

    let row: Record<string, unknown>;

    try {
      row = JSON.parse(trimmed) as Record<string, unknown>;
    } catch {
      continue;
    }

    const rowType = typeof row.type === 'string' ? row.type : '';
    const timestamp = toIsoTs(row.created_at);
    const stepIdx = typeof row.step_index === 'number' ? row.step_index : seq + 1;
    const hasTruncatedFields =
      Array.isArray(row.truncated_fields) && row.truncated_fields.length > 0;

    if (rowType !== 'GENERIC' && pendingTools.length > 0) {
      pendingTools.length = 0;
    }

    if (rowType === 'USER_INPUT') {
      const parsed = parseAgyUserStep(typeof row.content === 'string' ? row.content : '');
      const redacted = redactSecrets(parsed.text);
      const capped = truncateUtf8Bytes(redacted, MAX_TURN_TEXT_BYTES);
      const images = buildAgyMediaAttachments(row.media, blockId, 'user', null, opts?.mediaService);

      if (!capped.text && images.length === 0) {
        continue;
      }

      seq += 1;
      const turn: ExtendedTranscriptTurn = {
        turnId: `turn:agy-${stepIdx}`,
        blockId,
        role: 'user',
        text: capped.text,
        timestamp,
        streaming: false,
        model: null,
        tools: [],
        durationMs: null,
      };

      if (images.length > 0) {
        turn.images = images;
      }

      if (capped.truncated || hasTruncatedFields) {
        turn.truncated = true;

        if (capped.truncated && opts?.mediaService && opts.filePath) {
          const id = opts.mediaService.mintMediaId(
            blockId,
            4,
            opts.filePath,
            currentOffset,
            lineByteLen,
            0
          );

          if (id) {
            turn.textMediaId = id;
          }
        }
      }

      turns.push(turn);
      continue;
    }

    if (rowType === 'PLANNER_RESPONSE') {
      const rawText = typeof row.content === 'string' ? row.content.trim() : '';
      const redacted = redactSecrets(rawText);
      const capped = truncateUtf8Bytes(redacted, MAX_TURN_TEXT_BYTES);
      const model = typeof row.model === 'string' ? row.model : null;
      const rawCalls = Array.isArray(row.tool_calls) ? row.tool_calls : [];
      const tools: ExtendedTranscriptToolCall[] = [];
      const handoffs: string[] = [];

      for (let i = 0; i < rawCalls.length; i += 1) {
        const rawCall = rawCalls[i];

        if (!rawCall || typeof rawCall !== 'object') {
          continue;
        }

        const tc = rawCall as Record<string, unknown>;
        const name = typeof tc.name === 'string' ? tc.name : 'tool';
        const args = decodeAgyToolArgs(tc.args);
        const toolId = `agy-${stepIdx}-${i}`;
        const tool: ExtendedTranscriptToolCall = {
          toolId,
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

      if (!capped.text && tools.length === 0) {
        continue;
      }

      seq += 1;
      const turn: ExtendedTranscriptTurn = {
        turnId: `turn:agy-${stepIdx}`,
        blockId,
        role: 'assistant',
        text: capped.text,
        timestamp,
        streaming: row.status === 'RUNNING',
        model,
        tools,
        durationMs: null,
      };

      if (handoffs.length > 0) {
        turn.handoffs = handoffs;
      }

      if (capped.truncated || hasTruncatedFields) {
        turn.truncated = true;

        if (capped.truncated && opts?.mediaService && opts.filePath) {
          const id = opts.mediaService.mintMediaId(
            blockId,
            4,
            opts.filePath,
            currentOffset,
            lineByteLen,
            0
          );

          if (id) {
            turn.textMediaId = id;
          }
        }
      }

      turns.push(turn);

      for (const tool of tools) {
        pendingTools.push({ turn, tool });
      }

      continue;
    }

    if (rowType === 'GENERIC') {
      const next = pendingTools.shift();
      const settled = parseAgyGenericCommand(row);
      const rawOut = redactSecrets(settled.output);
      const cappedOut = truncateUtf8Bytes(rawOut, MAX_TOOL_OUTPUT_BYTES);
      const images = buildAgyMediaAttachments(
        row.media,
        blockId,
        'tool',
        next?.tool.toolId ?? null,
        opts?.mediaService
      );

      if (next) {
        const { turn, tool } = next;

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

        if (cappedOut.truncated && opts?.mediaService && opts.filePath) {
          const mediaId = opts.mediaService.mintMediaId(
            blockId,
            4,
            opts.filePath,
            currentOffset,
            lineByteLen,
            1
          );

          if (mediaId) {
            tool.outputMediaId = mediaId;
          }

          turn.truncated = true;
        } else if (hasTruncatedFields) {
          turn.truncated = true;
        }

        if (images.length > 0) {
          tool.images = [...(tool.images ?? []), ...images];
        }
      } else if (images.length > 0) {
        seq += 1;
        turns.push({
          turnId: `turn:agy-${stepIdx}`,
          blockId,
          role: 'system',
          text: '',
          timestamp,
          streaming: false,
          model: null,
          tools: [],
          durationMs: null,
          images,
        });
      }

      continue;
    }

    if (rowType === 'SYSTEM_MESSAGE') {
      const parsed = parseAgySystemStep(typeof row.content === 'string' ? row.content : '');
      const images = buildAgyMediaAttachments(
        row.media,
        blockId,
        'system',
        null,
        opts?.mediaService
      );

      if (!parsed && images.length === 0) {
        continue;
      }

      const redacted = redactSecrets(parsed?.text ?? '');
      const capped = truncateUtf8Bytes(redacted, MAX_TURN_TEXT_BYTES);

      seq += 1;
      const turn: ExtendedTranscriptTurn = {
        turnId: `turn:agy-${stepIdx}`,
        blockId,
        role: 'system',
        text: capped.text,
        timestamp,
        streaming: false,
        model: null,
        tools: [],
        durationMs: null,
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

      turns.push(turn);
      continue;
    }

    if (rowType === 'ERROR_MESSAGE') {
      const errText =
        (typeof row.error === 'string' && row.error) ||
        (typeof row.content === 'string' && row.content) ||
        '';

      if (!errText.trim()) {
        continue;
      }

      const capped = truncateUtf8Bytes(redactSecrets(errText.trim()), MAX_TURN_TEXT_BYTES);

      seq += 1;
      turns.push({
        turnId: `turn:agy-${stepIdx}`,
        blockId,
        role: 'system',
        text: capped.text,
        timestamp,
        streaming: false,
        model: null,
        tools: [],
        durationMs: null,
        ...(capped.truncated ? { truncated: true } : {}),
      });
      continue;
    }

    if (rowType === 'CHECKPOINT') {
      const text = typeof row.content === 'string' ? row.content.trim() : '';

      if (!text) {
        continue;
      }

      const capped = truncateUtf8Bytes(redactSecrets(text), MAX_TURN_TEXT_BYTES);

      seq += 1;
      turns.push({
        turnId: `turn:agy-${stepIdx}`,
        blockId,
        role: 'system',
        text: capped.text,
        timestamp,
        streaming: false,
        model: null,
        tools: [],
        durationMs: null,
        ...(capped.truncated ? { truncated: true } : {}),
      });
    }
  }

  return turns;
}
