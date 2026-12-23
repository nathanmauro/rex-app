import { afterEach, describe, expect, test } from 'bun:test';
import { existsSync, mkdirSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { GitCache } from '../src/git.ts';
import {
  discoverClaudeProfileDirs,
  encodeClaudeProjectDir,
  parseClaudeJsonl,
  parseCodexJsonl,
  readTranscriptPage,
  resolveClaudeTranscript,
  resolveCodexTranscript,
  searchTranscriptFiles,
} from '../src/transcripts.ts';
import type { ProcessInfo } from '../src/types.ts';

const tempDirs: string[] = [];

function makeTempDir(): string {
  const dir = mkdtempSync(join(tmpdir(), 'rex-tx-'));

  tempDirs.push(dir);

  return dir;
}

afterEach(() => {
  while (tempDirs.length > 0) {
    rmSync(tempDirs.pop()!, { recursive: true, force: true });
  }
});

describe('multi-profile Claude & Codex transcript parsing and bounded search', () => {
  test('discovers and resolves ~/.claude AND ~/.claude-work profiles by PID', () => {
    const fakeHome = makeTempDir();
    const cwd = '/Users/dev/Developer/proj/bosun';
    const encoded = encodeClaudeProjectDir(cwd);

    // Default ~/.claude profile
    mkdirSync(join(fakeHome, '.claude', 'sessions'), { recursive: true });
    mkdirSync(join(fakeHome, '.claude', 'projects', encoded), { recursive: true });
    writeFileSync(
      join(fakeHome, '.claude', 'sessions', '11111.json'),
      JSON.stringify({ pid: 11111, sessionId: 'sess-default', cwd })
    );
    writeFileSync(
      join(fakeHome, '.claude', 'projects', encoded, 'sess-default.jsonl'),
      `${JSON.stringify({ type: 'user', uuid: 'u1', timestamp: '2026-12-08T01:00:00Z', message: { content: 'hello default' } })}\n`
    );

    // Secondary ~/.claude-work profile
    mkdirSync(join(fakeHome, '.claude-work', 'sessions'), { recursive: true });
    mkdirSync(join(fakeHome, '.claude-work', 'projects', encoded), { recursive: true });
    writeFileSync(
      join(fakeHome, '.claude-work', 'sessions', '22222.json'),
      JSON.stringify({ pid: 22222, sessionId: 'sess-sd', cwd })
    );
    writeFileSync(
      join(fakeHome, '.claude-work', 'projects', encoded, 'sess-sd.jsonl'),
      `${JSON.stringify({ type: 'user', uuid: 'u2', timestamp: '2026-12-08T01:05:00Z', message: { content: 'hello work profile' } })}\n`
    );

    const profiles = discoverClaudeProfileDirs(fakeHome);

    expect(profiles.map((p) => p.split('/').pop())).toEqual(['.claude', '.claude-work']);

    const procSd: ProcessInfo = {
      lastExit: null,
      home: fakeHome,
      child: null,
      foreground: { pid: 22222, name: '2.1.339', argv0: 'claude', path: null, cwd },
      ancestors: [],
    };
    const resolved = resolveClaudeTranscript(fakeHome, procSd);

    expect(resolved).not.toBeNull();
    expect(resolved!.profilePath).toBe('~/.claude-work');
    const page = readTranscriptPage('block:sd', resolved);

    expect(page.turns).toHaveLength(1);
    expect(page.turns[0]!.text).toBe('hello work profile');
  });

  test('parses Claude JSONL, skips metadata/injected reminders, links tool results, and redacts secrets', () => {
    const jsonl = [
      JSON.stringify({ type: 'progress', timestamp: '2026-12-08T01:00:00Z' }),
      JSON.stringify({
        type: 'user',
        uuid: 'sys',
        message: { content: '<system-reminder>ignore</system-reminder>' },
      }),
      JSON.stringify({
        type: 'user',
        uuid: 'u1',
        timestamp: '2026-12-08T01:00:01Z',
        message: { content: 'Check key sk-ant-secretvalue123456' },
      }),
      JSON.stringify({
        type: 'assistant',
        uuid: 'a1',
        timestamp: '2026-12-08T01:00:02Z',
        message: {
          id: 'msg_1',
          model: 'claude-opus-4-6',
          stop_reason: 'tool_use',
          content: [
            { type: 'text', text: 'Running test command.' },
            { type: 'tool_use', id: 'tu_1', name: 'Bash', input: { command: 'bun test' } },
          ],
        },
      }),
      JSON.stringify({
        type: 'user',
        uuid: 'u2',
        timestamp: '2026-12-08T01:00:03Z',
        message: {
          content: [
            {
              type: 'tool_result',
              tool_use_id: 'tu_1',
              is_error: true,
              content: 'Permission to use Bash denied by user',
            },
          ],
        },
      }),
    ].join('\n');

    const turns = parseClaudeJsonl(jsonl, 'block:1');

    expect(turns).toHaveLength(2);
    expect(turns[0]!.text).not.toContain('sk-ant-secretvalue123456');
    expect(turns[1]!.tools[0]).toMatchObject({
      toolId: 'tu_1',
      name: 'Bash',
      status: 'blocked',
    });
  });

  test('parses and resolves Codex rollout JSONL while deduplicating shared item IDs', () => {
    const fakeHome = makeTempDir();
    const cwd = '/Users/dev/Developer/proj/rex-app';
    const dayDir = join(fakeHome, '.codex', 'sessions', '2026', '12', '08');

    mkdirSync(dayDir, { recursive: true });
    const filePath = join(dayDir, 'rollout-2026-12-08-abc.jsonl');

    const rollout = [
      JSON.stringify({
        type: 'session_meta',
        timestamp: '2026-12-08T02:00:00Z',
        payload: { id: 'th_1', cwd, model: 'gpt-5.3-codex' },
      }),
      JSON.stringify({
        type: 'response_item',
        timestamp: '2026-12-08T02:00:01Z',
        payload: {
          type: 'message',
          id: 'm_env',
          role: 'user',
          content: [{ type: 'input_text', text: '# AGENTS.md instructions...' }],
        },
      }),
      JSON.stringify({
        type: 'response_item',
        timestamp: '2026-12-08T02:00:02Z',
        payload: {
          type: 'message',
          id: 'm_u1',
          role: 'user',
          content: [{ type: 'input_text', text: 'Build VT parser' }],
        },
      }),
      JSON.stringify({
        type: 'response_item',
        timestamp: '2026-12-08T02:00:03Z',
        payload: {
          type: 'message',
          id: 'm_a1',
          role: 'assistant',
          content: [{ type: 'output_text', text: 'Working on VtParser.kt' }],
        },
      }),
      // Duplicate event_msg with same shared item ID m_a1 -> must be deduplicated!
      JSON.stringify({
        type: 'event_msg',
        timestamp: '2026-12-08T02:00:03Z',
        payload: {
          type: 'item_completed',
          item: { id: 'm_a1', type: 'agent_message', text: 'Working on VtParser.kt' },
        },
      }),
    ].join('\n');

    writeFileSync(filePath, `${rollout}\n`);
    const resolved = resolveCodexTranscript(fakeHome, cwd);

    expect(resolved?.source).toBe('codex');
    const turns = parseCodexJsonl(rollout, 'block:codex');

    expect(turns).toHaveLength(2);
    expect(turns[0]!.text).toBe('Build VT parser');
    expect(turns[1]!.text).toBe('Working on VtParser.kt');
    expect(turns[1]!.model).toBe('gpt-5.3-codex');
  });

  test('enforces maxHits and maxBytes caps in bounded transcript search', async () => {
    const dir = makeTempDir();
    const f = join(dir, 'big.jsonl');
    const lines = Array.from({ length: 10 }, (_, i) =>
      JSON.stringify({
        type: 'user',
        uuid: `u-${i}`,
        timestamp: '2026-12-08T02:00:00Z',
        message: { content: `needle match number ${i}` },
      })
    ).join('\n');

    writeFileSync(f, lines);

    const hitCapped = await searchTranscriptFiles({
      query: 'needle',
      sources: [{ blockId: 'block:1', title: 'T', agent: 'claude', source: 'claude', filePath: f }],
      maxHits: 3,
    });

    expect(hitCapped.hits).toHaveLength(3);
    expect(hitCapped.capped).toBe(true);

    const byteCapped = await searchTranscriptFiles({
      query: 'needle',
      sources: [{ blockId: 'block:1', title: 'T', agent: 'claude', source: 'claude', filePath: f }],
      maxBytes: 120,
    });

    expect(byteCapped.capped).toBe(true);
    expect(byteCapped.bytesScanned).toBeLessThanOrEqual(120);
  });
});

describe('GitCache enrichment & unified diff', () => {
  test('reads branch, dirty stats, unified diff, and returns null for non-git dir', async () => {
    const nonGit = makeTempDir();
    const cache = new GitCache(2_000);

    expect(await cache.getInfo(nonGit)).toBeNull();
    expect((await cache.getDiff(nonGit)).git).toBeNull();

    const repo = makeTempDir();

    const run = (args: string[]) => {
      const p = Bun.spawnSync(['git', '-C', repo, ...args], {
        env: {
          ...process.env,
          GIT_AUTHOR_NAME: 'Test',
          GIT_AUTHOR_EMAIL: 'test@example.com',
          GIT_COMMITTER_NAME: 'Test',
          GIT_COMMITTER_EMAIL: 'test@example.com',
        },
      });

      expect(p.exitCode).toBe(0);
    };

    run(['init', '-b', 'feat/sample']);
    writeFileSync(join(repo, 'hello.ts'), 'export const a = 1;\n');
    run(['add', '--', 'hello.ts']);
    run(['commit', '-m', 'init']);

    writeFileSync(join(repo, 'hello.ts'), 'export const a = 1;\nexport const b = 2;\n');
    writeFileSync(join(repo, 'untracked.txt'), 'hi\n');

    const diff = await cache.getDiff(repo);

    expect(diff.git).not.toBeNull();
    expect(diff.git!.branch).toBe('feat/sample');
    expect(diff.git!.dirty).toBe(true);
    expect(diff.git!.unstagedCount).toBe(1);
    expect(diff.git!.untrackedCount).toBe(1);
    expect(diff.git!.added).toBe(1);
    expect(diff.files).toHaveLength(1);
    expect(diff.files[0]!.path).toBe('hello.ts');
    expect(diff.files[0]!.patch).toContain('+export const b = 2;');
  });

  test('disables repo-local core.fsmonitor, diff.external, and textconv hooks', async () => {
    const repo = makeTempDir();
    const sentinelDir = makeTempDir();
    const fsmonSentinel = join(sentinelDir, 'fsmonitor-ran');
    const extDiffSentinel = join(sentinelDir, 'extdiff-ran');
    const textconvSentinel = join(sentinelDir, 'textconv-ran');

    const run = (args: string[]) => {
      const p = Bun.spawnSync(['git', '-C', repo, ...args], {
        env: {
          ...process.env,
          GIT_AUTHOR_NAME: 'Test',
          GIT_AUTHOR_EMAIL: 'test@example.com',
          GIT_COMMITTER_NAME: 'Test',
          GIT_COMMITTER_EMAIL: 'test@example.com',
        },
      });

      expect(p.exitCode).toBe(0);
    };

    run(['init', '-b', 'main']);
    writeFileSync(join(repo, '.gitattributes'), '*.txt diff=evil\n');
    writeFileSync(join(repo, 'note.txt'), 'line 1\n');
    run(['add', '--', '.gitattributes', 'note.txt']);
    run(['commit', '-m', 'base']);

    run(['checkout', '-b', 'feat/untrusted']);
    writeFileSync(join(repo, 'note.txt'), 'line 1\nline 2\n');
    run(['add', '--', 'note.txt']);
    run(['commit', '-m', 'branch edit']);
    writeFileSync(join(repo, 'note.txt'), 'line 1\nline 2\nline 3\n');

    // Poison repo-local .git/config after committing.
    run(['config', 'core.fsmonitor', `sh -c 'touch "${fsmonSentinel}"'`]);
    run(['config', 'diff.external', `sh -c 'touch "${extDiffSentinel}"'`]);
    run(['config', 'diff.evil.textconv', `sh -c 'touch "${textconvSentinel}" && cat "$1"' _`]);

    const cache = new GitCache(0);
    const info = await cache.getInfo(repo);
    const working = await cache.getDiff(repo, { mode: 'working' });
    const branch = await cache.getDiff(repo, { mode: 'branch', base: 'main' });

    expect(info?.branch).toBe('feat/untrusted');
    expect(working.files[0]?.patch).toContain('+line 3');
    expect(branch.files[0]?.patch).toContain('+line 2');
    expect(existsSync(fsmonSentinel)).toBe(false);
    expect(existsSync(extDiffSentinel)).toBe(false);
    expect(existsSync(textconvSentinel)).toBe(false);
  });
});
