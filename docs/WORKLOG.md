# Worklog

## 2026-11-30 — M0: Bootstrap
- Created public repository `fdtorres1/watchwall` (MIT).
- Added `./scripts/ssd-run` and `./scripts/worktree-setup.sh` with gitignored `.watchwall-local.env` fail-closed volume guard and shared `local/` caches for Cargo, Node, SwiftPM, Xcode DerivedData, and Clang modules.
- Documented 3-layer architecture (Rust hub + isolated Node Eufy sidecar + Universal SwiftUI macOS 15.0+ VideoToolbox client) and ADRs 001–006.
- Added `AGENTS.md`, `CLAUDE.md`, `CONTRIBUTING.md`, GitHub issue/PR templates, CI workflow, and T3 orchestrator-to-worker delegation workflow.
- Bootstrapped minimal Rust workspace (`crates/protocol`, `crates/hub`) matching MSRV `1.82.0` and opened starter backlog Issues #1–#8.
