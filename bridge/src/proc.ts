// Async subprocess pool: bounded concurrency, stdout byte cap, TERM-then-KILL timeout, and
// optional in-flight dedupe. Nothing in the bridge may block the event loop on a child.

export interface SpawnedChild {
  stdout: ReadableStream<Uint8Array>;
  exited: Promise<number | null>;
  kill(signal?: NodeJS.Signals | number): void;
}

export type ChildSpawner = (
  argv: string[],
  opts: { cwd?: string; env?: Record<string, string | undefined> }
) => SpawnedChild;

export interface ProcRunOptions {
  argv: string[];
  cwd?: string;
  env?: Record<string, string | undefined>;
  timeoutMs?: number;
  maxStdoutBytes?: number;
  /** Concurrent runs sharing a key share one child and one result. */
  dedupeKey?: string;
}

export interface ProcResult {
  ok: boolean;
  code: number | null;
  stdout: string;
  truncated: boolean;
  timedOut: boolean;
  /** `ENOENT` when the binary is missing, another message for other spawn failures. */
  spawnError: string | null;
}

export interface ProcPoolOptions {
  maxConcurrent?: number;
  defaultTimeoutMs?: number;
  defaultMaxStdoutBytes?: number;
  killGraceMs?: number;
  spawner?: ChildSpawner;
}

export interface ProcPoolStats {
  active: number;
  queued: number;
  spawned: number;
  deduped: number;
  timedOut: number;
}

const DEFAULT_MAX_CONCURRENT = 4;
const DEFAULT_TIMEOUT_MS = 3_000;
const DEFAULT_MAX_STDOUT_BYTES = 256 * 1024;
const DEFAULT_KILL_GRACE_MS = 250;

export const bunSpawner: ChildSpawner = (argv, opts) => {
  const child = Bun.spawn(argv, {
    cwd: opts.cwd,
    env: opts.env ?? process.env,
    stdin: 'ignore',
    stdout: 'pipe',
    stderr: 'ignore',
  });

  return {
    stdout: child.stdout as ReadableStream<Uint8Array>,
    exited: child.exited,
    kill: (signal) => child.kill(signal),
  };
};

function spawnErrorCode(error: unknown): string {
  const code = (error as { code?: unknown })?.code;

  if (typeof code === 'string' && code.length > 0) {
    return code;
  }

  const message = error instanceof Error ? error.message : String(error);

  return /ENOENT|no such file|not found/i.test(message) ? 'ENOENT' : message.slice(0, 200);
}

export class ProcPool {
  private readonly maxConcurrent: number;
  private readonly defaultTimeoutMs: number;
  private readonly defaultMaxStdoutBytes: number;
  private readonly killGraceMs: number;
  private readonly spawner: ChildSpawner;
  private readonly inFlight = new Map<string, Promise<ProcResult>>();
  private readonly waiters: Array<() => void> = [];
  private active = 0;
  private spawned = 0;
  private deduped = 0;
  private timedOut = 0;

  constructor(opts: ProcPoolOptions = {}) {
    this.maxConcurrent = Math.max(1, opts.maxConcurrent ?? DEFAULT_MAX_CONCURRENT);
    this.defaultTimeoutMs = opts.defaultTimeoutMs ?? DEFAULT_TIMEOUT_MS;
    this.defaultMaxStdoutBytes = opts.defaultMaxStdoutBytes ?? DEFAULT_MAX_STDOUT_BYTES;
    this.killGraceMs = opts.killGraceMs ?? DEFAULT_KILL_GRACE_MS;
    this.spawner = opts.spawner ?? bunSpawner;
  }

  stats(): ProcPoolStats {
    return {
      active: this.active,
      queued: this.waiters.length,
      spawned: this.spawned,
      deduped: this.deduped,
      timedOut: this.timedOut,
    };
  }

  run(opts: ProcRunOptions): Promise<ProcResult> {
    const key = opts.dedupeKey;

    if (key !== undefined) {
      const existing = this.inFlight.get(key);

      if (existing) {
        this.deduped += 1;

        return existing;
      }
    }

    const run = this.acquire()
      .then(() => this.execute(opts))
      .finally(() => {
        this.release();

        if (key !== undefined && this.inFlight.get(key) === run) {
          this.inFlight.delete(key);
        }
      });

    if (key !== undefined) {
      this.inFlight.set(key, run);
    }

    return run;
  }

  private acquire(): Promise<void> {
    if (this.active < this.maxConcurrent) {
      this.active += 1;

      return Promise.resolve();
    }

    return new Promise<void>((resolve) => {
      this.waiters.push(() => {
        this.active += 1;
        resolve();
      });
    });
  }

  private release(): void {
    this.active -= 1;
    const next = this.waiters.shift();

    if (next) {
      next();
    }
  }

  private async execute(opts: ProcRunOptions): Promise<ProcResult> {
    const timeoutMs = opts.timeoutMs ?? this.defaultTimeoutMs;
    const maxBytes = opts.maxStdoutBytes ?? this.defaultMaxStdoutBytes;
    let child: SpawnedChild;

    try {
      child = this.spawner(opts.argv, { cwd: opts.cwd, env: opts.env });
      this.spawned += 1;
    } catch (error) {
      return {
        ok: false,
        code: null,
        stdout: '',
        truncated: false,
        timedOut: false,
        spawnError: spawnErrorCode(error),
      };
    }

    let timedOut = false;
    let killTimer: ReturnType<typeof setTimeout> | null = null;
    const termTimer = setTimeout(() => {
      timedOut = true;
      this.timedOut += 1;
      safeKill(child, 'SIGTERM');
      killTimer = setTimeout(() => safeKill(child, 'SIGKILL'), this.killGraceMs);
      killTimer.unref?.();
    }, timeoutMs);

    termTimer.unref?.();

    try {
      const { text, truncated } = await readCapped(child.stdout, maxBytes);

      if (truncated) {
        safeKill(child, 'SIGKILL');
      }

      const code = await child.exited;

      return {
        ok: !timedOut && code === 0,
        code,
        stdout: text,
        truncated,
        timedOut,
        spawnError: null,
      };
    } catch (error) {
      safeKill(child, 'SIGKILL');

      return {
        ok: false,
        code: null,
        stdout: '',
        truncated: false,
        timedOut,
        spawnError: spawnErrorCode(error),
      };
    } finally {
      clearTimeout(termTimer);

      if (killTimer !== null) {
        clearTimeout(killTimer);
      }
    }
  }
}

function safeKill(child: SpawnedChild, signal: NodeJS.Signals): void {
  try {
    child.kill(signal);
  } catch {
    // Already exited.
  }
}

async function readCapped(
  stream: ReadableStream<Uint8Array>,
  maxBytes: number
): Promise<{ text: string; truncated: boolean }> {
  const reader = stream.getReader();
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
      break;
    }

    chunks.push(value);
    total += value.byteLength;
  }

  return { text: Buffer.concat(chunks, total).toString('utf8'), truncated };
}

/** Process-wide pool for probes (git, lsof, ps, herdr-app) so the 4-child cap is global. */
export const sharedProcPool = new ProcPool();
