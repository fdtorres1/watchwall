# Active Context

**Current Phase:** `M2/M3: Sidecar Hub Integration (#5) & Multi-Camera Monitor Wall (#7) Ready`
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
| #1 | M1 | `area:protocol` | `done` | — | Define `watchwall-protocol` wire contracts (REST, binary media frames, WS events, PTZ & bridge IPC) — PR `#9` |
| #2 | M1 | `area:hub` | `done` | #1 | Build Rust hub core (Axum API/WS server, keyframe-cached media fan-out, SQLite event/snapshot store) — PR `#10` |
| #3 | M1 | `area:rtsp` | `done` | #1, #2 | Add pure-Rust direct RTSP ingest (`retina`) for wired cameras with reconnect & health telemetry — PR `#12` |
| #4 | M2 | `area:bridge` | `done` | #1 | Build isolated Node/TS Eufy sidecar (`eufy-security-client`) with auth/CAPTCHA/2FA, push, P2P wake, PTZ & SD playback — PR `#11` |
| #5 | M2 | `area:hub` / `area:bridge` | `status:ready` | #2, #4 | Supervise Node Eufy sidecar from Rust hub and bridge P2P streams, PTZ, events & SD playback |
| #6 | M3 | `area:macos-app` | `done` | #1 | Scaffold Universal SwiftUI macOS 15+ app with `VideoToolbox` H.264/H.265 decoder & hub WS client — PR `#13` |
| #7 | M3 | `area:macos-app` | `status:ready` | #6 | Implement 2×2 monitor wall, smart battery-camera wake tile, PTZ controls, and event timeline + SD playback |
| #8 | M4 | `area:macos-app` / `area:deploy` | `status:blocked` | #5, #7 | Add menu-bar quick-peek, floating PiP window, native macOS notifications & `launchd` installer |

---

## Immediate Next Action

1. **Issues #5 and #7** are now `status:ready` and can run in parallel across dedicated T3 worktrees:
   - **Issue #5:** Supervise `bridge/` from `watchwall-hub` and wire P2P streams, PTZ commands, events, snapshots, and SD playback endpoints end-to-end.
   - **Issue #7:** Implement the 2×2 monitor wall, smart solar/battery wake tile, PTZ controls, and event timeline + SD playback in `apps/macos/`.
2. Once Issues #5 and #7 merge, flip **Issue #8** (menu-bar quick-peek, PiP window, native notifications, and Intel Mac mini `launchd` packaging) from `status:blocked` to `status:ready`.
3. Follow [`AGENTS.md`](../AGENTS.md) and [`docs/WORKFLOW.md`](WORKFLOW.md) to delegate bulk implementation and test authoring to worker models inside each issue thread.
