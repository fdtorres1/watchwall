# Architecture Decision Records (ADRs)

## ADR-001: 3-Layer Hybrid Stack (Rust Hub + Isolated Node Eufy Sidecar + Native SwiftUI App)
- **Date:** 2026-11-30
- **Status:** Accepted
- **Decision:** Build the media hub and RTSP fan-out in Rust (`crates/protocol`, `crates/hub`), isolate Eufy's reverse-engineered cloud/P2P protocol in a minimal Node/TypeScript sidecar (`bridge/`), and build the desktop client in native SwiftUI + `VideoToolbox` (`apps/macos/`).
- **Rationale:**
  - Pure Rust (`retina` + `axum` + `tokio`) eliminates FFmpeg/Electron bloat on an Intel Mac mini while supporting sub-200ms keyframe-cached multi-client fan-out.
  - Keeping `bropat/eufy-security-client` isolated behind an internal IPC contract avoids reimplementing volatile proprietary UDP/AES P2P encryption in Rust while making upstream updates trivial.
  - Native SwiftUI + `VideoToolbox` gives hardware H.264/H.265 decoding, multi-display wall layout, menu-bar peek, and PiP on both Intel and Apple Silicon Macs.

## ADR-002: Always-On Intel Mac mini Hub via Native `launchd`
- **Date:** 2026-11-30
- **Status:** Accepted
- **Decision:** Run `watchwall-hub` + the supervised `bridge/` sidecar natively on the always-on Intel Mac mini (`macOS 15.8.3`) via `launchd`, rather than inside Docker or as a client-bundled per-Mac sidecar.
- **Rationale:** Centralizing Eufy auth and camera pulls on one always-on machine eliminates single-account session logouts, avoids Eufy P2P concurrency contention across clients, captures motion/push snapshots even when laptops sleep, and avoids Docker VM overhead on Intel macOS.

## ADR-003: Dual Ingest Path (Pure-Rust RTSP for Wired Cams + Wake-on-Demand P2P for Battery/Solar)
- **Date:** 2026-11-30
- **Status:** Accepted
- **Decision:** Stream wired RTSP-capable cameras (Indoor Cam Pan & Tilt 2K) 24/7 over LAN RTSP in Rust (`retina`), while keeping battery/solar cameras (e.g., S4) in snapshot-plus-on-demand P2P wake mode (with optional 2K P2P zoom for wired cams) through the Eufy sidecar.
- **Rationale:** Wired RTSP is rock-solid and zero-drain for 24/7 2×2 walls, whereas keeping a solar/battery camera continuously streaming over P2P drains its battery rapidly and hits wake-latency limits.

## ADR-004: Universal SwiftUI macOS 15.0+ Client (`arm64` + `x86_64`)
- **Date:** 2026-11-30
- **Status:** Accepted
- **Decision:** Target **macOS 15.0+** as a Universal binary (`arm64` + `x86_64`) using `VideoToolbox` / `AVSampleBufferDisplayLayer`.
- **Rationale:** Both the Intel Mac mini (macOS 15.8.3) and modern Apple Silicon Macs run macOS 15+, allowing modern SwiftUI APIs (`@Observable`, multi-window scenes, menu-bar extras) with a single Universal binary.

## ADR-005: SSD-Only Shared Build Caches via Untracked `.watchwall-local.env`
- **Date:** 2026-11-30
- **Status:** Accepted
- **Decision:** Route Cargo, Xcode DerivedData, SwiftPM, Clang module cache, Node caches, and `TMPDIR` into a shared `<main-repo>/local/` directory via `./scripts/ssd-run` and `./scripts/worktree-setup.sh`, with optional fail-closed external-volume enforcement via an untracked, gitignored `.watchwall-local.env` (`WATCHWALL_REQUIRED_VOLUME`).
- **Rationale:** Keeps internal system disks clean and lets parallel git worktrees share compiled Rust/Swift artifacts without leaking personal `/Volumes/...` paths into a public GitHub repository.

## ADR-006: 1 Issue = 1 Worktree = 1 PR & T3 Cost-Aware Worker Delegation
- **Date:** 2026-11-30
- **Status:** Accepted
- **Decision:** Enforce strict issue-per-worktree isolation and require each T3 thread orchestrator to delegate bulk implementation, tests, and review fixes to worker models (`orchestrator_capabilities` + `delegate_task` / native subagents) with exclusive file ownership.
- **Rationale:** Prevents concurrent agents from colliding on `main` or shared caches and significantly reduces top-level orchestrator token spend while maintaining consistent review and CI gates.
