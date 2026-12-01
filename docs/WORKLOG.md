# Worklog

## 2026-11-30 — M0: Bootstrap
- Created public repository `fdtorres1/watchwall` (MIT).
- Added `./scripts/ssd-run` and `./scripts/worktree-setup.sh` with gitignored `.watchwall-local.env` fail-closed volume guard and shared `local/` caches for Cargo, Node, SwiftPM, Xcode DerivedData, and Clang modules.
- Documented 3-layer architecture (Rust hub + isolated Node Eufy sidecar + Universal SwiftUI macOS 15.0+ VideoToolbox client) and ADRs 001–006.
- Added `AGENTS.md`, `CLAUDE.md`, `CONTRIBUTING.md`, GitHub issue/PR templates, CI workflow, and T3 orchestrator-to-worker delegation workflow.
- Bootstrapped minimal Rust workspace (`crates/protocol`, `crates/hub`) matching MSRV `1.82.0` and opened starter backlog Issues #1–#8.

## 2026-11-30 — Issue #1: `watchwall-protocol` Wire Contracts
- Defined full wire protocol in `crates/protocol` across `frame`, `camera`, `events`, `auth`, `api`, and `bridge` modules (zero new external crate dependencies; MSRV `1.82.0` compliant).
- Implemented zero-panic 24-byte big-endian binary media frame header & encoder/decoder (`MediaFrameHeader`, `MediaFrameRef`, `MediaFrame`, `MediaCodec`, `FrameFlags`, `FrameError`) with checked length arithmetic and 16 MiB payload bounds enforcement.
- Defined REST DTOs, Client ↔ Hub WebSocket envelopes (`WsClientEnvelope` / `WsServerEnvelope`), PTZ & SD-card playback models, event timeline contracts, redacted `Debug` auth/CAPTCHA/2FA challenge flow (`AuthChallengeSubmission`), and Hub ↔ Bridge loopback IPC envelopes (`HubToBridgeEnvelope` / `BridgeToHubEnvelope`).
- Authored [`docs/PROTOCOL.md`](PROTOCOL.md) with byte layout tables, JSON compatibility rules, TypeScript interfaces (`bridge/`), and Swift `Codable`/`VideoToolbox` notes (`apps/macos/`), reconciled 1:1 with Rust types.
- Added unit tests and `crates/protocol/tests/wire_compatibility.rs` integration suite, updated `.gitignore` (`/local`) so worktree symlinks stay untracked, and verified `cargo fmt`, `cargo clippy --workspace --all-targets -- -D warnings`, `cargo test --workspace`, and `cargo doc --workspace --no-deps`.
