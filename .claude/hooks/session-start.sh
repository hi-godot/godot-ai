#!/usr/bin/env bash
# Claude Code on the web: install dev deps + headless Godot so MCP tools work.
# Idempotent — safe to re-run; cached artifacts are reused after the first session.
#
# Runs in async mode: the session starts immediately while this bootstraps in
# the background. Cold-start race window is ~60s (pip + Godot download), warm
# is ~15s (editor launch). Quick readiness checks before firing dependent
# commands:
#   - venv:    test -x .venv/bin/pytest
#   - godot:   command -v godot
#   - editor:  pgrep -f 'godot.*--editor' >/dev/null
#   - editor identity and authentication: see docs/verification.md
echo '{"async": true, "asyncTimeout": 300000}'

set -euo pipefail

# Only run inside Claude Code on the web. Local sessions already have setup-dev.
if [ "${CLAUDE_CODE_REMOTE:-}" != "true" ]; then
  exit 0
fi

cd "$CLAUDE_PROJECT_DIR"

# Headless web-session editors/servers must not inject fake install/update
# events into production telemetry (audit backlog; mirrors script/_ci_env.sh).
export GODOT_AI_DISABLE_TELEMETRY=true

# Keep in step with ci.yml (godot-version: "4.7.0" — the chickensoft action
# wants 3-part semver; the Godot release tag/asset uses the 2-part form) and
# tests/godot/project.godot (config/features "4.7"). See #672.
GODOT_VERSION="4.7"
GODOT_CACHE="$HOME/.cache/godot-ai"
# Version-keyed binary path: bumping GODOT_VERSION invalidates the cache, so
# warm containers can't keep serving a stale engine after a version bump.
GODOT_BIN="$GODOT_CACHE/godot-${GODOT_VERSION}"
GODOT_ZIP="Godot_v${GODOT_VERSION}-stable_linux.x86_64.zip"
GODOT_EXE="Godot_v${GODOT_VERSION}-stable_linux.x86_64"
GODOT_URL="https://github.com/godotengine/godot/releases/download/${GODOT_VERSION}-stable/${GODOT_ZIP}"

echo "[godot-ai session-start] running script/setup-dev..."
script/setup-dev

if [ ! -x "$GODOT_BIN" ]; then
  echo "[godot-ai session-start] downloading Godot ${GODOT_VERSION}..."
  mkdir -p "$GODOT_CACHE"
  if ! curl -fsSL -o "$GODOT_CACHE/godot.zip" "$GODOT_URL"; then
    cat >&2 <<EOF
[godot-ai session-start] ERROR: could not download Godot ${GODOT_VERSION} from
  $GODOT_URL
If this is a 403, the session's environment network policy is blocking
github.com/godotengine release downloads (out-of-scope repo). Allow that
domain/repo in the environment's network policy, or pre-seed the binary at
$GODOT_BIN. Godot-dependent MCP tools will be unavailable this session.
EOF
    exit 1
  fi
  unzip -q -o "$GODOT_CACHE/godot.zip" -d "$GODOT_CACHE"
  mv "$GODOT_CACHE/${GODOT_EXE}" "$GODOT_BIN"
  chmod +x "$GODOT_BIN"
  rm -f "$GODOT_CACHE/godot.zip"
else
  echo "[godot-ai session-start] reusing cached Godot at $GODOT_BIN"
fi

# Drop superseded cache entries: the pre-#672 unversioned path, any
# godot-<other-version> binaries left behind by earlier pins, and a
# leftover godot.zip from an interrupted download.
find "$GODOT_CACHE" -maxdepth 1 -type f \( -name 'godot' -o -name 'godot-*' -o -name 'godot.zip' \) \
  ! -name "godot-${GODOT_VERSION}" -delete 2>/dev/null || true

mkdir -p "$HOME/.local/bin"
ln -sf "$GODOT_BIN" "$HOME/.local/bin/godot"
echo 'export PATH="$HOME/.local/bin:$PATH"' >> "$CLAUDE_ENV_FILE"

source script/_ci_env.sh
# Refuse an unauthenticated listener or ambiguous target before importing files.
project=tests/godot
status=$(.venv/bin/python -m script.web_editor_status "$project")
if [ "$status" = connected ]; then
  echo "[godot-ai session-start] $project already connected"
elif [ "$status" = launch ]; then
  echo "[godot-ai session-start] importing $project assets..."
  "$GODOT_BIN" --headless --path "$project" --import \
    > /tmp/godot-import.log 2>&1 || \
    echo "[godot-ai session-start] WARN: godot --import returned non-zero (see /tmp/godot-import.log)"
  echo "[godot-ai session-start] launching headless Godot editor..."
  # GODOT_AI_ALLOW_HEADLESS=1 is required: without it the plugin disables
  # itself in --headless launches (plugin.gd::_mcp_disabled_for_headless)
  # and the promised MCP server never spawns. A web session driving MCP
  # tools is exactly the intentional-headless case AGENTS.md carves out.
  nohup env GODOT_AI_ALLOW_HEADLESS=1 "$GODOT_BIN" --headless --path "$project" --editor \
    > /tmp/godot-editor.log 2>&1 &
  disown
fi

echo "[godot-ai session-start] done"
