#!/usr/bin/env bash
# Package the WatchWall hub + Eufy bridge + launchd deploy kit for a macOS host.
# Default target is Intel (x86_64-apple-darwin); aarch64-apple-darwin is also supported.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

usage() {
  cat <<'USAGE'
Usage: scripts/package-hub-release.sh [--target <rust-target>] [--out-dir <dir>] [--skip-tarball] [-h|--help]

  --target <triple>  x86_64-apple-darwin (default) or aarch64-apple-darwin
  --out-dir <dir>    output directory (default: <repo>/local/dist)
  --skip-tarball     stage the directory only; skip .tar.gz and .sha256

Produces <out-dir>/watchwall-hub-<target>/ (+ .tar.gz and .tar.gz.sha256).
All Cargo/Node work runs through ./scripts/ssd-run with MACOSX_DEPLOYMENT_TARGET=15.0.
USAGE
}

log() { printf '==> %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

TARGET="x86_64-apple-darwin"
OUT_DIR="$ROOT/local/dist"
SKIP_TARBALL=0

while [ "$#" -gt 0 ]; do
  case "$1" in
    --target) [ "$#" -ge 2 ] || die "--target needs a value"; TARGET="$2"; shift 2 ;;
    --out-dir) [ "$#" -ge 2 ] || die "--out-dir needs a value"; OUT_DIR="$2"; shift 2 ;;
    --skip-tarball) SKIP_TARBALL=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; die "unknown option: $1" ;;
  esac
done

case "$TARGET" in
  x86_64-apple-darwin) EXPECT_ARCH="x86_64"; NPM_CPU="x64" ;;
  aarch64-apple-darwin) EXPECT_ARCH="arm64"; NPM_CPU="arm64" ;;
  *) die "unsupported --target '$TARGET' (use x86_64-apple-darwin or aarch64-apple-darwin)" ;;
esac

mkdir -p "$OUT_DIR"
OUT_DIR="$(cd "$OUT_DIR" && pwd)"
NAME="watchwall-hub-$TARGET"
STAGE="$OUT_DIR/$NAME"
case "$STAGE" in
  ""|"/"|"$HOME"|"$HOME/") die "refusing unsafe staging directory: '$STAGE'" ;;
esac

# --- build the hub ------------------------------------------------------------------
log "Building watchwall-hub for $TARGET (macOS 15.0 deployment target)"
MACOSX_DEPLOYMENT_TARGET=15.0 ./scripts/ssd-run cargo build --release --target "$TARGET" -p watchwall-hub

CARGO_TARGET_DIR_RESOLVED="$(./scripts/ssd-run bash -c 'printf %s "$CARGO_TARGET_DIR"')"
HUB_BIN_BUILT="$CARGO_TARGET_DIR_RESOLVED/$TARGET/release/watchwall-hub"
[ -x "$HUB_BIN_BUILT" ] || die "built hub binary not found: $HUB_BIN_BUILT"
if command -v lipo >/dev/null 2>&1; then
  ARCHS="$(lipo -archs "$HUB_BIN_BUILT")"
  [ "$ARCHS" = "$EXPECT_ARCH" ] || die "hub binary archs are '$ARCHS', expected '$EXPECT_ARCH'"
  log "hub binary architecture: $ARCHS"
else
  printf 'warning: lipo not found; skipping architecture check\n' >&2
fi

# --- build the bridge ---------------------------------------------------------------
# bash -lc may reset PATH on macOS; make sure common Node install locations are visible.
BRIDGE_PATH_FIX='export PATH="$PATH:/opt/homebrew/bin:/usr/local/bin"'
if [ ! -d "$ROOT/bridge/node_modules" ]; then
  log "Installing bridge dependencies (npm ci)"
  ./scripts/ssd-run bash -lc "$BRIDGE_PATH_FIX; cd bridge && npm ci"
fi
log "Building bridge (npm run build)"
./scripts/ssd-run bash -lc "$BRIDGE_PATH_FIX; cd bridge && npm run build"
BRIDGE_DIST="$ROOT/local/bridge/dist"
[ -f "$BRIDGE_DIST/index.js" ] || die "bridge build output missing: $BRIDGE_DIST/index.js"

# --- stage ------------------------------------------------------------------------------
log "Staging $STAGE"
rm -rf "$STAGE"
mkdir -p "$STAGE/bin" "$STAGE/bridge" "$STAGE/deploy/launchd"

install -m 0755 "$HUB_BIN_BUILT" "$STAGE/bin/watchwall-hub"

# Self-contained bridge: dist + rewritten package.json + lockfile + production node_modules.
cp -R "$BRIDGE_DIST" "$STAGE/bridge/dist"
sed 's#"main": *"[^"]*"#"main": "dist/index.js"#' "$ROOT/bridge/package.json" >"$STAGE/bridge/package.json"
grep -q '"main": "dist/index.js"' "$STAGE/bridge/package.json" || die "failed to rewrite \"main\" in staged bridge/package.json"
grep -q '"type": "module"' "$STAGE/bridge/package.json" || die "staged bridge/package.json lost \"type\": \"module\""
cp "$ROOT/bridge/package-lock.json" "$STAGE/bridge/package-lock.json"

log "Installing production bridge dependencies into the staged bridge/"
./scripts/ssd-run bash -lc "$BRIDGE_PATH_FIX; cd \"\$1\" && npm ci --omit=dev --ignore-scripts --os=darwin --cpu=$NPM_CPU" _ "$STAGE/bridge"

# Deploy kit (everything except .gitkeep placeholders).
(
  cd "$ROOT/deploy/launchd"
  find . -type f ! -name .gitkeep -print0 | while IFS= read -r -d '' file; do
    mkdir -p "$STAGE/deploy/launchd/$(dirname "$file")"
    cp -p "$file" "$STAGE/deploy/launchd/$file"
  done
)
[ -f "$STAGE/deploy/launchd/install.sh" ] || die "deploy/launchd/install.sh missing from stage"

[ ! -f "$ROOT/LICENSE" ] || cp "$ROOT/LICENSE" "$STAGE/LICENSE"

# --- verify the staged tree -----------------------------------------------------------
BROKEN="$(find "$STAGE" -type l ! -exec test -e {} \; -print)"
[ -z "$BROKEN" ] || die "broken symlinks in staged bundle:
$BROKEN"
ABS_LINKS=""
while IFS= read -r link; do
  [ -n "$link" ] || continue
  case "$(readlink "$link")" in
    /*) ABS_LINKS="$ABS_LINKS$link
" ;;
  esac
done < <(find "$STAGE" -type l -print)
[ -z "$ABS_LINKS" ] || die "absolute symlinks (not relocatable) in staged bundle:
$ABS_LINKS"

# Native modules, if any, must match the target architecture.
if command -v lipo >/dev/null 2>&1; then
  while IFS= read -r native; do
    [ -n "$native" ] || continue
    archs="$(lipo -archs "$native" 2>/dev/null || true)"
    case " $archs " in
      *" $EXPECT_ARCH "*) ;;
      *) die "native module $native has archs '$archs', expected $EXPECT_ARCH" ;;
    esac
  done < <(find "$STAGE/bridge/node_modules" -type f \( -name '*.node' -o -name '*.dylib' \) -print)
fi

log "Staged bridge sanity check"
./scripts/ssd-run bash -lc "$BRIDGE_PATH_FIX; cd \"\$1\" && node --check dist/index.js && node -e \"import('eufy-security-client').then(()=>process.exit(0),e=>{console.error(e);process.exit(1)})\"" _ "$STAGE/bridge"

# --- checksums + tarball ------------------------------------------------------------------
log "Writing SHA256SUMS.txt"
(
  cd "$STAGE"
  find . -type f ! -name SHA256SUMS.txt -print0 | LC_ALL=C sort -z | xargs -0 shasum -a 256 >SHA256SUMS.txt
)

if [ "$SKIP_TARBALL" -eq 0 ]; then
  log "Creating $NAME.tar.gz"
  rm -f "$OUT_DIR/$NAME.tar.gz" "$OUT_DIR/$NAME.tar.gz.sha256"
  COPYFILE_DISABLE=1 tar -C "$OUT_DIR" -czf "$OUT_DIR/$NAME.tar.gz" "$NAME"
  (cd "$OUT_DIR" && shasum -a 256 "$NAME.tar.gz" >"$NAME.tar.gz.sha256")
fi

log "Done: $STAGE"
if [ "$SKIP_TARBALL" -eq 0 ]; then log "      $OUT_DIR/$NAME.tar.gz"; fi
