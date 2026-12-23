import { Database } from 'bun:sqlite';
import { afterEach, describe, expect, test } from 'bun:test';
import {
  appendFileSync,
  closeSync,
  mkdirSync,
  mkdtempSync,
  openSync,
  readFileSync,
  realpathSync,
  renameSync,
  rmSync,
  statSync,
  symlinkSync,
  unlinkSync,
  utimesSync,
  writeFileSync,
  writeSync,
} from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { extractCommandsResponse } from '../src/commands.ts';
import { GitCache } from '../src/git.ts';
import {
  buildLineageResponse,
  extractVerdictAndSummary,
  resolveLineageAgentTranscript,
  STALE_WORKFLOW_MS,
} from '../src/lineage.ts';
import { MediaService, sniffImageMime } from '../src/media.ts';
import { createLensRouter, type BlockContext } from '../src/routes-lens.ts';
import {
  DEFAULT_MAX_PAGE_READ_BYTES,
  TranscriptIndex,
  TranscriptIndexRegistry,
} from '../src/transcript-index.ts';
import {
  decodeAgyToolArgs,
  discoverAntigravityRoots,
  normalizeAgyMediaUri,
  parseAntigravityJsonl,
  resolveAntigravityTranscript,
} from '../src/transcripts-agy.ts';
import {
  dedupeClaudeProjectDirs,
  encodeClaudeProjectDir,
  MAX_FIRST_LINE_BYTES,
  parseClaudeJsonl,
  parseCodexJsonl,
  readFirstLineBounded,
  readTranscriptPage,
  resolveClaudeTranscript,
  resolveCodexTranscript,
  watchTranscriptFile,
} from '../src/transcripts.ts';
import type { DiffResponse, ProcessInfo } from '../src/types.ts';
import { AGENT_ID_RE, LensError } from '../src/types-lens.ts';

const tempDirs: string[] = [];

// Minimal valid raster magic headers + payloads for magic-byte sniffing tests.
const SAMPLE_PNG = readFileSync(
  resolve(import.meta.dir, '../../shared/fixtures/demo-image-sample.png')
);
const SAMPLE_JPEG = Buffer.from([
  0xff, 0xd8, 0xff, 0xe0, 0x00, 0x10, 0x4a, 0x46, 0x49, 0x46, 0xff, 0xd9,
]);
const SAMPLE_GIF = Buffer.from('GIF89a\x01\x00\x01\x00\x00\x00\x00;', 'binary');
const SAMPLE_WEBP = Buffer.concat([
  Buffer.from('RIFF', 'ascii'),
  Buffer.from([0x10, 0x00, 0x00, 0x00]),
  Buffer.from('WEBP', 'ascii'),
  Buffer.from('VP8 ', 'ascii'),
  Buffer.alloc(8),
]);
const SAMPLE_SVG = Buffer.from(
  '<svg xmlns="http://www.w3.org/2000/svg"><script>alert(1)</script></svg>'
);

function makeTempDir(prefix = 'rex-lens-'): string {
  const dir = mkdtempSync(join(tmpdir(), prefix));

  tempDirs.push(dir);

  return dir;
}

function makeFakeHome(): { home: string; stateDir: string } {
  const root = makeTempDir();
  const home = join(root, 'home');
  const stateDir = join(root, 'state');

  mkdirSync(join(home, '.claude', 'projects'), { recursive: true });
  mkdirSync(join(home, '.claude', 'sessions'), { recursive: true });
  mkdirSync(join(home, '.codex', 'sessions'), { recursive: true });
  mkdirSync(join(home, '.gemini', 'antigravity-cli', 'brain'), { recursive: true });
  mkdirSync(join(home, '.gemini', 'antigravity', 'brain'), { recursive: true });
  mkdirSync(stateDir, { recursive: true });

  return { home, stateDir };
}

function makeLargePngBytes(sizeBytes: number): Buffer {
  const buf = Buffer.alloc(sizeBytes, 0x41);

  SAMPLE_PNG.copy(buf, 0, 0, Math.min(SAMPLE_PNG.byteLength, sizeBytes));

  return buf;
}

afterEach(() => {
  while (tempDirs.length > 0) {
    rmSync(tempDirs.pop()!, { recursive: true, force: true });
  }
});

describe('50 MB synthetic JSONL incremental index, pagination, caps, and rotation', () => {
  test('indexes 50 MB file in 1 MiB chunks, tails incrementally, caps pread, emits zero base64, and raises 409 cursor_stale on shrink/inode replace', () => {
    const { home, stateDir } = makeFakeHome();
    const media = new MediaService({ homeDir: home, stateDir });
    const projDir = join(home, '.claude', 'projects', encodeClaudeProjectDir('/repo/big'));

    mkdirSync(projDir, { recursive: true });
    const filePath = join(projDir, 'big-50mb.jsonl');

    // Create ~52 MB synthetic Claude JSONL: 60 images (~500 KB base64 each = ~30 MB) +
    // api-request-blob ignored rows + thousands of text turns (~22 MB).
    const bigPng = makeLargePngBytes(375_000); // ~500,000 chars base64
    const bigPngB64 = bigPng.toString('base64');
    const padText = 'x'.repeat(3_800);
    const fd = openSync(filePath, 'w');
    let written = 0;

    try {
      for (let i = 0; i < 60; i += 1) {
        const line = `${JSON.stringify({
          type: 'user',
          uuid: `img-${i}`,
          timestamp: `2026-12-08T00:00:${String(i % 60).padStart(2, '0')}Z`,
          message: {
            content: [
              { type: 'text', text: `Screenshot batch ${i}` },
              {
                type: 'image',
                source: { type: 'base64', media_type: 'image/png', data: bigPngB64 },
              },
            ],
          },
        })}\n`;

        written += writeSync(fd, line);

        // Interleave an ignored api-request-blob row to verify fast skip.
        const blob = `${JSON.stringify({
          type: 'api-request-blob',
          payload: 'z'.repeat(2048),
        })}\n`;

        written += writeSync(fd, blob);
      }

      let t = 0;

      while (written < 51 * 1024 * 1024) {
        const uLine = `${JSON.stringify({
          type: 'user',
          uuid: `txt-u-${t}`,
          timestamp: '2026-12-08T01:00:00Z',
          message: { content: `Turn ${t}: ${padText}` },
        })}\n`;

        written += writeSync(fd, uLine);
        t += 1;
      }
    } finally {
      closeSync(fd);
    }

    const initialSize = statSync(filePath).size;

    expect(initialSize).toBeGreaterThanOrEqual(50 * 1024 * 1024);

    const index = new TranscriptIndex(filePath, 'claude');
    const firstDelta = index.update();
    const afterIndex = index.getStats();

    expect(firstDelta.reset).toBe(true);
    expect(afterIndex.indexChunksRead).toBeGreaterThanOrEqual(50);
    expect(afterIndex.indexedBytes).toBe(initialSize);
    expect(afterIndex.turnCount).toBeGreaterThan(5000);

    // Incomplete trailing line without '\n' must NOT be consumed yet.
    const partialLine = JSON.stringify({
      type: 'user',
      uuid: 'tail-new',
      timestamp: '2026-12-08T02:00:00Z',
      message: { content: 'freshly tailed turn' },
    });

    appendFileSync(filePath, partialLine);
    const partialDelta = index.update();

    expect(partialDelta.addedIndices).toHaveLength(0);
    expect(index.getStats().indexedBytes).toBe(initialSize);

    // Completing the '\n' reads ONLY the small tail slice (not the 50 MB file).
    appendFileSync(filePath, '\n');
    const tailDelta = index.update();

    expect(tailDelta.addedIndices).toHaveLength(1);
    expect(tailDelta.bytesRead).toBeLessThan(1024);

    // Page fetch reads only the requested tail window (far below 8 MiB / 50 MiB).
    const blockId = 'block:big-test';
    const page1 = index.readPage({ blockId, limit: 20, mediaService: media });

    expect(page1.turns).toHaveLength(20);
    expect(page1.turns[19]!.text).toBe('freshly tailed turn');
    expect(page1.hasMore).toBe(true);
    expect(page1.bytesRead).toBeLessThan(256 * 1024);
    expect(page1.cacheHit).toBe(false);
    expect(page1.cursor.generation).toBe(index.currentGeneration);

    // Re-reading the same page hits the byte-bounded LRU cache with 0 disk bytes read.
    const page1Cached = index.readPage({ blockId, limit: 20, mediaService: media });

    expect(page1Cached.cacheHit).toBe(true);
    expect(page1Cached.bytesRead).toBe(0);

    // Binary-search pagination backward across text turns.
    const page2 = index.readPage({
      blockId,
      before: page1.cursor.oldest,
      limit: 20,
      mediaService: media,
    });

    expect(page2.turns).toHaveLength(20);
    expect(page2.turns[19]!.turnId).not.toBe(page1.turns[0]!.turnId);
    expect(page2.bytesRead).toBeLessThan(256 * 1024);

    // Read a page inside the image region — verify 8 MiB pread cap AND zero raw base64 in JSON!
    const imgPage = index.readPage({
      blockId,
      before: 'turn:img-30',
      limit: 30,
      mediaService: media,
    });

    expect(imgPage.turns.length).toBeGreaterThan(0);
    expect(imgPage.turns.length).toBeLessThan(30); // Stopped by 8 MiB pread cap!
    expect(imgPage.bytesRead).toBeLessThanOrEqual(DEFAULT_MAX_PAGE_READ_BYTES);
    const serialized = JSON.stringify(imgPage.turns);

    expect(serialized).not.toContain(bigPngB64.slice(0, 64));
    expect(serialized.length).toBeLessThan(64 * 1024);

    // Verify lazy serving decodes exact PNG bytes for the first image descriptor.
    const imgDesc = imgPage.turns[0]!.images![0]!;

    expect(imgDesc.mimeType).toBe('image/png');
    expect(imgDesc.mediaId).toContain('.');
    const served = media.readMedia(blockId, imgDesc.mediaId);

    expect(served.contentType).toBe('image/png');
    expect(served.bytes.byteLength).toBe(bigPng.byteLength);

    // Shrink file -> generation bumps and old cursor fails with 409 cursor_stale.
    const staleCursor = page1.cursor.oldest!;
    const genBeforeShrink = index.currentGeneration;

    writeFileSync(
      filePath,
      `${JSON.stringify({ type: 'user', uuid: 'after-shrink', timestamp: '2026-12-08T03:00:00Z', message: { content: 'reset' } })}\n`
    );

    let shrinkErr: unknown;

    try {
      index.readPage({ blockId, before: staleCursor, limit: 10, mediaService: media });
    } catch (e) {
      shrinkErr = e;
    }

    expect(shrinkErr).toBeInstanceOf(LensError);
    expect((shrinkErr as LensError).code).toBe('cursor_stale');
    expect((shrinkErr as LensError).status).toBe(409);
    expect(index.currentGeneration).not.toBe(genBeforeShrink);

    // Replace file with new inode -> generation bumps again and previous cursor becomes stale.
    const freshPage = index.readPage({ blockId, limit: 10, mediaService: media });
    const genBeforeReplace = index.currentGeneration;
    const replacement = `${filePath}.replacement`;

    writeFileSync(
      replacement,
      `${JSON.stringify({ type: 'user', uuid: 'new-ino', timestamp: '2026-12-08T04:00:00Z', message: { content: 'replaced with much longer content than before' } })}\n`
    );
    renameSync(replacement, filePath);

    let replaceErr: unknown;

    try {
      index.readPage({
        blockId,
        before: freshPage.cursor.oldest,
        limit: 10,
        mediaService: media,
      });
    } catch (e) {
      replaceErr = e;
    }

    expect(replaceErr).toBeInstanceOf(LensError);
    expect((replaceErr as LensError).code).toBe('cursor_stale');
    expect(index.currentGeneration).not.toBe(genBeforeReplace);
  });

  test('enforces 64 KiB text cap and 16 KiB tool output cap spilling full redacted text to kind-4 mediaId', () => {
    const { home, stateDir } = makeFakeHome();
    const media = new MediaService({ homeDir: home, stateDir });
    const projDir = join(home, '.claude', 'projects', '-repo');

    mkdirSync(projDir, { recursive: true });
    const filePath = join(projDir, 'overflow.jsonl');
    const hugeUser = `Start sk-ant-topsecretkey123456789 ${'A'.repeat(70_000)} END_MARKER`;
    const hugeToolOut = `OUT_START Bearer secretbearertoken12345 ${'B'.repeat(20_000)} OUT_END`;

    writeFileSync(
      filePath,
      [
        JSON.stringify({
          type: 'user',
          uuid: 'u-huge',
          timestamp: '2026-12-08T01:00:00Z',
          message: { content: hugeUser },
        }),
        JSON.stringify({
          type: 'assistant',
          uuid: 'a-1',
          timestamp: '2026-12-08T01:00:01Z',
          message: {
            id: 'msg_big',
            content: [
              { type: 'tool_use', id: 'tu_big', name: 'Bash', input: { command: 'cat big' } },
            ],
          },
        }),
        JSON.stringify({
          type: 'user',
          uuid: 'u-res',
          timestamp: '2026-12-08T01:00:02Z',
          message: {
            content: [{ type: 'tool_result', tool_use_id: 'tu_big', content: hugeToolOut }],
          },
        }),
      ].join('\n') + '\n'
    );

    const page = readTranscriptPage(
      'block:ovf',
      {
        source: 'claude',
        profilePath: '~/.claude',
        sessionFile: filePath,
        displayFile: '~/.claude/projects/-repo/overflow.jsonl',
        sessionId: 'overflow',
      },
      { mediaService: media }
    );

    expect(page.turns).toHaveLength(2);
    const uTurn = page.turns[0]!;

    expect(uTurn.truncated).toBe(true);
    expect(Buffer.byteLength(uTurn.text, 'utf8')).toBeLessThanOrEqual(64 * 1024);
    expect(uTurn.textMediaId).toBeTruthy();
    const fullUser = media.readMedia('block:ovf', uTurn.textMediaId!);

    expect(fullUser.contentType).toBe('text/plain; charset=utf-8');
    const fullUserStr = Buffer.from(fullUser.bytes).toString('utf8');

    expect(fullUserStr).toContain('END_MARKER');
    expect(fullUserStr).not.toContain('sk-ant-topsecretkey123456789');

    const aTurn = page.turns[1]!;
    const tool = aTurn.tools[0]!;

    expect(aTurn.truncated).toBe(true);
    expect(Buffer.byteLength(tool.outputPreview!, 'utf8')).toBeLessThanOrEqual(16 * 1024);
    expect(tool.outputMediaId).toBeTruthy();
    const fullTool = media.readMedia('block:ovf', tool.outputMediaId!);

    expect(fullTool.contentType).toBe('text/plain; charset=utf-8');
    const fullToolStr = Buffer.from(fullTool.bytes).toString('utf8');

    expect(fullToolStr).toContain('OUT_END');
    expect(fullToolStr).not.toContain('secretbearertoken12345');
  });
});

describe('Antigravity dual-root resolver, stringified tool args, and media filtering', () => {
  test('resolves lock > argv > root db > workspace_uris across CLI and Desktop roots', () => {
    const { home } = makeFakeHome();
    const cliRoot = join(home, '.gemini', 'antigravity-cli');
    const deskRoot = join(home, '.gemini', 'antigravity');

    expect(discoverAntigravityRoots(home)).toEqual([cliRoot, deskRoot]);

    const lockId = '11111111-1111-4111-8111-111111111111';
    const argvId = '22222222-2222-4222-8222-222222222222';
    const rootDbId = '33333333-3333-4333-8333-333333333333';
    const childDbId = '44444444-4444-4444-8444-444444444444';

    for (const [root, id] of [
      [cliRoot, lockId],
      [cliRoot, argvId],
      [deskRoot, rootDbId],
      [deskRoot, childDbId],
    ] as const) {
      const logDir = join(root, 'brain', id, '.system_generated', 'logs');

      mkdirSync(logDir, { recursive: true });
      writeFileSync(join(logDir, 'transcript.jsonl'), '');
    }

    const db = new Database(join(deskRoot, 'conversation_summaries.db'));

    db.run(`
      CREATE TABLE conversation_summaries (
        conversation_id TEXT PRIMARY KEY,
        title TEXT,
        workspace_uris TEXT,
        parent_conversation_id TEXT,
        last_modified_time TEXT
      )
    `);
    db.run(
      'INSERT INTO conversation_summaries VALUES (?, ?, ?, ?, ?)',
      rootDbId,
      'Desktop Root Conv',
      JSON.stringify(['file:///Users/dev/Developer/proj/cockpit']),
      '',
      '2026-12-08T05:00:00Z'
    );
    db.run(
      'INSERT INTO conversation_summaries VALUES (?, ?, ?, ?, ?)',
      childDbId,
      'Child Subagent',
      JSON.stringify(['file:///Users/dev/Developer/proj/cockpit']),
      rootDbId,
      '2026-12-08T05:01:00Z'
    );
    db.close();

    const proc: ProcessInfo = {
      lastExit: null,
      home,
      child: null,
      foreground: {
        pid: 9001,
        name: 'agy',
        argv0: 'agy',
        path: null,
        cwd: '/Users/dev/Developer/proj/cockpit',
      },
      ancestors: [],
    };

    // 1. presence lock wins over argv and open DBs.
    const rLock = resolveAntigravityTranscript(home, proc, null, {
      openFilesProvider: () =>
        new Map([
          [
            9001,
            [`n${deskRoot}/conversations/${childDbId}.db`, `n${cliRoot}/presence/${lockId}.lock`],
          ],
        ]),
      argvProvider: () => ['agy', '--conversation', argvId],
    });

    expect(rLock?.sessionId).toBe(lockId);
    expect(rLock?.profilePath).toBe('~/.gemini/antigravity-cli');

    // 2. argv wins over open DB when no presence lock.
    const rArgv = resolveAntigravityTranscript(home, proc, null, {
      openFilesProvider: () => new Map([[9001, [`n${deskRoot}/conversations/${childDbId}.db`]]]),
      argvProvider: () => ['agy', `--conversation=${argvId}`],
    });

    expect(rArgv?.sessionId).toBe(argvId);

    // 3. open DB prefers root where parent_conversation_id == ''.
    const rDb = resolveAntigravityTranscript(home, proc, null, {
      openFilesProvider: () =>
        new Map([
          [
            9001,
            [
              `n${deskRoot}/conversations/${childDbId}.db`,
              `n${deskRoot}/conversations/${rootDbId}.db`,
            ],
          ],
        ]),
      argvProvider: () => ['agy'],
    });

    expect(rDb?.sessionId).toBe(rootDbId);
    expect(rDb?.profilePath).toBe('~/.gemini/antigravity');

    // 4. cwd / workspace_uris fallback when no PID open files.
    const rCwd = resolveAntigravityTranscript(home, null, '/Users/dev/Developer/proj/cockpit');

    expect(rCwd?.sessionId).toBe(rootDbId);
    expect(rCwd?.title).toBe('Desktop Root Conv');
  });

  test('decodes stringified tool args, normalizes file:// & bare paths, filters .wav/.mp3/.svg, and serves kind-3 PNG', () => {
    const { home, stateDir } = makeFakeHome();
    const media = new MediaService({ homeDir: home, stateDir });
    const convId = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';
    const brainDir = join(home, '.gemini', 'antigravity', 'brain', convId);
    const logsMedia = join(brainDir, '.system_generated', 'logs', 'media');
    const userUploads = join(brainDir, '.user_uploaded');

    mkdirSync(logsMedia, { recursive: true });
    mkdirSync(userUploads, { recursive: true });

    const stepPng = join(logsMedia, 'step 2_media_0.png');
    const uploadPng = join(userUploads, 'media_1234.png');
    const uploadWav = join(userUploads, 'uploaded_media_1234.wav');
    const stepMp3 = join(logsMedia, 'step_2_media_1.mp3');
    const stepSvg = join(logsMedia, 'step_2_bad.svg');

    writeFileSync(stepPng, SAMPLE_PNG);
    writeFileSync(uploadPng, SAMPLE_PNG);
    writeFileSync(uploadWav, Buffer.from('RIFF\x00\x00\x00\x00WAVEfmt '));
    writeFileSync(stepMp3, Buffer.from('ID3fake'));
    writeFileSync(stepSvg, SAMPLE_SVG);

    expect(
      decodeAgyToolArgs({ CommandLine: '"bun test"', WaitMsBeforeAsync: '5000', raw: 'not-json' })
    ).toEqual({
      CommandLine: 'bun test',
      WaitMsBeforeAsync: 5000,
      raw: 'not-json',
    });

    expect(normalizeAgyMediaUri(`file://${encodeURI(stepPng)}`)).toBe(stepPng);
    expect(normalizeAgyMediaUri(uploadPng)).toBe(uploadPng);
    expect(normalizeAgyMediaUri('https://example.com/x.png')).toBeNull();

    const jsonl =
      [
        JSON.stringify({
          type: 'USER_INPUT',
          step_index: 1,
          created_at: '2026-12-08T03:00:00Z',
          content:
            '<voice_instructions>be brief</voice_instructions><USER_REQUEST>Inspect screenshot</USER_REQUEST>',
          media: [
            { mime_type: 'audio/wav', uri: uploadWav },
            { mime_type: 'image/png', uri: uploadPng },
            { mime_type: 'image/svg+xml', uri: stepSvg },
          ],
        }),
        JSON.stringify({
          type: 'PLANNER_RESPONSE',
          step_index: 2,
          created_at: '2026-12-08T03:00:01Z',
          model: 'gemini-4-neon',
          content: 'Checking command output.',
          tool_calls: [
            {
              name: 'run_command',
              args: { CommandLine: '"echo ok"', toolSummary: '"Echo check"' },
            },
          ],
        }),
        JSON.stringify({
          type: 'GENERIC',
          step_index: 3,
          created_at: '2026-12-08T03:00:02Z',
          status: 'DONE',
          content:
            'Created At: 2026-12-08T03:00:01Z\nCompleted At: 2026-12-08T03:00:02Z\nCommand exited with code 0.\nCommand output:\nok',
          media: [
            { mime_type: 'image/png', uri: `file://${encodeURI(stepPng)}` },
            { mime_type: 'audio/mpeg', uri: `file://${stepMp3}` },
          ],
        }),
      ].join('\n') + '\n';

    const txFile = join(brainDir, '.system_generated', 'logs', 'transcript.jsonl');

    writeFileSync(txFile, jsonl);
    const turns = parseAntigravityJsonl(jsonl, 'block:agy', {
      mediaService: media,
      filePath: txFile,
    });

    expect(turns).toHaveLength(2);
    expect(turns[0]!.text).toBe('Inspect screenshot');
    expect(turns[0]!.images).toHaveLength(1);
    expect(turns[0]!.images![0]!.label).toBe('media_1234.png');

    const tool = turns[1]!.tools[0]!;

    expect(tool.summary).toBe('echo ok');
    expect(tool.exitCode).toBe(0);
    expect(tool.durationMs).toBe(1000);
    expect(tool.images).toHaveLength(1);
    expect(tool.images![0]!.label).toBe('step 2_media_0.png');

    const served = media.readMedia('block:agy', tool.images![0]!.mediaId);

    expect(served.contentType).toBe('image/png');
    expect(Buffer.from(served.bytes).equals(SAMPLE_PNG)).toBe(true);
  });
});

describe('Claude parkedJobId, symlinked projects dedupe, duplicate image suppression & document badge', () => {
  test('follows parkedJobId and deduplicates symlinked ~/.claude-work/projects -> ~/.claude/projects', () => {
    const { home } = makeFakeHome();
    const sdDir = join(home, '.claude-work');

    mkdirSync(join(sdDir, 'sessions'), { recursive: true });
    mkdirSync(join(sdDir, 'jobs', 'job-42'), { recursive: true });
    symlinkSync(join(home, '.claude', 'projects'), join(sdDir, 'projects'));

    const deduped = dedupeClaudeProjectDirs([join(home, '.claude'), sdDir]);

    expect(deduped).toHaveLength(1);

    const cwd = '/Users/dev/Developer/proj/acme';
    const projDir = join(home, '.claude', 'projects', encodeClaudeProjectDir(cwd));

    mkdirSync(projDir, { recursive: true });
    writeFileSync(
      join(projDir, 'active-job-sess.jsonl'),
      `${JSON.stringify({ type: 'user', uuid: 'u1', timestamp: '2026-12-08T01:00:00Z', message: { content: 'resumed job' } })}\n`
    );
    writeFileSync(
      join(sdDir, 'sessions', '44444.json'),
      JSON.stringify({ pid: 44444, sessionId: 'parked-shell-sess', parkedJobId: 'job-42', cwd })
    );
    writeFileSync(
      join(sdDir, 'jobs', 'job-42', 'state.json'),
      JSON.stringify({ sessionId: 'active-job-sess', cwd, name: 'Background Train' })
    );

    const proc: ProcessInfo = {
      lastExit: null,
      home,
      child: null,
      foreground: { pid: 44444, name: 'claude', argv0: 'claude', path: null, cwd },
      ancestors: [],
    };
    const resolved = resolveClaudeTranscript(home, proc);

    expect(resolved).not.toBeNull();
    expect(resolved!.sessionId).toBe('active-job-sess');
    expect(resolved!.profilePath).toBe('~/.claude-work');
    expect(resolved!.title).toBe('Background Train');
  });

  test('does NOT double-emit toolUseResult.file.base64 or api-request-blob rows, copies dimensions, and badges PDF documents', () => {
    const { home, stateDir } = makeFakeHome();
    const media = new MediaService({ homeDir: home, stateDir });
    const projDir = join(home, '.claude', 'projects', '-p');

    mkdirSync(projDir, { recursive: true });
    const filePath = join(projDir, 'dup.jsonl');
    const b64 = SAMPLE_PNG.toString('base64');

    const content =
      [
        JSON.stringify({
          type: 'user',
          uuid: 'u-doc',
          timestamp: '2026-12-08T01:00:00Z',
          message: {
            content: [
              { type: 'text', text: 'Read this spec' },
              {
                type: 'document',
                title: 'architecture.pdf',
                source: { type: 'base64', media_type: 'application/pdf', data: 'JVBERi0xLjQ=' },
              },
            ],
          },
        }),
        JSON.stringify({
          type: 'assistant',
          uuid: 'a-read',
          timestamp: '2026-12-08T01:00:01Z',
          message: {
            id: 'msg_read',
            content: [
              {
                type: 'tool_use',
                id: 'tu_img',
                name: 'Read',
                input: { file_path: '/tmp/frame.png' },
              },
            ],
          },
        }),
        JSON.stringify({
          type: 'user',
          uuid: 'u-read-res',
          timestamp: '2026-12-08T01:00:02Z',
          message: {
            content: [
              {
                type: 'tool_result',
                tool_use_id: 'tu_img',
                content: [
                  {
                    type: 'image',
                    source: { type: 'base64', media_type: 'image/png', data: b64 },
                  },
                ],
              },
            ],
          },
          toolUseResult: {
            type: 'image',
            file: {
              base64: b64,
              type: 'image/png',
              originalSize: 497705,
              dimensions: {
                originalWidth: 1275,
                originalHeight: 1650,
                displayWidth: 640,
                displayHeight: 828,
              },
            },
          },
        }),
        JSON.stringify({
          type: 'api-request-blob',
          timestamp: '2026-12-08T01:00:03Z',
          message: {
            content: [
              { type: 'image', source: { type: 'base64', media_type: 'image/png', data: b64 } },
            ],
          },
        }),
      ].join('\n') + '\n';

    writeFileSync(filePath, content);

    // Check both parseClaudeJsonl and indexed readTranscriptPage
    const parsed = parseClaudeJsonl(content, 'block:c1', { mediaService: media, filePath });
    const indexed = readTranscriptPage(
      'block:c1',
      {
        source: 'claude',
        profilePath: '~/.claude',
        sessionFile: filePath,
        displayFile: '~/.claude/projects/-p/dup.jsonl',
        sessionId: 'dup',
      },
      { mediaService: media }
    ).turns;

    for (const turns of [parsed, indexed]) {
      expect(turns).toHaveLength(2);
      expect(turns[0]!.text).toContain('[Document: architecture.pdf (application/pdf)]');
      expect(turns[0]!.images).toBeUndefined();

      const allImages = [
        ...(turns[1]!.images ?? []),
        ...turns[1]!.tools.flatMap((t) => t.images ?? []),
      ];

      expect(allImages).toHaveLength(1);
      expect(allImages[0]).toMatchObject({
        mimeType: 'image/png',
        byteSize: 497705,
        width: 640,
        height: 828,
        label: 'frame.png',
        origin: 'tool',
        toolCallId: 'tu_img',
      });
      expect(JSON.stringify(turns)).not.toContain(b64);

      const served = media.readMedia('block:c1', allImages[0]!.mediaId);

      expect(served.contentType).toBe('image/png');
      expect(Buffer.from(served.bytes).equals(SAMPLE_PNG)).toBe(true);
    }
  });
});

describe('Claude workflows, journal verdicts, live/stale runs, standalone subagents, epochs & agentId security', () => {
  test('groups interleaved phases by phaseIndex, reads full journal verdicts (incl. merge:A notes), detects live & stale runs, and rejects ../ traversal', () => {
    const { home, stateDir } = makeFakeHome();
    const projDir = join(home, '.claude', 'projects', '-Users-dev-acme');
    const sessId = 'sess-wf-1';
    const sessFile = join(projDir, `${sessId}.jsonl`);
    const sessDir = join(projDir, sessId);
    const wfDir = join(sessDir, 'workflows');
    const scriptsDir = join(wfDir, 'scripts');
    const subDir = join(sessDir, 'subagents');
    const wfDoneSub = join(subDir, 'workflows', 'wf_10e4bd80-6b5');
    const wfLiveSub = join(subDir, 'workflows', 'wf_live0001-001');

    mkdirSync(scriptsDir, { recursive: true });
    mkdirSync(wfDoneSub, { recursive: true });
    mkdirSync(wfLiveSub, { recursive: true });

    // Parent JSONL with standalone Agent tool_use + toolUseResult join
    writeFileSync(
      sessFile,
      [
        JSON.stringify({
          type: 'assistant',
          uuid: 'a-spawn',
          timestamp: '2026-12-08T02:00:00Z',
          message: {
            id: 'msg_spawn',
            content: [
              {
                type: 'tool_use',
                id: 'toolu_sub_1',
                name: 'Agent',
                input: { description: 'Explore shadow seam', subagent_type: 'Explore' },
              },
            ],
          },
        }),
        JSON.stringify({
          type: 'user',
          uuid: 'u-spawn-res',
          timestamp: '2026-12-08T02:00:14Z',
          message: {
            content: [{ type: 'tool_result', tool_use_id: 'toolu_sub_1', content: 'Found bias.' }],
          },
          toolUseResult: {
            agentId: 'a9999888877776666',
            status: 'completed',
            resolvedModel: 'claude-opus-4-6',
            totalDurationMs: 14000,
            totalTokens: 22100,
            totalToolUseCount: 8,
          },
        }),
      ].join('\n') + '\n'
    );

    // Standalone subagent .meta.json + transcript
    writeFileSync(
      join(subDir, 'agent-a9999888877776666.meta.json'),
      JSON.stringify({
        agentType: 'Explore',
        description: 'Explore shadow seam',
        toolUseId: 'toolu_sub_1',
        finished: true,
        spawnDepth: 1,
      })
    );
    writeFileSync(
      join(subDir, 'agent-a9999888877776666.jsonl'),
      `${JSON.stringify({ isSidechain: true, type: 'user', uuid: 'su1', timestamp: '2026-12-08T02:00:01Z', message: { content: 'sub prompt' } })}\n`
    );

    // Completed workflow JSON with deliberately INTERLEAVED phaseIndex entries and TRUNCATED resultPreview
    writeFileSync(
      join(wfDir, 'wf_10e4bd80-6b5.json'),
      JSON.stringify({
        runId: 'wf_10e4bd80-6b5',
        workflowName: 'checkout-train-3',
        summary: 'Train 3 run',
        status: 'killed',
        startTime: Date.parse('2026-12-08T02:10:00Z'),
        durationMs: 120000,
        defaultModel: 'claude-mythos-5-2',
        agentCount: 4,
        totalTokens: 900000,
        totalToolCalls: 140,
        phases: [
          { title: 'Review', detail: 'cold reviewers' },
          { title: 'Fix', detail: 'targeted fixes' },
          { title: 'Merge', detail: 'merge train' },
          { title: 'Verify', detail: 'flows check' },
        ],
        workflowProgress: [
          {
            type: 'workflow_agent',
            label: 'verify:flows',
            phaseIndex: 4,
            phaseTitle: 'Verify',
            agentId: 'averify1',
            state: 'done',
            toolCalls: 73,
            tokens: 280000,
            resultPreview: '{"verdict":"TRUNCATED_BAD',
          },
          {
            type: 'workflow_agent',
            label: 'review:cart',
            phaseIndex: 1,
            phaseTitle: 'Review',
            agentId: 'areview1',
            state: 'done',
            resultPreview: '{"summary":"truncated...',
          },
          {
            type: 'workflow_agent',
            label: 'merge:A',
            phaseIndex: 3,
            phaseTitle: 'Merge',
            agentId: 'amerge1',
            state: 'done',
            resultPreview: '{"status":"done","notes":"cut...',
          },
          {
            type: 'workflow_agent',
            label: 'review:express',
            phaseIndex: 1,
            phaseTitle: 'Review',
            agentId: 'areview2',
            state: 'done',
          },
        ],
      })
    );

    // Full un-truncated JSON verdicts in journal.jsonl (note result omits label & phase!)
    writeFileSync(
      join(wfDoneSub, 'journal.jsonl'),
      [
        JSON.stringify({ type: 'launched' }),
        JSON.stringify({
          type: 'started',
          key: 'v2:k1',
          agentId: 'areview1',
          label: 'review:cart',
          phase: 'Review',
        }),
        JSON.stringify({
          type: 'started',
          key: 'v2:k2',
          agentId: 'areview2',
          label: 'review:express',
          phase: 'Review',
        }),
        JSON.stringify({
          type: 'started',
          key: 'v2:k3',
          agentId: 'amerge1',
          label: 'merge:A',
          phase: 'Merge',
        }),
        JSON.stringify({
          type: 'started',
          key: 'v2:k4',
          agentId: 'averify1',
          label: 'verify:flows',
          phase: 'Verify',
        }),
        JSON.stringify({
          type: 'result',
          key: 'v2:k1',
          agentId: 'areview1',
          toolsUsed: 12,
          result: { mergeable: true, summary: 'Full un-truncated title review passed.' },
        }),
        JSON.stringify({
          type: 'result',
          key: 'v2:k2',
          agentId: 'areview2',
          toolsUsed: 19,
          result: { mergeable: false, summary: 'Stale flash reproduced.' },
        }),
        JSON.stringify({
          type: 'result',
          key: 'v2:k3',
          agentId: 'amerge1',
          toolsUsed: 21,
          result: { status: 'done', notes: 'Merged cleanly via notes field without summary.' },
        }),
        JSON.stringify({
          type: 'result',
          key: 'v2:k4',
          agentId: 'averify1',
          toolsUsed: 73,
          result: { verdict: 'pass-with-defects', summary: 'Full journal verdict text intact.' },
        }),
      ].join('\n') + '\n'
    );
    writeFileSync(
      join(wfDoneSub, 'agent-averify1.jsonl'),
      `${JSON.stringify({ isSidechain: true, type: 'assistant', uuid: 'va1', timestamp: '2026-12-08T02:15:00Z', message: { id: 'm_v', content: 'Verified 14 loops.' } })}\n`
    );

    // Live workflow run with NO workflows/wf_live0001-001.json end-file
    writeFileSync(
      join(scriptsDir, 'train-live-wf_live0001-001.js'),
      `export const meta = { name: 'train-live', description: 'Active run', phases: [{ title: 'Close', detail: 'fix' }, { title: 'Recheck' }] };\n`
    );
    const liveJournalPath = join(wfLiveSub, 'journal.jsonl');

    writeFileSync(
      liveJournalPath,
      [
        JSON.stringify({
          type: 'started',
          key: 'v2:l1',
          agentId: 'alive1',
          label: 'close:fix',
          phase: 'Close',
        }),
        JSON.stringify({
          type: 'result',
          key: 'v2:l1',
          agentId: 'alive1',
          toolsUsed: 5,
          result: { confirmed: true, extra: 7 },
        }),
        JSON.stringify({
          type: 'started',
          key: 'v2:l2',
          agentId: 'alive2',
          label: 'close:recheck',
          phase: 'Recheck',
        }),
      ].join('\n') + '\n'
    );

    const fixedNow = Date.parse('2026-12-08T03:00:00Z');
    const freshTime = new Date(fixedNow - 60_000);

    utimesSync(liveJournalPath, freshTime, freshTime);

    const resolved = {
      source: 'claude' as const,
      profilePath: '~/.claude',
      sessionFile: sessFile,
      displayFile: `~/.claude/projects/-Users-dev-acme/${sessId}.jsonl`,
      sessionId: sessId,
      title: 'Session One',
    };

    const lin = buildLineageResponse({
      blockId: 'block:wf',
      hostName: 'test-mac',
      homeDir: home,
      stateDir,
      resolved,
      now: () => fixedNow,
    });

    const train3 = lin.runs.find((r) => r.runId === 'wf_10e4bd80-6b5')!;

    expect(train3.phases.map((p) => [p.index, p.title])).toEqual([
      [1, 'Review'],
      [2, 'Fix'],
      [3, 'Merge'],
      [4, 'Verify'],
    ]);
    expect(train3.phases[0]!.stages.map((s) => [s.label, s.verdict])).toEqual([
      ['review:cart', 'mergeable'],
      ['review:express', 'not-mergeable'],
    ]);
    expect(train3.phases[2]!.stages[0]).toMatchObject({
      label: 'merge:A',
      verdict: 'done',
      summary: 'Merged cleanly via notes field without summary.',
    });
    expect(train3.phases[3]!.stages[0]).toMatchObject({
      agentId: 'cw.wf_10e4bd80-6b5.averify1',
      verdict: 'pass-with-defects',
      summary: 'Full journal verdict text intact.',
      hasTranscript: true,
    });

    // Live run without end-file is 'running' when fresh.
    const liveFresh = lin.runs.find((r) => r.runId === 'wf_live0001-001')!;

    expect(liveFresh.name).toBe('train-live');
    expect(liveFresh.status).toBe('running');
    expect(liveFresh.phases[0]!.stages[0]!.verdict).toBe('confirmed');
    expect(liveFresh.phases[0]!.stages[0]!.summary).toContain('"extra":7');
    expect(liveFresh.phases[1]!.stages[0]!.status).toBe('running');

    // Past 15 min without write -> marked 'stale'!
    const linStale = buildLineageResponse({
      blockId: 'block:wf',
      hostName: 'test-mac',
      homeDir: home,
      stateDir,
      resolved,
      now: () => fixedNow + STALE_WORKFLOW_MS + 120_000,
    });

    expect(linStale.runs.find((r) => r.runId === 'wf_live0001-001')!.status).toBe('stale');

    // Standalone subagent joined by toolUseId.
    expect(lin.agents).toHaveLength(1);
    expect(lin.agents[0]).toMatchObject({
      agentId: 'c.a9999888877776666',
      kind: 'claude-agent',
      agentType: 'Explore',
      status: 'done',
      model: 'claude-opus-4-6',
      durationMs: 14000,
      tokens: 22100,
      toolCalls: 8,
      turnId: 'turn:msg_spawn',
      hasTranscript: true,
    });

    // Epoch ledger updates on session switch.
    const linEpoch2 = buildLineageResponse({
      blockId: 'block:wf',
      hostName: 'test-mac',
      homeDir: home,
      stateDir,
      resolved: { ...resolved, sessionId: 'sess-wf-2', title: 'Session Two' },
      now: () => fixedNow + 5000,
    });

    expect(linEpoch2.previousAgents).toHaveLength(2);
    expect(linEpoch2.previousAgents[0]!.current).toBe(false);
    expect(linEpoch2.previousAgents[0]!.endedAt).not.toBeNull();
    expect(linEpoch2.previousAgents[1]!.current).toBe(true);
    expect(linEpoch2.previousAgents[1]!.sessionId).toBe('sess-wf-2');

    // Opaque agentId resolution + traversal rejection.
    expect(
      resolveLineageAgentTranscript(home, resolved, 'cw.wf_10e4bd80-6b5.averify1')?.sessionId
    ).toBe('averify1');
    expect(resolveLineageAgentTranscript(home, resolved, 'c.a9999888877776666')?.sessionId).toBe(
      'a9999888877776666'
    );

    for (const bad of ['../secret', 'c.../etc/passwd', 'cw.wf_1..evil.a1', 'c.foo/bar', 'z.abc']) {
      expect(() => resolveLineageAgentTranscript(home, resolved, bad)).toThrow(LensError);
    }

    // Symlink inside subagents escaping root must fail closed (return null).
    const outsideFile = join(makeTempDir(), 'secret.jsonl');

    writeFileSync(outsideFile, '{"type":"user"}\n');
    symlinkSync(outsideFile, join(subDir, 'agent-aescape.jsonl'));
    expect(resolveLineageAgentTranscript(home, resolved, 'c.aescape')).toBeNull();

    // Direct helper check for `state` and `note` fallback priorities.
    expect(extractVerdictAndSummary({ state: 'partial', note: 'leftover item' })).toEqual({
      verdict: 'partial',
      summary: 'leftover item',
    });
  });

  test('builds Antigravity swarm run and descendant subagents from SQLite + .system_generated/swarm', () => {
    const { home, stateDir } = makeFakeHome();
    const rootDir = join(home, '.gemini', 'antigravity');
    const coordId = '10000000-0000-4000-8000-000000000001';
    const workerId = '10000000-0000-4000-8000-000000000002';
    const coordBrain = join(rootDir, 'brain', coordId);
    const workerLogs = join(rootDir, 'brain', workerId, '.system_generated', 'logs');
    const swarmDir = join(coordBrain, '.system_generated', 'swarm');
    const subDir = join(coordBrain, '.system_generated', 'subagents');

    mkdirSync(join(coordBrain, '.system_generated', 'logs'), { recursive: true });
    mkdirSync(workerLogs, { recursive: true });
    mkdirSync(swarmDir, { recursive: true });
    mkdirSync(subDir, { recursive: true });

    const coordTx = join(coordBrain, '.system_generated', 'logs', 'transcript.jsonl');

    writeFileSync(coordTx, '');
    writeFileSync(
      join(workerLogs, 'transcript.jsonl'),
      `${JSON.stringify({ type: 'USER_INPUT', step_index: 1, created_at: '2026-12-08T01:00:00Z', content: 'worker brief' })}\n`
    );
    writeFileSync(
      join(swarmDir, 'swarm.json'),
      JSON.stringify({ version: 1, swarm_id: 'sw-1', created_at: '2026-12-08T01:00:00Z' })
    );
    writeFileSync(
      join(swarmDir, 'members.json'),
      JSON.stringify({
        title: 'Option C Build',
        members: {
          coordinator: { conversation_id: coordId, role: 'coordinator' },
          'bridge-lens': {
            conversation_id: workerId,
            role: 'worker',
            applied_model: 'gemini-4-neon',
            phase: 'Bridge',
            wake_mode: 'waiting',
            killed: false,
          },
        },
      })
    );
    writeFileSync(
      join(swarmDir, 'board.jsonl'),
      `${JSON.stringify({ seq: 2, agent: 'bridge-lens', text: '@coordinator [done] All tests green.' })}\n`
    );
    writeFileSync(
      join(subDir, `${workerId}.json`),
      JSON.stringify({
        conversationId: workerId,
        subagentDescriptor: { typeName: 'worker', role: 'Swarm Worker (bridge-lens)' },
        state: 'SUBAGENT_STATE_ALIVE',
        spawnStepIndex: 11,
      })
    );

    const db = new Database(join(rootDir, 'conversation_summaries.db'));

    db.run(`
      CREATE TABLE conversation_summaries (
        conversation_id TEXT PRIMARY KEY,
        parent_conversation_id TEXT,
        title TEXT,
        preview TEXT,
        step_count INTEGER,
        status TEXT,
        agent_name TEXT,
        killed INTEGER,
        last_modified_time TEXT
      )
    `);
    db.run(
      'INSERT INTO conversation_summaries VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)',
      workerId,
      coordId,
      'bridge-lens',
      'Built lens router',
      14,
      'CASCADE_RUN_STATUS_IDLE',
      'bridge-lens',
      0,
      '2026-12-08T01:10:00Z'
    );
    db.close();

    const resolved = {
      source: 'agy' as const,
      profilePath: '~/.gemini/antigravity',
      sessionFile: coordTx,
      displayFile: `~/.gemini/antigravity/brain/${coordId}/.system_generated/logs/transcript.jsonl`,
      sessionId: coordId,
      rootDir,
    };
    const lin = buildLineageResponse({
      blockId: 'block:sw',
      hostName: 'test-mac',
      homeDir: home,
      stateDir,
      resolved,
    });

    expect(lin.runs).toHaveLength(1);
    expect(lin.runs[0]!.kind).toBe('agy-swarm');
    expect(lin.runs[0]!.status).toBe('completed');
    expect(lin.runs[0]!.phases[0]!.stages[0]).toMatchObject({
      agentId: `g.${workerId}`,
      label: 'bridge-lens',
      status: 'done',
      verdict: 'done',
      hasTranscript: true,
    });
    expect(lin.agents).toHaveLength(1);
    expect(lin.agents[0]!.turnId).toBe('turn:agy-11');
    expect(resolveLineageAgentTranscript(home, resolved, `g.${workerId}`)?.sessionId).toBe(
      workerId
    );
  });
});

describe('Codex lock precedence, bounded header reader, thread_spawn_edges SQLite & input_image decode', () => {
  test('prefers thread-writer-locks over argv fork parent, reads first line bounded at 64 KiB, builds spawn edges, and serves kind-2 data URI', () => {
    const { home, stateDir } = makeFakeHome();
    const media = new MediaService({ homeDir: home, stateDir });
    const codexDir = join(home, '.codex');
    const dayDir = join(codexDir, 'sessions', '2026', '12', '08');

    mkdirSync(dayDir, { recursive: true });

    const parentId = '55555555-5555-4555-8555-555555555551';
    const childId = '55555555-5555-4555-8555-555555555552';
    const grandId = '55555555-5555-4555-8555-555555555553';

    const parentFile = join(dayDir, `rollout-2026-12-08-${parentId}.jsonl`);
    const childFile = join(dayDir, `rollout-2026-12-08-${childId}.jsonl`);
    const grandFile = join(dayDir, `rollout-2026-12-08-${grandId}.jsonl`);

    const jpegUri = `data:image/jpeg;base64,${SAMPLE_JPEG.toString('base64')}`;
    const pngUri = `data:image/png;base64,${SAMPLE_PNG.toString('base64')}`;

    writeFileSync(
      parentFile,
      `${JSON.stringify({ type: 'session_meta', payload: { id: parentId, cwd: '/repo/x', model: 'gpt-5.3-codex' } })}\n`
    );
    const childContent =
      [
        JSON.stringify({
          type: 'session_meta',
          payload: { id: childId, cwd: '/repo/x', model: 'gpt-5.3-codex' },
        }),
        JSON.stringify({
          type: 'response_item',
          timestamp: '2026-12-08T02:00:01Z',
          payload: {
            type: 'message',
            id: 'm_u',
            role: 'user',
            content: [
              { type: 'input_text', text: 'Check frame' },
              { type: 'input_image', image_url: { url: pngUri } },
            ],
          },
        }),
        JSON.stringify({
          type: 'response_item',
          timestamp: '2026-12-08T02:00:02Z',
          payload: {
            type: 'custom_tool_call',
            call_id: 'call_exec_1',
            name: 'exec',
            input: 'capture()',
          },
        }),
        JSON.stringify({
          type: 'response_item',
          timestamp: '2026-12-08T02:00:03Z',
          payload: {
            type: 'custom_tool_call_output',
            call_id: 'call_exec_1',
            output: [
              { type: 'input_text', text: 'Script completed\nWall time 0.4 seconds\nOutput:\nok' },
              { type: 'input_image', image_url: jpegUri, detail: 'original' },
            ],
          },
        }),
      ].join('\n') + '\n';

    writeFileSync(childFile, childContent);
    writeFileSync(
      grandFile,
      `${JSON.stringify({ type: 'session_meta', payload: { id: grandId, cwd: '/repo/x' } })}\n`
    );

    // Populate state_5.sqlite
    const db = new Database(join(codexDir, 'state_5.sqlite'));

    db.run(`
      CREATE TABLE threads (
        id TEXT PRIMARY KEY,
        rollout_path TEXT,
        created_at_ms INTEGER,
        updated_at_ms INTEGER,
        cwd TEXT,
        title TEXT,
        name TEXT,
        preview TEXT,
        model TEXT,
        tokens_used INTEGER,
        agent_nickname TEXT,
        agent_role TEXT
      )
    `);
    db.run(`
      CREATE TABLE thread_spawn_edges (
        parent_thread_id TEXT,
        child_thread_id TEXT PRIMARY KEY,
        status TEXT
      )
    `);
    db.run(
      'INSERT INTO threads VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
      parentId,
      parentFile,
      1000,
      5000,
      '/repo/x',
      'Parent',
      'parent',
      'Root',
      'gpt-5.3-codex',
      1000,
      null,
      null
    );
    db.run(
      'INSERT INTO threads VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
      childId,
      childFile,
      2000,
      6500,
      '/repo/x',
      'Child work',
      'child',
      'Inspecting frames',
      'gpt-5.3-codex',
      4200,
      'Mendel',
      'research'
    );
    db.run(
      'INSERT INTO threads VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
      grandId,
      grandFile,
      3000,
      4000,
      '/repo/x',
      'Nested check',
      'grand',
      'Deep check',
      'gpt-5.3-codex',
      800,
      'Noether',
      'verifier'
    );
    db.run('INSERT INTO thread_spawn_edges VALUES (?, ?, ?)', parentId, childId, 'closed');
    db.run('INSERT INTO thread_spawn_edges VALUES (?, ?, ?)', childId, grandId, 'open');
    db.close();

    // Lock points to childId even though argv says `codex fork <parentId>`.
    const proc: ProcessInfo = {
      lastExit: null,
      home,
      child: null,
      foreground: { pid: 7777, name: 'codex', argv0: 'codex', path: null, cwd: '/repo/x' },
      ancestors: [],
    };
    const resolvedChild = resolveCodexTranscript(home, '/repo/x', proc, {
      openFilesProvider: () =>
        new Map([[7777, [`n${codexDir}/thread-writer-locks/${childId}.lock`]]]),
      argvProvider: () => ['codex', 'fork', parentId],
    });

    expect(resolvedChild?.sessionId).toBe(childId);

    // Verify bounded 64 KiB first-line reader.
    const hugeLineFile = join(makeTempDir(), 'huge-header.jsonl');

    writeFileSync(hugeLineFile, `${'a'.repeat(200_000)}\nsecond\n`);
    const first = readFirstLineBounded(hugeLineFile);

    expect(first?.length).toBe(MAX_FIRST_LINE_BYTES);

    // Verify input_image kind-2 decoding (both message and custom_tool_call_output).
    const turns = parseCodexJsonl(childContent, 'block:x', {
      mediaService: media,
      filePath: childFile,
    });

    expect(turns).toHaveLength(2);
    expect(JSON.stringify(turns)).not.toContain('base64,');
    const userImg = turns[0]!.images![0]!;
    const toolImg = turns[1]!.tools[0]!.images![0]!;

    expect(turns[1]!.tools[0]!.durationMs).toBe(400);
    expect(turns[1]!.tools[0]!.exitCode).toBe(0);
    expect(Buffer.from(media.readMedia('block:x', userImg.mediaId).bytes).equals(SAMPLE_PNG)).toBe(
      true
    );
    const servedJpeg = media.readMedia('block:x', toolImg.mediaId);

    expect(servedJpeg.contentType).toBe('image/jpeg');
    expect(Buffer.from(servedJpeg.bytes).equals(SAMPLE_JPEG)).toBe(true);

    // Verify read-only SQLite thread_spawn_edges lineage BFS (depth 1 + depth 2).
    const parentResolved = {
      source: 'codex' as const,
      profilePath: '~/.codex',
      sessionFile: parentFile,
      displayFile: `~/.codex/sessions/2026/12/08/rollout-2026-12-08-${parentId}.jsonl`,
      sessionId: parentId,
      rootDir: codexDir,
    };
    const lin = buildLineageResponse({
      blockId: 'block:xp',
      hostName: 'test-mac',
      homeDir: home,
      stateDir,
      resolved: parentResolved,
    });

    expect(lin.agents).toHaveLength(2);
    expect(lin.agents[0]).toMatchObject({
      agentId: `x.${childId}`,
      parentAgentId: null,
      depth: 1,
      label: 'Mendel',
      status: 'done',
      durationMs: 4500,
      tokens: 4200,
      hasTranscript: true,
    });
    expect(lin.agents[1]).toMatchObject({
      agentId: `x.${grandId}`,
      parentAgentId: `x.${childId}`,
      depth: 2,
      label: 'Noether',
      status: 'running',
    });
    expect(resolveLineageAgentTranscript(home, parentResolved, `x.${childId}`)?.sessionFile).toBe(
      realpathSync(childFile)
    );
  });
});

describe('MediaService security (HMAC, cross-block, SVG rejection, headers, roots, key mode)', () => {
  test('enforces mode 0600 media.key, rejects forged/cross-block/rewritten/SVG/outside-root, and sets nosniff + sandbox CSP headers', async () => {
    const { home, stateDir } = makeFakeHome();
    const media = new MediaService({ homeDir: home, stateDir });

    const keyStat = statSync(join(stateDir, 'media.key'));

    expect(keyStat.size).toBe(32);
    expect(keyStat.mode & 0o777).toBe(0o600);

    // Sniffer accepts PNG, JPEG, GIF, WebP and rejects SVG/text.
    expect(sniffImageMime(SAMPLE_PNG)).toBe('image/png');
    expect(sniffImageMime(SAMPLE_JPEG)).toBe('image/jpeg');
    expect(sniffImageMime(SAMPLE_GIF)).toBe('image/gif');
    expect(sniffImageMime(SAMPLE_WEBP)).toBe('image/webp');
    expect(sniffImageMime(SAMPLE_SVG)).toBeNull();
    expect(sniffImageMime(Buffer.from('<?xml version="1.0"?><svg></svg>'))).toBeNull();

    const imgPath = join(home, '.gemini', 'antigravity', 'brain', 'good.png');
    const disguisedSvgPath = join(home, '.gemini', 'antigravity', 'brain', 'evil.png');
    const outsidePath = join(makeTempDir(), 'outside.png');

    writeFileSync(imgPath, SAMPLE_PNG);
    writeFileSync(disguisedSvgPath, SAMPLE_SVG);
    writeFileSync(outsidePath, SAMPLE_PNG);

    // Outside allowed roots cannot even be minted.
    expect(media.mintMediaId('block:a', 3, outsidePath, 0, SAMPLE_PNG.byteLength, 0)).toBeNull();

    // Valid token works for block:a with exact security headers.
    const validId = media.mintMediaId('block:a', 3, imgPath, 0, SAMPLE_PNG.byteLength, 0)!;

    expect(validId).toBeTruthy();
    const res = media.createMediaResponse('block:a', validId);

    expect(res.status).toBe(200);
    expect(res.headers.get('content-type')).toBe('image/png');
    expect(res.headers.get('x-content-type-options')).toBe('nosniff');
    expect(res.headers.get('cache-control')).toBe('private, max-age=31536000, immutable');
    expect(res.headers.get('content-security-policy')).toBe("default-src 'none'; sandbox");

    // Cross-block token -> 404 media_gone.
    expect(() => media.readMedia('block:b', validId)).toThrow(LensError);

    try {
      media.readMedia('block:b', validId);
    } catch (e) {
      expect((e as LensError).status).toBe(404);
      expect((e as LensError).code).toBe('media_gone');
    }

    // Forged / bit-flipped HMAC -> 404 media_gone.
    const [bodyPart, macPart] = validId.split('.');
    const flippedChar = macPart![0] === 'A' ? 'B' : 'A';
    const forged = `${bodyPart}.${flippedChar}${macPart!.slice(1)}`;

    expect(() => media.readMedia('block:a', forged)).toThrow(LensError);

    // Disguised SVG bytes (even with .png filename or minted base64 claiming image/png) -> rejected!
    const svgFileToken = media.mintMediaId(
      'block:a',
      3,
      disguisedSvgPath,
      0,
      SAMPLE_SVG.byteLength,
      0
    )!;

    expect(() => media.readMedia('block:a', svgFileToken)).toThrow(LensError);

    const claudeSvgJsonl = join(home, '.claude', 'projects', 'svg.jsonl');
    const svgLine = JSON.stringify({
      type: 'user',
      message: {
        content: [
          {
            type: 'image',
            source: {
              type: 'base64',
              media_type: 'image/png',
              data: SAMPLE_SVG.toString('base64'),
            },
          },
        ],
      },
    });

    writeFileSync(claudeSvgJsonl, `${svgLine}\n`);
    const svgJsonlToken = media.mintMediaId(
      'block:a',
      1,
      claudeSvgJsonl,
      0,
      Buffer.byteLength(svgLine, 'utf8'),
      0
    )!;

    expect(() => media.readMedia('block:a', svgJsonlToken)).toThrow(LensError);

    // Modified file size -> 404 media_gone.
    writeFileSync(imgPath, Buffer.concat([SAMPLE_PNG, Buffer.from([0x00])]));
    expect(() => media.readMedia('block:a', validId)).toThrow(LensError);

    // Re-instantiating MediaService from same stateDir reloads media.key & files.json!
    const img2 = join(home, '.gemini', 'antigravity', 'brain', 'persisted.webp');

    writeFileSync(img2, SAMPLE_WEBP);
    const id2 = media.mintMediaId('block:a', 3, img2, 0, SAMPLE_WEBP.byteLength, 0)!;
    const reloaded = new MediaService({ homeDir: home, stateDir });

    expect(reloaded.readMedia('block:a', id2).contentType).toBe('image/webp');
  });

  test('M2 & M3: confines allowed roots to real subdirs inside homeDir, blocks symlink escapes & credential files, and rejects swapped FIFOs without blocking', () => {
    const { home, stateDir } = makeFakeHome();
    const outsideDir = makeTempDir();
    const outsideFile = join(outsideDir, 'secret.png');
    const claudeJsonFile = join(home, '.claude.json');
    const claudeCreds = join(home, '.claude', '.credentials.json');
    const codexAuth = join(home, '.codex', 'auth.json');
    const agySecret = join(home, '.gemini', 'antigravity', 'secret.json');
    const claudeUploads = join(home, '.claude', 'uploads');
    const codexArchived = join(home, '.codex', 'archived_sessions');

    mkdirSync(claudeUploads, { recursive: true });
    mkdirSync(codexArchived, { recursive: true });
    writeFileSync(outsideFile, SAMPLE_PNG);
    writeFileSync(claudeJsonFile, '{"oauth":"secret"}\n');
    writeFileSync(claudeCreds, '{"accessToken":"secret"}\n');
    writeFileSync(codexAuth, '{"apiKey":"secret"}\n');
    writeFileSync(agySecret, '{"token":"secret"}\n');

    // Attempt symlink widening outside homeDir and back to homeDir itself.
    symlinkSync(outsideDir, join(home, '.claude-escape'));
    symlinkSync(home, join(home, '.claude-self'));
    mkdirSync(join(home, '.claude-sub-escape'), { recursive: true });
    symlinkSync(outsideDir, join(home, '.claude-sub-escape', 'projects'));
    symlinkSync(outsideDir, join(home, '.gemini', 'antigravity-escape'));

    // Internal symlinked subdir inside homeDir (e.g. ~/.claude-work/projects -> ~/.claude/projects) stays allowed.
    mkdirSync(join(home, '.claude-work'), { recursive: true });
    symlinkSync(join(home, '.claude', 'projects'), join(home, '.claude-work', 'projects'));

    const extraDir = makeTempDir();
    const extraFile = join(outsideDir, 'not-a-dir.txt');

    writeFileSync(extraFile, 'nope');
    const media = new MediaService({
      homeDir: home,
      stateDir,
      extraAllowedRoots: [extraDir, extraFile],
    });

    const roots = media.getAllowedRoots();

    expect(roots).not.toContain(realpathSync(claudeJsonFile));
    expect(roots).not.toContain(realpathSync(outsideDir));
    expect(roots).not.toContain(realpathSync(home));
    expect(roots).not.toContain(realpathSync(extraFile));
    expect(roots).toContain(realpathSync(join(home, '.claude', 'projects')));
    expect(roots).toContain(realpathSync(claudeUploads));
    expect(roots).toContain(realpathSync(join(home, '.codex', 'sessions')));
    expect(roots).toContain(realpathSync(codexArchived));
    expect(roots).toContain(realpathSync(join(home, '.gemini', 'antigravity', 'brain')));
    expect(roots).toContain(realpathSync(extraDir));

    // Credential files, ~/.claude.json, and symlink-escaped files cannot be minted.
    expect(media.mintMediaId('block:a', 4, claudeJsonFile, 0, 10, 0)).toBeNull();
    expect(media.mintMediaId('block:a', 4, claudeCreds, 0, 10, 0)).toBeNull();
    expect(media.mintMediaId('block:a', 4, codexAuth, 0, 10, 0)).toBeNull();
    expect(media.mintMediaId('block:a', 4, agySecret, 0, 10, 0)).toBeNull();
    expect(media.mintMediaId('block:a', 3, outsideFile, 0, SAMPLE_PNG.byteLength, 0)).toBeNull();
    expect(
      media.mintMediaId(
        'block:a',
        3,
        join(home, '.claude-sub-escape', 'projects', 'secret.png'),
        0,
        SAMPLE_PNG.byteLength,
        0
      )
    ).toBeNull();

    // Legitimate subdirs (uploads, archived_sessions, extraDir) still work.
    const uploadImg = join(claudeUploads, 'up.png');
    const archivedTxt = join(codexArchived, 'old.txt');

    writeFileSync(uploadImg, SAMPLE_PNG);
    writeFileSync(archivedTxt, 'archived output');
    expect(media.mintMediaId('block:a', 3, uploadImg, 0, SAMPLE_PNG.byteLength, 0)).toBeTruthy();
    expect(media.mintMediaId('block:a', 4, archivedTxt, 0, 15, 0)).toBeTruthy();

    // M3: swapping a registered file with a FIFO fails immediately (O_NONBLOCK + fstatSync) instead of hanging.
    const fifoKind4Path = join(home, '.claude', 'projects', 'swap-fifo.txt');
    const fifoKind3Path = join(home, '.gemini', 'antigravity', 'brain', 'swap-fifo.png');

    writeFileSync(fifoKind4Path, 'hello-world-text');
    writeFileSync(fifoKind3Path, SAMPLE_PNG);
    const tok4 = media.mintMediaId('block:a', 4, fifoKind4Path, 0, 16, 0)!;
    const tok3 = media.mintMediaId('block:a', 3, fifoKind3Path, 0, SAMPLE_PNG.byteLength, 0)!;

    expect(tok4).toBeTruthy();
    expect(tok3).toBeTruthy();
    unlinkSync(fifoKind4Path);
    unlinkSync(fifoKind3Path);
    expect(Bun.spawnSync(['mkfifo', fifoKind4Path]).exitCode).toBe(0);
    expect(Bun.spawnSync(['mkfifo', fifoKind3Path]).exitCode).toBe(0);

    expect(() => media.readMedia('block:a', tok4)).toThrow(LensError);
    expect(() => media.readMedia('block:a', tok3)).toThrow(LensError);
  });
});

describe('Commands extraction across Claude, Codex, and Antigravity', () => {
  test('extracts Claude Bash ok/error/interrupted/background, overflow mediaId, and pagination', () => {
    const { home, stateDir } = makeFakeHome();
    const media = new MediaService({ homeDir: home, stateDir });
    const file = join(home, '.claude', 'projects', 'cmds.jsonl');
    const longOut = `HEAD\n${'line\n'.repeat(500)}TAIL_MARKER`;

    writeFileSync(
      file,
      [
        JSON.stringify({
          type: 'assistant',
          cwd: '/repo',
          timestamp: '2026-12-08T01:00:00Z',
          message: {
            id: 'm1',
            content: [
              {
                type: 'tool_use',
                id: 'b1',
                name: 'Bash',
                input: { command: 'git status', description: 'Check repo' },
              },
              { type: 'tool_use', id: 'b2', name: 'Bash', input: { command: 'git log badref' } },
              {
                type: 'tool_use',
                id: 'b3',
                name: 'Bash',
                input: { command: 'sleep 99', run_in_background: true },
              },
              { type: 'tool_use', id: 'b4', name: 'Bash', input: { command: 'long-cmd' } },
            ],
          },
        }),
        JSON.stringify({
          type: 'user',
          timestamp: '2026-12-08T01:00:02Z',
          message: {
            content: [
              { type: 'tool_result', tool_use_id: 'b1', is_error: false, content: 'clean' },
            ],
          },
          toolUseResult: { stdout: 'clean', stderr: '', interrupted: false },
        }),
        JSON.stringify({
          type: 'user',
          timestamp: '2026-12-08T01:00:03Z',
          message: {
            content: [
              {
                type: 'tool_result',
                tool_use_id: 'b2',
                is_error: true,
                content: 'Exit code 128\nfatal: bad revision',
              },
            ],
          },
          toolUseResult: 'Error: Exit code 128',
        }),
        JSON.stringify({
          type: 'user',
          timestamp: '2026-12-08T01:00:04Z',
          message: {
            content: [
              { type: 'tool_result', tool_use_id: 'b3', is_error: false, content: 'running bg' },
            ],
          },
          toolUseResult: { backgroundTaskId: 'bf123', stdout: '', stderr: '' },
        }),
        JSON.stringify({
          type: 'user',
          timestamp: '2026-12-08T01:00:05Z',
          message: {
            content: [
              { type: 'tool_result', tool_use_id: 'b4', is_error: false, content: longOut },
            ],
          },
          toolUseResult: { stdout: longOut, stderr: '', interrupted: false },
        }),
      ].join('\n') + '\n'
    );

    const resolved = {
      source: 'claude' as const,
      profilePath: '~/.claude',
      sessionFile: file,
      displayFile: '~/.claude/projects/cmds.jsonl',
      sessionId: 'cmds',
    };

    const page1 = extractCommandsResponse({
      blockId: 'block:cmd',
      resolved,
      limit: 2,
      mediaService: media,
    });

    expect(page1.hasMore).toBe(true);
    expect(page1.commands.map((c) => c.id)).toEqual(['b4', 'b3']);
    expect(page1.commands[0]!.truncated).toBe(true);
    expect(page1.commands[0]!.outputMediaId).toBeTruthy();
    expect(
      Buffer.from(media.readMedia('block:cmd', page1.commands[0]!.outputMediaId!).bytes).toString(
        'utf8'
      )
    ).toContain('TAIL_MARKER');
    expect(page1.commands[1]).toMatchObject({
      background: true,
      status: 'running',
      exitCode: null,
    });

    const page2 = extractCommandsResponse({
      blockId: 'block:cmd',
      resolved,
      before: page1.nextBefore,
      limit: 10,
      mediaService: media,
    });

    expect(page2.hasMore).toBe(false);
    expect(page2.commands.map((c) => [c.id, c.status, c.exitCode])).toEqual([
      ['b2', 'error', 128],
      ['b1', 'ok', 0],
    ]);
  });

  test('extracts Codex exec/exec_command/CommandExecution and Antigravity run_command exit codes', () => {
    const { home } = makeFakeHome();
    const codexFile = join(home, '.codex', 'sessions', 'r.jsonl');

    writeFileSync(
      codexFile,
      [
        JSON.stringify({ type: 'session_meta', payload: { id: 't1', cwd: '/repo/c' } }),
        JSON.stringify({
          type: 'response_item',
          timestamp: '2026-12-08T01:00:00Z',
          payload: { type: 'custom_tool_call', call_id: 'c1', name: 'exec', input: 'text("hi")' },
        }),
        JSON.stringify({
          type: 'response_item',
          timestamp: '2026-12-08T01:00:01Z',
          payload: {
            type: 'custom_tool_call_output',
            call_id: 'c1',
            output: [
              { type: 'input_text', text: 'Script completed\nWall time 0.3 seconds\nOutput:\nhi' },
            ],
          },
        }),
        JSON.stringify({
          type: 'response_item',
          timestamp: '2026-12-08T01:00:02Z',
          payload: {
            type: 'function_call',
            call_id: 'c2',
            name: 'exec_command',
            arguments: JSON.stringify({ cmd: 'bun test', workdir: '/repo/c' }),
          },
        }),
        JSON.stringify({
          type: 'response_item',
          timestamp: '2026-12-08T01:00:04Z',
          payload: {
            type: 'function_call_output',
            call_id: 'c2',
            output: 'FAIL\nProcess exited with code 2',
          },
        }),
        JSON.stringify({
          type: 'event_msg',
          timestamp: '2026-12-08T01:00:05Z',
          payload: {
            type: 'item_completed',
            item: {
              id: 'c3',
              type: 'CommandExecution',
              command: ['/bin/zsh', '-lc', 'ls -la'],
              exit_code: 0,
              duration_ms: 55,
              aggregated_output: 'total 0',
            },
          },
        }),
      ].join('\n') + '\n'
    );

    const codexRes = extractCommandsResponse({
      blockId: 'block:cx',
      resolved: {
        source: 'codex',
        profilePath: '~/.codex',
        sessionFile: codexFile,
        displayFile: '~/.codex/sessions/r.jsonl',
        sessionId: 't1',
      },
    });

    expect(codexRes.commands.map((c) => [c.id, c.status, c.exitCode, c.durationMs])).toEqual([
      ['c3', 'ok', 0, 55],
      ['c2', 'error', 2, 2000],
      ['c1', 'ok', 0, 300],
    ]);

    const agyFile = join(home, '.gemini', 'antigravity', 'brain', 'agy.jsonl');

    writeFileSync(
      agyFile,
      [
        JSON.stringify({
          type: 'PLANNER_RESPONSE',
          step_index: 5,
          created_at: '2026-12-08T02:00:00Z',
          tool_calls: [
            { name: 'run_command', args: { CommandLine: '"false"', toolSummary: '"Fail cmd"' } },
            { name: 'run_command', args: { CommandLine: '"echo skipped"' } },
          ],
        }),
        JSON.stringify({
          type: 'GENERIC',
          step_index: 6,
          created_at: '2026-12-08T02:00:03Z',
          status: 'DONE',
          content:
            'Created At: 2026-12-08T02:00:00Z\nCompleted At: 2026-12-08T02:00:02Z\nCommand exited with code 7.\nCommand output:\nboom',
        }),
        JSON.stringify({
          type: 'USER_INPUT',
          step_index: 7,
          created_at: '2026-12-08T02:00:05Z',
          content: 'stop',
        }),
      ].join('\n') + '\n'
    );

    const agyRes = extractCommandsResponse({
      blockId: 'block:ag',
      resolved: {
        source: 'agy',
        profilePath: '~/.gemini/antigravity',
        sessionFile: agyFile,
        displayFile: '~/.gemini/antigravity/brain/agy.jsonl',
        sessionId: 'ag1',
      },
    });

    expect(agyRes.commands.map((c) => [c.id, c.status, c.exitCode, c.durationMs])).toEqual([
      ['agy-5-1', 'interrupted', null, null],
      ['agy-5-0', 'error', 7, 2000],
    ]);
  });
});

describe('Git branch diff, patchHash invalidation, and option/path injection rejection', () => {
  test('computes merge-base branch diff, updates patchHash on edit, filters path, and rejects -evil / ../escape', async () => {
    const repo = makeTempDir('rex-git-');
    const git = new GitCache(0);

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
    writeFileSync(join(repo, 'a.ts'), 'export const a = 1;\n');
    writeFileSync(join(repo, 'b.ts'), 'export const b = 1;\n');
    run(['add', '--', 'a.ts', 'b.ts']);
    run(['commit', '-m', 'base']);

    run(['checkout', '-b', 'feat/branch-diff']);
    writeFileSync(join(repo, 'a.ts'), 'export const a = 2;\n');
    run(['add', '--', 'a.ts']);
    run(['commit', '-m', 'change a']);

    // Advance main independently to ensure merge-base (not tip diff) is used.
    run(['checkout', 'main']);
    writeFileSync(join(repo, 'main-only.ts'), 'export const m = 1;\n');
    run(['add', '--', 'main-only.ts']);
    run(['commit', '-m', 'main diverges']);

    run(['checkout', 'feat/branch-diff']);
    writeFileSync(join(repo, 'b.ts'), 'export const b = 99;\n');

    // Working diff only sees b.ts.
    const working = await git.getDiff(repo);

    expect(working.mode).toBe('working');
    expect(working.files.map((f) => f.path)).toEqual(['b.ts']);
    expect(working.bases).toContain('main');

    // Branch diff against merge-base(main, HEAD) sees both a.ts (committed) and b.ts (working),
    // and does NOT revert main-only.ts!
    const branch = await git.getDiff(repo, { mode: 'branch', base: 'main' });

    expect(branch.mode).toBe('branch');
    expect(branch.base?.ref).toBe('main');
    expect(branch.base?.sha).not.toBe(branch.base?.mergeBaseSha);
    expect(branch.head?.branch).toBe('feat/branch-diff');
    expect(branch.files.map((f) => f.path).sort()).toEqual(['a.ts', 'b.ts']);
    expect(branch.stats).toEqual({ additions: 2, deletions: 2, filesChanged: 2 });

    const bFileBefore = branch.files.find((f) => f.path === 'b.ts')!;

    // Single-path filter.
    const filtered = await git.getDiff(repo, { mode: 'branch', base: 'main', path: 'a.ts' });

    expect(filtered.files.map((f) => f.path)).toEqual(['a.ts']);

    // Editing b.ts keeps fileId stable and changes patchHash!
    writeFileSync(join(repo, 'b.ts'), 'export const b = 100;\n');
    const branchAfter = await git.getDiff(repo, { mode: 'branch', base: 'main' });
    const bFileAfter = branchAfter.files.find((f) => f.path === 'b.ts')!;

    expect(bFileAfter.fileId).toBe(bFileBefore.fileId);
    expect(bFileAfter.patchHash).not.toBe(bFileBefore.patchHash);

    // Option & path traversal rejection (400 invalid_request).
    await expect(git.getDiff(repo, { mode: 'branch', base: '-evil' })).rejects.toMatchObject({
      status: 400,
      code: 'invalid_request',
    });
    await expect(
      git.getDiff(repo, { mode: 'branch', base: '--output=/tmp/pwn' })
    ).rejects.toMatchObject({
      status: 400,
      code: 'invalid_request',
    });
    await expect(git.getDiff(repo, { path: '../escape' })).rejects.toMatchObject({
      status: 400,
      code: 'invalid_request',
    });
    await expect(git.getDiff(repo, { path: '/etc/passwd' })).rejects.toMatchObject({
      status: 400,
      code: 'invalid_request',
    });
  });
});

describe('routes-lens HTTP handler (demo fixtures + live security checks) & incremental watcher', () => {
  test('serves demo lineage, stage transcript with real PNG mediaId, commands, diff, and rejects bad params with 400/404', async () => {
    const { home, stateDir } = makeFakeHome();
    const demoBlockId = 'block:019af8a0-2001-7000-8000-000000000001';
    const fixturesDir = resolve(import.meta.dir, '../../shared/fixtures');

    // Assert every agentId in demo-lineage.json satisfies AGENT_ID_RE.
    const rawDemoLin = JSON.parse(readFileSync(join(fixturesDir, 'demo-lineage.json'), 'utf8')) as {
      byBlockId: Record<
        string,
        {
          runs: Array<{ phases: Array<{ stages: Array<{ agentId: string }> }> }>;
          agents: Array<{ agentId: string }>;
        }
      >;
    };

    for (const entry of Object.values(rawDemoLin.byBlockId)) {
      for (const r of entry.runs) {
        for (const p of r.phases) {
          for (const s of p.stages) {
            expect(AGENT_ID_RE.test(s.agentId)).toBe(true);
          }
        }
      }

      for (const a of entry.agents) {
        expect(AGENT_ID_RE.test(a.agentId)).toBe(true);
      }
    }

    const demoDiffs = JSON.parse(readFileSync(join(fixturesDir, 'demo-diffs.json'), 'utf8')) as {
      byBlockId: Record<string, DiffResponse>;
    };

    const router = createLensRouter({
      homeDir: home,
      stateDir,
      fixturesDir,
      blocks: {
        async getBlockContext(blockId): Promise<BlockContext | null> {
          if (blockId !== demoBlockId) {
            return null;
          }

          return {
            blockId,
            agent: 'claude',
            cwd: '/Users/dev/Developer/proj/rex-app',
            title: 'Bridge WS & Guarded Send',
            process: null,
            transcript: null,
          };
        },
        getHostName: () => 'my-mac',
        isDemoMode: () => true,
        async getDemoDiff(blockId) {
          return demoDiffs.byBlockId[blockId] ?? null;
        },
      },
    });

    const get = (pathAndQuery: string, headers?: Record<string, string>) => {
      const url = new URL(`http://127.0.0.1:7460${pathAndQuery}`);

      return router.handleRequest(new Request(url.toString(), { method: 'GET', headers }), url);
    };

    // 1. Lineage + ETag 304
    const linRes = (await get(`/api/blocks/${encodeURIComponent(demoBlockId)}/lineage`))!;

    expect(linRes.status).toBe(200);
    const etag = linRes.headers.get('etag');

    expect(etag).toBeTruthy();
    const linBody = (await linRes.json()) as {
      runs: Array<{ name: string; phases: Array<{ title: string }> }>;
    };

    expect(linBody.runs[0]!.name).toBe('checkout-train-3');
    expect(linBody.runs[0]!.phases.map((p) => p.title)).toEqual([
      'Review',
      'Fix',
      'Merge',
      'Verify',
      'Close',
    ]);

    const notMod = (await get(`/api/blocks/${demoBlockId}/lineage`, { 'if-none-match': etag! }))!;

    expect(notMod.status).toBe(304);

    // 2. Stage transcript emits real HMAC kind-3 mediaId pointing to demo-image-sample.png
    const stageId = 'cw.wf_10e4bd80-6b5.a3e90ba8b59bfb3c5';
    const stageRes = (await get(`/api/blocks/${demoBlockId}/lineage/${stageId}/transcript`))!;

    expect(stageRes.status).toBe(200);
    const stageBody = (await stageRes.json()) as {
      agentId: string;
      turns: Array<{ tools: Array<{ images?: Array<{ mediaId: string; url: string }> }> }>;
    };

    expect(stageBody.agentId).toBe(stageId);
    const demoImg = stageBody.turns[1]!.tools[0]!.images![0]!;
    const mediaRes = (await get(demoImg.url))!;

    expect(mediaRes.status).toBe(200);
    expect(mediaRes.headers.get('content-type')).toBe('image/png');
    expect(mediaRes.headers.get('x-content-type-options')).toBe('nosniff');
    expect(mediaRes.headers.get('content-security-policy')).toBe("default-src 'none'; sandbox");
    expect(Buffer.from(await mediaRes.arrayBuffer()).equals(SAMPLE_PNG)).toBe(true);

    // Cross-block access via HTTP returns 404 media_gone.
    const crossRes = (await get(`/api/blocks/block:other/media/${demoImg.mediaId}`))!;

    expect(crossRes.status).toBe(404);
    expect(((await crossRes.json()) as { error: { code: string } }).error.code).toBe('media_gone');

    // Traversal agentId via HTTP returns 400 invalid_request.
    const badAgent = (await get(`/api/blocks/${demoBlockId}/lineage/..%2Fsecret/transcript`))!;

    expect(badAgent.status).toBe(400);

    // 3. Commands route with agentId filter.
    const cmdRes = (await get(`/api/blocks/${demoBlockId}/commands?agentId=${stageId}`))!;

    expect(cmdRes.status).toBe(200);
    const cmdBody = (await cmdRes.json()) as { commands: Array<{ id: string }> };

    expect(cmdBody.commands.map((c) => c.id)).toEqual(['toolu_2001_stage_01']);

    // 4. Diff route with branch mode + injection guards.
    const diffRes = (await get(
      `/api/blocks/${demoBlockId}/diff?mode=branch&path=bridge/src/send.ts`
    ))!;

    expect(diffRes.status).toBe(200);
    const diffBody = (await diffRes.json()) as {
      mode: string;
      files: Array<{ path: string; fileId: string; patchHash: string }>;
    };

    expect(diffBody.mode).toBe('branch');
    expect(diffBody.files).toHaveLength(1);
    expect(diffBody.files[0]!.fileId).toMatch(/^f_[0-9a-f]{16}$/);
    expect(diffBody.files[0]!.patchHash).toMatch(/^[0-9a-f]{16}$/);

    const badBase = (await get(`/api/blocks/${demoBlockId}/diff?mode=branch&base=-evil`))!;

    expect(badBase.status).toBe(400);
    const badPath = (await get(`/api/blocks/${demoBlockId}/diff?path=../escape`))!;

    expect(badPath.status).toBe(400);

    // Non-matching route returns null for server.ts fallback.
    expect(await get('/api/health')).toBeNull();
  });

  test('watchTranscriptFile tails incrementally emitting onAppend and onUpdate', async () => {
    const { home } = makeFakeHome();
    const file = join(home, '.claude', 'projects', 'watch.jsonl');

    writeFileSync(
      file,
      `${JSON.stringify({
        type: 'assistant',
        uuid: 'a1',
        timestamp: '2026-12-08T01:00:00Z',
        message: {
          id: 'm1',
          content: [{ type: 'tool_use', id: 'tu1', name: 'Bash', input: { command: 'echo 1' } }],
        },
      })}\n`
    );

    const indexes = new TranscriptIndexRegistry();
    const appended: string[] = [];
    const updated: string[] = [];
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
        onAppend: (turns) => appended.push(...turns.map((t) => t.turnId)),
        onUpdate: (turn) => updated.push(`${turn.turnId}:${turn.tools[0]?.status}`),
      },
      { indexes, pollIntervalMs: 80 }
    );

    try {
      // Append tool_result (updates m1) AND a new user turn (appends u2).
      appendFileSync(
        file,
        [
          JSON.stringify({
            type: 'user',
            uuid: 'ures',
            timestamp: '2026-12-08T01:00:01Z',
            message: { content: [{ type: 'tool_result', tool_use_id: 'tu1', content: '1' }] },
          }),
          JSON.stringify({
            type: 'user',
            uuid: 'u2',
            timestamp: '2026-12-08T01:00:02Z',
            message: { content: 'next message' },
          }),
        ].join('\n') + '\n'
      );

      await Bun.sleep(280);
      expect(updated).toContain('turn:m1:ok');
      expect(appended).toContain('turn:u2');
    } finally {
      stop();
    }
  });

  test('live routes-lens returns 409 cursor_stale on truncated stage transcript, invalidates ETag on journal write, and tracks git rename oldPath', async () => {
    const { home, stateDir } = makeFakeHome();
    const sessId = 'sess-live-http';
    const projDir = join(home, '.claude', 'projects', '-repo-live');
    const sessFile = join(projDir, `${sessId}.jsonl`);
    const wfSubDir = join(projDir, sessId, 'subagents', 'workflows', 'wf_abc-1');

    mkdirSync(wfSubDir, { recursive: true });
    writeFileSync(
      sessFile,
      `${JSON.stringify({ type: 'user', uuid: 'u0', timestamp: '2026-12-08T01:00:00Z', message: { content: 'go' } })}\n`
    );
    const journalPath = join(wfSubDir, 'journal.jsonl');

    writeFileSync(
      journalPath,
      `${JSON.stringify({ type: 'started', key: 'k1', agentId: 'astage1', label: 'verify:flows', phase: 'Verify' })}\n`
    );
    const stageFile = join(wfSubDir, 'agent-astage1.jsonl');

    writeFileSync(
      stageFile,
      [
        JSON.stringify({
          isSidechain: true,
          type: 'user',
          uuid: 's1',
          timestamp: '2026-12-08T01:00:01Z',
          message: { content: 'first long message padding' },
        }),
        JSON.stringify({
          isSidechain: true,
          type: 'user',
          uuid: 's2',
          timestamp: '2026-12-08T01:00:02Z',
          message: { content: 'second long message padding' },
        }),
      ].join('\n') + '\n'
    );

    const repo = makeTempDir('rex-rename-');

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
    writeFileSync(
      join(repo, 'old-name.ts'),
      'export const value = 12345;\nexport const two = 2;\n'
    );
    run(['add', '--', 'old-name.ts']);
    run(['commit', '-m', 'init']);
    run(['mv', 'old-name.ts', 'new-name.ts']);

    const blockId = 'block:live-1';
    const router = createLensRouter({
      homeDir: home,
      stateDir,
      blocks: {
        async getBlockContext(id) {
          if (id !== blockId) {
            return null;
          }

          return {
            blockId,
            agent: 'claude',
            cwd: repo,
            title: 'Live',
            process: null,
            transcript: {
              source: 'claude',
              profilePath: '~/.claude',
              sessionFile: sessFile,
              displayFile: `~/.claude/projects/-repo-live/${sessId}.jsonl`,
              sessionId: sessId,
            },
          };
        },
        getHostName: () => 'test-mac',
        isDemoMode: () => false,
      },
    });

    const get = (pathAndQuery: string, headers?: Record<string, string>) => {
      const url = new URL(`http://127.0.0.1:7460${pathAndQuery}`);

      return router.handleRequest(new Request(url.toString(), { method: 'GET', headers }), url);
    };

    // ETag changes when journal.jsonl receives a result row.
    const lin1 = (await get(`/api/blocks/${blockId}/lineage`))!;
    const etag1 = lin1.headers.get('etag')!;

    expect((await get(`/api/blocks/${blockId}/lineage`, { 'if-none-match': etag1 }))!.status).toBe(
      304
    );
    appendFileSync(
      journalPath,
      `${JSON.stringify({ type: 'result', key: 'k1', agentId: 'astage1', result: { verdict: 'pass', summary: 'ok' } })}\n`
    );
    const lin2 = (await get(`/api/blocks/${blockId}/lineage`, { 'if-none-match': etag1 }))!;

    expect(lin2.status).toBe(200);
    expect(lin2.headers.get('etag')).not.toBe(etag1);

    // Stage transcript pagination returns 409 cursor_stale after shrink.
    const stageId = 'cw.wf_abc-1.astage1';
    const p1 = (await (await get(
      `/api/blocks/${blockId}/lineage/${stageId}/transcript?limit=1`
    ))!.json()) as { cursor: { oldest: string } };

    writeFileSync(
      stageFile,
      `${JSON.stringify({ isSidechain: true, type: 'user', uuid: 's3', timestamp: '2026-12-08T01:00:03Z', message: { content: 'short' } })}\n`
    );
    const staleRes = (await get(
      `/api/blocks/${blockId}/lineage/${stageId}/transcript?before=${encodeURIComponent(p1.cursor.oldest)}&limit=1`
    ))!;

    expect(staleRes.status).toBe(409);
    expect(((await staleRes.json()) as { error: { code: string } }).error.code).toBe(
      'cursor_stale'
    );

    // Async chunked indexer works on multi-chunk file.
    const asyncIdx = new TranscriptIndex(stageFile, 'claude');
    const asyncDelta = await asyncIdx.updateAsync();

    expect(asyncDelta.addedIndices).toHaveLength(1);

    // Rename tracks oldPath in extended diff.
    const diffRes = (await (await get(`/api/blocks/${blockId}/diff`))!.json()) as {
      files: Array<{ path: string; oldPath: string | null; status: string }>;
    };

    expect(diffRes.files[0]).toMatchObject({
      path: 'new-name.ts',
      oldPath: 'old-name.ts',
      status: 'renamed',
    });
  });
});
