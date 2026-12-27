#!/usr/bin/env sh
set -eu

INSTALL_DIR="${AGENT_BUS_INSTALL_DIR:-$HOME/.local/share/dev-centr/agent-bus}"
WITH_GROK_BOT_CLI=0
OFFLINE=0
OFFLINE_BUNDLE=""

while [ "$#" -gt 0 ]; do
  case "$1" in
    --with-grok-bot-cli) WITH_GROK_BOT_CLI=1; shift ;;
    --offline) OFFLINE=1; shift ;;
    --offline-bundle) OFFLINE_BUNDLE="${2:-}"; shift 2 ;;
    --install-dir) INSTALL_DIR="${2:-}"; shift 2 ;;
    *) echo "Unknown flag: $1" >&2; exit 2 ;;
  esac
done

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
REPO_ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"

mkdir -p "$INSTALL_DIR"
cp -f "$REPO_ROOT/agent-bus" "$INSTALL_DIR/agent-bus"
chmod 755 "$INSTALL_DIR/agent-bus"
[ -f "$REPO_ROOT/LICENSE" ] && cp -f "$REPO_ROOT/LICENSE" "$INSTALL_DIR/LICENSE"
[ -f "$REPO_ROOT/README.md" ] && cp -f "$REPO_ROOT/README.md" "$INSTALL_DIR/README.md"
if [ -d "$REPO_ROOT/profiles" ]; then
  rm -rf "$INSTALL_DIR/profiles"
  cp -R "$REPO_ROOT/profiles" "$INSTALL_DIR/profiles"
fi

BUNDLE_SRC="$OFFLINE_BUNDLE"
if [ -z "$BUNDLE_SRC" ] && [ -f "$REPO_ROOT/vendor/grok-bot-cli.tgz" ]; then
  BUNDLE_SRC="$REPO_ROOT/vendor/grok-bot-cli.tgz"
fi
if [ -n "$BUNDLE_SRC" ] && [ -f "$BUNDLE_SRC" ]; then
  mkdir -p "$INSTALL_DIR/vendor"
  cp -f "$BUNDLE_SRC" "$INSTALL_DIR/vendor/grok-bot-cli.tgz"
fi

if command -v ibex >/dev/null 2>&1; then
  ibex shim add agent-bus "$INSTALL_DIR/agent-bus" --owner agent-bus --package DevCentr.AgentBus --version 0.5.1 --scope user --force
else
  mkdir -p "$HOME/.local/bin"
  ln -sf "$INSTALL_DIR/agent-bus" "$HOME/.local/bin/agent-bus"
fi

if [ "$WITH_GROK_BOT_CLI" -eq 1 ]; then
  set -- --profiles "$INSTALL_DIR/profiles" deps install grok-bot-cli
  [ "$OFFLINE" -eq 1 ] && set -- "$@" --offline
  [ -f "$INSTALL_DIR/vendor/grok-bot-cli.tgz" ] && set -- "$@" --offline-bundle "$INSTALL_DIR/vendor/grok-bot-cli.tgz"
  "$INSTALL_DIR/agent-bus" "$@" || echo "warning: optional grok-bot-cli install did not complete." >&2
else
  HINT="$("$INSTALL_DIR/agent-bus" --profiles "$INSTALL_DIR/profiles" deps install-cmd grok-bot-cli)"
  echo "Optional Grok Bot CLI fallback not installed. To install later: $HINT"
  echo "Or re-run with --with-grok-bot-cli."
fi
