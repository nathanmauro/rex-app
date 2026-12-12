// Optional local Mac Parakeet STT wrapper (~/.local/bin/transcribe).
// Uses an isolated per-request TMPDIR and detached process group (`kill(-pid, 'SIGKILL')`)
// on abort or timeout, cleans up temp files unconditionally, and NEVER logs dictated text.

import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import type { DictateResponse } from './types.ts';
import { BridgeError, MAX_AUDIO_BYTES } from './types.ts';

const VOICE_DIR = 'voice';
const CLIP_STEM = 'clip';

const AUDIO_EXTENSIONS: Record<string, string> = {
  'audio/wav': 'wav',
  'audio/x-wav': 'wav',
  'audio/wave': 'wav',
  'audio/m4a': 'm4a',
  'audio/mp4': 'm4a',
  'audio/x-m4a': 'm4a',
  'audio/webm': 'webm',
  'audio/ogg': 'ogg',
};

export interface TranscriberOptions {
  binPath: string;
  stateDir: string;
  timeoutSec?: number;
  demo?: boolean;
}

function parseMime(contentTypeHeader: string | null): string {
  return (contentTypeHeader ?? '').split(';')[0]!.trim().toLowerCase();
}

function killProcessGroup(pid: number): void {
  if (!Number.isInteger(pid) || pid <= 0) {
    return;
  }

  try {
    process.kill(-pid, 'SIGKILL');
  } catch {
    try {
      process.kill(pid, 'SIGKILL');
    } catch {
      // Already exited.
    }
  }
}

async function readBoundedAudio(request: Request, signal: AbortSignal): Promise<Buffer> {
  const declaredLen = Number(request.headers.get('content-length') ?? 0);

  if (Number.isFinite(declaredLen) && declaredLen > MAX_AUDIO_BYTES) {
    throw new BridgeError('payload_too_large', `Audio upload exceeds ${MAX_AUDIO_BYTES} bytes.`);
  }

  const reader = request.body?.getReader();

  if (!reader) {
    return Buffer.alloc(0);
  }

  const chunks: Uint8Array[] = [];
  let total = 0;

  const onAbort = () => {
    void reader.cancel().catch(() => {});
  };

  signal.addEventListener('abort', onAbort, { once: true });

  try {
    for (;;) {
      const { done, value } = await reader.read();

      if (done) {
        return Buffer.concat(chunks, total);
      }

      total += value.byteLength;

      if (total > MAX_AUDIO_BYTES) {
        void reader.cancel().catch(() => {});
        throw new BridgeError(
          'payload_too_large',
          `Audio upload exceeds ${MAX_AUDIO_BYTES} bytes.`
        );
      }

      chunks.push(value);
    }
  } finally {
    signal.removeEventListener('abort', onAbort);
  }
}

function extractTranscriptText(folder: string): string {
  const jsonPath = join(folder, `${CLIP_STEM}.transcript.json`);

  if (existsSync(jsonPath)) {
    // Catch and drop parser detail so speech content never leaks into logs or error messages.
    try {
      const parsed = JSON.parse(readFileSync(jsonPath, 'utf8')) as {
        text?: string;
        turns?: Array<{ text?: string }>;
      };

      if (Array.isArray(parsed.turns)) {
        return parsed.turns
          .map((t) => (typeof t.text === 'string' ? t.text : ''))
          .join(' ')
          .replace(/\s+/g, ' ')
          .trim();
      }

      if (typeof parsed.text === 'string') {
        return parsed.text.trim();
      }
    } catch {
      throw new BridgeError('stt_unavailable', 'Transcription output could not be decoded.');
    }
  }

  const txtPath = join(folder, `${CLIP_STEM}.txt`);

  if (existsSync(txtPath)) {
    return readFileSync(txtPath, 'utf8').trim();
  }

  throw new BridgeError('stt_unavailable', 'Transcription produced no output file.');
}

export class LocalTranscriber {
  private readonly binPath: string;
  private readonly stateDir: string;
  private readonly timeoutMs: number;
  private readonly demo: boolean;
  private busy = false;

  constructor(options: TranscriberOptions) {
    this.binPath = options.binPath;
    this.stateDir = options.stateDir;
    this.timeoutMs = Math.max(100, (options.timeoutSec ?? 120) * 1000);
    this.demo = options.demo === true;
  }

  isAvailable(): boolean {
    if (this.demo) {
      return true;
    }

    return existsSync(this.binPath);
  }

  cleanupScratchRoot(): void {
    if (this.busy) {
      return;
    }

    try {
      rmSync(join(this.stateDir, VOICE_DIR), { recursive: true, force: true });
    } catch {
      // Ignore cleanup errors.
    }
  }

  async handleRequest(request: Request): Promise<DictateResponse> {
    const startedAt = performance.now();
    const mime = parseMime(request.headers.get('content-type'));
    const extension = AUDIO_EXTENSIONS[mime];

    if (!extension) {
      throw new BridgeError(
        'invalid_request',
        'Unsupported audio content-type; expected audio/wav, audio/m4a, audio/webm, or audio/ogg.'
      );
    }

    if (this.busy) {
      throw new BridgeError('conflict', 'Another dictation request is already in progress.');
    }

    this.busy = true;
    const timeoutController = new AbortController();
    const timer = setTimeout(() => timeoutController.abort(), this.timeoutMs);
    const combinedSignal = AbortSignal.any([request.signal, timeoutController.signal]);

    let workDir: string | null = null;

    try {
      const audioBytes = await readBoundedAudio(request, combinedSignal);

      if (audioBytes.byteLength === 0) {
        throw new BridgeError('invalid_request', 'Empty audio payload.');
      }

      if (this.demo) {
        return {
          ok: true,
          text: 'Run bun test across the bridge suite and report any failures.',
          durationMs: Math.max(1, Math.round(performance.now() - startedAt)),
          engine: 'demo',
        };
      }

      if (!existsSync(this.binPath)) {
        throw new BridgeError(
          'stt_unavailable',
          'Local Parakeet transcribe binary is not installed.'
        );
      }

      const root = join(this.stateDir, VOICE_DIR);

      mkdirSync(root, { recursive: true, mode: 0o700 });
      workDir = mkdtempSync(join(root, 'req-'));
      const scratchTmp = join(workDir, 'tmp');

      mkdirSync(scratchTmp, { recursive: true, mode: 0o700 });

      const clipPath = join(workDir, `${CLIP_STEM}.${extension}`);

      writeFileSync(clipPath, audioBytes, { mode: 0o600 });

      let child: ReturnType<typeof Bun.spawn>;

      try {
        // Detached process group so killing `-pid` reaps python + ffmpeg + model helpers.
        child = Bun.spawn([this.binPath, '--no-diarize', '-o', workDir, clipPath], {
          env: {
            ...process.env,
            TMPDIR: scratchTmp,
            HF_HUB_OFFLINE: '1',
          },
          stdin: 'ignore',
          stdout: 'ignore',
          stderr: 'ignore',
          detached: true,
        });
      } catch (error) {
        const code = (error as NodeJS.ErrnoException)?.code;

        throw new BridgeError(
          'stt_unavailable',
          code === 'ENOENT' ? 'Local transcribe binary not found.' : 'Failed to start transcribe.'
        );
      }

      const onAbort = () => killProcessGroup(child.pid);

      if (combinedSignal.aborted) {
        onAbort();
      } else {
        combinedSignal.addEventListener('abort', onAbort, { once: true });
      }

      let exitCode: number;

      try {
        exitCode = await child.exited;
      } finally {
        combinedSignal.removeEventListener('abort', onAbort);
      }

      if (timeoutController.signal.aborted) {
        throw new BridgeError('stt_unavailable', 'Local transcription timed out.');
      }

      if (request.signal.aborted) {
        throw new BridgeError('invalid_request', 'Transcription cancelled by client.');
      }

      if (exitCode !== 0) {
        throw new BridgeError('stt_unavailable', `Local transcribe exited with code ${exitCode}.`);
      }

      const text = extractTranscriptText(workDir);

      return {
        ok: true,
        text,
        durationMs: Math.max(1, Math.round(performance.now() - startedAt)),
        engine: 'parakeet',
      };
    } finally {
      clearTimeout(timer);

      if (workDir) {
        rmSync(workDir, { recursive: true, force: true });
      }

      this.busy = false;
    }
  }
}
