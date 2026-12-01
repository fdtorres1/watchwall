# WatchWall Eufy bridge

The bridge is an isolated Node.js 20+ sidecar. It handles Eufy sign-in and interactive challenges, push events and snapshots, on-demand P2P livestreams, PTZ, and SD-card recordings and playback. The Rust hub communicates with it over loopback WebSocket IPC at `ws://127.0.0.1:8792/ipc`. See [the protocol specification](../docs/PROTOCOL.md#6-hub--bridge-loopback-ipc) for the JSON messages and binary frames.

The same loopback listener serves `GET /health`, `GET /auth/status`, and `POST /auth/challenge`. The challenge POST accepts the current challenge ID and a CAPTCHA answer or two-factor code as JSON, with a 64 KiB body limit. It returns the resulting auth state and whether the challenge was accepted.

Session data is stored in `eufy-session.json` under the configured data directory, with file mode `0600` and directory mode `0700`. Keep credentials, session data, and serial mappings in private local configuration.

| Environment variable | Default or example |
| --- | --- |
| `EUFY_USERNAME` | Unset. Example `camera-user@example.invalid` |
| `EUFY_PASSWORD` | Unset. Supply privately |
| `EUFY_COUNTRY` | `US` |
| `EUFY_TRUSTED_DEVICE_NAME` | `watchwall-bridge` |
| `WATCHWALL_BRIDGE_HOST` | `127.0.0.1`. Also accepts `localhost`, `::1`, and `[::1]` |
| `WATCHWALL_BRIDGE_PORT` | `8792`. Set `0` for an ephemeral port |
| `WATCHWALL_BRIDGE_PATH` | `/ipc` |
| `WATCHWALL_BRIDGE_DATA_DIR` | Falls back to `WATCHWALL_DATA_DIR`, then `./data` |
| `WATCHWALL_BRIDGE_LOG_LEVEL` | `info`. Also accepts `debug`, `warn`, and `error` |
| `WATCHWALL_BRIDGE_BATTERY_IDLE_TIMEOUT_SECS` | `60` |
| `WATCHWALL_BRIDGE_WAKE_TIMEOUT_MS` | `15000` |
| `WATCHWALL_BRIDGE_BACKPRESSURE_BYTES` | `4194304` |
| `WATCHWALL_BRIDGE_WAKE_ON_MOTION` | Disabled. Set `1` or `true` to prewarm battery cameras on motion |
| `WATCHWALL_BRIDGE_CAMERA_ID_MAP` | `{}`. Example `{"SYNTHETIC-DEVICE":"cam-demo"}` |

Run from the repository root:

```sh
./scripts/ssd-run bash -lc 'cd bridge && npm ci'
./scripts/ssd-run bash -lc 'cd bridge && npm run typecheck && npm run build && npm test'
./scripts/ssd-run bash -lc 'cd bridge && WATCHWALL_BRIDGE_DATA_DIR="$TMPDIR/../data/bridge" npm start'
```
