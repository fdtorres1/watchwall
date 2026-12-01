# WatchWall

Fast native macOS multi-camera viewer and always-on local Rust media hub for **Eufy Security** cameras (Universal Apple Silicon + Intel, macOS 15.0+).

WatchWall turns an always-on Mac (such as an Intel or Apple Silicon Mac mini connected to a display) into a quiet local hub that pulls camera feeds once and fans hardware-decoded live video, PTZ controls, snapshots, push alerts, and SD-card event playback out to every Mac you use—without running the iOS app wrapper on desktop or fighting Eufy's single-session logouts.

---

## Architecture Overview

```text
  Wired Cams (Indoor Pan/Tilt 2K)        Solar / Battery Cams (e.g. S4)
       │  LAN RTSP (24/7)                       │  Cloud Auth + P2P Wake / PTZ / SD
       ▼                                        ▼
┌──────────────────────────────────────────────────────────────────────┐
│  Always-On Mac Hub (launchd daemon)                                  │
│                                                                      │
│   ┌───────────────────────────┐      ┌────────────────────────────┐  │
│   │  Rust Hub (crates/hub)    │◄────►│  Isolated Node Sidecar     │  │
│   │  • Axum HTTP + binary WS  │ IPC  │  (bridge/)                 │  │
│   │  • Pure-Rust RTSP (retina)│      │  • eufy-security-client    │  │
│   │  • Keyframe GOP cache     │      │  • CAPTCHA / 2FA session   │  │
│   │  • SQLite events/thumbs   │      │  • Push, PTZ, SD playback  │  │
│   └───────────────────────────┘      └────────────────────────────┘  │
└──────────────────────────────────────────────────────────────────────┘
                 │  Binary WebSocket + REST (LAN / Tailscale)
        ┌────────┴─────────┐
        ▼                  ▼
  Local Wall Client    Remote Mac Client
  (SwiftUI +           (SwiftUI + VideoToolbox
   VideoToolbox)        menu-bar peek & PiP)
```

### Why the 3-Layer Stack?
1. **Rust Hub (`crates/hub`, `crates/protocol`)** — Runs natively via `launchd` with minimal CPU/RAM on both Apple Silicon and Intel Macs. Ingests wired RTSP streams directly in pure Rust (`retina`), caches each camera's latest H.264/H.265 keyframe GOP for `< 200 ms` instant join across multiple viewers, stores events/thumbnails in SQLite, and supervises the sidecar.
2. **Isolated Node Eufy Sidecar (`bridge/`)** — Thin TypeScript wrapper around [`bropat/eufy-security-client`](https://github.com/bropat/eufy-security-client) over loopback IPC. Handles Eufy cloud auth/CAPTCHA/2FA, push alerts, battery/solar on-demand P2P wake, optional 2K P2P zoom, PTZ commands, and SD-card recording playback—kept isolated behind a typed contract so upstream Eufy API shifts are easy to update or swap.
3. **Universal SwiftUI macOS App (`apps/macos/`)** — Native `arm64` + `x86_64` macOS 15.0+ client using Apple `VideoToolbox` / `AVSampleBufferDisplayLayer` hardware decoding for 2×2 full-screen monitor walls, smart battery wake tiles, PTZ controls, event timeline + SD playback, menu-bar quick-peek, and floating PiP windows.

---

## Eufy Account Tip

Eufy invalidates active sessions when the same account logs in from another client. **Create a dedicated secondary Eufy Security account** and invite it as **Admin** from your primary Eufy mobile app (*Family & Guests*) so your hub stays connected 24/7 without logging out your phone.

For wired Indoor Cam Pan & Tilt units, enabling **NAS (RTSP)** in the Eufy app and assigning static DHCP leases on your router enables the zero-overhead 24/7 Rust RTSP path.

---

## Quickstart & Build Commands

WatchWall routes build caches and artifacts through `./scripts/ssd-run` so linked worktrees share caches and optional external-volume guards work seamlessly:

```bash
# Copy environment template for local runtime testing (never commit .env)
cp .env.example .env

# Rust workspace checks
./scripts/ssd-run cargo fmt --all -- --check
./scripts/ssd-run cargo clippy --workspace --all-targets -- -D warnings
./scripts/ssd-run cargo test --workspace

# Cross-compile Rust hub for Intel macOS 15.0+
MACOSX_DEPLOYMENT_TARGET=15.0 ./scripts/ssd-run cargo build --release --target x86_64-apple-darwin -p watchwall-hub
```

Optional external-SSD fail-closed guard: create an untracked `.watchwall-local.env` in the repo root with `WATCHWALL_REQUIRED_VOLUME="/Volumes/<YourSSD>"` so `./scripts/ssd-run` and `./scripts/worktree-setup.sh` refuse to run if that volume is unmounted.

---

## Documentation & Contributing

- [Documentation Index](docs/README.md) — architecture, decisions (ADRs), roadmap, and worklog
- [Agent & Automation Guide](AGENTS.md) — repo standards, SSD-only execution, and T3 delegation rules
- [Contributor Guide](CONTRIBUTING.md) — issue-driven worktree & PR workflow
- [License](LICENSE) — MIT
