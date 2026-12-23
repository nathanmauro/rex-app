import { afterEach, describe, expect, test } from 'bun:test';
import { appendFileSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { TranscriptIndex, TranscriptIndexRegistry } from '../src/transcript-index.ts';
import { parseClaudeJsonl, watchTranscriptFile } from '../src/transcripts.ts';
import type { ExtendedTranscriptTurn } from '../src/types-lens.ts';

const tempDirs: string[] = [];

afterEach(() => {
  while (tempDirs.length > 0) {
    rmSync(tempDirs.pop()!, { recursive: true, force: true });
  }
});

function makeTempFile(name: string, content: string): string {
  const dir = mkdtempSync(join(tmpdir(), 'rex-thinking-'));

  tempDirs.push(dir);

  const file = join(dir, name);

  writeFileSync(file, content);

  return file;
}

interface RowInput {
  uuid: string;
  msgId: string;
  content: unknown[];
  thinkingDurationMs?: number;
  stopReason?: string | null;
}

/** One assistant row the way Claude Code 2.1 writes it: one content part, duration on the row. */
function assistantRow(input: RowInput): string {
  const row: Record<string, unknown> = {
    type: 'assistant',
    uuid: input.uuid,
    timestamp: '2026-12-11T21:00:00Z',
    message: {
      id: input.msgId,
      model: 'claude-opus-5-5',
      content: input.content,
      stop_reason: input.stopReason ?? null,
    },
  };

  if (input.thinkingDurationMs !== undefined) {
    row.thinkingDurationMs = input.thinkingDurationMs;
    row.thinkingDisplay = 'updates';
  }

  return JSON.stringify(row);
}

function thinkingPart(text: string): Record<string, unknown> {
  return { type: 'thinking', thinking: text, signature: 'SIG-must-never-leak' };
}

function jsonl(rows: string[]): string {
  return `${rows.join('\n')}\n`;
}

/** Both read paths must agree: the full parser (search) and the byte index (pages, watch). */
const PARSERS: Array<[string, (content: string) => ExtendedTranscriptTurn[]]> = [
  ['parseClaudeJsonl', (content) => parseClaudeJsonl(content, 'block:t')],
  [
    'TranscriptIndex',
    (content) => {
      const index = new TranscriptIndex(makeTempFile('t.jsonl', content), 'claude');

      index.update();

      return index.readPage({ blockId: 'block:t', limit: 50 }).turns;
    },
  ],
];

describe.each(PARSERS)('Claude thinking via %s', (_name, parse) => {
  test('keeps the thinking text and its duration on the message turn', () => {
    const turns = parse(
      jsonl([
        assistantRow({
          uuid: 'a1',
          msgId: 'm1',
          content: [thinkingPart('Checking the bridge first.\n\n')],
          thinkingDurationMs: 1200,
          stopReason: 'end_turn',
        }),
        assistantRow({
          uuid: 'a2',
          msgId: 'm1',
          content: [{ type: 'text', text: 'Done.' }],
          stopReason: 'end_turn',
        }),
      ])
    );

    expect(turns).toHaveLength(1);
    expect(turns[0]!.text).toBe('Done.');
    expect(turns[0]!.thinking).toBe('Checking the bridge first.');
    expect(turns[0]!.thinkingMs).toBe(1200);
    expect(JSON.stringify(turns)).not.toContain('SIG-must-never-leak');
  });

  test('reports the duration with null text when the transcript kept none', () => {
    const turns = parse(
      jsonl([
        assistantRow({
          uuid: 'a1',
          msgId: 'm1',
          content: [thinkingPart('')],
          thinkingDurationMs: 5250,
          stopReason: 'tool_use',
        }),
        assistantRow({
          uuid: 'a2',
          msgId: 'm1',
          content: [{ type: 'tool_use', id: 'tu1', name: 'Bash', input: { command: 'ls' } }],
          stopReason: 'tool_use',
        }),
      ])
    );

    expect(turns).toHaveLength(1);
    expect(turns[0]!.thinking).toBeNull();
    expect(turns[0]!.thinkingMs).toBe(5250);
    expect(turns[0]!.tools.map((t) => t.name)).toEqual(['Bash']);
  });

  test('a thinking-only message is a streaming turn of its own', () => {
    const turns = parse(
      jsonl([
        assistantRow({
          uuid: 'a1',
          msgId: 'm1',
          content: [thinkingPart('Working out the layout.')],
          thinkingDurationMs: 300,
        }),
      ])
    );

    expect(turns).toHaveLength(1);
    expect(turns[0]!.turnId).toBe('turn:m1');
    expect(turns[0]!.role).toBe('assistant');
    expect(turns[0]!.text).toBe('');
    expect(turns[0]!.streaming).toBe(true);
    expect(turns[0]!.thinking).toBe('Working out the layout.');
  });

  test('joins several thinking parts with a blank line and adds their durations', () => {
    const turns = parse(
      jsonl([
        assistantRow({
          uuid: 'a1',
          msgId: 'm1',
          content: [thinkingPart('First pass.')],
          thinkingDurationMs: 1000,
        }),
        assistantRow({
          uuid: 'a2',
          msgId: 'm1',
          content: [{ type: 'redacted_thinking', data: 'opaque' }],
          thinkingDurationMs: 500,
        }),
        assistantRow({
          uuid: 'a3',
          msgId: 'm1',
          content: [thinkingPart('Second pass.')],
          thinkingDurationMs: 250,
          stopReason: 'end_turn',
        }),
      ])
    );

    expect(turns).toHaveLength(1);
    expect(turns[0]!.thinking).toBe('First pass.\n\nSecond pass.');
    expect(turns[0]!.thinkingMs).toBe(1750);
    expect(turns[0]!.streaming).toBe(false);
    expect(JSON.stringify(turns)).not.toContain('opaque');
  });

  test('redacts secrets in thinking the way it redacts turn text', () => {
    const turns = parse(
      jsonl([
        assistantRow({
          uuid: 'a1',
          msgId: 'm1',
          content: [thinkingPart('The key is sk-ant-abcdefghijklmnop1234, keep it out.')],
          stopReason: 'end_turn',
        }),
      ])
    );

    expect(turns[0]!.thinking).toBe('The key is [REDACTED], keep it out.');
    expect(turns[0]!.thinkingMs).toBeNull();
  });

  test('caps long thinking at the turn text byte cap', () => {
    const turns = parse(
      jsonl([
        assistantRow({
          uuid: 'a1',
          msgId: 'm1',
          content: [thinkingPart('x'.repeat(200 * 1024))],
          stopReason: 'end_turn',
        }),
      ])
    );

    expect(Buffer.byteLength(turns[0]!.thinking!, 'utf8')).toBeLessThanOrEqual(64 * 1024);
  });

  test('leaves both fields off turns that never thought', () => {
    const turns = parse(
      jsonl([
        assistantRow({
          uuid: 'a1',
          msgId: 'm1',
          content: [{ type: 'text', text: 'Plain answer.' }],
          stopReason: 'end_turn',
        }),
      ])
    );

    expect('thinking' in turns[0]!).toBe(false);
    expect('thinkingMs' in turns[0]!).toBe(false);
  });
});

describe('watchTranscriptFile with thinking', () => {
  test('a thinking row appends a turn and the later text updates the same turn', async () => {
    const file = makeTempFile(
      'watch.jsonl',
      jsonl([
        JSON.stringify({
          type: 'user',
          uuid: 'u1',
          timestamp: '2026-12-11T21:00:00Z',
          message: { content: 'go' },
        }),
      ])
    );
    const appended: ExtendedTranscriptTurn[] = [];
    const updated: ExtendedTranscriptTurn[] = [];
    const stop = watchTranscriptFile(
      'block:w',
      {
        source: 'claude',
        profilePath: '~/.claude',
        sessionFile: file,
        displayFile: '~/.claude/projects/watch.jsonl',
        sessionId: 'watch',
      },
      {
        onAppend: (turns) => appended.push(...turns),
        onUpdate: (turn) => updated.push(turn),
      },
      { indexes: new TranscriptIndexRegistry(), pollIntervalMs: 60 }
    );

    try {
      appendFileSync(
        file,
        jsonl([
          assistantRow({
            uuid: 'a1',
            msgId: 'm1',
            content: [thinkingPart('Reading the screen.')],
            thinkingDurationMs: 900,
          }),
        ])
      );
      await Bun.sleep(250);

      expect(appended.map((t) => t.turnId)).toEqual(['turn:m1']);
      expect(appended[0]!.text).toBe('');
      expect(appended[0]!.streaming).toBe(true);
      expect(appended[0]!.thinking).toBe('Reading the screen.');
      expect(updated).toHaveLength(0);

      appendFileSync(
        file,
        jsonl([
          assistantRow({
            uuid: 'a2',
            msgId: 'm1',
            content: [{ type: 'text', text: 'The spinner says Seasoning.' }],
            stopReason: 'end_turn',
          }),
        ])
      );
      await Bun.sleep(250);

      const last = updated[updated.length - 1]!;

      expect(appended).toHaveLength(1);
      expect(last.turnId).toBe('turn:m1');
      expect(last.text).toBe('The spinner says Seasoning.');
      expect(last.streaming).toBe(false);
      expect(last.thinking).toBe('Reading the screen.');
      expect(last.thinkingMs).toBe(900);
    } finally {
      stop();
    }
  });
});
