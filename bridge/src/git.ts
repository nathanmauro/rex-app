// Cached async git enrichment (branch, dirty counts, ahead/behind, short stat, bounded unified diff).
// Safe against non-git directories, option-injection base refs, and traversal paths (`--` separated).

import { createHash } from 'node:crypto';
import { existsSync } from 'node:fs';
import { basename } from 'node:path';
import type { DiffFile, GitInfo } from './types.ts';
import { BridgeError, redactSecrets } from './types.ts';
import type {
  DiffBaseRef,
  DiffHeadMeta,
  DiffMode,
  DiffStats,
  ExtendedDiffFile,
} from './types-lens.ts';

const DEFAULT_CACHE_TTL_MS = 5_000;
const MAX_TOPLEVEL_MEMO = 512;
const DEFAULT_MAX_DIFF_BYTES = 512 * 1024;
const GIT_TIMEOUT_MS = 4_000;
const HEX_SHA_RE = /^[0-9a-f]{40,64}$/i;
const MAX_REF_LEN = 256;
const MAX_PATH_LEN = 2048;

interface CacheEntry<T> {
  expiresAt: number;
  value: T;
}

export interface GitDiffOptions {
  mode?: DiffMode;
  base?: string | null;
  path?: string | null;
  maxBytes?: number;
}

export interface GitDiffResult {
  git: GitInfo | null;
  truncated: boolean;
  files: ExtendedDiffFile[];
  mode?: DiffMode;
  base?: DiffBaseRef | null;
  head?: DiffHeadMeta;
  bases?: string[];
  stats?: DiffStats;
}

export function computeDiffFileId(path: string): string {
  const digest = createHash('sha256').update(path, 'utf8').digest('hex').slice(0, 16);

  return `f_${digest}`;
}

export function computeDiffPatchHash(file: {
  path: string;
  oldPath?: string | null;
  status: DiffFile['status'];
  binary: boolean;
  patch: string;
}): string {
  const h = createHash('sha256');

  h.update(file.status, 'utf8');
  h.update('\0', 'utf8');
  h.update(file.oldPath ?? '', 'utf8');
  h.update('\0', 'utf8');
  h.update(file.path, 'utf8');
  h.update('\0', 'utf8');
  h.update(file.binary ? 'bin' : 'txt', 'utf8');
  h.update('\0', 'utf8');
  h.update(file.patch, 'utf8');

  return h.digest('hex').slice(0, 16);
}

/** Validates a git base ref strictly before passing to `rev-parse --end-of-options`. */
export function validateBaseRef(raw: string): string {
  const ref = raw.trim();

  if (ref.length === 0 || ref.length > MAX_REF_LEN) {
    throw new BridgeError('invalid_request', 'Git base ref is empty or too long.');
  }

  if (ref.startsWith('-')) {
    throw new BridgeError('invalid_request', 'Git base ref must not start with "-".');
  }

  if (/[\s\0\x01-\x1f\x7f:?*[\\]/.test(ref)) {
    throw new BridgeError('invalid_request', 'Git base ref contains disallowed characters.');
  }

  if (ref.includes('..') || ref.includes('@{')) {
    throw new BridgeError('invalid_request', 'Git base ref must name a single revision.');
  }

  return ref;
}

/** Validates a repo-relative path strictly (no leading `/`, no `..`, no NUL/control chars). */
export function validateRepoRelativePath(raw: string): string {
  if (raw.length === 0 || raw.length > MAX_PATH_LEN) {
    throw new BridgeError('invalid_request', 'Diff path is empty or too long.');
  }

  if (raw.startsWith('/') || raw.startsWith('\\')) {
    throw new BridgeError('invalid_request', 'Diff path must be repository-relative.');
  }

  if (/[\0\x01-\x1f\x7f]/.test(raw)) {
    throw new BridgeError('invalid_request', 'Diff path contains invalid control characters.');
  }

  const segments = raw.split(/[\\/]/);

  if (segments.some((seg) => seg === '..')) {
    throw new BridgeError('invalid_request', 'Diff path must not contain ".." segments.');
  }

  return raw;
}

async function runGit(
  cwd: string,
  args: string[],
  maxBytes = DEFAULT_MAX_DIFF_BYTES + 32_768
): Promise<{ ok: boolean; stdout: string; truncated: boolean }> {
  if (!cwd || !existsSync(cwd)) {
    return { ok: false, stdout: '', truncated: false };
  }

  const child = Bun.spawn(
    [
      'git',
      '-C',
      cwd,
      '-c',
      'core.fsmonitor=false',
      '-c',
      'protocol.file.allow=never',
      '--no-optional-locks',
      ...args,
    ],
    {
      stdin: 'ignore',
      stdout: 'pipe',
      stderr: 'ignore',
      env: {
        ...process.env,
        GIT_TERMINAL_PROMPT: '0',
        LC_ALL: 'C',
      },
    }
  );

  const timer = setTimeout(() => {
    try {
      child.kill('SIGKILL');
    } catch {
      // Ignore already exited child.
    }
  }, GIT_TIMEOUT_MS);

  try {
    const reader = child.stdout.getReader();
    const chunks: Uint8Array[] = [];
    let total = 0;
    let truncated = false;

    for (;;) {
      const { done, value } = await reader.read();

      if (done) {
        break;
      }

      if (total + value.byteLength > maxBytes) {
        const keep = maxBytes - total;

        if (keep > 0) {
          chunks.push(value.subarray(0, keep));
          total += keep;
        }

        truncated = true;
        await reader.cancel().catch(() => {});

        try {
          child.kill('SIGKILL');
        } catch {
          // Ignore.
        }

        break;
      }

      chunks.push(value);
      total += value.byteLength;
    }

    const exitCode = await child.exited;
    const stdout = Buffer.concat(chunks, total).toString('utf8');

    return { ok: exitCode === 0 || truncated, stdout, truncated };
  } finally {
    clearTimeout(timer);
  }
}

function parseNumstat(output: string): { added: number; removed: number } {
  let added = 0;
  let removed = 0;

  for (const line of output.split('\n')) {
    if (!line) {
      continue;
    }

    const parts = line.split('\t');

    if (parts.length < 3) {
      continue;
    }

    const a = Number(parts[0]);
    const r = Number(parts[1]);

    if (Number.isFinite(a)) {
      added += a;
    }

    if (Number.isFinite(r)) {
      removed += r;
    }
  }

  return { added, removed };
}

export function enrichDiffFile(file: DiffFile, oldPath: string | null = null): ExtendedDiffFile {
  return {
    ...file,
    fileId: computeDiffFileId(file.path),
    patchHash: computeDiffPatchHash({
      path: file.path,
      oldPath,
      status: file.status,
      binary: file.binary,
      patch: file.patch,
    }),
    oldPath,
    additions: file.added,
    deletions: file.removed,
  };
}

export function computeDiffStats(files: readonly DiffFile[]): DiffStats {
  let additions = 0;
  let deletions = 0;

  for (const file of files) {
    additions += file.added;
    deletions += file.removed;
  }

  return {
    additions,
    deletions,
    filesChanged: files.length,
  };
}

export function parseUnifiedDiff(raw: string): ExtendedDiffFile[] {
  const files: ExtendedDiffFile[] = [];

  if (!raw.trim()) {
    return files;
  }

  const sections = raw.split(/^diff --git /m);

  for (const section of sections) {
    if (!section.trim()) {
      continue;
    }

    const lines = section.split('\n');
    const header = lines[0] ?? '';
    const match = /^a\/(.+?)\s+b\/(.+)$/.exec(header);
    let path = match?.[2] ?? header.trim();
    let oldPath: string | null = null;
    let status: DiffFile['status'] = 'modified';
    let binary = false;
    let added = 0;
    let removed = 0;
    const patchLines: string[] = [];
    let inHunk = false;

    for (let i = 1; i < lines.length; i += 1) {
      const line = lines[i]!;

      if (!inHunk) {
        if (line.startsWith('new file mode ')) {
          status = 'added';
        } else if (line.startsWith('deleted file mode ')) {
          status = 'deleted';
        } else if (line.startsWith('rename from ')) {
          oldPath = line.slice('rename from '.length).trim();
        } else if (line.startsWith('rename to ')) {
          status = 'renamed';
          path = line.slice('rename to '.length).trim();
        } else if (line.startsWith('Binary files ') || line === 'GIT binary patch') {
          binary = true;
        } else if (line.startsWith('@@ ')) {
          inHunk = true;
          patchLines.push(line);
        }
      } else {
        patchLines.push(line);

        if (line.startsWith('+') && !line.startsWith('+++')) {
          added += 1;
        } else if (line.startsWith('-') && !line.startsWith('---')) {
          removed += 1;
        }
      }
    }

    const patch = binary ? '' : redactSecrets(patchLines.join('\n').trimEnd());

    files.push(
      enrichDiffFile(
        {
          path,
          status,
          added,
          removed,
          binary,
          patch,
        },
        status === 'renamed' ? oldPath : null
      )
    );
  }

  return files;
}

async function resolveVerifiedSha(cwd: string, ref: string): Promise<string | null> {
  const res = await runGit(cwd, ['rev-parse', '--verify', '--end-of-options', ref], 1024);

  if (!res.ok) {
    return null;
  }

  const sha = res.stdout.trim();

  return HEX_SHA_RE.test(sha) ? sha : null;
}

async function discoverCandidateBases(cwd: string, git: GitInfo): Promise<string[]> {
  const candidates: string[] = [];
  const seen = new Set<string>();

  const add = (ref: string | null | undefined) => {
    if (!ref || seen.has(ref) || ref.startsWith('-')) {
      return;
    }

    seen.add(ref);
    candidates.push(ref);
  };

  // Detect default remote HEAD (e.g. origin/main) when configured.
  const sym = await runGit(cwd, ['symbolic-ref', '--short', 'refs/remotes/origin/HEAD'], 512);

  if (sym.ok && sym.stdout.trim()) {
    add(sym.stdout.trim());
  }

  add('origin/main');
  add('main');
  add('origin/master');
  add('master');
  add(git.upstream);

  const verified: string[] = [];

  for (const ref of candidates) {
    const sha = await resolveVerifiedSha(cwd, ref);

    if (sha) {
      verified.push(ref);
    }
  }

  return verified;
}

export class GitCache {
  private readonly ttlMs: number;
  private infoCache = new Map<string, CacheEntry<GitInfo | null>>();
  private inFlight = new Map<string, Promise<GitInfo | null>>();
  private toplevelMemo = new Map<string, string>();

  constructor(ttlMs = DEFAULT_CACHE_TTL_MS) {
    this.ttlMs = ttlMs;
  }

  clear(): void {
    this.infoCache.clear();
    this.toplevelMemo.clear();
  }

  /** Number of `getInfo` calls answered by an already-running fetch (shared across callers). */
  inFlightHits = 0;

  async getInfo(cwd: string): Promise<GitInfo | null> {
    if (!cwd) {
      return null;
    }

    // Panes in subdirectories of one repo share a single fetch and cache entry per toplevel.
    const key = this.toplevelMemo.get(cwd) ?? cwd;
    const now = Date.now();
    const cached = this.infoCache.get(key);

    if (cached && cached.expiresAt > now) {
      return cached.value;
    }

    const running = this.inFlight.get(key);

    if (running) {
      this.inFlightHits += 1;

      return running;
    }

    const run = this.fetchInfo(cwd)
      .then((value) => {
        const cacheKey = value ? value.rootPath : key;

        this.infoCache.set(cacheKey, { expiresAt: Date.now() + this.ttlMs, value });

        if (value) {
          this.rememberToplevel(cwd, value.rootPath);
        }

        return value;
      })
      .finally(() => {
        this.inFlight.delete(key);
      });

    this.inFlight.set(key, run);

    return run;
  }

  private rememberToplevel(cwd: string, rootPath: string): void {
    if (this.toplevelMemo.size >= MAX_TOPLEVEL_MEMO) {
      const oldest = this.toplevelMemo.keys().next().value;

      if (oldest !== undefined) {
        this.toplevelMemo.delete(oldest);
      }
    }

    this.toplevelMemo.set(cwd, rootPath);
  }

  private async fetchInfo(cwd: string): Promise<GitInfo | null> {
    let rootPath = this.toplevelMemo.get(cwd) ?? null;

    if (rootPath === null) {
      const top = await runGit(cwd, ['rev-parse', '--show-toplevel'], 4096);

      if (!top.ok) {
        return null;
      }

      rootPath = top.stdout.trim();
    }

    if (!rootPath) {
      return null;
    }

    this.rememberToplevel(cwd, rootPath);
    cwd = rootPath;

    const status = await runGit(cwd, ['status', '--porcelain=v2', '--branch', '--'], 256 * 1024);

    if (!status.ok) {
      return null;
    }

    let branch = 'HEAD';
    let upstream: string | null = null;
    let ahead = 0;
    let behind = 0;
    let stagedCount = 0;
    let unstagedCount = 0;
    let untrackedCount = 0;

    for (const line of status.stdout.split('\n')) {
      if (line.startsWith('# branch.head ')) {
        branch = line.slice('# branch.head '.length).trim() || 'HEAD';
      } else if (line.startsWith('# branch.upstream ')) {
        upstream = line.slice('# branch.upstream '.length).trim() || null;
      } else if (line.startsWith('# branch.ab ')) {
        const ab = /\+(\d+)\s+-(\d+)/.exec(line);

        if (ab) {
          ahead = Number(ab[1]);
          behind = Number(ab[2]);
        }
      } else if (line.startsWith('1 ') || line.startsWith('2 ') || line.startsWith('u ')) {
        const xy = line.slice(2, 4);

        if (xy[0] && xy[0] !== '.') {
          stagedCount += 1;
        }

        if (xy[1] && xy[1] !== '.') {
          unstagedCount += 1;
        }
      } else if (line.startsWith('? ')) {
        untrackedCount += 1;
      }
    }

    const [unstagedStat, stagedStat] = await Promise.all([
      runGit(cwd, ['diff', '--no-ext-diff', '--no-textconv', '--numstat', '--'], 128 * 1024),
      runGit(
        cwd,
        ['diff', '--no-ext-diff', '--no-textconv', '--cached', '--numstat', '--'],
        128 * 1024
      ),
    ]);

    const u = parseNumstat(unstagedStat.stdout);
    const s = parseNumstat(stagedStat.stdout);
    const dirty = stagedCount > 0 || unstagedCount > 0 || untrackedCount > 0;

    return {
      repo: basename(rootPath),
      rootPath,
      branch,
      upstream,
      ahead,
      behind,
      dirty,
      stagedCount,
      unstagedCount,
      untrackedCount,
      added: u.added + s.added,
      removed: u.removed + s.removed,
    };
  }

  async getDiff(
    cwd: string,
    optionsOrMaxBytes: number | GitDiffOptions = DEFAULT_MAX_DIFF_BYTES
  ): Promise<GitDiffResult> {
    const opts: GitDiffOptions =
      typeof optionsOrMaxBytes === 'number' ? { maxBytes: optionsOrMaxBytes } : optionsOrMaxBytes;
    const mode: DiffMode = opts.mode ?? 'working';

    if (mode !== 'working' && mode !== 'branch') {
      throw new BridgeError('invalid_request', 'Diff mode must be "working" or "branch".');
    }

    const maxBytes = opts.maxBytes ?? DEFAULT_MAX_DIFF_BYTES;
    const requestedBase =
      opts.base !== undefined && opts.base !== null && opts.base !== ''
        ? validateBaseRef(opts.base)
        : null;
    const requestedPath =
      opts.path !== undefined && opts.path !== null && opts.path !== ''
        ? validateRepoRelativePath(opts.path)
        : null;

    const git = await this.getInfo(cwd);

    if (!git) {
      return { git: null, truncated: false, files: [] };
    }

    const [headSha, bases] = await Promise.all([
      resolveVerifiedSha(cwd, 'HEAD'),
      discoverCandidateBases(cwd, git),
    ]);
    const head: DiffHeadMeta = { branch: git.branch, sha: headSha };
    const pathArgs = requestedPath ? ['--', requestedPath] : ['--'];

    if (mode === 'branch') {
      const targetRef =
        requestedBase ??
        bases.find((b) => b !== git.branch) ??
        bases[0] ??
        (headSha ? 'HEAD' : null);

      if (!targetRef) {
        return {
          git,
          truncated: false,
          files: [],
          mode,
          base: null,
          head,
          bases,
          stats: { additions: 0, deletions: 0, filesChanged: 0 },
        };
      }

      const baseSha = await resolveVerifiedSha(cwd, targetRef);

      if (!baseSha) {
        throw new BridgeError('invalid_request', `Unable to resolve git base ref "${targetRef}".`);
      }

      let mergeBaseSha = baseSha;

      if (headSha) {
        const mb = await runGit(cwd, ['merge-base', '--', baseSha, headSha], 1024);

        if (mb.ok && HEX_SHA_RE.test(mb.stdout.trim())) {
          mergeBaseSha = mb.stdout.trim();
        }
      }

      // Pass ONLY the verified hex SHA to git diff, never raw user ref input.
      const diff = await runGit(
        cwd,
        [
          'diff',
          '--no-ext-diff',
          '--no-textconv',
          mergeBaseSha,
          '--no-color',
          '--find-renames',
          ...pathArgs,
        ],
        maxBytes
      );
      const files = parseUnifiedDiff(diff.stdout);

      return {
        git,
        truncated: diff.truncated,
        files,
        mode,
        base: { ref: targetRef, sha: baseSha, mergeBaseSha },
        head,
        bases,
        stats: computeDiffStats(files),
      };
    }

    // Working mode: compare working tree + index against HEAD when HEAD exists, else index.
    const diffArgs = headSha
      ? [
          'diff',
          '--no-ext-diff',
          '--no-textconv',
          headSha,
          '--no-color',
          '--find-renames',
          ...pathArgs,
        ]
      : ['diff', '--no-ext-diff', '--no-textconv', '--no-color', '--find-renames', ...pathArgs];
    const diff = await runGit(cwd, diffArgs, maxBytes);
    const files = parseUnifiedDiff(diff.stdout);

    return {
      git,
      truncated: diff.truncated,
      files,
      mode,
      base: headSha ? { ref: 'HEAD', sha: headSha, mergeBaseSha: headSha } : null,
      head,
      bases,
      stats: computeDiffStats(files),
    };
  }
}
