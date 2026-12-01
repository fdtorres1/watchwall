#!/usr/bin/env bash
set -euo pipefail

if git rev-parse --git-common-dir >/dev/null 2>&1; then
  GIT_COMMON_DIR="$(git rev-parse --path-format=absolute --git-common-dir)"
  MAIN_ROOT="$(dirname "$GIT_COMMON_DIR")"
else
  MAIN_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fi

_PRESET_REQUIRED_VOLUME="${WATCHWALL_REQUIRED_VOLUME-}"
_HAS_PRESET_REQUIRED_VOLUME="${WATCHWALL_REQUIRED_VOLUME+set}"

if [ -f "$MAIN_ROOT/.watchwall-local.env" ]; then
  set -a
  # shellcheck source=/dev/null
  source "$MAIN_ROOT/.watchwall-local.env"
  set +a
fi

if [ "$_HAS_PRESET_REQUIRED_VOLUME" = "set" ]; then
  WATCHWALL_REQUIRED_VOLUME="$_PRESET_REQUIRED_VOLUME"
fi

if [ -n "${WATCHWALL_REQUIRED_VOLUME:-}" ]; then
  if [ ! -d "$WATCHWALL_REQUIRED_VOLUME" ]; then
    echo "error: required build volume $WATCHWALL_REQUIRED_VOLUME is not mounted." >&2
    exit 1
  fi
  case "$MAIN_ROOT" in
    "$WATCHWALL_REQUIRED_VOLUME"/*) ;;
    *)
      echo "error: repository root ($MAIN_ROOT) is not under required volume $WATCHWALL_REQUIRED_VOLUME." >&2
      exit 1
      ;;
  esac
fi

LOCAL_DIR="${WATCHWALL_BUILD_ROOT:-$MAIN_ROOT/local}"

mkdir -p \
  "$LOCAL_DIR/target" \
  "$LOCAL_DIR/tmp" \
  "$LOCAL_DIR/cache/npm" \
  "$LOCAL_DIR/cache/pnpm-store" \
  "$LOCAL_DIR/xcode/DerivedData" \
  "$LOCAL_DIR/swiftpm/cache" \
  "$LOCAL_DIR/swiftpm/build" \
  "$LOCAL_DIR/clang-module-cache" \
  "$LOCAL_DIR/data" \
  "$LOCAL_DIR/bridge/dist" \
  "$LOCAL_DIR/bridge/test-out"

CURRENT_ROOT="$(pwd -P)"
CANONICAL_MAIN_ROOT="$(cd "$MAIN_ROOT" && pwd -P)"

if [ "$CURRENT_ROOT" != "$CANONICAL_MAIN_ROOT" ]; then
  if [ -f "$MAIN_ROOT/.env" ] && [ ! -e .env ]; then
    cp "$MAIN_ROOT/.env" .env
  fi
  if [ -f "$MAIN_ROOT/.watchwall-local.env" ] && [ ! -e .watchwall-local.env ]; then
    cp "$MAIN_ROOT/.watchwall-local.env" .watchwall-local.env
  fi
  if [ ! -e local ]; then
    ln -s "$LOCAL_DIR" local
  fi
fi

echo "Worktree ready. Shared build caches linked from $MAIN_ROOT/local."
