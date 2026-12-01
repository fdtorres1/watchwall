# Active Context

**Current Phase:** `M1: Core Protocol Contracts (Issue #1 PR Open)`
**Repository:** `fdtorres1/watchwall` (public, MIT)
**Default Branch:** `main`

---

## Toolchain Baseline

- **Rust:** `edition = "2021"`, MSRV `1.82.0` (`aarch64-apple-darwin` + `x86_64-apple-darwin`)
- **Node.js (Sidecar):** `>= 20` (TypeScript + `bropat/eufy-security-client`)
- **macOS App:** SwiftUI + `VideoToolbox` / `AVSampleBufferDisplayLayer`, Universal binary (`arm64` + `x86_64`), deployment target **macOS 15.0+**
- **Host / Client Topology:** Always-on Intel Mac mini (macOS 15.8.3) connected to a 30" Cinema Display + remote Apple Silicon Mac clients over LAN/Tailscale
- **Target Camera Fleet:** 3× wired Eufy Indoor Cam Pan & Tilt 2K (SD cards, RTSP-capable) + 1× solar/battery Eufy S4 (SD card, wake-on-demand P2P); no HomeBase

---

## Starter Backlog & Dependency Order

| Issue | Milestone | Area | Status | Depends On | Summary |
|---|---|---|---|---|---|
| #1 | M1 | `area:protocol` | `status:in-progress` | — | Define `watchwall-protocol` wire contracts (REST, binary media frames, WS events, PTZ & bridge IPC) — PR open |
| #2 | M1 | `area:hub` | `status:blocked` | #1 | Build Rust hub core (Axum API/WS server, keyframe-cached media fan-out, SQLite event/snapshot store) |
| #3 | M1 | `area:rtsp` | `status:blocked` | #1, #2 | Add pure-Rust direct RTSP ingest (`retina`) for wired cameras with reconnect & health telemetry |
| #4 | M2 | `area:bridge` | `status:blocked` | #1 | Build isolated Node/TS Eufy sidecar (`eufy-security-client`) with auth/CAPTCHA/2FA, push, P2P wake, PTZ & SD playback |
| #5 | M2 | `area:hub` / `area:bridge` | `status:blocked` | #2, #4 | Supervise Node Eufy sidecar from Rust hub and bridge P2P streams, PTZ, events & SD playback |
| #6 | M3 | `area:macos-app` | `status:blocked` | #1 | Scaffold Universal SwiftUI macOS 15+ app with `VideoToolbox` H.264/H.265 decoder & hub WS client |
| #7 | M3 | `area:macos-app` | `status:blocked` | #6 | Implement 2×2 monitor wall, smart battery-camera wake tile, PTZ controls, and event timeline + SD playback |
| #8 | M4 | `area:macos-app` / `area:deploy` | `status:blocked` | #5, #7 | Add menu-bar quick-peek, floating PiP window, native macOS notifications & `launchd` installer |

---

## Immediate Next Action

1. Review and merge **Issue #1** (`feat/issue-1-protocol-contracts`) covering `crates/protocol` wire contracts and [`docs/PROTOCOL.md`](PROTOCOL.md).
2. Once Issue #1 merges to `main`, flip **Issues #2, #4, and #6** from `status:blocked` to `status:ready`—those three lanes run cleanly in parallel across separate worktree threads.
3. Follow [`AGENTS.md`](../AGENTS.md) and [`docs/WORKFLOW.md`](WORKFLOW.md) to delegate bulk implementation and test authoring to worker models inside each issue thread.
