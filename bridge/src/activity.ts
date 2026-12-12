// Reads an agent's live working line off its screen: Claude Code's spinner row, e.g.
// `✽ Seasoning… (8m 23s · ↓ 47.7k tokens · thought for 1s)`.

import type { BlockActivity } from './types.ts';

/**
 * How far up from the bottom to look. Below the spinner Claude Code draws a tip, the prompt box,
 * its status lines and a background-agent list that grows by one line per agent.
 */
export const ACTIVITY_SCAN_LINES = 20;

/**
 * A new `sinceMs` within this much of the old one is the same stretch of work: the elapsed time
 * on screen has one-second steps and the read itself takes time.
 */
export const ACTIVITY_SINCE_TOLERANCE_MS = 5_000;

/** The glyphs Claude Code cycles through in front of its working verb. */
const SPINNER_GLYPHS = '·✢✳✶✻✽*✺✷✸✹∗⋆';

/**
 * Glyph at column 0, one space, a capitalised verb or short phrase, the ellipsis, then nothing
 * or a parenthetical. The closing paren is optional because a narrow pane cuts the line.
 */
const SPINNER_LINE_RE = new RegExp(
  `^[${SPINNER_GLYPHS}] (\\p{Lu}[^…()\\n]{0,59}?)…(?:\\s*\\((.*?)\\)?)?\\s*$`,
  'u'
);

const ELAPSED_RE = /^(?:(\d+)h)?\s*(?:(\d+)m)?\s*(?:(\d+)s)?$/;

/** Key hints such as `esc to interrupt` or `ctrl+t to show todos`. */
const HINT_RE = /^(?:esc|ctrl|shift|alt|option|opt|cmd|meta|tab|enter|⌥|⌃|⇧|⌘)\S* to \S/i;

/** Parses `8s`, `2m 13s` or `1h 2m 3s` into ms; null for anything else. */
export function parseElapsedMs(text: string): number | null {
  const match = ELAPSED_RE.exec(text.trim());

  if (!match || (!match[1] && !match[2] && !match[3])) {
    return null;
  }

  const hours = Number(match[1] ?? 0);
  const minutes = Number(match[2] ?? 0);
  const seconds = Number(match[3] ?? 0);

  return ((hours * 60 + minutes) * 60 + seconds) * 1000;
}

function parseSpinnerLine(line: string, nowMs: number): BlockActivity | null {
  const match = SPINNER_LINE_RE.exec(line.trimEnd());

  if (!match) {
    return null;
  }

  const verb = match[1]!.trim();
  const inner = match[2] ?? '';
  const details: string[] = [];
  let elapsedMs: number | null = null;

  for (const rawPart of inner.split('·')) {
    const part = rawPart.trim();

    if (!part || HINT_RE.test(part)) {
      continue;
    }

    const partMs = elapsedMs === null ? parseElapsedMs(part) : null;

    if (partMs !== null) {
      elapsedMs = partMs;
    } else {
      details.push(part);
    }
  }

  return {
    verb,
    sinceMs: elapsedMs === null ? null : nowMs - elapsedMs,
    detail: details.length > 0 ? details.join(' · ') : null,
  };
}

/**
 * Finds the agent's working line in a screen's text, searching up from the bottom. Null when
 * the agent is not showing one; a finished line such as `✻ Baked for 1m 4s` has no ellipsis
 * and does not count.
 */
export function parseAgentActivity(screen: string, nowMs: number): BlockActivity | null {
  const lines = screen.split('\n');
  const firstLine = Math.max(0, lines.length - ACTIVITY_SCAN_LINES);

  for (let i = lines.length - 1; i >= firstLine; i -= 1) {
    const activity = parseSpinnerLine(lines[i]!, nowMs);

    if (activity) {
      return activity;
    }
  }

  return null;
}

/**
 * Keeps the earlier `sinceMs` while the same stretch of work goes on, so a poll does not move it
 * by a second each time and emit an update for nothing. A jump past the tolerance is a new turn.
 */
export function settleActivity(
  prev: BlockActivity | null,
  next: BlockActivity | null
): BlockActivity | null {
  if (!prev || !next || prev.sinceMs === null || next.sinceMs === null) {
    return next;
  }

  if (Math.abs(next.sinceMs - prev.sinceMs) > ACTIVITY_SINCE_TOLERANCE_MS) {
    return next;
  }

  return { ...next, sinceMs: prev.sinceMs };
}

/** Deep-equal for the three activity fields. */
export function sameActivity(a: BlockActivity | null, b: BlockActivity | null): boolean {
  if (a === null || b === null) {
    return a === b;
  }

  return a.verb === b.verb && a.sinceMs === b.sinceMs && a.detail === b.detail;
}
