import assert from "node:assert/strict";
import { EventEmitter, once } from "node:events";
import { PassThrough } from "node:stream";
import { setImmediate as nextTurn } from "node:timers/promises";
import test from "node:test";
import type { AdapterLiveStream, AdapterSdRecording, EufyClientAdapter } from "../src/eufy/adapter.js";
import { CameraRegistry } from "../src/eufy/cameraRegistry.js";
import { BridgeOperationError } from "../src/media/p2pStreamManager.js";
import { SdPlaybackManager } from "../src/media/sdPlaybackManager.js";
import { decodeFrame, FrameFlags } from "../src/protocol/frame.js";
import type { BridgeCameraDescriptor, BridgeErrorCode } from "../src/protocol/types.js";
import { createLogger } from "../src/util/logger.js";

const sdSerial = "synthetic-sd-device";
const otherSdSerial = "synthetic-other-sd-device";
const parameters = Buffer.from([0, 0, 1, 0x67, 0x42, 0, 0, 1, 0x68, 0xce]);
const keyframe = Buffer.from([0, 0, 1, 0x65, 0x88]);
const aac = Buffer.from([0xff, 0xf1, 0x50]);

function recording(recordingId: string, startTimeMs: number): AdapterSdRecording {
  return {
    serial: sdSerial, recordingId, startTimeMs, endTimeMs: startTimeMs + 10, durationMs: 10,
    storagePath: `/recordings/${recordingId}`, cipherId: 7, triggerKind: "motion", sizeBytes: 1024,
  };
}

function fixture(recordings: AdapterSdRecording[] = []) {
  const events = new EventEmitter();
  const calls: unknown[][] = [];
  const registry = new CameraRegistry();
  const cameraId = registry.registerDevice(sdSerial, "SD");
  const otherSdId = registry.registerDevice(otherSdSerial, "Other SD");
  const noSdId = registry.registerDevice("synthetic-no-sd-device", "No SD");
  const cameras = new Map<string, BridgeCameraDescriptor>([
    [cameraId, { id: cameraId, name: "SD", power_mode: "wired", capabilities: ["sd_playback"] }],
    [otherSdId, { id: otherSdId, name: "Other SD", power_mode: "wired", capabilities: ["sd_playback"] }],
    [noSdId, { id: noSdId, name: "No SD", power_mode: "wired", capabilities: ["p2p"] }],
  ]);
  let wake = true;
  let stream: AdapterLiveStream | undefined;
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
    startLivestream: async () => {},
    stopLivestream: async () => {},
    panAndTilt: async () => {},
    stopPanTilt: async () => {},
    goToPreset: async () => {},
    calibratePtz: async () => {},
    listSdRecordings: async (...args) => {
      calls.push(["list", ...args]);
      return recordings;
    },
    startSdPlayback: async (...args) => {
      calls.push(["start", ...args]);
      if (wake) {
        stream = {
          metadata: { videoCodec: "h264", audioCodec: "aac" },
          videoStream: new PassThrough(),
          audioStream: new PassThrough(),
        };
        events.emit("sdPlaybackStarted", args[0], stream);
      }
    },
    stopSdPlayback: async (serial) => {
      calls.push(["stop", serial]);
      events.emit("sdPlaybackStopped", serial);
    },
  };
  const frames: ReturnType<typeof decodeFrame>[] = [];
  const stopped: Array<{ camera_id: string; session_id: string; stream_id: number; reason?: string }> = [];
  const playback = new SdPlaybackManager({
    adapter,
    registry,
    getCamera: (id) => cameras.get(id),
    logger: createLogger({ write: () => {} }),
    startTimeoutMs: 40,
    onBinaryFrame: (bytes) => {
      frames.push(decodeFrame(bytes));
      events.emit("frame");
    },
    onPlaybackStopped: (event) => {
      stopped.push(event);
      events.emit("stopped");
    },
  });
  return {
    playback, events, calls, adapter, cameraId, otherSdId, noSdId, frames, stopped,
    getStream: () => {
      assert.ok(stream);
      return stream;
    },
    disableWake: () => { wake = false; },
  };
}

const withCode = (code: BridgeErrorCode) => (error: unknown) => {
  assert.ok(error instanceof BridgeOperationError);
  assert.equal(error.bridgeError.code, code);
  assert.notEqual(error.bridgeError.message, "");
  return true;
};

test("SD lists, filters and caches recordings for discontinuous playback", { timeout: 2_000 }, async (t) => {
  const { playback, events, calls, cameraId, frames, stopped, getStream } = fixture([
    recording("older", 110), recording("future", 301), recording("newest", 250),
    recording("middle", 200), recording("past", 50),
  ]);
  t.after(() => playback.dispose());
  const list = await playback.listRecordings({ camera_id: cameraId, from_ms: 100, to_ms: 300, limit: 2 });
  assert.deepEqual(calls[0], ["list", sdSerial, { fromMs: 100, toMs: 300, limit: 2 }]);
  assert.deepEqual(list, {
    camera_id: cameraId,
    recordings: [
      {
        camera_id: cameraId, recording_id: "newest", start_time_ms: 250, end_time_ms: 260, duration_ms: 10,
        trigger_kind: "motion", size_bytes: 1024, storage_path: "/recordings/newest",
      },
      {
        camera_id: cameraId, recording_id: "middle", start_time_ms: 200, end_time_ms: 210, duration_ms: 10,
        trigger_kind: "motion", size_bytes: 1024, storage_path: "/recordings/middle",
      },
    ],
  });

  const before = Date.now();
  const session = await playback.startPlayback(21, { camera_id: cameraId, recording_id: "newest", start_offset_ms: 5 });
  assert.match(session.session_id, /^sd-[\da-f-]{36}$/);
  assert.deepEqual(session, {
    session_id: session.session_id, camera_id: cameraId, recording_id: "newest", stream_id: 21,
    started_at_ms: session.started_at_ms,
  });
  assert.ok(session.started_at_ms >= before && session.started_at_ms <= Date.now());
  assert.deepEqual(calls[1], ["start", sdSerial, {
    recordingId: "newest", storagePath: "/recordings/newest", cipherId: 7, startOffsetMs: 5,
  }]);
  const stream = getStream();
  const firstFrame = once(events, "frame");
  (stream.videoStream as PassThrough).write(Buffer.concat([parameters, keyframe]));
  await firstFrame;
  const audioFrame = once(events, "frame");
  (stream.audioStream as PassThrough).write(aac);
  await audioFrame;
  assert.deepEqual(frames.map(({ header, payload }) => [
    header.streamId, header.flags, header.codec, Buffer.from(payload),
  ]), [
    [21, FrameFlags.DISCONTINUITY | FrameFlags.PARAM_SET, 1, parameters],
    [21, FrameFlags.KEYFRAME, 1, keyframe],
    [21, FrameFlags.NONE, 3, aac],
  ]);
  assert.equal(await playback.stopPlayback(cameraId, "wrong-session", 21), false);
  assert.equal(await playback.stopPlayback(cameraId, session.session_id, 22), false);
  assert.equal(await playback.stopPlayback(cameraId, session.session_id, 21), true);
  assert.equal(await playback.stopPlayback(cameraId, session.session_id, 21), false);
  assert.deepEqual(calls.at(-1), ["stop", sdSerial]);
  assert.deepEqual(stopped, [{
    camera_id: cameraId, session_id: session.session_id, stream_id: 21, reason: "requested",
  }]);
  assert.equal(frames.at(-1)?.header.flags, FrameFlags.END_OF_STREAM);
  assert.equal(frames.at(-1)?.payload.length, 0);
});

test("an upstream SD stop detaches media without sending another upstream stop", async (t) => {
  const { playback, calls, events, cameraId, frames, stopped, getStream } = fixture();
  t.after(() => playback.dispose());
  const request = { camera_id: cameraId, recording_id: "clip", storage_path: "/recordings/clip" };
  const session = await playback.startPlayback(22, request);
  const { videoStream, audioStream } = getStream();
  events.emit("sdPlaybackStopped", sdSerial, `Upstream message containing ${sdSerial}`);
  events.emit("sdPlaybackStopped", sdSerial);
  assert.equal(calls.length, 1);
  assert.deepEqual(stopped, [{
    camera_id: cameraId, session_id: session.session_id, stream_id: 22, reason: "upstream_stopped",
  }]);
  assert.deepEqual(frames.map(({ header }) => header.flags), [FrameFlags.END_OF_STREAM]);
  assert.equal(videoStream.listenerCount("data"), 0);
  assert.equal(videoStream.listenerCount("end"), 0);
  assert.equal(audioStream?.listenerCount("data"), 0);
  await nextTurn();
  assert.equal(videoStream.closed, true);
  assert.equal(audioStream?.closed, true);
  for (const event of ["data", "end", "close", "error"]) assert.equal(videoStream.listenerCount(event), 0);
  for (const event of ["data", "end", "close", "error"]) assert.equal(audioStream?.listenerCount(event), 0);
  const next = await playback.startPlayback(22, request);
  assert.notEqual(next.session_id, session.session_id);
});

test("an SD video error emits EOS and closes the adapter stream", { timeout: 2_000 }, async (t) => {
  const { playback, events, calls, cameraId, frames, stopped, getStream } = fixture();
  t.after(() => playback.dispose());
  const session = await playback.startPlayback(23, { camera_id: cameraId, recording_id: "clip" });
  const end = once(events, "stopped");
  getStream().videoStream.destroy(new Error(sdSerial));
  await end;
  assert.deepEqual(stopped, [{
    camera_id: cameraId, session_id: session.session_id, stream_id: 23, reason: "stream_error",
  }]);
  assert.deepEqual(frames.map(({ header }) => header.flags), [FrameFlags.END_OF_STREAM]);
  assert.deepEqual(calls.at(-1), ["stop", sdSerial]);
});

test("SD rejects unsupported, concurrent and timed-out playback", async (t) => {
  const { playback, calls, cameraId, otherSdId, noSdId, disableWake } = fixture();
  t.after(() => playback.dispose());
  const request = { camera_id: cameraId, recording_id: "clip" };
  await assert.rejects(playback.startPlayback(24, { ...request, camera_id: noSdId }), withCode("unsupported_operation"));
  await assert.rejects(playback.listRecordings({ camera_id: "missing" }), withCode("camera_not_found"));
  disableWake();
  const timedOut = assert.rejects(playback.startPlayback(24, request), withCode("timeout"));
  await assert.rejects(playback.startPlayback(25, request), withCode("stream_busy"));
  await assert.rejects(playback.startPlayback(24, { ...request, camera_id: otherSdId }), withCode("stream_busy"));
  await timedOut;
  assert.deepEqual(calls.at(-1), ["stop", sdSerial]);
  const canceled = assert.rejects(playback.startPlayback(24, request), withCode("upstream_error"));
  await playback.stopAll();
  await canceled;
});

test("SD retains private recording parameters for playback without exposing them in listing", async (t) => {
  const privateRecording = { ...recording(sdSerial, 100), thumbnailUrl: `https://example.invalid/${sdSerial}` };
  const { playback, calls, cameraId } = fixture([privateRecording]);
  t.after(() => playback.dispose());
  const list = await playback.listRecordings({ camera_id: cameraId });
  assert.ok(!JSON.stringify(list).includes(sdSerial));
  const item = list.recordings?.[0];
  assert.ok(item);
  assert.equal(item.storage_path, undefined);
  assert.equal(item.thumbnail_url, undefined);
  await playback.startPlayback(25, { camera_id: cameraId, recording_id: item.recording_id });
  assert.deepEqual(calls[1], ["start", sdSerial, {
    recordingId: sdSerial, storagePath: privateRecording.storagePath, cipherId: 7, startOffsetMs: undefined,
  }]);
});
