export const PROTOCOL_VERSION = 1;
export const DEFAULT_BRIDGE_IPC_HOST = "127.0.0.1";
export const DEFAULT_BRIDGE_IPC_PORT = 8792;
export const DEFAULT_BRIDGE_IPC_PATH = "/ipc";

const streamProfiles = ["rtsp", "p2p", "p2p_hd", "sd_playback"] as const;
const ptzDirections = ["up", "down", "left", "right"] as const;
const chargingStatuses = ["not_charging", "charging", "solar_charging", "full", "unknown"] as const;
const eventKinds = [
  "motion", "person", "pet", "vehicle", "ring", "sound", "crying",
  "camera_offline", "camera_online", "battery_low", "unknown",
] as const;
const twoFactorMethods = ["email", "sms", "authenticator_app", "unknown"] as const;
const bridgeErrorCodes = [
  "not_authenticated", "challenge_required", "camera_not_found", "unsupported_operation",
  "stream_busy", "timeout", "upstream_error", "internal", "unknown",
] as const;

export type CameraId = string;
export type PowerMode = "wired" | "battery_solar";
export type CameraCapability = "rtsp" | "p2p" | "ptz" | "talkback" | "sd_playback";
export type StreamProfile = (typeof streamProfiles)[number];
export type StreamState = "idle" | "waking" | "connecting" | "live" | "reconnecting" | "offline";
export type MediaCodecName = "h264" | "h265" | "aac";
export type ChargingStatus = (typeof chargingStatuses)[number];
export type PtzDirection = (typeof ptzDirections)[number];
export type EventKind = (typeof eventKinds)[number];
export type TwoFactorMethod = (typeof twoFactorMethods)[number];
export type BridgeErrorCode = (typeof bridgeErrorCodes)[number];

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
  viewer_count?: number;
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
  capabilities?: CameraCapability[];
  preferred_profile: StreamProfile;
  stream: StreamTelemetry;
  battery_solar?: BatterySolarTelemetry;
  last_snapshot_at_ms?: number;
  idle_sleep_timeout_secs?: number;
  enabled?: boolean;
}

export type PtzCommand =
  | { action: "step"; direction: PtzDirection; duration_ms?: number; speed?: number }
  | { action: "stop" }
  | { action: "preset"; preset_id: string }
  | { action: "sweep_360" }
  | { action: "calibrate" };

export interface PtzCommandResponse {
  camera_id: CameraId;
  accepted?: boolean;
  message?: string;
}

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
  acknowledged?: boolean;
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

export interface SdRecordingListRequest {
  camera_id: CameraId;
  from_ms?: number;
  to_ms?: number;
  limit?: number;
}

export interface SdRecordingListResponse {
  camera_id: CameraId;
  recordings?: SdRecording[];
}

export interface SdPlaybackStartRequest {
  camera_id: CameraId;
  recording_id: string;
  start_offset_ms?: number;
  storage_path?: string;
}

export interface SdPlaybackStopRequest {
  camera_id: CameraId;
  session_id: string;
}

export interface SdPlaybackSession {
  session_id: string;
  camera_id: CameraId;
  recording_id: string;
  stream_id: number;
  started_at_ms: number;
}

export interface CaptchaChallenge {
  challenge_id: string;
  image_base64: string;
  mime_type: string;
  expires_at_ms?: number;
}

export interface TwoFactorChallenge {
  challenge_id: string;
  method: TwoFactorMethod;
  destination_hint?: string;
  expires_at_ms?: number;
}

export type AuthState =
  | { state: "unconfigured" }
  | { state: "connecting" }
  | { state: "authenticated"; session_expires_at_ms?: number; authenticated_at_ms?: number }
  | { state: "captcha_required"; challenge: CaptchaChallenge }
  | { state: "two_factor_required"; challenge: TwoFactorChallenge }
  | { state: "failed"; code: string; message: string; retryable?: boolean };

export interface AuthStatusResponse {
  auth: AuthState;
  bridge_connected?: boolean;
  updated_at_ms: number;
}

export type AuthChallengeSubmission =
  | { kind: "captcha"; challenge_id: string; answer: string }
  | { kind: "two_factor"; challenge_id: string; code: string };

export interface AuthChallengeResponse {
  accepted?: boolean;
  auth: AuthState;
  message?: string;
}

export interface BridgeError {
  code: BridgeErrorCode;
  message: string;
  retryable?: boolean;
}

export interface BridgeCameraDescriptor {
  id: CameraId;
  name: string;
  model?: string;
  power_mode: PowerMode;
  capabilities?: CameraCapability[];
  battery_solar?: BatterySolarTelemetry;
  online?: boolean;
}

export interface Envelope<M> {
  protocol_version?: number;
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

export function normalizeBridgeErrorCode(value: unknown): BridgeErrorCode {
  return bridgeErrorCodes.find((code) => code === value) ?? "unknown";
}

export function normalizeEventKind(value: unknown): EventKind {
  return eventKinds.find((kind) => kind === value) ?? "unknown";
}

export function normalizeChargingStatus(value: unknown): ChargingStatus {
  return chargingStatuses.find((status) => status === value) ?? "unknown";
}

export function normalizeTwoFactorMethod(value: unknown): TwoFactorMethod {
  return twoFactorMethods.find((method) => method === value) ?? "unknown";
}

export type HubEnvelopeParseResult =
  | { ok: true; envelope: HubToBridgeEnvelope }
  | { ok: false; kind: "unsupported_version"; protocolVersion: unknown; requestId?: string; message: string }
  | { ok: false; kind: "invalid_message"; requestId?: string; message: string };

function isObject(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

function isUint(value: unknown, max = Number.MAX_SAFE_INTEGER): value is number {
  return typeof value === "number" && Number.isInteger(value) && value >= 0 && value <= max;
}

const UINT32_MAX = 0xffffffff;

function parseSubmission(value: unknown): AuthChallengeSubmission | undefined {
  if (!isObject(value) || typeof value.challenge_id !== "string") return;
  const { kind, challenge_id, answer, code } = value;
  if (kind === "captcha" && typeof answer === "string") return { kind, challenge_id, answer };
  if (kind === "two_factor" && typeof code === "string") return { kind, challenge_id, code };
}

function parsePtzCommand(value: unknown): PtzCommand | undefined {
  if (!isObject(value)) return;
  const { action, preset_id, duration_ms, speed } = value;
  switch (action) {
    case "stop":
    case "sweep_360":
    case "calibrate":
      return { action };
    case "preset":
      if (typeof preset_id === "string") return { action, preset_id };
      return;
    case "step": {
      const direction = ptzDirections.find((item) => item === value.direction);
      if (!direction || (duration_ms != null && !isUint(duration_ms, UINT32_MAX))
        || (speed != null && !isUint(speed, 0xff))) return;
      return {
        action, direction,
        ...(duration_ms != null && { duration_ms }),
        ...(speed != null && { speed }),
      };
    }
  }
}

function parseSdRecordingListRequest(value: unknown): SdRecordingListRequest | undefined {
  if (!isObject(value) || typeof value.camera_id !== "string") return;
  const { camera_id, from_ms, to_ms, limit } = value;
  if ((from_ms != null && !isUint(from_ms)) || (to_ms != null && !isUint(to_ms))
    || (limit != null && !isUint(limit, UINT32_MAX))) return;
  return {
    camera_id,
    ...(from_ms != null && { from_ms }),
    ...(to_ms != null && { to_ms }),
    ...(limit != null && { limit }),
  };
}

function parseSdPlaybackStartRequest(value: unknown): SdPlaybackStartRequest | undefined {
  if (!isObject(value)) return;
  const { camera_id, recording_id, start_offset_ms, storage_path } = value;
  if (typeof camera_id !== "string" || typeof recording_id !== "string"
    || (start_offset_ms != null && !isUint(start_offset_ms))
    || (storage_path != null && typeof storage_path !== "string")) return;
  return {
    camera_id, recording_id,
    ...(start_offset_ms != null && { start_offset_ms }),
    ...(storage_path != null && { storage_path }),
  };
}

function parseHubMessage(value: unknown): HubToBridgeMessage | undefined {
  if (!isObject(value)) return;
  const { type, timestamp_ms, camera_id, stream_id, session_id, idle_timeout_secs } = value;
  switch (type) {
    case "ping":
      if (isUint(timestamp_ms)) return { type, timestamp_ms };
      return;
    case "get_auth_status":
    case "list_cameras":
    case "shutdown":
      return { type };
    case "submit_auth_challenge": {
      const submission = parseSubmission(value.submission);
      if (submission) return { type, submission };
      return;
    }
    case "refresh_snapshot":
      if (typeof camera_id === "string") return { type, camera_id };
      return;
    case "start_p2p_stream": {
      const profile = streamProfiles.find((item) => item === value.profile);
      if (typeof camera_id !== "string" || !isUint(stream_id, UINT32_MAX) || !profile
        || (idle_timeout_secs != null && !isUint(idle_timeout_secs, UINT32_MAX))) return;
      return { type, camera_id, stream_id, profile, ...(idle_timeout_secs != null && { idle_timeout_secs }) };
    }
    case "stop_p2p_stream":
      if (typeof camera_id === "string" && isUint(stream_id, UINT32_MAX)) {
        return { type, camera_id, stream_id };
      }
      return;
    case "ptz_command": {
      const command = parsePtzCommand(value.command);
      if (typeof camera_id === "string" && command) return { type, camera_id, command };
      return;
    }
    case "list_sd_recordings": {
      const request = parseSdRecordingListRequest(value.request);
      if (request) return { type, request };
      return;
    }
    case "start_sd_playback": {
      const request = parseSdPlaybackStartRequest(value.request);
      if (request && isUint(stream_id, UINT32_MAX)) return { type, stream_id, request };
      return;
    }
    case "stop_sd_playback":
      if (typeof camera_id === "string" && typeof session_id === "string" && isUint(stream_id, UINT32_MAX)) {
        return { type, camera_id, session_id, stream_id };
      }
  }
}

export function parseHubToBridgeEnvelope(raw: string): HubEnvelopeParseResult {
  let value: unknown;
  try {
    value = JSON.parse(raw);
  } catch {
    return { ok: false, kind: "invalid_message", message: "IPC envelope is not valid JSON" };
  }
  if (!isObject(value)) {
    return { ok: false, kind: "invalid_message", message: "IPC envelope must be an object" };
  }
  const { protocol_version, request_id } = value;
  const correlation = typeof request_id === "string" ? { requestId: request_id } : {};
  if (Object.hasOwn(value, "protocol_version") && protocol_version !== PROTOCOL_VERSION) {
    return {
      ok: false, kind: "unsupported_version", protocolVersion: protocol_version,
      ...correlation, message: "Unsupported IPC protocol version",
    };
  }
  if (request_id != null && typeof request_id !== "string") {
    return { ok: false, kind: "invalid_message", message: "IPC request_id must be a string" };
  }
  const message = parseHubMessage(value.message);
  if (!message) {
    return { ok: false, kind: "invalid_message", ...correlation, message: "Invalid IPC message or payload" };
  }
  return {
    ok: true,
    envelope: {
      protocol_version: PROTOCOL_VERSION,
      ...(request_id != null && { request_id }),
      message,
    },
  };
}

export function buildBridgeEnvelope(message: BridgeToHubMessage, requestId?: string): BridgeToHubEnvelope {
  return { protocol_version: PROTOCOL_VERSION, ...(requestId !== undefined && { request_id: requestId }), message };
}
