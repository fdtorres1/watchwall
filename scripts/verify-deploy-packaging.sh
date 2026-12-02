#!/usr/bin/env bash
# Offline verification of the launchd deploy kit and packaging scripts.
# Run: ./scripts/ssd-run ./scripts/verify-deploy-packaging.sh
# Never touches launchctl, real HOME, or anything outside a temp sandbox under $TMPDIR.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

PASS=0
FAIL=0
pass() { PASS=$((PASS + 1)); printf '  ok   %s\n' "$*"; }
fail() { FAIL=$((FAIL + 1)); printf '  FAIL %s\n' "$*" >&2; }
check() { # check <description> <command...>
  local desc="$1"
  shift
  if "$@" >/dev/null 2>&1; then pass "$desc"; else fail "$desc"; fi
}
check_not() { # check_not <description> <command...>  (command must fail)
  local desc="$1"
  shift
  if "$@" >/dev/null 2>&1; then fail "$desc"; else pass "$desc"; fi
}
mode_of() {
  local m
  m="$(stat -f '%Lp' "$1" 2>/dev/null || true)"
  case "$m" in ''|*[!0-7]*) m="$(stat -c '%a' "$1")" ;; esac
  printf '%s' "$m"
}
assert_mode() { # assert_mode <path> <expected>
  local actual
  actual="$(mode_of "$1")"
  if [ "$actual" = "$2" ]; then pass "mode $2: ${1#"$SANDBOX"/}"; else fail "mode of ${1#"$SANDBOX"/} is $actual, expected $2"; fi
}

[ -n "${TMPDIR:-}" ] || { echo "error: TMPDIR is unset; run via ./scripts/ssd-run" >&2; exit 1; }
SANDBOX="$(mktemp -d "${TMPDIR%/}/watchwall-deploy-verify.XXXXXX")"
trap 'rm -rf "$SANDBOX"' EXIT

echo "== shell syntax =="
for f in deploy/launchd/*.sh scripts/package-*.sh scripts/verify-deploy-packaging.sh; do
  check "bash -n $f" bash -n "$f"
done

echo "== static checks =="
check "rtsp-cameras.example.json is valid JSON" bash -c '
  if command -v node >/dev/null 2>&1; then node -e "JSON.parse(require(\"fs\").readFileSync(process.argv[1],\"utf8\"))" deploy/launchd/rtsp-cameras.example.json
  else plutil -lint deploy/launchd/rtsp-cameras.example.json; fi'
check "plist templates lint after rendering placeholders" bash -c '
  for t in deploy/launchd/com.watchwall.hub.plist.template deploy/launchd/com.watchwall.hub.daemon.plist.template; do
    sed -e "s#__[A-Z_]*__#x#g" "$t" >"$0/lint.plist" && plutil -lint "$0/lint.plist" || exit 1
  done' "$SANDBOX"
# Every env key in hub.env.example must be a name the hub/bridge actually reads.
for key in $(grep -Eo '^#? ?(WATCHWALL_[A-Z0-9_]+|EUFY_[A-Z_]+)=' deploy/launchd/hub.env.example | tr -d '# =' | sort -u); do
  if grep -rq "$key" crates/hub/src bridge/src; then pass "hub.env.example key is known: $key"; else fail "hub.env.example key not found in hub/bridge source: $key"; fi
done
# Public-repo hygiene for files this slice owns.
LEAK_PATTERN='/Users/|/Volumes/|192\.168\.|\.ts\.net|[^0-9]10\.[0-9]+\.[0-9]+\.[0-9]+'
if grep -RInE "$LEAK_PATTERN" deploy/launchd scripts/package-hub-release.sh scripts/package-macos-app.sh >/dev/null 2>&1; then
  fail "personal paths / private IPs found in deploy files"
  grep -RInE "$LEAK_PATTERN" deploy/launchd scripts/package-hub-release.sh scripts/package-macos-app.sh >&2 || true
else
  pass "no personal paths or private IPs in deploy files"
fi
check "plist templates carry no secret variable names" bash -c \
  '! grep -Eiq "AUTH_TOKEN|EUFY_|PASSWORD|SECRET" deploy/launchd/*.plist.template'
check_not "package-macos-app.sh has no NSAllowsArbitraryLoads" grep -q 'NSAllowsArbitraryLoads' scripts/package-macos-app.sh
check "package-macos-app.sh keeps NSAllowsLocalNetworking" grep -q 'NSAllowsLocalNetworking' scripts/package-macos-app.sh
check_not "package-macos-app.sh does not use deprecated codesign --deep" grep -q -- '--deep' scripts/package-macos-app.sh
check "package-macos-app.sh verifies with codesign --verify --strict" grep -q 'codesign --verify --strict' scripts/package-macos-app.sh
check "package-macos-app.sh uses a numeric CFBundleVersion" bash -c \
  'grep -A1 "<key>CFBundleVersion</key>" scripts/package-macos-app.sh | grep -q "BUILD_VERSION" && grep -q "BUILD_VERSION=\"\${VERSION%%\[-+\]\*}\"" scripts/package-macos-app.sh'

# --- fixtures -----------------------------------------------------------------------------------
FIX="$SANDBOX/fixtures"
mkdir -p "$FIX/bridge/dist" "$FIX/bridge/node_modules"
printf 'console.log("mock bridge");\n' >"$FIX/bridge/dist/index.js"
printf '{"name":"mock-bridge","type":"module","main":"dist/index.js"}\n' >"$FIX/bridge/package.json"
cat >"$FIX/hub" <<'MOCK'
#!/bin/sh
printf 'PID=%s\n' "$$"
printf 'ARGS=%s\n' "$*"
printf 'DATA_DIR=%s\n' "${WATCHWALL_DATA_DIR:-}"
printf 'BRIDGE_COMMAND=%s\n' "${WATCHWALL_BRIDGE_COMMAND:-}"
printf 'BRIDGE_PORT=%s\n' "${WATCHWALL_BRIDGE_PORT:-}"
MOCK
cat >"$FIX/node" <<'MOCK'
#!/bin/sh
echo v20.18.0
MOCK
cat >"$FIX/old-node" <<'MOCK'
#!/bin/sh
echo v18.19.0
MOCK
chmod +x "$FIX/hub" "$FIX/node" "$FIX/old-node"

INSTALL="$ROOT/deploy/launchd/install.sh"
UNINSTALL="$ROOT/deploy/launchd/uninstall.sh"

echo "== help / argument handling =="
check "install.sh --help exits 0" "$INSTALL" --help
check "uninstall.sh --help exits 0" "$UNINSTALL" --help
check_not "install.sh rejects unknown option" "$INSTALL" --bogus
check_not "install.sh rejects bad --mode" "$INSTALL" --mode nope --dry-run --hub-bin "$FIX/hub" --bridge-dir "$FIX/bridge"
check_not "install.sh rejects Node < 20" env HOME="$SANDBOX/home-x" "$INSTALL" --dry-run --hub-bin "$FIX/hub" --bridge-dir "$FIX/bridge" --node-bin "$FIX/old-node"
check_not "install.sh rejects unquotable path characters" env HOME="$SANDBOX/home-x" "$INSTALL" --dry-run --hub-bin "$FIX/hub" --bridge-dir "$FIX/bridge" --node-bin "$FIX/node" --prefix "$SANDBOX/bad\$dir"

run_mode() {
  local mode="$1"
  local base="$SANDBOX/$mode"
  local home="$base/home"
  local prefix="$base/prefix dir/watchwall"
  local config="$base/Application Support/WatchWall"
  local logs="$base/logs"
  local plists="$base/plists"
  local plist="$plists/com.watchwall.hub.plist"
  local extra=()
  mkdir -p "$home"
  if [ "$mode" = "daemon" ]; then extra=(--user _watchwall_test); fi

  local common=(--mode "$mode" --prefix "$prefix" --config-dir "$config" --log-dir "$logs" --plist-dir "$plists"
    --hub-bin "$FIX/hub" --bridge-dir "$FIX/bridge" --node-bin "$FIX/node")

  echo "== $mode mode =="

  # dry-run must not create anything
  env HOME="$home" "$INSTALL" "${common[@]}" ${extra[@]+"${extra[@]}"} --dry-run >/dev/null
  if [ ! -e "$prefix" ] && [ ! -e "$config" ] && [ ! -e "$plist" ]; then pass "$mode: --dry-run changes nothing"; else fail "$mode: --dry-run created files"; fi

  if env HOME="$home" "$INSTALL" "${common[@]}" ${extra[@]+"${extra[@]}"} --no-load >"$base/install.log" 2>&1; then
    pass "$mode: install.sh --no-load succeeds"
  else
    fail "$mode: install.sh --no-load failed"; cat "$base/install.log" >&2
    return
  fi

  check "$mode: hub binary installed 0755" test -x "$prefix/bin/watchwall-hub"
  assert_mode "$prefix/bin/watchwall-hub" 755
  check "$mode: launcher installed" test -x "$prefix/bin/watchwall-hub-launcher"
  assert_mode "$prefix/bin/watchwall-hub-launcher" 755
  check "$mode: bridge copied" test -f "$prefix/bridge/dist/index.js"
  check "$mode: nothing written to fake HOME" bash -c '[ -z "$(ls -A "$0")" ]' "$home"
  assert_mode "$config" 700
  assert_mode "$config/data" 700
  assert_mode "$logs" 755
  check "$mode: marker in newly created prefix" test -f "$prefix/.watchwall-managed"
  check "$mode: marker in newly created config dir" test -f "$config/.watchwall-managed"
  check "$mode: marker in newly created log dir" test -f "$logs/.watchwall-managed"
  assert_mode "$config/hub.env" 600
  assert_mode "$config/rtsp-cameras.example.json" 600
  assert_mode "$plist" 644

  check "$mode: plist passes plutil -lint" plutil -lint "$plist"
  check_not "$mode: plist has no unreplaced placeholders" grep -Eq '__[A-Z_]+__' "$plist"
  check_not "$mode: plist contains no secrets" grep -Eiq 'AUTH_TOKEN|EUFY_|PASSWORD|SECRET|token' "$plist"
  check "$mode: plist label" grep -q '<string>com.watchwall.hub</string>' "$plist"
  check "$mode: plist launcher path (with space) is rendered" grep -Fq "<string>$prefix/bin/watchwall-hub-launcher</string>" "$plist"
  check "$mode: plist env-file path" grep -Fq "<string>$config/hub.env</string>" "$plist"
  if [ "$mode" = "daemon" ]; then
    check "$mode: plist has UserName" grep -q '<string>_watchwall_test</string>' "$plist"
  else
    check_not "$mode: agent plist has no UserName" grep -q '<key>UserName</key>' "$plist"
  fi
  check_not "$mode: hub.env has no unreplaced placeholders" grep -Eq '__[A-Z_]+__' "$config/hub.env"
  check "$mode: hub.env data dir is quoted" grep -Fq "WATCHWALL_DATA_DIR=\"$config/data\"" "$config/hub.env"
  check "$mode: hub.env node command" grep -Fq 'WATCHWALL_BRIDGE_COMMAND="'"$FIX/node"'"' "$config/hub.env"
  check "$mode: hub.env auth token empty by default" grep -q '^WATCHWALL_AUTH_TOKEN=$' "$config/hub.env"

  # idempotency: user edits survive an upgrade
  printf '# VERIFY-MARKER-keep-me\n' >>"$config/hub.env"
  env HOME="$home" "$INSTALL" "${common[@]}" ${extra[@]+"${extra[@]}"} --no-load >/dev/null 2>&1
  check "$mode: re-install preserves existing hub.env" grep -q 'VERIFY-MARKER-keep-me' "$config/hub.env"
  assert_mode "$config/hub.env" 600

  # launcher guard
  local launcher="$prefix/bin/watchwall-hub-launcher"
  local launcher_env=(env -i PATH="/usr/bin:/bin" HOME="$home" WATCHWALL_ENV_FILE="$config/hub.env" WATCHWALL_HUB_BIN="$prefix/bin/watchwall-hub")
  chmod 644 "$config/hub.env"
  if "${launcher_env[@]}" "$launcher" --should-not-run >"$base/launcher-bad.out" 2>"$base/launcher-bad.err"; then
    fail "$mode: launcher must refuse a 644 env file"
  else
    pass "$mode: launcher refuses a 644 env file"
  fi
  check "$mode: launcher error says chmod 600" grep -q 'chmod 600' "$base/launcher-bad.err"
  check_not "$mode: launcher did not start hub on bad perms" grep -q 'PID=' "$base/launcher-bad.out"

  chmod 600 "$config/hub.env"
  # launcher also refuses an env file owned by another uid (simulated with a fake `id`)
  mkdir -p "$base/fake-id"
  cat >"$base/fake-id/id" <<'MOCK'
#!/bin/sh
case "$1" in -u) echo 4242 ;; *) exec /usr/bin/id "$@" ;; esac
MOCK
  chmod +x "$base/fake-id/id"
  if env -i PATH="$base/fake-id:/usr/bin:/bin" HOME="$home" WATCHWALL_ENV_FILE="$config/hub.env" WATCHWALL_HUB_BIN="$prefix/bin/watchwall-hub" \
    "$launcher" --should-not-run >"$base/launcher-owner.out" 2>"$base/launcher-owner.err"; then
    fail "$mode: launcher must refuse an env file owned by another uid"
  else
    pass "$mode: launcher refuses an env file owned by another uid"
  fi
  check "$mode: launcher owner error says chown" grep -q 'chown' "$base/launcher-owner.err"
  check_not "$mode: launcher did not start hub on wrong owner" grep -q 'PID=' "$base/launcher-owner.out"
  chmod 755 "$config/data"
  "${launcher_env[@]}" "$launcher" serve "arg with space" >"$base/launcher-ok.out" 2>"$base/launcher-ok.err" &
  local launcher_pid=$!
  if wait "$launcher_pid"; then pass "$mode: launcher runs with a 600 env file"; else fail "$mode: launcher failed with a 600 env file"; cat "$base/launcher-ok.err" >&2; fi
  check "$mode: launcher passes args through" grep -Fxq 'ARGS=serve arg with space' "$base/launcher-ok.out"
  check "$mode: launcher exec'd the hub (same PID)" grep -Fxq "PID=$launcher_pid" "$base/launcher-ok.out"
  check "$mode: launcher exports data dir with space" grep -Fxq "DATA_DIR=$config/data" "$base/launcher-ok.out"
  check "$mode: launcher exports bridge command from env file" grep -Fxq "BRIDGE_COMMAND=$FIX/node" "$base/launcher-ok.out"
  assert_mode "$config/data" 700

  # launcher auto-detects node when WATCHWALL_BRIDGE_COMMAND is empty
  sed -e 's#^WATCHWALL_BRIDGE_COMMAND=.*#WATCHWALL_BRIDGE_COMMAND=""#' "$config/hub.env" >"$base/hub-empty-node.env"
  chmod 600 "$base/hub-empty-node.env"
  mkdir -p "$base/fake-bin"
  cp "$FIX/node" "$base/fake-bin/node"
  env -i PATH="$base/fake-bin:/usr/bin:/bin" HOME="$home" WATCHWALL_ENV_FILE="$base/hub-empty-node.env" \
    WATCHWALL_HUB_BIN="$prefix/bin/watchwall-hub" "$launcher" >"$base/launcher-node.out" 2>/dev/null || true
  check "$mode: launcher auto-detects node when command is empty" grep -Fxq "BRIDGE_COMMAND=$base/fake-bin/node" "$base/launcher-node.out"

  # uninstall
  check_not "$mode: uninstall refuses unsafe prefix /" "$UNINSTALL" --mode "$mode" --prefix / --no-unload --dry-run
  if env HOME="$home" "$UNINSTALL" --mode "$mode" --prefix "$prefix" --config-dir "$config" --log-dir "$logs" --plist-dir "$plists" --no-unload >/dev/null 2>&1; then
    pass "$mode: uninstall.sh --no-unload succeeds"
  else
    fail "$mode: uninstall.sh --no-unload failed"
  fi
  check_not "$mode: uninstall removed prefix" test -e "$prefix"
  check_not "$mode: uninstall removed plist" test -e "$plist"
  check "$mode: uninstall preserved config dir" test -f "$config/hub.env"
  check "$mode: uninstall preserved log dir" test -d "$logs"

  if env HOME="$home" "$UNINSTALL" --mode "$mode" --prefix "$prefix" --config-dir "$config" --log-dir "$logs" --plist-dir "$plists" --no-unload --purge-data >/dev/null 2>&1; then
    pass "$mode: uninstall.sh --purge-data succeeds (idempotent)"
  else
    fail "$mode: uninstall.sh --purge-data failed"
  fi
  check_not "$mode: purge removed config dir" test -e "$config"
  check_not "$mode: purge removed log dir" test -e "$logs"
}

run_mode agent
run_mode daemon

# --- shared (pre-existing) directories with bystander files ---------------------------------------
echo "== shared directories with bystander files =="
SH="$SANDBOX/shared"
SH_HOME="$SH/home"
SH_PREFIX="$SH/opt"
SH_CONFIG="$SH/etc"
SH_LOGS="$SH/var-log"
SH_PLISTS="$SH/plists"
mkdir -p "$SH_HOME" "$SH_PREFIX" "$SH_CONFIG/other-app" "$SH_LOGS"
chmod 775 "$SH_PREFIX" "$SH_LOGS"
chmod 755 "$SH_CONFIG"
printf 'keep\n' >"$SH_PREFIX/bystander.txt"; chmod 664 "$SH_PREFIX/bystander.txt"
printf 'keep\n' >"$SH_CONFIG/bystander.conf"; chmod 644 "$SH_CONFIG/bystander.conf"
printf 'keep\n' >"$SH_CONFIG/other-app/settings"; chmod 640 "$SH_CONFIG/other-app/settings"
printf 'keep\n' >"$SH_LOGS/system.log"; chmod 640 "$SH_LOGS/system.log"
SH_COMMON=(--mode agent --prefix "$SH_PREFIX" --config-dir "$SH_CONFIG" --log-dir "$SH_LOGS" --plist-dir "$SH_PLISTS"
  --hub-bin "$FIX/hub" --bridge-dir "$FIX/bridge" --node-bin "$FIX/node")

if env HOME="$SH_HOME" "$INSTALL" "${SH_COMMON[@]}" --no-load >"$SH/install.log" 2>&1; then
  pass "shared: install into pre-existing directories succeeds"
else
  fail "shared: install into pre-existing directories failed"; cat "$SH/install.log" >&2
fi
env HOME="$SH_HOME" "$INSTALL" "${SH_COMMON[@]}" --no-load >/dev/null 2>&1 || fail "shared: re-install failed"
assert_mode "$SH_PREFIX" 775
assert_mode "$SH_CONFIG" 755
assert_mode "$SH_LOGS" 775
assert_mode "$SH_PREFIX/bystander.txt" 664
assert_mode "$SH_CONFIG/bystander.conf" 644
assert_mode "$SH_CONFIG/other-app/settings" 640
assert_mode "$SH_LOGS/system.log" 640
for d in "$SH_PREFIX" "$SH_CONFIG" "$SH_LOGS"; do
  check_not "shared: no .watchwall-managed marker in ${d#"$SANDBOX"/}" test -e "$d/.watchwall-managed"
done
check "shared: hub.env installed 0600 in shared config dir" test -f "$SH_CONFIG/hub.env"
assert_mode "$SH_CONFIG/hub.env" 600
assert_mode "$SH_CONFIG/data" 700
check "shared: hub installed in shared prefix" test -x "$SH_PREFIX/bin/watchwall-hub"

if env HOME="$SH_HOME" "$UNINSTALL" --mode agent --prefix "$SH_PREFIX" --config-dir "$SH_CONFIG" --log-dir "$SH_LOGS" --plist-dir "$SH_PLISTS" --no-unload --purge-data >"$SH/uninstall.log" 2>&1; then
  pass "shared: uninstall --no-unload --purge-data succeeds"
else
  fail "shared: uninstall --no-unload --purge-data failed"; cat "$SH/uninstall.log" >&2
fi
for d in "$SH_PREFIX" "$SH_CONFIG" "$SH_LOGS"; do
  check "shared: directory kept: ${d#"$SANDBOX"/}" test -d "$d"
done
check "shared: prefix bystander untouched" grep -Fxq keep "$SH_PREFIX/bystander.txt"
check "shared: config bystander untouched" grep -Fxq keep "$SH_CONFIG/bystander.conf"
check "shared: nested bystander untouched" grep -Fxq keep "$SH_CONFIG/other-app/settings"
check "shared: log bystander untouched" grep -Fxq keep "$SH_LOGS/system.log"
assert_mode "$SH_PREFIX/bystander.txt" 664
assert_mode "$SH_CONFIG/bystander.conf" 644
assert_mode "$SH_LOGS/system.log" 640
check_not "shared: purge removed hub.env" test -e "$SH_CONFIG/hub.env"
check_not "shared: purge removed data dir" test -e "$SH_CONFIG/data"
check_not "shared: purge removed rtsp example" test -e "$SH_CONFIG/rtsp-cameras.example.json"
check_not "shared: uninstall removed hub binary" test -e "$SH_PREFIX/bin/watchwall-hub"
check_not "shared: uninstall removed bridge" test -e "$SH_PREFIX/bridge"
check_not "shared: uninstall removed empty bin dir" test -e "$SH_PREFIX/bin"

# uninstall --dry-run against real shared paths must never plan to delete the shared directories
UN_DRY="$SANDBOX/uninstall-dry.out"
if env HOME="$SH_HOME" "$UNINSTALL" --mode daemon --prefix "$SH/dry-prefix" --config-dir /usr/local/etc --log-dir /var/log --plist-dir "$SH_PLISTS" --purge-data --dry-run --no-unload >"$UN_DRY" 2>&1; then
  pass "uninstall --dry-run on shared /usr/local/etc and /var/log succeeds"
else
  fail "uninstall --dry-run on shared /usr/local/etc and /var/log failed"; cat "$UN_DRY" >&2
fi
check_not "uninstall dry-run never removes /usr/local/etc" grep -Eq 'rm .*/usr/local/etc( |$)' "$UN_DRY"
check_not "uninstall dry-run never removes /var/log" grep -Eq 'rm .*/var/log( |$)' "$UN_DRY"
check_not "uninstall dry-run has no rm -rf /usr/local/etc" grep -Fq 'rm -rf /usr/local/etc' "$UN_DRY"
check_not "uninstall dry-run has no rm -rf /var/log" grep -Fq 'rm -rf /var/log' "$UN_DRY"

# agent mode refuses root; daemon install as root only chowns WatchWall's own artifacts
mkdir -p "$SH/fake-root"
cat >"$SH/fake-root/id" <<'MOCK'
#!/bin/sh
case "$1" in -u) echo 0 ;; -un) echo root ;; *) exec /usr/bin/id "$@" ;; esac
MOCK
chmod +x "$SH/fake-root/id"
if env PATH="$SH/fake-root:$PATH" HOME="$SH_HOME" "$INSTALL" --mode agent --dry-run --hub-bin "$FIX/hub" --bridge-dir "$FIX/bridge" --node-bin "$FIX/node" >"$SH/root-agent.out" 2>"$SH/root-agent.err"; then
  fail "install.sh --mode agent must refuse to run as root"
else
  pass "install.sh --mode agent refuses to run as root"
fi
check "root agent refusal explains daemon mode" grep -q -- '--mode daemon' "$SH/root-agent.err"

ROOT_DRY="$SANDBOX/root-daemon-dry.out"
env PATH="$SH/fake-root:$PATH" HOME="$SH_HOME" "$INSTALL" --mode daemon --user _watchwall_test --prefix "$SH/dry-prefix" \
  --config-dir /etc --log-dir /var/log --plist-dir "$SH_PLISTS" --hub-bin "$FIX/hub" --bridge-dir "$FIX/bridge" \
  --node-bin "$FIX/node" --dry-run >"$ROOT_DRY" 2>&1 || fail "root daemon dry-run against shared dirs failed"
check_not "root daemon install never chmods/chowns shared /etc or /var/log" grep -Eq '(chmod|chown)[^/]* (/etc|/var/log)( |$)' "$ROOT_DRY"
check_not "root daemon install never writes a marker into shared dirs" grep -Eq '/(etc|var/log)/\.watchwall-managed' "$ROOT_DRY"
check "root daemon install chowns hub.env to the service user" grep -Fq 'chown _watchwall_test /etc/hub.env' "$ROOT_DRY"
check "root daemon install chowns only WatchWall's data dir" grep -Fq 'chown -R _watchwall_test /etc/data' "$ROOT_DRY"
check "root daemon install precreates log files 0640 for the service user" grep -Fq 'chown _watchwall_test /var/log/watchwall-hub.stdout.log' "$ROOT_DRY"

echo
echo "passed: $PASS  failed: $FAIL"
if [ "$FAIL" -ne 0 ]; then exit 1; fi
