// Multi-profile Claude (~/.claude*/sessions/<pid>.json + parkedJobId), Codex (lock -> argv ->
// rollout + read-only state_5.sqlite + bounded 64 KiB header read), and dual-root Antigravity
// transcript resolver, parser, incremental byte-offset tailer, and bounded cross-session search.

import { Database } from 'bun:sqlite';
import {
  closeSync,
  existsSync,
  openSync,
  readdirSync,
  readFileSync,
  readSync,
  realpathSync,
  statSync,
  watch,
  type FSWatcher,
} from 'node:fs';
import { open } from 'node:fs/promises';
import { basename, join } from 'node:path';
import type { AgentKind, ProcessInfo, TranscriptSearchHit, TranscriptTurn } from './types.ts';
import { redactSecrets } from './types.ts';
import type {
  ExtendedTranscriptPage,
  ExtendedTranscriptToolCall,
  ExtendedTranscriptTurn,
  ImageAttachment,
  ResolvedTranscriptRef,
} from './types-lens.ts';
import { LensError } from './types-lens.ts';
import {
  estimateBase64DecodedBytes,
  isAllowedDeclaredImageMime,
  type MediaService,
  normalizeDeclaredImageMime,
} from './media.ts';
import {
  CLAUDE_IGNORED_TYPES,
  CLAUDE_INJECTED_USER_PREFIXES,
  claudeThinkingFields,
  CODEX_INJECTED_USER_PREFIXES,
  isInjectedText,
  mergeClaudeThinking,
  readClaudeRowThinking,
  REFUSED_RE,
  summarizeToolInput,
  toIsoTimestamp,
  TranscriptIndexRegistry,
  type ClaudeThinking,
} from './transcript-index.ts';
import {
  collectProcessPids,
  getOpenFilesForPid,
  getProcessArgv,
  MAX_TOOL_OUTPUT_BYTES,
  MAX_TURN_TEXT_BYTES,
  parseAntigravityJsonl,
  primeOpenFiles,
  type ProcessProbeOptions,
  resolveAntigravityTranscript,
  truncateUtf8Bytes,
} from './transcripts-agy.ts';

export const DEFAULT_SEARCH_MAX_HITS = 200;
export const DEFAULT_SEARCH_MAX_BYTES = 8 * 1024 * 1024 * 1024; // 8 GiB
export const DEFAULT_SEARCH_MAX_MS = 25_000; // 25 s
export const MAX_FIRST_LINE_BYTES = 64 * 1024; // 64 KiB bounded rollout header read

const UUID_RE = /[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/i;
const SAFE_JOB_ID_RE = /^[A-Za-z0-9_.-]{1,128}$/;
const CODEX_LOCK_RE = /^n.*\/thread-writer-locks\/([0-9a-f-]{36})\.lock$/i;
const CODEX_ROLLOUT_OPEN_RE = /^n.*\/sessions\/.*rollout-.*-([0-9a-f-]{36})\.jsonl$/i;
const DATA_URI_HEAD_RE = /^data:([^;,]+);base64,/i;
const CLAUDE_EXIT_CODE_RE = /^(?:Error:\s*)?Exit code (-?\d+)$/m;
const CODEX_EXIT_CODE_RE = /Process exited with code (-?\d+)/;
const CODEX_WALL_TIME_RE = /^Wall time (\d+(?:\.\d+)?) seconds$/m;

const defaultIndexRegistry = new TranscriptIndexRegistry();

export type ResolvedTranscript = ResolvedTranscriptRef;

export interface ReadTranscriptPageOptions {
  before?: string | null;
  limit?: number;
  mediaService?: MediaService | null;
  indexes?: TranscriptIndexRegistry;
  maxPageReadBytes?: number;
}

export interface WatchTranscriptOptions {
  mediaService?: MediaService | null;
  indexes?: TranscriptIndexRegistry;
  pollIntervalMs?: number;
}

export interface DedupedClaudeProjectsDir {
  profileDir: string;
  projectsDir: string;
  realProjectsDir: string;
}

export function encodeClaudeProjectDir(cwd: string): string {
  return cwd.replace(/[^A-Za-z0-9]/g, '-');
}

export function formatDisplayPath(absPath: string, homeDir: string): string {
  if (absPath === homeDir) {
    return '~';
  }

  if (absPath.startsWith(`${homeDir}/`)) {
    return `~/${absPath.slice(homeDir.length + 1)}`;
  }

  return absPath;
}

/**
 * Discovers all Claude profile directories matching `<homeDir>/.claude*`
 * (including `~/.claude`, `~/.claude-work`, etc.).
 */
export function discoverClaudeProfileDirs(homeDir: string): string[] {
  if (!existsSync(homeDir)) {
    return [];
  }

  try {
    const entries = readdirSync(homeDir, { withFileTypes: true });
    const dirs: string[] = [];

    for (const entry of entries) {
      if (!entry.name.startsWith('.claude')) {
        continue;
      }

      if (entry.isDirectory() || entry.isSymbolicLink()) {
        const full = join(homeDir, entry.name);

        try {
          if (statSync(full).isDirectory()) {
            dirs.push(full);
          }
        } catch {
          // Ignore broken symlinks.
        }
      }
    }

    dirs.sort((a, b) => {
      if (basename(a) === '.claude') {
        return -1;
      }

      if (basename(b) === '.claude') {
        return 1;
      }

      return a.localeCompare(b);
    });

    return dirs;
  } catch {
    return [];
  }
}

/**
 * Deduplicates `<profile>/projects` directories by `realpath` so symlinked profiles
 * (e.g. `~/.claude-work/projects -> ~/.claude/projects`) are scanned only once.
 */
export function dedupeClaudeProjectDirs(
  profileDirs: readonly string[]
): DedupedClaudeProjectsDir[] {
  const result: DedupedClaudeProjectsDir[] = [];
  const seen = new Set<string>();

  for (const profileDir of profileDirs) {
    const projectsDir = join(profileDir, 'projects');

    if (!existsSync(projectsDir)) {
      continue;
    }

    try {
      const realProjectsDir = realpathSync(projectsDir);

      if (seen.has(realProjectsDir)) {
        continue;
      }

      if (statSync(realProjectsDir).isDirectory()) {
        seen.add(realProjectsDir);
        result.push({ profileDir, projectsDir, realProjectsDir });
      }
    } catch {
      // Ignore broken or unreadable symlinks.
    }
  }

  return result;
}

/**
 * Discovers Codex home directories (`~/.codex`, `~/.codex-api`, etc.) deduplicated by `realpath`.
 */
export function discoverCodexHomeDirs(homeDir: string): string[] {
  if (!existsSync(homeDir)) {
    return [];
  }

  const dirs: string[] = [];
  const seenReal = new Set<string>();

  try {
    const entries = readdirSync(homeDir, { withFileTypes: true });
    const names = entries
      .filter((e) => e.name === '.codex' || e.name.startsWith('.codex-'))
      .map((e) => e.name)
      .sort((a, b) => {
        if (a === '.codex') {
          return -1;
        }

        if (b === '.codex') {
          return 1;
        }

        return a.localeCompare(b);
      });

    for (const name of names) {
      const full = join(homeDir, name);

      try {
        const rp = realpathSync(full);

        if (seenReal.has(rp)) {
          continue;
        }

        if (statSync(rp).isDirectory()) {
          seenReal.add(rp);
          dirs.push(full);
        }
      } catch {
        // Ignore broken symlinks.
      }
    }
  } catch {
    return [];
  }

  return dirs;
}

interface ClaudePidSessionFile {
  pid?: number;
  sessionId?: string;
  session_id?: string;
  cwd?: string;
  name?: string;
  startedAt?: string | number;
  transcriptPath?: string;
  transcript_path?: string;
  parkedJobId?: string;
}

function readClaudeCustomTitle(sessionFile: string): string | null {
  const titlePath = join(sessionFile.replace(/\.jsonl$/, ''), 'custom-title.json');

  if (!existsSync(titlePath)) {
    return null;
  }

  try {
    const parsed = JSON.parse(readFileSync(titlePath, 'utf8')) as { customTitle?: unknown };

    return typeof parsed.customTitle === 'string' && parsed.customTitle.trim()
      ? parsed.customTitle.trim()
      : null;
  } catch {
    return null;
  }
}

function findClaudeJsonlInProjectsDir(
  projectsDir: string,
  sessionId: string,
  cwd: string | null
): string | null {
  if (cwd) {
    const direct = join(projectsDir, encodeClaudeProjectDir(cwd), `${sessionId}.jsonl`);

    if (existsSync(direct)) {
      return direct;
    }
  }

  try {
    for (const entry of readdirSync(projectsDir, { withFileTypes: true })) {
      if (!entry.isDirectory()) {
        continue;
      }

      const candidate = join(projectsDir, entry.name, `${sessionId}.jsonl`);

      if (existsSync(candidate)) {
        return candidate;
      }
    }
  } catch {
    // Ignore unreadable project folders.
  }

  return null;
}

function findClaudeJsonlForSession(
  primaryProfileDir: string,
  allProfileDirs: readonly string[],
  sessionId: string,
  cwd: string | null
): string | null {
  const ordered = [primaryProfileDir, ...allProfileDirs.filter((d) => d !== primaryProfileDir)];
  const uniqueProjects = dedupeClaudeProjectDirs(ordered);

  for (const entry of uniqueProjects) {
    const found = findClaudeJsonlInProjectsDir(entry.projectsDir, sessionId, cwd);

    if (found) {
      return found;
    }
  }

  return null;
}

function followClaudeParkedJob(
  profileDir: string,
  meta: ClaudePidSessionFile
): ClaudePidSessionFile {
  const jobId = meta.parkedJobId;

  if (typeof jobId !== 'string' || !SAFE_JOB_ID_RE.test(jobId) || jobId.includes('..')) {
    return meta;
  }

  const jobStatePath = join(profileDir, 'jobs', jobId, 'state.json');

  if (!existsSync(jobStatePath)) {
    return meta;
  }

  try {
    const job = JSON.parse(readFileSync(jobStatePath, 'utf8')) as ClaudePidSessionFile;
    const jobSessionId = job.sessionId ?? job.session_id;
    const jobTranscript = job.transcriptPath ?? job.transcript_path;

    if (jobSessionId || jobTranscript) {
      return {
        ...meta,
        ...job,
        cwd: job.cwd ?? meta.cwd,
        name: job.name ?? meta.name,
        startedAt: job.startedAt ?? meta.startedAt,
      };
    }
  } catch {
    // Fall back to outer PID session metadata if job state is unreadable.
  }

  return meta;
}

/**
 * Resolves a live Claude session JSONL across ALL `~/.claude*` profile directories
 * by checking `sessions/<pid>.json` (following `parkedJobId` -> `jobs/<id>/state.json`
 * indirection and deduplicating symlinked `projects/` by realpath).
 */
export function resolveClaudeTranscript(
  homeDir: string,
  processInfo: ProcessInfo | null | undefined,
  cwdFallback?: string | null
): ResolvedTranscript | null {
  const pids = collectProcessPids(processInfo);
  const profileDirs = discoverClaudeProfileDirs(homeDir);

  for (const pid of pids) {
    for (const profileDir of profileDirs) {
      const metaPath = join(profileDir, 'sessions', `${pid}.json`);

      if (!existsSync(metaPath)) {
        continue;
      }

      try {
        const rawMeta = JSON.parse(readFileSync(metaPath, 'utf8')) as ClaudePidSessionFile;
        const meta = followClaudeParkedJob(profileDir, rawMeta);
        const explicitPath = meta.transcriptPath ?? meta.transcript_path;
        const sessionId = meta.sessionId ?? meta.session_id ?? '';
        const sessionCwd = meta.cwd ?? processInfo?.foreground?.cwd ?? cwdFallback ?? null;
        const startedAt = meta.startedAt !== undefined ? toIsoTimestamp(meta.startedAt) : null;

        if (explicitPath && existsSync(explicitPath)) {
          return {
            source: 'claude',
            profilePath: formatDisplayPath(profileDir, homeDir),
            sessionFile: explicitPath,
            displayFile: formatDisplayPath(explicitPath, homeDir),
            sessionId: sessionId || basename(explicitPath, '.jsonl'),
            rootDir: profileDir,
            title: readClaudeCustomTitle(explicitPath) ?? meta.name ?? null,
            cwd: sessionCwd,
            startedAt,
          };
        }

        if (sessionId) {
          const found = findClaudeJsonlForSession(profileDir, profileDirs, sessionId, sessionCwd);

          if (found) {
            return {
              source: 'claude',
              profilePath: formatDisplayPath(profileDir, homeDir),
              sessionFile: found,
              displayFile: formatDisplayPath(found, homeDir),
              sessionId,
              rootDir: profileDir,
              title: readClaudeCustomTitle(found) ?? meta.name ?? null,
              cwd: sessionCwd,
              startedAt,
            };
          }
        }
      } catch {
        // Ignore malformed session metadata files.
      }
    }
  }

  return null;
}

function listCodexRolloutFiles(
  codexSessionsDir: string,
  maxFiles = 60
): Array<{ path: string; mtimeMs: number }> {
  if (!existsSync(codexSessionsDir)) {
    return [];
  }

  const found: Array<{ path: string; mtimeMs: number }> = [];

  const walk = (dir: string, depth: number) => {
    if (depth > 4) {
      return;
    }

    let entries;

    try {
      entries = readdirSync(dir, { withFileTypes: true });
    } catch {
      return;
    }

    // Sort descending so newest YYYY/MM/DD directories are inspected first.
    entries.sort((a, b) => b.name.localeCompare(a.name));

    for (const entry of entries) {
      if (found.length >= maxFiles * 2) {
        return;
      }

      const full = join(dir, entry.name);

      if (entry.isDirectory()) {
        walk(full, depth + 1);
      } else if (entry.isFile() && entry.name.endsWith('.jsonl')) {
        try {
          const st = statSync(full);

          found.push({ path: full, mtimeMs: st.mtimeMs });
        } catch {
          // Ignore raced/deleted files.
        }
      }
    }
  };

  walk(codexSessionsDir, 0);
  found.sort((a, b) => b.mtimeMs - a.mtimeMs);

  return found.slice(0, maxFiles);
}

/**
 * Bounded first-line reader using `openSync`/`readSync` — reads at most `maxBytes`
 * (default 64 KiB) from offset 0 so large rollout JSONL files are never read in full.
 */
export function readFirstLineBounded(
  filePath: string,
  maxBytes = MAX_FIRST_LINE_BYTES
): string | null {
  let fd: number;

  try {
    fd = openSync(filePath, 'r');
  } catch {
    return null;
  }

  try {
    const cap = Math.max(1, Math.min(maxBytes, 1024 * 1024));
    const buf = Buffer.allocUnsafe(cap);
    const bytesRead = readSync(fd, buf, 0, cap, 0);

    if (bytesRead <= 0) {
      return null;
    }

    const slice = buf.subarray(0, bytesRead);
    const newlineIdx = slice.indexOf(0x0a);
    const lineBuf = newlineIdx === -1 ? slice : slice.subarray(0, newlineIdx);

    return lineBuf.toString('utf8').replace(/\r$/, '');
  } catch {
    return null;
  } finally {
    closeSync(fd);
  }
}

interface CodexThreadRow {
  id: string;
  rollout_path?: string | null;
  cwd?: string | null;
  title?: string | null;
  name?: string | null;
  model?: string | null;
  created_at_ms?: number | null;
}

function queryCodexThreadById(codexDir: string, threadId: string): CodexThreadRow | null {
  const dbPath = join(codexDir, 'state_5.sqlite');

  if (!existsSync(dbPath)) {
    return null;
  }

  let db: Database | null = null;

  try {
    db = new Database(dbPath, { readonly: true });
    const row = db
      .query(
        'SELECT id, rollout_path, cwd, title, name, model, created_at_ms FROM threads WHERE id = ? LIMIT 1'
      )
      .get(threadId) as CodexThreadRow | null;

    return row ?? null;
  } catch {
    return null;
  } finally {
    db?.close();
  }
}

function queryCodexThreadsByCwd(codexDir: string, cwd: string): CodexThreadRow[] {
  const dbPath = join(codexDir, 'state_5.sqlite');

  if (!existsSync(dbPath)) {
    return [];
  }

  let db: Database | null = null;

  try {
    db = new Database(dbPath, { readonly: true });

    return db
      .query(
        'SELECT id, rollout_path, cwd, title, name, model, created_at_ms FROM threads WHERE cwd = ? ORDER BY updated_at_ms DESC LIMIT 20'
      )
      .all(cwd) as CodexThreadRow[];
  } catch {
    return [];
  } finally {
    db?.close();
  }
}

function detectCodexThreadIdFromPids(
  processInfo: ProcessInfo | null | undefined,
  opts?: ProcessProbeOptions
): string | null {
  const pids = collectProcessPids(processInfo);

  if (pids.length === 0) {
    return null;
  }

  primeOpenFiles(pids, opts);

  // 1. Check thread-writer-locks/<uuid>.lock BEFORE argv (`codex fork <parent>` names parent).
  for (const pid of pids) {
    for (const line of getOpenFilesForPid(pid, opts)) {
      const lock = CODEX_LOCK_RE.exec(line);

      if (lock) {
        return lock[1]!;
      }
    }
  }

  // 2. Check argv `resume|fork <uuid>`.
  for (const pid of pids) {
    const argv = getProcessArgv(pid, processInfo, opts);
    const verbIdx = argv.findIndex((a) => a === 'resume' || a === 'fork');

    if (verbIdx >= 0) {
      for (const arg of argv.slice(verbIdx + 1)) {
        const match = UUID_RE.exec(arg);

        if (match) {
          return match[0];
        }
      }
    }
  }

  // 3. Check open rollout file in sessions/.
  for (const pid of pids) {
    for (const line of getOpenFilesForPid(pid, opts)) {
      const rollout = CODEX_ROLLOUT_OPEN_RE.exec(line);

      if (rollout) {
        return rollout[1]!;
      }
    }
  }

  return null;
}

function resolveCodexRolloutForThreadId(
  homeDir: string,
  codexDirs: readonly string[],
  threadId: string
): ResolvedTranscript | null {
  for (const codexDir of codexDirs) {
    const row = queryCodexThreadById(codexDir, threadId);

    if (row?.rollout_path && existsSync(row.rollout_path)) {
      return {
        source: 'codex',
        profilePath: formatDisplayPath(codexDir, homeDir),
        sessionFile: row.rollout_path,
        displayFile: formatDisplayPath(row.rollout_path, homeDir),
        sessionId: row.id,
        rootDir: codexDir,
        title: row.title ?? row.name ?? null,
        cwd: row.cwd ?? null,
        model: row.model ?? null,
        startedAt: typeof row.created_at_ms === 'number' ? toIsoTimestamp(row.created_at_ms) : null,
      };
    }
  }

  // Fallback: match filename suffix `-<threadId>.jsonl`.
  const suffix = `-${threadId}.jsonl`;

  for (const codexDir of codexDirs) {
    const candidates = listCodexRolloutFiles(join(codexDir, 'sessions'), 200);
    const match = candidates.find((c) => c.path.endsWith(suffix));

    if (match) {
      return {
        source: 'codex',
        profilePath: formatDisplayPath(codexDir, homeDir),
        sessionFile: match.path,
        displayFile: formatDisplayPath(match.path, homeDir),
        sessionId: threadId,
        rootDir: codexDir,
      };
    }
  }

  return null;
}

/**
 * Resolves a Codex rollout JSONL:
 *   1. If `processInfo` has PIDs: `thread-writer-locks/<uuid>.lock` -> argv `resume|fork <uuid>`
 *      -> open rollout file -> lookup in read-only `state_5.sqlite` `threads` (or filename scan).
 *   2. Fallback by `cwd`: read-only `state_5.sqlite` lookup, then descending rollout scan using
 *      a bounded 64 KiB first-line reader.
 */
export function resolveCodexTranscript(
  homeDir: string,
  cwd: string | null | undefined,
  processInfo?: ProcessInfo | null,
  opts?: ProcessProbeOptions
): ResolvedTranscript | null {
  const codexDirs = discoverCodexHomeDirs(homeDir);

  if (codexDirs.length === 0) {
    return null;
  }

  const threadId = detectCodexThreadIdFromPids(processInfo, opts);

  if (threadId) {
    const exact = resolveCodexRolloutForThreadId(homeDir, codexDirs, threadId);

    if (exact) {
      return exact;
    }
  }

  const effectiveCwd = cwd ?? processInfo?.foreground?.cwd ?? null;

  if (!effectiveCwd) {
    return null;
  }

  // Try read-only SQLite threads index before walking filesystem rollouts.
  for (const codexDir of codexDirs) {
    for (const row of queryCodexThreadsByCwd(codexDir, effectiveCwd)) {
      if (row.rollout_path && existsSync(row.rollout_path)) {
        return {
          source: 'codex',
          profilePath: formatDisplayPath(codexDir, homeDir),
          sessionFile: row.rollout_path,
          displayFile: formatDisplayPath(row.rollout_path, homeDir),
          sessionId: row.id,
          rootDir: codexDir,
          title: row.title ?? row.name ?? null,
          cwd: row.cwd ?? effectiveCwd,
          model: row.model ?? null,
          startedAt:
            typeof row.created_at_ms === 'number' ? toIsoTimestamp(row.created_at_ms) : null,
        };
      }
    }
  }

  for (const codexDir of codexDirs) {
    const sessionsDir = join(codexDir, 'sessions');
    const candidates = listCodexRolloutFiles(sessionsDir, 40);

    for (const item of candidates) {
      const firstLine = readFirstLineBounded(item.path, MAX_FIRST_LINE_BYTES);

      if (!firstLine) {
        continue;
      }

      try {
        const row = JSON.parse(firstLine) as {
          type?: string;
          timestamp?: string | number;
          payload?: { id?: string; cwd?: string; thread_id?: string; model?: string };
        };

        if (row.type === 'session_meta' && row.payload?.cwd === effectiveCwd) {
          return {
            source: 'codex',
            profilePath: formatDisplayPath(codexDir, homeDir),
            sessionFile: item.path,
            displayFile: formatDisplayPath(item.path, homeDir),
            sessionId: row.payload.id ?? row.payload.thread_id ?? basename(item.path, '.jsonl'),
            rootDir: codexDir,
            cwd: effectiveCwd,
            model: row.payload.model ?? null,
            startedAt: row.timestamp !== undefined ? toIsoTimestamp(row.timestamp) : null,
          };
        }
      } catch {
        // Skip unreadable rollout header.
      }
    }
  }

  return null;
}

export function resolveTranscriptForBlock(
  homeDir: string,
  agent: AgentKind,
  processInfo: ProcessInfo | null | undefined,
  cwd: string | null | undefined,
  opts?: ProcessProbeOptions
): ResolvedTranscript | null {
  if (agent === 'claude') {
    return resolveClaudeTranscript(homeDir, processInfo, cwd);
  }

  if (agent === 'codex') {
    return resolveCodexTranscript(homeDir, processInfo?.foreground?.cwd ?? cwd, processInfo, opts);
  }

  if (agent === 'agy') {
    return resolveAntigravityTranscript(homeDir, processInfo, cwd, opts);
  }

  // Even if OSC 7501 hasn't identified the app yet, a Claude PID file gives an exact match.
  return resolveClaudeTranscript(homeDir, processInfo, cwd);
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

function readClaudeImageMetaHint(
  row: Record<string, unknown>
): { byteSize: number | null; width: number | null; height: number | null } | null {
  const tur = row.toolUseResult;

  if (!tur || typeof tur !== 'object' || Array.isArray(tur)) {
    return null;
  }

  const file = (tur as Record<string, unknown>).file;

  if (!file || typeof file !== 'object') {
    return null;
  }

  const rec = file as Record<string, unknown>;
  const dims =
    rec.dimensions && typeof rec.dimensions === 'object'
      ? (rec.dimensions as Record<string, unknown>)
      : null;

  return {
    byteSize: typeof rec.originalSize === 'number' ? rec.originalSize : null,
    width:
      typeof dims?.displayWidth === 'number'
        ? dims.displayWidth
        : typeof dims?.originalWidth === 'number'
          ? dims.originalWidth
          : null,
    height:
      typeof dims?.displayHeight === 'number'
        ? dims.displayHeight
        : typeof dims?.originalHeight === 'number'
          ? dims.originalHeight
          : null,
  };
}

export interface ParseJsonlOptions {
  mediaService?: MediaService | null;
  filePath?: string;
}

/**
 * Parses Claude Code JSONL content into normalized `ExtendedTranscriptTurn[]`.
 * Never emits raw base64, `toolUseResult.file.base64` duplicates, or `api-request-blob` rows.
 */
export function parseClaudeJsonl(
  content: string,
  blockId: string,
  opts?: ParseJsonlOptions
): ExtendedTranscriptTurn[] {
  const turns: ExtendedTranscriptTurn[] = [];
  const toolById = new Map<string, ExtendedTranscriptToolCall>();
  const toolOwnerById = new Map<string, ExtendedTranscriptTurn>();
  const toolLabelById = new Map<string, string>();
  const toolStartMsById = new Map<string, number>();
  const assistantByMessageId = new Map<string, ExtendedTranscriptTurn>();
  const thinkingByTurn = new Map<ExtendedTranscriptTurn, ClaudeThinking>();
  let seq = 0;
  let byteOffset = 0;

  const lines = content.split('\n');

  const addThinking = (turn: ExtendedTranscriptTurn, rowThinking: ClaudeThinking | null) => {
    if (!rowThinking) {
      return;
    }

    const merged = mergeClaudeThinking(thinkingByTurn.get(turn) ?? null, rowThinking);

    thinkingByTurn.set(turn, merged);
    Object.assign(turn, claudeThinkingFields(merged));
  };

  for (let li = 0; li < lines.length; li += 1) {
    const line = lines[li]!;
    const lineByteLen = Buffer.byteLength(line, 'utf8');
    const currentOffset = byteOffset;

    byteOffset += lineByteLen + (li < lines.length - 1 ? 1 : 0);

    const trimmed = line.trim();

    if (trimmed.length === 0) {
      continue;
    }

    let row: Record<string, unknown>;

    try {
      row = JSON.parse(trimmed) as Record<string, unknown>;
    } catch {
      continue;
    }

    const rowType = typeof row.type === 'string' ? row.type : '';

    if (!rowType || CLAUDE_IGNORED_TYPES.has(rowType) || row.isMeta === true) {
      continue;
    }

    const timestamp = toIsoTimestamp(row.timestamp);
    const tsMs = Date.parse(timestamp) || 0;
    const uuid = typeof row.uuid === 'string' ? row.uuid : null;
    const message = (row.message && typeof row.message === 'object' ? row.message : null) as Record<
      string,
      unknown
    > | null;

    if (rowType === 'user') {
      const msgContent = message?.content ?? row.content;

      if (typeof msgContent === 'string') {
        if (isInjectedText(msgContent, CLAUDE_INJECTED_USER_PREFIXES) || !msgContent.trim()) {
          continue;
        }

        const capped = truncateUtf8Bytes(redactSecrets(msgContent.trim()), MAX_TURN_TEXT_BYTES);

        seq += 1;
        const turn: ExtendedTranscriptTurn = {
          turnId: uuid ? `turn:${uuid}` : `turn:claude-${seq}`,
          blockId,
          role: 'user',
          text: capped.text,
          timestamp,
          streaming: false,
          model: null,
          tools: [],
          durationMs: null,
        };

        if (capped.truncated) {
          turn.truncated = true;

          if (opts?.mediaService && opts.filePath) {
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

      if (Array.isArray(msgContent)) {
        const textParts: string[] = [];
        const userImages: ImageAttachment[] = [];
        const turObj =
          row.toolUseResult &&
          typeof row.toolUseResult === 'object' &&
          !Array.isArray(row.toolUseResult)
            ? (row.toolUseResult as Record<string, unknown>)
            : null;
        const metaHint = readClaudeImageMetaHint(row);
        let imgOrdinal = 0;
        let resultOrdinal = 0;

        for (const item of msgContent) {
          if (!item || typeof item !== 'object') {
            continue;
          }

          const part = item as Record<string, unknown>;

          if (part.type === 'tool_result' && typeof part.tool_use_id === 'string') {
            const curResOrd = resultOrdinal;

            resultOrdinal += 1;
            const existing = toolById.get(part.tool_use_id);
            const ownerTurn = toolOwnerById.get(part.tool_use_id);
            const toolImages: ImageAttachment[] = [];

            if (Array.isArray(part.content)) {
              for (const subItem of part.content) {
                if (!subItem || typeof subItem !== 'object') {
                  continue;
                }

                const sub = subItem as Record<string, unknown>;

                if (sub.type === 'image' && sub.source && typeof sub.source === 'object') {
                  const src = sub.source as Record<string, unknown>;

                  if (src.type === 'base64' && typeof src.data === 'string') {
                    const mimeType = normalizeDeclaredImageMime(
                      typeof src.media_type === 'string' ? src.media_type : null
                    );

                    if (existing && mimeType) {
                      let mediaId = '';
                      let url = '';

                      if (opts?.mediaService && opts.filePath) {
                        const minted = opts.mediaService.mintMediaId(
                          blockId,
                          1,
                          opts.filePath,
                          currentOffset,
                          lineByteLen,
                          imgOrdinal
                        );

                        if (minted) {
                          mediaId = minted;
                          url = opts.mediaService.buildMediaUrl(blockId, minted);
                        }
                      }

                      if (!opts?.mediaService || mediaId) {
                        const hint = toolImages.length === 0 ? metaHint : null;

                        toolImages.push({
                          mediaId,
                          url,
                          mimeType,
                          byteSize: hint?.byteSize ?? estimateBase64DecodedBytes(src.data),
                          width: hint?.width ?? null,
                          height: hint?.height ?? null,
                          label: toolLabelById.get(part.tool_use_id) ?? existing.name,
                          origin: 'tool',
                          toolCallId: part.tool_use_id,
                        });
                      }
                    }

                    imgOrdinal += 1;
                  }
                }
              }
            }

            if (existing) {
              const outText = extractTextFromResultContent(part.content);
              const isErr = part.is_error === true;
              const cappedOut = truncateUtf8Bytes(
                redactSecrets(outText).trim(),
                MAX_TOOL_OUTPUT_BYTES
              );

              existing.status = isErr ? (REFUSED_RE.test(outText) ? 'blocked' : 'error') : 'ok';
              existing.outputPreview = cappedOut.text.length > 0 ? cappedOut.text : null;

              if (existing.name === 'Bash') {
                if (isErr) {
                  const exitMatch = CLAUDE_EXIT_CODE_RE.exec(outText.replace(/\r/g, ''));

                  existing.exitCode = exitMatch ? Number(exitMatch[1]) : null;
                } else if (turObj && typeof turObj.backgroundTaskId === 'string') {
                  existing.exitCode = null;
                } else if (turObj && typeof turObj.exitCode === 'number') {
                  existing.exitCode = turObj.exitCode;
                } else {
                  existing.exitCode = 0;
                }
              }

              const startMs = toolStartMsById.get(part.tool_use_id) ?? 0;

              if (turObj && typeof turObj.totalDurationMs === 'number') {
                existing.durationMs = turObj.totalDurationMs;
              } else if (turObj && typeof turObj.durationMs === 'number') {
                existing.durationMs = turObj.durationMs;
              } else if (startMs > 0 && tsMs >= startMs) {
                existing.durationMs = tsMs - startMs;
              }

              if (turObj && typeof turObj.agentId === 'string' && turObj.agentId.length > 0) {
                const aid = `c.${turObj.agentId}`;

                existing.agentId = aid;

                if (ownerTurn) {
                  ownerTurn.handoffs = [...new Set([...(ownerTurn.handoffs ?? []), aid])];
                }
              }

              if (turObj && typeof turObj.runId === 'string' && turObj.runId.startsWith('wf_')) {
                if (ownerTurn) {
                  ownerTurn.handoffs = [...new Set([...(ownerTurn.handoffs ?? []), turObj.runId])];
                }
              }

              if (cappedOut.truncated) {
                if (ownerTurn) {
                  ownerTurn.truncated = true;
                }

                if (opts?.mediaService && opts.filePath) {
                  const outId = opts.mediaService.mintMediaId(
                    blockId,
                    4,
                    opts.filePath,
                    currentOffset,
                    lineByteLen,
                    curResOrd + 1
                  );

                  if (outId) {
                    existing.outputMediaId = outId;
                  }
                }
              }

              if (toolImages.length > 0) {
                existing.images = [...(existing.images ?? []), ...toolImages];
              }
            }
          } else if (part.type === 'image' && part.source && typeof part.source === 'object') {
            const src = part.source as Record<string, unknown>;

            if (src.type === 'base64' && typeof src.data === 'string') {
              const mimeRaw = typeof src.media_type === 'string' ? src.media_type : null;
              const mimeType = isAllowedDeclaredImageMime(mimeRaw)
                ? normalizeDeclaredImageMime(mimeRaw)
                : null;

              if (mimeType) {
                let mediaId = '';
                let url = '';

                if (opts?.mediaService && opts.filePath) {
                  const minted = opts.mediaService.mintMediaId(
                    blockId,
                    1,
                    opts.filePath,
                    currentOffset,
                    lineByteLen,
                    imgOrdinal
                  );

                  if (minted) {
                    mediaId = minted;
                    url = opts.mediaService.buildMediaUrl(blockId, minted);
                  }
                }

                if (!opts?.mediaService || mediaId) {
                  userImages.push({
                    mediaId,
                    url,
                    mimeType,
                    byteSize: estimateBase64DecodedBytes(src.data),
                    width: null,
                    height: null,
                    label: null,
                    origin: 'user',
                    toolCallId: null,
                  });
                }
              }

              imgOrdinal += 1;
            }
          } else if (part.type === 'document') {
            textParts.push(formatDocumentMarker(part));
          } else if (part.type === 'text' && typeof part.text === 'string') {
            if (!isInjectedText(part.text, CLAUDE_INJECTED_USER_PREFIXES) && part.text.trim()) {
              textParts.push(part.text.trim());
            }
          }
        }

        if (textParts.length > 0 || userImages.length > 0) {
          const capped = truncateUtf8Bytes(
            redactSecrets(textParts.join('\n\n')),
            MAX_TURN_TEXT_BYTES
          );

          seq += 1;
          const turn: ExtendedTranscriptTurn = {
            turnId: uuid ? `turn:${uuid}` : `turn:claude-${seq}`,
            blockId,
            role: 'user',
            text: capped.text,
            timestamp,
            streaming: false,
            model: null,
            tools: [],
            durationMs: null,
          };

          if (userImages.length > 0) {
            turn.images = userImages;
          }

          if (capped.truncated) {
            turn.truncated = true;

            if (opts?.mediaService && opts.filePath) {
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
        }
      }

      continue;
    }

    if (rowType === 'assistant' && message) {
      const msgId = typeof message.id === 'string' ? message.id : null;
      const model = typeof message.model === 'string' ? message.model : null;
      const msgContent = message.content;
      const textParts: string[] = [];
      const newTools: ExtendedTranscriptToolCall[] = [];

      if (typeof msgContent === 'string' && msgContent.trim()) {
        textParts.push(msgContent.trim());
      } else if (Array.isArray(msgContent)) {
        for (const item of msgContent) {
          if (!item || typeof item !== 'object') {
            continue;
          }

          const part = item as Record<string, unknown>;

          if (part.type === 'text' && typeof part.text === 'string' && part.text.trim()) {
            textParts.push(part.text.trim());
          } else if (part.type === 'tool_use' && typeof part.name === 'string') {
            const toolId = typeof part.id === 'string' ? part.id : `tool:${seq}-${newTools.length}`;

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
              toolStartMsById.set(toolId, tsMs);
              toolLabelById.set(
                toolId,
                typeof inp?.file_path === 'string'
                  ? basename(inp.file_path)
                  : typeof inp?.path === 'string'
                    ? basename(inp.path)
                    : part.name
              );
              newTools.push(tool);
            }
          }
        }
      }

      // A message that so far only thought still gets a turn, so a client can show it thinking.
      const rowThinking = readClaudeRowThinking(row, msgContent);

      if (textParts.length === 0 && newTools.length === 0 && !rowThinking) {
        continue;
      }

      const existing = msgId ? assistantByMessageId.get(msgId) : undefined;
      const stopReason = typeof message.stop_reason === 'string' ? message.stop_reason : null;
      const streaming = stopReason === null && newTools.every((t) => t.status === 'running');

      if (existing) {
        if (textParts.length > 0) {
          const joined = redactSecrets(textParts.join('\n\n'));
          const combined = existing.text ? `${existing.text}\n\n${joined}` : joined;
          const capped = truncateUtf8Bytes(combined, MAX_TURN_TEXT_BYTES);

          existing.text = capped.text;

          if (capped.truncated) {
            existing.truncated = true;
          }
        }

        existing.tools.push(...newTools);

        for (const t of newTools) {
          toolOwnerById.set(t.toolId, existing);
        }

        addThinking(existing, rowThinking);
        existing.streaming = streaming;
        existing.timestamp = timestamp;

        if (model) {
          existing.model = model;
        }
      } else {
        seq += 1;
        const capped = truncateUtf8Bytes(
          redactSecrets(textParts.join('\n\n')),
          MAX_TURN_TEXT_BYTES
        );
        const turn: ExtendedTranscriptTurn = {
          turnId: msgId ? `turn:${msgId}` : uuid ? `turn:${uuid}` : `turn:claude-${seq}`,
          blockId,
          role: 'assistant',
          text: capped.text,
          timestamp,
          streaming,
          model,
          tools: newTools,
          durationMs: typeof row.durationMs === 'number' ? row.durationMs : null,
        };

        if (capped.truncated) {
          turn.truncated = true;

          if (opts?.mediaService && opts.filePath) {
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

        for (const t of newTools) {
          toolOwnerById.set(t.toolId, turn);
        }

        addThinking(turn, rowThinking);
        turns.push(turn);

        if (msgId) {
          assistantByMessageId.set(msgId, turn);
        }
      }
    }
  }

  return turns;
}

/**
 * Parses Codex rollout JSONL (`~/.codex/sessions/YYYY/MM/DD/rollout-*.jsonl`) into
 * `ExtendedTranscriptTurn[]`, deduplicating shared item IDs and issuing kind-2 `mediaId`s
 * for `input_image` data URIs without embedding raw base64.
 */
export function parseCodexJsonl(
  content: string,
  blockId: string,
  opts?: ParseJsonlOptions
): ExtendedTranscriptTurn[] {
  const turns: ExtendedTranscriptTurn[] = [];
  const seenItemIds = new Set<string>();
  const toolByCallId = new Map<string, ExtendedTranscriptToolCall>();
  const toolOwnerByCallId = new Map<string, ExtendedTranscriptTurn>();
  const toolStartMsByCallId = new Map<string, number>();
  let currentModel: string | null = null;
  let seq = 0;
  let byteOffset = 0;

  const ensureAssistantTurn = (timestamp: string): ExtendedTranscriptTurn => {
    const last = turns[turns.length - 1];

    if (last && last.role === 'assistant') {
      return last;
    }

    seq += 1;
    const created: ExtendedTranscriptTurn = {
      turnId: `turn:codex-${seq}`,
      blockId,
      role: 'assistant',
      text: '',
      timestamp,
      streaming: false,
      model: currentModel,
      tools: [],
      durationMs: null,
    };

    turns.push(created);

    return created;
  };

  const buildDataUriAttachment = (
    dataUri: string,
    offset: number,
    length: number,
    ordinal: number,
    origin: 'user' | 'tool' | 'system',
    toolCallId: string | null,
    label: string | null
  ): ImageAttachment | null => {
    const head = DATA_URI_HEAD_RE.exec(dataUri);

    if (!head || !isAllowedDeclaredImageMime(head[1])) {
      return null;
    }

    const mimeType = normalizeDeclaredImageMime(head[1]);

    if (!mimeType) {
      return null;
    }

    let mediaId = '';
    let url = '';

    if (opts?.mediaService && opts.filePath) {
      const minted = opts.mediaService.mintMediaId(
        blockId,
        2,
        opts.filePath,
        offset,
        length,
        ordinal
      );

      if (!minted) {
        return null;
      }

      mediaId = minted;
      url = opts.mediaService.buildMediaUrl(blockId, minted);
    }

    return {
      mediaId,
      url,
      mimeType,
      byteSize: estimateBase64DecodedBytes(dataUri.slice(head[0].length)),
      width: null,
      height: null,
      label,
      origin,
      toolCallId,
    };
  };

  const lines = content.split('\n');

  for (let li = 0; li < lines.length; li += 1) {
    const line = lines[li]!;
    const lineByteLen = Buffer.byteLength(line, 'utf8');
    const currentOffset = byteOffset;

    byteOffset += lineByteLen + (li < lines.length - 1 ? 1 : 0);

    const trimmed = line.trim();

    if (trimmed.length === 0) {
      continue;
    }

    let row: Record<string, unknown>;

    try {
      row = JSON.parse(trimmed) as Record<string, unknown>;
    } catch {
      continue;
    }

    const rowType = typeof row.type === 'string' ? row.type : '';
    const timestamp = toIsoTimestamp(row.timestamp);
    const tsMs = Date.parse(timestamp) || 0;
    const payload = (row.payload && typeof row.payload === 'object' ? row.payload : null) as Record<
      string,
      unknown
    > | null;

    if (!payload) {
      continue;
    }

    if (rowType === 'session_meta' || rowType === 'turn_context') {
      if (typeof payload.model === 'string' && payload.model.length > 0) {
        currentModel = payload.model;
      }

      continue;
    }

    if (rowType === 'response_item') {
      const itemType = typeof payload.type === 'string' ? payload.type : '';
      const itemId = typeof payload.id === 'string' ? payload.id : null;

      if (itemType === 'message') {
        if (itemId && seenItemIds.has(itemId)) {
          continue;
        }

        const role =
          payload.role === 'user' ? 'user' : payload.role === 'assistant' ? 'assistant' : null;

        if (!role) {
          continue;
        }

        const parts = Array.isArray(payload.content) ? payload.content : [];
        const texts: string[] = [];
        const msgImages: ImageAttachment[] = [];
        let ordinal = 0;

        for (const rawPart of parts) {
          if (!rawPart || typeof rawPart !== 'object') {
            continue;
          }

          const part = rawPart as Record<string, unknown>;

          if (part.type === 'input_image') {
            const url = readImageUrlString(part.image_url);

            if (url && url.startsWith('data:')) {
              const att = buildDataUriAttachment(
                url,
                currentOffset,
                lineByteLen,
                ordinal,
                role === 'user' ? 'user' : 'system',
                null,
                null
              );

              if (att) {
                msgImages.push(att);
              }

              ordinal += 1;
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

        if (texts.length === 0 && msgImages.length === 0) {
          continue;
        }

        if (itemId) {
          seenItemIds.add(itemId);
        }

        const capped = truncateUtf8Bytes(redactSecrets(texts.join('\n\n')), MAX_TURN_TEXT_BYTES);

        seq += 1;
        const turn: ExtendedTranscriptTurn = {
          turnId: itemId ? `turn:${itemId}` : `turn:codex-${seq}`,
          blockId,
          role,
          text: capped.text,
          timestamp,
          streaming: false,
          model: role === 'assistant' ? currentModel : null,
          tools: [],
          durationMs: null,
        };

        if (msgImages.length > 0) {
          turn.images = msgImages;
        }

        if (capped.truncated) {
          turn.truncated = true;
        }

        turns.push(turn);
      } else if (itemType === 'function_call' || itemType === 'custom_tool_call') {
        const callId =
          typeof payload.call_id === 'string' ? payload.call_id : (itemId ?? `call-${seq}`);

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
        const owner = ensureAssistantTurn(timestamp);

        toolByCallId.set(callId, tool);
        toolOwnerByCallId.set(callId, owner);
        toolStartMsByCallId.set(callId, tsMs);
        owner.tools.push(tool);
      } else if (itemType === 'function_call_output' || itemType === 'custom_tool_call_output') {
        const callId = typeof payload.call_id === 'string' ? payload.call_id : '';
        const tool = toolByCallId.get(callId);
        const owner = toolOwnerByCallId.get(callId);

        if (tool) {
          const outParts: string[] = [];
          const outImages: ImageAttachment[] = [];

          if (typeof payload.output === 'string') {
            outParts.push(payload.output);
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
                  const att = buildDataUriAttachment(
                    url,
                    currentOffset,
                    lineByteLen,
                    ordinal,
                    'tool',
                    callId,
                    tool.name
                  );

                  if (att) {
                    outImages.push(att);
                  }

                  ordinal += 1;
                }
              } else if (typeof rec.text === 'string') {
                outParts.push(rec.text);
              }
            }
          }

          const output = outParts.join('\n');
          const exitMatch = CODEX_EXIT_CODE_RE.exec(output);
          const exitCode = exitMatch ? Number(exitMatch[1]) : 0;

          tool.status = exitCode !== 0 ? 'error' : 'ok';
          tool.exitCode = exitMatch ? exitCode : /^Script completed\b/.test(output) ? 0 : null;

          const wallMatch = CODEX_WALL_TIME_RE.exec(output);
          const startMs = toolStartMsByCallId.get(callId) ?? 0;

          if (wallMatch) {
            tool.durationMs = Math.round(Number(wallMatch[1]) * 1000);
          } else if (startMs > 0 && tsMs >= startMs) {
            tool.durationMs = tsMs - startMs;
          }

          const cappedOut = truncateUtf8Bytes(redactSecrets(output).trim(), MAX_TOOL_OUTPUT_BYTES);

          tool.outputPreview = cappedOut.text.length > 0 ? cappedOut.text : null;

          if (cappedOut.truncated) {
            if (owner) {
              owner.truncated = true;
            }

            if (opts?.mediaService && opts.filePath) {
              const outId = opts.mediaService.mintMediaId(
                blockId,
                4,
                opts.filePath,
                currentOffset,
                lineByteLen,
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
      }

      continue;
    }

    if (rowType === 'event_msg') {
      const evType = typeof payload.type === 'string' ? payload.type : '';

      if (evType === 'user_message') {
        const id = typeof payload.id === 'string' ? payload.id : null;

        if (id && seenItemIds.has(id)) {
          continue;
        }

        const msg = typeof payload.message === 'string' ? payload.message : '';
        const hasText = msg.trim().length > 0 && !isInjectedText(msg, CODEX_INJECTED_USER_PREFIXES);
        const userImages: ImageAttachment[] = [];

        if (Array.isArray(payload.images)) {
          let ordinal = 0;

          for (const rawImg of payload.images) {
            if (typeof rawImg === 'string' && rawImg.startsWith('data:')) {
              const att = buildDataUriAttachment(
                rawImg,
                currentOffset,
                lineByteLen,
                ordinal,
                'user',
                null,
                null
              );

              if (att) {
                userImages.push(att);
              }

              ordinal += 1;
            }
          }
        }

        if (!hasText && userImages.length === 0) {
          continue;
        }

        if (id) {
          seenItemIds.add(id);
        }

        const redactedMsg = hasText ? redactSecrets(msg.trim()) : '';
        const prev = turns[turns.length - 1];

        if (prev?.role === 'user' && userImages.length === 0 && prev.text === redactedMsg) {
          continue;
        }

        const capped = truncateUtf8Bytes(redactedMsg, MAX_TURN_TEXT_BYTES);

        seq += 1;
        const turn: ExtendedTranscriptTurn = {
          turnId: id ? `turn:${id}` : `turn:codex-${seq}`,
          blockId,
          role: 'user',
          text: capped.text,
          timestamp,
          streaming: false,
          model: null,
          tools: [],
          durationMs: null,
        };

        if (userImages.length > 0) {
          turn.images = userImages;
        }

        if (capped.truncated) {
          turn.truncated = true;
        }

        turns.push(turn);
      } else if (evType === 'item_completed' && payload.item && typeof payload.item === 'object') {
        const item = payload.item as Record<string, unknown>;
        const id = typeof item.id === 'string' ? item.id : null;
        const itemType = typeof item.type === 'string' ? item.type : '';

        if (id && seenItemIds.has(id)) {
          continue;
        }

        if (itemType === 'agent_message' && typeof item.text === 'string' && item.text.trim()) {
          if (id) {
            seenItemIds.add(id);
          }

          const capped = truncateUtf8Bytes(redactSecrets(item.text.trim()), MAX_TURN_TEXT_BYTES);

          seq += 1;
          turns.push({
            turnId: id ? `turn:${id}` : `turn:codex-${seq}`,
            blockId,
            role: 'assistant',
            text: capped.text,
            timestamp,
            streaming: false,
            model: currentModel,
            tools: [],
            durationMs: null,
            ...(capped.truncated ? { truncated: true } : {}),
          });
        }
      }
    }
  }

  return turns;
}

export function paginateTurns<T extends TranscriptTurn>(
  allTurns: readonly T[],
  before: string | null | undefined,
  limitRaw: number | undefined
): { turns: T[]; hasMore: boolean; nextCursor: string | null; totalTurns: number } {
  const limit = Math.max(1, Math.min(100, Math.floor(limitRaw ?? 40)));
  let endIndex = allTurns.length;

  if (before) {
    const idx = allTurns.findIndex((t) => t.turnId === before);

    if (idx !== -1) {
      endIndex = idx;
    }
  }

  const startIndex = Math.max(0, endIndex - limit);
  const slice = allTurns.slice(startIndex, endIndex);
  const hasMore = startIndex > 0;
  const nextCursor = hasMore ? (slice[0]?.turnId ?? null) : null;

  return {
    turns: slice,
    hasMore,
    nextCursor,
    totalTurns: allTurns.length,
  };
}

/**
 * Reads a paginated slice of a resolved transcript using `TranscriptIndex` (incremental
 * byte-offset chunk indexing + bounded `pread`, zero full-file reads).
 * Propagates `LensError('cursor_stale')` (HTTP 409) when a generation-mismatched cursor is passed.
 */
export function readTranscriptPage(
  blockId: string,
  resolved: ResolvedTranscript | null,
  opts?: ReadTranscriptPageOptions
): ExtendedTranscriptPage {
  if (!resolved || !existsSync(resolved.sessionFile)) {
    return {
      ok: true,
      blockId,
      source: 'none',
      profilePath: null,
      sessionFile: null,
      hasMore: false,
      nextCursor: null,
      totalTurns: 0,
      turns: [],
    };
  }

  try {
    const registry = opts?.indexes ?? defaultIndexRegistry;
    const index = registry.get(resolved.sessionFile, resolved.source);
    const page = index.readPage({
      blockId,
      before: opts?.before,
      limit: opts?.limit,
      mediaService: opts?.mediaService,
      maxPageReadBytes: opts?.maxPageReadBytes,
    });

    return {
      ok: true,
      blockId,
      source: resolved.source,
      profilePath: resolved.profilePath,
      sessionFile: resolved.displayFile,
      hasMore: page.hasMore,
      nextCursor: page.nextCursor,
      totalTurns: page.totalTurns,
      turns: page.turns,
      cursor: page.cursor,
    };
  } catch (err) {
    if (err instanceof LensError && err.code === 'cursor_stale') {
      throw err;
    }

    return {
      ok: true,
      blockId,
      source: 'none',
      profilePath: resolved.profilePath,
      sessionFile: resolved.displayFile,
      hasMore: false,
      nextCursor: null,
      totalTurns: 0,
      turns: [],
    };
  }
}

/**
 * Tails a resolved transcript incrementally using byte-offset `TranscriptIndex.update()`,
 * reading only newly appended bytes `[indexedBytes, size)` and emitting `onAppend` for new
 * turns and `onUpdate` for modified open turns.
 */
export function watchTranscriptFile(
  blockId: string,
  resolved: ResolvedTranscript,
  callbacks: {
    onAppend: (turns: ExtendedTranscriptTurn[]) => void;
    onUpdate: (turn: ExtendedTranscriptTurn) => void;
  },
  opts?: WatchTranscriptOptions
): () => void {
  const registry = opts?.indexes ?? defaultIndexRegistry;
  const index = registry.get(resolved.sessionFile, resolved.source);
  let closed = false;
  let watcher: FSWatcher | null = null;
  let debounceTimer: ReturnType<typeof setTimeout> | null = null;
  let lastKnownTurnCount = 0;

  try {
    index.update();
    lastKnownTurnCount = index.turnCount;
  } catch {
    // Ignore transient unreadable file on startup.
  }

  const refresh = () => {
    if (closed) {
      return;
    }

    try {
      const delta = index.update();

      if (delta.reset) {
        const allIndices = Array.from({ length: index.turnCount }, (_, i) => i);

        if (allIndices.length > 0) {
          const tailStart = Math.max(0, allIndices.length - 40);
          const { turns } = index.buildTurnsByIndices(
            allIndices.slice(tailStart),
            blockId,
            opts?.mediaService
          );

          if (turns.length > 0) {
            callbacks.onAppend(turns);
          }
        }

        lastKnownTurnCount = index.turnCount;

        return;
      }

      if (delta.updatedIndices.length > 0) {
        const { turns } = index.buildTurnsByIndices(
          delta.updatedIndices,
          blockId,
          opts?.mediaService
        );

        for (const turn of turns) {
          callbacks.onUpdate(turn);
        }
      }

      const added =
        delta.addedIndices.length > 0
          ? delta.addedIndices
          : index.turnCount > lastKnownTurnCount
            ? Array.from(
                { length: index.turnCount - lastKnownTurnCount },
                (_, i) => lastKnownTurnCount + i
              )
            : [];

      if (added.length > 0) {
        const { turns } = index.buildTurnsByIndices(added, blockId, opts?.mediaService);

        if (turns.length > 0) {
          callbacks.onAppend(turns);
        }
      }

      lastKnownTurnCount = index.turnCount;
    } catch {
      // Ignore transient filesystem errors during watch.
    }
  };

  try {
    watcher = watch(resolved.sessionFile, () => {
      if (debounceTimer) {
        clearTimeout(debounceTimer);
      }

      debounceTimer = setTimeout(refresh, 150);
    });
  } catch {
    // Fall back to gentle polling only when fs.watch fails.
  }

  const pollTimer = setInterval(refresh, opts?.pollIntervalMs ?? 2000);

  return () => {
    closed = true;
    clearInterval(pollTimer);

    if (debounceTimer) {
      clearTimeout(debounceTimer);
    }

    watcher?.close();
  };
}

export interface TranscriptSearchSource {
  blockId: string;
  title: string;
  agent: AgentKind;
  source: 'claude' | 'codex' | 'agy';
  filePath: string;
}

export interface BoundedSearchOptions {
  query: string;
  sources: readonly TranscriptSearchSource[];
  maxHits?: number;
  maxBytes?: number;
  maxMs?: number;
  signal?: AbortSignal;
  onHit?: (hit: TranscriptSearchHit) => void;
}

export interface BoundedSearchResult {
  hits: TranscriptSearchHit[];
  capped: boolean;
  bytesScanned: number;
  elapsedMs: number;
}

export function buildMatchSnippet(
  text: string,
  matchIndex: number,
  matchLen: number,
  radius = 60
): { snippet: string; matchStart: number; matchLength: number } {
  const start = Math.max(0, matchIndex - radius);
  const end = Math.min(text.length, matchIndex + matchLen + radius);
  const prefix = start > 0 ? '…' : '';
  const suffix = end < text.length ? '…' : '';
  const slice = text.slice(start, end).replace(/\s+/g, ' ');
  const snippet = `${prefix}${slice}${suffix}`;
  const lowerQuery = text
    .slice(matchIndex, matchIndex + matchLen)
    .replace(/\s+/g, ' ')
    .toLowerCase();
  const adjustedStart = Math.max(0, snippet.toLowerCase().indexOf(lowerQuery));

  return {
    snippet,
    matchStart: adjustedStart,
    matchLength: lowerQuery.length,
  };
}

/**
 * Bounded cross-session JSONL transcript search honoring hit, total-bytes, and wall-clock caps.
 */
export async function searchTranscriptFiles(
  options: BoundedSearchOptions
): Promise<BoundedSearchResult> {
  const startedAt = performance.now();
  const needle = options.query.trim().toLowerCase();
  const maxHits = Math.max(
    1,
    Math.min(DEFAULT_SEARCH_MAX_HITS, options.maxHits ?? DEFAULT_SEARCH_MAX_HITS)
  );
  const maxBytes = options.maxBytes ?? DEFAULT_SEARCH_MAX_BYTES;
  const maxMs = options.maxMs ?? DEFAULT_SEARCH_MAX_MS;

  const hits: TranscriptSearchHit[] = [];
  let bytesScanned = 0;
  let capped = false;

  if (needle.length === 0) {
    return { hits, capped: false, bytesScanned: 0, elapsedMs: 0 };
  }

  for (const src of options.sources) {
    if (options.signal?.aborted) {
      break;
    }

    if (performance.now() - startedAt >= maxMs) {
      capped = true;
      break;
    }

    if (hits.length >= maxHits || bytesScanned >= maxBytes) {
      capped = true;
      break;
    }

    let fileSize = 0;

    try {
      fileSize = statSync(src.filePath).size;
    } catch {
      continue;
    }

    const remainingBytes = maxBytes - bytesScanned;

    if (remainingBytes <= 0) {
      capped = true;
      break;
    }

    const toRead = Math.min(fileSize, remainingBytes);
    let raw = '';

    try {
      const handle = await open(src.filePath, 'r');

      try {
        const buf = Buffer.allocUnsafe(toRead);
        const { bytesRead } = await handle.read(buf, 0, toRead, 0);

        bytesScanned += bytesRead;
        raw = buf.subarray(0, bytesRead).toString('utf8');
      } finally {
        await handle.close();
      }
    } catch {
      continue;
    }

    if (toRead < fileSize) {
      capped = true;
    }

    // Fast pre-check before JSONL parsing.
    if (!raw.toLowerCase().includes(needle)) {
      continue;
    }

    const turns =
      src.source === 'codex'
        ? parseCodexJsonl(raw, src.blockId)
        : src.source === 'agy'
          ? parseAntigravityJsonl(raw, src.blockId)
          : parseClaudeJsonl(raw, src.blockId);

    for (const turn of turns) {
      if (options.signal?.aborted) {
        break;
      }

      if (turn.role !== 'user' && turn.role !== 'assistant') {
        continue;
      }

      const idx = turn.text.toLowerCase().indexOf(needle);

      if (idx === -1) {
        continue;
      }

      const { snippet, matchStart, matchLength } = buildMatchSnippet(turn.text, idx, needle.length);
      const hit: TranscriptSearchHit = {
        blockId: src.blockId,
        turnId: turn.turnId,
        role: turn.role,
        title: src.title,
        agent: src.agent,
        timestamp: turn.timestamp,
        snippet,
        matchStart,
        matchLength,
      };

      hits.push(hit);
      options.onHit?.(hit);

      if (hits.length >= maxHits) {
        capped = true;
        break;
      }

      if (performance.now() - startedAt >= maxMs) {
        capped = true;
        break;
      }
    }
  }

  return {
    hits,
    capped,
    bytesScanned,
    elapsedMs: Math.round(performance.now() - startedAt),
  };
}
