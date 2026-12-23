// HTTP lens router for additive rex-bridge.v1 endpoints (spec §5.1–§5.5):
//   - GET /api/blocks/:blockId/lineage
//   - GET /api/blocks/:blockId/lineage/:agentId/transcript?before=&limit=1..100
//   - GET /api/blocks/:blockId/media/:mediaId
//   - GET /api/blocks/:blockId/commands?before=&limit=1..200&agentId=
//   - GET /api/blocks/:blockId/diff?mode=working|branch&base=<ref>&path=<rel>
// Designed for a ~10-line mount inside server.ts via `createLensRouter(deps)`.

import { existsSync, readFileSync, statSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { BridgeError, PROTOCOL_VERSION } from './types.ts';
import type {
  BlockContext,
  BlockContextProvider,
  CommandRecord,
  CommandsResponse,
  DiffMode,
  ExtendedDiffResponse,
  ExtendedTranscriptPage,
  ImageAttachment,
  LineageResponse,
} from './types-lens.ts';
import { isValidAgentId, LensError } from './types-lens.ts';
import {
  computeDiffStats,
  enrichDiffFile,
  GitCache,
  validateBaseRef,
  validateRepoRelativePath,
} from './git.ts';
import { MediaService } from './media.ts';
import { TranscriptIndexRegistry } from './transcript-index.ts';
import { paginateTurns, readTranscriptPage } from './transcripts.ts';
import {
  buildLineageResponse,
  computeLineageEtag,
  resolveLineageAgentTranscript,
} from './lineage.ts';
import {
  DEFAULT_COMMANDS_LIMIT,
  extractCommandsResponse,
  MAX_COMMANDS_LIMIT,
  paginateCommands,
} from './commands.ts';

export type { BlockContext, BlockContextProvider };

export interface LensRouteDeps {
  blocks: BlockContextProvider;
  homeDir: string;
  stateDir?: string;
  git?: GitCache;
  media?: MediaService;
  indexes?: TranscriptIndexRegistry;
  fixturesDir?: string;
  extraAllowedMediaRoots?: readonly string[];
  now?: () => number;
}

export interface LensRouter {
  readonly media: MediaService;
  readonly indexes: TranscriptIndexRegistry;
  readonly git: GitCache;
  handleRequest(request: Request, url: URL): Promise<Response | null>;
  getLineageEtag(blockId: string): Promise<string | null>;
  getBlockTranscript(
    blockId: string,
    opts?: { before?: string | null; limit?: number; agentId?: string | null }
  ): Promise<ExtendedTranscriptPage>;
  getDemoSampleImageAttachment(blockId: string, label?: string): ImageAttachment | null;
}

interface DemoLineageFixture {
  protocolVersion: string;
  byBlockId: Record<string, LineageResponse>;
  stageTranscripts?: Record<string, ExtendedTranscriptPage>;
}

interface DemoCommandsFixture {
  protocolVersion: string;
  byBlockId: Record<
    string,
    {
      source: string;
      commands: CommandRecord[];
    }
  >;
}

const DEFAULT_FIXTURES_DIR = resolve(
  dirname(fileURLToPath(import.meta.url)),
  '../../shared/fixtures'
);

function jsonOk(payload: unknown, extraHeaders?: Record<string, string>): Response {
  return Response.json(payload, {
    status: 200,
    headers: {
      'cache-control': 'no-store',
      ...extraHeaders,
    },
  });
}

function decodeSegment(raw: string): string {
  try {
    return decodeURIComponent(raw);
  } catch {
    throw new LensError('invalid_request', 'Malformed percent-encoding in URL path.');
  }
}

function parseIntParam(url: URL, name: string, fallback: number, min: number, max: number): number {
  const raw = url.searchParams.get(name);

  if (raw === null || raw === '') {
    return fallback;
  }

  const value = Number(raw);

  if (!Number.isInteger(value) || value < min || value > max) {
    throw new LensError('invalid_request', `${name} must be an integer between ${min} and ${max}.`);
  }

  return value;
}

function safeReadFixture<T>(path: string): T | null {
  if (!existsSync(path)) {
    return null;
  }

  try {
    return JSON.parse(readFileSync(path, 'utf8')) as T;
  } catch {
    return null;
  }
}

function errorToResponse(err: unknown): Response {
  if (err instanceof LensError) {
    return err.toResponse();
  }

  if (err instanceof BridgeError) {
    return err.toResponse();
  }

  return new LensError('internal_error', 'Unexpected lens handler error.').toResponse();
}

export function createLensRouter(deps: LensRouteDeps): LensRouter {
  const fixturesDir = deps.fixturesDir ?? DEFAULT_FIXTURES_DIR;
  const extraRoots = [...(deps.extraAllowedMediaRoots ?? [])];

  if (deps.blocks.isDemoMode() && existsSync(fixturesDir)) {
    extraRoots.push(fixturesDir);
  }

  const media =
    deps.media ??
    new MediaService({
      homeDir: deps.homeDir,
      stateDir: deps.stateDir,
      extraAllowedRoots: extraRoots,
    });
  const indexes = deps.indexes ?? new TranscriptIndexRegistry();
  const git = deps.git ?? new GitCache();
  const now = deps.now ?? (() => Date.now());

  let demoLineageCache: DemoLineageFixture | null | undefined;
  let demoCommandsCache: DemoCommandsFixture | null | undefined;

  const getDemoLineage = (): DemoLineageFixture | null => {
    if (demoLineageCache === undefined) {
      demoLineageCache = safeReadFixture<DemoLineageFixture>(
        join(fixturesDir, 'demo-lineage.json')
      );
    }

    return demoLineageCache;
  };

  const getDemoCommands = (): DemoCommandsFixture | null => {
    if (demoCommandsCache === undefined) {
      demoCommandsCache = safeReadFixture<DemoCommandsFixture>(
        join(fixturesDir, 'demo-commands.json')
      );
    }

    return demoCommandsCache;
  };

  const getDemoSampleImageAttachment = (
    blockId: string,
    label = 'verify-flows-frame.png'
  ): ImageAttachment | null => {
    const samplePath = join(fixturesDir, 'demo-image-sample.png');

    if (!existsSync(samplePath)) {
      return null;
    }

    let size = 0;

    try {
      size = statSync(samplePath).size;
    } catch {
      return null;
    }

    const mediaId = media.mintMediaId(blockId, 3, samplePath, 0, size, 0);

    if (!mediaId) {
      return null;
    }

    return {
      mediaId,
      url: media.buildMediaUrl(blockId, mediaId),
      mimeType: 'image/png',
      byteSize: size,
      width: 160,
      height: 100,
      label,
      origin: 'tool',
      toolCallId: 'tool:demo-screenshot',
    };
  };

  const requireBlock = async (blockId: string): Promise<BlockContext> => {
    const ctx = await deps.blocks.getBlockContext(blockId);

    if (!ctx) {
      throw new LensError('not_found', `Block not found: ${blockId}`);
    }

    return ctx;
  };

  const getBlockTranscript = async (
    blockId: string,
    opts?: { before?: string | null; limit?: number; agentId?: string | null }
  ): Promise<ExtendedTranscriptPage> => {
    const ctx = await requireBlock(blockId);
    const limit = opts?.limit ?? 40;
    const before = opts?.before ?? null;
    const agentId = opts?.agentId ?? null;

    if (agentId !== null) {
      if (!isValidAgentId(agentId)) {
        throw new LensError('invalid_request', 'Invalid agentId token.');
      }

      if (deps.blocks.isDemoMode()) {
        const fixture = getDemoLineage();
        const preset = fixture?.stageTranscripts?.[agentId];
        const sampleImg = getDemoSampleImageAttachment(blockId);

        if (preset) {
          const clonedTurns = preset.turns.map((turn, idx) => {
            if (idx === preset.turns.length - 1 && sampleImg && !turn.images?.length) {
              return { ...turn, blockId, images: [sampleImg] };
            }

            return { ...turn, blockId };
          });
          const paged = paginateTurns(clonedTurns, before, limit);

          return {
            ...preset,
            ok: true,
            protocolVersion: PROTOCOL_VERSION,
            blockId,
            agentId,
            ...paged,
          };
        }

        // Check if agentId exists inside this block's demo lineage runs/agents.
        const blockLin = fixture?.byBlockId?.[blockId];
        const knownStage = blockLin?.runs
          .flatMap((r) => r.phases)
          .flatMap((p) => p.stages)
          .find((s) => s.agentId === agentId);
        const knownAgent = blockLin?.agents.find((a) => a.agentId === agentId);

        if (!knownStage && !knownAgent) {
          throw new LensError('not_found', `Stage transcript not found for ${agentId}.`);
        }

        const label = knownStage?.label ?? knownAgent?.label ?? agentId;
        const summary = knownStage?.summary ?? knownAgent?.summary ?? `Completed stage ${label}.`;
        const model = knownStage?.model ?? knownAgent?.model ?? 'claude-mythos-5-2';
        const turns: ExtendedTranscriptPage['turns'] = [
          {
            turnId: `turn:${agentId}-1`,
            blockId,
            role: 'user',
            text: `Execute stage \`${label}\` and return a structured verdict.`,
            timestamp: knownStage?.startedAt ?? knownAgent?.startedAt ?? '2026-12-08T02:50:00.000Z',
            streaming: false,
            model: null,
            tools: [],
            durationMs: null,
          },
          {
            turnId: `turn:${agentId}-2`,
            blockId,
            role: 'assistant',
            text: summary,
            timestamp: '2026-12-08T02:54:00.000Z',
            streaming: false,
            model,
            tools: sampleImg
              ? [
                  {
                    toolId: 'tool:demo-screenshot',
                    name: 'Read',
                    summary: 'verify-flows-frame.png',
                    status: 'ok',
                    outputPreview: 'Captured 160x100 PNG verification frame.',
                    images: [sampleImg],
                  },
                ]
              : [],
            durationMs: knownStage?.durationMs ?? knownAgent?.durationMs ?? null,
          },
        ];
        const paged = paginateTurns(turns, before, limit);

        return {
          ok: true,
          protocolVersion: PROTOCOL_VERSION,
          blockId,
          agentId,
          source: 'demo',
          profilePath: '~/.claude',
          sessionFile: null,
          ...paged,
        };
      }

      const childResolved = resolveLineageAgentTranscript(deps.homeDir, ctx.transcript, agentId);

      if (!childResolved) {
        throw new LensError('not_found', `Stage transcript not found for ${agentId}.`);
      }

      const page = readTranscriptPage(blockId, childResolved, {
        before,
        limit,
        mediaService: media,
        indexes,
      });

      return {
        ...page,
        protocolVersion: PROTOCOL_VERSION,
        agentId,
      };
    }

    const page = readTranscriptPage(blockId, ctx.transcript, {
      before,
      limit,
      mediaService: media,
      indexes,
    });

    return {
      ...page,
      protocolVersion: PROTOCOL_VERSION,
    };
  };

  const getLineageEtag = async (blockId: string): Promise<string | null> => {
    const ctx = await deps.blocks.getBlockContext(blockId);

    if (!ctx) {
      return null;
    }

    if (deps.blocks.isDemoMode()) {
      const fixture = getDemoLineage()?.byBlockId?.[blockId];

      return fixture?.etag ?? 'demo-empty';
    }

    return computeLineageEtag(blockId, deps.homeDir, ctx.transcript, deps.stateDir);
  };

  const handleLineage = async (request: Request, blockId: string): Promise<Response> => {
    const ctx = await requireBlock(blockId);

    if (deps.blocks.isDemoMode()) {
      const fixture = getDemoLineage()?.byBlockId?.[blockId];
      const payload: LineageResponse = fixture
        ? {
            ...fixture,
            ok: true,
            protocolVersion: PROTOCOL_VERSION,
            blockId,
            host: { name: deps.blocks.getHostName() },
          }
        : {
            ok: true,
            protocolVersion: PROTOCOL_VERSION,
            blockId,
            etag: 'demo-empty',
            generatedAt: new Date(now()).toISOString(),
            host: { name: deps.blocks.getHostName() },
            root: null,
            runs: [],
            agents: [],
            previousAgents: [],
            truncated: false,
          };

      const inm = request.headers.get('if-none-match')?.replace(/^W\//, '').replace(/^"|"$/g, '');

      if (inm && inm === payload.etag) {
        return new Response(null, { status: 304, headers: { ETag: `"${payload.etag}"` } });
      }

      return jsonOk(payload, { ETag: `"${payload.etag}"` });
    }

    const etag = computeLineageEtag(blockId, deps.homeDir, ctx.transcript, deps.stateDir);
    const inm = request.headers.get('if-none-match')?.replace(/^W\//, '').replace(/^"|"$/g, '');

    if (inm && inm === etag) {
      return new Response(null, { status: 304, headers: { ETag: `"${etag}"` } });
    }

    const payload = buildLineageResponse({
      blockId,
      hostName: deps.blocks.getHostName(),
      homeDir: deps.homeDir,
      stateDir: deps.stateDir,
      resolved: ctx.transcript,
      now,
    });

    return jsonOk(payload, { ETag: `"${payload.etag}"` });
  };

  const handleCommands = async (url: URL, blockId: string): Promise<Response> => {
    const ctx = await requireBlock(blockId);
    const before = url.searchParams.get('before');
    const limit = parseIntParam(url, 'limit', DEFAULT_COMMANDS_LIMIT, 1, MAX_COMMANDS_LIMIT);
    const agentIdRaw = url.searchParams.get('agentId');
    const agentId = agentIdRaw && agentIdRaw.length > 0 ? agentIdRaw : null;

    if (agentId !== null && !isValidAgentId(agentId)) {
      throw new LensError('invalid_request', 'Invalid agentId token.');
    }

    if (deps.blocks.isDemoMode()) {
      const fixture = getDemoCommands()?.byBlockId?.[blockId];
      const all = (fixture?.commands ?? []).filter((c) =>
        agentId === null ? true : c.agentId === agentId
      );
      const paged = paginateCommands(all, before, limit);
      const response: CommandsResponse = {
        ok: true,
        protocolVersion: PROTOCOL_VERSION,
        blockId,
        source: fixture?.source ?? 'none',
        commands: paged.commands,
        hasMore: paged.hasMore,
        nextBefore: paged.nextBefore,
      };

      return jsonOk(response);
    }

    const targetTranscript = agentId
      ? resolveLineageAgentTranscript(deps.homeDir, ctx.transcript, agentId)
      : ctx.transcript;

    if (agentId && !targetTranscript) {
      throw new LensError('not_found', `Agent transcript not found for ${agentId}.`);
    }

    const response = extractCommandsResponse({
      blockId,
      resolved: targetTranscript,
      agentId,
      before,
      limit,
      mediaService: media,
    });

    return jsonOk(response);
  };

  const handleDiff = async (url: URL, blockId: string): Promise<Response> => {
    const modeRaw = url.searchParams.get('mode');
    const baseRaw = url.searchParams.get('base');
    const pathRaw = url.searchParams.get('path');

    let mode: DiffMode = 'working';

    if (modeRaw !== null && modeRaw !== '') {
      if (modeRaw !== 'working' && modeRaw !== 'branch') {
        throw new LensError('invalid_request', 'mode must be "working" or "branch".');
      }

      mode = modeRaw;
    }

    // Validate before touching disk or demo fixtures so invalid refs/paths always return 400.
    const base = baseRaw !== null && baseRaw !== '' ? validateBaseRef(baseRaw) : null;
    const relPath = pathRaw !== null && pathRaw !== '' ? validateRepoRelativePath(pathRaw) : null;

    const ctx = await requireBlock(blockId);

    if (deps.blocks.isDemoMode() && deps.blocks.getDemoDiff) {
      const raw = await deps.blocks.getDemoDiff(blockId);

      if (!raw) {
        return jsonOk({
          ok: true,
          blockId,
          git: null,
          truncated: false,
          files: [],
        } satisfies ExtendedDiffResponse);
      }

      const filtered = relPath ? raw.files.filter((f) => f.path === relPath) : raw.files;
      const files = filtered.map((f) => enrichDiffFile(f, null));
      const branch = raw.git?.branch ?? 'main';
      const baseRefName = base ?? (mode === 'branch' ? 'origin/main' : 'HEAD');
      const payload: ExtendedDiffResponse = {
        ok: true,
        blockId,
        git: raw.git,
        truncated: raw.truncated,
        files,
        mode,
        base: raw.git
          ? {
              ref: baseRefName,
              sha: '534f37e000000000000000000000000000000000',
              mergeBaseSha: '534f37e000000000000000000000000000000000',
            }
          : null,
        head: { branch, sha: raw.git ? '7a1b2c3d00000000000000000000000000000000' : null },
        bases: raw.git ? ['origin/main', 'main'] : [],
        stats: computeDiffStats(files),
      };

      return jsonOk(payload);
    }

    const result = await git.getDiff(ctx.cwd, { mode, base, path: relPath });
    const payload: ExtendedDiffResponse = {
      ok: true,
      blockId,
      git: result.git,
      truncated: result.truncated,
      files: result.files,
      ...(result.mode ? { mode: result.mode } : {}),
      ...(result.base !== undefined ? { base: result.base } : {}),
      ...(result.head ? { head: result.head } : {}),
      ...(result.bases ? { bases: result.bases } : {}),
      ...(result.stats ? { stats: result.stats } : {}),
    };

    return jsonOk(payload);
  };

  const handleRequest = async (request: Request, url: URL): Promise<Response | null> => {
    if (request.method !== 'GET') {
      return null;
    }

    const pathname = url.pathname;

    // 1. GET /api/blocks/:blockId/lineage/:agentId/transcript
    const stageTxMatch = /^\/api\/blocks\/([^/]+)\/lineage\/(.+)\/transcript$/.exec(pathname);

    if (stageTxMatch) {
      try {
        const blockId = decodeSegment(stageTxMatch[1]!);
        const agentId = decodeSegment(stageTxMatch[2]!);
        const before = url.searchParams.get('before');
        const limit = parseIntParam(url, 'limit', 40, 1, 100);

        return jsonOk(await getBlockTranscript(blockId, { before, limit, agentId }));
      } catch (err) {
        return errorToResponse(err);
      }
    }

    // 2. GET /api/blocks/:blockId/lineage
    const lineageMatch = /^\/api\/blocks\/([^/]+)\/lineage$/.exec(pathname);

    if (lineageMatch) {
      try {
        const blockId = decodeSegment(lineageMatch[1]!);

        return await handleLineage(request, blockId);
      } catch (err) {
        return errorToResponse(err);
      }
    }

    // 3. GET /api/blocks/:blockId/media/:mediaId
    const mediaMatch = /^\/api\/blocks\/([^/]+)\/media\/(.+)$/.exec(pathname);

    if (mediaMatch) {
      try {
        const blockId = decodeSegment(mediaMatch[1]!);
        const mediaId = decodeSegment(mediaMatch[2]!);

        // Always validate HMAC bound to exact blockId; invalid/forged/cross-block returns 404 media_gone.
        return media.createMediaResponse(blockId, mediaId);
      } catch (err) {
        return errorToResponse(err);
      }
    }

    // 4. GET /api/blocks/:blockId/commands
    const commandsMatch = /^\/api\/blocks\/([^/]+)\/commands$/.exec(pathname);

    if (commandsMatch) {
      try {
        const blockId = decodeSegment(commandsMatch[1]!);

        return await handleCommands(url, blockId);
      } catch (err) {
        return errorToResponse(err);
      }
    }

    // 5. GET /api/blocks/:blockId/diff
    const diffMatch = /^\/api\/blocks\/([^/]+)\/diff$/.exec(pathname);

    if (diffMatch) {
      try {
        const blockId = decodeSegment(diffMatch[1]!);

        return await handleDiff(url, blockId);
      } catch (err) {
        return errorToResponse(err);
      }
    }

    return null;
  };

  return {
    media,
    indexes,
    git,
    handleRequest,
    getLineageEtag,
    getBlockTranscript,
    getDemoSampleImageAttachment,
  };
}
