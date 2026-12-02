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

## 2026-12-01 — Issue #5: Bridge Supervision & Hub Wiring (PR #14)
- Added the process supervisor and loopback IPC client under `crates/hub/src/bridge/` to start and monitor the Node sidecar and reconnect when IPC drops. Wired P2P stream fan-out and idle stop, PTZ, Eufy auth challenges, persistent events and snapshots, and SD recording discovery and playback into the hub.
- Added synthetic IPC coverage in `crates/hub/tests/bridge_integration.rs` for camera discovery, P2P subscriptions, PTZ and authentication, event and snapshot persistence, playback cleanup, and sidecar restart.

## 2026-12-01 — Issue #7: 2×2 Monitor Wall, Smart Battery Tile, PTZ, Timeline & Auth UI (PR #15)
- Added the 2×2 camera wall and Single Focus to `apps/macos/`, with battery snapshots, motion and manual wake, and an idle sleep countdown.
- Added the PTZ HUD and keyboard controls, 2K P2P switching, digital zoom, an event timeline with timed SD playback, and Eufy CAPTCHA and two-factor challenge UI.

## 2026-12-01 — Issue #8: Companion Quick-Peek, Floating PiP, Native Notifications & `launchd` Installer
- Added the menu-bar Quick-Peek and configurable global shortcut, floating PiP with a camera picker and pinning, and **Companion & Alerts** settings in `apps/macos/`. Added native notifications with snapshot attachments, event filtering, per-camera cooldown, and actions that open the timeline, camera, or PiP.
- Added `deploy/launchd/` install and uninstall scripts for LaunchAgent and LaunchDaemon modes, with a launcher that checks private `hub.env` permissions. Added `scripts/package-hub-release.sh` for the hub and production bridge bundle and `scripts/package-macos-app.sh` for the signed Universal app.
- Added `scripts/verify-deploy-packaging.sh` to exercise installs, upgrades, permission checks, and removal in an offline sandbox. Documented packaging, service setup, and local and remote client pairing in the two READMEs. Intel Mac mini deployment and live camera verification are pending.
