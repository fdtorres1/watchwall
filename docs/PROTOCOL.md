# WatchWall Wire Protocol

Canonical specification of every byte and JSON shape exchanged between the WatchWall hub (`crates/hub`), the Node bridge sidecar (`bridge/`), and macOS clients (`apps/macos/`). The Rust crate `crates/protocol` is the single source of truth for types; this document is the language-neutral contract that the TypeScript bridge (Issue #4) and the Swift client (Issue #6) implement against. If this document and `crates/protocol` ever disagree, treat it as a bug and reconcile both in the same change.

All examples are synthetic. Camera IDs such as `"cam-living-room"` and `"cam-porch-solar"`, destinations such as `"u***@example.com"`, and tokens such as `"example-token-do-not-use"` are placeholders. Never place real IPs, hostnames, serial numbers, credentials, or personal paths in this file, fixtures, or tests.

## Table of Contents

1. [Versioning & JSON Compatibility Policy](#1-versioning--json-compatibility-policy)
2. [Binary WebSocket Media Frame Layout](#2-binary-websocket-media-frame-layout)
3. [Camera, Event, PTZ, SD Playback & Auth Models](#3-camera-event-ptz-sd-playback--auth-models)
4. [Hub REST API](#4-hub-rest-api)
5. [Client ↔ Hub WebSocket (`/ws`)](#5-client--hub-websocket-ws)
6. [Hub ↔ Bridge Loopback IPC (`/ipc`)](#6-hub--bridge-loopback-ipc)
7. [Cross-Language Alignment Notes](#7-cross-language-alignment-notes)

---

## 1. Versioning & JSON Compatibility Policy

| Constant | Value | Scope |
| --- | --- | --- |
| `PROTOCOL_VERSION` | `1` | JSON envelopes (client↔hub WS, hub↔bridge IPC) and `HealthResponse.protocol_version` |
| `BINARY_PROTOCOL_VERSION` | `1` | Byte 2 of the binary media frame header |

The two versions evolve independently. A breaking change to JSON bumps `PROTOCOL_VERSION`; a breaking change to the binary header bumps `BINARY_PROTOCOL_VERSION`.

### JSON conventions

- **Field names and enum tags are `snake_case`.** Tagged-union discriminators (`type`, `action`, `state`, `kind`) are also `snake_case`.
- **Timestamps are Unix epoch milliseconds**, encoded as unsigned 64-bit integers (`u64`). Field names ending in `_ms` carry this unit. Durations in seconds end in `_secs`.
- **Unknown JSON properties are ignored.** Unknown *fields* on known structs, enum payloads, and envelopes deserialize cleanly (the Rust crate does not use `deny_unknown_fields`). Clients, hub, and bridge MUST tolerate and drop properties they do not recognize. Do not enable strict/deny-unknown decoding.
- **Unknown enum values degrade gracefully** for enums that carry a `#[serde(other)]` fallback variant serialized as `"unknown"`:
  - `EventKind`
  - `ChargingStatus`
  - `TwoFactorMethod`
  - `ApiErrorCode`
  - `BridgeErrorCode`

  Other enums (`PowerMode`, `CameraCapability`, `StreamProfile`, `StreamState`, `PtzDirection`, `MediaCodec`) and the tagged unions (`PtzCommand`, `AuthState`, `AuthChallengeSubmission`) are closed at protocol v1: an unrecognized value fails deserialization. Adding a value to a closed enum requires a `PROTOCOL_VERSION` bump or an explicit capability negotiation.
- **Unknown message `type` tags fail deserialization.** `WsClientMessage`, `WsServerMessage`, `HubToBridgeMessage`, and `BridgeToHubMessage` have no fallback variant, so an unrecognized `type` is a serde error rather than a silently ignored message. Handlers SHOULD catch that failure and reply with an `error` message (`ApiError` `invalid_request` on WS, `BridgeError` `unsupported_operation` on IPC) instead of dropping the connection. Unknown fields inside a *known* `type` are still ignored.
- **Omitted `protocol_version` defaults to `1`** on all four envelopes.
- **Optional fields** (`field?` below) are omitted when absent; receivers also accept explicit `null`.
- **Version check:** the crate does not reject mismatched versions itself. A receiver that sees an envelope `protocol_version` it does not support SHOULD reply with an `error` message (`invalid_request` on WS, `unsupported_operation` on IPC) and close the socket.

---

## 2. Binary WebSocket Media Frame Layout

Media is carried as WebSocket **binary** messages. Exactly one frame per WebSocket message. All multi-byte integers are **big-endian**.

### Constants

| Name | Value |
| --- | --- |
| `FRAME_MAGIC` | ASCII `"WW"` = `0x57 0x57` |
| `BINARY_PROTOCOL_VERSION` | `1` |
| `FRAME_HEADER_LEN` | `24` |
| `MAX_FRAME_PAYLOAD_BYTES` | `16 * 1024 * 1024` = `16_777_216` (16 MiB) |

### Header and payload layout

| Offset | Size | Field | Type | Description |
| --- | --- | --- | --- | --- |
| `0..2` | 2 | `magic` | `[u8; 2]` | ASCII `"WW"` |
| `2` | 1 | `version` | `u8` | `1` |
| `3` | 1 | `codec` | `u8` | `1 = h264`, `2 = h265`, `3 = aac` |
| `4..6` | 2 | `flags` | `u16` BE | Bitmask, see below |
| `6..8` | 2 | `reserved` | `u16` BE | MUST be `0` |
| `8..12` | 4 | `stream_id` | `u32` BE | Correlates the frame with a `stream_subscribed` / `p2p_stream_started` / `sd_playback_started` session |
| `12..16` | 4 | `payload_len` | `u32` BE | `0..=16_777_216` |
| `16..24` | 8 | `pts_us` | `u64` BE | Monotonic presentation timestamp, microseconds (producer obligation; the wire decoder checks header syntax and payload bounds per frame, not cross-frame ordering) |
| `24..(24 + payload_len)` | `payload_len` | payload | bytes | Raw media payload |

Total frame length is exactly `24 + payload_len`.

### Flags (`u16` bitmask)

| Bit | Mask | Name | Meaning |
| --- | --- | --- | --- |
| 0 | `0x0001` | `KEYFRAME` | Access unit is an IDR / random-access point |
| 1 | `0x0002` | `PARAM_SET` | Payload carries parameter sets (H.264 SPS/PPS, H.265 VPS/SPS/PPS) |
| 2 | `0x0004` | `END_OF_STREAM` | Sender will emit no more frames for this `stream_id`; conventionally carries an empty payload |
| 3 | `0x0008` | `DISCONTINUITY` | Timeline break (reconnect, SD seek); decoders flush and re-sync on the next keyframe |

Bits `4..15` are undefined and MUST be `0`; frames with unknown bits are **rejected**.

### Payload formats

| Codec | Payload |
| --- | --- |
| `h264` (1) | Annex-B NAL access unit (start-code delimited) |
| `h265` (2) | Annex-B NAL access unit (start-code delimited) |
| `aac` (3) | Raw ADTS/AAC access unit bytes |
| any, with `END_OF_STREAM` | Conventionally empty (`payload_len = 0`), as constructed by `MediaFrame::end_of_stream`. The decoder only enforces `0..=MAX_FRAME_PAYLOAD_BYTES` and does **not** reject a non-empty EOS payload; receivers SHOULD ignore any EOS payload bytes |

A `PARAM_SET` frame is sent before the first keyframe of a subscription and whenever parameter sets change. The hub's GOP cache replays the latest parameter sets and most recent IDR GOP to new subscribers so decoders can start within 200 ms.

### Validation rules (zero-panic)

Decoders MUST return an error, never panic or over-read, on malformed input. A conforming decoder rejects a frame when:

1. Buffer is shorter than 24 bytes (**truncated header**).
2. `magic` is not `0x57 0x57` (**invalid magic**).
3. `version` is not `1` (**unsupported version**).
4. `codec` is not `1`, `2`, or `3` (**unknown codec**).
5. `flags` has any undefined bit set (**unknown flags**).
6. `reserved` is not `0` (**non-zero reserved**).
7. `payload_len` exceeds `16_777_216` (**payload too large**). Check this *before* allocating.
8. Total length `24 + payload_len` is computed with **checked addition** and overflow is an error.
9. Buffer length is less than `24 + payload_len` (**truncated payload**).
10. Buffer length is greater than `24 + payload_len` (**trailing bytes**).

Encoders MUST apply the same limits and refuse to produce invalid frames.

---

## 3. Camera, Event, PTZ, SD Playback & Auth Models

Field tables use Rust-ish types: `String`, `bool`, `u32`, `u64`, `f32`, `Vec<T>`, `Option<T>` (rendered `field?`).

### 3.1 Enumerations

| Type | JSON values |
| --- | --- |
| `PowerMode` | `"wired"`, `"battery_solar"` |
| `CameraCapability` | `"rtsp"`, `"p2p"`, `"ptz"`, `"talkback"`, `"sd_playback"` |
| `StreamProfile` | `"rtsp"`, `"p2p"`, `"p2p_hd"`, `"sd_playback"` |
| `StreamState` | `"idle"`, `"waking"`, `"connecting"`, `"live"`, `"reconnecting"`, `"offline"` |
| `ChargingStatus` | `"not_charging"`, `"charging"`, `"solar_charging"`, `"full"`, `"unknown"` |
| `PtzDirection` | `"up"`, `"down"`, `"left"`, `"right"` |
| `EventKind` | `"motion"`, `"person"`, `"pet"`, `"vehicle"`, `"ring"`, `"sound"`, `"crying"`, `"camera_offline"`, `"camera_online"`, `"battery_low"`, `"unknown"` |
| `TwoFactorMethod` | `"email"`, `"sms"`, `"authenticator_app"`, `"unknown"` |

### 3.2 Camera metadata and telemetry

**`CameraInfo`**

| Field | Type | Notes |
| --- | --- | --- |
| `id` | `String` | Stable synthetic/opaque ID, e.g. `"cam-living-room"` |
| `name` | `String` | Display name |
| `model?` | `String` | Marketing model name only; never a serial number |
| `power_mode` | `PowerMode` | |
| `capabilities` | `Vec<CameraCapability>` | Defaults to `[]` when omitted |
| `preferred_profile` | `StreamProfile` | |
| `stream` | `StreamTelemetry` | |
| `battery_solar?` | `BatterySolarTelemetry` | Present for `battery_solar` cameras |
| `last_snapshot_at_ms?` | `u64` | |
| `idle_sleep_timeout_secs?` | `u32` | |
| `enabled` | `bool` | Defaults to `true` when omitted |

**`StreamTelemetry`**

| Field | Type | Notes |
| --- | --- | --- |
| `state` | `StreamState` | |
| `active_profile?` | `StreamProfile` | |
| `stream_id?` | `u32` | |
| `video_codec?` | `MediaCodec` | `"h264"`, `"h265"`, or `"aac"` |
| `audio_codec?` | `MediaCodec` | |
| `width?` / `height?` | `u32` | |
| `fps?` | `f32` | |
| `bitrate_kbps?` | `u32` | |
| `last_frame_age_ms?` | `u64` | |
| `viewer_count` | `u32` | Defaults to `0` when omitted |
| `updated_at_ms?` | `u64` | |

**`BatterySolarTelemetry`** (every field optional)

| Field | Type | Notes |
| --- | --- | --- |
| `battery_percent?` | `u8` | |
| `charging_status?` | `ChargingStatus` | |
| `solar_panel_connected?` | `bool` | |
| `solar_charging_mw?` | `u32` | |
| `temperature_c?` | `i16` | |
| `wifi_rssi_dbm?` | `i16` | |
| `updated_at_ms?` | `u64` | |

**`SnapshotMetadata`**

| Field | Type | Notes |
| --- | --- | --- |
| `camera_id` | `String` | |
| `captured_at_ms` | `u64` | |
| `content_type` | `String` | MIME type, e.g. `"image/jpeg"` |
| `byte_len` | `u64` | |
| `width?` / `height?` | `u32` | |
| `etag?` | `String` | |

Example:

```json
{
  "id": "cam-porch-solar",
  "name": "Porch",
  "power_mode": "battery_solar",
  "capabilities": ["p2p", "sd_playback"],
  "preferred_profile": "p2p_hd",
  "stream": { "state": "idle", "viewer_count": 0 },
  "battery_solar": {
    "battery_percent": 82,
    "charging_status": "solar_charging",
    "solar_panel_connected": true
  },
  "last_snapshot_at_ms": 1767225000000,
  "enabled": true
}
```

### 3.3 PTZ

**`PtzCommand`** is an internally tagged union with tag `"action"`:

| `action` | Fields | Notes |
| --- | --- | --- |
| `"step"` | `direction: PtzDirection`, `duration_ms?: u32`, `speed?: u8` | Discrete nudge; both optional fields are omitted when absent |
| `"stop"` | none | Halts motion |
| `"preset"` | `preset_id: String` | Go to a preset |
| `"sweep_360"` | none | Full rotation sweep |
| `"calibrate"` | none | Re-home the motor |

```json
{ "action": "step", "direction": "left", "duration_ms": 250, "speed": 2 }
{ "action": "preset", "preset_id": "preset-1" }
{ "action": "stop" }
```

**`PtzCommandRequest`**: `camera_id: String`, `command: PtzCommand`.
**`PtzCommandResponse`**: `camera_id: String`, `accepted: bool` (defaults `false`), `message?: String`.

### 3.4 Events

**`EventRecord`**

| Field | Type | Notes |
| --- | --- | --- |
| `id` | `String` | Unique event ID |
| `camera_id` | `String` | |
| `kind` | `EventKind` | Unknown values decode as `"unknown"` |
| `occurred_at_ms` | `u64` | |
| `duration_ms?` | `u64` | |
| `label?` | `String` | |
| `confidence?` | `f32` | |
| `thumbnail_url?` | `String` | Relative hub path |
| `recording_id?` | `String` | SD recording covering this event |
| `acknowledged` | `bool` | Defaults to `false` |

**`EventQuery`** (also the `GET /api/v1/events` query string; every field optional)

| Field | Type | Notes |
| --- | --- | --- |
| `camera_id?` | `String` | |
| `kind?` | `EventKind` | |
| `since_ms?` | `u64` | |
| `until_ms?` | `u64` | |
| `limit?` | `u32` | Defaults and maximum are hub policy, not part of the crate |
| `cursor?` | `String` | Opaque pagination cursor |

**`EventListResponse`**: `events: Vec<EventRecord>` (defaults `[]`), `next_cursor?: String`.

### 3.5 SD playback

**`SdRecording`**: `recording_id: String`, `camera_id: String`, `start_time_ms: u64`, `end_time_ms: u64`, `duration_ms: u64`, `trigger_kind?: EventKind`, `thumbnail_url?: String`, `size_bytes?: u64`, `storage_path?: String`.

**`SdRecordingListRequest`**: `camera_id: String`, `from_ms?: u64`, `to_ms?: u64`, `limit?: u32`.

**`SdRecordingListResponse`**: `camera_id: String`, `recordings: Vec<SdRecording>` (defaults `[]`).

**`SdPlaybackStartRequest`**: `camera_id: String`, `recording_id: String`, `start_offset_ms?: u64`, `storage_path?: String`.

**`SdPlaybackStopRequest`**: `camera_id: String`, `session_id: String`.

**`SdPlaybackSession`**: `session_id: String`, `camera_id: String`, `recording_id: String`, `stream_id: u32`, `started_at_ms: u64`.

SD playback media arrives as ordinary binary frames (section 2) correlated by `stream_id`. Hubs and bridges conventionally begin a playback stream with a `DISCONTINUITY | PARAM_SET` frame (this is an operational convention, not enforced by the frame codec).

### 3.6 Auth, CAPTCHA & 2FA

**`CaptchaChallenge`**: `challenge_id: String`, `image_base64: String` (PNG/JPEG data, no data-URI prefix), `mime_type: String`, `expires_at_ms?: u64`.

**`TwoFactorChallenge`**: `challenge_id: String`, `method: TwoFactorMethod`, `destination_hint?: String` (masked, e.g. `"u***@example.com"`), `expires_at_ms?: u64`.

**`AuthState`** is an internally tagged union with tag `"state"`:

| `state` | Fields |
| --- | --- |
| `"unconfigured"` | none |
| `"connecting"` | none |
| `"authenticated"` | `session_expires_at_ms?: u64`, `authenticated_at_ms?: u64` |
| `"captcha_required"` | `challenge: CaptchaChallenge` (nested) |
| `"two_factor_required"` | `challenge: TwoFactorChallenge` (nested) |
| `"failed"` | `code: String`, `message: String`, `retryable: bool` (defaults `false`); no secrets |

**`AuthStatusResponse`**: `auth: AuthState`, `bridge_connected: bool` (defaults `false`), `updated_at_ms: u64`.

**`AuthChallengeSubmission`** is tagged with `"kind"`:

| `kind` | Fields |
| --- | --- |
| `"captcha"` | `challenge_id: String`, `answer: String` |
| `"two_factor"` | `challenge_id: String`, `code: String` |

**`AuthChallengeResponse`**: `accepted: bool` (defaults `false`), `auth: AuthState`, `message?: String`.

Secrets (passwords, tokens, one-time codes) MUST NOT be logged by any component. Codes appear only in `AuthChallengeSubmission` requests.

```json
{ "state": "two_factor_required", "challenge": { "challenge_id": "challenge-2", "method": "email", "destination_hint": "u***@example.com" } }
{ "kind": "two_factor", "challenge_id": "challenge-2", "code": "000000" }
```

---

## 4. Hub REST API

- **Base path:** `/api/v1`. Bodies are `application/json; charset=utf-8` unless noted.
- **Default bind:** `127.0.0.1:8791`.
- **Auth:** `Authorization: Bearer <token>` is required whenever the hub binds a non-loopback address **or** a token is configured (`WATCHWALL_AUTH_TOKEN`). Example: `Authorization: Bearer example-token-do-not-use`. Missing/invalid tokens produce `401` with `ApiErrorCode::unauthorized`.
- Where the path carries `{id}`, the camera ID is authoritative. A body `camera_id` that disagrees with the path yields `invalid_request`.

### Endpoints

These endpoints are the canonical M1/M2 hub API contract, implemented in Issues #2 and #5. Only `GET /api/v1/health` (the `HealthResponse` DTO baseline in `crates/hub`) exists today; the other routes are specified here and their DTOs live in `crates/protocol`.

| Method & path | Request | Response |
| --- | --- | --- |
| `GET /api/v1/health` | none | `HealthResponse` |
| `GET /api/v1/cameras` | none | `CameraListResponse` |
| `GET /api/v1/cameras/{id}/snapshot` | none | `200` JPEG body, `Content-Type: image/jpeg` |
| `POST /api/v1/cameras/{id}/snapshot` | none | `SnapshotRefreshResponse` |
| `POST /api/v1/cameras/{id}/stream/start` | `StreamStartRequest` | `StreamStartResponse` |
| `POST /api/v1/cameras/{id}/stream/stop` | `StreamStopRequest` | `StreamStopResponse` |
| `POST /api/v1/cameras/{id}/ptz` | `PtzCommandRequest` | `PtzCommandResponse` |
| `GET /api/v1/events` | query = `EventQuery` | `EventListResponse` |
| `GET /api/v1/cameras/{id}/recordings` | query params `from_ms?`, `to_ms?`, `limit?` (hub merges path `{id}` to build `SdRecordingListRequest`) | `SdRecordingListResponse` |
| `POST /api/v1/cameras/{id}/playback/start` | `SdPlaybackStartRequest` | `SdPlaybackSession` |
| `POST /api/v1/cameras/{id}/playback/stop` | `SdPlaybackStopRequest` | `204 No Content` (no response DTO) |
| `GET /api/v1/auth/status` | none | `AuthStatusResponse` |
| `POST /api/v1/auth/challenge` | `AuthChallengeSubmission` | `AuthChallengeResponse` |

### Response shapes

**`HealthResponse`** — matches `crates/protocol`:

```json
{ "status": "ok", "version": "0.1.0", "protocol_version": 1 }
```

**`CameraListResponse`**: `cameras: Vec<CameraInfo>`.

**`GET .../snapshot`** serves the most recent cached JPEG without waking a sleeping camera. `404 not_found` if none has ever been captured. `POST .../snapshot` forces a refresh (may wake a battery camera) and returns **`SnapshotRefreshResponse`**: `snapshot: SnapshotMetadata`; the JPEG is then fetched with `GET`.

**`StreamStartRequest`**: `camera_id: String`, `profile?: StreamProfile`, `idle_timeout_secs?: u32`. `idle_timeout_secs` applies to battery/solar P2P streams; the hub stops the stream that many seconds after the last viewer unsubscribes.
**`StreamStartResponse`**: `camera_id: String`, `stream_id: u32`, `profile: StreamProfile`, `state: StreamState`. The hub assigns `stream_id`; binary frames carry it.

**`StreamStopRequest`**: `camera_id: String`, `stream_id?: u32`.
**`StreamStopResponse`**: `camera_id: String`, `stopped: bool`, `active_viewers: u32`. `stopped` is `false` when other viewers still hold the stream.

### `ApiError`

All non-2xx JSON responses use:

```json
{
  "code": "camera_offline",
  "message": "Camera cam-porch-solar is offline",
  "details": "camera_id=cam-porch-solar"
}
```

| Field | Type | Notes |
| --- | --- | --- |
| `code` | `ApiErrorCode` | |
| `message` | `String` | Human-readable, no secrets |
| `details?` | `String` | Optional extra detail; a string, not an arbitrary JSON value |

| `ApiErrorCode` | Typical HTTP status |
| --- | --- |
| `unauthorized` | 401 |
| `not_found` | 404 |
| `invalid_request` | 400 |
| `conflict` | 409 |
| `unsupported_capability` | 422 |
| `bridge_unavailable` | 503 |
| `camera_offline` | 503 |
| `timeout` | 504 |
| `internal` | 500 |
| `unknown` | fallback for forward compatibility |

---

## 5. Client ↔ Hub WebSocket (`/ws`)

A single multiplexed WebSocket per client carries:

- **Text frames:** JSON control and event envelopes.
- **Binary frames:** media frames (section 2: 24-byte header + payload), correlated to subscriptions by `stream_id`.

Authentication follows section 4 (bearer header on the upgrade request). After upgrade the hub sends `hello`.

### Envelope structure

Both directions wrap the message in an envelope with a **nested** `message` object. The message is **not** flattened into the envelope.

```json
{
  "protocol_version": 1,
  "request_id": "req-001",
  "message": { "type": "ping", "timestamp_ms": 1767225600000 }
}
```

| Field | Type | Notes |
| --- | --- | --- |
| `protocol_version` | `u32` | `1` (defaults to `1` when omitted) |
| `request_id?` | `String` | Client-chosen correlation ID. The hub echoes it on direct replies; unsolicited pushes omit it |
| `message` | tagged union | `WsClientMessage` (client→hub) or `WsServerMessage` (hub→client) |

`protocol_version` is optional on input and defaults to `1`.

Both message unions are internally tagged: `#[serde(tag = "type", rename_all = "snake_case")]`.

### `WsClientMessage` (`WsClientEnvelope.message`)

| `type` | Payload fields | Reply |
| --- | --- | --- |
| `ping` | `timestamp_ms: u64` | `pong` |
| `subscribe_stream` | `camera_id: String`, `profile?: StreamProfile`, `idle_timeout_secs?: u32` | `stream_subscribed` (the hub assigns and returns `stream_id`), then binary frames |
| `unsubscribe_stream` | `camera_id: String`, `stream_id?: u32` | `stream_unsubscribed` |
| `subscribe_events` | `camera_ids?: Vec<String>` (defaults `[]`; empty means all cameras) | begins `event_received` pushes (and camera/telemetry updates) |
| `unsubscribe_events` | none | stops event pushes |
| `ptz_command` | `camera_id: String`, `command: PtzCommand` | `ptz_result` |
| `start_sd_playback` | `request: SdPlaybackStartRequest` | `sd_playback_started` |
| `stop_sd_playback` | `request: SdPlaybackStopRequest` | `sd_playback_stopped` |
| `submit_auth_challenge` | `submission: AuthChallengeSubmission` | `auth_state_changed` |

Example subscribe:

```json
{
  "protocol_version": 1,
  "request_id": "req-002",
  "message": { "type": "subscribe_stream", "camera_id": "cam-living-room", "profile": "rtsp", "idle_timeout_secs": 30 }
}
```

### `WsServerMessage` (`WsServerEnvelope.message`)

| `type` | Payload fields |
| --- | --- |
| `hello` | `hub_version: String`, `protocol_version: u32`, `cameras?: Vec<CameraInfo>` (defaults `[]`), `auth: AuthState` |
| `pong` | `timestamp_ms: u64` (echo of the ping value), `server_time_ms: u64` |
| `stream_subscribed` | `camera_id: String`, `stream_id: u32`, `profile: StreamProfile`, `state: StreamState` |
| `stream_unsubscribed` | `camera_id: String`, `stream_id: u32` |
| `camera_updated` | `camera: CameraInfo` |
| `stream_telemetry_updated` | `camera_id: String`, `telemetry: StreamTelemetry` |
| `snapshot_updated` | `snapshot: SnapshotMetadata` |
| `event_received` | `event: EventRecord` |
| `ptz_result` | `result: PtzCommandResponse` |
| `sd_playback_started` | `session: SdPlaybackSession` |
| `sd_playback_stopped` | `camera_id: String`, `session_id: String`, `stream_id: u32` |
| `auth_state_changed` | `auth: AuthState`, `bridge_connected: bool` (defaults `false`), `updated_at_ms: u64` |
| `error` | `error: ApiError` |

Example hello and error:

```json
{
  "protocol_version": 1,
  "message": {
    "type": "hello",
    "hub_version": "0.1.0",
    "protocol_version": 1,
    "cameras": [],
    "auth": { "state": "unconfigured" }
  }
}
```

```json
{
  "protocol_version": 1,
  "request_id": "req-002",
  "message": {
    "type": "error",
    "error": { "code": "camera_offline", "message": "Camera cam-porch-solar is offline" }
  }
}
```

### Behavior notes

- **Binary correlation:** a client MUST drop binary frames whose `stream_id` it has not subscribed to, and MUST tolerate frames arriving immediately after `stream_subscribed`.
- **Late join:** after `stream_subscribed` the hub sends cached `PARAM_SET` then the latest GOP starting at a `KEYFRAME`.
- **Unknown `type`:** an unrecognized `type` fails serde deserialization on either side (no fallback variant). The hub SHOULD reply to an undecodable client message with `error` (`invalid_request`); clients SHOULD log and skip a server message they cannot decode. Unknown fields on known messages are ignored.
- **Stream IDs:** the hub assigns `stream_id` and returns it in `stream_subscribed`; clients never choose it.
- **Keepalive:** clients SHOULD send `ping` at least every 30 s on idle connections.

---

## 6. Hub ↔ Bridge Loopback IPC

- **Endpoint:** `ws://127.0.0.1:8792/ipc`. Loopback only; the bridge refuses non-loopback binds. The hub spawns and supervises the bridge, and the bridge connects to (or is connected by) this endpoint as configured by the hub's launch environment.
- **Text frames:** JSON envelopes `HubToBridgeEnvelope` and `BridgeToHubEnvelope`.
- **Binary frames:** the shared 24-byte-header media frame (section 2, `MediaFrame`), sent **bridge → hub** only, for P2P and SD-playback streams. The hub fans these out to subscribed clients, rewriting `stream_id` only if needed to keep client-visible IDs unique.

### Envelope

Same nested shape as section 5:

```json
{
  "protocol_version": 1,
  "request_id": "ipc-001",
  "message": { "type": "list_cameras" }
}
```

| Field | Type | Notes |
| --- | --- | --- |
| `protocol_version` | `u32` | `1` (defaults to `1` when omitted) |
| `request_id?` | `String` | Hub-chosen for requests; the bridge echoes it on the corresponding response. Bridge-initiated pushes omit it |
| `message` | tagged union (`tag = "type"`, `snake_case`) | |

### `HubToBridgeMessage`

12 variants.

| `type` | Payload fields | Expected response |
| --- | --- | --- |
| `ping` | `timestamp_ms: u64` | `pong` |
| `get_auth_status` | none | `auth_state_changed` |
| `submit_auth_challenge` | `submission: AuthChallengeSubmission` | `auth_state_changed` |
| `list_cameras` | none | `camera_list` |
| `refresh_snapshot` | `camera_id: String` | `snapshot_captured` |
| `start_p2p_stream` | `camera_id: String`, `stream_id: u32`, `profile: StreamProfile`, `idle_timeout_secs?: u32` | `p2p_stream_started`, then binary frames |
| `stop_p2p_stream` | `camera_id: String`, `stream_id: u32` | `p2p_stream_stopped` |
| `ptz_command` | `camera_id: String`, `command: PtzCommand` | `ptz_result` |
| `list_sd_recordings` | `request: SdRecordingListRequest` | `sd_recording_list` |
| `start_sd_playback` | `stream_id: u32`, `request: SdPlaybackStartRequest` | `sd_playback_started`, then binary frames |
| `stop_sd_playback` | `camera_id: String`, `session_id: String`, `stream_id: u32` | `sd_playback_stopped` |
| `shutdown` | none | none; bridge exits cleanly |

For `start_p2p_stream` and `start_sd_playback` the **hub allocates `stream_id`** so media frames can be routed without a lookup race.

### `BridgeToHubMessage`

14 variants.

| `type` | Payload fields |
| --- | --- |
| `ready` | `bridge_version: String`, `protocol_version: u32`, `auth: AuthState`, `cameras?: Vec<BridgeCameraDescriptor>` (defaults `[]`) |
| `pong` | `timestamp_ms: u64` (echo of the ping value), `bridge_time_ms: u64` |
| `auth_state_changed` | `auth: AuthState`, `updated_at_ms: u64` |
| `camera_list` | `cameras?: Vec<BridgeCameraDescriptor>` (defaults `[]`) |
| `camera_state_updated` | `camera: BridgeCameraDescriptor` |
| `snapshot_captured` | `metadata: SnapshotMetadata`, `image_base64: String` |
| `p2p_stream_started` | `camera_id: String`, `stream_id: u32`, `profile: StreamProfile`, `video_codec?: MediaCodec`, `audio_codec?: MediaCodec` |
| `p2p_stream_stopped` | `camera_id: String`, `stream_id: u32`, `reason?: String` |
| `push_event` | `event: EventRecord`, `thumbnail_base64?: String`, `thumbnail_mime_type?: String` |
| `ptz_result` | `result: PtzCommandResponse` |
| `sd_recording_list` | `response: SdRecordingListResponse` |
| `sd_playback_started` | `session: SdPlaybackSession` |
| `sd_playback_stopped` | `camera_id: String`, `session_id: String`, `stream_id: u32`, `reason?: String` |
| `error` | `error: BridgeError` |

`MediaCodec` serializes as `"h264"`, `"h265"`, or `"aac"` in JSON (the binary header uses the numeric codes from section 2).

`snapshot_captured` carries JPEG (or other `content_type`) bytes inline as base64 in `image_base64` because snapshots are small and infrequent; media streams always use binary frames. `push_event` may carry an inline base64 thumbnail with its MIME type.

Example `ready` and `snapshot_captured`:

```json
{
  "protocol_version": 1,
  "message": {
    "type": "ready",
    "bridge_version": "0.1.0",
    "protocol_version": 1,
    "auth": { "state": "unconfigured" },
    "cameras": [
      {
        "id": "cam-porch-solar",
        "name": "Porch",
        "power_mode": "battery_solar",
        "capabilities": ["p2p", "sd_playback"],
        "battery_solar": { "battery_percent": 80, "charging_status": "solar_charging" },
        "online": true
      }
    ]
  }
}
```

```json
{
  "protocol_version": 1,
  "request_id": "ipc-002",
  "message": {
    "type": "snapshot_captured",
    "metadata": { "camera_id": "cam-porch-solar", "captured_at_ms": 1767225000000, "content_type": "image/jpeg", "byte_len": 3 },
    "image_base64": "AQID"
  }
}
```

### `BridgeError` and `BridgeCameraDescriptor`

**`BridgeError`**: `code: BridgeErrorCode`, `message: String`, `retryable?: bool` (defaults `false`).

**`BridgeCameraDescriptor`**

| Field | Type | Notes |
| --- | --- | --- |
| `id` | `String` | |
| `name` | `String` | |
| `model?` | `String` | |
| `power_mode` | `PowerMode` | |
| `capabilities` | `Vec<CameraCapability>` | Defaults to `[]` |
| `battery_solar?` | `BatterySolarTelemetry` | |
| `online` | `bool` | Defaults to `false` |

The hub merges descriptors into the client-facing `CameraInfo` (adding `preferred_profile`, `stream`, etc.).

### `BridgeErrorCode`

| Value | Meaning | Hub maps to `ApiErrorCode` |
| --- | --- | --- |
| `not_authenticated` | No valid Eufy session | `bridge_unavailable` |
| `challenge_required` | CAPTCHA or 2FA pending | `conflict` |
| `camera_not_found` | Unknown camera ID | `not_found` |
| `unsupported_operation` | Camera lacks the capability | `unsupported_capability` |
| `stream_busy` | Camera already streaming / P2P slot taken | `conflict` |
| `timeout` | Wake or request timed out | `timeout` |
| `upstream_error` | Eufy cloud/P2P failure | `bridge_unavailable` |
| `internal` | Bridge bug | `internal` |
| `unknown` | Forward-compat fallback | `internal` |

### Lifecycle

1. Hub starts the bridge; bridge opens the IPC socket and sends `ready`.
2. Hub sends `get_auth_status` then `list_cameras`.
3. Bridge emits `push_event`, `camera_state_updated`, and `auth_state_changed` whenever upstream state changes.
4. The hub sends `shutdown` before terminating; if the socket drops unexpectedly the hub restarts the bridge with exponential backoff and re-issues the setup calls, and in-flight `stream_id`s are invalidated (clients see `DISCONTINUITY` / `END_OF_STREAM`).

---

## 7. Cross-Language Alignment Notes

### 7.1 TypeScript (bridge, Issue #4)

Mirror the JSON shapes literally. Never rename fields to `camelCase`; keep `snake_case` on the wire. Use `number` for `u32`/ms timestamps (safe below 2^53); use `bigint` only where `pts_us` can exceed 2^53.

```ts
export const PROTOCOL_VERSION = 1;
export const BINARY_PROTOCOL_VERSION = 1;
export const FRAME_HEADER_LEN = 24;
export const MAX_FRAME_PAYLOAD_BYTES = 16 * 1024 * 1024;

export type Codec = 1 | 2 | 3; // h264 | h265 | aac

export const FrameFlags = {
  KEYFRAME: 0x0001,
  PARAM_SET: 0x0002,
  END_OF_STREAM: 0x0004,
  DISCONTINUITY: 0x0008,
} as const;
const KNOWN_FLAGS = 0x000f;

export interface MediaFrameHeader {
  version: number;
  codec: Codec;
  flags: number;
  streamId: number;
  payloadLen: number;
  ptsUs: bigint;
}

export type CameraId = string;
export type PowerMode = "wired" | "battery_solar";
export type CameraCapability = "rtsp" | "p2p" | "ptz" | "talkback" | "sd_playback";
export type StreamProfile = "rtsp" | "p2p" | "p2p_hd" | "sd_playback";
export type StreamState = "idle" | "waking" | "connecting" | "live" | "reconnecting" | "offline";
export type MediaCodecName = "h264" | "h265" | "aac";
export type ChargingStatus = "not_charging" | "charging" | "solar_charging" | "full" | "unknown";
export type PtzDirection = "up" | "down" | "left" | "right";
export type EventKind =
  | "motion" | "person" | "pet" | "vehicle" | "ring" | "sound" | "crying"
  | "camera_offline" | "camera_online" | "battery_low" | "unknown";
export type TwoFactorMethod = "email" | "sms" | "authenticator_app" | "unknown";

export interface StreamTelemetry {
  state: StreamState;
  active_profile?: StreamProfile;
  stream_id?: number;
  video_codec?: MediaCodecName;
  audio_codec?: MediaCodecName;
  width?: number;
  height?: number;
  fps?: number;
  bitrate_kbps?: number;
  last_frame_age_ms?: number;
  viewer_count?: number; // defaults to 0
  updated_at_ms?: number;
}

export interface BatterySolarTelemetry {
  battery_percent?: number;
  charging_status?: ChargingStatus;
  solar_panel_connected?: boolean;
  solar_charging_mw?: number;
  temperature_c?: number;
  wifi_rssi_dbm?: number;
  updated_at_ms?: number;
}

export interface SnapshotMetadata {
  camera_id: CameraId;
  captured_at_ms: number;
  content_type: string;
  byte_len: number;
  width?: number;
  height?: number;
  etag?: string;
}

export interface CameraInfo {
  id: CameraId;
  name: string;
  model?: string;
  power_mode: PowerMode;
  capabilities?: CameraCapability[]; // defaults to []
  preferred_profile: StreamProfile;
  stream: StreamTelemetry;
  battery_solar?: BatterySolarTelemetry;
  last_snapshot_at_ms?: number;
  idle_sleep_timeout_secs?: number;
  enabled?: boolean; // defaults to true
}

export type PtzCommand =
  | { action: "step"; direction: PtzDirection; duration_ms?: number; speed?: number }
  | { action: "stop" }
  | { action: "preset"; preset_id: string }
  | { action: "sweep_360" }
  | { action: "calibrate" };

export interface PtzCommandResponse { camera_id: CameraId; accepted?: boolean; message?: string }

export interface EventRecord {
  id: string;
  camera_id: CameraId;
  kind: EventKind;
  occurred_at_ms: number;
  duration_ms?: number;
  label?: string;
  confidence?: number;
  thumbnail_url?: string;
  recording_id?: string;
  acknowledged?: boolean; // defaults to false
}

export interface SdRecording {
  recording_id: string;
  camera_id: CameraId;
  start_time_ms: number;
  end_time_ms: number;
  duration_ms: number;
  trigger_kind?: EventKind;
  thumbnail_url?: string;
  size_bytes?: number;
  storage_path?: string;
}
export interface SdRecordingListRequest { camera_id: CameraId; from_ms?: number; to_ms?: number; limit?: number }
export interface SdRecordingListResponse { camera_id: CameraId; recordings?: SdRecording[] }
export interface SdPlaybackStartRequest { camera_id: CameraId; recording_id: string; start_offset_ms?: number; storage_path?: string }
export interface SdPlaybackStopRequest { camera_id: CameraId; session_id: string }
export interface SdPlaybackSession { session_id: string; camera_id: CameraId; recording_id: string; stream_id: number; started_at_ms: number }

export interface CaptchaChallenge { challenge_id: string; image_base64: string; mime_type: string; expires_at_ms?: number }
export interface TwoFactorChallenge { challenge_id: string; method: TwoFactorMethod; destination_hint?: string; expires_at_ms?: number }

export type AuthState =
  | { state: "unconfigured" }
  | { state: "connecting" }
  | { state: "authenticated"; session_expires_at_ms?: number; authenticated_at_ms?: number }
  | { state: "captcha_required"; challenge: CaptchaChallenge }
  | { state: "two_factor_required"; challenge: TwoFactorChallenge }
  | { state: "failed"; code: string; message: string; retryable?: boolean };

export type AuthChallengeSubmission =
  | { kind: "captcha"; challenge_id: string; answer: string }
  | { kind: "two_factor"; challenge_id: string; code: string };

export type BridgeErrorCode =
  | "not_authenticated" | "challenge_required" | "camera_not_found"
  | "unsupported_operation" | "stream_busy" | "timeout"
  | "upstream_error" | "internal" | "unknown";

export interface BridgeError { code: BridgeErrorCode; message: string; retryable?: boolean }

export interface BridgeCameraDescriptor {
  id: CameraId;
  name: string;
  model?: string;
  power_mode: PowerMode;
  capabilities?: CameraCapability[];
  battery_solar?: BatterySolarTelemetry;
  online?: boolean; // defaults to false
}

export interface Envelope<M> {
  protocol_version?: number; // defaults to 1 when omitted
  request_id?: string;
  message: M;
}

export type HubToBridgeEnvelope = Envelope<HubToBridgeMessage>;
export type BridgeToHubEnvelope = Envelope<BridgeToHubMessage>;

export type HubToBridgeMessage =
  | { type: "ping"; timestamp_ms: number }
  | { type: "get_auth_status" }
  | { type: "submit_auth_challenge"; submission: AuthChallengeSubmission }
  | { type: "list_cameras" }
  | { type: "refresh_snapshot"; camera_id: CameraId }
  | { type: "start_p2p_stream"; camera_id: CameraId; stream_id: number; profile: StreamProfile; idle_timeout_secs?: number }
  | { type: "stop_p2p_stream"; camera_id: CameraId; stream_id: number }
  | { type: "ptz_command"; camera_id: CameraId; command: PtzCommand }
  | { type: "list_sd_recordings"; request: SdRecordingListRequest }
  | { type: "start_sd_playback"; stream_id: number; request: SdPlaybackStartRequest }
  | { type: "stop_sd_playback"; camera_id: CameraId; session_id: string; stream_id: number }
  | { type: "shutdown" };

export type BridgeToHubMessage =
  | { type: "ready"; bridge_version: string; protocol_version: number; auth: AuthState; cameras?: BridgeCameraDescriptor[] }
  | { type: "pong"; timestamp_ms: number; bridge_time_ms: number }
  | { type: "auth_state_changed"; auth: AuthState; updated_at_ms: number }
  | { type: "camera_list"; cameras?: BridgeCameraDescriptor[] }
  | { type: "camera_state_updated"; camera: BridgeCameraDescriptor }
  | { type: "snapshot_captured"; metadata: SnapshotMetadata; image_base64: string }
  | { type: "p2p_stream_started"; camera_id: CameraId; stream_id: number; profile: StreamProfile; video_codec?: MediaCodecName; audio_codec?: MediaCodecName }
  | { type: "p2p_stream_stopped"; camera_id: CameraId; stream_id: number; reason?: string }
  | { type: "push_event"; event: EventRecord; thumbnail_base64?: string; thumbnail_mime_type?: string }
  | { type: "ptz_result"; result: PtzCommandResponse }
  | { type: "sd_recording_list"; response: SdRecordingListResponse }
  | { type: "sd_playback_started"; session: SdPlaybackSession }
  | { type: "sd_playback_stopped"; camera_id: CameraId; session_id: string; stream_id: number; reason?: string }
  | { type: "error"; error: BridgeError };

/** Unknown error codes MUST be tolerated: treat unrecognized codes as "unknown". */
export function normalizeBridgeErrorCode(v: string): BridgeErrorCode {
  const known = ["not_authenticated", "challenge_required", "camera_not_found",
    "unsupported_operation", "stream_busy", "timeout", "upstream_error", "internal"];
  return (known.includes(v) ? v : "unknown") as BridgeErrorCode;
}

export function encodeFrame(h: Omit<MediaFrameHeader, "version" | "payloadLen">, payload: Uint8Array): Uint8Array {
  if (payload.length > MAX_FRAME_PAYLOAD_BYTES) throw new RangeError("payload too large");
  if ((h.flags & ~KNOWN_FLAGS) !== 0) throw new RangeError("unknown flags");
  const out = new Uint8Array(FRAME_HEADER_LEN + payload.length);
  const dv = new DataView(out.buffer);
  out[0] = 0x57; out[1] = 0x57;                       // "WW"
  out[2] = BINARY_PROTOCOL_VERSION;
  out[3] = h.codec;
  dv.setUint16(4, h.flags, false);                    // big-endian
  dv.setUint16(6, 0, false);                          // reserved
  dv.setUint32(8, h.streamId, false);
  dv.setUint32(12, payload.length, false);
  dv.setBigUint64(16, h.ptsUs, false);
  out.set(payload, FRAME_HEADER_LEN);
  return out;
}

export function decodeFrame(buf: Uint8Array): { header: MediaFrameHeader; payload: Uint8Array } {
  if (buf.length < FRAME_HEADER_LEN) throw new RangeError("truncated header");
  const dv = new DataView(buf.buffer, buf.byteOffset, buf.byteLength);
  if (buf[0] !== 0x57 || buf[1] !== 0x57) throw new RangeError("invalid magic");
  if (buf[2] !== BINARY_PROTOCOL_VERSION) throw new RangeError("unsupported version");
  const codec = buf[3];
  if (codec !== 1 && codec !== 2 && codec !== 3) throw new RangeError("unknown codec");
  const flags = dv.getUint16(4, false);
  if ((flags & ~KNOWN_FLAGS) !== 0) throw new RangeError("unknown flags");
  if (dv.getUint16(6, false) !== 0) throw new RangeError("non-zero reserved");
  const streamId = dv.getUint32(8, false);
  const payloadLen = dv.getUint32(12, false);
  if (payloadLen > MAX_FRAME_PAYLOAD_BYTES) throw new RangeError("payload too large");
  const total = FRAME_HEADER_LEN + payloadLen;      // safe: < 2^53
  if (buf.length < total) throw new RangeError("truncated payload");
  if (buf.length > total) throw new RangeError("trailing bytes");
  const ptsUs = dv.getBigUint64(16, false);
  return {
    header: { version: 1, codec: codec as Codec, flags, streamId, payloadLen, ptsUs },
    payload: buf.subarray(FRAME_HEADER_LEN, total),
  };
}
```

Node tips: when slicing a `Buffer` for a `DataView`, pass `byteOffset` and `byteLength` (pooled buffers share an `ArrayBuffer`). Send frames with `ws.send(frame, { binary: true })`. Mind WebSocket backpressure (`ws.bufferedAmount`) and drop non-keyframes first when a consumer lags.

### 7.2 Swift (macOS client, Issue #6)

JSON: use `Codable` with `JSONDecoder.keyDecodingStrategy = .convertFromSnakeCase` and the matching encoder strategy. Model tagged unions as enums with a custom `init(from:)` that switches on the tag key (`type`, `action`, `state`, `kind`). For enums with an `unknown` fallback, decode the raw `String` and map unrecognized values to `.unknown`. Do not use a strict decoder that rejects extra keys. Timestamps are `UInt64` milliseconds; convert with `Date(timeIntervalSince1970: Double(ms) / 1000)`.

```swift
enum EventKind: String, Codable {
    case motion, person, pet, vehicle, ring, sound, crying
    case cameraOffline = "camera_offline"
    case cameraOnline = "camera_online"
    case batteryLow = "battery_low"
    case unknown

    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = EventKind(rawValue: raw) ?? .unknown
    }
}

struct WsEnvelope<Message: Codable>: Codable {
    var protocolVersion: UInt32
    var requestId: String?
    var message: Message

    private enum CodingKeys: String, CodingKey {
        case protocolVersion, requestId, message
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        protocolVersion = try container.decodeIfPresent(UInt32.self, forKey: .protocolVersion) ?? 1
        requestId = try container.decodeIfPresent(String.self, forKey: .requestId)
        message = try container.decode(Message.self, forKey: .message)
    }
}
```

(`.convertFromSnakeCase` handles `protocol_version`/`request_id`; explicit `rawValue`s are needed for enum string values, which strategies do not touch.)

Mapping notes against `crates/protocol` (enum string values are never touched by key strategies, so give irregular ones explicit raw values):

```swift
enum StreamProfile: String, Codable {
    case rtsp
    case p2p
    case p2pHd = "p2p_hd"
    case sdPlayback = "sd_playback"
}

enum CameraCapability: String, Codable {
    case rtsp, p2p, ptz, talkback
    case sdPlayback = "sd_playback"
}

enum PtzCommand: Codable {          // tag key: "action"
    case step(direction: PtzDirection, durationMs: UInt32?, speed: UInt8?)
    case stop
    case preset(presetId: String)
    case sweep360                   // wire value "sweep_360"
    case calibrate
}

enum AuthState: Codable {           // tag key: "state"
    case unconfigured, connecting
    case authenticated(sessionExpiresAtMs: UInt64?, authenticatedAtMs: UInt64?)
    case captchaRequired(challenge: CaptchaChallenge)        // nested "challenge" object
    case twoFactorRequired(challenge: TwoFactorChallenge)    // nested "challenge" object
    case failed(code: String, message: String, retryable: Bool)
}
```

- `.convertFromSnakeCase` does not convert the raw string `"sweep_360"`, `"p2p_hd"`, or `"sd_playback"`; map them with explicit raw values or custom `init(from:)`.
- Fields documented as defaulting (`capabilities` → `[]`, `enabled` → `true`, `viewer_count` → `0`, `acknowledged` → `false`, `bridge_connected` → `false`, `retryable` → `false`, `online` → `false`, `protocol_version` → `1`) MUST be decoded with `decodeIfPresent` and the documented default.
- Optional fields are omitted on encode; use `encodeIfPresent`.
- Unknown `type` / `action` / `state` / `kind` tags are a decode failure; surface it and keep the socket alive. Only the enums listed in section 1 map unknown raw values to `.unknown`.

Binary header parsing — read big-endian by hand; never use `withUnsafeBytes { $0.load(as:) }` on unaligned offsets.

```swift
struct MediaFrameHeader {
    static let length = 24
    static let maxPayload = 16 * 1024 * 1024
    let codec: UInt8            // 1 h264, 2 h265, 3 aac
    let flags: UInt16
    let streamID: UInt32
    let payloadLen: UInt32
    let ptsUs: UInt64
}

enum FrameError: Error { case truncated, badMagic, badVersion, badCodec, badFlags, badReserved, tooLarge, trailing }

func parseFrame(_ data: Data) throws -> (MediaFrameHeader, Data) {
    let d = data.startIndex
    guard data.count >= MediaFrameHeader.length else { throw FrameError.truncated }
    func u16(_ o: Int) -> UInt16 { (UInt16(data[d + o]) << 8) | UInt16(data[d + o + 1]) }
    func u32(_ o: Int) -> UInt32 { (UInt32(u16(o)) << 16) | UInt32(u16(o + 2)) }
    func u64(_ o: Int) -> UInt64 { (UInt64(u32(o)) << 32) | UInt64(u32(o + 4)) }
    guard data[d] == 0x57, data[d + 1] == 0x57 else { throw FrameError.badMagic }
    guard data[d + 2] == 1 else { throw FrameError.badVersion }
    let codec = data[d + 3]
    guard (1...3).contains(codec) else { throw FrameError.badCodec }
    let flags = u16(4)
    guard flags & ~0x000F == 0 else { throw FrameError.badFlags }
    guard u16(6) == 0 else { throw FrameError.badReserved }
    let len = u32(12)
    guard len <= UInt32(MediaFrameHeader.maxPayload) else { throw FrameError.tooLarge }
    let total = MediaFrameHeader.length + Int(len)
    guard data.count >= total else { throw FrameError.truncated }
    guard data.count == total else { throw FrameError.trailing }
    let header = MediaFrameHeader(codec: codec, flags: flags, streamID: u32(8), payloadLen: len, ptsUs: u64(16))
    return (header, data.subdata(in: (d + 24)..<(d + total)))
}
```

**VideoToolbox pipeline guidance**

- **Format description from `PARAM_SET` frames.** For H.264, split the Annex-B payload on start codes, collect the SPS and PPS NAL units (types 7 and 8), and call `CMVideoFormatDescriptionCreateFromH264ParameterSets`. For H.265, collect VPS/SPS/PPS (types 32/33/34) and call `CMVideoFormatDescriptionCreateFromHEVCParameterSets`. Rebuild the `CMFormatDescription` (and the `VTDecompressionSession`, if the dimensions change) each time a `PARAM_SET` arrives with different bytes.
- **Access units to `CMSampleBuffer`.** VideoToolbox wants AVCC/HVCC (4-byte big-endian length prefix), not Annex-B. Convert each access unit by replacing start codes with 4-byte lengths, drop in-band SPS/PPS/VPS (carried by the format description), wrap the result in a `CMBlockBuffer`, and create a `CMSampleBuffer` with `presentationTimeStamp = CMTime(value: Int64(ptsUs), timescale: 1_000_000)`. Mark non-keyframes with `kCMSampleAttachmentKey_NotSync`.
- **Display.** Enqueue sample buffers into `AVSampleBufferDisplayLayer` (it decodes with VideoToolbox) or feed a `VTDecompressionSession` directly. Set `kCMSampleAttachmentKey_DisplayImmediately` for live streams to minimize latency.
- **Flags.** On `DISCONTINUITY`, flush the layer and wait for the next `KEYFRAME` before enqueuing. On `END_OF_STREAM`, tear down the stream's session. Discard non-keyframes that arrive before the first keyframe.
- **Audio.** `aac` payloads are ADTS access units. Strip or parse the 7-byte (or 9-byte with CRC) ADTS header to build an `AudioStreamBasicDescription` (or configure `AVAudioConverter`), and schedule against the same timebase as the video `pts_us`.
- **Transport.** `URLSessionWebSocketTask.receive()` returns `.data(Data)` for binary frames and `.string(String)` for JSON. Handle both on one receive loop and route binary frames by `stream_id`.

---

## Appendix: Change Policy

- Additive changes (new optional fields, new `unknown`-fallback enum values) do **not** bump `PROTOCOL_VERSION`. New message `type`s fail deserialization on peers that do not know them, so add them only when peers handle that failure (reply with `error`) or after capability negotiation.
- Removing or renaming fields, changing a field's type or meaning, or adding values to closed enums bumps `PROTOCOL_VERSION`.
- Changing the header layout, flag semantics, codec numbering, or limits bumps `BINARY_PROTOCOL_VERSION`.
- Update this file, `crates/protocol`, the bridge types, and the Swift models together in one change set.
