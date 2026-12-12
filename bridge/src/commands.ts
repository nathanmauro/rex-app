// Shell command record extractor across Claude (`Bash`), Codex (`exec`, `exec_command`, `shell`,
// `shell_command`, and `event_msg` `CommandExecution`), and Antigravity (`run_command`, parsing
// `Command exited with code N.`) transcripts (spec §5.4).
// Verified against sampled on-disk JSONL rows; reads files in 1 MiB chunks with byte-offset
// tracking so long outputs spill cleanly to kind-4 `mediaId` tokens without full-file reads.

import { closeSync, existsSync, openSync, readSync, realpathSync, statSync } from 'node:fs';
import { PROTOCOL_VERSION, redactSecrets } from './types.ts';
import type { CommandRecord, CommandsResponse, ResolvedTranscriptRef } from './types-lens.ts';
import type { MediaService } from './media.ts';
import { INDEX_CHUNK_BYTES, toIsoTimestamp } from './transcript-index.ts';
import { decodeAgyToolArgs, parseAgyGenericCommand, truncateUtf8Bytes } from './transcripts-agy.ts';

export const DEFAULT_COMMANDS_LIMIT = 50;
export const MAX_COMMANDS_LIMIT = 200;
export const COMMAND_OUTPUT_PREVIEW_BYTES = 1600;
const MAX_COMMAND_TEXT_CHARS = 4000;
const MAX_LINE_BYTES = 48 * 1024 * 1024;

const CLAUDE_EXIT_RE = /^(?:Error:\s*)?Exit code (-?\d+)$/m;
const CLAUDE_INTERRUPTED_RE = /^\[?(?:Request|Tool call) interrupted|interrupted by user/i;

const CODEX_COMMAND_TOOLS = new Set(['exec', 'exec_command', 'shell', 'shell_command']);
const CODEX_EXIT_RE = /(?:Process exited with code|Exit code:?)\s*(-?\d+)/i;
const CODEX_WALL_TIME_RE = /^Wall time (\d+(?:\.\d+)?) seconds$/m;
const CODEX_SCRIPT_OK_RE = /^Script completed\b/;
const CODEX_SCRIPT_ERR_RE = /^Script (?:failed|error|timed out)\b/i;
const CODEX_SCRIPT_INT_RE = /^Script (?:aborted|interrupted|cancelled|canceled)\b/i;

export interface ExtractCommandsOptions {
  blockId: string;
  resolved: ResolvedTranscriptRef | null;
  agentId?: string | null;
  before?: string | null;
  limit?: number;
  mediaService?: MediaService | null;
}

function clipCommandText(raw: string, maxChars = MAX_COMMAND_TEXT_CHARS): string {
  const cleaned = redactSecrets(raw).trimEnd();

  if (cleaned.length <= maxChars) {
    return cleaned;
  }

  return `${cleaned.slice(0, maxChars - 1)}…`;
}

function extractTextFromClaudeResult(content: unknown): string {
  if (typeof content === 'string') {
    return content;
  }

  if (Array.isArray(content)) {
    const parts: string[] = [];

    for (const item of content) {
      if (item && typeof item === 'object') {
        const rec = item as Record<string, unknown>;

        if (rec.type === 'text' && typeof rec.text === 'string') {
          parts.push(rec.text);
        }
      }
    }

    return parts.join('\n');
  }

  return '';
}

function extractTextFromCodexOutput(output: unknown): string {
  if (typeof output === 'string') {
    return output;
  }

  if (Array.isArray(output)) {
    const parts: string[] = [];

    for (const item of output) {
      if (item && typeof item === 'object') {
        const rec = item as Record<string, unknown>;

        if (typeof rec.text === 'string') {
          parts.push(rec.text);
        }
      }
    }

    return parts.join('\n');
  }

  return '';
}

function formatOutputPreview(
  raw: string,
  blockId: string,
  filePath: string,
  lineOffset: number,
  lineLength: number,
  ordinal: number,
  mediaService?: MediaService | null,
  persistedOutputPath?: string | null
): { outputPreview: string | null; outputMediaId: string | null; truncated: boolean } {
  const normalized = redactSecrets(raw.replace(/\r\n/g, '\n').replace(/\r/g, '')).trimEnd();

  if (!normalized) {
    return { outputPreview: null, outputMediaId: null, truncated: false };
  }

  const capped = truncateUtf8Bytes(normalized, COMMAND_OUTPUT_PREVIEW_BYTES);

  if (!capped.truncated) {
    return { outputPreview: capped.text, outputMediaId: null, truncated: false };
  }

  let outputMediaId: string | null = null;

  if (mediaService) {
    if (persistedOutputPath && existsSync(persistedOutputPath)) {
      try {
        const st = statSync(persistedOutputPath);

        if (st.isFile() && st.size > 0) {
          outputMediaId = mediaService.mintMediaId(blockId, 4, persistedOutputPath, 0, st.size, 0);
        }
      } catch {
        // Fall through to inline JSONL line offset token.
      }
    }

    if (!outputMediaId) {
      outputMediaId = mediaService.mintMediaId(
        blockId,
        4,
        filePath,
        lineOffset,
        lineLength,
        ordinal
      );
    }
  }

  return {
    outputPreview: capped.text,
    outputMediaId,
    truncated: true,
  };
}

function streamLinesWithOffsets(
  filePath: string,
  onLine: (line: string, offset: number, length: number) => void
): void {
  const fd = openSync(filePath, 'r');

  try {
    const size = statSync(filePath).size;

    if (size <= 0) {
      return;
    }

    const chunk = Buffer.allocUnsafe(Math.min(INDEX_CHUNK_BYTES, size));
    let pos = 0;
    let lineStart = 0;
    let carry: Buffer[] = [];
    let carryBytes = 0;
    let skipping = false;

    const emit = (buf: Buffer, offset: number, length: number) => {
      if (length > 0) {
        onLine(buf.toString('utf8'), offset, length);
      }
    };

    while (pos < size) {
      const toRead = Math.min(chunk.byteLength, size - pos);
      const n = readSync(fd, chunk, 0, toRead, pos);

      if (n <= 0) {
        break;
      }

      let segStart = 0;

      for (let i = 0; i < n; i += 1) {
        if (chunk[i] !== 0x0a) {
          continue;
        }

        const lineEnd = pos + i;
        const lineLen = lineEnd - lineStart;

        if (!skipping && lineLen > 0) {
          const lineBuf =
            carry.length === 0
              ? chunk.subarray(segStart, i)
              : Buffer.concat(
                  i > segStart ? [...carry, Buffer.from(chunk.subarray(segStart, i))] : carry,
                  carryBytes + (i - segStart)
                );

          emit(lineBuf, lineStart, lineLen);
        }

        carry = [];
        carryBytes = 0;
        skipping = false;
        segStart = i + 1;
        lineStart = lineEnd + 1;
      }

      if (segStart < n && !skipping) {
        const tailLen = n - segStart;

        if (carryBytes + tailLen > MAX_LINE_BYTES) {
          carry = [];
          carryBytes = 0;
          skipping = true;
        } else {
          carry.push(Buffer.from(chunk.subarray(segStart, n)));
          carryBytes += tailLen;
        }
      }

      pos += n;
    }

    // Also process a final line without trailing newline when present.
    if (!skipping && carryBytes > 0) {
      emit(Buffer.concat(carry, carryBytes), lineStart, carryBytes);
    }
  } finally {
    closeSync(fd);
  }
}

function extractClaudeCommands(
  filePath: string,
  blockId: string,
  agentId: string | null,
  mediaService?: MediaService | null
): CommandRecord[] {
  const records: CommandRecord[] = [];
  const byId = new Map<string, { rec: CommandRecord; startMs: number }>();

  streamLinesWithOffsets(filePath, (line, offset, length) => {
    const isAssistantBash = line.includes('"assistant"') && line.includes('"Bash"');
    const isToolResult = byId.size > 0 && line.includes('"tool_result"');

    if (!isAssistantBash && !isToolResult) {
      return;
    }

    let row: Record<string, unknown>;

    try {
      row = JSON.parse(line.trim()) as Record<string, unknown>;
    } catch {
      return;
    }

    const rowType = row.type;

    if (rowType === 'api-request-blob' || row.isMeta === true) {
      return;
    }

    const msg =
      row.message && typeof row.message === 'object'
        ? (row.message as Record<string, unknown>)
        : null;
    const content = msg?.content;

    if (!Array.isArray(content)) {
      return;
    }

    const timestamp = row.timestamp !== undefined ? toIsoTimestamp(row.timestamp) : null;
    const tsMs = timestamp ? Date.parse(timestamp) || 0 : 0;

    if (rowType === 'assistant') {
      const msgId = typeof msg?.id === 'string' ? msg.id : null;
      const uuid = typeof row.uuid === 'string' ? row.uuid : null;
      const turnId = msgId ? `turn:${msgId}` : uuid ? `turn:${uuid}` : `turn:claude-${offset}`;
      const rowCwd = typeof row.cwd === 'string' ? row.cwd : null;

      for (const item of content) {
        if (!item || typeof item !== 'object') {
          continue;
        }

        const part = item as Record<string, unknown>;

        if (part.type !== 'tool_use' || part.name !== 'Bash' || typeof part.id !== 'string') {
          continue;
        }

        if (byId.has(part.id)) {
          continue;
        }

        const inp =
          part.input && typeof part.input === 'object'
            ? (part.input as Record<string, unknown>)
            : {};
        const command = typeof inp.command === 'string' ? clipCommandText(inp.command) : '';
        const description =
          typeof inp.description === 'string' && inp.description.trim()
            ? redactSecrets(inp.description.trim()).slice(0, 240)
            : null;
        const rec: CommandRecord = {
          id: part.id,
          turnId,
          agentId,
          tool: 'Bash',
          command,
          description,
          cwd: rowCwd,
          startedAt: timestamp,
          durationMs: null,
          exitCode: null,
          status: 'running',
          background: inp.run_in_background === true,
          outputPreview: null,
          outputMediaId: null,
          truncated: false,
        };

        records.push(rec);
        byId.set(part.id, { rec, startMs: tsMs });
      }

      return;
    }

    if (rowType === 'user') {
      const turObj =
        row.toolUseResult &&
        typeof row.toolUseResult === 'object' &&
        !Array.isArray(row.toolUseResult)
          ? (row.toolUseResult as Record<string, unknown>)
          : null;
      let resultOrdinal = 0;

      for (const item of content) {
        if (!item || typeof item !== 'object') {
          continue;
        }

        const part = item as Record<string, unknown>;

        if (part.type !== 'tool_result') {
          continue;
        }

        const curOrdinal = resultOrdinal;

        resultOrdinal += 1;

        const toolUseId = typeof part.tool_use_id === 'string' ? part.tool_use_id : '';
        const entry = byId.get(toolUseId);

        if (!entry) {
          continue;
        }

        const { rec, startMs } = entry;
        const resultText = extractTextFromClaudeResult(part.content)
          .replace(/\r\n/g, '\n')
          .replace(/\r/g, '')
          .replace(/^<tool_use_error>|<\/tool_use_error>$/g, '');
        const isErr = part.is_error === true;
        const persistedPath =
          typeof turObj?.persistedOutputPath === 'string' ? turObj.persistedOutputPath : null;

        if (isErr) {
          const exitMatch = CLAUDE_EXIT_RE.exec(resultText);

          if (exitMatch) {
            rec.exitCode = Number(exitMatch[1]);
            rec.status = 'error';
            const cleanedBody = resultText.replace(CLAUDE_EXIT_RE, '').replace(/^\n+/, '');
            const preview = formatOutputPreview(
              cleanedBody || resultText,
              blockId,
              filePath,
              offset,
              length,
              curOrdinal + 1,
              mediaService,
              persistedPath
            );

            rec.outputPreview = preview.outputPreview;
            rec.outputMediaId = preview.outputMediaId;
            rec.truncated = preview.truncated;
          } else if (CLAUDE_INTERRUPTED_RE.test(resultText.trim())) {
            rec.exitCode = null;
            rec.status = 'interrupted';
            rec.outputPreview = redactSecrets(resultText.trim()).slice(0, 240) || null;
          } else {
            rec.exitCode = null;
            rec.status = 'error';
            const preview = formatOutputPreview(
              resultText,
              blockId,
              filePath,
              offset,
              length,
              curOrdinal + 1,
              mediaService,
              persistedPath
            );

            rec.outputPreview = preview.outputPreview;
            rec.outputMediaId = preview.outputMediaId;
            rec.truncated = preview.truncated;
          }
        } else {
          const streams = [turObj?.stdout, turObj?.stderr].filter(
            (s): s is string => typeof s === 'string' && s.length > 0
          );
          const rawOutput = streams.length > 0 ? streams.join('\n') : resultText;
          const preview = formatOutputPreview(
            rawOutput,
            blockId,
            filePath,
            offset,
            length,
            curOrdinal + 1,
            mediaService,
            persistedPath
          );

          rec.outputPreview = preview.outputPreview;
          rec.outputMediaId = preview.outputMediaId;
          rec.truncated = preview.truncated;

          if (typeof turObj?.backgroundCwdHint === 'string' && !rec.cwd) {
            rec.cwd = turObj.backgroundCwdHint;
          }

          if (turObj?.interrupted === true) {
            rec.status = 'interrupted';
            rec.exitCode = null;
          } else if (typeof turObj?.backgroundTaskId === 'string') {
            rec.background = true;
            rec.status = 'running';
            rec.exitCode = null;
          } else if (typeof turObj?.exitCode === 'number') {
            rec.exitCode = turObj.exitCode;
            rec.status = rec.exitCode === 0 ? 'ok' : 'error';
          } else {
            rec.exitCode = 0;
            rec.status = 'ok';
          }
        }

        if (rec.background && rec.status === 'running') {
          rec.durationMs = null;
        } else if (typeof turObj?.durationMs === 'number') {
          rec.durationMs = turObj.durationMs;
        } else if (startMs > 0 && tsMs >= startMs) {
          rec.durationMs = tsMs - startMs;
        }
      }
    }
  });

  return records;
}

function extractCodexCommands(
  filePath: string,
  blockId: string,
  agentId: string | null,
  mediaService?: MediaService | null
): CommandRecord[] {
  const records: CommandRecord[] = [];
  const byId = new Map<string, { rec: CommandRecord; startMs: number }>();
  let sessionCwd: string | null = null;
  let seq = 0;

  streamLinesWithOffsets(filePath, (line, offset, length) => {
    const maybeRelevant =
      line.includes('"session_meta"') ||
      line.includes('"turn_context"') ||
      line.includes('"function_call"') ||
      line.includes('"custom_tool_call"') ||
      line.includes('"function_call_output"') ||
      line.includes('"custom_tool_call_output"') ||
      line.includes('"CommandExecution"');

    if (!maybeRelevant) {
      return;
    }

    let row: Record<string, unknown>;

    try {
      row = JSON.parse(line.trim()) as Record<string, unknown>;
    } catch {
      return;
    }

    const rowType = row.type;
    const payload =
      row.payload && typeof row.payload === 'object'
        ? (row.payload as Record<string, unknown>)
        : null;

    if (!payload) {
      return;
    }

    if (rowType === 'session_meta' || rowType === 'turn_context') {
      if (typeof payload.cwd === 'string' && payload.cwd) {
        sessionCwd = payload.cwd;
      }

      return;
    }

    const timestamp = row.timestamp !== undefined ? toIsoTimestamp(row.timestamp) : null;
    const tsMs = timestamp ? Date.parse(timestamp) || 0 : 0;

    if (rowType === 'response_item') {
      const pType = payload.type;

      if (pType === 'function_call' || pType === 'custom_tool_call') {
        const name = typeof payload.name === 'string' ? payload.name : '';

        if (!CODEX_COMMAND_TOOLS.has(name)) {
          return;
        }

        const callId =
          typeof payload.call_id === 'string'
            ? payload.call_id
            : typeof payload.id === 'string'
              ? payload.id
              : `codex-cmd-${++seq}`;

        if (byId.has(callId)) {
          return;
        }

        const rawInput = payload.arguments ?? payload.input;
        let command = '';
        let description: string | null = null;
        let cwd: string | null = sessionCwd;

        if (typeof rawInput === 'string') {
          let parsed: Record<string, unknown> | null = null;

          if (rawInput.trimStart().startsWith('{')) {
            try {
              const obj = JSON.parse(rawInput);

              if (obj && typeof obj === 'object' && !Array.isArray(obj)) {
                parsed = obj as Record<string, unknown>;
              }
            } catch {
              // Raw script string (e.g. custom_tool_call `exec`).
            }
          }

          if (parsed) {
            if (Array.isArray(parsed.command)) {
              const arr = parsed.command.filter((x): x is string => typeof x === 'string');

              command = arr[2] ?? arr.join(' ');
            } else {
              command =
                (typeof parsed.cmd === 'string' && parsed.cmd) ||
                (typeof parsed.command === 'string' && parsed.command) ||
                rawInput;
            }

            description =
              (typeof parsed.justification === 'string' && parsed.justification) ||
              (typeof parsed.description === 'string' && parsed.description) ||
              null;
            cwd =
              (typeof parsed.workdir === 'string' && parsed.workdir) ||
              (typeof parsed.cwd === 'string' && parsed.cwd) ||
              sessionCwd;
          } else {
            command = rawInput;
          }
        } else if (rawInput && typeof rawInput === 'object') {
          const obj = rawInput as Record<string, unknown>;

          command =
            (typeof obj.cmd === 'string' && obj.cmd) ||
            (typeof obj.command === 'string' && obj.command) ||
            '';
          cwd =
            (typeof obj.workdir === 'string' && obj.workdir) ||
            (typeof obj.cwd === 'string' && obj.cwd) ||
            sessionCwd;
        }

        const rec: CommandRecord = {
          id: callId,
          turnId: `turn:${callId}`,
          agentId,
          tool: name,
          command: clipCommandText(command),
          description: description ? redactSecrets(description.trim()).slice(0, 240) : null,
          cwd,
          startedAt: timestamp,
          durationMs: null,
          exitCode: null,
          status: 'running',
          background: false,
          outputPreview: null,
          outputMediaId: null,
          truncated: false,
        };

        records.push(rec);
        byId.set(callId, { rec, startMs: tsMs });

        return;
      }

      if (pType === 'function_call_output' || pType === 'custom_tool_call_output') {
        const callId = typeof payload.call_id === 'string' ? payload.call_id : '';
        const entry = byId.get(callId);

        if (!entry) {
          return;
        }

        const { rec, startMs } = entry;
        const outText = extractTextFromCodexOutput(payload.output);
        const exitMatch = CODEX_EXIT_RE.exec(outText);

        if (exitMatch) {
          rec.exitCode = Number(exitMatch[1]);
          rec.status = rec.exitCode === 0 ? 'ok' : 'error';
        } else if (CODEX_SCRIPT_OK_RE.test(outText)) {
          rec.exitCode = 0;
          rec.status = 'ok';
        } else if (CODEX_SCRIPT_ERR_RE.test(outText)) {
          rec.exitCode = 1;
          rec.status = 'error';
        } else if (CODEX_SCRIPT_INT_RE.test(outText)) {
          rec.exitCode = null;
          rec.status = 'interrupted';
        } else {
          rec.exitCode = null;
          rec.status = 'unknown';
        }

        const wallMatch = CODEX_WALL_TIME_RE.exec(outText);

        if (wallMatch) {
          rec.durationMs = Math.round(Number(wallMatch[1]) * 1000);
        } else if (startMs > 0 && tsMs >= startMs) {
          rec.durationMs = tsMs - startMs;
        }

        const preview = formatOutputPreview(
          outText,
          blockId,
          filePath,
          offset,
          length,
          1,
          mediaService
        );

        rec.outputPreview = preview.outputPreview;
        rec.outputMediaId = preview.outputMediaId;
        rec.truncated = preview.truncated;
      }

      return;
    }

    if (
      rowType === 'event_msg' &&
      payload.type === 'item_completed' &&
      payload.item &&
      typeof payload.item === 'object'
    ) {
      const item = payload.item as Record<string, unknown>;

      if (item.type !== 'CommandExecution' || typeof item.id !== 'string') {
        return;
      }

      if (byId.has(item.id)) {
        return;
      }

      const argv = Array.isArray(item.command)
        ? item.command.filter((x): x is string => typeof x === 'string')
        : [];
      const command =
        typeof item.command === 'string'
          ? item.command
          : typeof argv[2] === 'string'
            ? argv[2]
            : argv.join(' ');
      const exitCode = typeof item.exit_code === 'number' ? item.exit_code : null;
      const outText = typeof item.aggregated_output === 'string' ? item.aggregated_output : '';
      const preview = formatOutputPreview(
        outText,
        blockId,
        filePath,
        offset,
        length,
        1,
        mediaService
      );

      const rec: CommandRecord = {
        id: item.id,
        turnId: `turn:${item.id}`,
        agentId,
        tool: 'shell',
        command: clipCommandText(command),
        description: null,
        cwd: typeof item.cwd === 'string' ? item.cwd : sessionCwd,
        startedAt: timestamp,
        durationMs: typeof item.duration_ms === 'number' ? item.duration_ms : null,
        exitCode,
        status: exitCode === null ? 'unknown' : exitCode === 0 ? 'ok' : 'error',
        background: false,
        outputPreview: preview.outputPreview,
        outputMediaId: preview.outputMediaId,
        truncated: preview.truncated,
      };

      records.push(rec);
      byId.set(item.id, { rec, startMs: tsMs });
    }
  });

  return records;
}

function extractAntigravityCommands(
  filePath: string,
  blockId: string,
  agentId: string | null,
  mediaService?: MediaService | null
): CommandRecord[] {
  const records: CommandRecord[] = [];
  const batch: Array<{ rec: CommandRecord | null; startMs: number }> = [];

  const flushSkipped = () => {
    for (const item of batch) {
      if (item.rec && item.rec.status === 'running' && !item.rec.background) {
        item.rec.status = 'interrupted';
      }
    }

    batch.length = 0;
  };

  streamLinesWithOffsets(filePath, (line, offset, length) => {
    const isGeneric = line.includes('"GENERIC"');

    if (!isGeneric && batch.length > 0) {
      flushSkipped();
    }

    if (line.includes('"PLANNER_RESPONSE"') && line.includes('"tool_calls"')) {
      let row: Record<string, unknown>;

      try {
        row = JSON.parse(line.trim()) as Record<string, unknown>;
      } catch {
        return;
      }

      if (row.type !== 'PLANNER_RESPONSE' || !Array.isArray(row.tool_calls)) {
        return;
      }

      const stepIdx = typeof row.step_index === 'number' ? row.step_index : records.length;
      const timestamp = row.created_at !== undefined ? toIsoTimestamp(row.created_at) : null;
      const startMs = timestamp ? Date.parse(timestamp) || 0 : 0;

      for (let i = 0; i < row.tool_calls.length; i += 1) {
        const rawCall = row.tool_calls[i];

        if (!rawCall || typeof rawCall !== 'object') {
          batch.push({ rec: null, startMs });
          continue;
        }

        const tc = rawCall as Record<string, unknown>;

        if (tc.name !== 'run_command') {
          batch.push({ rec: null, startMs });
          continue;
        }

        const args = decodeAgyToolArgs(tc.args);
        const command =
          typeof args.CommandLine === 'string' ? clipCommandText(args.CommandLine) : '';
        const description =
          typeof args.toolSummary === 'string' && args.toolSummary.trim()
            ? redactSecrets(args.toolSummary.trim()).slice(0, 240)
            : null;
        const cwd = typeof args.Cwd === 'string' ? args.Cwd : null;
        const rec: CommandRecord = {
          id: `agy-${stepIdx}-${i}`,
          turnId: `turn:agy-${stepIdx}`,
          agentId,
          tool: 'run_command',
          command,
          description,
          cwd,
          startedAt: timestamp,
          durationMs: null,
          exitCode: null,
          status: 'running',
          background: args.IsDaemon === true,
          outputPreview: null,
          outputMediaId: null,
          truncated: false,
        };

        records.push(rec);
        batch.push({ rec, startMs });
      }

      return;
    }

    if (isGeneric && batch.length > 0) {
      let row: Record<string, unknown>;

      try {
        row = JSON.parse(line.trim()) as Record<string, unknown>;
      } catch {
        return;
      }

      if (row.type !== 'GENERIC') {
        return;
      }

      const next = batch.shift();

      if (!next?.rec) {
        return;
      }

      const { rec, startMs } = next;
      const settled = parseAgyGenericCommand(row);
      const rowTsMs =
        row.created_at !== undefined ? Date.parse(toIsoTimestamp(row.created_at)) || 0 : 0;

      rec.status = settled.status;
      rec.background = rec.background || settled.background;
      rec.exitCode = settled.exitCode;
      rec.durationMs =
        settled.durationMs !== null
          ? settled.durationMs
          : !rec.background && startMs > 0 && rowTsMs >= startMs
            ? rowTsMs - startMs
            : null;

      const preview = formatOutputPreview(
        settled.output,
        blockId,
        filePath,
        offset,
        length,
        1,
        mediaService
      );

      rec.outputPreview = preview.outputPreview;
      rec.outputMediaId = preview.outputMediaId;
      rec.truncated = preview.truncated;
    }
  });

  return records;
}

/**
 * Paginates chronological commands into a newest-first page.
 * Passing `before=<id>` yields commands strictly older than `<id>`.
 */
export function paginateCommands(
  chronological: readonly CommandRecord[],
  before: string | null | undefined,
  limitRaw: number | undefined
): { commands: CommandRecord[]; hasMore: boolean; nextBefore: string | null } {
  const limit = Math.max(
    1,
    Math.min(MAX_COMMANDS_LIMIT, Math.floor(limitRaw ?? DEFAULT_COMMANDS_LIMIT))
  );
  let endIndex = chronological.length;

  if (before) {
    const idx = chronological.findIndex((c) => c.id === before);

    if (idx !== -1) {
      endIndex = idx;
    }
  }

  const startIndex = Math.max(0, endIndex - limit);
  const slice = chronological.slice(startIndex, endIndex);
  const hasMore = startIndex > 0;
  const nextBefore = hasMore ? (slice[0]?.id ?? null) : null;

  return {
    commands: [...slice].reverse(),
    hasMore,
    nextBefore,
  };
}

/**
 * Extracts paginated shell commands from a resolved Claude, Codex, or Antigravity transcript.
 */
export function extractCommandsResponse(opts: ExtractCommandsOptions): CommandsResponse {
  const resolved = opts.resolved;

  if (!resolved || !existsSync(resolved.sessionFile)) {
    return {
      ok: true,
      protocolVersion: PROTOCOL_VERSION,
      blockId: opts.blockId,
      source: 'none',
      commands: [],
      hasMore: false,
      nextBefore: null,
    };
  }

  let realFile = resolved.sessionFile;

  try {
    realFile = realpathSync(resolved.sessionFile);
  } catch {
    // Keep original path.
  }

  const agentId = opts.agentId ?? null;
  let all: CommandRecord[] = [];

  try {
    if (resolved.source === 'claude') {
      all = extractClaudeCommands(realFile, opts.blockId, agentId, opts.mediaService);
    } else if (resolved.source === 'codex') {
      all = extractCodexCommands(realFile, opts.blockId, agentId, opts.mediaService);
    } else if (resolved.source === 'agy') {
      all = extractAntigravityCommands(realFile, opts.blockId, agentId, opts.mediaService);
    }
  } catch {
    all = [];
  }

  const page = paginateCommands(all, opts.before, opts.limit);

  return {
    ok: true,
    protocolVersion: PROTOCOL_VERSION,
    blockId: opts.blockId,
    source: resolved.source,
    commands: page.commands,
    hasMore: page.hasMore,
    nextBefore: page.nextBefore,
  };
}
