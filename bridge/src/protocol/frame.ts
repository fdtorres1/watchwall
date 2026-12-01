import type { MediaCodecName } from "./types.js";

export const BINARY_PROTOCOL_VERSION = 1;
export const FRAME_MAGIC_0 = 0x57;
export const FRAME_MAGIC_1 = 0x57;
export const FRAME_HEADER_LEN = 24;
export const MAX_FRAME_PAYLOAD_BYTES = 16 * 1024 * 1024;

export type Codec = 1 | 2 | 3;

const codecs = { h264: 1, h265: 2, aac: 3 } as const;
const codecNames = { 1: "h264", 2: "h265", 3: "aac" } as const;

export function codecNameToWire(codec: MediaCodecName): Codec {
  return codecs[codec];
}

export function wireToCodecName(codec: Codec): MediaCodecName {
  return codecNames[codec];
}

export const FrameFlags = {
  NONE: 0,
  KEYFRAME: 0x0001,
  PARAM_SET: 0x0002,
  END_OF_STREAM: 0x0004,
  DISCONTINUITY: 0x0008,
  ALL_KNOWN: 0x000f,
} as const;

export interface MediaFrameHeader {
  version: number;
  codec: Codec;
  flags: number;
  streamId: number;
  payloadLen: number;
  ptsUs: bigint;
}

export type FrameDecodeErrorCode =
  | "truncated_header"
  | "invalid_magic"
  | "unsupported_version"
  | "unknown_codec"
  | "unknown_flags"
  | "non_zero_reserved"
  | "payload_too_large"
  | "truncated_payload"
  | "trailing_bytes";

export class FrameDecodeError extends Error {
  constructor(readonly code: FrameDecodeErrorCode) {
    super(`Invalid media frame (${code})`);
    this.name = "FrameDecodeError";
  }
}

function isCodec(value: number): value is Codec {
  return value === 1 || value === 2 || value === 3;
}

const EMPTY_PAYLOAD = new Uint8Array();

export function encodeFrame(
  header: Omit<MediaFrameHeader, "version" | "payloadLen">,
  payload: Uint8Array,
): Uint8Array {
  const { codec, flags, streamId, ptsUs } = header;
  if (payload.length > MAX_FRAME_PAYLOAD_BYTES) throw new RangeError("Media payload is too large");
  if (!isCodec(codec)) throw new RangeError("Unknown media codec");
  if (!Number.isInteger(flags) || flags < 0 || flags > FrameFlags.ALL_KNOWN) {
    throw new RangeError("Unknown media frame flags");
  }
  if (!Number.isInteger(streamId) || streamId < 0 || streamId > 0xffffffff) {
    throw new RangeError("Media stream ID must be a uint32");
  }
  if (typeof ptsUs !== "bigint" || ptsUs < 0n || ptsUs > 0xffffffffffffffffn) {
    throw new RangeError("Media timestamp must be a uint64 bigint");
  }

  const out = new Uint8Array(FRAME_HEADER_LEN + payload.length);
  const view = new DataView(out.buffer);
  out[0] = FRAME_MAGIC_0;
  out[1] = FRAME_MAGIC_1;
  out[2] = BINARY_PROTOCOL_VERSION;
  out[3] = codec;
  view.setUint16(4, flags, false);
  view.setUint16(6, 0, false);
  view.setUint32(8, streamId, false);
  view.setUint32(12, payload.length, false);
  view.setBigUint64(16, ptsUs, false);
  out.set(payload, FRAME_HEADER_LEN);
  return out;
}

export function encodeEndOfStreamFrame(streamId: number, codec: Codec, ptsUs: bigint): Uint8Array {
  return encodeFrame({ streamId, codec, ptsUs, flags: FrameFlags.END_OF_STREAM }, EMPTY_PAYLOAD);
}

export function decodeFrame(buf: Uint8Array): { header: MediaFrameHeader; payload: Uint8Array } {
  if (buf.length < FRAME_HEADER_LEN) throw new FrameDecodeError("truncated_header");
  const view = new DataView(buf.buffer, buf.byteOffset, buf.byteLength);
  if (buf[0] !== FRAME_MAGIC_0 || buf[1] !== FRAME_MAGIC_1) throw new FrameDecodeError("invalid_magic");
  if (buf[2] !== BINARY_PROTOCOL_VERSION) throw new FrameDecodeError("unsupported_version");
  const codec = view.getUint8(3);
  if (!isCodec(codec)) throw new FrameDecodeError("unknown_codec");
  const flags = view.getUint16(4, false);
  if ((flags & ~FrameFlags.ALL_KNOWN) !== 0) throw new FrameDecodeError("unknown_flags");
  if (view.getUint16(6, false) !== 0) throw new FrameDecodeError("non_zero_reserved");

  const streamId = view.getUint32(8, false);
  const payloadLen = view.getUint32(12, false);
  if (payloadLen > MAX_FRAME_PAYLOAD_BYTES) throw new FrameDecodeError("payload_too_large");
  // The validated payload bound guarantees exact addition within the safe integer range.
  const total = FRAME_HEADER_LEN + payloadLen;
  if (buf.length < total) throw new FrameDecodeError("truncated_payload");
  if (buf.length > total) throw new FrameDecodeError("trailing_bytes");
  return {
    header: {
      version: BINARY_PROTOCOL_VERSION, codec, flags, streamId, payloadLen,
      ptsUs: view.getBigUint64(16, false),
    },
    payload: buf.subarray(FRAME_HEADER_LEN, total),
  };
}
