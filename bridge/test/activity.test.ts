import { describe, expect, test } from 'bun:test';
import {
  parseAgentActivity,
  parseElapsedMs,
  sameActivity,
  settleActivity,
} from '../src/activity.ts';

const NOW = 1_800_000_000_000;

/** A real Claude Code screen tail, read from a working Herdr pane on 2026-12-11. */
const REAL_TAIL = [
  '✽ Seasoning… (8m 23s · ↓ 47.7k tokens · thought for 1s)',
  '  ⎿  Tip: State an outcome ("keep the site fast") instead of a task.',
  'g1 Pixel 7 Pro simulator testi… ‹ g2 ‹ g3 ‹ g4 ‹ g5 ‹ g6 ‹ g7 ‹ ● g8 (you)       [8 gens · 1d] [-]',
  '',
  '────────────────────────────────────────────────────────────────────',
  '❯ ',
  '────────────────────────────────────────────────────────────────────',
  '  rex-app main mythos xhigh 198.4k/1M 21:51 $5.71',
  '  -- INSERT -- ⏵⏵ bypass permissions on (shift+tab to cycle)',
].join('\n');

describe('parseAgentActivity', () => {
  test('reads the real screen tail', () => {
    expect(parseAgentActivity(REAL_TAIL, NOW)).toEqual({
      verb: 'Seasoning',
      sinceMs: NOW - (8 * 60 + 23) * 1000,
      detail: '↓ 47.7k tokens · thought for 1s',
    });
  });

  test('a line with no parenthetical has no time and no detail', () => {
    expect(parseAgentActivity('some output\n✻ Pontificating…\n❯ ', NOW)).toEqual({
      verb: 'Pontificating',
      sinceMs: null,
      detail: null,
    });
  });

  test('drops key hints and keeps the rest', () => {
    const screen = '· Thinking… (12s · esc to interrupt · ctrl+t to show todos · ↑ 1.2k tokens)';

    expect(parseAgentActivity(screen, NOW)).toEqual({
      verb: 'Thinking',
      sinceMs: NOW - 12_000,
      detail: '↑ 1.2k tokens',
    });
  });

  test('a parenthetical of only hints leaves detail null', () => {
    expect(parseAgentActivity('✳ Brewing… (esc to interrupt)', NOW)).toEqual({
      verb: 'Brewing',
      sinceMs: null,
      detail: null,
    });
  });

  test('reads hours', () => {
    const activity = parseAgentActivity('✶ Compiling notes… (1h 2m 3s · thinking)', NOW);

    expect(activity).toEqual({
      verb: 'Compiling notes',
      sinceMs: NOW - 3_723_000,
      detail: 'thinking',
    });
  });

  test('a line cut off by a narrow pane still reads', () => {
    const activity = parseAgentActivity('✢ Seasoning… (2m 13s · ↓ 47.7k tok', NOW);

    expect(activity).toEqual({
      verb: 'Seasoning',
      sinceMs: NOW - 133_000,
      detail: '↓ 47.7k tok',
    });
  });

  test('the finished line is not activity', () => {
    expect(parseAgentActivity('✻ Baked for 1m 4s\n❯ ', NOW)).toBeNull();
  });

  test('ordinary output does not match', () => {
    const screen = [
      '  Reading 1 file, running 6 shell commands…',
      '⏺ Loading… the rest of the config',
      '* not capitalised…',
      'Seasoning… (8s)',
      '✽Seasoning… (8s)',
      '  ✽ Seasoning… (8s)',
      '- Seasoning… (8s)',
    ].join('\n');

    expect(parseAgentActivity(screen, NOW)).toBeNull();
  });

  test('takes the lowest spinner line and ignores lines above the scan window', () => {
    const filler = Array.from({ length: 30 }, (_, i) => `line ${i}`);
    const high = ['✽ Old… (1s)', ...filler].join('\n');
    const two = '✽ Older… (9s)\nout\n✽ Newer… (2s)\n❯ ';

    expect(parseAgentActivity(high, NOW)).toBeNull();
    expect(parseAgentActivity(two, NOW)?.verb).toBe('Newer');
  });
});

describe('parseElapsedMs', () => {
  test('reads each unit and rejects other text', () => {
    expect(parseElapsedMs('8s')).toBe(8_000);
    expect(parseElapsedMs('2m 13s')).toBe(133_000);
    expect(parseElapsedMs('3m')).toBe(180_000);
    expect(parseElapsedMs('1h 2m 3s')).toBe(3_723_000);
    expect(parseElapsedMs('thought for 3s')).toBeNull();
    expect(parseElapsedMs('')).toBeNull();
  });
});

describe('settleActivity', () => {
  const base = { verb: 'Seasoning', sinceMs: NOW, detail: '↓ 1k tokens' };

  test('keeps the first sinceMs across one-second drift', () => {
    const next = { verb: 'Seasoning', sinceMs: NOW + 1_000, detail: '↓ 2k tokens' };

    expect(settleActivity(base, next)).toEqual({ ...next, sinceMs: NOW });
  });

  test('takes the new sinceMs when a new stretch of work starts', () => {
    const next = { verb: 'Seasoning', sinceMs: NOW + 60_000, detail: null };

    expect(settleActivity(base, next)).toEqual(next);
  });

  test('passes nulls through', () => {
    expect(settleActivity(base, null)).toBeNull();
    expect(settleActivity(null, base)).toEqual(base);
  });

  test('sameActivity compares all three fields', () => {
    expect(sameActivity(base, { ...base })).toBe(true);
    expect(sameActivity(base, { ...base, detail: null })).toBe(false);
    expect(sameActivity(null, null)).toBe(true);
    expect(sameActivity(base, null)).toBe(false);
  });
});
