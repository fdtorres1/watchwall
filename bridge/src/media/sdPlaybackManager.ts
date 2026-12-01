import { createHash, randomUUID } from "node:crypto";
import type { AdapterSdRecording, EufyClientAdapter } from "../eufy/adapter.js";
import type { CameraRegistry } from "../eufy/cameraRegistry.js";
import type {
  BridgeCameraDescriptor, SdPlaybackSession, SdPlaybackStartRequest, SdRecording,
  SdRecordingListRequest, SdRecordingListResponse,
} from "../protocol/types.js";
import type { Logger } from "../util/logger.js";
import { AdapterStreamSessions, BridgeOperationError, requireCamera } from "./p2pStreamManager.js";

export interface SdPlaybackManagerOptions {
  adapter: EufyClientAdapter;
  registry: CameraRegistry;
  getCamera: (cameraId: string) => BridgeCameraDescriptor | undefined;
  logger: Logger;
  startTimeoutMs: number;
  shouldDropNonKeyframe?: () => boolean;
  onBinaryFrame: (frame: Uint8Array) => void;
  onPlaybackStopped: (event: { camera_id: string; session_id: string; stream_id: number; reason?: string }) => void;
}

type CachedRecording = Pick<AdapterSdRecording, "recordingId" | "storagePath" | "cipherId">;

const MAX_CACHED_RECORDINGS = 4096;

export class SdPlaybackManager {
  private readonly streams: AdapterStreamSessions;
  private readonly recordings = new Map<string, CachedRecording>();
  private disposed = false;

  constructor(private readonly options: SdPlaybackManagerOptions) {
    this.streams = new AdapterStreamSessions(options, true, options.startTimeoutMs);
  }

  async listRecordings(request: SdRecordingListRequest): Promise<SdRecordingListResponse> {
    const { camera_id: cameraId, from_ms: fromMs, to_ms: toMs, limit } = request;
    const { serial } = requireCamera(this.options, cameraId, "sd_playback");
    this.checkAvailable();
    let recordings: AdapterSdRecording[];
    try {
      recordings = await this.options.adapter.listSdRecordings(serial, { fromMs, toMs, limit });
    } catch {
      throw new BridgeOperationError({ code: "upstream_error", message: "Could not list SD recordings" });
    }
    this.checkAvailable();

    const matches = recordings
      .filter((recording) => recording.serial === serial
        && (fromMs === undefined || recording.endTimeMs >= fromMs)
        && (toMs === undefined || recording.startTimeMs <= toMs))
      .sort((a, b) => b.startTimeMs - a.startTimeMs);
    const selected = limit === undefined ? matches : matches.slice(0, limit);

    return {
      camera_id: cameraId,
      recordings: selected.map((recording): SdRecording => {
        const { recordingId, storagePath, cipherId, thumbnailUrl, triggerKind, sizeBytes } = recording;
        // Some firmware embeds the serial in a path or identifier. Cache the
        // original playback parameters and give the hub only safe values.
        const containsSerial = (value: string) => value.toLowerCase().includes(serial.toLowerCase());
        const publicId = containsSerial(recordingId)
          ? `rec-${createHash("sha256").update(recordingId).digest("hex")}`
          : recordingId;
        const key = `${cameraId}:${publicId}`;
        this.recordings.delete(key);
        this.recordings.set(key, { recordingId, storagePath, cipherId });
        if (this.recordings.size > MAX_CACHED_RECORDINGS) {
          const oldest = this.recordings.keys().next();
          if (!oldest.done) this.recordings.delete(oldest.value);
        }
        return {
          camera_id: cameraId,
          recording_id: publicId,
          start_time_ms: recording.startTimeMs,
          end_time_ms: recording.endTimeMs,
          duration_ms: recording.durationMs,
          ...(triggerKind !== undefined && { trigger_kind: triggerKind }),
          ...(sizeBytes !== undefined && { size_bytes: sizeBytes }),
          ...(thumbnailUrl !== undefined && !containsSerial(thumbnailUrl) && { thumbnail_url: thumbnailUrl }),
          ...(storagePath !== undefined && !containsSerial(storagePath) && { storage_path: storagePath }),
        };
      }),
    };
  }

  async startPlayback(streamId: number, request: SdPlaybackStartRequest): Promise<SdPlaybackSession> {
    const { camera_id: cameraId, recording_id: recordingId } = request;
    const { serial } = requireCamera(this.options, cameraId, "sd_playback");
    const cached = this.recordings.get(`${cameraId}:${recordingId}`);
    const sessionId = `sd-${randomUUID()}`;
    await this.streams.start({
      cameraId, serial, streamId, sessionId,
      startUpstream: () => this.options.adapter.startSdPlayback(serial, {
        recordingId: cached?.recordingId ?? recordingId,
        storagePath: request.storage_path ?? cached?.storagePath,
        cipherId: cached?.cipherId,
        startOffsetMs: request.start_offset_ms,
      }),
      onStopped: (reason) => this.options.onPlaybackStopped({
        camera_id: cameraId, session_id: sessionId, stream_id: streamId, reason,
      }),
    });
    return {
      session_id: sessionId, camera_id: cameraId, recording_id: recordingId,
      stream_id: streamId, started_at_ms: Date.now(),
    };
  }

  stopPlayback(cameraId: string, sessionId: string, streamId: number, reason = "requested"): Promise<boolean> {
    return this.streams.stop(cameraId, streamId, reason, sessionId);
  }

  stopAll(reason = "shutdown"): Promise<void> {
    return this.streams.stopAll(reason);
  }

  dispose(): void {
    this.disposed = true;
    this.recordings.clear();
    this.streams.dispose();
  }

  private checkAvailable(): void {
    if (this.disposed) {
      throw new BridgeOperationError({ code: "internal", message: "SD playback manager is disposed" });
    }
  }
}
