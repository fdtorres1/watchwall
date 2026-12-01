import assert from "node:assert/strict";
import test from "node:test";
import { setTimeout as delay } from "node:timers/promises";
import { MediaStreamFramer } from "../src/media/streamFramer.js";
import { decodeFrame, FrameFlags } from "../src/protocol/frame.js";

const sps = [0, 0, 0, 1, 0x67, 0x42];
const pps = [0, 0, 0, 1, 0x68, 0xce];
const idr = [0, 0, 1, 0x65, 0x88];
const delta = [0, 0, 1, 0x41, 0x9a];
const audio = Uint8Array.of(0xff, 0xf1, 0x50, 0x80, 0, 0xff, 0xfc);

function bytes(...units: number[][]): Uint8Array {
  return Uint8Array.from(units.flat());
}

test("H.264 emits parameter sets and keyframe before delta frames and updates changed sets", () => {
  const framer = new MediaStreamFramer({ streamId: 7, videoCodec: "h264" });
  const initial = framer.pushVideoChunk(bytes(sps, pps, idr), 100n).map(decodeFrame);
  assert.deepEqual(initial.map(({ header }) => header.flags), [FrameFlags.PARAM_SET, FrameFlags.KEYFRAME]);
  assert.deepEqual(initial.map(({ payload }) => payload), [bytes(sps, pps), bytes(idr)]);
  assert.ok(initial.every(({ header }) => header.streamId === 7 && header.codec === 1));
  assert.deepEqual(initial.map(({ header }) => header.ptsUs), [100n, 101n]);

  const ordinary = framer.pushVideoChunk(bytes(delta), 200n).map(decodeFrame);
  assert.deepEqual(ordinary.map(({ header }) => header.flags), [FrameFlags.NONE]);
  assert.deepEqual(ordinary.map(({ payload }) => payload), [bytes(delta)]);
  assert.deepEqual(framer.pushVideoChunk(bytes(sps, pps)), []);
  assert.deepEqual(framer.pushVideoChunk(bytes([0, ...sps], pps)), []);
  assert.deepEqual(framer.pushVideoChunk(bytes(sps.slice(1), pps)), []);

  const newSps = [0, 0, 0, 1, 0x67, 0x53];
  const newPps = [0, 0, 0, 1, 0x68, 0xdd];
  const changed = framer.pushVideoChunk(bytes(newSps, newPps, idr)).map(decodeFrame);
  assert.deepEqual(changed.map(({ header }) => header.flags), [FrameFlags.PARAM_SET, FrameFlags.KEYFRAME]);
  assert.deepEqual(changed.map(({ payload }) => payload), [bytes(newSps, newPps), bytes(idr)]);
});

test("standalone H.264 parameter sets and following IDR emit immediately", () => {
  const framer = new MediaStreamFramer({ streamId: 7, videoCodec: "h264" });
  const parameters = framer.pushVideoChunk(bytes(sps, pps)).map(decodeFrame);
  const keyframe = framer.pushVideoChunk(bytes(idr)).map(decodeFrame);
  assert.deepEqual(parameters.map(({ header }) => header.flags), [FrameFlags.PARAM_SET]);
  assert.deepEqual(parameters.map(({ payload }) => payload), [bytes(sps, pps)]);
  assert.deepEqual(keyframe.map(({ header }) => header.flags), [FrameFlags.KEYFRAME]);
  assert.deepEqual(keyframe.map(({ payload }) => payload), [bytes(idr)]);
});

test("parameter-only video chunks do not consume an estimated frame interval", () => {
  const framer = new MediaStreamFramer({ streamId: 7, videoCodec: "h264", fps: 25 });
  const [first] = framer.pushVideoChunk(bytes(idr)).map(decodeFrame);
  assert.ok(first);
  const parameters = framer.pushVideoChunk(bytes(sps, pps)).map(decodeFrame);
  assert.deepEqual(parameters.map(({ header }) => header.flags), [FrameFlags.PARAM_SET]);
  const next = framer.pushVideoChunk(bytes(idr)).map(decodeFrame);
  assert.deepEqual(next.map(({ header }) => header.ptsUs), [first.header.ptsUs + 40_000n]);
});

test("estimated video PTS advances for each access unit in one chunk", () => {
  const framer = new MediaStreamFramer({ streamId: 7, videoCodec: "h264", fps: 25 });
  const frames = framer.pushVideoChunk(bytes(idr, sps, pps, delta)).map(decodeFrame);
  assert.deepEqual(frames.map(({ header }) => header.flags), [
    FrameFlags.KEYFRAME, FrameFlags.PARAM_SET, FrameFlags.NONE,
  ]);
  const [first, , second] = frames;
  assert.ok(first && second);
  assert.equal(second.header.ptsUs, first.header.ptsUs + 40_000n);
});

test("Annex B parsing preserves split start codes and explicitly fragmented access units", () => {
  const framer = new MediaStreamFramer({ streamId: 7, videoCodec: "h264" });
  assert.deepEqual(framer.pushVideoChunk(Uint8Array.of(0)), []);
  assert.deepEqual(framer.pushVideoChunk(Uint8Array.of(0)), []);
  assert.deepEqual(framer.pushVideoChunk(Uint8Array.of(1)), []);
  const keyframe = framer.pushVideoChunk(Uint8Array.of(0x65, 0x88)).map(decodeFrame);
  assert.deepEqual(keyframe.map(({ payload }) => payload), [bytes(idr)]);

  const accessUnit = bytes(sps, pps, idr, idr);
  // Exercise every byte boundary, including payload bytes and both delimiter lengths.
  for (let split = 1; split < accessUnit.length; split++) {
    const fragmented = new MediaStreamFramer({ streamId: 8, videoCodec: "h264" });
    assert.deepEqual(fragmented.pushVideoChunk(accessUnit.subarray(0, split), 123n, false), []);
    const frames = fragmented.pushVideoChunk(accessUnit.subarray(split), 124n).map(decodeFrame);
    assert.deepEqual(frames.map(({ payload }) => payload), [bytes(sps, pps), bytes(idr, idr)]);
    assert.deepEqual(frames.map(({ header }) => header.ptsUs), [123n, 124n]);
  }
});

test("H.265 emits VPS, SPS, PPS and an IDR_W_RADL keyframe", () => {
  const framer = new MediaStreamFramer({ streamId: 8, videoCodec: "h265" });
  const vps = [0, 0, 0, 1, 0x40, 1];
  const sps = [0, 0, 0, 1, 0x42, 1];
  const pps = [0, 0, 0, 1, 0x44, 1];
  const idr = [0, 0, 1, 0x26, 1, 0x80];
  const frames = framer.pushVideoChunk(bytes(vps, sps, pps, idr)).map(decodeFrame);
  assert.deepEqual(frames.map(({ header }) => [header.codec, header.flags]), [
    [2, FrameFlags.PARAM_SET], [2, FrameFlags.KEYFRAME],
  ]);
  assert.deepEqual(frames.map(({ payload }) => payload), [bytes(vps, sps, pps), bytes(idr)]);
});

test("initial discontinuity is applied to the first emitted video frame only", () => {
  const playback = new MediaStreamFramer({ streamId: 9, videoCodec: "h264", initialDiscontinuity: true });
  const firstAudio = playback.pushAudioChunk(audio).map(decodeFrame);
  assert.deepEqual(firstAudio.map(({ header }) => header.flags), [FrameFlags.NONE]);
  const video = playback.pushVideoChunk(bytes(sps, pps, idr)).map(decodeFrame);
  assert.deepEqual(video.map(({ header }) => header.flags), [
    FrameFlags.DISCONTINUITY | FrameFlags.PARAM_SET, FrameFlags.KEYFRAME,
  ]);
  const withoutParameters = new MediaStreamFramer({
    streamId: 10, videoCodec: "h264", initialDiscontinuity: true,
  });
  const initialDelta = withoutParameters.pushVideoChunk(bytes(delta)).map(decodeFrame);
  assert.deepEqual(initialDelta.map(({ header }) => header.flags), [FrameFlags.DISCONTINUITY]);
});

test("AAC frames preserve payload and advance PTS monotonically per track", () => {
  const framer = new MediaStreamFramer({ streamId: 7, videoCodec: "h264", fps: 25 });
  const encoded = [
    ...framer.pushVideoChunk(bytes(idr), 500n),
    ...framer.pushAudioChunk(audio, 500n),
    ...framer.pushAudioChunk(audio, 100n),
    ...framer.pushVideoChunk(bytes(delta)),
  ];
  const frames = encoded.map(decodeFrame);
  assert.deepEqual(frames.map(({ header }) => header.ptsUs), [500n, 500n, 501n, 40500n]);
  assert.deepEqual(frames.map(({ header }) => header.codec), [1, 3, 3, 1]);
  assert.deepEqual(frames[1]?.payload, audio);
});

test("burst audio after buffered video advances by ADTS sample duration instead of clamping to video PTS", () => {
  let overloaded = false;
  const framer = new MediaStreamFramer({
    streamId: 7, videoCodec: "h264", fps: 25, shouldDropNonKeyframe: () => overloaded,
  });
  const videoFrames = [
    ...framer.pushVideoChunk(bytes(idr)),
    ...Array.from({ length: 24 }, () => framer.pushVideoChunk(bytes(delta))).flat(),
  ].map(decodeFrame);
  const firstVideo = videoFrames[0];
  const lastVideo = videoFrames.at(-1);
  assert.ok(firstVideo && lastVideo);
  assert.equal(lastVideo.header.ptsUs - firstVideo.header.ptsUs, 960_000n);

  const audioFrames = Array.from({ length: 25 }, () => framer.pushAudioChunk(audio)).flat().map(decodeFrame);
  assert.equal(audioFrames.length, 25);
  assert.equal(audioFrames[0]?.header.ptsUs, firstVideo.header.ptsUs);
  assert.equal(audioFrames.at(-1)?.header.ptsUs, firstVideo.header.ptsUs + 557_278n);

  overloaded = true;
  assert.deepEqual(framer.pushAudioChunk(audio), []);
  overloaded = false;
  const resumedAudio = framer.pushAudioChunk(audio).map(decodeFrame);
  assert.equal(resumedAudio[0]?.header.ptsUs, firstVideo.header.ptsUs + (26n * 1024n * 1_000_000n) / 44_100n);
});

test("backpressure drops delta video and AAC while preserving parameter sets, IDR, and EOS", () => {
  let overloaded = true;
  const framer = new MediaStreamFramer({
    streamId: 7, videoCodec: "h264", initialDiscontinuity: true, shouldDropNonKeyframe: () => overloaded,
  });
  assert.deepEqual(framer.pushVideoChunk(bytes(delta)), []);
  assert.deepEqual(framer.pushAudioChunk(audio), []);
  const preserved = framer.pushVideoChunk(bytes(sps, pps, idr)).map(decodeFrame);
  assert.deepEqual(preserved.map(({ header }) => header.flags), [
    FrameFlags.DISCONTINUITY | FrameFlags.PARAM_SET, FrameFlags.KEYFRAME | FrameFlags.DISCONTINUITY,
  ]);
  overloaded = false;
  assert.equal(framer.pushVideoChunk(bytes(delta)).length, 1);
  assert.equal(framer.pushAudioChunk(audio).length, 1);
  overloaded = true;
  const end = framer.flushEndOfStream();
  assert.ok(end);
  const { header, payload } = decodeFrame(end);
  assert.equal(header.flags, FrameFlags.END_OF_STREAM);
  assert.equal(header.codec, 1);
  assert.equal(payload.length, 0);
  assert.equal(framer.flushEndOfStream(), null);
  assert.deepEqual(framer.pushVideoChunk(bytes(idr)), []);
  assert.deepEqual(framer.pushAudioChunk(audio), []);
});

test("deltas stay dropped after backpressure clears until a keyframe, which carries DISCONTINUITY", () => {
  let overloaded = false;
  const framer = new MediaStreamFramer({
    streamId: 7, videoCodec: "h264", shouldDropNonKeyframe: () => overloaded,
  });
  assert.equal(framer.pushVideoChunk(bytes(sps, pps, idr)).length, 2);
  assert.equal(framer.pushVideoChunk(bytes(delta)).length, 1);

  overloaded = true;
  assert.deepEqual(framer.pushVideoChunk(bytes(delta)), []);
  overloaded = false;
  // Backpressure has cleared, but the decoder reference chain is already broken.
  assert.deepEqual(framer.pushVideoChunk(bytes(delta)), []);
  assert.deepEqual(framer.pushVideoChunk(bytes(delta)), []);

  const recovery = framer.pushVideoChunk(bytes(idr)).map(decodeFrame);
  assert.deepEqual(recovery.map(({ header }) => header.flags), [
    FrameFlags.KEYFRAME | FrameFlags.DISCONTINUITY,
  ]);
  const resumed = framer.pushVideoChunk(bytes(delta)).map(decodeFrame);
  assert.deepEqual(resumed.map(({ header }) => header.flags), [FrameFlags.NONE]);
});

test("recovery video PTS includes the time of dropped access units", () => {
  let overloaded = false;
  const framer = new MediaStreamFramer({
    streamId: 7, videoCodec: "h264", fps: 25, shouldDropNonKeyframe: () => overloaded,
  });
  const first = framer.pushVideoChunk(bytes(sps, pps, idr)).map(decodeFrame).at(-1);
  assert.ok(first);
  overloaded = true;
  assert.deepEqual(framer.pushVideoChunk(bytes(delta)), []);
  assert.deepEqual(framer.pushVideoChunk(bytes(delta)), []);
  overloaded = false;
  framer.pushAudioChunk(audio, first.header.ptsUs + 10_000n);
  assert.deepEqual(framer.pushVideoChunk(bytes(delta)), []);
  assert.deepEqual(framer.pushVideoChunk(bytes(delta)), []);

  const recovery = framer.pushVideoChunk(bytes(idr)).map(decodeFrame);
  assert.deepEqual(recovery.map(({ header }) => [header.flags, header.ptsUs]), [
    [FrameFlags.KEYFRAME | FrameFlags.DISCONTINUITY, first.header.ptsUs + 200_000n],
  ]);
});

test("EOS honors an explicit codec and follows the last media PTS", () => {
  const framer = new MediaStreamFramer({ streamId: 7, videoCodec: "h265" });
  framer.pushAudioChunk(audio, 0x0102030405060708n);
  const encoded = framer.flushEndOfStream(3);
  assert.ok(encoded);
  assert.deepEqual(decodeFrame(encoded).header, {
    version: 1, codec: 3, flags: FrameFlags.END_OF_STREAM, streamId: 7,
    payloadLen: 0, ptsUs: 0x0102030405060709n,
  });
  assert.equal(framer.flushEndOfStream(2), null);
});

test("video frames without valid FPS metadata advance by elapsed arrival time", async () => {
  const withoutFps = new MediaStreamFramer({ streamId: 7, videoCodec: "h264" });
  const keyframe = withoutFps.pushVideoChunk(bytes(sps, pps, idr)).map(decodeFrame).at(-1);
  assert.ok(keyframe);
  await delay(40);
  const [deltaFrame] = withoutFps.pushVideoChunk(bytes(delta)).map(decodeFrame);
  assert.ok(deltaFrame);
  assert.ok(
    deltaFrame.header.ptsUs - keyframe.header.ptsUs >= 25_000n,
    `expected >= 25_000 us gap, got ${deltaFrame.header.ptsUs - keyframe.header.ptsUs}`,
  );

  const invalidFps = new MediaStreamFramer({ streamId: 8, videoCodec: "h264", fps: 0 });
  const [firstAudio] = invalidFps.pushAudioChunk(audio).map(decodeFrame);
  assert.ok(firstAudio);
  await delay(40);
  const [firstVideo] = invalidFps.pushVideoChunk(bytes(idr)).map(decodeFrame);
  assert.ok(firstVideo);
  assert.ok(
    firstVideo.header.ptsUs - firstAudio.header.ptsUs >= 25_000n,
    `expected >= 25_000 us gap after audio origin, got ${firstVideo.header.ptsUs - firstAudio.header.ptsUs}`,
  );
  await delay(40);
  const [secondVideo] = invalidFps.pushVideoChunk(bytes(delta)).map(decodeFrame);
  assert.ok(secondVideo);
  assert.ok(
    secondVideo.header.ptsUs - firstVideo.header.ptsUs >= 25_000n,
    `expected >= 25_000 us gap between video chunks, got ${secondVideo.header.ptsUs - firstVideo.header.ptsUs}`,
  );
});
