# AGENTS.md — WatchWall

This is the public `fdtorres1/watchwall` repository (MIT).
**WatchWall** is a fast native macOS multi-camera viewer and always-on local Rust media hub for Eufy Security cameras (Universal `arm64` + `x86_64`, macOS 15.0+).

---

## Start Here (Every Thread)

Before doing non-trivial work, read:
1. [`docs/ACTIVE_CONTEXT.md`](docs/ACTIVE_CONTEXT.md) — current milestone, open/active issues, toolchain baseline, and immediate next actions.
2. [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md) — 3-layer Rust Hub + isolated Node Eufy sidecar + Universal SwiftUI/VideoToolbox client contracts.
3. [`docs/WORKFLOW.md`](docs/WORKFLOW.md) — required GitHub Issue ↔ T3 Thread ↔ Git Worktree ↔ PR workflow and delegation playbook.
4. [`docs/DECISIONS.md`](docs/DECISIONS.md) — durable architectural choices (do not relitigate settled decisions without explicit owner sign-off).
5. [`docs/ROADMAP.md`](docs/ROADMAP.md) — milestone breakdown and dependency order.

---

## Storage & SSD-Only Build Rules

- **Never bloat the internal system disk.** Keep all build outputs, caches, and temp directories inside the repo's shared `local/` directory (and symlinked across git worktrees via `./scripts/worktree-setup.sh`).
- **Always invoke Cargo, Node, SwiftPM, and `xcodebuild` through `./scripts/ssd-run <cmd>`.**
  - `./scripts/ssd-run` sets and creates `CARGO_TARGET_DIR`, `TMPDIR`, `npm_config_cache`, `PNPM_STORE_DIR`, `XCODE_DERIVED_DATA_PATH`, `SWIFTPM_CACHE_PATH`, `SWIFTPM_SCRATCH_PATH`, and `CLANG_MODULE_CACHE_PATH` under `<main-repo>/local/`.
  - For Xcode / Swift builds, always pass the exported SSD paths explicitly:
    - `xcodebuild ... -derivedDataPath "$XCODE_DERIVED_DATA_PATH" -clonedSourcePackagesDirPath "$SWIFTPM_CACHE_PATH"`
    - `swift build --scratch-path "$SWIFTPM_SCRATCH_PATH" --cache-path "$SWIFTPM_CACHE_PATH"`
- **Fail-closed external volume guard:** Locally, configure `WATCHWALL_REQUIRED_VOLUME` inside the untracked, gitignored `.watchwall-local.env` file. When set, `./scripts/ssd-run` and `./scripts/worktree-setup.sh` refuse to run if that volume is unmounted or if the checkout is outside it. Never commit `.watchwall-local.env` or personal volume paths into git.

---

## Mandatory Work Method (Issues ↔ Worktrees ↔ Threads ↔ PRs)

1. **One GitHub Issue = One T3 Thread = One Git Worktree = One Pull Request.**
   - Never commit feature work directly to `main`.
   - Always work inside a dedicated T3 worktree branched from `origin/main` (`feat/issue-<N>-<short-slug>`, `fix/issue-<N>-<short-slug>`, or `chore/issue-<N>-<short-slug>`).
   - Link the active GitHub Issue (`link_issue`) at thread start and link every PR you create or push to (`link_pull_request`).
2. **Keep `main` green and clean.**
   - Target Rust MSRV **`1.82.0`** (`edition = "2021"`, `rust-version = "1.82"`).
   - Run all relevant checks via `./scripts/ssd-run` before opening or marking a PR ready:
     ```bash
     ./scripts/ssd-run cargo fmt --all -- --check
     ./scripts/ssd-run cargo clippy --workspace --all-targets -- -D warnings
     ./scripts/ssd-run cargo test --workspace
     ```
   - Include `Closes #<N>` in the PR description so merging automatically closes the GitHub Issue.
   - **Default merge method: merge commit (`--merge`).** Merge PRs with a merge commit by default to preserve full commit history and PR boundaries on `main`; do not squash-merge unless explicitly requested by the owner.
3. **Document with every meaningful change.**
   - Update `docs/ACTIVE_CONTEXT.md` (current status + next step) and append a concise entry to `docs/WORKLOG.md` in the same PR.
   - Record durable architecture choices in `docs/DECISIONS.md` and milestone shifts in `docs/ROADMAP.md`.
   - *Parallel-branch hot-doc rule:* When 2+ feature branches are live concurrently on the same repo, avoid conflicting edits to `docs/ACTIVE_CONTEXT.md` / `docs/WORKLOG.md` across parallel PRs—defer shared handoff updates until right after merge (or update on the single landing PR).

---

## T3 Orchestrator Cost-Aware Worker Delegation (Mandatory)

To optimize orchestrator token spend and leverage parallel capacity across each issue thread:

1. **Orchestrator owns framing, integration, and gates.** Each issue thread's orchestrator scopes the slice, defines non-overlapping file ownership, integrates worker outputs, runs final verification gates, and handles git commits/PRs/merges.
2. **Delegate bulk implementation to workers.** Delegate substantive feature code, unit/integration test authoring, routine refactors, and PR review-feedback fixes to worker models rather than doing bulk coding in the orchestrator context.
3. **Verify routes once per thread.** Call `orchestrator_capabilities` once per thread before the first `delegate_task` to confirm available provider/model routes. Split independent slices across standard worker models (e.g., `codex` / `claudeAgent` standard implementation workers) or native lightweight subagents according to active runtime rules.
4. **Strict worker brief contract.** Every worker prompt must include:
   - Exact worktree path and relevant source/doc paths
   - **Exclusive file ownership** (never assign overlapping write targets to concurrent workers)
   - Explicit **"do not commit or push"** instruction
   - Clear acceptance criteria and exact `./scripts/ssd-run ...` verification commands
5. **Lifecycle discipline.** Follow a running delegate's `next` instruction and yield for wakeup; **never poll `task_status`**. Start a fresh `delegate_task` for new review or re-check rounds rather than reusing an older worker thread.
6. **When to retain work locally.** Only retain small or tightly coupled edits in the orchestrator (<~15 lines or cross-cutting integration where briefing overhead exceeds value), and state why briefly.

---

## Public-Repo Security & Privacy Rules

This repository is **public**. Strict hygiene applies to every commit, issue, PR, and fixture:

1. **Zero secrets or personal info.** Never commit Eufy credentials, 2FA tokens, bearer tokens, `.env`, `.watchwall-local.env`, camera serial numbers, real snapshots/recordings, personal filesystem paths, local LAN IPs, or Tailscale hostnames.
2. **Synthetic test fixtures only.** All RTSP/NAL/P2P/JSON test payloads must be synthetic or sanitized.
3. **Safe network defaults.** `watchwall-hub` must bind to `127.0.0.1:8791` by default. Any LAN or Tailscale exposure must require explicit configuration and bearer-token authentication on HTTP/WebSocket routes, with local Eufy session state stored `0600` and client tokens stored in macOS Keychain.

---

## Planned Repo Layout

```text
watchwall/
├── Cargo.toml                  # Rust workspace root (edition 2021, MSRV 1.82)
├── crates/
│   ├── protocol/               # Shared wire contracts (REST, binary WS media frames, events, PTZ, bridge IPC)
│   └── hub/                    # Always-on Mac hub (Axum HTTP/WS, pure-Rust RTSP ingest, keyframe cache, SQLite, sidecar supervisor)
├── bridge/                     # Isolated Node/TS Eufy sidecar (bropat/eufy-security-client)
├── apps/
│   └── macos/                  # Universal SwiftUI macOS 15.0+ viewer (VideoToolbox decoder, 2x2 wall, PTZ, timeline, PiP/menu bar)
├── deploy/
│   └── launchd/                # launchd plist templates & install helpers for always-on Mac host
├── scripts/
│   ├── ssd-run                 # Enforces shared local/ build caches + optional volume mount guard
│   └── worktree-setup.sh       # Runs automatically on T3 worktree creation
└── docs/                       # ACTIVE_CONTEXT, ARCHITECTURE, DECISIONS, ROADMAP, WORKFLOW, WORKLOG
```

---

## Build & Verification Commands

```bash
# Rust checks (always via ssd-run)
./scripts/ssd-run cargo fmt --all -- --check
./scripts/ssd-run cargo clippy --workspace --all-targets -- -D warnings
./scripts/ssd-run cargo test --workspace

# Cross-compile Rust hub for Intel macOS 15.0+
MACOSX_DEPLOYMENT_TARGET=15.0 ./scripts/ssd-run cargo build --release --target x86_64-apple-darwin -p watchwall-hub
```
