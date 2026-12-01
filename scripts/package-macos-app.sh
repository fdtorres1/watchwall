#!/usr/bin/env bash
# Build the Universal (arm64 + x86_64) WatchWall macOS app bundle and zip it.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

usage() {
  cat <<'USAGE'
Usage: scripts/package-macos-app.sh [options]

  --out-dir <dir>      output directory (default: <repo>/local/dist)
  --version <semver>   app version (default: workspace version from Cargo.toml)
  --sign <identity>    codesign identity (default: "-" = ad-hoc)
  --no-sign            skip code signing
  --skip-zip           do not create the .zip / .sha256
  -h, --help           show this help

Produces <out-dir>/WatchWall.app and WatchWall-<version>-universal-macos.zip (+ .sha256).
Builds with MACOSX_DEPLOYMENT_TARGET=15.0 through ./scripts/ssd-run.
USAGE
}

log() { printf '==> %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

OUT_DIR="$ROOT/local/dist"
VERSION=""
SIGN_IDENTITY="-"
DO_SIGN=1
DO_ZIP=1

while [ "$#" -gt 0 ]; do
  case "$1" in
    --out-dir) [ "$#" -ge 2 ] || die "--out-dir needs a value"; OUT_DIR="$2"; shift 2 ;;
    --version) [ "$#" -ge 2 ] || die "--version needs a value"; VERSION="$2"; shift 2 ;;
    --sign) [ "$#" -ge 2 ] || die "--sign needs a value"; SIGN_IDENTITY="$2"; shift 2 ;;
    --no-sign) DO_SIGN=0; shift ;;
    --skip-zip) DO_ZIP=0; shift ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; die "unknown option: $1" ;;
  esac
done

if [ -z "$VERSION" ]; then
  VERSION="$(sed -n '/^\[workspace\.package\]/,/^\[/{s/^version *= *"\(.*\)".*/\1/p;}' Cargo.toml | head -n 1)"
  [ -n "$VERSION" ] || die "could not read the workspace version from Cargo.toml; pass --version"
fi
case "$VERSION" in
  [0-9]*) ;;
  *) die "--version must start with a digit (got '$VERSION')" ;;
esac
case "$VERSION" in
  *[!0-9A-Za-z.+-]*) die "--version contains unsupported characters: $VERSION" ;;
esac
# CFBundleVersion must be numeric (dot-separated integers): drop any -prerelease / +build suffix.
# CFBundleShortVersionString keeps the full --version.
BUILD_VERSION="${VERSION%%[-+]*}"
case "$BUILD_VERSION" in
  ''|*[!0-9.]*|.*|*.|*..*) die "--version must begin with a numeric x.y.z core (got '$VERSION')" ;;
esac

mkdir -p "$OUT_DIR"
OUT_DIR="$(cd "$OUT_DIR" && pwd)"
APP="$OUT_DIR/WatchWall.app"
ZIP_NAME="WatchWall-$VERSION-universal-macos.zip"

# --- build ----------------------------------------------------------------------------------
SWIFT_FLAGS='-c release --arch arm64 --arch x86_64 --scratch-path "$SWIFTPM_SCRATCH_PATH" --cache-path "$SWIFTPM_CACHE_PATH"'

log "Building Universal WatchWallApp (arm64 + x86_64, macOS 15.0 deployment target)"
MACOSX_DEPLOYMENT_TARGET=15.0 ./scripts/ssd-run bash -lc "swift build --package-path apps/macos $SWIFT_FLAGS --product WatchWallApp"

BIN_PATH="$(MACOSX_DEPLOYMENT_TARGET=15.0 ./scripts/ssd-run bash -lc "swift build --package-path apps/macos $SWIFT_FLAGS --show-bin-path" | tail -n 1)"
BUILT_BIN="$BIN_PATH/WatchWallApp"
[ -x "$BUILT_BIN" ] || die "built executable not found: $BUILT_BIN"

ARCHS="$(lipo -archs "$BUILT_BIN")"
case " $ARCHS " in
  *" arm64 "*) ;;
  *) die "executable is missing arm64 (archs: $ARCHS)" ;;
esac
case " $ARCHS " in
  *" x86_64 "*) ;;
  *) die "executable is missing x86_64 (archs: $ARCHS)" ;;
esac
log "executable architectures: $ARCHS"

# --- assemble the bundle -----------------------------------------------------------------------
log "Assembling $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
install -m 0755 "$BUILT_BIN" "$APP/Contents/MacOS/WatchWallApp"
printf 'APPL????' >"$APP/Contents/PkgInfo"

cat >"$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key>
    <string>com.watchwall.macos</string>
    <key>CFBundleName</key>
    <string>WatchWall</string>
    <key>CFBundleDisplayName</key>
    <string>WatchWall</string>
    <key>CFBundleExecutable</key>
    <string>WatchWallApp</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleShortVersionString</key>
    <string>$VERSION</string>
    <key>CFBundleVersion</key>
    <string>$BUILD_VERSION</string>
    <key>LSMinimumSystemVersion</key>
    <string>15.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSPrincipalClass</key>
    <string>NSApplication</string>
    <key>NSLocalNetworkUsageDescription</key>
    <string>WatchWall connects to your WatchWall hub on the local network or over your VPN.</string>
    <key>NSAppTransportSecurity</key>
    <dict>
        <key>NSAllowsLocalNetworking</key>
        <true/>
    </dict>
</dict>
</plist>
PLIST
plutil -lint "$APP/Contents/Info.plist"

# --- sign -----------------------------------------------------------------------------------------
if [ "$DO_SIGN" -eq 1 ]; then
  log "Signing with identity '$SIGN_IDENTITY'"
  # The bundle holds a single Mach-O and no nested code, so the bundle is signed directly.
  SIGN_ARGS=(--force --sign "$SIGN_IDENTITY")
  if [ "$SIGN_IDENTITY" != "-" ]; then SIGN_ARGS+=(--options runtime --timestamp); fi
  codesign "${SIGN_ARGS[@]}" "$APP"
  codesign --verify --strict "$APP"
else
  log "Skipping code signing (--no-sign)"
fi

# --- zip --------------------------------------------------------------------------------------------
if [ "$DO_ZIP" -eq 1 ]; then
  log "Creating $ZIP_NAME"
  rm -f "$OUT_DIR/$ZIP_NAME" "$OUT_DIR/$ZIP_NAME.sha256"
  ditto -c -k --sequesterRsrc --keepParent "$APP" "$OUT_DIR/$ZIP_NAME"
  (cd "$OUT_DIR" && shasum -a 256 "$ZIP_NAME" >"$ZIP_NAME.sha256")
fi

log "Done: $APP"
if [ "$DO_ZIP" -eq 1 ]; then log "      $OUT_DIR/$ZIP_NAME"; fi
