import assert from "node:assert/strict";
import { on, once } from "node:events";
import { mkdtemp, rm, stat } from "node:fs/promises";
import { request as httpRequest } from "node:http";
import os from "node:os";
import path from "node:path";
import { PassThrough } from "node:stream";
import { setImmediate as nextTurn } from "node:timers/promises";
import test from "node:test";
import type { TestContext } from "node:test";
import { WebSocket } from "ws";
import { BridgeService } from "../src/bridgeService.js";
import { loadConfig } from "../src/config.js";
import { SessionStore } from "../src/auth/sessionStore.js";
import type { AdapterDeviceInfo } from "../src/eufy/adapter.js";
import { startBridgeFromEnv } from "../src/index.js";
import { IpcServer } from "../src/ipc/ipcServer.js";
import { decodeFrame, FrameFlags } from "../src/protocol/frame.js";
import type { BridgeToHubEnvelope, BridgeToHubMessage, HubToBridgeMessage, PtzCommand } from "../src/protocol/types.js";
import { createLogger } from "../src/util/logger.js";
import { MOCK_JPEG_BYTES, MockEufyAdapter } from "./helpers/mockEufyAdapter.js";

const wired: AdapterDeviceInfo = {
  serial: "synthetic-wired-serial", stationSerial: "synthetic-wired-station", name: "Demo wired",
  powerMode: "wired", capabilities: ["rtsp", "p2p", "ptz", "sd_playback"], online: true,
};
const battery: AdapterDeviceInfo = {
  serial: "synthetic-battery-serial", stationSerial: "synthetic-battery-station", name: "Demo battery",
  powerMode: "battery_solar", capabilities: ["p2p"], online: true,
  batterySolar: { batteryPercent: 70 },
};
const parameters = Buffer.from([0, 0, 1, 0x67, 0x42, 0, 0, 1, 0x68, 0xce]);
const keyframe = Buffer.from([0, 0, 1, 0x65, 0x88]);
const aac = Buffer.from([0xff, 0xf1, 0x50]);
const sessionBlob = '{"test_token":"synthetic-session-value"}';
const finalSessionBlob = '{"test_token":"synthetic-final-session-value"}';

async function fixture(t: TestContext, options: { credentials?: boolean } = {}) {
  const dataDir = await mkdtemp(path.join(process.env.TMPDIR ?? os.tmpdir(), "watchwall-ipc-"));
  const config = loadConfig({
    WATCHWALL_BRIDGE_PORT: "0",
    WATCHWALL_BRIDGE_DATA_DIR: dataDir,
    WATCHWALL_BRIDGE_WAKE_ON_MOTION: "true",
    ...(options.credentials === false ? {} : {
      EUFY_USERNAME: "camera-user@example.invalid", EUFY_PASSWORD: "synthetic-test-password",
    }),
  });
  // Shorten the idle timer while still exercising the default battery timeout path.
  config.batteryIdleTimeoutSecs = 0.15;
  const logs: string[] = [];
  const logger = createLogger({ write: (line) => logs.push(line) });
  const adapter = new MockEufyAdapter();
  adapter.devices.set(wired.serial, wired);
  adapter.devices.set(battery.serial, battery);
  const sessionStore = new SessionStore({ dataDir });
  const events = { requested: 0, closed: 0 };
  const service = new BridgeService({
    config, adapter, sessionStore, logger,
    shouldDropNonKeyframe: () => server.isBackpressured(),
    onBroadcast: (message) => server.broadcast(message),
    onBinaryFrame: (frame) => server.sendBinaryFrame(frame),
    onShutdownRequested: () => { events.requested += 1; },
  });
  const server: IpcServer = new IpcServer({
    config, service, logger, onShutdown: () => { events.closed += 1; },
  });
  t.after(async () => {
    try {
      await server.close();
      await service.shutdown();
    } finally {
      await rm(dataDir, { recursive: true, force: true });
    }
  });
  return { config, adapter, sessionStore, service, server, events, logger, logs };
}

function connect(t: TestContext, url: string) {
  const ws = new WebSocket(url);
  const messages = on(ws, "message", { signal: AbortSignal.timeout(5_000) });
  t.after(async () => {
    ws.terminate();
    await messages.return?.();
  });
  const wireText: string[] = [];
  async function nextData(expectedBinary: boolean): Promise<Buffer> {
    const { value, done } = await messages.next();
    assert.equal(done, false);
    const [data, binary] = value;
    assert.equal(binary, expectedBinary);
    assert.ok(Buffer.isBuffer(data));
    return data;
  }
  async function nextMessage<T extends BridgeToHubMessage["type"]>(type: T, requestId?: string) {
    const text = (await nextData(false)).toString("utf8");
    wireText.push(text);
    const envelope = JSON.parse(text) as BridgeToHubEnvelope;
    assert.equal(envelope.protocol_version, 1);
    assert.equal(envelope.request_id, requestId);
    assert.equal(envelope.message.type, type);
    return envelope.message as Extract<BridgeToHubMessage, { type: T }>;
  }
  function send(message: HubToBridgeMessage, requestId?: string) {
    ws.send(JSON.stringify({ protocol_version: 1, request_id: requestId, message }));
  }
  return { ws, wireText, nextMessage, nextFrame: async () => decodeFrame(await nextData(true)), send };
}

function assertPrivate(wireText: string[], logs: string[]): void {
  const publicText = [...wireText, ...logs].join("\n");
  for (const secret of [
    wired.serial, wired.stationSerial, battery.serial, battery.stationSerial,
    "synthetic-test-password", "synthetic-captcha-answer", "synthetic-two-factor-code",
    "synthetic-session-value", "synthetic-final-session-value",
  ]) {
    assert.ok(!publicText.includes(secret), "Camera identifiers and sign-in secrets stay private");
  }
}

test("IPC refuses non-loopback hosts in the constructor and at bind time", async (t) => {
  const { config, service, server, logger } = await fixture(t);
  assert.throws(() => new IpcServer({ config: { ...config, host: "0.0.0.0" }, service, logger }), /loopback/);
  config.host = "0.0.0.0";
  await assert.rejects(server.start(), /loopback/);
  config.host = "127.0.0.1";
  assert.ok((await server.start()).port > 0);
});

test("IPC binds IPv6 loopback and rejects WebSocket upgrades on the wrong path", async (t) => {
  const { config, server } = await fixture(t);
  config.host = "[::1]";
  let address;
  try {
    address = await server.start();
  } catch (error) {
    const { code } = error as NodeJS.ErrnoException;
    if (code !== "EADDRNOTAVAIL" && code !== "EAFNOSUPPORT") throw error;
    t.skip("IPv6 loopback is unavailable on this host");
    return;
  }
  assert.equal(address.host, "::1");
  assert.equal(address.wsUrl, `ws://[::1]:${address.port}/ipc`);
  assert.equal(address.httpUrl, `http://[::1]:${address.port}`);
  const wrong = new WebSocket(new URL("/wrong", address.wsUrl));
  const [error] = await once(wrong, "error");
  assert.match(String(error), /Unexpected server response: 404/);
});

test("IPC rejects Origin and non-loopback Host headers on HTTP and WebSocket", { timeout: 7_000 }, async (t) => {
  const { server } = await fixture(t);
  const { httpUrl, wsUrl } = await server.start();
  const forbiddenHeaders = [
    { Origin: "https://evil.example" },
    { Host: "attacker.example:8792" },
  ];
  for (const headers of forbiddenHeaders) {
    const ws = new WebSocket(wsUrl, { headers });
    t.after(() => { ws.terminate(); });
    const [error] = await once(ws, "error");
    assert.match(String(error), /Unexpected server response: 403/);

    for (const [method, route] of [["GET", "/health"], ["POST", "/auth/challenge"]]) {
      const request = httpRequest(`${httpUrl}${route}`, { method, headers });
      const received = once(request, "response");
      request.end();
      const [response] = await received;
      assert.equal(response.statusCode, 403);
      const chunks: Buffer[] = [];
      for await (const chunk of response as AsyncIterable<Buffer>) chunks.push(chunk);
      assert.deepEqual(JSON.parse(Buffer.concat(chunks).toString("utf8")), { error: "forbidden" });
    }
  }
});

test("IPC closes WebSockets that exceed the 256 KiB payload limit", { timeout: 7_000 }, async (t) => {
  const { server } = await fixture(t);
  const client = connect(t, (await server.start()).wsUrl);
  await client.nextMessage("ready");
  const closed = once(client.ws, "close");
  client.ws.send("x".repeat(256 * 1024 + 1));
  assert.equal((await closed)[0], 1009);
});

test("IPC sends ready, correlates pong, and handles invalid messages and versions", { timeout: 7_000 }, async (t) => {
  const { service, server } = await fixture(t, { credentials: false });
  await service.start();
  const { ws, nextMessage, send } = connect(t, (await server.start()).wsUrl);
  assert.deepEqual(await nextMessage("ready"), {
    type: "ready", bridge_version: "0.1.0", protocol_version: 1,
    auth: { state: "unconfigured" }, cameras: [],
  });
  send({ type: "list_cameras" }, "inventory");
  assert.deepEqual((await nextMessage("camera_list", "inventory")).cameras, []);
  send({ type: "refresh_snapshot", camera_id: "cam-demo" }, "no-auth");
  assert.equal((await nextMessage("error", "no-auth")).error.code, "not_authenticated");
  ws.send(JSON.stringify({ request_id: "unknown", message: { type: "unrecognized" } }));
  assert.equal((await nextMessage("error", "unknown")).error.code, "unsupported_operation");
  ws.send(Buffer.from([0x57, 0x57]));
  assert.equal((await nextMessage("error")).error.code, "unsupported_operation");
  send({ type: "ping", timestamp_ms: 42 }, "keep-alive");
  const pong = await nextMessage("pong", "keep-alive");
  assert.equal(pong.timestamp_ms, 42);
  assert.ok(pong.bridge_time_ms > 0);

  const closed = once(ws, "close");
  ws.send(JSON.stringify({ protocol_version: 99, request_id: "bad-version", message: { type: "list_cameras" } }));
  assert.equal((await nextMessage("error", "bad-version")).error.code, "unsupported_operation");
  const [code, reason] = await closed;
  assert.equal(code, 1002);
  assert.equal(String(reason), "Unsupported protocol version");
});

test("IPC carries CAPTCHA over WebSocket and 2FA over HTTP and waits for the initial inventory", { timeout: 7_000 }, async (t) => {
  const { adapter, server, service, logs } = await fixture(t);
  adapter.onConnect = (login) => {
    if (login?.verifyCode === "synthetic-two-factor-code") {
      adapter.emitConnected();
      adapter.emitPersistentData(sessionBlob);
    } else if (login?.captcha?.captchaCode === "synthetic-captcha-answer") {
      assert.equal(login.captcha.captchaId, "synthetic-upstream-challenge");
      adapter.emitTwoFactor({ method: "email" });
    } else {
      adapter.emitCaptcha("synthetic-upstream-challenge", "data:image/png;base64,AQID");
    }
  };
  let inventoryReads = 0;
  let inventoryReady!: () => void;
  const inventory = new Promise<AdapterDeviceInfo[]>((resolve) => {
    t.after(() => resolve([]));
    // Resolve only after the client asks for the inventory.
    inventoryReady = () => resolve([...adapter.devices.values()]);
  });
  adapter.listDevices = async () => {
    inventoryReads += 1;
    return inventory;
  };
  await service.start();
  const address = await server.start();
  const { nextMessage, send, wireText } = connect(t, address.wsUrl);
  const { auth } = await nextMessage("ready");
  assert.equal(auth.state, "captcha_required");
  assert.deepEqual(
    { data: auth.challenge.image_base64, mime: auth.challenge.mime_type },
    { data: "AQID", mime: "image/png" },
  );
  send({ type: "refresh_snapshot", camera_id: "cam-demo" }, "pending-auth");
  assert.equal((await nextMessage("error", "pending-auth")).error.code, "challenge_required");
  send({
    type: "submit_auth_challenge",
    submission: { kind: "captcha", challenge_id: auth.challenge.challenge_id, answer: "synthetic-captcha-answer" },
  }, "captcha");
  assert.equal((await nextMessage("auth_state_changed")).auth.state, "connecting");
  const { auth: twoFactor } = await nextMessage("auth_state_changed");
  assert.equal(twoFactor.state, "two_factor_required");
  assert.deepEqual((await nextMessage("auth_state_changed", "captcha")).auth, twoFactor);
  const post = (body: string) => fetch(`${address.httpUrl}/auth/challenge`, { method: "POST", body });
  const code = "synthetic-two-factor-code";
  const rejected = await post(JSON.stringify({ kind: "two_factor", challenge_id: "bad-id", code }));
  assert.equal(rejected.status, 409);
  assert.equal((await rejected.json()).accepted, false);
  const accepted = await post(JSON.stringify({ kind: "two_factor", challenge_id: twoFactor.challenge.challenge_id, code }));
  assert.equal(accepted.status, 200);
  assert.deepEqual((await accepted.json()).accepted, true);
  assert.equal((await nextMessage("auth_state_changed")).auth.state, "connecting");
  const { auth: authenticated } = await nextMessage("auth_state_changed");
  assert.equal(authenticated.state, "authenticated");
  const status = await fetch(`${address.httpUrl}/auth/status`);
  assert.equal(status.status, 200);
  assert.equal(status.headers.get("Content-Type"), "application/json; charset=utf-8");
  const state = await status.json();
  assert.deepEqual(state.auth, authenticated);
  assert.equal(state.bridge_connected, true);
  send({ type: "get_auth_status" }, "auth");
  assert.deepEqual((await nextMessage("auth_state_changed", "auth")).auth, authenticated);
  const health = await fetch(`${address.httpUrl}/health`);
  assert.equal(health.status, 200);
  assert.deepEqual(await health.json(), {
    status: "ok", bridge_version: "0.1.0", protocol_version: 1, auth_state: "authenticated",
  });
  const inventoryRequestReceived = new Promise<void>((resolve) => {
    const handleMessage = service.handleMessage.bind(service);
    service.handleMessage = (message) => {
      const result = handleMessage(message);
      if (message.type === "list_cameras") resolve();
      return result;
    };
  });
  send({ type: "list_cameras" }, "inventory");
  await inventoryRequestReceived;
  assert.equal(inventoryReads, 1);
  assert.deepEqual(service.getReadyMessage().cameras, []);
  inventoryReady();
  const { cameras } = await nextMessage("camera_list", "inventory");
  assert.deepEqual(cameras?.map(({ power_mode }) => power_mode), ["wired", "battery_solar"]);
  assert.ok(cameras?.every(({ id }) => /^cam-[a-z0-9-]+$/.test(id)));
  assert.equal(inventoryReads, 1);
  assertPrivate(wireText, logs);
});

test("HTTP rejects malformed and oversized challenge bodies and unknown routes", async (t) => {
  const { server } = await fixture(t);
  const { httpUrl } = await server.start();
  const url = `${httpUrl}/auth/challenge`;
  for (const body of ["{", '{"kind":"captcha","challenge_id":"fixture","answer":1}']) {
    const response = await fetch(url, { method: "POST", body });
    assert.equal(response.status, 400);
    assert.deepEqual(await response.json(), { error: "invalid_challenge" });
  }
  const oversized = await fetch(url, { method: "POST", body: "x".repeat(64 * 1024 + 1) });
  assert.equal(oversized.status, 413);
  assert.deepEqual(await oversized.json(), { error: "body_too_large" });
  const chunked = httpRequest(url, { method: "POST" });
  const response = once(chunked, "response");
  chunked.write("x".repeat(64 * 1024));
  chunked.end("x");
  const [chunkedResponse] = await response;
  assert.equal(chunkedResponse.statusCode, 413);
  chunkedResponse.resume();
  const missing = await fetch(`${httpUrl}/missing`);
  assert.equal(missing.status, 404);
  assert.deepEqual(await missing.json(), { error: "not_found" });
});

test("IPC exposes camera snapshots, push thumbnails, telemetry and PTZ", { timeout: 7_000 }, async (t) => {
  const { adapter, server, service, logs } = await fixture(t);
  await service.start();
  const { nextMessage, send, wireText } = connect(t, (await server.start()).wsUrl);
  const { auth, cameras } = await nextMessage("ready");
  assert.equal(auth.state, "authenticated");
  const wiredId = cameras?.find(({ power_mode }) => power_mode === "wired")?.id;
  const batteryId = cameras?.find(({ power_mode }) => power_mode === "battery_solar")?.id;
  assert.ok(wiredId && batteryId);

  send({ type: "refresh_snapshot", camera_id: wiredId }, "snapshot");
  const snapshot = await nextMessage("snapshot_captured", "snapshot");
  assert.deepEqual(Buffer.from(snapshot.image_base64, "base64"), Buffer.from(MOCK_JPEG_BYTES));
  assert.deepEqual(snapshot.metadata, {
    camera_id: wiredId, captured_at_ms: adapter.snapshot.capturedAtMs, content_type: "image/jpeg",
    byte_len: MOCK_JPEG_BYTES.length, width: 1920, height: 1080, etag: snapshot.metadata.etag,
  });
  assert.match(snapshot.metadata.etag ?? "", /^[\da-f]{16}$/);

  adapter.emitDeviceEvent({
    serial: battery.serial, kind: "motion", occurredAtMs: 1_700_000_000_000,
    thumbnail: MOCK_JPEG_BYTES, thumbnailMimeType: "image/jpeg",
  });
  const event = await nextMessage("push_event");
  assert.equal(event.event.camera_id, batteryId);
  assert.equal(event.event.kind, "motion");
  assert.equal(event.thumbnail_mime_type, "image/jpeg");
  assert.equal(event.thumbnail_base64, Buffer.from(MOCK_JPEG_BYTES).toString("base64"));
  assert.deepEqual(adapter.prewarmCalls, [battery.serial]);
  adapter.addOrUpdateDevice({ ...battery, batterySolar: { batteryPercent: 71 } });
  assert.equal((await nextMessage("camera_state_updated")).camera.battery_solar?.battery_percent, 71);

  const commands: PtzCommand[] = [
    { action: "step", direction: "left", duration_ms: 250 }, { action: "preset", preset_id: "demo-preset" },
    { action: "sweep_360" }, { action: "calibrate" }, { action: "stop" },
  ];
  for (const command of commands) {
    send({ type: "ptz_command", camera_id: wiredId, command }, command.action);
    assert.deepEqual((await nextMessage("ptz_result", command.action)).result, { camera_id: wiredId, accepted: true });
  }
  assert.deepEqual(adapter.panTiltCalls.map(({ direction }) => direction), ["left", "rotate360"]);
  assert.deepEqual(adapter.presetCalls, [{ serial: wired.serial, presetId: "demo-preset" }]);
  assert.deepEqual(adapter.calibrateCalls, [wired.serial]);
  assert.deepEqual(adapter.stopPanTiltCalls, [wired.serial]);
  send({ type: "ptz_command", camera_id: batteryId, command: { action: "stop" } }, "no-ptz");
  assert.equal((await nextMessage("error", "no-ptz")).error.code, "unsupported_operation");
  assertPrivate(wireText, logs);
});

function prepareMedia(adapter: MockEufyAdapter): void {
  const stream = () => {
    const videoStream = new PassThrough();
    const audioStream = new PassThrough();
    videoStream.write(Buffer.concat([parameters, keyframe]));
    audioStream.write(aac);
    return { videoStream, audioStream, metadata: { videoCodec: "h264", audioCodec: "aac" } as const };
  };
  adapter.onStartLivestream = (serial) => adapter.emitLivestream(serial, stream());
  adapter.onStartSdPlayback = (serial) => adapter.emitSdPlayback(serial, stream());
}

test("IPC answers a ping while a stream start is pending on the same connection", { timeout: 7_000 }, async (t) => {
  const { adapter, server, service } = await fixture(t);
  prepareMedia(adapter);
  const emitMedia = adapter.onStartLivestream;
  let releaseStart!: () => void;
  const gate = new Promise<void>((resolve) => { releaseStart = resolve; });
  let enteredStart!: () => void;
  const entered = new Promise<void>((resolve) => { enteredStart = resolve; });
  adapter.onStartLivestream = async (serial) => {
    enteredStart();
    await gate;
    await emitMedia?.(serial);
  };

  await service.start();
  const client = connect(t, (await server.start()).wsUrl);
  const { cameras } = await client.nextMessage("ready");
  const cameraId = cameras?.find(({ power_mode }) => power_mode === "wired")?.id;
  assert.ok(cameraId);
  client.send({ type: "start_p2p_stream", camera_id: cameraId, stream_id: 10, profile: "p2p" }, "slow-start");
  try {
    await entered;
    client.send({ type: "ping", timestamp_ms: 42 }, "concurrent-ping");
    assert.equal((await client.nextMessage("pong", "concurrent-ping")).timestamp_ms, 42);
  } finally {
    releaseStart();
  }
  assert.equal((await client.nextMessage("p2p_stream_started", "slow-start")).stream_id, 10);
});

async function expectMedia(client: ReturnType<typeof connect>, streamId: number, initialFlags = 0) {
  for (const [flags, codec, bytes] of [
    [initialFlags | FrameFlags.PARAM_SET, 1, parameters],
    [FrameFlags.KEYFRAME, 1, keyframe],
    [FrameFlags.NONE, 3, aac],
  ] as const) {
    const frame = await client.nextFrame();
    assert.equal(frame.header.streamId, streamId);
    assert.equal(frame.header.flags, flags);
    assert.equal(frame.header.codec, codec);
    assert.deepEqual(Buffer.from(frame.payload), bytes);
  }
}

async function expectEnd(client: ReturnType<typeof connect>, streamId: number) {
  const end = await client.nextFrame();
  assert.equal(end.header.flags, FrameFlags.END_OF_STREAM);
  assert.equal(end.header.streamId, streamId);
  assert.equal(end.payload.byteLength, 0);
}

test("IPC streams battery P2P, wired HD and SD playback with ordered frames and one stop envelope", { timeout: 7_000 }, async (t) => {
  const { adapter, server, service, logs } = await fixture(t);
  prepareMedia(adapter);
  adapter.setSdRecordings(wired.serial, [{
    serial: wired.serial, recordingId: "demo-clip", startTimeMs: 100, endTimeMs: 200, durationMs: 100,
  }]);
  await service.start();
  const client = connect(t, (await server.start()).wsUrl);
  const { nextMessage, send, wireText } = client;
  const { cameras } = await nextMessage("ready");
  const wiredId = cameras?.find(({ power_mode }) => power_mode === "wired")?.id;
  const batteryId = cameras?.find(({ power_mode }) => power_mode === "battery_solar")?.id;
  assert.ok(wiredId && batteryId);

  send({ type: "start_p2p_stream", camera_id: batteryId, stream_id: 11, profile: "p2p" }, "battery-start");
  const live = await nextMessage("p2p_stream_started", "battery-start");
  assert.equal(live.stream_id, 11);
  assert.equal(live.audio_codec, "aac");
  await expectMedia(client, 11);
  await expectEnd(client, 11);
  assert.deepEqual(await nextMessage("p2p_stream_stopped"), {
    type: "p2p_stream_stopped", camera_id: batteryId, stream_id: 11, reason: "idle_timeout",
  });

  send({ type: "start_p2p_stream", camera_id: wiredId, stream_id: 12, profile: "p2p_hd" }, "hd-start");
  assert.equal((await nextMessage("p2p_stream_started", "hd-start")).profile, "p2p_hd");
  assert.deepEqual(adapter.startLivestreamCalls.at(-1), { serial: wired.serial, options: { highDef: true } });
  await expectMedia(client, 12);
  send({ type: "stop_p2p_stream", camera_id: wiredId, stream_id: 12 }, "hd-stop");
  await expectEnd(client, 12);
  assert.equal((await nextMessage("p2p_stream_stopped", "hd-stop")).reason, "requested");

  send({ type: "list_sd_recordings", request: { camera_id: wiredId } }, "sd-list");
  const { response } = await nextMessage("sd_recording_list", "sd-list");
  assert.deepEqual(response.recordings, [
    { camera_id: wiredId, recording_id: "demo-clip", start_time_ms: 100, end_time_ms: 200, duration_ms: 100 },
  ]);
  send({ type: "start_sd_playback", request: { camera_id: wiredId, recording_id: "demo-clip" }, stream_id: 13 }, "sd-start");
  const { session } = await nextMessage("sd_playback_started", "sd-start");
  assert.equal(session.recording_id, "demo-clip");
  assert.equal(session.stream_id, 13);
  await expectMedia(client, 13, FrameFlags.DISCONTINUITY);
  send({ type: "stop_sd_playback", camera_id: wiredId, session_id: session.session_id, stream_id: 13 }, "sd-stop");
  await expectEnd(client, 13);
  assert.deepEqual(await nextMessage("sd_playback_stopped", "sd-stop"), {
    type: "sd_playback_stopped", camera_id: wiredId, session_id: session.session_id, stream_id: 13, reason: "requested",
  });
  send({ type: "ping", timestamp_ms: 13 }, "after-stop");
  await nextMessage("pong", "after-stop");
  assert.deepEqual(adapter.stopLivestreamCalls, [battery.serial, wired.serial]);
  assert.deepEqual(adapter.stopSdCalls, [wired.serial]);
  assertPrivate(wireText, logs);
});

test("last-client disconnect stops both stream types and IPC shutdown flushes the session", { timeout: 7_000 }, async (t) => {
  const { adapter, events, server, service, sessionStore, logs } = await fixture(t);
  prepareMedia(adapter);
  await service.start();
  const address = await server.start();
  const first = connect(t, address.wsUrl);
  const second = connect(t, address.wsUrl);
  const { cameras } = await first.nextMessage("ready");
  await second.nextMessage("ready");
  const wiredId = cameras?.find(({ power_mode }) => power_mode === "wired")?.id;
  assert.ok(wiredId);

  first.send({ type: "start_p2p_stream", camera_id: wiredId, stream_id: 21, profile: "p2p" }, "live");
  await first.nextMessage("p2p_stream_started", "live");
  await expectMedia(first, 21);
  const firstClosed = once(first.ws, "close");
  first.ws.close();
  await firstClosed;
  assert.deepEqual(adapter.stopLivestreamCalls, []);

  await expectMedia(second, 21);
  second.send({ type: "start_sd_playback", request: { camera_id: wiredId, recording_id: "demo-clip" }, stream_id: 22 }, "sd");
  await second.nextMessage("sd_playback_started", "sd");
  await expectMedia(second, 22, FrameFlags.DISCONTINUITY);
  // The client can observe its close before the server sees it.
  const streamsStopped = new Promise<void>((resolve) => {
    const stop = adapter.stopSdPlayback.bind(adapter);
    adapter.stopSdPlayback = async (serial) => {
      await stop(serial);
      resolve();
    };
  });
  const secondClosed = once(second.ws, "close");
  second.ws.close();
  await Promise.all([secondClosed, streamsStopped]);
  assert.deepEqual(adapter.stopLivestreamCalls, [wired.serial]);
  assert.deepEqual(adapter.stopSdCalls, [wired.serial]);

  const client = connect(t, address.wsUrl);
  await client.nextMessage("ready");
  client.send({ type: "start_p2p_stream", camera_id: wiredId, stream_id: 23, profile: "p2p" }, "shutdown-live");
  await client.nextMessage("p2p_stream_started", "shutdown-live");
  await expectMedia(client, 23);
  const shutdownMessages: string[] = [];
  client.ws.on("message", (data, isBinary) => {
    if (!isBinary) shutdownMessages.push(data.toString());
  });
  const closeAdapter = adapter.close.bind(adapter);
  adapter.close = async () => {
    adapter.emitPersistentData(finalSessionBlob);
    adapter.emitDisconnected();
    await closeAdapter();
  };
  const closed = once(client.ws, "close");
  adapter.emitPersistentData(sessionBlob);
  client.send({ type: "shutdown" });
  await expectEnd(client, 23);
  const [code] = await closed;
  assert.equal(code, 1001);
  assert.deepEqual(shutdownMessages, []);
  assert.equal((await sessionStore.load())?.persistentData, finalSessionBlob);
  assert.equal((await stat(sessionStore.getFilePath())).mode & 0o777, 0o600);
  await Promise.all([service.shutdown(), server.close()]);
  assert.deepEqual(events, { requested: 1, closed: 1 });
  assert.equal(adapter.closeCalls, 1);
  assert.equal(adapter.listenerCount("connected"), 0);
  assert.equal(adapter.listenerCount("deviceEvent"), 0);
  assert.equal(adapter.listenerCount("livestreamStarted"), 0);
  assert.equal(adapter.listenerCount("sdPlaybackStarted"), 0);
  await assert.rejects(fetch(`${address.httpUrl}/health`));
  assertPrivate([...first.wireText, ...second.wireText, ...client.wireText], logs);
});

test("IPC shutdown waits for a bounded PTZ move to stop before closing the adapter", { timeout: 7_000 }, async (t) => {
  const { adapter, server, service } = await fixture(t);
  const calls: string[] = [];
  const stopPanTilt = adapter.stopPanTilt.bind(adapter);
  adapter.stopPanTilt = async (serial) => {
    calls.push("stop started");
    await nextTurn();
    await stopPanTilt(serial);
    calls.push("stop finished");
  };
  const closeAdapter = adapter.close.bind(adapter);
  adapter.close = async () => {
    calls.push("close started");
    await closeAdapter();
    calls.push("close finished");
  };

  await service.start();
  const client = connect(t, (await server.start()).wsUrl);
  const { cameras } = await client.nextMessage("ready");
  const cameraId = cameras?.find(({ power_mode }) => power_mode === "wired")?.id;
  assert.ok(cameraId);
  client.send({
    type: "ptz_command", camera_id: cameraId, command: { action: "step", direction: "left", duration_ms: 5000 },
  }, "move");
  assert.equal((await client.nextMessage("ptz_result", "move")).result.accepted, true);
  assert.deepEqual(calls, []);

  const closed = once(client.ws, "close");
  client.send({ type: "shutdown" });
  assert.equal((await closed)[0], 1001);
  assert.deepEqual(adapter.stopPanTiltCalls, [wired.serial]);
  assert.deepEqual(calls, ["stop started", "stop finished", "close started", "close finished"]);
});

test("entrypoint starts and stops an unconfigured bridge", { timeout: 7_000 }, async (t) => {
  const dataDir = await mkdtemp(path.join(process.env.TMPDIR ?? os.tmpdir(), "watchwall-entrypoint-"));
  t.after(() => rm(dataDir, { recursive: true, force: true }));
  const bridge = await startBridgeFromEnv({
    WATCHWALL_BRIDGE_PORT: "0", WATCHWALL_BRIDGE_DATA_DIR: dataDir, WATCHWALL_BRIDGE_LOG_LEVEL: "error",
  });
  t.after(() => bridge.shutdown());
  const { nextMessage } = connect(t, bridge.address.wsUrl);
  assert.equal((await nextMessage("ready")).auth.state, "unconfigured");
  await bridge.shutdown();
  await assert.rejects(fetch(`${bridge.address.httpUrl}/health`));
});
