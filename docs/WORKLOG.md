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

## 2026-12-01 — Issue #2: Rust Hub Core (PR #10)
- Built `watchwall-hub` core in `crates/hub/` with Axum HTTP/WS API routes, bearer-token authentication (`127.0.0.1:8791` default binding), keyframe GOP cache and multi-client binary WebSocket fan-out, mock stream source, and SQLite event/snapshot store (`crates/hub/tests/hub_integration.rs`).

## 2026-12-01 — Issue #3: Pure-Rust RTSP Ingest (PR #12)
- Added pure-Rust `retina` RTSP ingest worker under `crates/hub/src/rtsp/` with H.264/H.265 packetization and NAL sanitization, exponential backoff reconnect, independent video-stall detection, live stream telemetry updates, and integration tests (`crates/hub/tests/rtsp_ingest.rs`).

## 2026-12-01 — Issue #4: Isolated Node/TS Eufy Sidecar (PR #11)
- Built isolated Node/TypeScript sidecar under `bridge/` wrapping `bropat/eufy-security-client` with loopback IPC server, `0600` session store, auth/CAPTCHA/2FA challenge flow, real-time push event mapping, wake-on-demand P2P streaming, PTZ control, SD playback, SSD-routed TS build outputs, and unit tests.

## 2026-12-01 — Issue #6: Universal macOS 15 SwiftUI App Scaffold (PR #13)
- Scaffolded Universal (`arm64` + `x86_64`) Swift 6.0 / macOS 15.0+ SwiftPM package under `apps/macos/` (`WatchWallProtocol`, `WatchWallClient`, `WatchWallVideo`, `WatchWallAppCore`, `WatchWallApp`).
- Implemented exact 24-byte big-endian `MediaFrame` binary codec, `Codable` REST/WebSocket models & envelopes, per-kind `AnnexBParameterSetCache`, per-hub macOS Keychain bearer-token storage, TLS-default/remote-plaintext opt-in policy, and multiplexed `/ws` `HubConnectionManager` with bounded purgeable queues and `StreamSubscriptionInstance` + `cameraId` ownership scoping.
- Built `VideoToolbox` / `AVSampleBufferDisplayLayer` H.264 & H.265 decoder pipeline with synthetic mock preview, single-window SwiftUI viewer with live telemetry state refresh and deferred stale cleanup, comprehensive XCTest suites (`WatchWallProtocolTests`, `WatchWallClientTests`, `WatchWallVideoTests`, `WatchWallAppTests`), and enabled the `macos-15` Universal CI job in `.github/workflows/ci.yml`.
