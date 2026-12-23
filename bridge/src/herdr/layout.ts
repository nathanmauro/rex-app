// Async `herdr-app ls | status | do` through the shared ProcPool: spaces/tabs layout,
// desktop focus, and the few allowlisted desktop verbs. argv arrays only, never a shell.

import { existsSync } from 'node:fs';
import { homedir } from 'node:os';
import { join } from 'node:path';
import type { ProcPool, ProcResult } from '../proc.ts';
import { BridgeError, redactSecrets } from '../types.ts';

export interface HerdrPaneLayout {
  spaceId: string;
  spaceName: string;
  tabId: string;
  tabName: string;
  tabIndex: number;
  paneIndex: number;
  paneCount: number;
  app: string | null;
  machine: string | null;
  active: boolean;
}

export interface HerdrLayout {
  byTerminal: Map<string, HerdrPaneLayout>;
  spaceOrder: string[];
}

export interface HerdrDesktopStatus {
  terminal: string | null;
  spaceId: string | null;
  tabId: string | null;
}

export const HERDR_APP_VERBS: ReadonlySet<string> = new Set([
  'tab.new',
  'pane.focus',
  'agent.focus',
]);

function str(value: unknown): string | null {
  return typeof value === 'string' && value !== '' ? value : null;
}

/** Parses `herdr-app ls`. Remote spaces key their terminals as `machine/tid` like core does. */
export function parseHerdrAppLs(stdout: string): HerdrLayout | null {
  let raw: unknown;

  try {
    raw = JSON.parse(stdout);
  } catch {
    return null;
  }

  const spaces = (raw as { spaces?: unknown })?.spaces;

  if (!Array.isArray(spaces)) {
    return null;
  }

  const byTerminal = new Map<string, HerdrPaneLayout>();
  const spaceOrder: string[] = [];

  for (const spaceEntry of spaces) {
    const space = spaceEntry as Record<string, unknown>;
    const spaceId = str(space?.id);

    if (!spaceId) {
      continue;
    }

    spaceOrder.push(spaceId);

    const machine = str(space.machine);
    const tabs = Array.isArray(space.tabs) ? space.tabs : [];

    tabs.forEach((tabEntry, tabIndex) => {
      const tab = tabEntry as Record<string, unknown>;
      const tabId = str(tab?.id);

      if (!tabId) {
        return;
      }

      const panes = Array.isArray(tab.terminals) ? tab.terminals : [];

      panes.forEach((paneEntry, paneIndex) => {
        const pane =
          typeof paneEntry === 'string'
            ? { terminal: paneEntry }
            : (paneEntry as Record<string, unknown>);
        const terminal = str(pane?.terminal);

        if (!terminal) {
          return;
        }

        const addr = machine && !terminal.includes('/') ? `${machine}/${terminal}` : terminal;

        byTerminal.set(addr, {
          spaceId,
          spaceName: String(space.name ?? ''),
          tabId,
          tabName: String(tab.name ?? ''),
          tabIndex,
          paneIndex,
          paneCount: panes.length,
          app: str(pane.app),
          machine,
          active: tab.active === true,
        });
      });
    });
  }

  return { byTerminal, spaceOrder };
}

/** Parses `herdr-app status`; `agent` is the focused terminal address. */
export function parseHerdrAppStatus(stdout: string): HerdrDesktopStatus | null {
  let raw: unknown;

  try {
    raw = JSON.parse(stdout);
  } catch {
    return null;
  }

  if (!raw || typeof raw !== 'object') {
    return null;
  }

  const rec = raw as Record<string, unknown>;

  return {
    terminal: str(rec.agent) ?? str(rec.terminal),
    spaceId: str(rec.space),
    tabId: str(rec.tab),
  };
}

export function defaultHerdrAppBin(env: Record<string, string | undefined> = process.env): string {
  if (env.REX_HERDR_APP_BIN && env.REX_HERDR_APP_BIN.trim() !== '') {
    return env.REX_HERDR_APP_BIN.trim();
  }

  const local = join(env.HOME || homedir(), '.local/bin/herdr-app');

  return existsSync(local) ? local : 'herdr-app';
}

export class HerdrAppClient {
  private readonly bin: string;
  private readonly pool: ProcPool;
  private readonly timeoutMs: number;
  spawns = 0;

  constructor(bin: string, pool: ProcPool, timeoutMs = 3_000) {
    this.bin = bin;
    this.pool = pool;
    this.timeoutMs = timeoutMs;
  }

  private run(args: string[], dedupeKey?: string): Promise<ProcResult> {
    this.spawns += 1;

    return this.pool.run({
      argv: [this.bin, ...args],
      timeoutMs: this.timeoutMs,
      maxStdoutBytes: 1024 * 1024,
      dedupeKey,
    });
  }

  async ls(): Promise<HerdrLayout | null> {
    const res = await this.run(['ls'], 'herdr-app:ls');

    return res.ok ? parseHerdrAppLs(res.stdout) : null;
  }

  async status(): Promise<HerdrDesktopStatus | null> {
    const res = await this.run(['status'], 'herdr-app:status');

    return res.ok ? parseHerdrAppStatus(res.stdout) : null;
  }

  /** Runs an allowlisted verb with all parameters in one JSON argument (no flag injection). */
  async doVerb(verb: string, payload: Record<string, unknown>): Promise<Record<string, unknown>> {
    if (!HERDR_APP_VERBS.has(verb)) {
      throw new BridgeError('verb_not_allowed', `Herdr app verb '${verb}' is not allowlisted.`);
    }

    const res = await this.run(['do', verb, JSON.stringify(payload)]);

    if (res.spawnError === 'ENOENT') {
      throw new BridgeError('rex_unavailable', 'herdr-app is not installed.', {
        details: { backend: 'herdr' },
      });
    }

    let parsed: Record<string, unknown> = {};

    try {
      const maybe = JSON.parse(res.stdout) as unknown;

      if (maybe && typeof maybe === 'object' && !Array.isArray(maybe)) {
        parsed = maybe as Record<string, unknown>;
      }
    } catch {
      // Some verbs succeed with empty stdout.
    }

    if (!res.ok || parsed.error) {
      const detail = redactSecrets(
        typeof parsed.error === 'string' ? parsed.error : `${verb} failed (exit ${res.code})`
      ).slice(0, 200);

      throw new BridgeError('rex_unavailable', detail, {
        details: { backend: 'herdr', reason: res.timedOut ? 'timeout' : 'failed' },
      });
    }

    return parsed;
  }
}
