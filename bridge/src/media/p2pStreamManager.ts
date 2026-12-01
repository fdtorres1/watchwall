import type { Readable } from "node:stream";
import type { AdapterLiveStream, AdapterStreamMetadata, EufyClientAdapter } from "../eufy/adapter.js";
import type { CameraRegistry } from "../eufy/cameraRegistry.js";
import { codecNameToWire, encodeEndOfStreamFrame } from "../protocol/frame.js";
import type {
  BridgeCameraDescriptor, BridgeError, CameraCapability, MediaCodecName, StreamProfile,
} from "../protocol/types.js";
import type { Logger } from "../util/logger.js";
import { MediaStreamFramer } from "./streamFramer.js";

function ignoreStreamError(): void {}

function detachUpstreamStream(
  stream: Readable | undefined,
  closeEmitted: boolean,
  cleanupListeners?: () => void,
): void {
  if (!stream) return;
  if (!closeEmitted) {
    // Keep a defensive error listener until "close" emits so a concurrent or
    // queued error on the paired stream cannot become an uncaught exception.
    const cleanup = (): void => {
      stream.off("error", ignoreStreamError);
      stream.off("close", cleanup);
    };
    stream.on("error", ignoreStreamError);
    stream.once("close", cleanup);
    // destroy(err) sets stream.closed = true synchronously before nextTick emits
    // "error"/"close". Scheduling an unref'd setImmediate cleanup handles both
    // queued nextTick errors (nextTick runs before setImmediate) and streams
    // whose "close" already fired in an earlier turn (avoiding leaked listeners).
    if (stream.closed) {
      setImmediate(cleanup).unref();
    }
  }
  cleanupListeners?.();
  stream.pause();
  if (!stream.destroyed) {
    stream.destroy();
  }
}

export class BridgeOperationError extends Error {
  constructor(readonly bridgeError: BridgeError) {
    super(bridgeError.message);
    this.name = "BridgeOperationError";
  }
}

interface CameraOptions {
  registry: CameraRegistry;
  getCamera: (cameraId: string) => BridgeCameraDescriptor | undefined;
}

export function requireCamera(options: CameraOptions, cameraId: string, capability: CameraCapability) {
  const camera = options.getCamera(cameraId);
  const serial = options.registry.getSerial(cameraId);
  if (!camera || !serial) {
    throw new BridgeOperationError({ code: "camera_not_found", message: "Camera not found" });
  }
  if (!camera.capabilities?.includes(capability)) {
    throw new BridgeOperationError({ code: "unsupported_operation", message: "Camera lacks the requested capability" });
  }
  return { camera, serial };
}

interface StreamOptions {
  adapter: EufyClientAdapter;
  logger: Logger;
  shouldDropNonKeyframe?: () => boolean;
  onBinaryFrame: (frame: Uint8Array) => void;
}

interface StreamRequest {
  cameraId: string;
  serial: string;
  streamId: number;
  sessionId?: string;
  idleTimeoutMs?: number;
  startUpstream: () => Promise<void>;
  onStopped: (reason: string) => void;
}

interface ManagedStream {
  request: StreamRequest;
  state: "pending" | "active" | "stopping";
  onStarted: (stream: AdapterLiveStream) => void;
  stop: (reason: string, stopUpstream?: boolean) => Promise<boolean>;
}

// Both adapter stream kinds use the same media framing and cancellation lifecycle.
export class AdapterStreamSessions {
  private readonly streams = new Map<string, ManagedStream>();
  private disposed = false;

  constructor(
    private readonly options: StreamOptions,
    private readonly playback: boolean,
    private readonly startTimeoutMs: number,
  ) {
    options.adapter.on(this.startedEvent, this.onStarted);
    options.adapter.on(this.stoppedEvent, this.onStopped);
  }

  private get startedEvent() {
    return this.playback ? "sdPlaybackStarted" : "livestreamStarted";
  }

  private get stoppedEvent() {
    return this.playback ? "sdPlaybackStopped" : "livestreamStopped";
  }

  private readonly onStarted = (serial: string, stream: AdapterLiveStream): void => {
    const entry = this.streams.get(serial);
    if (entry) entry.onStarted(stream);
    else this.stopOrphan(serial, stream);
  };

  private stopOrphan(serial: string, stream: AdapterLiveStream): void {
    detachUpstreamStream(stream.videoStream, false);
    detachUpstreamStream(stream.audioStream, false);
    void this.stopUpstream(serial);
  }

  private async stopUpstream(serial: string): Promise<void> {
    try {
      if (this.playback) await this.options.adapter.stopSdPlayback(serial);
      else await this.options.adapter.stopLivestream(serial);
    } catch {
      this.options.logger.warn("Could not stop upstream stream");
    }
  }

  private readonly onStopped = (serial: string, reason?: string): void => {
    // Upstream reasons are untrusted text. Only forward the adapter's known reason.
    void this.streams.get(serial)?.stop(reason === "station_closed" ? reason : "upstream_stopped", false);
  };

  async start(request: StreamRequest): Promise<AdapterStreamMetadata> {
    const { cameraId, serial, streamId } = request;
    if (this.disposed) {
      throw new BridgeOperationError({ code: "internal", message: "Stream manager is disposed" });
    }
    if (!Number.isInteger(streamId) || streamId < 0 || streamId > 0xffffffff) {
      throw new BridgeOperationError({ code: "unsupported_operation", message: "Stream ID must be a uint32" });
    }
    if (this.hasCamera(cameraId) || this.streams.has(serial)
      || [...this.streams.values()].some(({ request }) => request.streamId === streamId)) {
      throw new BridgeOperationError({ code: "stream_busy", message: "Camera or stream ID is in use" });
    }

    return new Promise((resolve, reject) => {
      let upstream: AdapterLiveStream | undefined;
      let framer: MediaStreamFramer | undefined;
      let commandCompleted = false;
      let commandSettled = false;
      let stopSettled = false;
      let startTimer: NodeJS.Timeout;
      let idleTimer: NodeJS.Timeout | undefined;
      let resumeTask: NodeJS.Immediate | undefined;
      let videoCloseEmitted = false;
      let audioCloseEmitted = false;

      const releaseReservation = (): void => {
        // Stopping by serial can affect a new stream until the old start command settles.
        if (commandSettled && stopSettled) this.streams.delete(serial);
      };

      const finish = async (reason: string, stopUpstream: boolean, error?: BridgeOperationError): Promise<boolean> => {
        if (entry.state === "stopping") return false;
        const wasPending = entry.state === "pending";
        entry.state = "stopping";
        clearTimeout(startTimer);
        clearTimeout(idleTimer);
        if (resumeTask) clearImmediate(resumeTask);
        detachUpstreamStream(upstream?.videoStream, videoCloseEmitted, () => {
          upstream?.videoStream.off("data", onVideo).off("end", onEnd).off("close", onVideoClose).off("error", onError);
        });
        detachUpstreamStream(upstream?.audioStream, audioCloseEmitted, () => {
          upstream?.audioStream?.off("data", onAudio).off("close", onAudioClose).off("error", onError);
        });
        if (wasPending) {
          reject(error ?? new BridgeOperationError({
            code: "upstream_error", message: "Stream stopped before it started", retryable: true,
          }));
        }
        if (!error || !wasPending) {
          try {
            const codec = codecNameToWire(upstream?.metadata.videoCodec ?? "h264");
            const end = framer ? framer.flushEndOfStream() : encodeEndOfStreamFrame(streamId, codec, 0n);
            if (end) this.options.onBinaryFrame(end);
          } catch {
            this.options.logger.warn("Could not deliver end-of-stream frame", { cameraId, streamId });
          }
          try {
            request.onStopped(reason);
          } catch {
            this.options.logger.warn("Could not deliver stream stop event", { cameraId, streamId });
          }
        }
        if (stopUpstream) await this.stopUpstream(serial);
        stopSettled = true;
        releaseReservation();
        return true;
      };

      const onEnd = (): void => {
        void finish("stream_ended", true);
      };
      const onVideoClose = (): void => {
        videoCloseEmitted = true;
        onEnd();
      };
      const onAudioClose = (): void => {
        audioCloseEmitted = true;
      };
      const onError = (): void => {
        void finish("stream_error", true);
      };
      const onData = (chunk: Uint8Array, audio: boolean): void => {
        if (entry.state !== "active" || !framer) return;
        try {
          const frames = audio ? framer.pushAudioChunk(chunk) : framer.pushVideoChunk(chunk);
          for (const frame of frames) {
            if (entry.state !== "active") break;
            this.options.onBinaryFrame(frame);
          }
        } catch {
          onError();
        }
      };
      const onVideo = (chunk: Uint8Array): void => onData(chunk, false);
      const onAudio = (chunk: Uint8Array): void => onData(chunk, true);

      const activate = (): void => {
        if (entry.state !== "pending" || !upstream || !commandCompleted) return;
        const { videoStream, audioStream, metadata } = upstream;
        framer = new MediaStreamFramer({
          streamId,
          videoCodec: metadata.videoCodec,
          fps: metadata.videoFps,
          initialDiscontinuity: this.playback,
          shouldDropNonKeyframe: this.options.shouldDropNonKeyframe,
        });
        entry.state = "active";
        clearTimeout(startTimer);
        videoStream.on("data", onVideo);
        audioStream?.on("data", onAudio);
        if (request.idleTimeoutMs) {
          const deadline = performance.now() + request.idleTimeoutMs;
          const checkIdle = (): void => {
            const remaining = deadline - performance.now();
            if (remaining <= 0) void finish("idle_timeout", true);
            else idleTimer = setTimeout(checkIdle, Math.min(remaining, 0x7fffffff));
          };
          checkIdle();
        }
        // Buffered data can flow on nextTick. Resume after the IPC start reply.
        resumeTask = setImmediate(() => {
          videoStream.resume();
          audioStream?.resume();
        });
        resolve(metadata);
      };

      const entry: ManagedStream = {
        request,
        state: "pending",
        stop: (reason, stopUpstream = true) => finish(reason, stopUpstream),
        onStarted: (stream) => {
          if (entry.state !== "pending" || upstream) {
            this.stopOrphan(serial, stream);
            return;
          }
          upstream = stream;
          const { videoStream, audioStream } = stream;
          videoStream.pause().on("end", onEnd).once("close", onVideoClose).on("error", onError);
          audioStream?.pause().once("close", onAudioClose).on("error", onError);
          if (videoStream.destroyed || videoStream.readableEnded || audioStream?.errored) onEnd();
          else activate();
        },
      };
      this.streams.set(serial, entry);
      startTimer = setTimeout(() => {
        void finish("start_timeout", true, new BridgeOperationError({
          code: "timeout", message: "Timed out waiting for the stream to start", retryable: true,
        }));
      }, this.startTimeoutMs);
      void (async () => {
        try {
          await request.startUpstream();
          if (entry.state === "stopping") await this.stopUpstream(serial);
          else {
            commandCompleted = true;
            activate();
          }
        } catch {
          void finish("start_failed", upstream !== undefined, new BridgeOperationError({
            code: "upstream_error", message: "Could not start the upstream stream",
          }));
        } finally {
          commandSettled = true;
          releaseReservation();
        }
      })();
    });
  }

  hasCamera(cameraId: string): boolean {
    return [...this.streams.values()].some(({ request }) => request.cameraId === cameraId);
  }

  async stop(cameraId: string, streamId: number, reason: string, sessionId?: string): Promise<boolean> {
    const entry = [...this.streams.values()].find(({ request }) =>
      request.cameraId === cameraId && request.streamId === streamId && request.sessionId === sessionId);
    return entry ? entry.stop(reason) : false;
  }

  async stopAll(reason: string): Promise<void> {
    await Promise.all([...this.streams.values()].map((entry) => entry.stop(reason)));
  }

  getActiveStreamIds(): number[] {
    return [...this.streams.values()].filter((entry) => entry.state === "active").map(({ request }) => request.streamId);
  }

  dispose(): void {
    this.disposed = true;
    this.options.adapter.off(this.startedEvent, this.onStarted);
    this.options.adapter.off(this.stoppedEvent, this.onStopped);
    void this.stopAll("shutdown");
  }
}

export interface P2pStreamManagerOptions extends StreamOptions, CameraOptions {
  defaultBatteryIdleTimeoutSecs: number;
  wakeTimeoutMs: number;
  onStreamStopped: (event: { camera_id: string; stream_id: number; reason?: string }) => void;
  prewarmCooldownMs?: number;
}

export class P2pStreamManager {
  private readonly streams: AdapterStreamSessions;
  private readonly prewarmTimes = new Map<string, number>();
  private disposed = false;

  constructor(private readonly options: P2pStreamManagerOptions) {
    this.streams = new AdapterStreamSessions(options, false, options.wakeTimeoutMs);
  }

  async startStream(params: {
    cameraId: string; streamId: number; profile: StreamProfile; idleTimeoutSecs?: number;
  }): Promise<{
    camera_id: string; stream_id: number; profile: StreamProfile; video_codec?: MediaCodecName; audio_codec?: MediaCodecName;
  }> {
    const { cameraId, streamId, profile, idleTimeoutSecs } = params;
    const { camera, serial } = requireCamera(this.options, cameraId, "p2p");
    if (profile !== "p2p" && profile !== "p2p_hd") {
      throw new BridgeOperationError({ code: "unsupported_operation", message: "Unsupported livestream profile" });
    }
    let idleSecs = 0;
    if (idleTimeoutSecs !== undefined && idleTimeoutSecs > 0) {
      idleSecs = idleTimeoutSecs;
    } else if (camera.power_mode === "battery_solar" && idleTimeoutSecs !== 0) {
      idleSecs = this.options.defaultBatteryIdleTimeoutSecs;
    }
    const metadata = await this.streams.start({
      cameraId, serial, streamId,
      idleTimeoutMs: idleSecs > 0 ? idleSecs * 1000 : undefined,
      startUpstream: () => this.options.adapter.startLivestream(serial, { highDef: profile === "p2p_hd" }),
      onStopped: (reason) => this.options.onStreamStopped({ camera_id: cameraId, stream_id: streamId, reason }),
    });
    return {
      camera_id: cameraId, stream_id: streamId, profile, video_codec: metadata.videoCodec,
      ...(metadata.audioCodec && { audio_codec: metadata.audioCodec }),
    };
  }

  stopStream(cameraId: string, streamId: number, reason = "requested"): Promise<boolean> {
    return this.streams.stop(cameraId, streamId, reason);
  }

  stopAll(reason = "shutdown"): Promise<void> {
    return this.streams.stopAll(reason);
  }

  async prewarmOnMotion(cameraId: string): Promise<void> {
    const { adapter, registry, getCamera, prewarmCooldownMs = 15_000 } = this.options;
    if (this.disposed || !adapter.prewarmConnection || this.streams.hasCamera(cameraId)) return;
    const serial = registry.getSerial(cameraId);
    if (!serial || getCamera(cameraId)?.power_mode !== "battery_solar") return;
    const now = Date.now();
    const lastPrewarm = this.prewarmTimes.get(cameraId);
    if (lastPrewarm !== undefined && now - lastPrewarm < prewarmCooldownMs) return;
    this.prewarmTimes.set(cameraId, now);
    try {
      await adapter.prewarmConnection(serial);
    } catch {
      this.options.logger.debug("Could not prewarm camera", { cameraId });
    }
  }

  getActiveStreamIds(): number[] {
    return this.streams.getActiveStreamIds();
  }

  dispose(): void {
    this.disposed = true;
    this.prewarmTimes.clear();
    this.streams.dispose();
  }
}
