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
│  Always-On Mac Hub (launchd)                                         │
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

To require the external SSD, set `WATCHWALL_REQUIRED_VOLUME` to its absolute mount path in an untracked `.watchwall-local.env` at the repo root. Both `./scripts/ssd-run` and `./scripts/worktree-setup.sh` refuse to run when the volume is unavailable or the shared checkout is outside it.

## Companion macOS App Features (M3/M4)

- **2×2 Monitor Wall and Single Focus.** View up to four live feeds with hardware decoding, or focus on one camera.
- **Smart battery and solar tile.** See a cached snapshot and available battery and solar telemetry while a camera sleeps. Wake live video on demand or on motion, with an idle countdown before it sleeps again.
- **PTZ and zoom.** Use the PTZ controls on supported cameras, switch to a 2K P2P feed, or zoom digitally in the viewer.
- **Event Timeline and SD playback.** Filter camera events, browse recordings, and play timed clips from camera SD cards.
- **Menu-bar Quick-Peek.** Open the `MenuBarExtra` popover from the menu bar or press `⌃⌥W` anywhere while WatchWall is running. Choose a shortcut preset in **Settings → Companion & Alerts**.
- **Floating PiP.** Press `⇧⌘P` (**Toggle Floating PiP**) to open or close the camera window. Pin it above other windows, switch cameras, or open the feed in the wall.
- **Native Notification Center alerts.** WatchWall uses `UNUserNotificationCenter` to deliver camera events with optional snapshot attachments. Click an alert to open the event or camera, or choose **View Event**, **Open Camera**, or **Open in PiP**.

## Package and Run WatchWall.app

Build the signed Universal app (`arm64` + `x86_64`, macOS 15.0+) from the repository root:

```bash
./scripts/package-macos-app.sh
open local/dist/WatchWall.app
```

The script builds through `./scripts/ssd-run` with `MACOSX_DEPLOYMENT_TARGET=15.0`. It produces `local/dist/WatchWall.app` plus a versioned ZIP and checksum. Signing defaults to ad hoc, which is enough for local `UNUserNotificationCenter` delivery. Pass `--sign <identity>` with a stable signing identity to avoid repeated macOS Keychain prompts across rebuilds, because Keychain access follows the app's code signature and an ad-hoc signature changes on every build.

Use the packaged app for Notification Center permissions and delivery. Its `com.watchwall.macos` bundle identifier gives macOS an app identity for notification authorization, and WatchWall disables the notification API when launched through bare `swift run`. Use the same signed app for routine Keychain access. WatchWall stores bearer tokens per hub in the login Keychain, which the development executable can also access.

## Deploy the Hub on an Always-On Intel Mac mini

### Build the release bundle

With the `x86_64-apple-darwin` Rust target installed, run:

```bash
./scripts/package-hub-release.sh --target x86_64-apple-darwin
```

The script cross-compiles the hub for macOS 15.0 using `MACOSX_DEPLOYMENT_TARGET=15.0` and runs Cargo and Node build steps through `./scripts/ssd-run`. It writes `local/dist/watchwall-hub-x86_64-apple-darwin.tar.gz` and its SHA-256 checksum. The archive contains `bin/watchwall-hub`, a self-contained `bridge/` with compiled JavaScript and production dependencies, and the `deploy/launchd/` kit.

### Install the service

Install Node.js 20 or newer on the host Mac mini for the Eufy bridge. Copy and extract the tarball on the mini, then run one of these commands from the extracted directory. For daemon mode, replace `watchwall-user` with an existing non-root account on the host.

```bash
# LaunchAgent (default). Starts at login as the logged-in user. Run it without sudo.
./deploy/launchd/install.sh

# LaunchDaemon. Starts at boot without a GUI login.
sudo ./deploy/launchd/install.sh --mode daemon --user watchwall-user
```

| Path | LaunchAgent (`--mode agent`) | LaunchDaemon (`--mode daemon`) |
| --- | --- | --- |
| Install prefix (`--prefix`) | `~/.local/share/watchwall` | `/usr/local/opt/watchwall` |
| Config and data (`--config-dir`) | `~/Library/Application Support/WatchWall` | `/usr/local/etc/watchwall` |
| Logs (`--log-dir`) | `~/Library/Logs/WatchWall` | `/var/log/watchwall` |
| Plist directory (`--plist-dir`) | `~/Library/LaunchAgents` | `/Library/LaunchDaemons` |

Pass absolute paths to override these directories. `--mode agent` refuses to run as root; use `--mode daemon` with `sudo` for a system service. The installer creates `hub.env` with mode `0600` so only its owner can read or write the secrets. The plist points to the file, and the installed launcher (`<prefix>/bin/watchwall-hub-launcher`, installed from `deploy/launchd/watchwall-hub-launcher.sh`) refuses to start the hub if the file grants group or other access or is owned by a different user than the one running the job.

The installer only changes the mode or owner of directories it creates, and marks them with a `.watchwall-managed` file. A pre-existing directory you point it at, such as `/var/log` or `~/Library/Application Support`, keeps its permissions and unrelated files. In daemon mode it hands the service user only `hub.env`, the example camera list, `data/`, and the two log files. The installer stops a running job before replacing `bin/` and `bridge/`, so upgrades never swap the bridge under a live hub.

### Configure cameras and verify the hub

Edit `hub.env` in the config directory. Keep the installer-generated paths and bridge settings and fill in your Eufy account and region. Generate a strong token with `openssl rand -hex 32` for remote pairing. The following values and paths are examples:

```bash
WATCHWALL_HUB_BIND=127.0.0.1:8791
WATCHWALL_AUTH_TOKEN='<generated-token>'
EUFY_USERNAME='watchwall@example.invalid'
EUFY_PASSWORD='<eufy-password>'
EUFY_COUNTRY=US
# Uncomment the installer-generated line to enable the RTSP camera list.
# WATCHWALL_RTSP_CAMERAS_FILE="/usr/local/etc/watchwall/rtsp-cameras.json"
```

For wired cameras, copy `rtsp-cameras.example.json` to `rtsp-cameras.json` in the config directory, keep the copy private, and uncomment `WATCHWALL_RTSP_CAMERAS_FILE` in `hub.env`. Use the camera's actual RTSP URL in your private config. A synthetic entry looks like this:

```json
[
  {
    "id": "cam-wired-demo",
    "name": "Demo wired camera",
    "rtsp_url": "rtsp://user:pass@192.0.2.10:554/live0",
    "transport": "tcp",
    "enabled": true
  }
]
```

If a wired camera also appears in the Eufy bridge, map its Eufy device serial to the same hub camera ID in `hub.env`, for example `WATCHWALL_BRIDGE_CAMERA_ID_MAP='{"SYNTHETIC-DEVICE":"cam-wired-demo"}'`. This lets WatchWall use the wired RTSP feed and the bridge's supported controls under one camera entry.

Restart the job for your install mode and check the health endpoint on the mini:

```bash
# LaunchAgent
launchctl kickstart -k "gui/$(id -u)/com.watchwall.hub"

# LaunchDaemon
sudo launchctl kickstart -k system/com.watchwall.hub

# With a configured token
curl --fail --show-error -H 'Authorization: Bearer <generated-token>' http://127.0.0.1:8791/api/v1/health

# For a local-only hub configured with an empty token
curl --fail --show-error http://127.0.0.1:8791/api/v1/health
```

Check `watchwall-hub.stdout.log` and `watchwall-hub.stderr.log` in the log directory. For example, follow the default LaunchAgent logs with:

```bash
tail -F "$HOME/Library/Logs/WatchWall/watchwall-hub.stdout.log" \
  "$HOME/Library/Logs/WatchWall/watchwall-hub.stderr.log"
```

Connect WatchWall.app to the hub and open **Settings → Eufy Account**. If the bridge requests a CAPTCHA or two-factor code, complete it there.

### Upgrade or uninstall

Extract the new release and rerun the same install command. The installer replaces the release files and reloads the job while preserving `hub.env` and runtime data. To uninstall a default LaunchAgent, run `./deploy/launchd/uninstall.sh`. For a LaunchDaemon, run `sudo ./deploy/launchd/uninstall.sh --mode daemon`. Repeat any custom directory flags used at install. Uninstall keeps the configuration, data, and logs by default. Add `--purge-data` to delete WatchWall's own files there, including `hub.env` and the stored Eufy session. Uninstall removes only WatchWall's known files and removes a directory only when it is empty and was created by the installer, so shared directories and other files in them are never deleted.

See the [launchd deployment guide](deploy/launchd/README.md) for service management commands.

## Pair a Remote Mac (LAN or Tailscale)

### Recommended · Tailscale Serve HTTPS

1. Keep `WATCHWALL_HUB_BIND=127.0.0.1:8791` in `hub.env`. Set `WATCHWALL_AUTH_TOKEN` to the output of `openssl rand -hex 32` and restart the hub.
2. On the mini, run `tailscale serve --bg 8791` and follow any prompt to enable HTTPS for your tailnet. Use the HTTPS URL printed by the command. See the [Tailscale Serve command reference](https://tailscale.com/docs/reference/tailscale-cli/serve).
3. On the remote Mac, open **Settings → Hub Connection** in WatchWall.app. Enter the HTTPS URL, for example `https://hub.example.ts.net`, and the same bearer token. Select **Save Token**, **Test Health**, and **Connect**.

### Direct LAN or private VPN IP · Plaintext opt-in

Set `WATCHWALL_HUB_BIND=0.0.0.0:8791` and a strong `WATCHWALL_AUTH_TOKEN` in `hub.env`, then restart the hub. The hub requires a token for a non-loopback bind. Restrict access to the trusted LAN or private VPN.

Enter the explicit HTTP URL in **Hub Connection**, for example `http://192.0.2.10:8791` or the host's private WireGuard or Tailscale IP with port `8791`. WatchWall defaults remote addresses to HTTPS. For direct HTTP, enable **Allow plaintext HTTP (private VPN / Tailscale only)**, enter the bearer token, and select **Save Token**, **Test Health**, and **Connect**. The opt-in clears when the address changes or settings close. Use HTTPS when the network path does not provide encryption because a bearer token alone cannot protect the traffic in transit.

---

## Documentation & Contributing

- [Documentation Index](docs/README.md) — architecture, decisions (ADRs), roadmap, and worklog
- [Agent & Automation Guide](AGENTS.md) — repo standards, SSD-only execution, and T3 delegation rules
- [Contributor Guide](CONTRIBUTING.md) — issue-driven worktree & PR workflow
- [License](LICENSE) — MIT
