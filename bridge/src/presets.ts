// Server-side terminal launch presets & strict cwd/size validation (§5.6).
// Clients select from the closed AgentKind preset enum and NEVER supply raw argv.

import { statSync } from 'node:fs';
import { homedir } from 'node:os';
import { isAbsolute, join } from 'node:path';
import type { RexTerminalLaunchOptions } from './rex-client.ts';
import { BridgeError, type AgentKind } from './types.ts';

export const MIN_LAUNCH_COLS = 10;
export const MAX_LAUNCH_COLS = 500;
export const MIN_LAUNCH_ROWS = 4;
export const MAX_LAUNCH_ROWS = 200;

export interface LaunchSizeInput {
  cols: number;
  rows: number;
}

const PRESET_INITIAL_INPUT: Readonly<Record<AgentKind, string | undefined>> = {
  claude: 'claude\n',
  codex: 'codex\n',
  agy: 'agy\n',
  shell: undefined,
};

/**
 * Validates that an optional `cwd` is an existing absolute directory on disk.
 * Rejects relative paths, missing paths, and non-directories with 400 `invalid_request`.
 */
export function validateLaunchCwd(
  cwd: string | undefined,
  opts?: { skipStat?: boolean }
): string | undefined {
  if (cwd === undefined) {
    return undefined;
  }

  const trimmed = cwd.trim();

  if (trimmed.length === 0) {
    return undefined;
  }

  const expanded =
    !opts?.skipStat && (trimmed === '~' || trimmed.startsWith('~/'))
      ? trimmed === '~'
        ? homedir()
        : join(homedir(), trimmed.slice(2))
      : trimmed;

  if (!isAbsolute(expanded)) {
    throw new BridgeError('invalid_request', 'cwd must be an absolute directory path.');
  }

  if (opts?.skipStat) {
    return expanded;
  }

  let stat: ReturnType<typeof statSync>;

  try {
    stat = statSync(expanded);
  } catch {
    throw new BridgeError('invalid_request', `cwd does not exist: ${expanded}`);
  }

  if (!stat.isDirectory()) {
    throw new BridgeError('invalid_request', `cwd is not a directory: ${expanded}`);
  }

  return expanded;
}

/** Validates `{ cols, rows }` and converts it to Rex rev-37 `{ columns, rows }`. */
export function validateLaunchSize(
  size: LaunchSizeInput | undefined
): { columns: number; rows: number } | undefined {
  if (size === undefined) {
    return undefined;
  }

  const { cols, rows } = size;

  if (
    !Number.isInteger(cols) ||
    !Number.isInteger(rows) ||
    cols < MIN_LAUNCH_COLS ||
    cols > MAX_LAUNCH_COLS ||
    rows < MIN_LAUNCH_ROWS ||
    rows > MAX_LAUNCH_ROWS
  ) {
    throw new BridgeError(
      'invalid_request',
      `size cols must be ${MIN_LAUNCH_COLS}..${MAX_LAUNCH_COLS} and rows must be ${MIN_LAUNCH_ROWS}..${MAX_LAUNCH_ROWS}.`
    );
  }

  return { columns: cols, rows };
}

/**
 * Resolves a closed `AgentKind` preset to fixed `initial_input` inside an interactive login shell
 * so startup files / PATH / aliases load and the pane stays open after the agent exits.
 */
export function presetToTerminalOptions(
  preset: AgentKind | undefined
): RexTerminalLaunchOptions | undefined {
  if (preset === undefined) {
    return undefined;
  }

  if (!Object.hasOwn(PRESET_INITIAL_INPUT, preset)) {
    throw new BridgeError('invalid_request', `Invalid preset: expected claude|codex|agy|shell.`);
  }

  const initialInput = PRESET_INITIAL_INPUT[preset];

  if (!initialInput) {
    return undefined;
  }

  // Rex 1.0.2+ rejects `interactive: true` unless `command` is supplied; a bare shell block is
  // already interactive.
  return {
    login: true,
    initial_input: initialInput,
  };
}

/** Builds validated `com.superlogical.terminal.shell` launch options for creation RPCs. */
export function buildPresetLaunchOptions(params: {
  preset?: AgentKind;
  cwd?: string;
  size?: LaunchSizeInput;
  skipCwdStat?: boolean;
}): RexTerminalLaunchOptions | undefined {
  const cwd = validateLaunchCwd(params.cwd, { skipStat: params.skipCwdStat });
  const size = validateLaunchSize(params.size);
  const presetOpts = presetToTerminalOptions(params.preset);
  const out: RexTerminalLaunchOptions = { ...(presetOpts ?? {}) };

  if (cwd) {
    out.cwd = cwd;
  }

  if (size) {
    out.size = size;
  }

  return Object.keys(out).length > 0 ? out : undefined;
}
