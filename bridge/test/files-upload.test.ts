import { afterEach, describe, expect, test } from 'bun:test';
import { existsSync, mkdtempSync, readFileSync, readdirSync, rmSync, utimesSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { parseConfig } from '../src/config.ts';
import { DemoBridgeEngine } from '../src/demo.ts';
import {
  BLOCK_FILES_CAPABILITY,
  LOCAL_FILE_TTL_MS,
  MAX_UPLOAD_BYTES,
  MAX_UPLOAD_NAME_BYTES,
  safeUploadName,
  storeUploadLocally,
  tryHandleFilesRoute,
  type FileUploadEngine,
  type StagedUpload,
  type UploadedFile,
} from '../src/routes-files.ts';
import { startBridgeServer, type RunningBridgeServer } from '../src/server.ts';
import { BridgeError } from '../src/types.ts';

const tempDirs: string[] = [];
const servers: RunningBridgeServer[] = [];

afterEach(async () => {
  for (const srv of servers.splice(0)) {
    await srv.stop();
  }

  for (const dir of tempDirs.splice(0)) {
    rmSync(dir, { recursive: true, force: true });
  }
});

function tempDir(): string {
  const dir = mkdtempSync(join(tmpdir(), 'rex-files-'));

  tempDirs.push(dir);

  return dir;
}

/** Records what the route hands over, including the staged bytes while they still exist. */
class RecordingEngine implements FileUploadEngine {
  checked: string[] = [];
  puts: Array<{ blockId: string; upload: StagedUpload; content: Buffer }> = [];
  rejectTarget: BridgeError | null = null;
  failPut: BridgeError | null = null;

  async checkFileTarget(blockId: string): Promise<void> {
    this.checked.push(blockId);

    if (this.rejectTarget) {
      throw this.rejectTarget;
    }
  }

  async putFile(blockId: string, upload: StagedUpload): Promise<UploadedFile> {
    this.puts.push({ blockId, upload, content: readFileSync(upload.path) });

    if (this.failPut) {
      throw this.failPut;
    }

    return {
      ok: true,
      blockId,
      name: upload.name,
      bytes: upload.bytes,
      path: `/landed/${upload.name}`,
    };
  }
}

function upload(
  pathAndQuery: string,
  body: BodyInit | null,
  headers: Record<string, string> = {}
): { request: Request; url: URL } {
  const url = new URL(`http://bridge.test${pathAndQuery}`);
  const request = new Request(url, { method: 'POST', body, headers });

  return { request, url };
}

/** A body with no declared length, so only the streaming limit can stop it. */
function chunkedBody(chunkBytes: number, chunks: number): ReadableStream<Uint8Array> {
  let sent = 0;

  return new ReadableStream({
    pull(controller) {
      if (sent === chunks) {
        controller.close();

        return;
      }

      sent += 1;
      controller.enqueue(new Uint8Array(chunkBytes));
    },
  });
}

async function errorCode(run: Promise<unknown>): Promise<string> {
  try {
    await run;
  } catch (error) {
    return error instanceof BridgeError ? error.code : `not a BridgeError: ${String(error)}`;
  }

  return 'no error';
}

describe('safeUploadName', () => {
  test('keeps ordinary names, spaces and unicode', () => {
    expect(safeUploadName('IMG_0012.png')).toBe('IMG_0012.png');
    expect(safeUploadName('Screenshot 2026-12-10 at 1.03.png')).toBe(
      'Screenshot 2026-12-10 at 1.03.png'
    );
    expect(safeUploadName('日本語のメモ.pdf')).toBe('日本語のメモ.pdf');
  });

  test('a path collapses to its last component and can never escape the staging folder', () => {
    expect(safeUploadName('../../etc/passwd')).toBe('passwd');
    expect(safeUploadName('/Users/dev/.ssh/id_ed25519')).toBe('id_ed25519');
    expect(safeUploadName('C:\\Users\\n\\notes.txt')).toBe('notes.txt');
    expect(safeUploadName('a\u0000b\n.txt')).toBe('ab.txt');
  });

  test('rejects a missing, empty or dot-only name', () => {
    for (const bad of [null, '', '   ', '.', '..', 'dir/', 'a/..']) {
      expect(() => safeUploadName(bad)).toThrow(/file name/);
    }
  });

  test('an over-long name is shortened on a character boundary and keeps its extension', () => {
    const name = safeUploadName(`${'é'.repeat(300)}.jpeg`);

    expect(Buffer.byteLength(name, 'utf8')).toBeLessThanOrEqual(MAX_UPLOAD_NAME_BYTES);
    expect(name.endsWith('.jpeg')).toBe(true);
    expect(name).toMatch(/^é+\.jpeg$/);
  });
});

describe('POST /api/blocks/{id}/files route', () => {
  test('stages the exact bytes, hands them to the engine, then removes the staged copy', async () => {
    const engine = new RecordingEngine();
    const stagingRoot = join(tempDir(), 'staging');
    const bytes = new Uint8Array([0, 1, 2, 250, 251, 252, 10, 13]);
    const { request, url } = upload('/api/blocks/herdr%3At7/files?name=shot%201.png', bytes);
    const response = await tryHandleFilesRoute(request, url, engine, { stagingRoot });

    expect(response!.status).toBe(200);
    expect(await response!.json()).toEqual({
      ok: true,
      blockId: 'herdr:t7',
      name: 'shot 1.png',
      bytes: 8,
      path: '/landed/shot 1.png',
    });

    expect(engine.checked).toEqual(['herdr:t7']);
    expect(engine.puts).toHaveLength(1);
    expect(new Uint8Array(engine.puts[0]!.content)).toEqual(bytes);
    expect(engine.puts[0]!.upload.path.startsWith(stagingRoot)).toBe(true);
    expect(engine.puts[0]!.upload.path.endsWith('/shot 1.png')).toBe(true);
    expect(readdirSync(stagingRoot)).toEqual([]);
  });

  test('other paths and methods are not this route', async () => {
    const engine = new RecordingEngine();
    const stagingRoot = join(tempDir(), 'staging');
    const send = upload('/api/blocks/herdr%3At7/send?name=a.txt', 'x');
    const get = new URL('http://bridge.test/api/blocks/herdr%3At7/files?name=a.txt');

    expect(await tryHandleFilesRoute(send.request, send.url, engine, { stagingRoot })).toBeNull();
    expect(await tryHandleFilesRoute(new Request(get), get, engine, { stagingRoot })).toBeNull();
    expect(engine.checked).toEqual([]);
  });

  test('a block that cannot take a file is refused before any byte is staged', async () => {
    const engine = new RecordingEngine();
    const stagingRoot = join(tempDir(), 'staging');

    engine.rejectTarget = new BridgeError('not_found', 'Unknown blockId: herdr:gone');

    const { request, url } = upload('/api/blocks/herdr%3Agone/files?name=a.txt', 'hello');

    expect(await errorCode(tryHandleFilesRoute(request, url, engine, { stagingRoot }))).toBe(
      'not_found'
    );
    expect(engine.puts).toEqual([]);
    expect(existsSync(stagingRoot)).toBe(false);
  });

  test('a declared length over the limit is refused without reading the body', async () => {
    const engine = new RecordingEngine();
    const stagingRoot = join(tempDir(), 'staging');
    const { request, url } = upload('/api/blocks/herdr%3At7/files?name=big.bin', 'x', {
      'content-length': String(MAX_UPLOAD_BYTES + 1),
    });

    expect(await errorCode(tryHandleFilesRoute(request, url, engine, { stagingRoot }))).toBe(
      'payload_too_large'
    );
    expect(engine.puts).toEqual([]);
    expect(readdirSync(stagingRoot)).toEqual([]);
  });

  test('a stream that runs past the limit is cut off and leaves nothing staged', async () => {
    const engine = new RecordingEngine();
    const stagingRoot = join(tempDir(), 'staging');
    const chunk = 8 * 1024 * 1024;
    const body = chunkedBody(chunk, MAX_UPLOAD_BYTES / chunk + 1);
    const { request, url } = upload('/api/blocks/herdr%3At7/files?name=big.bin', body);

    expect(await errorCode(tryHandleFilesRoute(request, url, engine, { stagingRoot }))).toBe(
      'payload_too_large'
    );
    expect(engine.puts).toEqual([]);
    expect(readdirSync(stagingRoot)).toEqual([]);
  });

  test('an empty body and a missing name are invalid requests', async () => {
    const engine = new RecordingEngine();
    const stagingRoot = join(tempDir(), 'staging');
    const empty = upload('/api/blocks/herdr%3At7/files?name=a.txt', new Uint8Array(0));
    const unnamed = upload('/api/blocks/herdr%3At7/files', 'hello');

    expect(
      await errorCode(tryHandleFilesRoute(empty.request, empty.url, engine, { stagingRoot }))
    ).toBe('invalid_request');
    expect(
      await errorCode(tryHandleFilesRoute(unnamed.request, unnamed.url, engine, { stagingRoot }))
    ).toBe('invalid_request');
    expect(engine.puts).toEqual([]);
  });

  test('the staged copy is removed even when the engine fails', async () => {
    const engine = new RecordingEngine();
    const stagingRoot = join(tempDir(), 'staging');

    engine.failPut = new BridgeError('rex_unavailable', 'Herdr could not store the file.');

    const { request, url } = upload('/api/blocks/herdr%3At7/files?name=a.txt', 'hello');

    expect(await errorCode(tryHandleFilesRoute(request, url, engine, { stagingRoot }))).toBe(
      'rex_unavailable'
    );
    expect(engine.puts).toHaveLength(1);
    expect(readdirSync(stagingRoot)).toEqual([]);
  });
});

describe('storeUploadLocally', () => {
  function staged(dir: string, name: string, text: string): StagedUpload {
    const path = join(dir, name);

    Bun.write(path, text);

    return { path, name, bytes: Buffer.byteLength(text) };
  }

  test('keeps one folder per block, de-duplicates names and makes them paste-safe', async () => {
    const root = join(tempDir(), 'block-files');
    const src = tempDir();
    const first = storeUploadLocally(root, 'block:019a', staged(src, 'my shot.png', 'one'));
    const second = storeUploadLocally(root, 'block:019a', staged(src, 'my shot.png', 'two'));

    expect(first.name).toBe('my_shot.png');
    expect(second.name).toBe('my_shot-2.png');
    expect(first.path).toBe(join(root, 'block_019a', 'my_shot.png'));
    expect(readFileSync(first.path, 'utf8')).toBe('one');
    expect(readFileSync(second.path, 'utf8')).toBe('two');
  });

  test('files older than the TTL are dropped the next time anything is stored', () => {
    const root = join(tempDir(), 'block-files');
    const src = tempDir();
    const old = storeUploadLocally(root, 'block:old', staged(src, 'old.txt', 'old'));
    const longAgo = new Date(Date.now() - LOCAL_FILE_TTL_MS - 60_000);

    utimesSync(old.path, longAgo, longAgo);

    const fresh = storeUploadLocally(root, 'block:new', staged(src, 'new.txt', 'new'));

    expect(existsSync(old.path)).toBe(false);
    expect(existsSync(join(root, 'block_old'))).toBe(false);
    expect(existsSync(fresh.path)).toBe(true);
  });
});

describe('upload over HTTP (demo bridge)', () => {
  async function startDemo(): Promise<{ srv: RunningBridgeServer; blockId: string }> {
    const config = parseConfig(['--demo', '--port', '0']);
    const engine = new DemoBridgeEngine(config);
    const srv = await startBridgeServer(config, { engine });

    servers.push(srv);

    const state = (await (await fetch(`${srv.url}/api/state`)).json()) as {
      blocks: Array<{ blockId: string }>;
    };

    return { srv, blockId: state.blocks[0]!.blockId };
  }

  test('health advertises block-files and an upload round-trips', async () => {
    const { srv, blockId } = await startDemo();
    const health = (await (await fetch(`${srv.url}/api/health`)).json()) as {
      capabilities: string[];
    };

    expect(health.capabilities).toContain(BLOCK_FILES_CAPABILITY);

    const response = await fetch(
      `${srv.url}/api/blocks/${encodeURIComponent(blockId)}/files?name=${encodeURIComponent('field notes.pdf')}`,
      { method: 'POST', body: new Uint8Array(2048), headers: { 'content-type': 'application/pdf' } }
    );

    expect(response.status).toBe(200);
    expect(await response.json()).toEqual({
      ok: true,
      blockId,
      name: 'field_notes.pdf',
      bytes: 2048,
      path: '/demo/files/field_notes.pdf',
    });
  });

  test('errors arrive in the bridge envelope', async () => {
    const { srv, blockId } = await startDemo();
    const unknown = await fetch(`${srv.url}/api/blocks/block%3Anope/files?name=a.txt`, {
      method: 'POST',
      body: 'x',
    });
    const unnamed = await fetch(`${srv.url}/api/blocks/${encodeURIComponent(blockId)}/files`, {
      method: 'POST',
      body: 'x',
    });

    expect(unknown.status).toBe(404);
    expect(((await unknown.json()) as { error: { code: string } }).error.code).toBe('not_found');
    expect(unnamed.status).toBe(400);
    expect(((await unnamed.json()) as { error: { code: string } }).error.code).toBe(
      'invalid_request'
    );
  });
});
