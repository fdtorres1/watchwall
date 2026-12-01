import assert from "node:assert/strict";
import { EventEmitter, once } from "node:events";
import { PassThrough } from "node:stream";
import { setImmediate as nextTurn, setTimeout as delay } from "node:timers/promises";
import test from "node:test";
import { PtzHandler } from "../src/control/ptzHandler.js";
import type { EufyClientAdapter } from "../src/eufy/adapter.js";
import { CameraRegistry } from "../src/eufy/cameraRegistry.js";
import { BridgeOperationError, P2pStreamManager } from "../src/media/p2pStreamManager.js";
import { decodeFrame, FrameFlags } from "../src/protocol/frame.js";
import type { BridgeCameraDescriptor, BridgeErrorCode } from "../src/protocol/types.js";
import { createLogger } from "../src/util/logger.js";

const syntheticBattery = "synthetic-battery-device";
const syntheticWired = "synthetic-wired-device";
const parameters = Buffer.from([0, 0, 1, 0x67, 0x42, 0, 0, 1, 0x68, 0xce]);
const keyframe = Buffer.from([0, 0, 1, 0x65, 0x88]);
const aac = Buffer.from([0xff, 0xf1, 0x50]);

function fixture(maxStepDurationMs = 10, defaultStepDurationMs?: number) {
  const events = new EventEmitter();
  const calls: unknown[][] = [];
  const logger = createLogger({ write: () => {} });
  const registry = new CameraRegistry();
  const batteryId = registry.registerDevice(syntheticBattery, "Battery");
  const wiredId = registry.registerDevice(syntheticWired, "Wired");
  const cameras = new Map<string, BridgeCameraDescriptor>([
    [batteryId, { id: batteryId, name: "Battery", capabilities: ["p2p"], power_mode: "battery_solar" }],
    [wiredId, { id: wiredId, name: "Wired", capabilities: ["p2p", "ptz"], power_mode: "wired" }],
  ]);
  const video = new PassThrough();
  const audio = new PassThrough();
  let wake = true;
  const adapter: EufyClientAdapter = {
    on: (event, listener) => { events.on(event, listener); },
    off: (event, listener) => { events.off(event, listener); },
    connect: async () => {},
    close: async () => {},
    isConnected: () => true,
    isPushConnected: () => true,
    listDevices: async () => [],
    getDevice: async () => undefined,
    captureSnapshot: async () => { throw new Error("Unexpected snapshot"); },
    startLivestream: async (serial, options) => {
      calls.push(["start", serial, options]);
      if (wake) events.emit("livestreamStarted", serial, {
        metadata: { videoCodec: "h264", audioCodec: "aac", videoFps: 30 },
        videoStream: video,
        audioStream: audio,
      });
    },
    stopLivestream: async (serial) => {
      calls.push(["stop", serial]);
      events.emit("livestreamStopped", serial);
    },
    prewarmConnection: async (serial) => { calls.push(["prewarm", serial]); },
    panAndTilt: async (...args) => { calls.push(["pan", ...args]); },
    stopPanTilt: async (serial) => {
      calls.push(["halt", serial]);
      events.emit("halt");
    },
    goToPreset: async (...args) => { calls.push(["preset", ...args]); },
    calibratePtz: async (serial) => { calls.push(["calibrate", serial]); },
    listSdRecordings: async () => [],
    startSdPlayback: async () => {},
    stopSdPlayback: async () => {},
  };
  const options = { adapter, registry, getCamera: (id: string) => cameras.get(id), logger };
  const frames: ReturnType<typeof decodeFrame>[] = [];
  const stopped: Array<{ camera_id: string; stream_id: number; reason?: string }> = [];
  const p2p = new P2pStreamManager({
    ...options,
    wakeTimeoutMs: 40,
    defaultBatteryIdleTimeoutSecs: 0.05,
    prewarmCooldownMs: 500,
    onBinaryFrame: (bytes) => {
      frames.push(decodeFrame(bytes));
      events.emit("frame");
    },
    onStreamStopped: (event) => {
      stopped.push(event);
      events.emit("stopped");
    },
  });
  const ptz = new PtzHandler({ ...options, defaultStepDurationMs, maxStepDurationMs });
  return {
    events, calls, batteryId, wiredId, video, audio, p2p, ptz, frames, stopped, adapter,
    disableWake: () => { wake = false; },
  };
}

const withCode = (code: BridgeErrorCode, retryable?: boolean) => (error: unknown) => {
  assert.ok(error instanceof BridgeOperationError);
  assert.equal(error.bridgeError.code, code);
  assert.notEqual(error.bridgeError.message, "");
  if (retryable !== undefined) assert.equal(error.bridgeError.retryable, retryable);
  return true;
};

test("battery livestream frames media and stops on the default idle timer", { timeout: 2_000 }, async (t) => {
  const { events, calls, batteryId, video, audio, p2p, frames, stopped } = fixture();
  t.after(() => p2p.dispose());
  const stream = p2p.startStream({ cameraId: batteryId, streamId: 11, profile: "p2p" });
  video.write(Buffer.concat([parameters, keyframe]));
  audio.write(aac);
  assert.deepEqual(await stream, {
    camera_id: batteryId, stream_id: 11, profile: "p2p", video_codec: "h264", audio_codec: "aac",
  });
  assert.equal(frames.length, 0, "Buffered media follows the start response");
  assert.deepEqual(p2p.getActiveStreamIds(), [11]);
  const end = once(events, "stopped");
  await end;

  const expected = [
    [FrameFlags.PARAM_SET, 1, parameters],
    [FrameFlags.KEYFRAME, 1, keyframe],
    [FrameFlags.NONE, 3, aac],
    [FrameFlags.END_OF_STREAM, 1, Buffer.alloc(0)],
  ] as const;
  assert.equal(frames.length, expected.length);
  const lastPtsByCodec = new Map<number, bigint>();
  let maxMediaPts = -1n;
  for (const [index, [flags, codec, payload]] of expected.entries()) {
    const frame = frames[index];
    assert.ok(frame);
    assert.deepEqual(frame.header, {
      version: 1, flags, codec, streamId: 11, payloadLen: payload.length, ptsUs: frame.header.ptsUs,
    });
    assert.deepEqual(Buffer.from(frame.payload), payload);
    assert.ok(frame.header.ptsUs >= 0n);
    if (flags === FrameFlags.END_OF_STREAM) {
      assert.ok(frame.header.ptsUs > maxMediaPts);
    } else {
      const prevTrackPts = lastPtsByCodec.get(codec) ?? -1n;
      assert.ok(frame.header.ptsUs > prevTrackPts);
      lastPtsByCodec.set(codec, frame.header.ptsUs);
      if (frame.header.ptsUs > maxMediaPts) {
        maxMediaPts = frame.header.ptsUs;
      }
    }
  }
  assert.deepEqual(stopped, [{ camera_id: batteryId, stream_id: 11, reason: "idle_timeout" }]);
  assert.deepEqual(calls, [["start", syntheticBattery, { highDef: false }], ["stop", syntheticBattery]]);
  assert.deepEqual(p2p.getActiveStreamIds(), []);
  for (const event of ["data", "end", "close", "error"]) assert.equal(video.listenerCount(event), 0);
  for (const event of ["data", "error"]) assert.equal(audio.listenerCount(event), 0);
});

test("wired HD stays open until explicitly stopped and emits one EOS", async (t) => {
  const { events, calls, wiredId, p2p, frames, stopped } = fixture();
  t.after(() => p2p.dispose());
  await p2p.startStream({ cameraId: wiredId, streamId: 12, profile: "p2p_hd" });
  await delay(75);
  assert.deepEqual(p2p.getActiveStreamIds(), [12]);
  assert.deepEqual(calls, [["start", syntheticWired, { highDef: true }]]);
  assert.equal(await p2p.stopStream(wiredId, 12), true);
  events.emit("livestreamStopped", syntheticWired);
  assert.equal(await p2p.stopStream(wiredId, 12), false);
  assert.deepEqual(stopped, [{ camera_id: wiredId, stream_id: 12, reason: "requested" }]);
  assert.deepEqual(calls.at(-1), ["stop", syntheticWired]);
  assert.deepEqual(frames.map(({ header }) => header.flags), [FrameFlags.END_OF_STREAM]);
});

test("P2P rejects invalid, duplicate and timed-out starts and releases the reservation", async (t) => {
  const { calls, batteryId, wiredId, p2p, disableWake } = fixture();
  t.after(() => p2p.dispose());
  const params = { cameraId: batteryId, streamId: 13, profile: "p2p" } as const;
  await assert.rejects(p2p.startStream({ ...params, cameraId: "missing" }), withCode("camera_not_found"));
  await assert.rejects(p2p.startStream({ ...params, profile: "rtsp" }), withCode("unsupported_operation"));
  disableWake();
  const pending = p2p.startStream(params);
  const timedOut = assert.rejects(pending, withCode("timeout", true));
  await assert.rejects(p2p.startStream({ ...params, streamId: 14 }), withCode("stream_busy"));
  await assert.rejects(p2p.startStream({ ...params, cameraId: wiredId }), withCode("stream_busy"));
  await timedOut;
  assert.deepEqual(calls.at(-1), ["stop", syntheticBattery]);
  const retry = assert.rejects(p2p.startStream(params), withCode("upstream_error"));
  assert.equal(await p2p.stopStream(batteryId, 13), true);
  await retry;
});

test("canceling a pending P2P start emits EOS once and ignores late media", async (t) => {
  const { events, batteryId, video, p2p, frames, stopped, disableWake } = fixture();
  t.after(() => p2p.dispose());
  disableWake();
  const start = p2p.startStream({ cameraId: batteryId, streamId: 14, profile: "p2p" });
  const rejected = assert.rejects(start, withCode("upstream_error"));
  assert.equal(await p2p.stopStream(batteryId, 14), true);
  await rejected;
  events.emit("livestreamStarted", syntheticBattery, { metadata: { videoCodec: "h264" }, videoStream: video });
  assert.deepEqual(stopped, [{ camera_id: batteryId, stream_id: 14, reason: "requested" }]);
  assert.deepEqual(frames.map(({ header }) => header.flags), [FrameFlags.END_OF_STREAM]);
  assert.equal(video.listenerCount("data"), 0);
});

test("P2P stops both a late start command and a later stream event after wake timeout", async (t) => {
  const { events, calls, adapter, batteryId, p2p, video, audio, frames, stopped } = fixture();
  t.after(() => p2p.dispose());
  let completeStart!: () => void;
  const pending = new Promise<void>((resolve) => { completeStart = resolve; });
  adapter.startLivestream = () => pending;
  const params = { cameraId: batteryId, streamId: 17, profile: "p2p" } as const;
  try {
    await assert.rejects(p2p.startStream(params), withCode("timeout", true));
    assert.deepEqual(calls, [["stop", syntheticBattery]]);
    await assert.rejects(p2p.startStream(params), withCode("stream_busy"));
  } finally {
    completeStart();
  }
  await nextTurn();
  assert.deepEqual(calls, [["stop", syntheticBattery], ["stop", syntheticBattery]]);

  video.write(Buffer.concat([parameters, keyframe]));
  audio.write(aac);
  events.emit("livestreamStarted", syntheticBattery, {
    metadata: { videoCodec: "h264", audioCodec: "aac" }, videoStream: video, audioStream: audio,
  });
  assert.equal(video.destroyed, true);
  assert.equal(audio.destroyed, true);
  assert.equal(calls.length, 3);
  assert.deepEqual(calls.at(-1), ["stop", syntheticBattery]);
  await nextTurn();
  assert.deepEqual(frames, []);
  assert.deepEqual(stopped, []);
});

test("a rejected P2P command after a start event cleans up and reports a safe upstream error", async (t) => {
  const { adapter, video, p2p, batteryId, frames, stopped } = fixture();
  t.after(() => p2p.dispose());
  const start = adapter.startLivestream;
  adapter.startLivestream = async (serial, options) => {
    await start(serial, options);
    throw new Error(syntheticBattery);
  };
  await assert.rejects(p2p.startStream({ cameraId: batteryId, streamId: 15, profile: "p2p" }), (error) => {
    withCode("upstream_error")(error);
    assert.ok(error instanceof BridgeOperationError);
    assert.ok(!error.message.includes(syntheticBattery));
    return true;
  });
  assert.deepEqual(p2p.getActiveStreamIds(), []);
  assert.equal(video.listenerCount("data"), 0);
  await nextTurn();
  assert.equal(video.closed, true);
  assert.equal(video.listenerCount("error"), 0);
  assert.equal(video.listenerCount("close"), 0);
  assert.deepEqual(frames, []);
  assert.deepEqual(stopped, []);
});

test("motion prewarming is limited to idle battery cameras and throttled", async (t) => {
  const { calls, batteryId, wiredId, p2p } = fixture();
  t.after(() => p2p.dispose());
  await Promise.all([p2p.prewarmOnMotion(batteryId), p2p.prewarmOnMotion(batteryId)]);
  await p2p.prewarmOnMotion(wiredId);
  await p2p.prewarmOnMotion("missing");
  assert.deepEqual(calls, [["prewarm", syntheticBattery]]);
});

test("PTZ executes each command and caps the step timer", { timeout: 500 }, async (t) => {
  const { events, calls, batteryId, wiredId, ptz } = fixture();
  t.after(() => ptz.dispose());
  const halt = once(events, "halt");
  const ok = { camera_id: wiredId, accepted: true };
  assert.deepEqual(await ptz.execute(wiredId, { action: "step", direction: "left", duration_ms: 1000, speed: 2 }), ok);
  await halt;
  assert.deepEqual(await ptz.execute(wiredId, { action: "stop" }), ok);
  assert.deepEqual(await ptz.execute(wiredId, { action: "preset", preset_id: "preset-1" }), ok);
  assert.deepEqual(await ptz.execute(wiredId, { action: "sweep_360" }), ok);
  assert.deepEqual(await ptz.execute(wiredId, { action: "calibrate" }), ok);
  assert.deepEqual(await ptz.execute(wiredId, { action: "preset", preset_id: "" }), {
    camera_id: wiredId, accepted: false, message: "preset_id must not be empty",
  });
  await assert.rejects(ptz.execute(batteryId, { action: "calibrate" }), withCode("unsupported_operation"));
  assert.deepEqual(calls, [
    ["pan", syntheticWired, "left", { durationMs: 1000, speed: 2 }],
    ["halt", syntheticWired],
    ["halt", syntheticWired],
    ["preset", syntheticWired, "preset-1"],
    ["pan", syntheticWired, "rotate360"],
    ["calibrate", syntheticWired],
  ]);
});

test("PTZ disposal during a slow command prevents a late timer", async () => {
  const { adapter, calls, wiredId, ptz } = fixture();
  let complete!: () => void;
  adapter.panAndTilt = () => new Promise<void>((resolve) => { complete = resolve; });
  const step = ptz.execute(wiredId, { action: "step", direction: "up", duration_ms: 5 });
  ptz.dispose();
  complete();
  await step;
  await delay(20);
  assert.deepEqual(calls, []);
});

test("a rejected PTZ preset preserves the original safety timer", { timeout: 2_000 }, async (t) => {
  const { adapter, events, calls, wiredId, ptz } = fixture(40);
  t.after(() => ptz.dispose());
  adapter.goToPreset = async () => { throw new Error("Invalid preset id"); };

  const halt = once(events, "halt");
  await ptz.execute(wiredId, { action: "step", direction: "left", duration_ms: 40 });
  await assert.rejects(ptz.execute(wiredId, { action: "preset", preset_id: "5" }), withCode("upstream_error"));
  assert.equal(calls.length, 1);
  await halt;
  assert.deepEqual(calls.slice(1), [["halt", syntheticWired]]);
});

test("PTZ stopAll still stops the original move after a rejected preset", async (t) => {
  const { adapter, calls, wiredId, ptz } = fixture();
  t.after(() => ptz.dispose());
  adapter.goToPreset = async () => { throw new Error("Invalid preset id"); };

  await ptz.execute(wiredId, { action: "step", direction: "left", duration_ms: 5000 });
  await assert.rejects(ptz.execute(wiredId, { action: "preset", preset_id: "5" }), withCode("upstream_error"));
  await ptz.stopAll();
  await delay(25);
  assert.deepEqual(calls.slice(1), [["halt", syntheticWired]]);
});

test("PTZ stopAll stops the current move and any replacement that starts after it", async (t) => {
  const { adapter, calls, wiredId, ptz } = fixture();
  t.after(() => ptz.dispose());
  await ptz.execute(wiredId, { action: "step", direction: "left", duration_ms: 5000 });
  let complete!: () => void;
  const gate = new Promise<void>((resolve) => { complete = resolve; });
  const panAndTilt = adapter.panAndTilt;
  adapter.panAndTilt = async (...args) => {
    await gate;
    await panAndTilt(...args);
  };

  const step = ptz.execute(wiredId, { action: "step", direction: "up", duration_ms: 5000 });
  const stopping = ptz.stopAll();
  try {
    assert.deepEqual(calls.at(-1), ["halt", syntheticWired]);
  } finally {
    complete();
  }
  await Promise.all([step, stopping]);
  await delay(25);
  assert.deepEqual(calls.map(([action]) => action), ["pan", "halt", "pan", "halt"]);
});

test("PTZ stopAll immediately stops a bounded move and clears its timer", async (t) => {
  const { calls, wiredId, ptz } = fixture();
  t.after(() => ptz.dispose());
  await ptz.execute(wiredId, { action: "step", direction: "left", duration_ms: 5000 });
  const stopping = ptz.stopAll();
  assert.deepEqual(calls.at(-1), ["halt", syntheticWired]);
  await stopping;
  await delay(25); // The fixture caps the safety timer at 10 ms.
  assert.deepEqual(calls, [
    ["pan", syntheticWired, "left", { durationMs: 5000, speed: undefined }],
    ["halt", syntheticWired],
  ]);
});

test("PTZ stopAll waits for an in-flight move before stopping it", async (t) => {
  const { adapter, calls, wiredId, ptz } = fixture();
  t.after(() => ptz.dispose());
  let complete!: () => void;
  const gate = new Promise<void>((resolve) => { complete = resolve; });
  const panAndTilt = adapter.panAndTilt;
  adapter.panAndTilt = async (...args) => {
    await gate;
    await panAndTilt(...args);
  };
  const step = ptz.execute(wiredId, { action: "step", direction: "up", duration_ms: 5000 });
  const stopping = ptz.stopAll();
  assert.deepEqual(calls, []);
  complete();
  await Promise.all([step, stopping]);
  await delay(25);
  assert.deepEqual(calls, [
    ["pan", syntheticWired, "up", { durationMs: 5000, speed: undefined }],
    ["halt", syntheticWired],
  ]);
});

test("PTZ stopAll waits for a stop already sent by the safety timer", { timeout: 2_000 }, async (t) => {
  const { adapter, events, calls, wiredId, ptz } = fixture();
  t.after(() => ptz.dispose());
  let completeStop!: () => void;
  const gate = new Promise<void>((resolve) => { completeStop = resolve; });
  const stopPanTilt = adapter.stopPanTilt;
  adapter.stopPanTilt = async (serial) => {
    events.emit("halt-started");
    await gate;
    await stopPanTilt(serial);
  };

  const stopStarted = once(events, "halt-started");
  await ptz.execute(wiredId, { action: "step", direction: "left", duration_ms: 5000 });
  await stopStarted;
  let stopped = false;
  const stopping = ptz.stopAll().then(() => { stopped = true; });
  try {
    await nextTurn();
    assert.equal(stopped, false);
  } finally {
    completeStop();
  }
  await stopping;
  assert.deepEqual(calls.filter(([action]) => action === "halt"), [["halt", syntheticWired]]);
});

test("PTZ step omitting duration_ms auto-stops after bounded default duration", { timeout: 2_000 }, async (t) => {
  const { events, calls, wiredId, ptz } = fixture(500, 15);
  t.after(() => ptz.dispose());
  const halt = once(events, "halt");
  await ptz.execute(wiredId, { action: "step", direction: "right" });
  await halt;
  assert.deepEqual(calls, [
    ["pan", syntheticWired, "right", { durationMs: undefined, speed: undefined }],
    ["halt", syntheticWired],
  ]);
});

test("PTZ step omitting duration_ms is stopped by stopAll before timeout", async (t) => {
  const { calls, wiredId, ptz } = fixture(5000, 5000);
  t.after(() => ptz.dispose());
  await ptz.execute(wiredId, { action: "step", direction: "down" });
  await ptz.stopAll();
  await delay(25);
  assert.deepEqual(calls, [
    ["pan", syntheticWired, "down", { durationMs: undefined, speed: undefined }],
    ["halt", syntheticWired],
  ]);
});

test("PTZ explicit stop waits for an in-flight step and clears its timer", async (t) => {
  const { adapter, calls, wiredId, ptz } = fixture(25, 25);
  t.after(() => ptz.dispose());
  let releaseMove!: () => void;
  const gate = new Promise<void>((resolve) => { releaseMove = resolve; });
  const panAndTilt = adapter.panAndTilt;
  adapter.panAndTilt = async (...args) => {
    await gate;
    await panAndTilt(...args);
  };

  const step = ptz.execute(wiredId, { action: "step", direction: "left", duration_ms: 25 });
  const stop = ptz.execute(wiredId, { action: "stop" });
  await nextTurn();
  assert.deepEqual(calls, []);

  releaseMove();
  await Promise.all([step, stop]);
  await delay(40);
  assert.deepEqual(calls, [
    ["pan", syntheticWired, "left", { durationMs: 25, speed: undefined }],
    ["halt", syntheticWired],
  ]);
});

test("PTZ queue continues cleanly after a failed command on the same camera", async (t) => {
  const { adapter, calls, wiredId, ptz } = fixture(500, 500);
  t.after(() => ptz.dispose());
  let failMove!: (error: Error) => void;
  const gate = new Promise<void>((_, reject) => { failMove = reject; });
  adapter.panAndTilt = () => gate;

  const step = ptz.execute(wiredId, { action: "step", direction: "up", duration_ms: 500 });
  const calibrate = ptz.execute(wiredId, { action: "calibrate" });
  failMove(new Error("station busy"));
  await assert.rejects(step, withCode("upstream_error"));
  await calibrate;
  assert.deepEqual(calls, [["calibrate", syntheticWired]]);
});

test("PTZ stopAll cancels queued steps before they start after an in-flight move", async (t) => {
  const { adapter, calls, wiredId, ptz } = fixture(500, 500);
  t.after(() => ptz.dispose());
  let releaseFirst!: () => void;
  const gate = new Promise<void>((resolve) => { releaseFirst = resolve; });
  const panAndTilt = adapter.panAndTilt;
  adapter.panAndTilt = async (...args) => {
    await gate;
    await panAndTilt(...args);
  };

  const first = ptz.execute(wiredId, { action: "step", direction: "left", duration_ms: 500 });
  const second = ptz.execute(wiredId, { action: "step", direction: "right", duration_ms: 500 });
  const stopping = ptz.stopAll();
  releaseFirst();
  await Promise.all([first, stopping]);
  await assert.rejects(second, withCode("internal"));
  ptz.dispose();
  await delay(25);
  assert.deepEqual(calls, [
    ["pan", syntheticWired, "left", { durationMs: 500, speed: undefined }],
    ["halt", syntheticWired],
  ]);
});

test("PTZ safety timer does not stop a replacement step awaiting async setup", { timeout: 2_000 }, async (t) => {
  const { adapter, calls, wiredId, ptz } = fixture(5000, 5000);
  t.after(() => ptz.dispose());
  await ptz.execute(wiredId, { action: "step", direction: "left", duration_ms: 15 });

  let releaseReplacement!: () => void;
  const gate = new Promise<void>((resolve) => { releaseReplacement = resolve; });
  const panAndTilt = adapter.panAndTilt;
  adapter.panAndTilt = async (...args) => {
    await gate;
    await panAndTilt(...args);
  };

  const replacement = ptz.execute(wiredId, { action: "step", direction: "right", duration_ms: 5000 });
  await delay(30);
  releaseReplacement();
  await replacement;
  await delay(30);
  assert.deepEqual(calls, [
    ["pan", syntheticWired, "left", { durationMs: 15, speed: undefined }],
    ["pan", syntheticWired, "right", { durationMs: 5000, speed: undefined }],
  ]);
});

test("PTZ replacement step waits for an in-flight safety-timer stop before starting", { timeout: 2_000 }, async (t) => {
  const { adapter, events, calls, wiredId, ptz } = fixture(5000, 5000);
  t.after(() => ptz.dispose());
  let releaseStop!: () => void;
  const gate = new Promise<void>((resolve) => { releaseStop = resolve; });
  const stopPanTilt = adapter.stopPanTilt;
  adapter.stopPanTilt = async (serial) => {
    events.emit("halt-started");
    await gate;
    await stopPanTilt(serial);
  };

  const stopStarted = once(events, "halt-started");
  await ptz.execute(wiredId, { action: "step", direction: "left", duration_ms: 10 });
  await stopStarted;

  const replacement = ptz.execute(wiredId, { action: "step", direction: "right", duration_ms: 5000 });
  await nextTurn();
  assert.deepEqual(calls, [["pan", syntheticWired, "left", { durationMs: 10, speed: undefined }]]);

  releaseStop();
  await replacement;
  assert.deepEqual(calls, [
    ["pan", syntheticWired, "left", { durationMs: 10, speed: undefined }],
    ["halt", syntheticWired],
    ["pan", syntheticWired, "right", { durationMs: 5000, speed: undefined }],
  ]);
});

test("PTZ safety timer still stops original step if a slow replacement rejects after timer fires", { timeout: 2_000 }, async (t) => {
  const { adapter, events, calls, wiredId, ptz } = fixture(5000, 5000);
  t.after(() => ptz.dispose());
  let rejectPreset!: (error: Error) => void;
  const gate = new Promise<void>((_, reject) => { rejectPreset = reject; });
  adapter.goToPreset = () => gate;

  await ptz.execute(wiredId, { action: "step", direction: "left", duration_ms: 15 });
  const preset = ptz.execute(wiredId, { action: "preset", preset_id: "5" });
  await delay(30);
  const halt = once(events, "halt");
  rejectPreset(new Error("Invalid preset id"));
  await assert.rejects(preset, withCode("upstream_error"));
  await halt;
  assert.deepEqual(calls, [
    ["pan", syntheticWired, "left", { durationMs: 15, speed: undefined }],
    ["halt", syntheticWired],
  ]);
});

test("simultaneous video and audio stream errors emit one EOS without uncaught exceptions", { timeout: 2_000 }, async (t) => {
  const first = fixture();
  t.after(() => first.p2p.dispose());
  await first.p2p.startStream({ cameraId: first.wiredId, streamId: 18, profile: "p2p" });
  const firstEnd = once(first.events, "stopped");
  first.video.destroy(new Error("video failed"));
  first.audio.destroy(new Error("audio failed"));
  await firstEnd;
  await nextTurn();
  assert.deepEqual(first.stopped, [{ camera_id: first.wiredId, stream_id: 18, reason: "stream_error" }]);
  assert.deepEqual(first.frames.map(({ header }) => header.flags), [FrameFlags.END_OF_STREAM]);
  assert.deepEqual(first.calls.at(-1), ["stop", syntheticWired]);
  assert.equal(first.video.closed, true);
  assert.equal(first.audio.closed, true);
  for (const event of ["data", "end", "close", "error"]) {
    assert.equal(first.video.listenerCount(event), 0);
    assert.equal(first.audio.listenerCount(event), 0);
  }

  const second = fixture();
  t.after(() => second.p2p.dispose());
  await second.p2p.startStream({ cameraId: second.wiredId, streamId: 19, profile: "p2p" });
  const secondEnd = once(second.events, "stopped");
  second.audio.destroy(new Error("audio failed"));
  second.video.destroy(new Error("video failed"));
  await secondEnd;
  await nextTurn();
  assert.deepEqual(second.stopped, [{ camera_id: second.wiredId, stream_id: 19, reason: "stream_error" }]);
  assert.deepEqual(second.frames.map(({ header }) => header.flags), [FrameFlags.END_OF_STREAM]);
  assert.deepEqual(second.calls.at(-1), ["stop", syntheticWired]);
  assert.equal(second.video.closed, true);
  assert.equal(second.audio.closed, true);
  for (const event of ["data", "end", "close", "error"]) {
    assert.equal(second.video.listenerCount(event), 0);
    assert.equal(second.audio.listenerCount(event), 0);
  }
});
