// Additive lens, media, lineage, commands, cursor, and extended diff wire types
// for rex-bridge.v1 (spec §5.1–§5.7). Closed enums in ./types.ts are never altered.

import type {
  AgentKind,
  DiffFile,
  DiffResponse,
  ProcessInfo,
  PROTOCOL_VERSION,
  TranscriptPage,
  TranscriptToolCall,
  TranscriptTurn,
} from './types.ts';
import { redactSecrets } from './types.ts';

/** Opaque route token for child/stage agent transcripts: c., cw., x., or g. */
export const AGENT_ID_RE = /^(c|cw|x|g)\.[A-Za-z0-9_.-]{1,96}$/;

export type LensErrorCode =
  | 'invalid_request'
  | 'not_found'
  | 'media_gone'
  | 'cursor_stale'
  | 'payload_too_large'
  | 'internal_error';

export interface LensErrorEnvelope {
  ok: false;
  error: {
    code: LensErrorCode;
    message: string;
    retryable: boolean;
    details?: Record<string, unknown>;
  };
}

const LENS_ERROR_DEFAULTS: Record<LensErrorCode, { status: number; retryable: boolean }> = {
  invalid_request: { status: 400, retryable: false },
  not_found: { status: 404, retryable: false },
  media_gone: { status: 404, retryable: false },
  cursor_stale: { status: 409, retryable: true },
  payload_too_large: { status: 413, retryable: false },
  internal_error: { status: 500, retryable: true },
};

/** Wire-compatible error class for lens-specific codes without mutating types.ts. */
export class LensError extends Error {
  readonly code: LensErrorCode;
  readonly status: number;
  readonly retryable: boolean;
  readonly details?: Record<string, unknown>;

  constructor(
    code: LensErrorCode,
    message: string,
    opts?: { status?: number; retryable?: boolean; details?: Record<string, unknown> }
  ) {
    super(redactSecrets(message));
    this.name = 'LensError';

    const meta = LENS_ERROR_DEFAULTS[code];

    this.code = code;
    this.status = opts?.status ?? meta.status;
    this.retryable = opts?.retryable ?? meta.retryable;
    this.details = opts?.details;
  }

  toEnvelope(): LensErrorEnvelope {
    const error: LensErrorEnvelope['error'] = {
      code: this.code,
      message: this.message,
      retryable: this.retryable,
    };

    if (this.details !== undefined) {
      error.details = this.details;
    }

    return { ok: false, error };
  }

  toResponse(): Response {
    return Response.json(this.toEnvelope(), {
      status: this.status,
      headers: { 'cache-control': 'no-store' },
    });
  }
}

/** Validates an opaque agentId and rejects dot-dot path traversal segments. */
export function isValidAgentId(agentId: string): boolean {
  if (!AGENT_ID_RE.test(agentId)) {
    return false;
  }

  return !agentId.includes('..');
}

// ---------------------------------------------------------------------------
// §5.1 Lineage
// ---------------------------------------------------------------------------

export interface LineageRoot {
  source: string;
  sessionId: string;
  title: string | null;
  cwd: string | null;
  model: string | null;
  startedAt: string | null;
  profile: string | null;
}

export interface LineageStage {
  agentId: string;
  label: string;
  status: string; // queued | running | done | failed | killed | cached
  verdict: string | null;
  summary: string | null;
  model: string | null;
  startedAt: string | null;
  durationMs: number | null;
  toolCalls: number | null;
  tokens: number | null;
  hasTranscript: boolean;
}

export interface LineagePhase {
  index: number;
  title: string;
  detail: string | null;
  done: number;
  total: number;
  status: string;
  stages: LineageStage[];
}

export interface LineageRun {
  runId: string;
  kind: string; // 'claude-workflow' | 'agy-swarm'
  name: string;
  summary: string | null;
  status: string; // running | completed | killed | failed | stale
  startedAt: string | null;
  durationMs: number | null;
  agentCount: number;
  totalTokens: number | null;
  totalToolCalls: number | null;
  phases: LineagePhase[];
}

export interface LineageAgent {
  agentId: string;
  parentAgentId: string | null;
  depth: number;
  source: string;
  kind: string; // claude-agent | codex-thread | agy-subagent
  label: string;
  agentType: string | null;
  status: string;
  summary: string | null;
  model: string | null;
  startedAt: string | null;
  durationMs: number | null;
  toolCalls: number | null;
  tokens: number | null;
  turnId: string | null;
  hasTranscript: boolean;
}

export interface LineageEpoch {
  epochId: string;
  source: string;
  sessionId: string;
  title: string | null;
  startedAt: string | null;
  endedAt: string | null;
  current: boolean;
}

export interface LineageResponse {
  ok: true;
  protocolVersion: typeof PROTOCOL_VERSION;
  blockId: string;
  etag: string;
  generatedAt: string;
  host: { name: string };
  root: LineageRoot | null;
  runs: LineageRun[];
  agents: LineageAgent[];
  previousAgents: LineageEpoch[];
  truncated: boolean;
}

// ---------------------------------------------------------------------------
// §5.3 Media
// ---------------------------------------------------------------------------

export interface ImageAttachment {
  mediaId: string;
  url: string;
  mimeType: string;
  byteSize: number | null;
  width: number | null;
  height: number | null;
  label: string | null;
  origin: string; // user | tool | system
  toolCallId: string | null;
}

// ---------------------------------------------------------------------------
// §5.4 Commands
// ---------------------------------------------------------------------------

export interface CommandRecord {
  id: string;
  turnId: string;
  agentId: string | null;
  tool: string;
  command: string;
  description: string | null;
  cwd: string | null;
  startedAt: string | null;
  durationMs: number | null;
  exitCode: number | null;
  status: string; // running | ok | error | interrupted | unknown
  background: boolean;
  outputPreview: string | null;
  outputMediaId: string | null;
  truncated: boolean;
}

export interface CommandsResponse {
  ok: true;
  protocolVersion: typeof PROTOCOL_VERSION;
  blockId: string;
  source: string;
  commands: CommandRecord[];
  hasMore: boolean;
  nextBefore: string | null;
}

// ---------------------------------------------------------------------------
// §5.5 Extended Diff
// ---------------------------------------------------------------------------

export type DiffMode = 'working' | 'branch';

export interface DiffBaseRef {
  ref: string;
  sha: string;
  mergeBaseSha: string;
}

export interface DiffHeadMeta {
  branch: string;
  sha: string | null;
}

export interface DiffStats {
  additions: number;
  deletions: number;
  filesChanged: number;
}

export interface DiffBranchMeta {
  mode: DiffMode;
  base: DiffBaseRef | null;
  head: DiffHeadMeta;
  bases: string[];
  stats: DiffStats;
}

export interface ExtendedDiffFile extends DiffFile {
  fileId: string;
  patchHash: string;
  oldPath: string | null;
  additions: number;
  deletions: number;
}

export interface ExtendedDiffResponse extends DiffResponse {
  files: ExtendedDiffFile[];
  mode?: DiffMode;
  base?: DiffBaseRef | null;
  head?: DiffHeadMeta;
  bases?: string[];
  stats?: DiffStats;
}

// ---------------------------------------------------------------------------
// §5.7 Extended Transcript Fields & Cursor
// ---------------------------------------------------------------------------

export interface TranscriptCursor {
  oldest: string | null;
  newest: string | null;
  fileSize: number;
  generation: string;
}

export interface ExtendedTranscriptToolCall extends TranscriptToolCall {
  images?: ImageAttachment[];
  outputMediaId?: string;
  exitCode?: number | null;
  durationMs?: number | null;
  agentId?: string;
}

export interface ExtendedTranscriptTurn extends TranscriptTurn {
  tools: ExtendedTranscriptToolCall[];
  images?: ImageAttachment[];
  handoffs?: string[];
  byteCursor?: string;
  truncated?: boolean;
  textMediaId?: string;
}

export interface ExtendedTranscriptPage extends TranscriptPage {
  protocolVersion?: typeof PROTOCOL_VERSION;
  agentId?: string;
  turns: ExtendedTranscriptTurn[];
  cursor?: TranscriptCursor;
}

// ---------------------------------------------------------------------------
// Block Context Provider seam (for clean mounting in server.ts)
// ---------------------------------------------------------------------------

export interface ResolvedTranscriptRef {
  source: 'claude' | 'codex' | 'agy';
  profilePath: string;
  sessionFile: string;
  displayFile: string;
  sessionId: string;
  rootDir?: string;
  title?: string | null;
  cwd?: string | null;
  model?: string | null;
  startedAt?: string | null;
}

export interface BlockContext {
  blockId: string;
  agent: AgentKind;
  cwd: string;
  title: string;
  process: ProcessInfo | null;
  transcript: ResolvedTranscriptRef | null;
}

export interface BlockContextProvider {
  getBlockContext(blockId: string): Promise<BlockContext | null>;
  getHostName(): string;
  isDemoMode(): boolean;
  getDemoDiff?(blockId: string): Promise<DiffResponse | null>;
}
