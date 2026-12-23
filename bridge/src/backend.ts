// Backend identity, the slash-free Herdr handle codec, the shared revision clock, and the
// backpressure-aware terminal sink seam shared by the Rex and Herdr providers.

export type BackendKind = 'rex' | 'herdr';

export const HERDR_BLOCK_PREFIX = 'herdr:';
export const HERDR_SESSION_PREFIX = 'herdr-space:';
export const HERDR_WINDOW_PREFIX = 'herdr-win:';

// Excludes "/" and "~", so a handle never splits a `([^/]+)` route and synthetic ids
// (which start with "~") can never collide with a real space, tab or terminal id.
const COMP_RE = /^[A-Za-z0-9._-]{1,64}$/;

export function isValidComp(value: string): boolean {
  return COMP_RE.test(value) && value !== '.' && value !== '..';
}

export function isHerdrBlockId(id: string): boolean {
  return id.startsWith(HERDR_BLOCK_PREFIX);
}

export function isHerdrSessionId(id: string): boolean {
  return id.startsWith(HERDR_SESSION_PREFIX);
}

export function isHerdrWindowId(id: string): boolean {
  return id.startsWith(HERDR_WINDOW_PREFIX);
}

/** Classifies any block, session or window id by its prefix; everything else is Rex. */
export function backendOf(id: string): BackendKind {
  if (isHerdrBlockId(id) || isHerdrSessionId(id) || isHerdrWindowId(id)) {
    return 'herdr';
  }

  return 'rex';
}

export interface HerdrAddrParts {
  machine: string | null;
  tid: string;
}

/**
 * Splits a raw core address (`t7` or `m2/t7`) at ingest only. Handles are never parsed back:
 * the provider resolves `blockId -> rec.addr` through its own map.
 */
export function splitHerdrAddr(addr: string): HerdrAddrParts | null {
  const parts = addr.split('/');

  if (parts.length === 1) {
    return isValidComp(parts[0]!) ? { machine: null, tid: parts[0]! } : null;
  }

  if (parts.length === 2 && isValidComp(parts[0]!) && isValidComp(parts[1]!)) {
    return { machine: parts[0]!, tid: parts[1]! };
  }

  return null;
}

/** `t7 -> herdr:t7`, `m2/t7 -> herdr:m2~t7`; `null` when any component is invalid. */
export function encodeHerdrBlockId(addr: string): string | null {
  const parts = splitHerdrAddr(addr);

  if (!parts) {
    return null;
  }

  return parts.machine === null
    ? `${HERDR_BLOCK_PREFIX}${parts.tid}`
    : `${HERDR_BLOCK_PREFIX}${parts.machine}~${parts.tid}`;
}

/** `herdr-space:<spaceId>`, else `herdr-space:~fleet~<machine>`, else `herdr-space:~loose`. */
export function encodeHerdrSessionId(
  spaceId: string | null,
  machine: string | null
): string | null {
  if (spaceId !== null && spaceId !== '') {
    return isValidComp(spaceId) ? `${HERDR_SESSION_PREFIX}${spaceId}` : null;
  }

  if (machine !== null && machine !== '') {
    return isValidComp(machine) ? `${HERDR_SESSION_PREFIX}~fleet~${machine}` : null;
  }

  return `${HERDR_SESSION_PREFIX}~loose`;
}

/** `herdr-win:<tabId>`, else the synthetic `herdr-win:~[machine~]<tid>` for an untabbed pane. */
export function encodeHerdrWindowId(tabId: string | null, addr: string): string | null {
  if (tabId !== null && tabId !== '') {
    return isValidComp(tabId) ? `${HERDR_WINDOW_PREFIX}${tabId}` : null;
  }

  const parts = splitHerdrAddr(addr);

  if (!parts) {
    return null;
  }

  return parts.machine === null
    ? `${HERDR_WINDOW_PREFIX}~${parts.tid}`
    : `${HERDR_WINDOW_PREFIX}~${parts.machine}~${parts.tid}`;
}

/** Counts rejected raw ids and logs each distinct one once. */
export class RejectedIdTracker {
  private readonly seen = new Set<string>();
  private readonly log: (message: string) => void;
  count = 0;

  constructor(log: (message: string) => void = (m) => console.warn(m)) {
    this.log = log;
  }

  reject(raw: string, reason: string): void {
    this.count += 1;

    const key = raw.slice(0, 160);

    if (this.seen.has(key) || this.seen.size > 1_000) {
      return;
    }

    this.seen.add(key);
    this.log(`[rex-bridge] herdr: skipping ${reason} ${JSON.stringify(key)}`);
  }
}

/** One monotonic revision counter shared by every backend (U1). */
export class RevisionClock {
  private value: number;

  constructor(start = 1) {
    this.value = start;
  }

  next(): number {
    this.value += 1;

    return this.value;
  }

  current(): number {
    return this.value;
  }
}

export type SinkWriteResult = 'ok' | 'backpressure' | 'dropped';

/**
 * Downstream byte sink for one WS terminal stream. `write` takes raw VT bytes (the sink frames
 * and slices them), `bufferedAmount` reports the socket's queued bytes, and `onDrain` fires from
 * Bun's `drain(ws)` so withheld upstream credit can be returned.
 */
export interface TerminalSink {
  write(chunk: Uint8Array): SinkWriteResult;
  bufferedAmount(): number;
  onDrain(listener: () => void): () => void;
}
