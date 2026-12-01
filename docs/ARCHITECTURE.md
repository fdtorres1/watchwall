# WatchWall Architecture

WatchWall is a three-layer system designed to eliminate Eufy single-session logouts, avoid Electron/FFmpeg overhead, and deliver sub-second multi-camera hardware-decoded viewing across both an always-on Intel Mac hub and remote Apple Silicon Macs.

---

## 1. System Topology

```text
  Wired Cameras (RTSP 24/7 + PTZ)        Solar / Battery Cameras (Wake-on-Demand P2P)
               │                                           │
               ▼ (LAN RTSP via retina)                     ▼ (Eufy P2P / Push via Node)
┌─────────────────────────────────────────────────────────────────────────────────────┐
│  Always-On Mac Hub (launchd)                                                        │
│                                                                                     │
│  ┌────────────────────────────────────┐    Loopback IPC    ┌─────────────────────┐  │
│  │  crates/hub (Rust / Axum / Tokio)  │◄──────────────────►│  bridge/ (Node/TS)  │  │
│  │  • Pure-Rust RTSP ingest (retina)  │   (WS + JSON/Bin)  │  • eufy-security-   │  │
│  │  • Keyframe GOP cache (<200ms join)│                    │    client           │  │
│  │  • Multi-client binary WS fan-out  │                    │  • Auth/CAPTCHA/2FA │  │
│  │  • SQLite event & thumbnail cache  │                    │  • Push / PTZ       │  │
│  │  • Sidecar process supervisor      │                    │  • Battery P2P wake │  │
│  └────────────────────────────────────┘                    │  • SD clip playback │  │
│                                                            └─────────────────────┘  │
└─────────────────────────────────────────────────────────────────────────────────────┘
                    │  Bearer-authenticated REST + Binary WebSocket
         ┌──────────┴──────────┐
         ▼                     ▼
  Host Display Client    Remote Mac Client(s)
  (2×2 Cinema Display    (Menu-bar quick-peek,
   wall, SwiftUI +        floating PiP, wall,
   VideoToolbox)          LAN or Tailscale)
```

---

## 2. Layer Responsibilities

### Layer 1: `crates/protocol` & `crates/hub` (Rust)
- **`crates/protocol`**: Single source of truth for REST DTOs, WebSocket JSON control/event messages, binary media frame headers, PTZ commands, auth/CAPTCHA/2FA state payloads, and sidecar IPC contracts.
- **`crates/hub`**:
  - **RTSP Ingest (`retina`):** Connects directly to wired Eufy Indoor Cam Pan & Tilt cameras over LAN RTSP, extracting H.264/H.265 NAL units and AAC audio frames without spawning FFmpeg processes.
  - **Keyframe GOP Cache & Fan-Out:** Maintains each camera's latest parameter sets (`SPS`/`PPS`/`VPS`) and most recent IDR keyframe GOP in memory so new or reconnecting SwiftUI clients decode cleanly in `< 200 ms` while pulling each camera only once.
  - **SQLite Event & Snapshot Store:** Persists motion/person/pet/vehicle/ring events, fresh JPEG snapshots (critical for sleeping solar/battery cameras), and clip metadata locally.
  - **Sidecar Supervisor:** Spawns and monitors the loopback Node bridge process with exponential backoff and forwards P2P streams, PTZ commands, guard mode changes, and SD playback streams to clients.

### Layer 2: `bridge/` (Isolated Node / TypeScript Sidecar)
- Wraps [`bropat/eufy-security-client`](https://github.com/bropat/eufy-security-client) behind a narrow loopback IPC interface defined by `crates/protocol`.
- **Why isolated:** Eufy's proprietary UDP/AES P2P protocol and cloud APIs are reverse-engineered and actively evolving ("Eufy Mega"). Keeping this layer decoupled allows rapid upstream package updates or replacement without touching the Rust hub or SwiftUI client.
- Responsibilities:
  - Secondary Eufy account session management (`0600` local credential/token store, CAPTCHA image and 2FA code challenge flow).
  - Real-time push notification listener for motion/person/ring triggers.
  - On-demand P2P livestreaming for solar/battery cameras (wake on motion or manual click, auto-stop idle timer to preserve battery) and optional 2K P2P zoom on wired cameras.
  - PTZ pan/tilt/preset/calibration commands and SD-card recording list/playback.

### Layer 3: `apps/macos/` (Universal SwiftUI + VideoToolbox App)
- Built as a Universal (`arm64` + `x86_64`) native app targeting **macOS 15.0+**.
- **Video Pipeline:** Receives binary media frames over `URLSessionWebSocketTask`, constructs `CMFormatDescription` / `CMSampleBuffer`, and decodes directly on Apple VideoToolbox hardware (`VTDecompressionSession` / `AVSampleBufferDisplayLayer`).
- **UX Modes:**
  - **2×2 Monitor Wall:** Simultaneous live feeds for wired cameras + live/snapshot smart tile for solar/battery cameras (auto-waking on motion or click).
  - **PTZ HUD:** Directional pad, keyboard arrow bindings, and preset/sweep triggers.
  - **Timeline & SD Playback:** Filterable event history with thumbnails and on-demand SD-card clip playback.
  - **Quick-Peek & PiP:** Menu-bar popover, global toggle shortcut, and always-on-top floating PiP window.

---

## 3. Binary WebSocket Media Frame Contract (Target Design)

Exact byte layout is finalized in **Issue #1** (`crates/protocol`), following this structure:
- Fixed compact binary header (magic/version, stream/camera index, codec enum `H264 | H265 | AAC`, frame flags `KEYFRAME | PARAM_SET | END_OF_STREAM`, monotonic PTS microseconds, payload length).
- Followed immediately by raw Annex-B or length-prefixed access unit bytes so both Rust fan-out and Swift `VideoToolbox` parsing remain zero-copy/low-allocation.

---

## 4. Security & Privacy Model

- **Default Loopback Bind:** `watchwall-hub` listens on `127.0.0.1:8791` by default.
- **LAN / Tailscale Auth:** Exposing the hub on non-loopback interfaces requires a configured `WATCHWALL_AUTH_TOKEN`; HTTP and WebSocket connections must validate `Authorization: Bearer <token>`.
- **Client & Sidecar Secrets:** Client macOS apps store server connection tokens in macOS Keychain; the sidecar persists Eufy session data under `0600` file permissions in the configured local data directory.
- **Public Repo Hygiene:** No real IPs, hostnames, credentials, serial numbers, or personal filesystem paths may appear in source, fixtures, or issues.
