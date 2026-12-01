#!/usr/bin/env bash
# Remove the WatchWall hub launchd job and installed files.
# Config (hub.env secrets, data) and logs are kept unless --purge-data is given.
set -euo pipefail

LABEL="com.watchwall.hub"

usage() {
  cat <<'USAGE'
Usage: uninstall.sh [options]

Options:
  --mode agent|daemon   which install to remove (default: agent)
  --prefix <dir>        install prefix            (same defaults as install.sh)
  --config-dir <dir>    config + data directory
  --log-dir <dir>       log directory
  --plist-dir <dir>     directory holding com.watchwall.hub.plist
  --purge-data          ALSO delete WatchWall's files in the config dir (hub.env, Eufy session, data)
                        and log dir; shared directories and unrelated files are left alone
  --no-unload           do not call launchctl
  --dry-run             print what would happen without changing anything
  -h, --help            show this help
USAGE
}

log() { printf '%s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }
need_arg() { [ "$#" -ge 2 ] && [ -n "$2" ] || die "option $1 requires a value"; }

MODE="agent"
PREFIX=""
CONFIG_DIR=""
LOG_DIR=""
PLIST_DIR=""
PURGE=0
NO_UNLOAD=0
DRY_RUN=0

while [ "$#" -gt 0 ]; do
  case "$1" in
    --mode) need_arg "$@"; MODE="$2"; shift 2 ;;
    --prefix) need_arg "$@"; PREFIX="$2"; shift 2 ;;
    --config-dir) need_arg "$@"; CONFIG_DIR="$2"; shift 2 ;;
    --log-dir) need_arg "$@"; LOG_DIR="$2"; shift 2 ;;
    --plist-dir) need_arg "$@"; PLIST_DIR="$2"; shift 2 ;;
    --purge-data) PURGE=1; shift ;;
    --no-unload) NO_UNLOAD=1; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; die "unknown option: $1" ;;
  esac
done

case "$MODE" in
  agent)
    : "${HOME:?HOME must be set}"
    PREFIX="${PREFIX:-$HOME/.local/share/watchwall}"
    CONFIG_DIR="${CONFIG_DIR:-$HOME/Library/Application Support/WatchWall}"
    LOG_DIR="${LOG_DIR:-$HOME/Library/Logs/WatchWall}"
    PLIST_DIR="${PLIST_DIR:-$HOME/Library/LaunchAgents}"
    DOMAIN="gui/$(id -u)"
    ;;
  daemon)
    PREFIX="${PREFIX:-/usr/local/opt/watchwall}"
    CONFIG_DIR="${CONFIG_DIR:-/usr/local/etc/watchwall}"
    LOG_DIR="${LOG_DIR:-/var/log/watchwall}"
    PLIST_DIR="${PLIST_DIR:-/Library/LaunchDaemons}"
    DOMAIN="system"
    ;;
  *) die "--mode must be 'agent' or 'daemon' (got '$MODE')" ;;
esac

# Refuse obviously dangerous deletion targets.
assert_safe_dir() {
  local name="$1" dir="$2" trimmed
  trimmed="${dir%/}"
  case "$dir" in
    /*) ;;
    *) die "$name must be an absolute path (got '$dir')" ;;
  esac
  if [ -z "$trimmed" ] || [ "$trimmed" = "${HOME:-}" ] || [ "$trimmed" = "/Users" ] || [ "$trimmed" = "/usr" ] \
    || [ "$trimmed" = "/usr/local" ] || [ "$trimmed" = "/Library" ] || [ "$trimmed" = "/var" ] \
    || [ "$trimmed" = "/etc" ] || [ "$trimmed" = "/opt" ] || [ "$trimmed" = "/Volumes" ]; then
    die "refusing to remove unsafe $name: '$dir'"
  fi
}
assert_safe_dir "--prefix" "$PREFIX"
if [ "$PURGE" -eq 1 ]; then
  assert_safe_dir "--config-dir" "$CONFIG_DIR"
  assert_safe_dir "--log-dir" "$LOG_DIR"
fi

PLIST_PATH="$PLIST_DIR/$LABEL.plist"

run() {
  if [ "$DRY_RUN" -eq 1 ]; then
    printf '[dry-run] %s\n' "$*"
  else
    "$@"
  fi
}

if [ "$NO_UNLOAD" -eq 0 ] && [ "$DRY_RUN" -eq 0 ]; then
  launchctl bootout "$DOMAIN/$LABEL" >/dev/null 2>&1 || true
  log "unloaded $DOMAIN/$LABEL (if it was loaded)"
elif [ "$DRY_RUN" -eq 1 ]; then
  log "[dry-run] launchctl bootout $DOMAIN/$LABEL"
fi

run rm -f "$PLIST_PATH"

# Only WatchWall's own, known items are ever removed. The prefix, config and log
# directories may be shared (for example /var/log or ~/Library/Application Support), so a
# directory itself is removed only when it is empty AND carries the .watchwall-managed
# marker that install.sh writes into directories it created.
MARKER=".watchwall-managed"

remove_dir_if_empty() {
  if [ "$DRY_RUN" -eq 1 ]; then
    printf '[dry-run] rmdir %s (only if empty)\n' "$1"
  elif rmdir "$1" 2>/dev/null; then
    log "removed empty directory $1"
  else
    log "kept non-empty directory $1"
  fi
}

# remove_known_items <dir> <relative-item>...  (never removes <dir> itself)
remove_known_items() {
  local dir="$1" item
  shift
  for item in "$@"; do
    if [ -e "$dir/$item" ] || [ -L "$dir/$item" ]; then
      run rm -rf -- "$dir/$item"
    fi
  done
}

# remove_owned_dir <dir> <relative-item>...
remove_owned_dir() {
  local dir="$1" had_marker=0
  shift
  if [ ! -d "$dir" ]; then
    log "already absent: $dir"
    return 0
  fi
  if [ -e "$dir/$MARKER" ]; then had_marker=1; fi
  remove_known_items "$dir" "$@" "$MARKER"
  if [ "$had_marker" -eq 1 ]; then
    remove_dir_if_empty "$dir"
  else
    log "left $dir in place (not created by WatchWall)"
  fi
}

if [ -d "$PREFIX" ]; then
  if [ -e "$PREFIX/bin/watchwall-hub-launcher" ] || [ -e "$PREFIX/bin/watchwall-hub" ] || [ -e "$PREFIX/$MARKER" ]; then
    prefix_had_marker=0
    if [ -e "$PREFIX/$MARKER" ]; then prefix_had_marker=1; fi
    remove_known_items "$PREFIX" bin/watchwall-hub bin/watchwall-hub-launcher bridge bridge.new "$MARKER"
    if [ -d "$PREFIX/bin" ]; then remove_dir_if_empty "$PREFIX/bin"; fi
    if [ "$prefix_had_marker" -eq 1 ]; then
      remove_dir_if_empty "$PREFIX"
    else
      log "left $PREFIX in place (not created by WatchWall)"
    fi
    log "removed WatchWall files from $PREFIX"
  else
    die "$PREFIX does not look like a WatchWall install (no bin/watchwall-hub* or $MARKER); not removing it"
  fi
else
  log "prefix already absent: $PREFIX"
fi

if [ "$PURGE" -eq 1 ]; then
  remove_owned_dir "$CONFIG_DIR" hub.env rtsp-cameras.example.json rtsp-cameras.json data
  remove_owned_dir "$LOG_DIR" watchwall-hub.stdout.log watchwall-hub.stderr.log
  log "purged WatchWall files from $CONFIG_DIR and $LOG_DIR"
else
  log "kept config ($CONFIG_DIR) and logs ($LOG_DIR); pass --purge-data to delete WatchWall's files there"
fi
