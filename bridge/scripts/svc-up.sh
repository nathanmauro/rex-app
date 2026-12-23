#!/usr/bin/env bash
set -euo pipefail

# Example launchd registration via cockpit-svc.
# NOTE: Do NOT call `tailscale` CLI inside launchd (it fails outside a GUI session).
# Supply the tailnet identity explicitly through the environment:
#   REX_BRIDGE_OWNER_LOGIN    Tailscale login allowed to use the bridge (required)
#   REX_BRIDGE_ALLOWED_HOSTS  CSV of Host/Origin entries, e.g. my-mac.example.ts.net:8460 (required)
#   REX_BRIDGE_TAILNET_URL    Bridge URL advertised to clients (optional)
#   REX_BRIDGE_LIVEKIT_URL    LiveKit SFU URL for Bosun voice (optional)

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="${REX_APP_ROOT:-$(cd "${SCRIPT_DIR}/../.." && pwd)}"
PORT="${REX_BRIDGE_PORT:-7460}"
HOST="${REX_BRIDGE_HOST:-127.0.0.1}"
OWNER="${REX_BRIDGE_OWNER_LOGIN:?set REX_BRIDGE_OWNER_LOGIN to your Tailscale login}"
ALLOWED_HOSTS="${REX_BRIDGE_ALLOWED_HOSTS:?set REX_BRIDGE_ALLOWED_HOSTS to your tailnet host}"
TAILNET_URL="${REX_BRIDGE_TAILNET_URL:-}"
BOSUN_URL="${REX_BRIDGE_BOSUN_URL:-http://127.0.0.1:7496}"
LIVEKIT_URL="${REX_BRIDGE_LIVEKIT_URL:-}"
STATE_DIR="${REX_BRIDGE_STATE_DIR:-$HOME/.local/state/rex-app}"
REX_UNIX="${REX_BRIDGE_REX_UNIX:-$HOME/Library/Application Support/rex/server.sock}"

args=(
  bun run "${REPO_ROOT}/bridge/src/index.ts"
  --host "${HOST}"
  --port "${PORT}"
  --rex-unix "${REX_UNIX}"
  --state-dir "${STATE_DIR}"
  --bosun-url "${BOSUN_URL}"
  --owner "${OWNER}"
  --allowed-hosts "${ALLOWED_HOSTS}"
)

if [[ -n "${TAILNET_URL}" ]]; then
  args+=(--tailnet-url "${TAILNET_URL}")
fi

if [[ -n "${LIVEKIT_URL}" ]]; then
  args+=(--livekit-url "${LIVEKIT_URL}")
fi

exec cockpit-svc up rex-bridge -- "${args[@]}"
