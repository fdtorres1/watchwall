import type { Readable } from "node:stream";

/**
 * Adapter-level contracts between the bridge and the Eufy client library.
 *
 * These types are intentionally decoupled from `eufy-security-client` and from
 * the wire protocol (`../protocol/*`). `serial` fields are internal hardware
 * identifiers: they must be translated to opaque camera IDs (see
 * `CameraRegistry`) before anything leaves the bridge, and must never be logged.
 */

export type AdapterPowerMode = "wired" | "battery_solar";

export type AdapterCapability = "rtsp" | "p2p" | "ptz" | "talkback" | "sd_playback";

export type AdapterChargingStatus =
  | "not_charging"
  | "charging"
  | "solar_charging"
  | "full"
  | "unknown";

export type AdapterVideoCodec = "h264" | "h265";

export type AdapterAudioCodec = "aac";

export type AdapterPtzDirection = "up" | "down" | "left" | "right" | "rotate360";

export type AdapterEventKind =
  | "motion"
  | "person"
  | "pet"
  | "vehicle"
  | "ring"
  | "sound"
  | "crying"
  | "camera_offline"
  | "camera_online"
  | "battery_low"
  | "unknown";

export type AdapterTwoFactorMethod = "email" | "sms" | "authenticator_app" | "unknown";

export interface AdapterBatteryTelemetry {
  batteryPercent?: number;
  chargingStatus?: AdapterChargingStatus;
  solarPanelConnected?: boolean;
  solarChargingMw?: number;
  temperatureC?: number;
  wifiRssiDbm?: number;
  updatedAtMs?: number;
}

export interface AdapterDeviceInfo {
  serial: string;
  stationSerial: string;
  name: string;
  model?: string;
  powerMode: AdapterPowerMode;
  capabilities: AdapterCapability[];
  batterySolar?: AdapterBatteryTelemetry;
  online: boolean;
}

export interface AdapterSnapshot {
  data: Uint8Array;
  contentType: string;
  capturedAtMs: number;
  width?: number;
  height?: number;
}

export interface AdapterStreamMetadata {
  videoCodec: AdapterVideoCodec;
  audioCodec?: AdapterAudioCodec;
  videoFps?: number;
  videoWidth?: number;
  videoHeight?: number;
}

export interface AdapterLiveStream {
  metadata: AdapterStreamMetadata;
  videoStream: Readable;
  audioStream?: Readable;
}

export interface AdapterSdRecording {
  recordingId: string;
  serial: string;
  startTimeMs: number;
  endTimeMs: number;
  durationMs: number;
  triggerKind?: AdapterEventKind;
  thumbnailUrl?: string;
  sizeBytes?: number;
  storagePath?: string;
  cipherId?: number;
}

export interface AdapterLoginOptions {
  verifyCode?: string;
  captcha?: { captchaId: string; captchaCode: string };
  force?: boolean;
}

export interface AdapterDeviceEvent {
  serial: string;
  kind: AdapterEventKind;
  occurredAtMs: number;
  label?: string;
  confidence?: number;
  thumbnail?: Uint8Array;
  thumbnailMimeType?: string;
  recordingId?: string;
}

export interface AdapterEventMap {
  connected: () => void;
  disconnected: (reason?: string) => void;
  connectionError: (error: Error) => void;
  captchaRequired: (payload: { captchaId: string; captchaImage: string }) => void;
  twoFactorRequired: (payload: {
    method?: AdapterTwoFactorMethod;
    destinationHint?: string;
  }) => void;
  persistentData: (data: string) => void;
  deviceAdded: (device: AdapterDeviceInfo) => void;
  deviceUpdated: (device: AdapterDeviceInfo) => void;
  deviceRemoved: (serial: string) => void;
  deviceEvent: (event: AdapterDeviceEvent) => void;
  livestreamStarted: (serial: string, stream: AdapterLiveStream) => void;
  livestreamStopped: (serial: string, reason?: string) => void;
  sdPlaybackStarted: (serial: string, stream: AdapterLiveStream) => void;
  sdPlaybackStopped: (serial: string, reason?: string) => void;
}

export interface EufyClientAdapter {
  on<K extends keyof AdapterEventMap>(event: K, listener: AdapterEventMap[K]): void;
  off<K extends keyof AdapterEventMap>(event: K, listener: AdapterEventMap[K]): void;

  connect(options?: AdapterLoginOptions): Promise<void>;
  close(): Promise<void>;
  isConnected(): boolean;
  isPushConnected(): boolean;

  listDevices(): Promise<AdapterDeviceInfo[]>;
  getDevice(serial: string): Promise<AdapterDeviceInfo | undefined>;

  captureSnapshot(serial: string): Promise<AdapterSnapshot>;

  startLivestream(serial: string, options?: { highDef?: boolean }): Promise<void>;
  stopLivestream(serial: string): Promise<void>;
  prewarmConnection?(serial: string): Promise<void>;

  panAndTilt(
    serial: string,
    direction: AdapterPtzDirection,
    options?: { durationMs?: number; speed?: number },
  ): Promise<void>;
  stopPanTilt(serial: string): Promise<void>;
  goToPreset(serial: string, presetId: string): Promise<void>;
  calibratePtz(serial: string): Promise<void>;

  listSdRecordings(
    serial: string,
    options?: { fromMs?: number; toMs?: number; limit?: number },
  ): Promise<AdapterSdRecording[]>;
  startSdPlayback(
    serial: string,
    options: {
      recordingId: string;
      storagePath?: string;
      cipherId?: number;
      startOffsetMs?: number;
    },
  ): Promise<void>;
  stopSdPlayback(serial: string): Promise<void>;
}
