// CLI flag and environment variable configuration for rex-bridge.

import { hostname, homedir } from 'node:os';
import { join, resolve } from 'node:path';

export interface BridgeConfig {
  port: number;
  host: string;
  demo: boolean;
  demoTick: boolean;
  demoTickIntervalMs: number;
  rexUnix: string;
  rexUrl: string | null;
  stateDir: string;
  bosunUrl: string;
  bosunStateDir: string;
  bosunBin: string;
  owner: string | null;
  allowedHosts: string[];
  livekitUrl: string;
  tailnetUrl: string;
  directRexUrl: string;
  hostName: string;
  transcribeBin: string;
  transcribeTimeoutSec: number;
  fixturesDir: string;
  homeDir: string;
  persistDemoState: boolean;
  rateLimitMax: number;
  rateLimitWindowMs: number;
  help: boolean;
  /** Herdr backend (default on; `--no-herdr` / `REX_BRIDGE_HERDR=0` disables). */
  herdr?: boolean;
  hcBin?: string;
  herdrAppBin?: string;
  hcSession?: string | null;
}

export const DEFAULT_PORT = 7460;
export const DEFAULT_HOST = '127.0.0.1';
export const DEFAULT_BOSUN_URL = 'http://127.0.0.1:7496';

export function expandHome(value: string, home = homedir()): string {
  if (value === '~') {
    return home;
  }

  if (value.startsWith('~/')) {
    return join(home, value.slice(2));
  }

  return value;
}

function parseCsvHosts(raw: string): string[] {
  return raw
    .split(',')
    .map((item) => item.trim().toLowerCase())
    .filter((item) => item.length > 0);
}

function parseBooleanEnv(value: string | undefined): boolean {
  if (!value) {
    return false;
  }

  return ['1', 'true', 'yes', 'on'].includes(value.trim().toLowerCase());
}

function parsePort(raw: string, flagName: string): number {
  const port = Number(raw);

  if (!Number.isInteger(port) || port < 0 || port > 65535) {
    throw new Error(`Invalid ${flagName}: ${raw}`);
  }

  return port;
}

function nextArg(argv: readonly string[], index: number, flag: string): string {
  const value = argv[index + 1];

  if (value === undefined) {
    throw new Error(`Missing value for ${flag}`);
  }

  return value;
}

export function defaultFixturesDir(): string {
  return resolve(import.meta.dir, '../../shared/fixtures');
}

function defaultTailnetUrl(tailnetHost: string): string {
  if (tailnetHost.length === 0) {
    return '';
  }

  return `https://${tailnetHost}:8460`;
}

export function parseConfig(
  argv: readonly string[] = process.argv.slice(2),
  env: Record<string, string | undefined> = process.env
): BridgeConfig {
  const home = env.HOME || homedir();
  // No tailnet defaults: a bare run serves loopback clients only until the owner names their
  // host with --allowed-hosts / --tailnet-url or the matching REX_BRIDGE_* variables.
  const defaultTailnetHost = (env.REX_BRIDGE_TAILNET_HOST || '').trim().toLowerCase();

  let port = env.REX_BRIDGE_PORT ? parsePort(env.REX_BRIDGE_PORT, 'REX_BRIDGE_PORT') : DEFAULT_PORT;
  let host = env.REX_BRIDGE_HOST?.trim() || DEFAULT_HOST;
  let demo = parseBooleanEnv(env.REX_BRIDGE_DEMO);
  let demoTick = parseBooleanEnv(env.REX_BRIDGE_DEMO_TICK);
  let demoTickIntervalMs = Number(env.REX_BRIDGE_DEMO_TICK_MS || 4000);
  let rexUnix = expandHome(
    env.REX_BRIDGE_REX_UNIX || '~/Library/Application Support/rex/server.sock',
    home
  );
  let rexUrl = env.REX_BRIDGE_REX_URL?.trim() || null;
  let stateDir = expandHome(env.REX_BRIDGE_STATE_DIR || '~/.local/state/rex-app', home);
  let bosunUrl = (env.REX_BRIDGE_BOSUN_URL || DEFAULT_BOSUN_URL).trim().replace(/\/+$/, '');
  let bosunStateDir = expandHome(env.BOSUN_ATTACH_STATE_DIR || '~/.local/state/bosun/attach', home);
  let bosunBin = expandHome(env.REX_BRIDGE_BOSUN_BIN || 'bosun', home);
  let owner = env.REX_BRIDGE_OWNER_LOGIN?.trim().toLowerCase() || null;
  let allowedHosts = parseCsvHosts(env.REX_BRIDGE_ALLOWED_HOSTS || defaultTailnetHost);
  let livekitUrl = (env.REX_BRIDGE_LIVEKIT_URL || '').trim();
  let tailnetUrl = (env.REX_BRIDGE_TAILNET_URL || defaultTailnetUrl(defaultTailnetHost)).trim();
  let directRexUrl = (env.REX_BRIDGE_DIRECT_REX_URL || '').trim();
  let hostName = (env.REX_BRIDGE_HOST_NAME || hostname().replace(/\.local$/, '')).trim();
  let transcribeBin = expandHome(env.REX_BRIDGE_TRANSCRIBE_BIN || '~/.local/bin/transcribe', home);
  let transcribeTimeoutSec = Number(env.REX_BRIDGE_TRANSCRIBE_SECONDS || 120);
  let fixturesDir = env.REX_BRIDGE_FIXTURES_DIR
    ? resolve(expandHome(env.REX_BRIDGE_FIXTURES_DIR, home))
    : defaultFixturesDir();
  let persistDemoState = parseBooleanEnv(env.REX_BRIDGE_PERSIST_DEMO);
  let herdr = env.REX_BRIDGE_HERDR === undefined ? true : parseBooleanEnv(env.REX_BRIDGE_HERDR);
  let hcBin = env.REX_HC_BIN?.trim() ? expandHome(env.REX_HC_BIN.trim(), home) : undefined;
  let herdrAppBin = env.REX_HERDR_APP_BIN?.trim()
    ? expandHome(env.REX_HERDR_APP_BIN.trim(), home)
    : undefined;
  let hcSession = env.REX_HC_SESSION?.trim() || null;
  let help = false;

  for (let i = 0; i < argv.length; i += 1) {
    const raw = argv[i]!;
    const eqIndex = raw.indexOf('=');
    const flag = eqIndex >= 0 ? raw.slice(0, eqIndex) : raw;
    const inlineValue = eqIndex >= 0 ? raw.slice(eqIndex + 1) : null;

    const readValue = (): string => {
      if (inlineValue !== null) {
        return inlineValue;
      }

      const value = nextArg(argv, i, flag);

      i += 1;

      return value;
    };

    switch (flag) {
      case '-h':
      case '--help':
        help = true;
        break;
      case '--port':
        port = parsePort(readValue(), '--port');
        break;
      case '--host':
        host = readValue().trim();
        break;
      case '--demo':
        demo = true;
        break;
      case '--demo-tick':
        demoTick = true;
        break;
      case '--demo-tick-ms':
        demoTickIntervalMs = Math.max(250, Number(readValue()));
        break;
      case '--rex-unix':
        rexUnix = expandHome(readValue(), home);
        break;
      case '--rex-url':
        rexUrl = readValue().trim() || null;
        break;
      case '--state-dir':
        stateDir = expandHome(readValue(), home);
        break;
      case '--bosun-url':
        bosunUrl = readValue().trim().replace(/\/+$/, '');
        break;
      case '--owner':
        owner = readValue().trim().toLowerCase() || null;
        break;
      case '--allowed-hosts':
        allowedHosts = parseCsvHosts(readValue());
        break;
      case '--livekit-url':
        livekitUrl = readValue().trim();
        break;
      case '--tailnet-url':
        tailnetUrl = readValue().trim();
        break;
      case '--direct-rex-url':
        directRexUrl = readValue().trim();
        break;
      case '--fixtures-dir':
        fixturesDir = resolve(expandHome(readValue(), home));
        break;
      case '--transcribe-bin':
        transcribeBin = expandHome(readValue(), home);
        break;
      case '--persist-demo':
        persistDemoState = true;
        break;
      case '--herdr':
        herdr = true;
        break;
      case '--no-herdr':
        herdr = false;
        break;
      case '--hc-bin':
        hcBin = expandHome(readValue(), home);
        break;
      case '--herdr-app-bin':
        herdrAppBin = expandHome(readValue(), home);
        break;
      case '--hc-session':
        hcSession = readValue().trim() || null;
        break;
      default:
        throw new Error(`Unknown flag: ${flag}`);
    }
  }

  return {
    port,
    host,
    demo,
    demoTick,
    demoTickIntervalMs: Number.isFinite(demoTickIntervalMs) ? demoTickIntervalMs : 4000,
    rexUnix,
    rexUrl,
    stateDir,
    bosunUrl,
    bosunStateDir,
    bosunBin,
    owner,
    allowedHosts,
    livekitUrl,
    tailnetUrl,
    directRexUrl,
    hostName: hostName || 'localhost',
    transcribeBin,
    transcribeTimeoutSec: Number.isFinite(transcribeTimeoutSec) ? transcribeTimeoutSec : 120,
    fixturesDir,
    homeDir: home,
    persistDemoState,
    rateLimitMax: Number(env.REX_BRIDGE_RATE_LIMIT_MAX || 120),
    rateLimitWindowMs: Number(env.REX_BRIDGE_RATE_LIMIT_WINDOW_MS || 10_000),
    help,
    herdr,
    hcBin,
    herdrAppBin,
    hcSession,
  };
}

export function formatHelp(): string {
  return [
    'rex-bridge — companion daemon for rex-app (protocol rex-bridge.v1)',
    '',
    'Usage:',
    '  rex-bridge [options]',
    '',
    'Options:',
    '  --port <n>               HTTP/WS listen port (default: 7460)',
    '  --host <addr>            Listen address (default: 127.0.0.1)',
    '  --demo                   Deterministic fixture mode (never touches live Rex)',
    '  --demo-tick              Emit periodic simulated progress/VT ticks in --demo mode',
    '  --rex-unix <path>        Rex Unix socket (default: ~/Library/Application Support/rex/server.sock)',
    '  --rex-url <ws/wss://...> Rex WebSocket base URL (overrides --rex-unix when set)',
    '  --state-dir <path>       Persistent metadata/idempotency dir (default: ~/.local/state/rex-app)',
    '  --bosun-url <url>        Local bosun-realtime base URL (default: http://127.0.0.1:7496)',
    '  --owner <login>          Required Tailscale-User-Login for remote/proxied requests',
    '  --allowed-hosts <csv>    Allowed Tailscale Host/Origin entries (default: loopback only)',
    '  --tailnet-url <url>      Public bridge URL advertised to clients, e.g. https://<host>:8460',
    '  --direct-rex-url <url>   Rex tsnet URL advertised to clients (default: none)',
    '  --livekit-url <wss://..> LiveKit SFU URL advertised in voice state (default: none)',
    '  --fixtures-dir <path>    Override shared/fixtures directory for --demo',
    '  --herdr / --no-herdr     Enable (default) or disable the Herdr backend',
    '  --hc-bin <path>          herdr-core client (default: ~/.local/bin/hc, else hc on PATH)',
    '  --herdr-app-bin <path>   Herdr desktop CLI (default: ~/.local/bin/herdr-app)',
    '  --hc-session <name>      Core session for `hc connect --session` (default: core default)',
    '  --help                   Show this help text',
  ].join('\n');
}
