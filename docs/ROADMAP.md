# Roadmap

## M0: Repository Bootstrap & Tooling Baseline — **Done**
- Initialize `watchwall` repository with SSD-only build scripts (`./scripts/ssd-run`, `./scripts/worktree-setup.sh`), public-safe `.watchwall-local.env` pattern, MIT license, CI, docs, and minimal Rust workspace (`watchwall-protocol`, `watchwall-hub`).
- Register project in T3 Code with `worktree` default mode and establish starter backlog (Issues #1–#8).

## M1: Core Protocol, Rust Media Hub & RTSP Ingest — **Done**
- **Issue #1** — Define `watchwall-protocol` wire contracts (REST DTOs, binary media frame codec/header, WebSocket event envelopes, PTZ & bridge IPC). *(Done — PR `#9`)*
- **Issue #2** — Build `watchwall-hub` core: Axum HTTP/WS server, bearer-token auth, keyframe GOP cache, multi-client binary WS fan-out, and SQLite event/snapshot store. *(Done — PR `#10`)*
- **Issue #3** — Add pure-Rust RTSP ingest (`retina`) for wired cameras with automatic reconnect, keyframe extraction, and stream health telemetry. *(Done — PR `#12`)*

## M2: Isolated Eufy P2P Sidecar & Hub Integration — **Done**
- **Issue #4** — Build `bridge/` Node/TS sidecar around `bropat/eufy-security-client` (auth/CAPTCHA/2FA challenge flow, real-time push events, battery/solar wake-on-demand P2P streaming, PTZ control, SD-card recording list/playback). *(Done — PR `#11`)*
- **Issue #5** — Supervise `bridge/` from `watchwall-hub` and wire P2P streams, PTZ commands, events, snapshots, and SD playback endpoints end-to-end. *(Done — PR `#14`)*

## M3: Native Universal SwiftUI Viewer (`arm64` + `x86_64`, macOS 15+) — **Done**
- **Issue #6** — Scaffold SwiftUI app (`apps/macos/`) with `VideoToolbox` H.264/H.265 hardware decoder, hub WebSocket client, Keychain token storage, and mock-stream harness. *(Done — PR `#13`)*
- **Issue #7** — Build the 2×2 multi-camera monitor wall, smart solar/battery wake-on-motion/click tile with auto-sleep timer, PTZ controls (pad + keyboard arrows + presets), and event timeline with SD playback. *(Done — PR `#15`)*

## M4: Intel Mac mini `launchd` Packaging & Companion Polish — **Implementation complete**
- **Issue #8** — Add menu-bar quick-peek, a global toggle shortcut, floating PiP, and native alert notifications. Package the Universal macOS 15+ app and the Intel hub with a `launchd` installer. *(Implemented in the Issue #8 worktree. Live hardware validation and release tagging are pending.)*
