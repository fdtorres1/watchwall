# WatchWall macOS app

Native SwiftUI client for WatchWall (Swift 6.0, macOS 15.0+, Universal `arm64` + `x86_64`).
It is one SwiftPM package with four public products and an internal app library:

| Module | Kind | Purpose |
| --- | --- | --- |
| `WatchWallProtocol` | library | Wire contracts shared with the hub: JSON models/envelopes and the 24-byte binary media frame codec (`MediaFrame`). |
| `WatchWallClient` | library | Hub address parsing (`HubEndpoint`), typed REST client, the multiplexed `/ws` connection manager (`HubConnectionManager`), and Keychain bearer-token storage. |
| `WatchWallVideo` | library | Annex B parsing, VideoToolbox-ready sample buffers, `AVSampleBufferDisplayLayer` rendering (`VideoDisplayLayerView`), and the synthetic mock stream used for previews and tests. |
| `WatchWallAppCore` | internal library | App model and SwiftUI views for the camera wall, battery wake and sleep, PTZ and zoom, the event timeline, SD playback, and settings. |
| `WatchWallApp` | executable | SwiftUI entry point and window scene. |

The package includes `WatchWallProtocolTests`, `WatchWallClientTests`, `WatchWallVideoTests`, and
`WatchWallAppTests`. The app tests cover the camera wall and camera switching, battery wake and
auto-sleep, PTZ and zoom, event timeline and SD playback, and Eufy authentication flows.

## Features

- **2×2 Camera Wall and Single Focus.** Watch up to four simultaneous VideoToolbox hardware-decoded
  live feeds with codec, FPS, resolution, and stream health badges. Double-click a tile, click its
  **Focus** button, or select a camera in the sidebar to enter Single Focus. Press `Esc` or click
  **2×2 Wall** to return to the grid. Use `⌘1` for **Camera Wall** and `⌘2` for **Event Timeline**.
- **Smart solar and battery tile.** A sleeping camera shows its cached JPEG snapshot and available
  battery and solar telemetry. Click **Wake Live P2P** to start live video. Motion events also wake
  the camera when **Auto-wake battery cameras on motion events** is enabled. The **Sleeps in**
  countdown uses the configured idle timeout. Click **Keep Awake** to restart the countdown or
  **Sleep Now** to end the stream immediately.
- **Native PTZ and zoom.** In Single Focus, supported cameras offer an on-screen directional pad.
  When the video has keyboard focus, use the arrow keys to pan and tilt, `1`–`4` for presets, and
  `Space` to stop. Use **360° Sweep** to scan the full range or **Calibrate** to open the
  confirmation popover. **2K P2P Zoom** switches supported cameras to the 2K stream. CALayer-backed
  digital zoom works directly on the video, with drag-to-pan when zoomed.
- **Event Timeline and SD playback.** Filter by **Camera**, **Kind**, and **Time range**, search with
  **Search events…**, or enable **Has SD Clip**. The timeline caches thumbnails and uses cursor
  pagination for **Load More**. Choose **Play Clip** on an event with a recording, or browse
  **SD Recordings** for the selected camera to play a timed clip from its SD card.
- **Tabbed settings.** **Hub Connection** stores bearer tokens in macOS Keychain and warns before
  allowing remote plaintext HTTP. **Eufy Account** shows bridge and sign-in status and submits
  CAPTCHA or two-factor challenges. **Wall & Battery** saves telemetry visibility, battery wake
  and sleep preferences, PTZ speed, and PTZ step duration.

## Build and test

Always run SwiftPM through `./scripts/ssd-run` from the repository root so build output and caches stay on the
external SSD:

```bash
./scripts/ssd-run bash -lc 'swift build --package-path apps/macos --scratch-path "$SWIFTPM_SCRATCH_PATH" --cache-path "$SWIFTPM_CACHE_PATH"'
./scripts/ssd-run bash -lc 'swift test --package-path apps/macos --scratch-path "$SWIFTPM_SCRATCH_PATH" --cache-path "$SWIFTPM_CACHE_PATH"'
```

Universal (`arm64` + `x86_64`) release build:

```bash
./scripts/ssd-run bash -lc 'swift build --package-path apps/macos -c release --arch arm64 --arch x86_64 --scratch-path "$SWIFTPM_SCRATCH_PATH" --cache-path "$SWIFTPM_CACHE_PATH"'
```

## Run the mock preview

The mock preview needs no hub, camera, or credentials. It encodes synthetic H.264/H.265 test-pattern frames,
serializes them as real binary `MediaFrame` packets, then decodes them with `MediaFrame.decode(_:)` and renders
them through the same pipeline as live video.

```bash
./scripts/ssd-run bash -lc 'swift run --package-path apps/macos --scratch-path "$SWIFTPM_SCRATCH_PATH" --cache-path "$SWIFTPM_CACHE_PATH" WatchWallApp'
```

Then, in the window:

1. Keep **Mode** on **Mock Preview** and choose **Camera Wall**. The wall starts automatically on
   launch in mock mode. If stopped, click **Start 2×2 Wall** in the sidebar.
2. Use **Preview codec** to switch between **H.264** and **H.265**. Double-click a tile to focus it
   and press `Esc` to return to the wall.
3. Click **Simulate Porch Motion** to exercise auto-wake, or click **Wake Live P2P** on the sleeping
   tile to wake it manually. Open **Event Timeline** to browse synthetic events and recordings.
4. Open **Settings…**, then **Eufy Account**, to try the **Mock Challenge Sandbox**.

## Connect to a live hub

1. Start `watchwall-hub` (it binds to `127.0.0.1:8791` by default).
2. Open **Settings…** and select **Hub Connection**. Enter the **Hub URL**, for example
   `http://127.0.0.1:8791`. For a remote hub, enter its bearer token in **Bearer Token** and
   choose **Save Token**.
3. Choose **Test Health**, then **Connect**. Open **Camera Wall** for the live grid or select a
   camera in the sidebar for Single Focus.
4. If **Auth Required** appears, open **Eufy Account** through that button or **Settings…**.
   Use **Submit CAPTCHA** or **Verify Code** as prompted. Eufy credentials are configured on the hub.

Hubs reachable over a LAN or Tailscale require a bearer token. The app stores tokens per hub in
macOS Keychain. The connection settings store keeps the last-used hub URL in `UserDefaults`.
The typed token, health result, and plaintext opt-in clear when the hub address changes or settings close.

**Transport security.** A hub address without a scheme defaults to HTTPS for every remote host
(`hub.watchwall.example` becomes `https://hub.watchwall.example`) and to HTTP only for loopback
(`localhost`, `127.0.0.1`, `::1`). A remote hub that is only reachable over plaintext must be entered as
`http://...`; the app then shows a warning and keeps **Test Health** and **Connect** disabled until you enable
**Allow plaintext HTTP (private VPN / Tailscale only)**. The opt-in resets whenever the hub address changes.
