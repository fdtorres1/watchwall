import assert from "node:assert/strict";
import test from "node:test";
import { assertLoopbackHost, loadConfig } from "../src/config.js";
import {
  codecNameToWire,
  decodeFrame,
  encodeEndOfStreamFrame,
  encodeFrame,
  FRAME_HEADER_LEN,
  FrameDecodeError,
  FrameFlags,
  MAX_FRAME_PAYLOAD_BYTES,
  wireToCodecName,
  type Codec,
  type FrameDecodeErrorCode,
} from "../src/protocol/frame.js";
import {
  buildBridgeEnvelope,
  normalizeBridgeErrorCode,
  normalizeChargingStatus,
  normalizeEventKind,
  normalizeTwoFactorMethod,
  parseHubToBridgeEnvelope,
  type HubToBridgeMessage,
} from "../src/protocol/types.js";
import { createLogger, redactForLog } from "../src/util/logger.js";

const streamId = 0x01020304;
const ptsUs = 0x0102030405060708n;

test("binary media matches all Rust golden vectors", () => {
  const cases: [Codec, number, number[]][] = [
    [1, 2, [0, 0, 0, 1, 0x67, 0x42, 0, 0, 0, 1, 0x68, 0xce]],
    [1, 1, [0, 0, 0, 1, 0x65, 0x88]],
    [2, 2, [0, 0, 0, 1, 0x40, 1, 0, 0, 0, 1, 0x42, 1, 0, 0, 0, 1, 0x44, 1]],
    [3, 0, [0xff, 0xf1, 0x50, 0x80, 0, 0xff, 0xfc]],
    [1, 4, []],
  ];
  for (const [codec, flags, bytes] of cases) {
    const payload = Uint8Array.from(bytes);
    const header = { codec, flags, streamId, ptsUs };
    const goldenHeader = [
      0x57, 0x57, 1, codec, 0, flags, 0, 0, 1, 2, 3, 4,
      0, 0, 0, bytes.length, 1, 2, 3, 4, 5, 6, 7, 8,
    ];
    const goldenFrame = Uint8Array.from([...goldenHeader, ...bytes]);
    const encoded = flags === FrameFlags.END_OF_STREAM
      ? encodeEndOfStreamFrame(streamId, codec, ptsUs)
      : encodeFrame(header, payload);
    assert.deepEqual(encoded, goldenFrame);
    assert.deepEqual(decodeFrame(goldenFrame), {
      header: { ...header, version: 1, payloadLen: bytes.length },
      payload,
    });
  }
  for (const codec of ["h264", "h265", "aac"] as const) {
    assert.equal(wireToCodecName(codecNameToWire(codec)), codec);
  }
});

function assertDecodeError(bytes: Uint8Array, code: FrameDecodeErrorCode): void {
  assert.throws(() => decodeFrame(bytes), (error) => error instanceof FrameDecodeError && error.code === code);
}

test("all malformed binary frame cases return the expected error", () => {
  const base = encodeFrame({ codec: 1, flags: 0, streamId, ptsUs }, new Uint8Array());
  for (let length = 0; length < FRAME_HEADER_LEN; length++) {
    assertDecodeError(base.subarray(0, length), "truncated_header");
  }
  const mutations: [number, number, FrameDecodeErrorCode][] = [
    [0, 0, "invalid_magic"],
    [1, 0, "invalid_magic"],
    [2, 0, "unsupported_version"],
    [2, 2, "unsupported_version"],
    [2, 255, "unsupported_version"],
    [3, 0, "unknown_codec"],
    [3, 4, "unknown_codec"],
    [3, 255, "unknown_codec"],
    [5, 16, "unknown_flags"],
    [4, 128, "unknown_flags"],
    [7, 1, "non_zero_reserved"],
    [15, 1, "truncated_payload"],
  ];
  for (const [index, byte, code] of mutations) {
    const malformed = base.slice();
    malformed[index] = byte;
    assertDecodeError(malformed, code);
  }
  for (const size of [MAX_FRAME_PAYLOAD_BYTES + 1, 0xffffffff]) {
    const malformed = base.slice();
    new DataView(malformed.buffer).setUint32(12, size, false);
    assertDecodeError(malformed, "payload_too_large");
  }
  assertDecodeError(Uint8Array.from([...base, 0]), "trailing_bytes");
});

test("encoder refuses invalid codec, flags, stream IDs, timestamps, and oversized payloads", () => {
  const base = { codec: 1 as Codec, flags: 0, streamId, ptsUs };
  const empty = new Uint8Array();
  for (const invalid of [
    { codec: 4 as Codec },
    { flags: 16 }, { flags: 0x100000000 }, { flags: -1 }, { flags: 1.5 },
    { streamId: -1 }, { streamId: 0x100000000 }, { streamId: 1.5 },
    { ptsUs: -1n }, { ptsUs: 0x10000000000000000n },
  ]) assert.throws(() => encodeFrame({ ...base, ...invalid }, empty), RangeError);
  assert.throws(() => encodeFrame(base, new Uint8Array(MAX_FRAME_PAYLOAD_BYTES + 1)), RangeError);
  const max = encodeFrame({ ...base, streamId: 0xffffffff, ptsUs: 0xffffffffffffffffn }, empty);
  assert.equal(decodeFrame(max).header.ptsUs, 0xffffffffffffffffn);
});

test("decodes Node Buffer slices using their own byte offset and length", () => {
  const encoded = encodeFrame({ codec: 1, flags: 0, streamId, ptsUs }, Uint8Array.of(1));
  const slice = Buffer.concat([Buffer.from([0xaa, 0xbb]), encoded, Buffer.from([0xcc])]).subarray(2, -1);
  assert.ok(slice.byteOffset > 0);
  const decoded = decodeFrame(slice);
  assert.deepEqual(decoded.header, decodeFrame(encoded).header);
  assert.deepEqual([...decoded.payload], [1]);
});

const camera_id = "cam-test";
const session_id = "session-test";
const stream_id = 21;

test("all hub IPC variants round-trip in a correlated envelope", () => {
  const messages: HubToBridgeMessage[] = [
    { type: "ping", timestamp_ms: 1767225600000 },
    { type: "get_auth_status" },
    { type: "submit_auth_challenge", submission: { kind: "captcha", challenge_id: "test", answer: "synthetic" } },
    { type: "list_cameras" },
    { type: "refresh_snapshot", camera_id },
    { type: "start_p2p_stream", camera_id, stream_id, profile: "p2p_hd", idle_timeout_secs: 10 },
    { type: "stop_p2p_stream", camera_id, stream_id },
    { type: "ptz_command", camera_id, command: { action: "step", direction: "up", duration_ms: 100, speed: 2 } },
    { type: "list_sd_recordings", request: { camera_id, from_ms: 1, to_ms: 2, limit: 3 } },
    { type: "start_sd_playback", stream_id, request: { camera_id, recording_id: "rec-test", start_offset_ms: 10 } },
    { type: "stop_sd_playback", camera_id, session_id, stream_id },
    { type: "shutdown" },
    { type: "submit_auth_challenge", submission: { kind: "two_factor", challenge_id: "test", code: "000000" } },
    { type: "ptz_command", camera_id, command: { action: "preset", preset_id: "preset-test" } },
  ];
  for (const message of messages) {
    const envelope = { protocol_version: 1, request_id: "request-test", message };
    assert.deepEqual(parseHubToBridgeEnvelope(JSON.stringify(envelope)), { ok: true, envelope });
  }
});

test("IPC defaults version and omits absent fields and unknown additive properties", () => {
  const result = parseHubToBridgeEnvelope(JSON.stringify({
    request_id: null,
    extension: true,
    message: {
      type: "start_sd_playback", stream_id, future: [],
      request: { camera_id, recording_id: "rec-test", start_offset_ms: null, future: "test" },
    },
  }));
  assert.deepEqual(result, {
    ok: true,
    envelope: {
      protocol_version: 1,
      message: { type: "start_sd_playback", stream_id, request: { camera_id, recording_id: "rec-test" } },
    },
  });
  assert.deepEqual(buildBridgeEnvelope({ type: "camera_list" }), {
    protocol_version: 1, message: { type: "camera_list" },
  });
  assert.deepEqual(buildBridgeEnvelope({ type: "camera_list" }, "request-test"), {
    protocol_version: 1, request_id: "request-test", message: { type: "camera_list" },
  });
});

test("invalid IPC JSON, envelope types, request IDs, and payloads are rejected", () => {
  for (const raw of ["{", "null", "[]", "{}", '{"message":false}', '{"request_id":2,"message":{"type":"ping"}}']) {
    const result = parseHubToBridgeEnvelope(raw);
    assert.equal(result.ok ? "ok" : result.kind, "invalid_message");
  }
  const invalidMessages = [
    { type: "future_message" },
    { type: "ping", timestamp_ms: Number.MAX_SAFE_INTEGER + 1 },
    { type: "ping", timestamp_ms: -1 },
    { type: "submit_auth_challenge", submission: { kind: "captcha", challenge_id: "test" } },
    { type: "submit_auth_challenge", submission: { kind: "two_factor", challenge_id: "test", code: 1 } },
    { type: "refresh_snapshot", camera_id: null },
    { type: "start_p2p_stream", camera_id, stream_id, profile: "future" },
    { type: "start_p2p_stream", camera_id, stream_id, profile: "p2p", idle_timeout_secs: "10" },
    { type: "stop_p2p_stream", camera_id, stream_id: 0x100000000 },
    { type: "ptz_command", camera_id, command: { action: "step", direction: "down", speed: 256 } },
    { type: "ptz_command", camera_id, command: { action: "future" } },
    { type: "list_sd_recordings", request: { from_ms: 1 } },
    { type: "list_sd_recordings", request: { camera_id, limit: 1.5 } },
    { type: "start_sd_playback", stream_id, request: { camera_id } },
    { type: "start_sd_playback", stream_id, request: { camera_id, recording_id: "rec-test", storage_path: [] } },
    { type: "stop_sd_playback", camera_id, stream_id },
  ];
  for (const message of invalidMessages) {
    const result = parseHubToBridgeEnvelope(JSON.stringify({ request_id: "request-test", message }));
    assert.ok(!result.ok && result.kind === "invalid_message");
    assert.equal(result.requestId, "request-test");
  }
});

test("unsupported IPC versions preserve correlation and the original version value", () => {
  for (const protocol_version of [99, "1", null]) {
    const result = parseHubToBridgeEnvelope(JSON.stringify({ protocol_version, request_id: "request-test" }));
    assert.ok(!result.ok && result.kind === "unsupported_version");
    assert.equal(result.protocolVersion, protocol_version);
    assert.equal(result.requestId, "request-test");
  }
});

test("normalizers retain known values and map unknown values to unknown", () => {
  const cases = [
    [normalizeBridgeErrorCode, "timeout"],
    [normalizeEventKind, "person"],
    [normalizeChargingStatus, "solar_charging"],
    [normalizeTwoFactorMethod, "authenticator_app"],
  ] as const;
  for (const [normalize, value] of cases) {
    assert.equal(normalize(value), value);
    assert.equal(normalize("future"), "unknown");
    assert.equal(normalize(undefined), "unknown");
  }
});

test("bridge configuration defaults to loopback and accepts explicit overrides", () => {
  for (const host of ["127.0.0.1", "::1", "[::1]", "LOCALHOST"]) assert.equal(assertLoopbackHost(host), host);
  for (const host of ["0.0.0.0", "::", "192.0.2.1", "host.example.invalid", "127.0.0.2", "localhost."]) {
    assert.throws(() => assertLoopbackHost(host), /loopback/);
  }
  assert.deepEqual({ ...loadConfig({}), cameraIdMap: { ...loadConfig({}).cameraIdMap } }, {
    host: "127.0.0.1", port: 8792, path: "/ipc", dataDir: "./data",
    eufyUsername: undefined, eufyPassword: undefined, eufyCountry: "US",
    trustedDeviceName: "watchwall-bridge", batteryIdleTimeoutSecs: 60, wakeTimeoutMs: 15000,
    backpressureBytes: 4 * 1024 * 1024, logLevel: "info", wakeOnMotion: false, cameraIdMap: {},
  });
  const config = loadConfig({
    WATCHWALL_BRIDGE_HOST: "::1", WATCHWALL_BRIDGE_PORT: "0", WATCHWALL_BRIDGE_PATH: "/test-ipc",
    WATCHWALL_BRIDGE_DATA_DIR: "./test-bridge-data", WATCHWALL_DATA_DIR: "./test-hub-data",
    EUFY_USERNAME: " synthetic-user ", EUFY_PASSWORD: " synthetic password ",
    EUFY_COUNTRY: " gb ", EUFY_TRUSTED_DEVICE_NAME: " synthetic-device ",
    WATCHWALL_BRIDGE_BATTERY_IDLE_TIMEOUT_SECS: "42", WATCHWALL_BRIDGE_WAKE_TIMEOUT_MS: "1200",
    WATCHWALL_BRIDGE_BACKPRESSURE_BYTES: "5000", WATCHWALL_BRIDGE_LOG_LEVEL: "warn",
    WATCHWALL_BRIDGE_WAKE_ON_MOTION: "1", WATCHWALL_BRIDGE_CAMERA_ID_MAP: '{"synthetic-device":"cam-test"}',
  });
  assert.deepEqual({ ...config, cameraIdMap: { ...config.cameraIdMap } }, {
    host: "::1", port: 0, path: "/test-ipc", dataDir: "./test-bridge-data",
    eufyUsername: "synthetic-user", eufyPassword: " synthetic password ",
    eufyCountry: "GB", trustedDeviceName: "synthetic-device", batteryIdleTimeoutSecs: 42,
    wakeTimeoutMs: 1200, backpressureBytes: 5000, logLevel: "warn", wakeOnMotion: true,
    cameraIdMap: { "synthetic-device": "cam-test" },
  });
  assert.equal(loadConfig({ WATCHWALL_DATA_DIR: "./test-hub-data" }).dataDir, "./test-hub-data");
  assert.equal(loadConfig({ WATCHWALL_BRIDGE_WAKE_ON_MOTION: "true" }).wakeOnMotion, true);
  assert.equal(loadConfig({ WATCHWALL_BRIDGE_WAKE_ON_MOTION: "false" }).wakeOnMotion, false);
});

test("bridge configuration rejects invalid values without echoing their contents", () => {
  for (const env of [
    { WATCHWALL_BRIDGE_HOST: "0.0.0.0" },
    { WATCHWALL_BRIDGE_PORT: "65536" },
    { WATCHWALL_BRIDGE_PORT: "10.5" },
    { WATCHWALL_BRIDGE_PORT: "10extra" },
    { WATCHWALL_BRIDGE_PORT: "-1" },
    { WATCHWALL_BRIDGE_PATH: "ipc" },
    { WATCHWALL_BRIDGE_WAKE_TIMEOUT_MS: "unusable" },
    { WATCHWALL_BRIDGE_LOG_LEVEL: "trace" },
    { WATCHWALL_BRIDGE_CAMERA_ID_MAP: "{" },
    { WATCHWALL_BRIDGE_CAMERA_ID_MAP: "[]" },
    { WATCHWALL_BRIDGE_CAMERA_ID_MAP: '{"test":1}' },
  ]) assert.throws(() => loadConfig(env), /WATCHWALL_BRIDGE_/);
});

test("logger redacts sensitive keys recursively and filters levels", () => {
  const redacted = "<redacted>";
  const sample = {
    Password: "synthetic",
    nested: [{
      bearerToken: "sample", verifyCode: "000000", secretValue: "sample",
      CameraSerialNumber: "synthetic-device", deviceSN: "synthetic-device", stationSN: "synthetic-station",
      captchaAnswer: "sample", image_base64: "AQID", thumbnail_base64: "AQID",
      credentials: { username: "synthetic-user" }, persistent_data: "sample", persistentData: "sample",
      dataUri: "data:image/png;base64,AQID", payload: "A".repeat(257), short: "A".repeat(256),
    }],
  };
  assert.deepEqual(redactForLog(sample), {
    Password: redacted,
    nested: [{
      bearerToken: redacted, verifyCode: redacted, secretValue: redacted,
      CameraSerialNumber: redacted, deviceSN: redacted, stationSN: redacted,
      captchaAnswer: redacted, image_base64: redacted, thumbnail_base64: redacted,
      credentials: redacted, persistent_data: redacted, persistentData: redacted,
      dataUri: redacted, payload: redacted, short: "A".repeat(256),
    }],
  });
  assert.deepEqual(redactForLog({
    video_codec: "h264", audio_codec: "aac", codec: "h265", error_code: 7,
    code: "000000", twoFactorCode: "000000", device_sn: "synthetic", sn: "synthetic",
    authorization: "Bearer sample", pic_url: "https://example.invalid/x", station_sn: "synthetic",
  }), {
    video_codec: "h264", audio_codec: "aac", codec: "h265", error_code: 7,
    code: redacted, twoFactorCode: redacted, device_sn: redacted, sn: redacted,
    authorization: redacted, pic_url: redacted, station_sn: redacted,
  });
  const written: string[] = [];
  const logger = createLogger({ level: "warn", write: (line) => written.push(line) });
  logger.debug("debug");
  logger.info("info");
  logger.warn("challenge failed", { code: "000000", attempts: 3 });
  logger.error("camera unavailable");
  assert.deepEqual(written, [
    '{"level":"warn","message":"challenge failed","fields":{"code":"<redacted>","attempts":3}}\n',
    '{"level":"error","message":"camera unavailable"}\n',
  ]);
});
