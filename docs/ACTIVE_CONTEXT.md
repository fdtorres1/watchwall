# Active Context

**Current Phase:** `M1–M4 implementation complete. Hardware validation and release preparation next.`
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
| #5 | M2 | `area:hub` / `area:bridge` | `done` | #2, #4 | Supervise Node Eufy sidecar from Rust hub and bridge P2P streams, PTZ, events & SD playback — PR `#14` |
| #6 | M3 | `area:macos-app` | `done` | #1 | Scaffold Universal SwiftUI macOS 15+ app with `VideoToolbox` H.264/H.265 decoder & hub WS client — PR `#13` |
| #7 | M3 | `area:macos-app` | `done` | #6 | Implement 2×2 monitor wall, smart battery-camera wake tile, PTZ controls, and event timeline + SD playback — PR `#15` |
| #8 | M4 | `area:macos-app` / `area:deploy` | `done` | #5, #7 | Menu-bar quick-peek, floating PiP, native notifications, Universal app packaging, and the `launchd` installer — implemented in the Issue #8 worktree |

---

## Immediate Next Action

1. Deploy the Intel hub bundle to the Mac mini and confirm service startup, restart, and health. Pair the packaged Universal app locally and through Tailscale Serve. See the [setup guide](../README.md#deploy-the-hub-on-an-always-on-intel-mac-mini).
2. Validate Eufy sign-in and any CAPTCHA or two-factor challenge on real hardware. Exercise wired RTSP, battery wake and sleep, PTZ and 2K P2P, timed SD playback, and notification delivery and actions from the packaged app.
3. After Issue #8 lands and hardware validation passes, tag the release and attach the Intel hub tarball and Universal app ZIP with checksums.
