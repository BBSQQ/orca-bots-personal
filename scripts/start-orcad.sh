#!/usr/bin/env bash
set -euo pipefail

export ORCA_USER_DATA="/root/.orca"
export PATH="/root/.local/bin:/root/.orca/cli/bin:/usr/local/bin:/usr/bin:/bin"
unset ORCA_ORCAD_MANAGED_ACTIVATION_ROOT ORCA_ORCAD_IDLE_TIMEOUT_MS

NODE_BIN="$(ls -dt /root/.orca-remote/runtimes/node-*/bin/node 2>/dev/null | head -n 1)"
if [[ -z "$NODE_BIN" || ! -x "$NODE_BIN" ]]; then
  echo "[start-orcad] Bundled node runtime not found under /root/.orca-remote/runtimes" >&2
  exit 1
fi

ACTIVE_VER=""
if [[ -f /root/.orca-remote/orcad-active.json ]]; then
  ACTIVE_VER="$(python3 -c 'import json; print(json.load(open("/root/.orca-remote/orcad-active.json")).get("active",""))' 2>/dev/null || true)"
fi

ORCAD_DIR=""
if [[ -n "$ACTIVE_VER" && -f "/root/.orca-remote/orcad-${ACTIVE_VER}/orcad.js" ]]; then
  ORCAD_DIR="/root/.orca-remote/orcad-${ACTIVE_VER}"
else
  ORCAD_JS="$(ls -dt /root/.orca-remote/orcad-*/orcad.js 2>/dev/null | head -n 1 || true)"
  [[ -n "$ORCAD_JS" ]] && ORCAD_DIR="$(dirname "$ORCAD_JS")"
fi

if [[ -z "$ORCAD_DIR" ]]; then
  echo "[start-orcad] No orcad.js found under /root/.orca-remote" >&2
  exit 1
fi

cd "$ORCAD_DIR"
export ORCA_VERSION="${ACTIVE_VER:-$(basename "$ORCAD_DIR" | sed 's/^orcad-//')}"

exec "$NODE_BIN" \
  --disable-wasm-trap-handler \
  --wasm-max-mem-pages=1024 \
  --max-semi-space-size=8 \
  "$ORCAD_DIR/orcad.js" \
  --json \
  --bind 127.0.0.1 \
  --port 6800 \
  --no-pairing
