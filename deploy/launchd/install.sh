#!/usr/bin/env bash
# Install the WatchWall hub as a launchd LaunchAgent (per-user) or LaunchDaemon (system).
# Safe to re-run for upgrades: an existing hub.env (secrets) is never overwritten.
set -euo pipefail

LABEL="com.watchwall.hub"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BUNDLE_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"

usage() {
  cat <<'USAGE'
Usage: install.sh [options]

Installs the WatchWall hub + Eufy bridge and a launchd job (com.watchwall.hub).

Options:
  --mode agent|daemon   agent: per-user LaunchAgent (default); daemon: system LaunchDaemon (run with sudo)
  --prefix <dir>        install prefix            (agent: ~/.local/share/watchwall, daemon: /usr/local/opt/watchwall)
  --config-dir <dir>    config + data directory   (agent: ~/Library/Application Support/WatchWall, daemon: /usr/local/etc/watchwall)
  --log-dir <dir>       log directory             (agent: ~/Library/Logs/WatchWall, daemon: /var/log/watchwall)
  --plist-dir <dir>     plist destination         (agent: ~/Library/LaunchAgents, daemon: /Library/LaunchDaemons)
  --hub-bin <path>      watchwall-hub binary      (auto-detected from the release bundle or local/dist)
  --bridge-dir <path>   built bridge/ directory   (must contain dist/index.js; auto-detected)
  --node-bin <path>     Node.js 20+ executable    (auto-detected)
  --user <username>     daemon mode: user to run as (default: $SUDO_USER or current user)
  --no-load             install files but do not touch launchctl
  --dry-run             print what would happen without changing anything
  -h, --help            show this help
USAGE
}

log() { printf '%s\n' "$*"; }
warn() { printf 'warning: %s\n' "$*" >&2; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

MODE="agent"
PREFIX=""
CONFIG_DIR=""
LOG_DIR=""
PLIST_DIR=""
HUB_BIN=""
BRIDGE_DIR=""
NODE_BIN=""
RUN_AS_USER=""
NO_LOAD=0
DRY_RUN=0

need_arg() { [ "$#" -ge 2 ] && [ -n "$2" ] || die "option $1 requires a value"; }

while [ "$#" -gt 0 ]; do
  case "$1" in
    --mode) need_arg "$@"; MODE="$2"; shift 2 ;;
    --prefix) need_arg "$@"; PREFIX="$2"; shift 2 ;;
    --config-dir) need_arg "$@"; CONFIG_DIR="$2"; shift 2 ;;
    --log-dir) need_arg "$@"; LOG_DIR="$2"; shift 2 ;;
    --plist-dir) need_arg "$@"; PLIST_DIR="$2"; shift 2 ;;
    --hub-bin) need_arg "$@"; HUB_BIN="$2"; shift 2 ;;
    --bridge-dir) need_arg "$@"; BRIDGE_DIR="$2"; shift 2 ;;
    --node-bin) need_arg "$@"; NODE_BIN="$2"; shift 2 ;;
    --user) need_arg "$@"; RUN_AS_USER="$2"; shift 2 ;;
    --no-load) NO_LOAD=1; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; die "unknown option: $1" ;;
  esac
done

case "$MODE" in
  agent)
    if [ "$(id -u)" -eq 0 ]; then
      die "--mode agent installs a per-user LaunchAgent and must not run as root (it would create root-owned files in the user's home and target the wrong launchd domain). Run it as the user who will log in, without sudo, or use: sudo $0 --mode daemon --user <username>"
    fi
    : "${HOME:?HOME must be set}"
    PREFIX="${PREFIX:-$HOME/.local/share/watchwall}"
    CONFIG_DIR="${CONFIG_DIR:-$HOME/Library/Application Support/WatchWall}"
    LOG_DIR="${LOG_DIR:-$HOME/Library/Logs/WatchWall}"
    PLIST_DIR="${PLIST_DIR:-$HOME/Library/LaunchAgents}"
    PLIST_TEMPLATE="$SCRIPT_DIR/com.watchwall.hub.plist.template"
    DOMAIN="gui/$(id -u)"
    ;;
  daemon)
    PREFIX="${PREFIX:-/usr/local/opt/watchwall}"
    CONFIG_DIR="${CONFIG_DIR:-/usr/local/etc/watchwall}"
    LOG_DIR="${LOG_DIR:-/var/log/watchwall}"
    PLIST_DIR="${PLIST_DIR:-/Library/LaunchDaemons}"
    PLIST_TEMPLATE="$SCRIPT_DIR/com.watchwall.hub.daemon.plist.template"
    DOMAIN="system"
    RUN_AS_USER="${RUN_AS_USER:-${SUDO_USER:-$(id -un)}}"
    ;;
  *) die "--mode must be 'agent' or 'daemon' (got '$MODE')" ;;
esac

# Paths end up in a bash-sourced env file and an XML plist: reject characters that
# cannot be quoted safely.
check_path_chars() {
  local name="$1" value="$2"
  case "$value" in
    /*) ;;
    *) die "$name must be an absolute path (got '$value')" ;;
  esac
  case "$value" in
    *'"'*|*'$'*|*'`'*|*'\'*|*$'\n'*) die "$name must not contain \", \$, backtick, backslash or newline: $value" ;;
  esac
}
for pair in "prefix:$PREFIX" "config-dir:$CONFIG_DIR" "log-dir:$LOG_DIR" "plist-dir:$PLIST_DIR"; do
  check_path_chars "--${pair%%:*}" "${pair#*:}"
done
if [ "$PREFIX" = "/" ]; then die "--prefix must not be /"; fi
if [ -n "$RUN_AS_USER" ]; then
  case "$RUN_AS_USER" in
    *[!A-Za-z0-9._-]*) die "--user contains unsupported characters: $RUN_AS_USER" ;;
  esac
fi

HOST_ARCH="$(uname -m)"
case "$HOST_ARCH" in
  arm64) HOST_TARGET="aarch64-apple-darwin" ;;
  x86_64) HOST_TARGET="x86_64-apple-darwin" ;;
  *) HOST_TARGET="$HOST_ARCH" ;;
esac

# --- locate the hub binary and bridge ------------------------------------------------
if [ -z "$HUB_BIN" ]; then
  for candidate in \
    "$BUNDLE_ROOT/bin/watchwall-hub" \
    "$BUNDLE_ROOT/local/dist/watchwall-hub-$HOST_TARGET/bin/watchwall-hub"; do
    if [ -f "$candidate" ] && [ -x "$candidate" ]; then HUB_BIN="$candidate"; break; fi
  done
fi
[ -n "$HUB_BIN" ] || die "could not find watchwall-hub; build it with scripts/package-hub-release.sh or pass --hub-bin"
{ [ -f "$HUB_BIN" ] && [ -x "$HUB_BIN" ]; } || die "hub binary is missing or not executable: $HUB_BIN"

if [ -z "$BRIDGE_DIR" ]; then
  for candidate in \
    "$BUNDLE_ROOT/bridge" \
    "$BUNDLE_ROOT/local/dist/watchwall-hub-$HOST_TARGET/bridge"; do
    if [ -f "$candidate/dist/index.js" ]; then BRIDGE_DIR="$candidate"; break; fi
  done
fi
[ -n "$BRIDGE_DIR" ] || die "could not find a built bridge/ (needs dist/index.js); run scripts/package-hub-release.sh or pass --bridge-dir"
[ -f "$BRIDGE_DIR/dist/index.js" ] || die "bridge directory has no dist/index.js: $BRIDGE_DIR"
if [ -n "$(find "$BRIDGE_DIR" -type l ! -exec test -e {} \; -print 2>/dev/null | head -n 1)" ]; then
  die "bridge directory contains broken symlinks: $BRIDGE_DIR"
fi

# --- Node.js ----------------------------------------------------------------------
if [ -z "$NODE_BIN" ]; then
  if command -v node >/dev/null 2>&1; then
    NODE_BIN="$(command -v node)"
  elif [ -x /opt/homebrew/bin/node ]; then
    NODE_BIN=/opt/homebrew/bin/node
  elif [ -x /usr/local/bin/node ]; then
    NODE_BIN=/usr/local/bin/node
  fi
fi
if [ -n "$NODE_BIN" ] && [ -x "$NODE_BIN" ]; then
  node_version="$("$NODE_BIN" --version 2>/dev/null || true)"
  node_major="${node_version#v}"
  node_major="${node_major%%.*}"
  case "$node_major" in
    ''|*[!0-9]*) die "could not determine the Node.js version of $NODE_BIN (got '$node_version')" ;;
  esac
  if [ "$node_major" -lt 20 ]; then
    die "Node.js 20+ is required for the Eufy bridge; $NODE_BIN is $node_version"
  fi
  case "$NODE_BIN" in
    /*) ;;
    *) die "--node-bin must be an absolute path: $NODE_BIN" ;;
  esac
  check_path_chars "--node-bin" "$NODE_BIN"
else
  if [ -n "$NODE_BIN" ]; then warn "node executable not found at $NODE_BIN"; fi
  warn "Node.js 20+ not found. The Eufy bridge will not start until Node is installed and WATCHWALL_BRIDGE_COMMAND is set in hub.env (or node is on the launchd PATH)."
  NODE_BIN=""
fi

# --- daemon sanity ------------------------------------------------------------------
IS_ROOT=0
if [ "$(id -u)" -eq 0 ]; then IS_ROOT=1; fi
if [ "$MODE" = "daemon" ] && [ "$IS_ROOT" -eq 1 ]; then
  [ "$RUN_AS_USER" != "root" ] || warn "running the hub as root is not recommended; pass --user <username>"
  id -u "$RUN_AS_USER" >/dev/null 2>&1 || die "user '$RUN_AS_USER' does not exist"
fi
if [ "$MODE" = "daemon" ] && [ "$IS_ROOT" -eq 0 ] && [ "$NO_LOAD" -eq 0 ] && [ "$DRY_RUN" -eq 0 ]; then
  die "daemon mode needs root to load a LaunchDaemon; re-run with sudo (or use --no-load)"
fi

ENV_FILE="$CONFIG_DIR/hub.env"
DATA_DIR="$CONFIG_DIR/data"
RTSP_FILE="$CONFIG_DIR/rtsp-cameras.json"
PLIST_PATH="$PLIST_DIR/$LABEL.plist"

run() {
  if [ "$DRY_RUN" -eq 1 ]; then
    printf '[dry-run] %s\n' "$*"
  else
    "$@"
  fi
}

# render_template <template> <output> KEY VALUE [KEY VALUE ...]
# Literal (non-regex) placeholder replacement; fails if any __PLACEHOLDER__ survives.
render_template() {
  local template="$1" output="$2"
  shift 2
  local args=() i=0
  while [ "$#" -ge 2 ]; do
    args+=("RT_K$i=$1" "RT_V$i=$2")
    i=$((i + 1))
    shift 2
  done
  args+=("RT_COUNT=$i")
  env "${args[@]}" awk '
    BEGIN { n = ENVIRON["RT_COUNT"] + 0 }
    {
      line = $0
      for (i = 0; i < n; i++) {
        k = ENVIRON["RT_K" i]; v = ENVIRON["RT_V" i]; out = ""
        while ((p = index(line, k)) > 0) {
          out = out substr(line, 1, p - 1) v
          line = substr(line, p + length(k))
        }
        line = out line
      }
      print line
    }' "$template" >"$output"
  if grep -Eq '__[A-Z][A-Z_]*__' "$output"; then
    rm -f "$output"
    die "unreplaced placeholder left while rendering $template"
  fi
}

xml_escape() {
  # sed (not bash substitution) so '&' in replacements behaves the same on bash 3.2 and 5.2+.
  printf '%s' "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' -e 's/"/\&quot;/g' -e "s/'/\&apos;/g"
}

log "WatchWall hub install ($MODE mode)"
log "  prefix:     $PREFIX"
log "  config dir: $CONFIG_DIR"
log "  log dir:    $LOG_DIR"
log "  plist:      $PLIST_PATH"
log "  hub binary: $HUB_BIN"
log "  bridge:     $BRIDGE_DIR"
log "  node:       ${NODE_BIN:-<not found>}"
if [ "$MODE" = "daemon" ]; then log "  run as:     $RUN_AS_USER"; fi

# --- stop a running job before its files are replaced -----------------------------------
# A KeepAlive job would otherwise be restarted by launchd with bridge/ missing mid-upgrade.
if [ "$NO_LOAD" -eq 0 ]; then
  if [ "$DRY_RUN" -eq 1 ]; then
    log "[dry-run] launchctl bootout $DOMAIN/$LABEL (before replacing bin/ and bridge/)"
  else
    launchctl bootout "$DOMAIN/$LABEL" >/dev/null 2>&1 || true
  fi
fi

# --- directories ----------------------------------------------------------------------
# WatchWall only changes permissions/ownership of directories it created (or that carry its
# .watchwall-managed marker). A pre-existing shared directory such as /var/log or
# ~/Library/Logs is used as-is: its mode, owner and bystander files are never touched.
MARKER=".watchwall-managed"

# prepare_dir <managed-var> <dir> <dir-mode> <marker-mode>
prepare_dir() {
  local var="$1" dir="$2" dmode="$3" mmode="$4" managed=0
  if [ -d "$dir" ]; then
    if [ -f "$dir/$MARKER" ]; then managed=1; fi
  else
    managed=1
    run mkdir -p "$dir"
  fi
  if [ "$managed" -eq 1 ]; then
    run chmod "$dmode" "$dir"
    if [ ! -e "$dir/$MARKER" ]; then
      run touch "$dir/$MARKER"
      run chmod "$mmode" "$dir/$MARKER"
    fi
  else
    log "using existing directory $dir (permissions and ownership left unchanged)"
  fi
  printf -v "$var" '%s' "$managed"
}

# --- install files ------------------------------------------------------------------
prepare_dir PREFIX_MANAGED "$PREFIX" 0755 0644
if [ ! -d "$PREFIX/bin" ]; then
  run mkdir -p "$PREFIX/bin"
  run chmod 0755 "$PREFIX/bin"
fi
run install -m 0755 "$HUB_BIN" "$PREFIX/bin/watchwall-hub"
run install -m 0755 "$SCRIPT_DIR/watchwall-hub-launcher.sh" "$PREFIX/bin/watchwall-hub-launcher"
# Replace the bridge atomically-ish: copy next to the target, then swap.
run rm -rf "$PREFIX/bridge.new"
run cp -RP "$BRIDGE_DIR" "$PREFIX/bridge.new"
run rm -rf "$PREFIX/bridge"
run mv "$PREFIX/bridge.new" "$PREFIX/bridge"

prepare_dir CONFIG_MANAGED "$CONFIG_DIR" 0700 0600
run mkdir -p "$DATA_DIR"
run chmod 0700 "$DATA_DIR"
prepare_dir LOG_MANAGED "$LOG_DIR" 0755 0644

if [ -e "$ENV_FILE" ]; then
  log "keeping existing $ENV_FILE (not overwritten)"
  run chmod 0600 "$ENV_FILE"
else
  log "creating $ENV_FILE"
  if [ "$DRY_RUN" -eq 0 ]; then
    (
      umask 077
      render_template "$SCRIPT_DIR/hub.env.example" "$ENV_FILE" \
        __DATA_DIR__ "$DATA_DIR" \
        __RTSP_CAMERAS_FILE__ "$RTSP_FILE" \
        __NODE_BIN__ "$NODE_BIN" \
        __INSTALL_PREFIX__ "$PREFIX"
    )
    chmod 0600 "$ENV_FILE"
  else
    log "[dry-run] render hub.env.example -> $ENV_FILE (0600)"
  fi
fi

run install -m 0600 "$SCRIPT_DIR/rtsp-cameras.example.json" "$CONFIG_DIR/rtsp-cameras.example.json"

# --- ownership (daemon, as root) ----------------------------------------------------
# Hand the service user only WatchWall's own artifacts, never a whole (possibly shared)
# directory. hub.env must be owned by the user the launcher runs as. The prefix stays
# root-owned (read/execute for everyone), so the service cannot rewrite its own binaries.
if [ "$MODE" = "daemon" ] && [ "$IS_ROOT" -eq 1 ]; then
  run chown "$RUN_AS_USER" "$ENV_FILE" "$CONFIG_DIR/rtsp-cameras.example.json"
  run chown -R "$RUN_AS_USER" "$DATA_DIR"
  for log_name in watchwall-hub.stdout.log watchwall-hub.stderr.log; do
    run touch "$LOG_DIR/$log_name"
    run chmod 0640 "$LOG_DIR/$log_name"
    run chown "$RUN_AS_USER" "$LOG_DIR/$log_name"
  done
  if [ "$CONFIG_MANAGED" -eq 1 ]; then
    run chown "$RUN_AS_USER" "$CONFIG_DIR" "$CONFIG_DIR/$MARKER"
  fi
  if [ "$LOG_MANAGED" -eq 1 ]; then
    run chown "$RUN_AS_USER" "$LOG_DIR" "$LOG_DIR/$MARKER"
  fi
fi

# --- plist ----------------------------------------------------------------------------
run mkdir -p "$PLIST_DIR"
if [ "$DRY_RUN" -eq 0 ]; then
  render_template "$PLIST_TEMPLATE" "$PLIST_PATH" \
    __INSTALL_PREFIX__ "$(xml_escape "$PREFIX")" \
    __ENV_FILE__ "$(xml_escape "$ENV_FILE")" \
    __LOG_DIR__ "$(xml_escape "$LOG_DIR")" \
    __RUN_AS_USER__ "$(xml_escape "$RUN_AS_USER")"
  chmod 0644 "$PLIST_PATH"
  if [ "$MODE" = "daemon" ] && [ "$IS_ROOT" -eq 1 ]; then
    chown root:wheel "$PLIST_PATH"
  fi
  if command -v plutil >/dev/null 2>&1; then
    plutil -lint "$PLIST_PATH" >/dev/null || die "rendered plist failed plutil -lint: $PLIST_PATH"
    log "plist OK: $PLIST_PATH"
  else
    warn "plutil not found; skipped plist lint"
  fi
else
  log "[dry-run] render $(basename "$PLIST_TEMPLATE") -> $PLIST_PATH (0644) + plutil -lint"
fi

# --- load -------------------------------------------------------------------------------
if [ "$NO_LOAD" -eq 1 ] || [ "$DRY_RUN" -eq 1 ]; then
  if [ "$DRY_RUN" -eq 1 ]; then
    log "[dry-run] launchctl bootout/bootstrap/kickstart on $DOMAIN/$LABEL"
  else
    log "skipping launchctl (--no-load). Load later with: launchctl bootstrap $DOMAIN \"$PLIST_PATH\""
  fi
else
  attempt=1
  until launchctl bootstrap "$DOMAIN" "$PLIST_PATH"; do
    if [ "$attempt" -ge 5 ]; then die "launchctl bootstrap failed for $PLIST_PATH"; fi
    attempt=$((attempt + 1))
    sleep 1
  done
  launchctl kickstart -k "$DOMAIN/$LABEL"
  log "loaded $DOMAIN/$LABEL"
fi

log ""
log "Done. Edit $ENV_FILE (Eufy credentials, optional WATCHWALL_AUTH_TOKEN), then:"
log "  launchctl kickstart -k $DOMAIN/$LABEL"
log "Logs: $LOG_DIR/watchwall-hub.{stdout,stderr}.log"
