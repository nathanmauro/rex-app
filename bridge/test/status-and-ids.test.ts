import { describe, expect, test } from 'bun:test';
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { defaultFixturesDir } from '../src/config.ts';
import {
  computeCounts,
  normalizeProgramStatus,
  normalizeSessionGroup,
  sortBlocksPulse,
} from '../src/status.ts';
import type { BlockSummary, ProcessInfo } from '../src/types.ts';

function makeBlock(overrides: Partial<BlockSummary> & { blockId: string }): BlockSummary {
  return {
    sessionId: 'session:019af8a0-1001-7000-8000-000000000001',
    windowId: 'window:019af8a0-1101-7000-8000-000000000001',
    sessionLabel: 'rex-app',
    windowLabel: 'Main',
    title: 'Pane',
    agent: 'claude',
    agentApp: 'claude-code',
    state: 'idle',
    blockedKind: null,
    progress: null,
    lastWords: '',
    cwd: '/tmp',
    repo: 'rex-app',
    branch: 'main',
    dirty: false,
    diffAdded: 0,
    diffRemoved: 0,
    ports: [],
    hasTranscript: false,
    transcriptProfile: null,
    voiceAttached: false,
    lastExit: null,
    mode2004: true,
    cols: 120,
    rows: 40,
    ownerClientId: null,
    pinned: false,
    muted: false,
    unread: false,
    unreadCount: 0,
    updatedAt: '2026-12-08T02:59:00.000Z',
    prompt: null,
    elevatedChildStatus: false,
    flavor: 'terminal',
    ...overrides,
  };
}

describe('OSC 7501 normalizer, Pulse sort, and UUIDv7 non-collision', () => {
  test('filters stale child records by owner.pid + owner.name and elevates active blocked child', () => {
    const proc: ProcessInfo = {
      lastExit: null,
      home: '/Users/dev',
      child: {
        pid: 42010,
        name: 'login',
        argv0: 'login',
        path: '/usr/bin/login',
        cwd: '/Users/dev',
      },
      foreground: {
        pid: 42155,
        name: '2.1.339',
        argv0: 'claude',
        path: '/Users/dev/.local/share/claude/versions/2.1.339',
        cwd: '/Users/dev/Developer/proj/bosun',
      },
      ancestors: [{ pid: 42018, name: 'zsh', argv0: '-zsh', path: '/bin/zsh', cwd: '/Users/dev' }],
    };

    const result = normalizeProgramStatus(
      [
        // Stale PID (process exited)
        {
          id: 'subagent-dead-pid',
          state: 'blocked',
          kind: 'permission',
          app: 'claude-code',
          updated_at: '2026-12-08T02:59:59.000Z',
          owner: { pid: 39812, name: 'node' },
        },
        // PID reused by a different process name -> stale!
        {
          id: 'subagent-wrong-name',
          state: 'blocked',
          kind: 'permission',
          app: 'claude-code',
          updated_at: '2026-12-08T02:59:58.000Z',
          owner: { pid: 42155, name: 'python3' },
        },
        // Live idle root
        {
          id: null,
          state: 'idle',
          app: 'claude-code',
          updated_at: '2026-12-08T02:59:10.000Z',
          owner: { pid: 42155, name: '2.1.339' },
        },
        // Live blocked child matching owner.pid + owner.name -> MUST elevate over idle root
        {
          id: 'subagent-watchdog-1',
          state: 'blocked',
          kind: 'question',
          app: 'claude-code',
          message: 'Use 2s handover?',
          updated_at: '2026-12-08T02:59:12.000Z',
          owner: { pid: 42155, name: '2.1.339' },
        },
      ],
      proc
    );

    expect(result.state).toBe('blocked');
    expect(result.blockedKind).toBe('question');
    expect(result.elevatedChildStatus).toBe(true);
    expect(result.agent).toBe('claude');
    expect(result.records.find((r) => r.id === 'subagent-dead-pid')?.stale).toBe(true);
    expect(result.records.find((r) => r.id === 'subagent-wrong-name')?.stale).toBe(true);
    expect(result.records.find((r) => r.id === 'subagent-watchdog-1')?.elevated).toBe(true);
  });

  test('stays idle when only a stale blocked child remains after root returns idle', () => {
    const proc: ProcessInfo = {
      lastExit: 0,
      home: '/Users/dev',
      child: null,
      foreground: { pid: 5000, name: 'zsh', argv0: '-zsh', path: '/bin/zsh', cwd: '/tmp' },
      ancestors: [],
    };

    const result = normalizeProgramStatus(
      [
        { id: null, state: 'idle', app: 'zsh', owner: { pid: 5000, name: 'zsh' } },
        {
          id: 'old-child',
          state: 'blocked',
          kind: 'permission',
          app: 'claude-code',
          owner: { pid: 4999, name: 'claude' },
        },
      ],
      proc
    );

    expect(result.state).toBe('idle');
    expect(result.elevatedChildStatus).toBe(false);
    expect(result.records.find((r) => r.id === 'old-child')?.stale).toBe(true);
  });

  test('computes canonical Pulse sort and attentionCount with shared UUIDv7 prefixes', () => {
    const sameTs = '2026-12-08T02:59:00.000Z';
    const blocks: BlockSummary[] = [
      makeBlock({
        blockId: 'block:019af8a0-0000-7000-8000-000000000009',
        state: 'idle',
        updatedAt: sameTs,
      }),
      makeBlock({
        blockId: 'block:019af8a0-0000-7000-8000-000000000002',
        state: 'working',
        updatedAt: sameTs,
      }),
      makeBlock({
        blockId: 'block:019af8a0-0000-7000-8000-000000000001',
        state: 'working',
        updatedAt: sameTs,
      }),
      makeBlock({
        blockId: 'block:019af8a0-0000-7000-8000-000000000005',
        state: 'done',
        updatedAt: sameTs,
      }),
      makeBlock({
        blockId: 'block:019af8a0-0000-7000-8000-000000000004',
        state: 'error',
        updatedAt: sameTs,
      }),
      makeBlock({
        blockId: 'block:019af8a0-0000-7000-8000-000000000003',
        state: 'blocked',
        muted: true,
        updatedAt: '2026-12-08T03:00:00.000Z',
      }),
      makeBlock({
        blockId: 'block:019af8a0-0000-7000-8000-000000000006',
        state: 'idle',
        pinned: true,
        updatedAt: sameTs,
      }),
      makeBlock({
        blockId: 'block:019af8a0-0000-7000-8000-000000000007',
        state: 'blocked',
        pinned: true,
        muted: false,
        updatedAt: sameTs,
      }),
    ];

    const sorted = sortBlocksPulse(blocks);

    expect(sorted.map((b) => b.blockId.slice(-1))).toEqual([
      '7',
      '6',
      '3',
      '4',
      '1',
      '2',
      '5',
      '9',
    ]);

    const { attentionCount, counts } = computeCounts(sorted);

    // Block 7 (pinned, blocked, unmuted) counts; block 3 (blocked, muted) excluded.
    expect(attentionCount).toBe(1);
    expect(counts.blocked).toBe(2);
    expect(counts.error).toBe(1);
    expect(counts.needsYou).toBe(3);
    expect(counts.pinned).toBe(2);
    expect(counts.all).toBe(8);
  });

  test('all 8 demo fixture blocks share UUIDv7 prefix 019af8a0 and match canonical sort', () => {
    const raw = JSON.parse(readFileSync(join(defaultFixturesDir(), 'demo-state.json'), 'utf8')) as {
      blocks: BlockSummary[];
      attentionCount: number;
    };

    expect(raw.blocks).toHaveLength(8);
    expect(new Set(raw.blocks.map((b) => b.blockId.slice(0, 14))).size).toBe(1);
    expect(new Set(raw.blocks.map((b) => b.blockId)).size).toBe(8);

    const sorted = sortBlocksPulse(raw.blocks);

    expect(sorted.map((b) => b.blockId)).toEqual(raw.blocks.map((b) => b.blockId));
    expect(computeCounts(sorted).attentionCount).toBe(raw.attentionCount);
  });

  test('normalizes nested Rex binary split layout rects into 0..1 coordinates', () => {
    const b1 = makeBlock({ blockId: 'block:019af8a0-a', state: 'blocked', title: 'Left' });
    const b2 = makeBlock({ blockId: 'block:019af8a0-b', state: 'working', title: 'TopRight' });
    const b3 = makeBlock({ blockId: 'block:019af8a0-c', state: 'idle', title: 'BottomRight' });
    const lookup = new Map([
      [b1.blockId, b1],
      [b2.blockId, b2],
      [b3.blockId, b3],
    ]);

    const group = normalizeSessionGroup(
      {
        session_id: 'session:019af8a0-1',
        label: 'work',
        revision: 3,
        active_window_id: 'window:019af8a0-1',
        windows: [
          {
            window_id: 'window:019af8a0-1',
            label: 'Main',
            focused_block_id: b1.blockId,
            layers: [
              {
                kind: 'tiled',
                layout: {
                  split: {
                    direction: 'horizontal',
                    ratio: 0.6,
                    before: { block_id: b1.blockId },
                    after: {
                      split: {
                        direction: 'vertical',
                        ratio: 0.5,
                        before: { block_id: b2.blockId },
                        after: { block_id: b3.blockId },
                      },
                    },
                  },
                },
                blocks: [
                  { block_id: b1.blockId },
                  { block_id: b2.blockId },
                  { block_id: b3.blockId },
                ],
              },
            ],
          },
        ],
      },
      lookup
    );

    const panes = group.windows[0]!.panes;

    expect(panes[0]).toMatchObject({
      blockId: b1.blockId,
      x: 0,
      y: 0,
      w: 0.6,
      h: 1,
      focused: true,
    });
    expect(panes[1]).toMatchObject({ blockId: b2.blockId, x: 0.6, y: 0, w: 0.4, h: 0.5 });
    expect(panes[2]).toMatchObject({ blockId: b3.blockId, x: 0.6, y: 0.5, w: 0.4, h: 0.5 });
  });
});
