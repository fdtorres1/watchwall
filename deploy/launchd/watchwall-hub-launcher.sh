#!/usr/bin/env bash
# WatchWall hub launcher for launchd.
#
# Loads the private env file (secrets live there, never in the plist), prepares
# the data directory, locates Node for the Eufy bridge sidecar, then `exec`s the
# hub so launchd tracks the real PID and delivers SIGTERM directly to it.
#
# Environment (normally set by the plist):
#   WATCHWALL_ENV_FILE  Path to hub.env (must be mode 600 or stricter and owned by the
#                       user running the job).
#   WATCHWALL_HUB_BIN   Path to the watchwall-hub binary.
set -euo pipefail

SCRIPT_PATH="${BASH_SOURCE[0]}"
SCRIPT_DIR="$(cd "$(dirname "$SCRIPT_PATH")" && pwd)"
# Installed layout: <prefix>/bin/watchwall-hub-launcher
INSTALL_PREFIX="$(cd "$SCRIPT_DIR/.." && pwd)"

WATCHWALL_HUB_BIN="${WATCHWALL_HUB_BIN:-$INSTALL_PREFIX/bin/watchwall-hub}"
WATCHWALL_ENV_FILE="${WATCHWALL_ENV_FILE:-${HOME:-}/Library/Application Support/WatchWall/hub.env}"

die() {
  echo "watchwall-hub-launcher: error: $*" >&2
  exit 1
}

[ -f "$WATCHWALL_ENV_FILE" ] || die "env file not found or not a regular file: $WATCHWALL_ENV_FILE"

file_mode() {
  local mode=""
  mode="$(stat -f '%Lp' "$1" 2>/dev/null || true)"
  case "$mode" in
    ''|*[!0-7]*) mode="$(stat -c '%a' "$1" 2>/dev/null || true)" ;;
  esac
  case "$mode" in
    ''|*[!0-7]*) return 1 ;;
  esac
  printf '%s' "$mode"
}

perms="$(file_mode "$WATCHWALL_ENV_FILE")" || die "cannot read permissions of $WATCHWALL_ENV_FILE"
if [ "$((8#$perms & 077))" -ne 0 ]; then
  die "$WATCHWALL_ENV_FILE has mode $perms; it holds secrets and must not be accessible by group/other. Fix with: chmod 600 \"$WATCHWALL_ENV_FILE\""
fi

file_owner() {
  local owner=""
  owner="$(stat -f '%u' "$1" 2>/dev/null || true)"
  case "$owner" in
    ''|*[!0-9]*) owner="$(stat -c '%u' "$1" 2>/dev/null || true)" ;;
  esac
  case "$owner" in
    ''|*[!0-9]*) return 1 ;;
  esac
  printf '%s' "$owner"
}

# The file is `source`d, so it must also belong to the user this job runs as; otherwise
# another account that can replace or own it could inject code into the hub's process.
current_uid="$(id -u)"
owner_uid="$(file_owner "$WATCHWALL_ENV_FILE")" || die "cannot read the owner of $WATCHWALL_ENV_FILE"
if [ "$owner_uid" != "$current_uid" ]; then
  die "$WATCHWALL_ENV_FILE is owned by uid $owner_uid but the hub runs as uid $current_uid. Fix with: chown $(id -un 2>/dev/null || echo "$current_uid") \"$WATCHWALL_ENV_FILE\""
fi

set -a
# shellcheck source=/dev/null
source "$WATCHWALL_ENV_FILE"
set +a

if [ -z "${WATCHWALL_DATA_DIR:-}" ]; then
  WATCHWALL_DATA_DIR="$(dirname "$WATCHWALL_ENV_FILE")/data"
  export WATCHWALL_DATA_DIR
fi
mkdir -p "$WATCHWALL_DATA_DIR"
chmod 700 "$WATCHWALL_DATA_DIR"

# The hub rejects an empty bridge command, so detect Node when none is configured.
if [ -z "${WATCHWALL_BRIDGE_COMMAND:-}" ]; then
  node_bin=""
  if command -v node >/dev/null 2>&1; then
    node_bin="$(command -v node)"
  elif [ -x /opt/homebrew/bin/node ]; then
    node_bin=/opt/homebrew/bin/node
  elif [ -x /usr/local/bin/node ]; then
    node_bin=/usr/local/bin/node
  fi
  if [ -n "$node_bin" ]; then
    export WATCHWALL_BRIDGE_COMMAND="$node_bin"
  else
    unset WATCHWALL_BRIDGE_COMMAND
    echo "watchwall-hub-launcher: warning: Node.js 20+ not found; the Eufy bridge sidecar cannot start until WATCHWALL_BRIDGE_COMMAND is set in $WATCHWALL_ENV_FILE" >&2
  fi
fi

if [ ! -f "$WATCHWALL_HUB_BIN" ] || [ ! -x "$WATCHWALL_HUB_BIN" ]; then
  die "hub binary is missing or not executable: $WATCHWALL_HUB_BIN"
fi

exec "$WATCHWALL_HUB_BIN" "$@"
