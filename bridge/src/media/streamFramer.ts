import {
  codecNameToWire,
  encodeEndOfStreamFrame,
  encodeFrame,
  FrameFlags,
  MAX_FRAME_PAYLOAD_BYTES,
  type Codec,
} from "../protocol/frame.js";

export interface MediaStreamFramerOptions {
  streamId: number;
  videoCodec: "h264" | "h265";
  fps?: number;
  initialDiscontinuity?: boolean;
  shouldDropNonKeyframe?: () => boolean;
}

interface StartCode {
  start: number;
  header: number;
}

function findStartCode(bytes: Uint8Array, from: number): StartCode | undefined {
  let zeros = 0;
  for (let i = from; i < bytes.length; i++) {
    const byte = bytes[i];
    if (byte === 0) {
      zeros++;
      continue;
    }
    if (byte === 1 && zeros >= 2) {
      return { start: i - Math.min(zeros, 3), header: i + 1 };
    }
    zeros = 0;
  }
}

function trailingZeros(bytes: Uint8Array): Uint8Array {
  let start = bytes.length;
  while (start > 0 && bytes.length - start < 3 && bytes[start - 1] === 0) start--;
  return new Uint8Array(bytes.length - start);
}

interface ParameterSet {
  unit: Uint8Array;
  headerOffset: number;
}

export class MediaStreamFramer {
  private readonly videoCodec: 1 | 2;
  private readonly parameterSets = new Map<number, ParameterSet>();
  private readonly clockOriginNs = process.hrtime.bigint();
  private readonly frameDurationUs: bigint | undefined;
  private readonly fragments: Uint8Array[] = [];
  private fragmentLength = 0;
  private fragmentPtsUs: bigint | undefined;
  private splitPrefix: Uint8Array = new Uint8Array();
  private lastPtsUs = -1n;
  private lastSourceVideoPtsUs: bigint | undefined;
  private discontinuityPending: boolean;
  private droppedDuringBackpressure = false;
  private ended = false;

  constructor(private readonly options: MediaStreamFramerOptions) {
    this.videoCodec = options.videoCodec === "h264" ? 1 : 2;
    this.discontinuityPending = options.initialDiscontinuity ?? false;
    const { fps } = options;
    if (fps !== undefined && Number.isFinite(fps) && fps > 0) {
      const duration = Math.round(1_000_000 / fps);
      if (Number.isSafeInteger(duration)) this.frameDurationUs = BigInt(Math.max(1, duration));
    }
  }

  /**
   * Pass a complete access unit or NAL sequence by default. For an arbitrarily split
   * access unit, pass false until the final chunk. Annex B delimiters identify NAL
   * starts, so the end of the last NAL needs a boundary from the caller.
   */
  pushVideoChunk(chunk: Uint8Array, ptsUs?: bigint, endOfAccessUnit = true): Uint8Array[] {
    if (this.ended) return [];
    if (chunk.length + this.fragmentLength > MAX_FRAME_PAYLOAD_BYTES) {
      throw new RangeError("Annex B access unit is too large");
    }
    if (!endOfAccessUnit) {
      if (chunk.length === 0) return [];
      this.fragments.push(Uint8Array.from(chunk));
      this.fragmentLength += chunk.length;
      this.fragmentPtsUs ??= ptsUs;
      return [];
    }

    if (this.fragments.length > 0) {
      chunk = Buffer.concat([...this.fragments, chunk]);
      ptsUs = this.fragmentPtsUs ?? ptsUs;
      this.clearFragments();
    }
    if (chunk.length === 0) return [];

    const start = findStartCode(chunk, 0);
    if (this.splitPrefix.length > 0 && (start?.start ?? chunk.length) > 0) {
      chunk = Buffer.concat([this.splitPrefix, chunk]);
    }
    this.splitPrefix = trailingZeros(chunk);
    return this.frameVideo(chunk, ptsUs);
  }

  pushAudioChunk(chunk: Uint8Array, ptsUs?: bigint): Uint8Array[] {
    if (this.ended || chunk.length === 0 || this.options.shouldDropNonKeyframe?.()) return [];
    const timestamp = this.nextPts(ptsUs ?? this.elapsedUs());
    const frame = encodeFrame({
      streamId: this.options.streamId,
      codec: codecNameToWire("aac"),
      flags: FrameFlags.NONE,
      ptsUs: timestamp,
    }, chunk);
    this.lastPtsUs = timestamp;
    return [frame];
  }

  flushEndOfStream(codec: Codec = this.videoCodec): Uint8Array | null {
    if (this.ended) return null;
    const frame = encodeEndOfStreamFrame(this.options.streamId, codec, this.nextPts(this.elapsedUs()));
    this.ended = true;
    this.clearFragments();
    this.parameterSets.clear();
    return frame;
  }

  private clearFragments(): void {
    this.fragments.length = 0;
    this.fragmentLength = 0;
    this.fragmentPtsUs = undefined;
  }

  private elapsedUs(): bigint {
    return (process.hrtime.bigint() - this.clockOriginNs) / 1000n;
  }

  private nextPts(candidate: bigint): bigint {
    return candidate > this.lastPtsUs ? candidate : this.lastPtsUs + 1n;
  }

  private emitVideo(payload: Uint8Array, flags: number, timestamp: bigint): Uint8Array {
    if (this.discontinuityPending) flags |= FrameFlags.DISCONTINUITY;
    const ptsUs = this.nextPts(timestamp);
    const frame = encodeFrame({ streamId: this.options.streamId, codec: this.videoCodec, flags, ptsUs }, payload);
    this.lastPtsUs = ptsUs;
    this.discontinuityPending = false;
    return frame;
  }

  private frameVideo(bytes: Uint8Array, ptsUs?: bigint): Uint8Array[] {
    const frames: Uint8Array[] = [];
    const units: Uint8Array[] = [];
    let keyframe = false;
    let parameterSetsChanged = false;
    const frameDurationUs = ptsUs === undefined ? this.frameDurationUs : undefined;
    let timestamp = ptsUs ?? (
      this.lastSourceVideoPtsUs !== undefined && frameDurationUs !== undefined
        ? this.lastSourceVideoPtsUs + frameDurationUs
        // Reserve PTS zero for parameters if the first estimated frame arrives immediately.
        : this.elapsedUs() + (frameDurationUs === undefined ? 0n : 1n)
    );

    const emitParameterSets = (): void => {
      if (!parameterSetsChanged) return;
      const sets = [...this.parameterSets.entries()]
        .sort(([left], [right]) => left - right)
        .map(([, { unit }]) => unit);
      // Place metadata before the next estimated access unit without consuming its PTS.
      const parameterPts = frameDurationUs === undefined ? timestamp : this.lastSourceVideoPtsUs ?? timestamp - 1n;
      frames.push(this.emitVideo(Buffer.concat(sets), FrameFlags.PARAM_SET, parameterPts));
      parameterSetsChanged = false;
    };

    const emitAccessUnit = (): void => {
      if (units.length === 0) return;
      this.lastSourceVideoPtsUs = timestamp;
      if (keyframe) {
        let flags: number = FrameFlags.KEYFRAME;
        if (this.droppedDuringBackpressure) {
          // Recovery keyframe after dropped deltas: tell the decoder about the gap.
          flags |= FrameFlags.DISCONTINUITY;
          this.droppedDuringBackpressure = false;
        }
        frames.push(this.emitVideo(Buffer.concat(units), flags, timestamp));
      } else if (this.droppedDuringBackpressure || this.options.shouldDropNonKeyframe?.()) {
        // Once a delta is dropped, every later delta references a missing frame, so
        // keep dropping until the next keyframe even if backpressure has cleared.
        this.droppedDuringBackpressure = true;
      } else {
        frames.push(this.emitVideo(Buffer.concat(units), FrameFlags.NONE, timestamp));
      }
      units.length = 0;
      keyframe = false;
      if (frameDurationUs !== undefined) timestamp += frameDurationUs;
    };

    let start = findStartCode(bytes, 0);
    while (start) {
      const header = bytes[start.header];
      const next = findStartCode(bytes, start.header);
      const end = next?.start ?? bytes.length;
      const headerSize = this.videoCodec === 1 ? 1 : 2;
      if (header !== undefined && end - start.header >= headerSize) {
        const unit = bytes.subarray(start.start, end);
        const type = this.videoCodec === 1 ? header & 0x1f : (header >> 1) & 0x3f;
        if (this.videoCodec === 1 ? type === 7 || type === 8 : type >= 32 && type <= 34) {
          emitAccessUnit();
          const cached = this.parameterSets.get(type);
          const nal = bytes.subarray(start.header, end);
          if (!cached || Buffer.compare(nal, cached.unit.subarray(cached.headerOffset)) !== 0) {
            this.parameterSets.set(type, {
              unit: Uint8Array.from(unit),
              headerOffset: start.header - start.start,
            });
            parameterSetsChanged = true;
          }
        } else {
          emitParameterSets();
          keyframe ||= this.videoCodec === 1 ? type === 5 : type >= 16 && type <= 21;
          units.push(unit);
        }
      } else if (!next) {
        // Preserve a trailing delimiter or partial H.265 header for the next chunk.
        this.splitPrefix = Uint8Array.from(bytes.subarray(start.start));
      }
      start = next;
    }
    emitParameterSets();
    emitAccessUnit();
    return frames;
  }
}
