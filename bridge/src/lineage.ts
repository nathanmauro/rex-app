// Session lineage, Claude workflow phase-grouped runs (completed + live journal.jsonl),
// Claude standalone subagents, Codex thread_spawn_edges, Antigravity subagents & swarms,
// opaque agentId resolution, atomic `lineage-epochs.json` ledger, and fast mtime/size ETags.

import { Database } from 'bun:sqlite';
import { createHash, randomBytes } from 'node:crypto';
import {
  chmodSync,
  closeSync,
  existsSync,
  mkdirSync,
  openSync,
  readdirSync,
  readFileSync,
  readSync,
  realpathSync,
  renameSync,
  statSync,
  writeFileSync,
} from 'node:fs';
import { dirname, join } from 'node:path';
import { PROTOCOL_VERSION, redactSecrets } from './types.ts';
import type {
  LineageAgent,
  LineageEpoch,
  LineagePhase,
  LineageResponse,
  LineageRoot,
  LineageRun,
  LineageStage,
  ResolvedTranscriptRef,
} from './types-lens.ts';
import { isValidAgentId, LensError } from './types-lens.ts';
import { isPathInsideRoot } from './media.ts';
import { INDEX_CHUNK_BYTES, toIsoTimestamp } from './transcript-index.ts';
import { discoverAntigravityRoots } from './transcripts-agy.ts';
import { discoverCodexHomeDirs, formatDisplayPath } from './transcripts.ts';

export const STALE_WORKFLOW_MS = 15 * 60 * 1000; // 15 minutes
const MAX_LINEAGE_AGENTS = 256;
const MAX_LINEAGE_RUNS = 64;
const MAX_EPOCHS_PER_BLOCK = 50;
const MAX_SUMMARY_CHARS = 500;

const SAFE_CLAUDE_AGENT_RE = /^[A-Za-z0-9_-]{1,64}$/;
const SAFE_WORKFLOW_RUN_RE = /^wf_[A-Za-z0-9_-]{1,40}$/;
const SAFE_UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

export interface BuildLineageOptions {
  blockId: string;
  hostName: string;
  homeDir: string;
  stateDir?: string;
  resolved: ResolvedTranscriptRef | null;
  now?: () => number;
  recordEpoch?: boolean;
}

interface EpochsDisk {
  version: 1;
  byBlockId: Record<string, LineageEpoch[]>;
}

function safeReaddir(dir: string): string[] {
  try {
    return readdirSync(dir);
  } catch {
    return [];
  }
}

function safeStat(path: string): { size: number; mtimeMs: number; birthtimeMs: number } | null {
  try {
    const st = statSync(path);

    return { size: st.size, mtimeMs: st.mtimeMs, birthtimeMs: st.birthtimeMs };
  } catch {
    return null;
  }
}

function safeReadJson<T = Record<string, unknown>>(path: string): T | null {
  try {
    return JSON.parse(readFileSync(path, 'utf8')) as T;
  } catch {
    return null;
  }
}

function clipText(raw: string, maxChars = MAX_SUMMARY_CHARS): string {
  const cleaned = redactSecrets(raw).replace(/\s+/g, ' ').trim();

  if (cleaned.length <= maxChars) {
    return cleaned;
  }

  return `${cleaned.slice(0, maxChars - 1)}…`;
}

function atomicWriteJson(filePath: string, value: unknown): void {
  mkdirSync(dirname(filePath), { recursive: true });
  const tmp = `${filePath}.tmp-${process.pid}-${randomBytes(4).toString('hex')}`;

  writeFileSync(tmp, JSON.stringify(value, null, 2), { mode: 0o600 });
  chmodSync(tmp, 0o600);
  renameSync(tmp, filePath);
}

/**
 * Generic verdict and summary extractor for structured Claude workflow stage results (spec §5.1).
 * - Verdict priority: `verdict` -> `status` -> `state` -> `mergeable` -> `confirmed`
 * - Summary priority: `summary` -> `notes` -> `note` -> compact JSON
 */
export function extractVerdictAndSummary(rawResult: unknown): {
  verdict: string | null;
  summary: string | null;
} {
  if (rawResult === null || rawResult === undefined) {
    return { verdict: null, summary: null };
  }

  let value: unknown = rawResult;

  if (typeof value === 'string') {
    const trimmed = value.trim();

    if (!trimmed) {
      return { verdict: null, summary: null };
    }

    if (trimmed.startsWith('{') && trimmed.endsWith('}')) {
      try {
        value = JSON.parse(trimmed);
      } catch {
        return { verdict: null, summary: clipText(trimmed) };
      }
    } else {
      return { verdict: null, summary: clipText(trimmed) };
    }
  }

  if (!value || typeof value !== 'object' || Array.isArray(value)) {
    return { verdict: null, summary: clipText(String(value)) };
  }

  const obj = value as Record<string, unknown>;
  let verdict: string | null = null;

  if (typeof obj.verdict === 'string' && obj.verdict.trim()) {
    verdict = obj.verdict.trim();
  } else if (typeof obj.status === 'string' && obj.status.trim()) {
    verdict = obj.status.trim();
  } else if (typeof obj.state === 'string' && obj.state.trim()) {
    verdict = obj.state.trim();
  } else if (typeof obj.mergeable === 'boolean') {
    verdict = obj.mergeable ? 'mergeable' : 'not-mergeable';
  } else if (obj.confirmed === true) {
    verdict = 'confirmed';
  }

  let summary: string | null = null;

  if (typeof obj.summary === 'string' && obj.summary.trim()) {
    summary = clipText(obj.summary);
  } else if (typeof obj.notes === 'string' && obj.notes.trim()) {
    summary = clipText(obj.notes);
  } else if (typeof obj.note === 'string' && obj.note.trim()) {
    summary = clipText(obj.note);
  } else {
    try {
      const compact = JSON.stringify(obj);

      summary = compact && compact !== '{}' ? clipText(compact) : null;
    } catch {
      summary = null;
    }
  }

  return { verdict, summary };
}

// ---------------------------------------------------------------------------
// Atomic persisted session epoch ledger (`lineage-epochs.json`)
// ---------------------------------------------------------------------------

function loadEpochsFile(stateDir: string): EpochsDisk {
  const path = join(stateDir, 'lineage-epochs.json');

  if (!existsSync(path)) {
    return { version: 1, byBlockId: {} };
  }

  const parsed = safeReadJson<Partial<EpochsDisk>>(path);

  if (!parsed || !parsed.byBlockId || typeof parsed.byBlockId !== 'object') {
    return { version: 1, byBlockId: {} };
  }

  return { version: 1, byBlockId: parsed.byBlockId };
}

export function readBlockEpochs(stateDir: string | undefined, blockId: string): LineageEpoch[] {
  if (!stateDir) {
    return [];
  }

  const disk = loadEpochsFile(stateDir);

  return disk.byBlockId[blockId] ?? [];
}

/**
 * Updates `lineage-epochs.json` atomically whenever a block's resolved session changes.
 * Returns the full epoch list for `blockId`.
 */
export function recordSessionEpoch(
  stateDir: string | undefined,
  blockId: string,
  root: LineageRoot | null,
  nowMs = Date.now()
): LineageEpoch[] {
  if (!stateDir) {
    return [];
  }

  const disk = loadEpochsFile(stateDir);
  const existing = [...(disk.byBlockId[blockId] ?? [])];

  if (!root) {
    return existing;
  }

  const currentIdx = existing.findIndex((ep) => ep.current);
  const current = currentIdx >= 0 ? existing[currentIdx] : undefined;

  if (current && current.source === root.source && current.sessionId === root.sessionId) {
    if (!current.title && root.title) {
      existing[currentIdx] = { ...current, title: root.title };
      disk.byBlockId[blockId] = existing;
      atomicWriteJson(join(stateDir, 'lineage-epochs.json'), disk);
    }

    return existing;
  }

  const nowIso = new Date(nowMs).toISOString();

  for (let i = 0; i < existing.length; i += 1) {
    if (existing[i]!.current) {
      existing[i] = { ...existing[i]!, current: false, endedAt: existing[i]!.endedAt ?? nowIso };
    }
  }

  existing.push({
    epochId: `ep:${nowMs.toString(36)}-${randomBytes(4).toString('hex')}`,
    source: root.source,
    sessionId: root.sessionId,
    title: root.title,
    startedAt: root.startedAt ?? nowIso,
    endedAt: null,
    current: true,
  });

  const trimmed =
    existing.length > MAX_EPOCHS_PER_BLOCK
      ? existing.slice(existing.length - MAX_EPOCHS_PER_BLOCK)
      : existing;

  disk.byBlockId[blockId] = trimmed;
  atomicWriteJson(join(stateDir, 'lineage-epochs.json'), disk);

  return trimmed;
}

// ---------------------------------------------------------------------------
// Claude workflows (`workflows/wf_*.json` + `subagents/workflows/wf_*/journal.jsonl`)
// ---------------------------------------------------------------------------

interface JournalStarted {
  key: string;
  agentId: string;
  label: string;
  phase: string;
  order: number;
}

interface JournalResult {
  key: string;
  agentId: string;
  result: unknown;
  toolsUsed: number | null;
  sessionId: string | null;
}

interface ParsedJournal {
  startedOrder: JournalStarted[];
  startedByKey: Map<string, JournalStarted>;
  startedByAgent: Map<string, JournalStarted>;
  resultByKey: Map<string, JournalResult>;
  resultByAgent: Map<string, JournalResult>;
  otherStateByAgent: Map<string, string>;
}

function parseWorkflowJournal(journalPath: string): ParsedJournal {
  const startedOrder: JournalStarted[] = [];
  const startedByKey = new Map<string, JournalStarted>();
  const startedByAgent = new Map<string, JournalStarted>();
  const resultByKey = new Map<string, JournalResult>();
  const resultByAgent = new Map<string, JournalResult>();
  const otherStateByAgent = new Map<string, string>();

  if (!existsSync(journalPath)) {
    return {
      startedOrder,
      startedByKey,
      startedByAgent,
      resultByKey,
      resultByAgent,
      otherStateByAgent,
    };
  }

  let text = '';

  try {
    text = readFileSync(journalPath, 'utf8');
  } catch {
    return {
      startedOrder,
      startedByKey,
      startedByAgent,
      resultByKey,
      resultByAgent,
      otherStateByAgent,
    };
  }

  let order = 0;

  for (const line of text.split('\n')) {
    const trimmed = line.trim();

    if (!trimmed) {
      continue;
    }

    let row: Record<string, unknown>;

    try {
      row = JSON.parse(trimmed) as Record<string, unknown>;
    } catch {
      continue;
    }

    const rowType = typeof row.type === 'string' ? row.type : '';
    const key = typeof row.key === 'string' ? row.key : '';
    const agentId = typeof row.agentId === 'string' ? row.agentId : '';

    if (rowType === 'started') {
      order += 1;
      const entry: JournalStarted = {
        key,
        agentId,
        label: typeof row.label === 'string' && row.label ? row.label : agentId || `stage-${order}`,
        phase: typeof row.phase === 'string' ? row.phase : '',
        order,
      };

      startedOrder.push(entry);

      if (key) {
        startedByKey.set(key, entry);
      }

      if (agentId) {
        startedByAgent.set(agentId, entry);
      }
    } else if (rowType === 'result') {
      const entry: JournalResult = {
        key,
        agentId,
        result: row.result,
        toolsUsed: typeof row.toolsUsed === 'number' ? row.toolsUsed : null,
        sessionId: typeof row.sessionId === 'string' ? row.sessionId : null,
      };

      if (key) {
        resultByKey.set(key, entry);
      }

      if (agentId) {
        resultByAgent.set(agentId, entry);
      }
    } else if (rowType && rowType !== 'launched' && agentId) {
      otherStateByAgent.set(agentId, rowType);
    }
  }

  return {
    startedOrder,
    startedByKey,
    startedByAgent,
    resultByKey,
    resultByAgent,
    otherStateByAgent,
  };
}

interface WorkflowScriptMeta {
  name: string | null;
  description: string | null;
  phases: Array<{ title: string; detail: string | null }>;
}

/** Extracts `export const meta = { name, description, phases }` safely without evaluating JS. */
function parseWorkflowScriptMeta(scriptsDir: string, runId: string): WorkflowScriptMeta {
  const files = safeReaddir(scriptsDir);
  const matchFile = files.find((f) => f.endsWith(`-${runId}.js`));
  const filenameName = matchFile ? matchFile.slice(0, -`-${runId}.js`.length) : null;

  if (!matchFile) {
    return { name: null, description: null, phases: [] };
  }

  let src = '';

  try {
    src = readFileSync(join(scriptsDir, matchFile), 'utf8').slice(0, 16_384);
  } catch {
    return { name: filenameName, description: null, phases: [] };
  }

  const nameMatch = /\bname\s*:\s*(['"`])((?:\\.|(?!\1).)+)\1/.exec(src);
  const descMatch = /\bdescription\s*:\s*(['"`])((?:\\.|(?!\1).)+)\1/.exec(src);
  const phases: Array<{ title: string; detail: string | null }> = [];
  const phasesBlock = /\bphases\s*:\s*\[([\s\S]*?)\]/.exec(src);

  if (phasesBlock) {
    const body = phasesBlock[1]!;
    const itemRe = /\{([^}]*)\}/g;
    let m: RegExpExecArray | null;

    while ((m = itemRe.exec(body)) !== null) {
      const inner = m[1]!;
      const titleM = /\btitle\s*:\s*(['"`])((?:\\.|(?!\1).)+)\1/.exec(inner);
      const detailM = /\bdetail\s*:\s*(['"`])((?:\\.|(?!\1).)+)\1/.exec(inner);

      if (titleM) {
        phases.push({
          title: titleM[2]!,
          detail: detailM ? detailM[2]! : null,
        });
      }
    }

    if (phases.length === 0) {
      // Handle simple string phase list `phases: ['Build', 'Review']`.
      const strRe = /(['"`])((?:\\.|(?!\1).)+)\1/g;

      while ((m = strRe.exec(body)) !== null) {
        phases.push({ title: m[2]!, detail: null });
      }
    }
  }

  return {
    name: nameMatch?.[2] ?? filenameName,
    description: descMatch?.[2] ?? null,
    phases,
  };
}

function summarizePhaseStatus(
  stages: readonly LineageStage[],
  runStatus: string
): {
  done: number;
  total: number;
  status: string;
} {
  const total = stages.length;
  let done = 0;
  let running = 0;
  let failed = 0;
  let killed = 0;

  for (const st of stages) {
    if (st.status === 'done' || st.status === 'cached') {
      done += 1;
    } else if (st.status === 'running') {
      running += 1;
    } else if (st.status === 'failed') {
      failed += 1;
    } else if (st.status === 'killed') {
      killed += 1;
    }
  }

  let status = 'queued';

  if (total === 0) {
    status = runStatus === 'completed' ? 'done' : 'queued';
  } else if (failed > 0) {
    status = 'failed';
  } else if (running > 0) {
    status = 'running';
  } else if (killed > 0) {
    status = 'killed';
  } else if (done === total) {
    status = 'done';
  } else if (done > 0) {
    status = runStatus === 'killed' ? 'killed' : runStatus === 'stale' ? 'stale' : 'running';
  }

  return { done, total, status };
}

function normalizeStageState(
  rawState: string | undefined,
  cached: boolean,
  hasError: boolean,
  runStatus: string
): string {
  if (cached) {
    return 'cached';
  }

  if (hasError) {
    return 'failed';
  }

  const s = (rawState ?? '').toLowerCase();

  if (s === 'done' || s === 'completed' || s === 'result') {
    return 'done';
  }

  if (s === 'killed' || s === 'aborted' || s === 'cancelled' || s === 'canceled') {
    return 'killed';
  }

  if (s === 'failed' || s === 'error') {
    return 'failed';
  }

  if (s === 'queued' || s === 'pending') {
    return 'queued';
  }

  if (s === 'progress' || s === 'running' || s === 'started') {
    if (runStatus === 'killed') {
      return 'killed';
    }

    if (runStatus === 'failed') {
      return 'failed';
    }

    return 'running';
  }

  return 'running';
}

interface SubagentMetaJson {
  agentType?: string;
  description?: string;
  workflowPhase?: string;
  inWorkflowRun?: boolean;
  toolUseId?: string;
  finished?: boolean;
  spawnDepth?: number;
  parentAgentId?: string;
  model?: string;
  pickedEffortModel?: string;
}

function readWorkflowMetaByAgent(wfSubDir: string): Map<string, SubagentMetaJson> {
  const map = new Map<string, SubagentMetaJson>();

  for (const name of safeReaddir(wfSubDir)) {
    if (!name.startsWith('agent-') || !name.endsWith('.meta.json')) {
      continue;
    }

    const rawId = name.slice('agent-'.length, -'.meta.json'.length);
    const meta = safeReadJson<SubagentMetaJson>(join(wfSubDir, name));

    if (rawId && meta) {
      map.set(rawId, meta);
    }
  }

  return map;
}

function lookupJournalResult(
  journal: ParsedJournal,
  rawAgentId: string,
  label: string,
  phase: string
): JournalResult | null {
  if (rawAgentId) {
    const direct = journal.resultByAgent.get(rawAgentId);

    if (direct) {
      return direct;
    }

    const started = journal.startedByAgent.get(rawAgentId);

    if (started?.key) {
      const byKey = journal.resultByKey.get(started.key);

      if (byKey) {
        return byKey;
      }
    }
  }

  // Fallback match for retried/cached entries sharing label + phase via key.
  for (let i = journal.startedOrder.length - 1; i >= 0; i -= 1) {
    const st = journal.startedOrder[i]!;

    if (st.label === label && (!phase || !st.phase || st.phase === phase)) {
      if (st.key && journal.resultByKey.has(st.key)) {
        return journal.resultByKey.get(st.key)!;
      }

      if (st.agentId && journal.resultByAgent.has(st.agentId)) {
        return journal.resultByAgent.get(st.agentId)!;
      }
    }
  }

  return null;
}

function buildClaudeWorkflowRunFromSummary(
  runId: string,
  wfJson: Record<string, unknown>,
  wfSubDir: string,
  journal: ParsedJournal
): LineageRun {
  const metaByAgent = readWorkflowMetaByAgent(wfSubDir);
  const status = typeof wfJson.status === 'string' ? wfJson.status : 'completed';
  const name = typeof wfJson.workflowName === 'string' ? wfJson.workflowName : runId;
  const summary =
    typeof wfJson.summary === 'string' && wfJson.summary.trim() ? clipText(wfJson.summary) : null;
  const startedAt =
    typeof wfJson.startTime === 'number'
      ? toIsoTimestamp(wfJson.startTime)
      : typeof wfJson.timestamp === 'string'
        ? toIsoTimestamp(wfJson.timestamp)
        : null;
  const durationMs = typeof wfJson.durationMs === 'number' ? wfJson.durationMs : null;
  const totalTokens = typeof wfJson.totalTokens === 'number' ? wfJson.totalTokens : null;
  const totalToolCalls = typeof wfJson.totalToolCalls === 'number' ? wfJson.totalToolCalls : null;

  const phaseDefs = new Map<number, { title: string; detail: string | null }>();
  const titleToIndex = new Map<string, number>();

  if (Array.isArray(wfJson.phases)) {
    wfJson.phases.forEach((p, idx) => {
      if (p && typeof p === 'object') {
        const rec = p as Record<string, unknown>;
        const title = typeof rec.title === 'string' ? rec.title : `Phase ${idx + 1}`;
        const detail = typeof rec.detail === 'string' && rec.detail.trim() ? rec.detail : null;
        const pIndex = idx + 1;

        phaseDefs.set(pIndex, { title, detail });
        titleToIndex.set(title.toLowerCase(), pIndex);
      }
    });
  }

  const progress = Array.isArray(wfJson.workflowProgress) ? wfJson.workflowProgress : [];

  // Record explicit workflow_phase header indices (keeps declared details if present).
  for (const rawItem of progress) {
    if (!rawItem || typeof rawItem !== 'object') {
      continue;
    }

    const item = rawItem as Record<string, unknown>;

    if (item.type === 'workflow_phase' && typeof item.index === 'number') {
      const title = typeof item.title === 'string' ? item.title : `Phase ${item.index}`;
      const existing = phaseDefs.get(item.index);

      phaseDefs.set(item.index, {
        title: title || existing?.title || `Phase ${item.index}`,
        detail: existing?.detail ?? null,
      });
      titleToIndex.set(title.toLowerCase(), item.index);
    }
  }

  const stagesByPhase = new Map<number, LineageStage[]>();
  let stageCount = 0;

  for (const rawItem of progress) {
    if (!rawItem || typeof rawItem !== 'object') {
      continue;
    }

    const item = rawItem as Record<string, unknown>;

    if (item.type !== 'workflow_agent') {
      continue;
    }

    stageCount += 1;
    const rawAgentId = typeof item.agentId === 'string' ? item.agentId : `s${stageCount}`;
    const label = typeof item.label === 'string' ? item.label : rawAgentId;
    const phaseTitle =
      typeof item.phaseTitle === 'string' && item.phaseTitle
        ? item.phaseTitle
        : (metaByAgent.get(rawAgentId)?.workflowPhase ?? 'Stages');

    let phaseIndex: number;

    if (typeof item.phaseIndex === 'number' && Number.isFinite(item.phaseIndex)) {
      phaseIndex = item.phaseIndex;
    } else if (titleToIndex.has(phaseTitle.toLowerCase())) {
      phaseIndex = titleToIndex.get(phaseTitle.toLowerCase())!;
    } else {
      phaseIndex = Math.max(0, ...phaseDefs.keys(), ...stagesByPhase.keys()) + 1;
    }

    if (!phaseDefs.has(phaseIndex)) {
      phaseDefs.set(phaseIndex, { title: phaseTitle, detail: null });
      titleToIndex.set(phaseTitle.toLowerCase(), phaseIndex);
    }

    // Prefer full un-truncated JSON result from journal.jsonl; fall back to resultPreview only if absent.
    const jRes = lookupJournalResult(journal, rawAgentId, label, phaseTitle);
    const extracted = jRes
      ? extractVerdictAndSummary(jRes.result)
      : extractVerdictAndSummary(item.resultPreview);
    const errorMsg =
      typeof item.error === 'string' && item.error.trim() ? clipText(item.error) : null;
    const isCached = item.cached === true;
    const stageStatus = normalizeStageState(
      typeof item.state === 'string' ? item.state : undefined,
      isCached,
      Boolean(errorMsg),
      status
    );
    const meta = metaByAgent.get(rawAgentId);
    const hasTranscript =
      SAFE_CLAUDE_AGENT_RE.test(rawAgentId) &&
      existsSync(join(wfSubDir, `agent-${rawAgentId}.jsonl`));

    const stage: LineageStage = {
      agentId: `cw.${runId}.${rawAgentId}`,
      label,
      status: stageStatus,
      verdict: extracted.verdict,
      summary: extracted.summary ?? errorMsg,
      model:
        (typeof item.model === 'string' && item.model) ||
        meta?.pickedEffortModel ||
        meta?.model ||
        (typeof wfJson.defaultModel === 'string' ? wfJson.defaultModel : null),
      startedAt: typeof item.startedAt === 'number' ? toIsoTimestamp(item.startedAt) : null,
      durationMs: typeof item.durationMs === 'number' ? item.durationMs : null,
      toolCalls: typeof item.toolCalls === 'number' ? item.toolCalls : (jRes?.toolsUsed ?? null),
      tokens: typeof item.tokens === 'number' ? item.tokens : null,
      hasTranscript,
    };

    const bucket = stagesByPhase.get(phaseIndex) ?? [];

    bucket.push(stage);
    stagesByPhase.set(phaseIndex, bucket);
  }

  const allPhaseIndices = [...new Set([...phaseDefs.keys(), ...stagesByPhase.keys()])].sort(
    (a, b) => a - b
  );
  const phases: LineagePhase[] = allPhaseIndices.map((index) => {
    const def = phaseDefs.get(index) ?? { title: `Phase ${index}`, detail: null };
    const stages = stagesByPhase.get(index) ?? [];
    const agg = summarizePhaseStatus(stages, status);

    return {
      index,
      title: def.title,
      detail: def.detail,
      done: agg.done,
      total: agg.total,
      status: agg.status,
      stages,
    };
  });

  return {
    runId,
    kind: 'claude-workflow',
    name,
    summary,
    status,
    startedAt,
    durationMs,
    agentCount: typeof wfJson.agentCount === 'number' ? wfJson.agentCount : stageCount,
    totalTokens,
    totalToolCalls,
    phases,
  };
}

function buildLiveClaudeWorkflowRun(
  runId: string,
  sessionDir: string,
  wfSubDir: string,
  journal: ParsedJournal,
  nowMs: number
): LineageRun {
  const scriptMeta = parseWorkflowScriptMeta(join(sessionDir, 'workflows', 'scripts'), runId);
  const metaByAgent = readWorkflowMetaByAgent(wfSubDir);

  let earliestMs = Infinity;
  let newestMs = 0;

  for (const name of safeReaddir(wfSubDir)) {
    const st = safeStat(join(wfSubDir, name));

    if (!st) {
      continue;
    }

    if (st.mtimeMs > newestMs) {
      newestMs = st.mtimeMs;
    }

    const startCand = st.birthtimeMs > 0 ? st.birthtimeMs : st.mtimeMs;

    if (startCand < earliestMs) {
      earliestMs = startCand;
    }
  }

  const isStale = newestMs > 0 && nowMs - newestMs > STALE_WORKFLOW_MS;
  const runStatus = isStale ? 'stale' : 'running';

  const phaseDefs = new Map<number, { title: string; detail: string | null }>();
  const titleToIndex = new Map<string, number>();

  scriptMeta.phases.forEach((p, idx) => {
    const pIndex = idx + 1;

    phaseDefs.set(pIndex, { title: p.title, detail: p.detail });
    titleToIndex.set(p.title.toLowerCase(), pIndex);
  });

  const ensurePhase = (titleRaw: string): number => {
    const title = titleRaw.trim() || 'Stages';
    const key = title.toLowerCase();
    const existing = titleToIndex.get(key);

    if (existing !== undefined) {
      return existing;
    }

    const nextIdx = Math.max(0, ...phaseDefs.keys()) + 1;

    phaseDefs.set(nextIdx, { title, detail: null });
    titleToIndex.set(key, nextIdx);

    return nextIdx;
  };

  const stagesByPhase = new Map<number, LineageStage[]>();
  const seenAgentIds = new Set<string>();
  let totalToolCalls = 0;
  let hasAnyToolCalls = false;

  for (const started of journal.startedOrder) {
    const rawId = started.agentId || `k${started.order}`;

    if (seenAgentIds.has(rawId)) {
      continue;
    }

    seenAgentIds.add(rawId);
    const meta = metaByAgent.get(rawId);
    const phaseTitle = started.phase || meta?.workflowPhase || 'Stages';
    const phaseIndex = ensurePhase(phaseTitle);
    const jRes =
      (started.key ? journal.resultByKey.get(started.key) : undefined) ??
      (started.agentId ? journal.resultByAgent.get(started.agentId) : undefined) ??
      null;
    const otherState = started.agentId ? journal.otherStateByAgent.get(started.agentId) : undefined;
    const extracted = jRes
      ? extractVerdictAndSummary(jRes.result)
      : { verdict: null, summary: null };
    const status = jRes
      ? 'done'
      : otherState
        ? normalizeStageState(
            otherState,
            false,
            otherState === 'error' || otherState === 'failed',
            runStatus
          )
        : 'running';

    if (jRes?.toolsUsed !== null && jRes?.toolsUsed !== undefined) {
      totalToolCalls += jRes.toolsUsed;
      hasAnyToolCalls = true;
    }

    const txPath = join(wfSubDir, `agent-${rawId}.jsonl`);
    const hasTranscript = SAFE_CLAUDE_AGENT_RE.test(rawId) && existsSync(txPath);
    const txStat = hasTranscript ? safeStat(txPath) : null;

    const bucket = stagesByPhase.get(phaseIndex) ?? [];

    bucket.push({
      agentId: `cw.${runId}.${rawId}`,
      label: started.label || meta?.description || rawId,
      status,
      verdict: extracted.verdict,
      summary: extracted.summary,
      model: meta?.pickedEffortModel ?? meta?.model ?? null,
      startedAt: txStat?.birthtimeMs ? toIsoTimestamp(txStat.birthtimeMs) : null,
      durationMs: null,
      toolCalls: jRes?.toolsUsed ?? null,
      tokens: null,
      hasTranscript,
    });
    stagesByPhase.set(phaseIndex, bucket);
  }

  // Include any agent-*.meta.json files not yet written to journal.jsonl.
  for (const [rawId, meta] of metaByAgent.entries()) {
    if (seenAgentIds.has(rawId)) {
      continue;
    }

    seenAgentIds.add(rawId);
    const phaseIndex = ensurePhase(meta.workflowPhase ?? 'Stages');
    const txPath = join(wfSubDir, `agent-${rawId}.jsonl`);
    const hasTranscript = SAFE_CLAUDE_AGENT_RE.test(rawId) && existsSync(txPath);
    const bucket = stagesByPhase.get(phaseIndex) ?? [];

    bucket.push({
      agentId: `cw.${runId}.${rawId}`,
      label: meta.description || rawId,
      status: meta.finished === true ? 'done' : 'running',
      verdict: null,
      summary: null,
      model: meta.pickedEffortModel ?? meta.model ?? null,
      startedAt: null,
      durationMs: null,
      toolCalls: null,
      tokens: null,
      hasTranscript,
    });
    stagesByPhase.set(phaseIndex, bucket);
  }

  const allPhaseIndices = [...new Set([...phaseDefs.keys(), ...stagesByPhase.keys()])].sort(
    (a, b) => a - b
  );
  const phases: LineagePhase[] = allPhaseIndices.map((index) => {
    const def = phaseDefs.get(index) ?? { title: `Phase ${index}`, detail: null };
    const stages = stagesByPhase.get(index) ?? [];
    const agg = summarizePhaseStatus(stages, runStatus);

    return {
      index,
      title: def.title,
      detail: def.detail,
      done: agg.done,
      total: agg.total,
      status: agg.status,
      stages,
    };
  });

  return {
    runId,
    kind: 'claude-workflow',
    name: scriptMeta.name ?? runId,
    summary: scriptMeta.description ? clipText(scriptMeta.description) : null,
    status: runStatus,
    startedAt: Number.isFinite(earliestMs) ? toIsoTimestamp(earliestMs) : null,
    durationMs: isStale && Number.isFinite(earliestMs) ? Math.max(0, newestMs - earliestMs) : null,
    agentCount: seenAgentIds.size,
    totalTokens: null,
    totalToolCalls: hasAnyToolCalls ? totalToolCalls : null,
    phases,
  };
}

interface ParentToolJoinInfo {
  turnId: string;
  startedAt: string | null;
  status: string | null;
  durationMs: number | null;
  tokens: number | null;
  toolCalls: number | null;
  model: string | null;
  description: string | null;
}

/**
 * Lightly scans a Claude parent session JSONL in 1 MiB chunks to join `toolUseId`
 * for standalone `Agent`/`Task` subagents without reading the full file into memory.
 */
function scanClaudeParentSubagentJoins(
  sessionFile: string,
  wantedToolUseIds: ReadonlySet<string>
): Map<string, ParentToolJoinInfo> {
  const joins = new Map<string, ParentToolJoinInfo>();

  if (wantedToolUseIds.size === 0 || !existsSync(sessionFile)) {
    return joins;
  }

  let fd: number;

  try {
    fd = openSync(sessionFile, 'r');
  } catch {
    return joins;
  }

  try {
    const st = safeStat(sessionFile);

    if (!st || st.size === 0) {
      return joins;
    }

    const chunk = Buffer.allocUnsafe(Math.min(INDEX_CHUNK_BYTES, st.size));
    let pos = 0;
    let carry = '';

    const processLine = (line: string) => {
      if (!line.includes('toolu_') && !line.includes('"Agent"') && !line.includes('"Task"')) {
        let hitAny = false;

        for (const id of wantedToolUseIds) {
          if (line.includes(id)) {
            hitAny = true;
            break;
          }
        }

        if (!hitAny) {
          return;
        }
      }

      if (line.length > 4 * 1024 * 1024) {
        return;
      }

      let row: Record<string, unknown>;

      try {
        row = JSON.parse(line) as Record<string, unknown>;
      } catch {
        return;
      }

      const rowType = row.type;
      const msg =
        row.message && typeof row.message === 'object'
          ? (row.message as Record<string, unknown>)
          : null;
      const content = msg?.content;

      if (!Array.isArray(content)) {
        return;
      }

      if (rowType === 'assistant') {
        const msgId = typeof msg?.id === 'string' ? msg.id : null;
        const uuid = typeof row.uuid === 'string' ? row.uuid : null;
        const turnId = msgId ? `turn:${msgId}` : uuid ? `turn:${uuid}` : '';
        const startedAt = row.timestamp !== undefined ? toIsoTimestamp(row.timestamp) : null;

        for (const item of content) {
          if (!item || typeof item !== 'object') {
            continue;
          }

          const part = item as Record<string, unknown>;

          if (
            part.type === 'tool_use' &&
            typeof part.id === 'string' &&
            wantedToolUseIds.has(part.id)
          ) {
            const inp =
              part.input && typeof part.input === 'object'
                ? (part.input as Record<string, unknown>)
                : null;
            const prev = joins.get(part.id);

            joins.set(part.id, {
              turnId: turnId || prev?.turnId || '',
              startedAt: startedAt ?? prev?.startedAt ?? null,
              status: prev?.status ?? null,
              durationMs: prev?.durationMs ?? null,
              tokens: prev?.tokens ?? null,
              toolCalls: prev?.toolCalls ?? null,
              model: (typeof inp?.model === 'string' ? inp.model : null) ?? prev?.model ?? null,
              description:
                (typeof inp?.description === 'string' ? inp.description : null) ??
                prev?.description ??
                null,
            });
          }
        }
      } else if (rowType === 'user') {
        const tur =
          row.toolUseResult &&
          typeof row.toolUseResult === 'object' &&
          !Array.isArray(row.toolUseResult)
            ? (row.toolUseResult as Record<string, unknown>)
            : null;

        for (const item of content) {
          if (!item || typeof item !== 'object') {
            continue;
          }

          const part = item as Record<string, unknown>;

          if (
            part.type === 'tool_result' &&
            typeof part.tool_use_id === 'string' &&
            wantedToolUseIds.has(part.tool_use_id)
          ) {
            const prev = joins.get(part.tool_use_id);

            joins.set(part.tool_use_id, {
              turnId: prev?.turnId ?? '',
              startedAt: prev?.startedAt ?? null,
              status:
                part.is_error === true
                  ? 'failed'
                  : typeof tur?.status === 'string'
                    ? tur.status
                    : 'done',
              durationMs:
                typeof tur?.totalDurationMs === 'number'
                  ? tur.totalDurationMs
                  : (prev?.durationMs ?? null),
              tokens:
                typeof tur?.totalTokens === 'number' ? tur.totalTokens : (prev?.tokens ?? null),
              toolCalls:
                typeof tur?.totalToolUseCount === 'number'
                  ? tur.totalToolUseCount
                  : (prev?.toolCalls ?? null),
              model:
                (typeof tur?.resolvedModel === 'string' ? tur.resolvedModel : null) ??
                prev?.model ??
                null,
              description: prev?.description ?? null,
            });
          }
        }
      }
    };

    while (pos < st.size) {
      const toRead = Math.min(chunk.byteLength, st.size - pos);
      const n = readSync(fd, chunk, 0, toRead, pos);

      if (n <= 0) {
        break;
      }

      const text = carry + chunk.subarray(0, n).toString('utf8');
      const parts = text.split('\n');

      carry = parts.pop() ?? '';

      for (const line of parts) {
        if (line.trim()) {
          processLine(line);
        }
      }

      if (carry.length > 8 * 1024 * 1024) {
        carry = '';
      }

      pos += n;
    }

    if (carry.trim()) {
      processLine(carry);
    }
  } finally {
    closeSync(fd);
  }

  return joins;
}

function collectClaudeLineage(
  resolved: ResolvedTranscriptRef,
  nowMs: number
): { runs: LineageRun[]; agents: LineageAgent[]; truncated: boolean } {
  const sessionDir = resolved.sessionFile.replace(/\.jsonl$/, '');
  const wfDir = join(sessionDir, 'workflows');
  const wfSubRoot = join(sessionDir, 'subagents', 'workflows');
  const runIds = new Set<string>();

  for (const name of safeReaddir(wfDir)) {
    if (name.startsWith('wf_') && name.endsWith('.json')) {
      const id = name.slice(0, -'.json'.length);

      if (SAFE_WORKFLOW_RUN_RE.test(id)) {
        runIds.add(id);
      }
    }
  }

  for (const name of safeReaddir(wfSubRoot)) {
    if (SAFE_WORKFLOW_RUN_RE.test(name)) {
      const subDir = join(wfSubRoot, name);

      if (existsSync(join(subDir, 'journal.jsonl')) || safeReaddir(subDir).length > 0) {
        runIds.add(name);
      }
    }
  }

  const runs: LineageRun[] = [];

  for (const runId of runIds) {
    const wfJsonPath = join(wfDir, `${runId}.json`);
    const wfSubDir = join(wfSubRoot, runId);
    const journal = parseWorkflowJournal(join(wfSubDir, 'journal.jsonl'));
    const wfJson = existsSync(wfJsonPath)
      ? safeReadJson<Record<string, unknown>>(wfJsonPath)
      : null;

    if (wfJson) {
      runs.push(buildClaudeWorkflowRunFromSummary(runId, wfJson, wfSubDir, journal));
    } else {
      runs.push(buildLiveClaudeWorkflowRun(runId, sessionDir, wfSubDir, journal, nowMs));
    }
  }

  // Newest runs first.
  runs.sort((a, b) => (b.startedAt ?? '').localeCompare(a.startedAt ?? ''));

  // Standalone subagents under <sessionDir>/subagents/agent-*.meta.json
  const subDir = join(sessionDir, 'subagents');
  const metas: Array<{
    rawId: string;
    meta: SubagentMetaJson;
    mtimeMs: number;
    birthtimeMs: number;
  }> = [];
  const wantedToolIds = new Set<string>();

  for (const name of safeReaddir(subDir)) {
    if (!name.startsWith('agent-') || !name.endsWith('.meta.json')) {
      continue;
    }

    const rawId = name.slice('agent-'.length, -'.meta.json'.length);

    if (!SAFE_CLAUDE_AGENT_RE.test(rawId)) {
      continue;
    }

    const metaPath = join(subDir, name);
    const meta = safeReadJson<SubagentMetaJson>(metaPath);

    if (!meta || meta.inWorkflowRun) {
      continue;
    }

    const st = safeStat(metaPath);

    if (typeof meta.toolUseId === 'string' && meta.toolUseId) {
      wantedToolIds.add(meta.toolUseId);
    }

    metas.push({
      rawId,
      meta,
      mtimeMs: st?.mtimeMs ?? 0,
      birthtimeMs: st?.birthtimeMs ?? 0,
    });
  }

  const joins = scanClaudeParentSubagentJoins(resolved.sessionFile, wantedToolIds);
  const agents: LineageAgent[] = metas.map(({ rawId, meta, birthtimeMs }) => {
    const joined = meta.toolUseId ? joins.get(meta.toolUseId) : undefined;
    const txPath = join(subDir, `agent-${rawId}.jsonl`);
    const hasTranscript = existsSync(txPath);
    const status =
      joined?.status === 'failed'
        ? 'failed'
        : meta.finished === true || joined?.status === 'completed' || joined?.status === 'done'
          ? 'done'
          : 'running';

    return {
      agentId: `c.${rawId}`,
      parentAgentId:
        meta.parentAgentId && SAFE_CLAUDE_AGENT_RE.test(meta.parentAgentId)
          ? `c.${meta.parentAgentId}`
          : null,
      depth: typeof meta.spawnDepth === 'number' && meta.spawnDepth >= 1 ? meta.spawnDepth : 1,
      source: 'claude',
      kind: 'claude-agent',
      label: meta.description || joined?.description || rawId,
      agentType: meta.agentType ?? null,
      status,
      summary: null,
      model: joined?.model ?? meta.pickedEffortModel ?? meta.model ?? null,
      startedAt: joined?.startedAt ?? (birthtimeMs > 0 ? toIsoTimestamp(birthtimeMs) : null),
      durationMs: joined?.durationMs ?? null,
      toolCalls: joined?.toolCalls ?? null,
      tokens: joined?.tokens ?? null,
      turnId: joined?.turnId || null,
      hasTranscript,
    };
  });

  agents.sort((a, b) => (a.startedAt ?? '').localeCompare(b.startedAt ?? ''));

  const truncated = runs.length > MAX_LINEAGE_RUNS || agents.length > MAX_LINEAGE_AGENTS;

  return {
    runs: runs.slice(0, MAX_LINEAGE_RUNS),
    agents: agents.slice(0, MAX_LINEAGE_AGENTS),
    truncated,
  };
}

// ---------------------------------------------------------------------------
// Codex spawned threads (`state_5.sqlite` `thread_spawn_edges` JOIN `threads`)
// ---------------------------------------------------------------------------

interface CodexEdgeJoinRow {
  parent_thread_id: string;
  child_thread_id: string;
  edge_status: string | null;
  rollout_path: string | null;
  created_at_ms: number | null;
  updated_at_ms: number | null;
  title: string | null;
  name: string | null;
  preview: string | null;
  model: string | null;
  tokens_used: number | null;
  agent_nickname: string | null;
  agent_role: string | null;
}

function collectCodexLineage(
  homeDir: string,
  resolved: ResolvedTranscriptRef
): {
  agents: LineageAgent[];
  truncated: boolean;
  rolloutById: Map<string, { path: string; rootDir: string }>;
} {
  const codexDirs = resolved.rootDir
    ? [resolved.rootDir, ...discoverCodexHomeDirs(homeDir).filter((d) => d !== resolved.rootDir)]
    : discoverCodexHomeDirs(homeDir);
  const agents: LineageAgent[] = [];
  const rolloutById = new Map<string, { path: string; rootDir: string }>();
  const visited = new Set<string>([resolved.sessionId]);
  let truncated = false;

  for (const codexDir of codexDirs) {
    const dbPath = join(codexDir, 'state_5.sqlite');

    if (!existsSync(dbPath)) {
      continue;
    }

    let db: Database | null = null;

    try {
      db = new Database(dbPath, { readonly: true });
      const stmt = db.query(`
        SELECT
          e.parent_thread_id,
          e.child_thread_id,
          e.status AS edge_status,
          t.rollout_path,
          t.created_at_ms,
          t.updated_at_ms,
          t.title,
          t.name,
          t.preview,
          t.model,
          t.tokens_used,
          t.agent_nickname,
          t.agent_role
        FROM thread_spawn_edges e
        LEFT JOIN threads t ON t.id = e.child_thread_id
        WHERE e.parent_thread_id = ?
      `);

      const queue: Array<{ threadId: string; depth: number }> = [
        { threadId: resolved.sessionId, depth: 0 },
      ];

      while (queue.length > 0) {
        const cur = queue.shift()!;

        if (cur.depth >= 8) {
          continue;
        }

        const rows = stmt.all(cur.threadId) as CodexEdgeJoinRow[];

        for (const row of rows) {
          if (visited.has(row.child_thread_id)) {
            continue;
          }

          if (agents.length >= MAX_LINEAGE_AGENTS) {
            truncated = true;
            break;
          }

          visited.add(row.child_thread_id);

          const hasTranscript = Boolean(row.rollout_path && existsSync(row.rollout_path));

          if (row.rollout_path && hasTranscript) {
            rolloutById.set(row.child_thread_id, { path: row.rollout_path, rootDir: codexDir });
          }

          const startedAt =
            typeof row.created_at_ms === 'number' ? toIsoTimestamp(row.created_at_ms) : null;
          const durationMs =
            typeof row.created_at_ms === 'number' &&
            typeof row.updated_at_ms === 'number' &&
            row.updated_at_ms >= row.created_at_ms
              ? row.updated_at_ms - row.created_at_ms
              : null;
          const label =
            row.agent_nickname || row.name || row.title || row.child_thread_id.slice(0, 8);
          const rawSummary = row.preview || row.title || null;
          const status = row.edge_status === 'closed' ? 'done' : 'running';

          agents.push({
            agentId: `x.${row.child_thread_id}`,
            parentAgentId: cur.threadId === resolved.sessionId ? null : `x.${cur.threadId}`,
            depth: cur.depth + 1,
            source: 'codex',
            kind: 'codex-thread',
            label,
            agentType: row.agent_role ?? null,
            status,
            summary: rawSummary ? clipText(rawSummary) : null,
            model: row.model ?? null,
            startedAt,
            durationMs,
            toolCalls: null,
            tokens: typeof row.tokens_used === 'number' ? row.tokens_used : null,
            turnId: null,
            hasTranscript,
          });

          queue.push({ threadId: row.child_thread_id, depth: cur.depth + 1 });
        }
      }
    } catch {
      // Ignore missing table/schema in older SQLite snapshots.
    } finally {
      db?.close();
    }
  }

  return { agents, truncated, rolloutById };
}

// ---------------------------------------------------------------------------
// Antigravity subagents (`conversation_summaries.parent_conversation_id` +
// `.system_generated/subagents/*.json`) and swarms (`.system_generated/swarm/`)
// ---------------------------------------------------------------------------

interface AgyChildSummaryRow {
  conversation_id: string;
  parent_conversation_id: string | null;
  title: string | null;
  preview: string | null;
  step_count: number | null;
  status: string | null;
  agent_name: string | null;
  killed: number | null;
  last_modified_time: string | number | null;
}

interface AgySubagentFile {
  conversationId?: string;
  subagentDescriptor?: {
    typeName?: string;
    role?: string;
  };
  state?: string;
  spawnStepIndex?: number;
}

interface AgySwarmMember {
  conversation_id?: string;
  role?: string;
  desired_model?: string;
  applied_model?: string;
  model?: string;
  phase?: string;
  wake_mode?: string;
  killed?: boolean;
  parent_name?: string;
}

interface AgySwarmMembersFile {
  title?: string;
  members?: Record<string, AgySwarmMember>;
}

interface AgySwarmPlanFile {
  goal?: { title?: string; line?: string };
  tasks?: Record<string, string>;
  threads?: Array<{ id?: string; title?: string; goal?: string }>;
}

function collectAgyLineage(
  homeDir: string,
  resolved: ResolvedTranscriptRef
): {
  runs: LineageRun[];
  agents: LineageAgent[];
  truncated: boolean;
  childIds: Set<string>;
  agyRootDir: string | null;
} {
  const roots = resolved.rootDir
    ? [resolved.rootDir, ...discoverAntigravityRoots(homeDir).filter((r) => r !== resolved.rootDir)]
    : discoverAntigravityRoots(homeDir);
  const rootDir = roots[0] ?? null;
  const runs: LineageRun[] = [];
  const agents: LineageAgent[] = [];
  const childIds = new Set<string>();
  let truncated = false;

  if (!rootDir) {
    return { runs, agents, truncated, childIds, agyRootDir: null };
  }

  const brainDir = join(rootDir, 'brain', resolved.sessionId);
  const subagentMeta = new Map<string, AgySubagentFile>();
  const subagentsDir = join(brainDir, '.system_generated', 'subagents');

  for (const name of safeReaddir(subagentsDir)) {
    if (!name.endsWith('.json')) {
      continue;
    }

    const parsed = safeReadJson<AgySubagentFile>(join(subagentsDir, name));
    const cid = parsed?.conversationId ?? name.slice(0, -'.json'.length);

    if (cid && parsed) {
      subagentMeta.set(cid, parsed);
    }
  }

  // 1. Native Swarm (`.system_generated/swarm/`)
  const swarmDir = join(brainDir, '.system_generated', 'swarm');
  const swarmMemberConvIds = new Set<string>();

  if (existsSync(swarmDir)) {
    const swarmJson = safeReadJson<{ swarm_id?: string; created_at?: string }>(
      join(swarmDir, 'swarm.json')
    );
    const membersJson = safeReadJson<AgySwarmMembersFile>(join(swarmDir, 'members.json'));
    const planJson = safeReadJson<AgySwarmPlanFile>(join(swarmDir, 'plan.json'));
    const boardPath = join(swarmDir, 'board.jsonl');
    const lastPostByMember = new Map<string, { text: string; isDone: boolean }>();

    if (existsSync(boardPath)) {
      try {
        for (const line of readFileSync(boardPath, 'utf8').split('\n')) {
          if (!line.trim()) {
            continue;
          }

          try {
            const msg = JSON.parse(line) as { agent?: string; text?: string; kind?: string };

            if (msg.agent && typeof msg.text === 'string' && msg.kind !== 'brief') {
              const isDone = /\[done\]/i.test(msg.text);

              lastPostByMember.set(msg.agent, { text: msg.text, isDone });
            }
          } catch {
            // Skip bad board row.
          }
        }
      } catch {
        // Ignore unreadable board.
      }
    }

    if (membersJson?.members && typeof membersJson.members === 'object') {
      const stagesByPhase = new Map<string, LineageStage[]>();
      const memberEntries = Object.entries(membersJson.members);
      let anyWorking = false;
      let anyKilled = false;
      let allDone = true;

      for (const [memberName, member] of memberEntries) {
        if (member.role === 'coordinator') {
          continue;
        }

        const convId = member.conversation_id ?? '';

        if (convId) {
          swarmMemberConvIds.add(convId);
          childIds.add(convId);
        }

        const post = lastPostByMember.get(memberName);
        let st = 'queued';

        if (post?.isDone) {
          // Swarm workers cleaned up after posting `[done]` are completed, not killed mid-flight.
          st = 'done';
        } else if (member.killed) {
          st = 'killed';
          anyKilled = true;
          allDone = false;
        } else if (member.wake_mode === 'working') {
          st = 'running';
          anyWorking = true;
          allDone = false;
        } else {
          st = 'queued';
          allDone = false;
        }

        const txPath = convId
          ? join(rootDir, 'brain', convId, '.system_generated', 'logs', 'transcript.jsonl')
          : '';
        const hasTranscript = Boolean(convId && existsSync(txPath));
        const rawPhase = typeof member.phase === 'string' ? member.phase.trim() : '';
        const phaseTitle =
          post?.isDone && (!rawPhase || rawPhase.toUpperCase() === 'KILLED')
            ? 'Completed'
            : rawPhase || 'Workers';
        const bucket = stagesByPhase.get(phaseTitle) ?? [];

        bucket.push({
          agentId: convId ? `g.${convId}` : `g.${memberName}`,
          label: memberName,
          status: st,
          verdict: post?.isDone ? 'done' : null,
          summary: post?.text
            ? clipText(post.text)
            : planJson?.tasks?.[memberName]
              ? clipText(planJson.tasks[memberName]!)
              : null,
          model: member.applied_model ?? member.model ?? member.desired_model ?? null,
          startedAt: null,
          durationMs: null,
          toolCalls: null,
          tokens: null,
          hasTranscript,
        });
        stagesByPhase.set(phaseTitle, bucket);
      }

      const workerCount = [...stagesByPhase.values()].reduce((acc, s) => acc + s.length, 0);
      const runStatus = anyWorking
        ? 'running'
        : workerCount > 0 && allDone
          ? 'completed'
          : anyKilled
            ? 'killed'
            : 'running';
      const phases: LineagePhase[] = [...stagesByPhase.entries()].map(([title, stages], idx) => {
        const agg = summarizePhaseStatus(stages, runStatus);

        return {
          index: idx + 1,
          title,
          detail: null,
          done: agg.done,
          total: agg.total,
          status: agg.status,
          stages,
        };
      });

      runs.push({
        runId: swarmJson?.swarm_id ?? `swarm-${resolved.sessionId.slice(0, 8)}`,
        kind: 'agy-swarm',
        name: membersJson.title || planJson?.goal?.title || 'Antigravity Swarm',
        summary: planJson?.goal?.line ? clipText(planJson.goal.line) : null,
        status: runStatus,
        startedAt: swarmJson?.created_at ? toIsoTimestamp(swarmJson.created_at) : null,
        durationMs: null,
        agentCount: workerCount,
        totalTokens: null,
        totalToolCalls: null,
        phases,
      });
    }
  }

  // 2. Descendant conversations via `conversation_summaries.parent_conversation_id`
  const dbPath = join(rootDir, 'conversation_summaries.db');
  const visited = new Set<string>([resolved.sessionId]);

  if (existsSync(dbPath)) {
    let db: Database | null = null;

    try {
      db = new Database(dbPath, { readonly: true });
      const stmt = db.query(`
        SELECT
          conversation_id,
          parent_conversation_id,
          title,
          preview,
          step_count,
          status,
          agent_name,
          killed,
          last_modified_time
        FROM conversation_summaries
        WHERE parent_conversation_id = ?
      `);
      const queue: Array<{ convId: string; depth: number }> = [
        { convId: resolved.sessionId, depth: 0 },
      ];

      while (queue.length > 0) {
        const cur = queue.shift()!;

        if (cur.depth >= 8) {
          continue;
        }

        const rows = stmt.all(cur.convId) as AgyChildSummaryRow[];

        for (const row of rows) {
          if (visited.has(row.conversation_id)) {
            continue;
          }

          if (agents.length >= MAX_LINEAGE_AGENTS) {
            truncated = true;
            break;
          }

          visited.add(row.conversation_id);
          childIds.add(row.conversation_id);

          const meta = subagentMeta.get(row.conversation_id);
          const txPath = join(
            rootDir,
            'brain',
            row.conversation_id,
            '.system_generated',
            'logs',
            'transcript.jsonl'
          );
          const isKilled = row.killed === 1 || meta?.state === 'SUBAGENT_STATE_KILLED';
          const isRunning = row.status === 'CASCADE_RUN_STATUS_RUNNING';

          agents.push({
            agentId: `g.${row.conversation_id}`,
            parentAgentId: cur.convId === resolved.sessionId ? null : `g.${cur.convId}`,
            depth: cur.depth + 1,
            source: 'agy',
            kind: 'agy-subagent',
            label:
              meta?.subagentDescriptor?.role ||
              row.agent_name ||
              row.title ||
              row.conversation_id.slice(0, 8),
            agentType: meta?.subagentDescriptor?.typeName ?? null,
            status: isKilled ? 'killed' : isRunning ? 'running' : 'done',
            summary: row.preview ? clipText(row.preview) : row.title ? clipText(row.title) : null,
            model: null,
            startedAt:
              row.last_modified_time !== null && row.last_modified_time !== undefined
                ? toIsoTimestamp(row.last_modified_time)
                : null,
            durationMs: null,
            toolCalls: typeof row.step_count === 'number' ? row.step_count : null,
            tokens: null,
            turnId:
              typeof meta?.spawnStepIndex === 'number' ? `turn:agy-${meta.spawnStepIndex}` : null,
            hasTranscript: existsSync(txPath),
          });

          queue.push({ convId: row.conversation_id, depth: cur.depth + 1 });
        }
      }
    } catch {
      // Ignore unreadable/older summaries DB.
    } finally {
      db?.close();
    }
  }

  // Include any subagents/*.json not present in SQLite yet.
  for (const [cid, meta] of subagentMeta.entries()) {
    if (visited.has(cid)) {
      continue;
    }

    if (agents.length >= MAX_LINEAGE_AGENTS) {
      truncated = true;
      break;
    }

    visited.add(cid);
    childIds.add(cid);
    const txPath = join(rootDir, 'brain', cid, '.system_generated', 'logs', 'transcript.jsonl');

    agents.push({
      agentId: `g.${cid}`,
      parentAgentId: null,
      depth: 1,
      source: 'agy',
      kind: 'agy-subagent',
      label: meta.subagentDescriptor?.role || cid.slice(0, 8),
      agentType: meta.subagentDescriptor?.typeName ?? null,
      status: meta.state === 'SUBAGENT_STATE_KILLED' ? 'killed' : 'running',
      summary: null,
      model: null,
      startedAt: null,
      durationMs: null,
      toolCalls: null,
      tokens: null,
      turnId: typeof meta.spawnStepIndex === 'number' ? `turn:agy-${meta.spawnStepIndex}` : null,
      hasTranscript: existsSync(txPath),
    });
  }

  return { runs, agents, truncated, childIds, agyRootDir: rootDir };
}

// ---------------------------------------------------------------------------
// Fast mtime/size ETag for `lineage_update` invalidations
// ---------------------------------------------------------------------------

export function computeLineageEtag(
  blockId: string,
  homeDir: string,
  resolved: ResolvedTranscriptRef | null,
  stateDir?: string
): string {
  const hash = createHash('sha256');

  const feedStat = (label: string, path: string) => {
    const st = safeStat(path);

    if (st) {
      hash.update(`${label}:${st.size}:${Math.trunc(st.mtimeMs)}\n`, 'utf8');
    }
  };

  hash.update(`block:${blockId}\n`, 'utf8');

  if (stateDir) {
    feedStat('epochs', join(stateDir, 'lineage-epochs.json'));
  }

  if (!resolved) {
    hash.update('root:none\n', 'utf8');

    return hash.digest('hex').slice(0, 16);
  }

  hash.update(`root:${resolved.source}:${resolved.sessionId}\n`, 'utf8');
  feedStat('rootFile', resolved.sessionFile);

  if (resolved.source === 'claude') {
    const sessionDir = resolved.sessionFile.replace(/\.jsonl$/, '');

    feedStat('title', join(sessionDir, 'custom-title.json'));

    const wfDir = join(sessionDir, 'workflows');

    for (const name of safeReaddir(wfDir).sort()) {
      if (name.startsWith('wf_') && name.endsWith('.json')) {
        feedStat(`wf/${name}`, join(wfDir, name));
      }
    }

    const wfSubRoot = join(sessionDir, 'subagents', 'workflows');

    for (const runId of safeReaddir(wfSubRoot).sort()) {
      if (runId.startsWith('wf_')) {
        const dir = join(wfSubRoot, runId);

        feedStat(`j/${runId}`, join(dir, 'journal.jsonl'));

        for (const f of safeReaddir(dir).sort()) {
          if (f.endsWith('.meta.json')) {
            feedStat(`wm/${runId}/${f}`, join(dir, f));
          }
        }
      }
    }

    const subDir = join(sessionDir, 'subagents');

    for (const name of safeReaddir(subDir).sort()) {
      if (name.endsWith('.meta.json')) {
        feedStat(`sm/${name}`, join(subDir, name));
      }
    }
  } else if (resolved.source === 'codex') {
    const dirs = resolved.rootDir ? [resolved.rootDir] : discoverCodexHomeDirs(homeDir);

    for (const d of dirs) {
      feedStat(`codex-db/${d}`, join(d, 'state_5.sqlite'));
      feedStat(`codex-wal/${d}`, join(d, 'state_5.sqlite-wal'));
    }
  } else if (resolved.source === 'agy') {
    const rootDir = resolved.rootDir ?? discoverAntigravityRoots(homeDir)[0];

    if (rootDir) {
      feedStat('agy-db', join(rootDir, 'conversation_summaries.db'));
      feedStat('agy-wal', join(rootDir, 'conversation_summaries.db-wal'));
      const brainDir = join(rootDir, 'brain', resolved.sessionId);

      for (const f of safeReaddir(join(brainDir, '.system_generated', 'subagents')).sort()) {
        feedStat(`agy-sub/${f}`, join(brainDir, '.system_generated', 'subagents', f));
      }

      for (const f of ['swarm.json', 'members.json', 'plan.json', 'board.jsonl']) {
        feedStat(`agy-sw/${f}`, join(brainDir, '.system_generated', 'swarm', f));
      }
    }
  }

  return hash.digest('hex').slice(0, 16);
}

// ---------------------------------------------------------------------------
// Public Lineage builder & strict opaque `agentId` transcript resolver
// ---------------------------------------------------------------------------

export function buildLineageResponse(opts: BuildLineageOptions): LineageResponse {
  const nowMs = opts.now?.() ?? Date.now();
  const generatedAt = new Date(nowMs).toISOString();
  const resolved = opts.resolved;

  const root: LineageRoot | null = resolved
    ? {
        source: resolved.source,
        sessionId: resolved.sessionId,
        title: resolved.title ?? null,
        cwd: resolved.cwd ?? null,
        model: resolved.model ?? null,
        startedAt: resolved.startedAt ?? null,
        profile: resolved.profilePath,
      }
    : null;

  const previousAgents =
    opts.recordEpoch === false
      ? readBlockEpochs(opts.stateDir, opts.blockId)
      : recordSessionEpoch(opts.stateDir, opts.blockId, root, nowMs);

  let runs: LineageRun[] = [];
  let agents: LineageAgent[] = [];
  let truncated = false;

  if (resolved) {
    if (resolved.source === 'claude') {
      const res = collectClaudeLineage(resolved, nowMs);

      runs = res.runs;
      agents = res.agents;
      truncated = res.truncated;
    } else if (resolved.source === 'codex') {
      const res = collectCodexLineage(opts.homeDir, resolved);

      agents = res.agents;
      truncated = res.truncated;
    } else if (resolved.source === 'agy') {
      const res = collectAgyLineage(opts.homeDir, resolved);

      runs = res.runs;
      agents = res.agents;
      truncated = res.truncated;
    }
  }

  const etag = computeLineageEtag(opts.blockId, opts.homeDir, resolved, opts.stateDir);

  return {
    ok: true,
    protocolVersion: PROTOCOL_VERSION,
    blockId: opts.blockId,
    etag,
    generatedAt,
    host: { name: opts.hostName },
    root,
    runs,
    agents,
    previousAgents,
    truncated,
  };
}

function verifyContainedFile(candidate: string, rootDir: string): string | null {
  if (!existsSync(candidate) || !existsSync(rootDir)) {
    return null;
  }

  try {
    const candReal = realpathSync(candidate);
    const rootReal = realpathSync(rootDir);

    if (!isPathInsideRoot(candReal, rootReal)) {
      return null;
    }

    return statSync(candReal).isFile() ? candReal : null;
  } catch {
    return null;
  }
}

/**
 * Validates an opaque `agentId` (`c.`, `cw.`, `x.`, `g.`) against `AGENT_ID_RE` and resolves
 * its transcript path ONLY beneath the block's resolved transcript roots.
 * Throws `400 invalid_request` for malformed/traversal tokens, or returns `null` if not found.
 */
export function resolveLineageAgentTranscript(
  homeDir: string,
  root: ResolvedTranscriptRef | null,
  agentId: string
): ResolvedTranscriptRef | null {
  if (!isValidAgentId(agentId)) {
    throw new LensError('invalid_request', 'Invalid agentId token.');
  }

  if (!root) {
    return null;
  }

  if (agentId.startsWith('c.')) {
    if (root.source !== 'claude') {
      return null;
    }

    const rawId = agentId.slice(2);

    if (!SAFE_CLAUDE_AGENT_RE.test(rawId)) {
      throw new LensError('invalid_request', 'Invalid Claude agentId token.');
    }

    const sessionDir = root.sessionFile.replace(/\.jsonl$/, '');
    const subRoot = join(sessionDir, 'subagents');
    const verified = verifyContainedFile(join(subRoot, `agent-${rawId}.jsonl`), subRoot);

    if (!verified) {
      return null;
    }

    return {
      source: 'claude',
      profilePath: root.profilePath,
      sessionFile: verified,
      displayFile: formatDisplayPath(verified, homeDir),
      sessionId: rawId,
      rootDir: root.rootDir,
    };
  }

  if (agentId.startsWith('cw.')) {
    if (root.source !== 'claude') {
      return null;
    }

    const rest = agentId.slice(3);
    const dot = rest.indexOf('.');

    if (dot === -1 || rest.indexOf('.', dot + 1) !== -1) {
      throw new LensError('invalid_request', 'Invalid Claude workflow stage agentId token.');
    }

    const runId = rest.slice(0, dot);
    const rawId = rest.slice(dot + 1);

    if (!SAFE_WORKFLOW_RUN_RE.test(runId) || !SAFE_CLAUDE_AGENT_RE.test(rawId)) {
      throw new LensError('invalid_request', 'Invalid Claude workflow stage agentId token.');
    }

    const sessionDir = root.sessionFile.replace(/\.jsonl$/, '');
    const wfRoot = join(sessionDir, 'subagents', 'workflows');
    const verified = verifyContainedFile(join(wfRoot, runId, `agent-${rawId}.jsonl`), wfRoot);

    if (!verified) {
      return null;
    }

    return {
      source: 'claude',
      profilePath: root.profilePath,
      sessionFile: verified,
      displayFile: formatDisplayPath(verified, homeDir),
      sessionId: rawId,
      rootDir: root.rootDir,
    };
  }

  if (agentId.startsWith('x.')) {
    if (root.source !== 'codex') {
      return null;
    }

    const threadId = agentId.slice(2);

    if (!SAFE_UUID_RE.test(threadId) && !SAFE_CLAUDE_AGENT_RE.test(threadId)) {
      throw new LensError('invalid_request', 'Invalid Codex thread agentId token.');
    }

    const codex = collectCodexLineage(homeDir, root);
    const hit = codex.rolloutById.get(threadId);

    if (!hit) {
      return null;
    }

    const verified = verifyContainedFile(hit.path, hit.rootDir);

    if (!verified) {
      return null;
    }

    return {
      source: 'codex',
      profilePath: formatDisplayPath(hit.rootDir, homeDir),
      sessionFile: verified,
      displayFile: formatDisplayPath(verified, homeDir),
      sessionId: threadId,
      rootDir: hit.rootDir,
    };
  }

  if (agentId.startsWith('g.')) {
    if (root.source !== 'agy') {
      return null;
    }

    const convId = agentId.slice(2);

    if (!SAFE_UUID_RE.test(convId) && !SAFE_CLAUDE_AGENT_RE.test(convId)) {
      throw new LensError('invalid_request', 'Invalid Antigravity agentId token.');
    }

    const agy = collectAgyLineage(homeDir, root);

    if (!agy.agyRootDir || !agy.childIds.has(convId)) {
      return null;
    }

    const brainRoot = join(agy.agyRootDir, 'brain');
    const candidate = join(brainRoot, convId, '.system_generated', 'logs', 'transcript.jsonl');
    const verified = verifyContainedFile(candidate, brainRoot);

    if (!verified) {
      return null;
    }

    return {
      source: 'agy',
      profilePath: formatDisplayPath(agy.agyRootDir, homeDir),
      sessionFile: verified,
      displayFile: formatDisplayPath(verified, homeDir),
      sessionId: convId,
      rootDir: agy.agyRootDir,
    };
  }

  throw new LensError('invalid_request', 'Unsupported agentId namespace.');
}
