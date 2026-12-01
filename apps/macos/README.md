# WatchWall macOS app

Native SwiftUI client for WatchWall (Swift 6.0, macOS 15.0+, Universal `arm64` + `x86_64`).
It is one SwiftPM package with four public products and an internal app library:

| Module | Kind | Purpose |
| --- | --- | --- |
| `WatchWallProtocol` | library | Wire contracts shared with the hub: JSON models/envelopes and the 24-byte binary media frame codec (`MediaFrame`). |
| `WatchWallClient` | library | Hub address parsing (`HubEndpoint`), typed REST client, the multiplexed `/ws` connection manager (`HubConnectionManager`), and Keychain bearer-token storage. |
| `WatchWallVideo` | library | Annex B parsing, VideoToolbox-ready sample buffers, `AVSampleBufferDisplayLayer` rendering (`VideoDisplayLayerView`), and the synthetic mock stream used for previews and tests. |
| `WatchWallAppCore` | internal library | App model and SwiftUI views for camera selection, the video viewport, and hub settings. |
| `WatchWallApp` | executable | SwiftUI entry point and window scene. |

The package includes protocol, client, video, and app test targets. `WatchWallAppTests` imports
`WatchWallAppCore` and verifies camera switches and early-frame recovery with synthetic H.264 video.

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

1. Keep the sidebar mode on **Mock Preview** and click **Start Mock Preview** (or pick a camera).
2. Select another camera to switch streams, or toggle **H.264 / H.265** to restart with the other codec.
3. The HUD shows camera, codec, resolution, decoded frames, and frames dropped before a keyframe.

## Connect to a live hub

1. Start `watchwall-hub` (it binds to `127.0.0.1:8791` by default).
2. Open **Hub Settings…**, enter the hub URL (for example `http://127.0.0.1:8791`), and choose **Test Health**.
3. Choose **Connect**, then select a camera in the sidebar.

Hubs reachable over a LAN or Tailscale require a bearer token. Enter it in the secure field and choose
**Save Token**; it is stored per hub in the macOS Keychain and is never logged. Only the last-used hub URL is
kept in `UserDefaults`. Drafts (typed token, health result, plaintext opt-in) are cleared when the hub address
changes or the sheet closes.

**Transport security.** A hub address without a scheme defaults to HTTPS for every remote host
(`hub.watchwall.example` becomes `https://hub.watchwall.example`) and to HTTP only for loopback
(`localhost`, `127.0.0.1`, `::1`). A remote hub that is only reachable over plaintext must be entered as
`http://...`; the app then shows a warning and keeps **Test Health** and **Connect** disabled until you enable
**Allow plaintext HTTP (private VPN / Tailscale only)**. The opt-in resets whenever the hub address changes.
