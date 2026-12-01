import { EventEmitter } from "node:events";
import type { Readable } from "node:stream";
import {
  AudioCodec,
  CommandName,
  CusPushEvent,
  DatabaseReturnCode,
  DoorbellPushEvent,
  EufySecurity,
  FilterDetectType,
  FilterEventType,
  FilterStorageType,
  IndoorPushEvent,
  LogLevel,
  P2PConnectionType,
  PanTiltDirection,
  PowerSource,
  PresetPositionType,
  PropertyName,
  TriggerType,
  VideoCodec,
} from "eufy-security-client";
import type {
  DatabaseQueryByDate,
  DatabaseQueryLocal,
  Device,
  EufySecurityConfig,
  Logger,
  LoginOptions,
  PropertyMetadataAny,
  PropertyMetadataNumeric,
  PushMessage,
  Station,
  StreamMetadata,
} from "eufy-security-client";
import type {
  AdapterBatteryTelemetry,
  AdapterCapability,
  AdapterChargingStatus,
  AdapterDeviceEvent,
  AdapterDeviceInfo,
  AdapterEventKind,
  AdapterEventMap,
  AdapterLiveStream,
  AdapterLoginOptions,
  AdapterPtzDirection,
  AdapterSdRecording,
  AdapterSnapshot,
  AdapterStreamMetadata,
  EufyClientAdapter,
} from "./adapter.js";

export type EufyLogLevel = "debug" | "info" | "warn" | "error";

export interface EufySecurityAdapterOptions {
  username: string;
  password: string;
  country?: string;
  trustedDeviceName?: string;
  /** Opaque blob previously emitted through the `persistentData` event. */
  persistentData?: string;
  /** Directory the library may use for its own persistent file (normally unused). */
  persistentDir?: string;
  /** eufy-security-client P2PConnectionType value (1 = local only, 2 = quickest). */
  p2pConnectionSetup?: number;
  pollingIntervalMinutes?: number;
  eventDurationSeconds?: number;
  /** Receives already-redacted log lines. Credentials/serials are never forwarded. */
  onLog?: (level: EufyLogLevel, msg: string) => void;
}

const DEFAULT_POLLING_INTERVAL_MINUTES = 10;
const DEFAULT_EVENT_DURATION_SECONDS = 10;
const STATION_CONNECT_TIMEOUT_MS = 20_000;
const SD_QUERY_TIMEOUT_MS = 15_000;
const SD_QUERY_DEFAULT_WINDOW_MS = 7 * 24 * 60 * 60 * 1000;
const SD_QUERY_DEFAULT_LIMIT = 100;
const SD_QUERY_MAX_LIMIT = 500;
const SD_INDEX_MAX_ENTRIES = 2_000;
const DETECTION_DEDUPE_WINDOW_MS = 3_000;
const DETECTION_DEDUPE_MAX_ENTRIES = 256;
const DEVICE_UPDATE_DEBOUNCE_MS = 500;
const THUMBNAIL_TIMEOUT_MS = 3_000;
const THUMBNAIL_MAX_BYTES = 2 * 1024 * 1024;
const SNAPSHOT_TIMEOUT_MS = 10_000;
const SNAPSHOT_MAX_BYTES = 8 * 1024 * 1024;

const PTZ_DIRECTIONS: Record<AdapterPtzDirection, PanTiltDirection> = {
  up: PanTiltDirection.UP,
  down: PanTiltDirection.DOWN,
  left: PanTiltDirection.LEFT,
  right: PanTiltDirection.RIGHT,
  rotate360: PanTiltDirection.ROTATE360,
};
/** `command` argument of Station.panAndTilt: 1 starts moving, 0 stops. */
const PAN_TILT_START = 1;
const PAN_TILT_STOP = 0;
/** Directions that can be stopped by re-addressing them (never ROTATE360). */
const DIRECTIONAL_MOVES: ReadonlySet<PanTiltDirection> = new Set<PanTiltDirection>([
  PanTiltDirection.UP,
  PanTiltDirection.DOWN,
  PanTiltDirection.LEFT,
  PanTiltDirection.RIGHT,
]);

const PRESETS: readonly PresetPositionType[] = [
  PresetPositionType.PRESET_1,
  PresetPositionType.PRESET_2,
  PresetPositionType.PRESET_3,
  PresetPositionType.PRESET_4,
];

/** Properties whose change should refresh the device snapshot we expose. */
const WATCHED_PROPERTIES: ReadonlySet<string> = new Set<string>([
  PropertyName.Name,
  PropertyName.DeviceState,
  PropertyName.DeviceBattery,
  PropertyName.DeviceBatteryTemp,
  PropertyName.DeviceBatteryLow,
  PropertyName.DeviceChargingStatus,
  PropertyName.DevicePowerSource,
  PropertyName.DeviceWifiRSSI,
]);

// Redaction patterns for log lines (library messages sometimes embed identifiers).
const SERIAL_PATTERN = /(?<![A-Za-z0-9])T\d{4}[0-9A-Z]{6,}(?![A-Za-z0-9])/g;
const EMAIL_PATTERN = /[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}/g;
const IPV4_PATTERN = /\b(?:\d{1,3}\.){3}\d{1,3}\b/g;

/** DeviceState property: 1 means online. */
const DEVICE_STATE_ONLINE = 1;

interface PendingSdQuery {
  deviceSerial: string;
  resolve: (rows: RawSdRecord[]) => void;
  reject: (error: Error) => void;
  timer: NodeJS.Timeout;
}

interface RawSdRecord {
  deviceSerial: string | undefined;
  recordId: number;
  startMs: number;
  endMs: number;
  storagePath: string;
  thumbPath: string | undefined;
  cipherId: number;
  sizeBytes: number | undefined;
  trigger: TriggerType;
}

interface FetchedBinary {
  data: Uint8Array;
  contentType: string;
  lastModifiedMs: number | undefined;
}

function finiteNumber(value: unknown): number | undefined {
  return typeof value === "number" && Number.isFinite(value) ? value : undefined;
}

function positiveNumber(value: unknown): number | undefined {
  const n = finiteNumber(value);
  return n !== undefined && n > 0 ? n : undefined;
}

function isNumericMetadata(metadata: PropertyMetadataAny): metadata is PropertyMetadataNumeric {
  return metadata.type === "number";
}

function toError(value: unknown): Error {
  return value instanceof Error ? value : new Error(typeof value === "string" ? value : "Unknown error");
}

function mapVideoCodec(codec: VideoCodec): AdapterStreamMetadata["videoCodec"] {
  return codec === VideoCodec.H265 ? "h265" : "h264";
}

function mapAudioCodec(codec: AudioCodec): AdapterStreamMetadata["audioCodec"] {
  switch (codec) {
    case AudioCodec.AAC:
    case AudioCodec.AAC_LC:
    case AudioCodec.AAC_ELD:
      return "aac";
    default:
      return undefined;
  }
}

function mapTrigger(trigger: TriggerType): AdapterEventKind {
  switch (trigger) {
    case TriggerType.MOTION1:
    case TriggerType.MOTION2:
    case TriggerType.MOTION3:
      return "motion";
    case TriggerType.PERSON:
      return "person";
    case TriggerType.RING:
      return "ring";
    default:
      return "unknown";
  }
}

/** Push notification type → adapter event kind (cameras only). */
function mapPushKind(type: number, device: Device): AdapterEventKind | undefined {
  switch (type) {
    case DoorbellPushEvent.MOTION_DETECTION: // same value as IndoorPushEvent.MOTION_DETECTION
      return "motion";
    case DoorbellPushEvent.FACE_DETECTION:
      return "person";
    case DoorbellPushEvent.PRESS_DOORBELL:
      return "ring";
    case IndoorPushEvent.CRYING_DETECTION:
      return "crying";
    case IndoorPushEvent.SOUND_DETECTION:
      return "sound";
    case DoorbellPushEvent.PET_DETECTION:
      return "pet";
    case DoorbellPushEvent.VEHICLE_DETECTION:
      return "vehicle";
    case CusPushEvent.BATTERY_LOW:
      // Garage-door push types overlap with the small CusPushEvent range.
      return device.isGarageCamera() ? undefined : "battery_low";
    default:
      return undefined;
  }
}

function mapChargingStatus(
  chargingValue: unknown,
  solar: boolean,
  batteryPercent: number | undefined,
): AdapterChargingStatus {
  const status = finiteNumber(chargingValue);
  if (status === undefined) {
    return "unknown";
  }
  if (status === 1) {
    if (batteryPercent !== undefined && batteryPercent >= 100) {
      return "full";
    }
    return solar ? "solar_charging" : "charging";
  }
  return status === 0 ? "not_charging" : "unknown";
}

function mapBatteryTelemetry(device: Device): AdapterBatteryTelemetry {
  const rawBattery = finiteNumber(device.getPropertyValue(PropertyName.DeviceBattery));
  const batteryPercent =
    rawBattery === undefined ? undefined : Math.min(100, Math.max(0, Math.round(rawBattery)));
  const powerSource = finiteNumber(device.getPropertyValue(PropertyName.DevicePowerSource));
  const solarPanelConnected = powerSource === undefined ? undefined : powerSource === PowerSource.SOLAR_PANEL;

  const telemetry: AdapterBatteryTelemetry = {
    chargingStatus: mapChargingStatus(
      device.getPropertyValue(PropertyName.DeviceChargingStatus),
      solarPanelConnected === true,
      batteryPercent,
    ),
    updatedAtMs: Date.now(),
  };
  if (batteryPercent !== undefined) telemetry.batteryPercent = batteryPercent;
  if (solarPanelConnected !== undefined) telemetry.solarPanelConnected = solarPanelConnected;
  const temperatureC = finiteNumber(device.getPropertyValue(PropertyName.DeviceBatteryTemp));
  if (temperatureC !== undefined) telemetry.temperatureC = Math.round(temperatureC);
  const wifiRssiDbm = finiteNumber(device.getPropertyValue(PropertyName.DeviceWifiRSSI));
  if (wifiRssiDbm !== undefined) telemetry.wifiRssiDbm = Math.round(wifiRssiDbm);
  // eufy-security-client 3.8.0 exposes no solar charging power property, so
  // `solarChargingMw` is intentionally never populated here.
  return telemetry;
}

function detectCapabilities(device: Device): AdapterCapability[] {
  const capabilities: AdapterCapability[] = ["p2p"];
  if (device.hasProperty(PropertyName.DeviceRTSPStream)) capabilities.push("rtsp");
  if (device.hasCommand(CommandName.DevicePanAndTilt)) capabilities.push("ptz");
  if (device.hasCommand(CommandName.DeviceStartTalkback)) capabilities.push("talkback");
  if (device.hasCommand(CommandName.DeviceStartDownload)) capabilities.push("sd_playback");
  return capabilities;
}

function mapDevice(device: Device): AdapterDeviceInfo {
  const powerMode =
    device.hasBattery() ||
    device.hasProperty(PropertyName.DevicePowerSource) ||
    device.hasProperty(PropertyName.DeviceBattery)
      ? "battery_solar"
      : "wired";

  // A missing state property is treated as online: the cloud lists the device
  // and we have no evidence otherwise.
  const state = finiteNumber(device.getPropertyValue(PropertyName.DeviceState));

  const info: AdapterDeviceInfo = {
    serial: device.getSerial(),
    stationSerial: device.getStationSerial(),
    name: device.getName(),
    powerMode,
    capabilities: detectCapabilities(device),
    online: state === undefined ? true : state === DEVICE_STATE_ONLINE,
  };
  const model = device.getModel();
  if (model !== "") info.model = model;
  if (powerMode === "battery_solar") info.batterySolar = mapBatteryTelemetry(device);
  return info;
}

/** Highest selectable video streaming quality for this device, if it has one. */
function highestStreamingQuality(device: Device): number | undefined {
  if (!device.hasProperty(PropertyName.DeviceVideoStreamingQuality)) {
    return undefined;
  }
  const metadata = device.getPropertyMetadata(PropertyName.DeviceVideoStreamingQuality);
  if (!isNumericMetadata(metadata) || !metadata.writeable) {
    return undefined;
  }
  const stateKeys = Object.keys(metadata.states ?? {})
    .map(Number)
    .filter((key) => Number.isFinite(key));
  if (stateKeys.length > 0) {
    return Math.max(...stateKeys);
  }
  return finiteNumber(metadata.max);
}

function toLiveStream(
  metadata: StreamMetadata,
  videoStream: Readable,
  audioStream: Readable,
): AdapterLiveStream {
  const audioCodec = mapAudioCodec(metadata.audioCodec);
  const adapterMetadata: AdapterStreamMetadata = { videoCodec: mapVideoCodec(metadata.videoCodec) };
  if (audioCodec !== undefined) adapterMetadata.audioCodec = audioCodec;
  const videoFps = positiveNumber(metadata.videoFPS);
  if (videoFps !== undefined) adapterMetadata.videoFps = videoFps;
  const videoWidth = positiveNumber(metadata.videoWidth);
  if (videoWidth !== undefined) adapterMetadata.videoWidth = videoWidth;
  const videoHeight = positiveNumber(metadata.videoHeight);
  if (videoHeight !== undefined) adapterMetadata.videoHeight = videoHeight;

  const stream: AdapterLiveStream = { metadata: adapterMetadata, videoStream };
  if (audioCodec !== undefined) {
    stream.audioStream = audioStream;
  } else {
    // Nobody will consume the audio side; drain it so it cannot buffer forever.
    audioStream.resume();
  }
  return stream;
}

async function fetchBinary(
  rawUrl: string,
  options: { timeoutMs: number; maxBytes: number },
): Promise<FetchedBinary> {
  let url: URL;
  try {
    url = new URL(rawUrl);
  } catch {
    throw new Error("Invalid image URL");
  }
  if (url.protocol !== "https:") {
    throw new Error("Refusing to fetch non-HTTPS image URL");
  }
  // Never put the URL in error text: it may carry access tokens.
  const response = await fetch(url, { signal: AbortSignal.timeout(options.timeoutMs) });
  if (!response.ok || response.body === null) {
    throw new Error(`Image request failed (HTTP ${response.status})`);
  }
  const declared = Number(response.headers.get("content-length") ?? "0");
  if (Number.isFinite(declared) && declared > options.maxBytes) {
    await response.body.cancel();
    throw new Error("Image is too large");
  }

  const reader = response.body.getReader();
  const chunks: Uint8Array[] = [];
  let total = 0;
  for (;;) {
    const { done, value } = await reader.read();
    if (done) break;
    total += value.byteLength;
    if (total > options.maxBytes) {
      await reader.cancel();
      throw new Error("Image is too large");
    }
    chunks.push(value);
  }

  const contentType = response.headers.get("content-type")?.split(";")[0]?.trim().toLowerCase() ?? "";
  const lastModified = Date.parse(response.headers.get("last-modified") ?? "");
  return {
    data: Buffer.concat(chunks),
    contentType: contentType.startsWith("image/") ? contentType : "image/jpeg",
    lastModifiedMs: Number.isFinite(lastModified) ? lastModified : undefined,
  };
}

/**
 * Production adapter around `eufy-security-client`.
 *
 * Nothing in here logs or throws with a hardware serial number, credentials or
 * cloud URLs; library log output is bridged through a redacting logger.
 */
export class EufySecurityAdapter implements EufyClientAdapter {
  private readonly options: EufySecurityAdapterOptions;
  private readonly p2pType: P2PConnectionType;
  private readonly emitter = new EventEmitter();
  private readonly knownSerials = new Set<string>();

  private eufy: EufySecurity | undefined;
  private initializing: Promise<EufySecurity> | undefined;
  private connectChain: Promise<void> = Promise.resolve();
  private closing = false;

  private readonly stationConnects = new Map<string, Promise<void>>();
  private readonly activeLivestreams = new Map<string, string>();
  private readonly activeDownloads = new Map<string, string>();
  /** Last started directional move per camera, so the stop command can address it. */
  private readonly ptzState = new Map<string, PanTiltDirection>();

  private readonly pendingDetections = new Map<string, NodeJS.Immediate>();
  private readonly recentDetections = new Map<string, { atMs: number; hasPicture: boolean }>();
  private readonly deviceUpdateTimers = new Map<string, NodeJS.Timeout>();

  private readonly pendingQueries = new Map<string, PendingSdQuery>();
  private readonly queryLocks = new Map<string, Promise<void>>();
  private readonly sdIndex = new Map<string, { storagePath: string; cipherId: number }>();

  constructor(options: EufySecurityAdapterOptions) {
    this.options = options;
    this.p2pType =
      options.p2pConnectionSetup === P2PConnectionType.ONLY_LOCAL
        ? P2PConnectionType.ONLY_LOCAL
        : P2PConnectionType.QUICKEST;
  }

  // ---------------------------------------------------------------------------
  // Event plumbing
  // ---------------------------------------------------------------------------

  on<K extends keyof AdapterEventMap>(event: K, listener: AdapterEventMap[K]): void {
    this.emitter.on(event, listener);
  }

  off<K extends keyof AdapterEventMap>(event: K, listener: AdapterEventMap[K]): void {
    this.emitter.off(event, listener);
  }

  private emit<K extends keyof AdapterEventMap>(
    event: K,
    ...args: Parameters<AdapterEventMap[K]>
  ): void {
    // A throwing listener must never unwind into the library's emitters.
    for (const listener of this.emitter.listeners(event)) {
      try {
        listener(...args);
      } catch (error) {
        this.log("error", `Listener for "${event}" threw: ${toError(error).message}`);
      }
    }
  }

  // ---------------------------------------------------------------------------
  // Logging (redacted)
  // ---------------------------------------------------------------------------

  private redact(text: string): string {
    let out = text;
    for (const secret of [this.options.username, this.options.password]) {
      if (secret.length >= 3) out = out.split(secret).join("[redacted]");
    }
    for (const serial of this.knownSerials) {
      out = out.split(serial).join("[serial]");
    }
    return out
      .replace(SERIAL_PATTERN, "[serial]")
      .replace(EMAIL_PATTERN, "[email]")
      .replace(IPV4_PATTERN, "[ip]");
  }

  private log(level: EufyLogLevel, message: string): void {
    const sink = this.options.onLog;
    if (sink === undefined) return;
    try {
      sink(level, this.redact(message));
    } catch {
      // Logging must never break the adapter.
    }
  }

  /** Bridges the library's logger; ignores structured args (they can hold tokens). */
  private createLibraryLogger(): Logger {
    const forward =
      (level: EufyLogLevel) =>
      (message: unknown): void => {
        this.log(level, typeof message === "string" ? message : "library message");
      };
    return {
      trace: () => undefined,
      debug: forward("debug"),
      info: forward("info"),
      warn: forward("warn"),
      error: forward("error"),
      fatal: forward("error"),
    };
  }

  // ---------------------------------------------------------------------------
  // Lifecycle
  // ---------------------------------------------------------------------------

  async connect(options?: AdapterLoginOptions): Promise<void> {
    // Serialise: a follow-up connect (e.g. with a verify code) must wait for the
    // previous attempt instead of racing it.
    const run = this.connectChain.catch(() => undefined).then(() => this.doConnect(options));
    this.connectChain = run;
    return run;
  }

  private async doConnect(options?: AdapterLoginOptions): Promise<void> {
    this.closing = false;
    const eufy = await this.ensureInitialized();
    if (eufy.isConnected() && options?.force !== true) {
      return;
    }
    const loginOptions: LoginOptions = { force: options?.force ?? false };
    if (options?.verifyCode !== undefined) loginOptions.verifyCode = options.verifyCode;
    if (options?.captcha !== undefined) {
      loginOptions.captcha = {
        captchaId: options.captcha.captchaId,
        captchaCode: options.captcha.captchaCode,
      };
    }
    await eufy.connect(loginOptions);
  }

  private ensureInitialized(): Promise<EufySecurity> {
    if (this.eufy !== undefined) {
      return Promise.resolve(this.eufy);
    }
    if (this.initializing === undefined) {
      const attempt = this.initialize().then(
        (eufy) => {
          this.eufy = eufy;
          return eufy;
        },
        (error: unknown) => {
          this.initializing = undefined;
          throw toError(error);
        },
      );
      this.initializing = attempt;
    }
    return this.initializing;
  }

  private async initialize(): Promise<EufySecurity> {
    // Always hand the library a non-empty persistentData blob: it only emits the
    // "persistent data" event (instead of writing persistent.json into the working
    // directory) when this value is truthy.
    const persistentData =
      this.options.persistentData !== undefined && this.options.persistentData.trim() !== ""
        ? this.options.persistentData
        : JSON.stringify({
            country: "",
            openudid: "",
            serial_number: "",
            push_persistentIds: [],
            login_hash: "",
            version: "",
          });
    const config: EufySecurityConfig = {
      username: this.options.username,
      password: this.options.password,
      country: this.options.country,
      trustedDeviceName: this.options.trustedDeviceName,
      persistentData,
      ...(this.options.persistentDir ? { persistentDir: this.options.persistentDir } : {}),
      p2pConnectionSetup: this.p2pType,
      pollingIntervalMinutes: this.options.pollingIntervalMinutes ?? DEFAULT_POLLING_INTERVAL_MINUTES,
      eventDurationSeconds: this.options.eventDurationSeconds ?? DEFAULT_EVENT_DURATION_SECONDS,
      acceptInvitations: true,
      enableEmbeddedPKCS1Support: true,
      // Warn+ only, and only when a sink exists; the bridged logger redacts.
      logging: { level: this.options.onLog === undefined ? LogLevel.Off : LogLevel.Warn },
    };
    const eufy = await EufySecurity.initialize(config, this.createLibraryLogger());
    // Disable the library's 30 s livestream cap; P2pStreamManager owns idle timeouts.
    eufy.setCameraMaxLivestreamDuration(0);
    this.attachHandlers(eufy);
    return eufy;
  }

  async close(): Promise<void> {
    const eufy = this.eufy;
    this.eufy = undefined;
    this.initializing = undefined;
    this.closing = true;

    this.ptzState.clear();
    for (const handle of this.pendingDetections.values()) clearImmediate(handle);
    this.pendingDetections.clear();
    this.recentDetections.clear();
    for (const timer of this.deviceUpdateTimers.values()) clearTimeout(timer);
    this.deviceUpdateTimers.clear();
    for (const pending of this.pendingQueries.values()) {
      clearTimeout(pending.timer);
      pending.reject(new Error("Eufy client closed"));
    }
    this.pendingQueries.clear();
    this.queryLocks.clear();
    this.stationConnects.clear();
    this.activeLivestreams.clear();
    this.activeDownloads.clear();

    if (eufy === undefined) {
      return;
    }
    try {
      eufy.close();
    } finally {
      // Keep listeners during close() so "persistent data" can still be flushed.
      eufy.removeAllListeners();
    }
    this.emit("disconnected", "closed");
  }

  isConnected(): boolean {
    return this.eufy?.isConnected() ?? false;
  }

  isPushConnected(): boolean {
    return this.eufy?.isPushConnected() ?? false;
  }

  // ---------------------------------------------------------------------------
  // Library event wiring
  // ---------------------------------------------------------------------------

  private attachHandlers(eufy: EufySecurity): void {
    eufy.on("connect", () => {
      this.emit("connected");
    });
    eufy.on("close", () => {
      if (!this.closing) this.emit("disconnected", "closed");
    });
    eufy.on("connection error", (error) => {
      this.emit("connectionError", new Error(this.redact(toError(error).message)));
    });
    eufy.on("captcha request", (captchaId, captchaImage) => {
      this.emit("captchaRequired", { captchaId, captchaImage });
    });
    eufy.on("tfa request", () => {
      // The library does not say which second factor Eufy chose; let AuthManager infer it.
      this.emit("twoFactorRequired", {});
    });
    eufy.on("persistent data", (data) => {
      this.emit("persistentData", data);
    });

    eufy.on("station added", (station) => {
      this.knownSerials.add(station.getSerial());
    });
    eufy.on("device added", (device) => {
      this.knownSerials.add(device.getSerial());
      this.knownSerials.add(device.getStationSerial());
      if (device.isCamera()) this.emit("deviceAdded", mapDevice(device));
    });
    eufy.on("device removed", (device) => {
      if (!device.isCamera()) return;
      this.emit("deviceRemoved", device.getSerial());
    });
    eufy.on("device property changed", (device, name, value) => {
      if (!device.isCamera()) return;
      if (name === PropertyName.DeviceState) {
        const state = finiteNumber(value);
        if (state !== undefined) {
          this.emit("deviceEvent", {
            serial: device.getSerial(),
            kind: state === DEVICE_STATE_ONLINE ? "camera_online" : "camera_offline",
            occurredAtMs: Date.now(),
          });
        }
      }
      if (WATCHED_PROPERTIES.has(name)) this.scheduleDeviceUpdate(device);
    });

    eufy.on("device motion detected", (device, state) => {
      if (state) this.queueDetection(device, "motion");
    });
    eufy.on("device person detected", (device, state, person) => {
      if (state) this.queueDetection(device, "person", person !== "" ? person : undefined);
    });
    eufy.on("device pet detected", (device, state) => {
      if (state) this.queueDetection(device, "pet");
    });
    eufy.on("device stranger person detected", (device, state) => {
      if (state) this.queueDetection(device, "person");
    });
    eufy.on("device dog detected", (device, state) => {
      if (state) this.queueDetection(device, "pet");
    });
    eufy.on("device radar motion detected", (device, state) => {
      if (state) this.queueDetection(device, "motion");
    });
    eufy.on("device vehicle detected", (device, state) => {
      if (state) this.queueDetection(device, "vehicle");
    });
    eufy.on("device rings", (device, state) => {
      if (state) this.queueDetection(device, "ring");
    });
    eufy.on("device sound detected", (device, state) => {
      if (state) this.queueDetection(device, "sound");
    });
    eufy.on("device crying detected", (device, state) => {
      if (state) this.queueDetection(device, "crying");
    });
    eufy.on("device low battery", (device, state) => {
      if (state) this.queueDetection(device, "battery_low");
    });
    eufy.on("push message", (message) => {
      void this.handlePushMessage(eufy, message).catch((error: unknown) => {
        this.log("warn", `Push message handling failed: ${toError(error).message}`);
      });
    });

    eufy.on("station livestream start", (_station, device, metadata, videoStream, audioStream) => {
      const serial = device.getSerial();
      this.activeLivestreams.set(serial, device.getStationSerial());
      this.emit("livestreamStarted", serial, toLiveStream(metadata, videoStream, audioStream));
    });
    eufy.on("station livestream stop", (_station, device) => {
      const serial = device.getSerial();
      this.activeLivestreams.delete(serial);
      this.emit("livestreamStopped", serial);
    });
    eufy.on("station download start", (_station, device, metadata, videoStream, audioStream) => {
      const serial = device.getSerial();
      this.activeDownloads.set(serial, device.getStationSerial());
      this.emit("sdPlaybackStarted", serial, toLiveStream(metadata, videoStream, audioStream));
    });
    eufy.on("station download finish", (_station, device) => {
      const serial = device.getSerial();
      this.activeDownloads.delete(serial);
      this.emit("sdPlaybackStopped", serial);
    });
    eufy.on("station close", (station) => {
      this.handleStationClosed(station.getSerial());
    });
    eufy.on("station connection error", (_station, error) => {
      this.log("warn", `Station connection error: ${toError(error).message}`);
    });

    eufy.on("station database query local", (station, returnCode, data) => {
      this.handleQueryResult(station.getSerial(), returnCode, () => data.map(rawFromLocal));
    });
    eufy.on("station database query by date", (station, returnCode, data) => {
      this.handleQueryResult(station.getSerial(), returnCode, () => data.map(rawFromByDate));
    });
  }

  private handleStationClosed(stationSerial: string): void {
    for (const [serial, owner] of [...this.activeLivestreams]) {
      if (owner !== stationSerial) continue;
      this.activeLivestreams.delete(serial);
      this.emit("livestreamStopped", serial, "station_closed");
    }
    for (const [serial, owner] of [...this.activeDownloads]) {
      if (owner !== stationSerial) continue;
      this.activeDownloads.delete(serial);
      this.emit("sdPlaybackStopped", serial, "station_closed");
    }
  }

  private scheduleDeviceUpdate(device: Device): void {
    const serial = device.getSerial();
    if (this.deviceUpdateTimers.has(serial)) return;
    const timer = setTimeout(() => {
      this.deviceUpdateTimers.delete(serial);
      this.emit("deviceUpdated", mapDevice(device));
    }, DEVICE_UPDATE_DEBOUNCE_MS);
    this.deviceUpdateTimers.set(serial, timer);
  }

  // ---------------------------------------------------------------------------
  // Detection events (device-level + push, de-duplicated)
  // ---------------------------------------------------------------------------

  private getRecentDetection(key: string): { atMs: number; hasPicture: boolean } | undefined {
    const entry = this.recentDetections.get(key);
    if (entry === undefined) return undefined;
    if (Date.now() - entry.atMs >= DETECTION_DEDUPE_WINDOW_MS) {
      this.recentDetections.delete(key);
      return undefined;
    }
    return entry;
  }

  private markRecentDetection(key: string, hasPicture: boolean): void {
    const now = Date.now();
    const existing = this.getRecentDetection(key);
    this.recentDetections.set(key, {
      atMs: existing !== undefined ? existing.atMs : now,
      hasPicture: (existing?.hasPicture ?? false) || hasPicture,
    });
    if (this.recentDetections.size > DETECTION_DEDUPE_MAX_ENTRIES) {
      for (const [entryKey, entry] of this.recentDetections) {
        if (now - entry.atMs >= DETECTION_DEDUPE_WINDOW_MS) this.recentDetections.delete(entryKey);
      }
    }
  }

  /**
   * Device-level detections are emitted on the next macrotask so a push message
   * for the same event (which carries a thumbnail) can supersede them instead of
   * producing a duplicate.
   */
  private queueDetection(device: Device, kind: AdapterEventKind, label?: string): void {
    if (!device.isCamera()) return;
    const serial = device.getSerial();
    const key = `${serial}|${kind}`;
    if (this.pendingDetections.has(key) || this.getRecentDetection(key) !== undefined) return;

    const handle = setImmediate(() => {
      this.pendingDetections.delete(key);
      this.markRecentDetection(key, false);
      const event: AdapterDeviceEvent = { serial, kind, occurredAtMs: Date.now() };
      if (label !== undefined) event.label = label;
      this.emit("deviceEvent", event);
    });
    this.pendingDetections.set(key, handle);
  }

  private async handlePushMessage(eufy: EufySecurity, message: PushMessage): Promise<void> {
    let device: Device;
    try {
      device = await eufy.getDevice(message.device_sn);
    } catch {
      return; // Push for a device we do not know (or not a device event at all).
    }
    if (!device.isCamera()) return;
    const kind = mapPushKind(message.type, device);
    if (kind === undefined) return;

    const serial = device.getSerial();
    const key = `${serial}|${kind}`;
    const hasPicture = message.pic_url !== undefined && message.pic_url !== "";
    const pending = this.pendingDetections.get(key);
    if (pending !== undefined) {
      clearImmediate(pending);
      this.pendingDetections.delete(key);
    } else {
      const recent = this.getRecentDetection(key);
      if (recent !== undefined && (!hasPicture || recent.hasPicture)) {
        return;
      }
    }
    this.markRecentDetection(key, hasPicture);

    const event: AdapterDeviceEvent = { serial, kind, occurredAtMs: normaliseEventTime(message.event_time) };
    if (kind === "person" && message.person_name !== undefined && message.person_name !== "") {
      event.label = message.person_name;
    }
    if (message.pic_url !== undefined && message.pic_url !== "") {
      try {
        const picture = await fetchBinary(message.pic_url, {
          timeoutMs: THUMBNAIL_TIMEOUT_MS,
          maxBytes: THUMBNAIL_MAX_BYTES,
        });
        event.thumbnail = picture.data;
        event.thumbnailMimeType = picture.contentType;
      } catch (error) {
        this.log("debug", `Event thumbnail unavailable: ${toError(error).message}`);
      }
    }
    if (this.eufy === eufy) this.emit("deviceEvent", event);
  }

  // ---------------------------------------------------------------------------
  // Devices
  // ---------------------------------------------------------------------------

  private requireEufy(): EufySecurity {
    if (this.eufy === undefined) {
      throw new Error("Eufy client is not initialised; call connect() first");
    }
    return this.eufy;
  }

  private async requireCamera(serial: string): Promise<Device> {
    const eufy = this.requireEufy();
    let device: Device;
    try {
      device = await eufy.getDevice(serial);
    } catch {
      throw new Error("Unknown camera");
    }
    if (!device.isCamera()) {
      throw new Error("Unknown camera");
    }
    return device;
  }

  private async requireStation(device: Device): Promise<Station> {
    return this.requireEufy().getStation(device.getStationSerial());
  }

  async listDevices(): Promise<AdapterDeviceInfo[]> {
    const devices = await this.requireEufy().getDevices();
    return devices.filter((device) => device.isCamera()).map(mapDevice);
  }

  async getDevice(serial: string): Promise<AdapterDeviceInfo | undefined> {
    const eufy = this.requireEufy();
    try {
      const device = await eufy.getDevice(serial);
      return device.isCamera() ? mapDevice(device) : undefined;
    } catch {
      return undefined;
    }
  }

  // ---------------------------------------------------------------------------
  // Station P2P connection
  // ---------------------------------------------------------------------------

  private ensureStationConnected(stationSerial: string): Promise<void> {
    const existing = this.stationConnects.get(stationSerial);
    if (existing !== undefined) return existing;
    const attempt = this.connectStation(stationSerial).finally(() => {
      this.stationConnects.delete(stationSerial);
    });
    this.stationConnects.set(stationSerial, attempt);
    return attempt;
  }

  private async connectStation(stationSerial: string): Promise<void> {
    const eufy = this.requireEufy();
    if (await eufy.isStationConnected(stationSerial)) return;

    let cleanup: () => void = () => undefined;
    const connected = new Promise<void>((resolve, reject) => {
      const timer = setTimeout(() => {
        cleanup();
        reject(new Error("Timed out connecting to camera station"));
      }, STATION_CONNECT_TIMEOUT_MS);
      const onConnect = (station: Station): void => {
        if (station.getSerial() !== stationSerial) return;
        cleanup();
        resolve();
      };
      cleanup = () => {
        clearTimeout(timer);
        eufy.off("station connect", onConnect);
      };
      eufy.on("station connect", onConnect);
    });
    // The timeout rejection must not become unhandled if connectToStation throws first.
    connected.catch(() => undefined);

    try {
      await eufy.connectToStation(stationSerial, this.p2pType);
      if (await eufy.isStationConnected(stationSerial)) {
        cleanup();
        return;
      }
    } catch (error) {
      cleanup();
      throw toError(error);
    }
    await connected;
  }

  async prewarmConnection(serial: string): Promise<void> {
    const device = await this.requireCamera(serial);
    await this.ensureStationConnected(device.getStationSerial());
  }

  // ---------------------------------------------------------------------------
  // Snapshot
  // ---------------------------------------------------------------------------

  /**
   * Returns the camera's most recent cloud picture (the last event thumbnail).
   * eufy-security-client has no on-demand still capture, so this is not a live
   * frame; `capturedAtMs` uses the server's Last-Modified when available.
   */
  async captureSnapshot(serial: string): Promise<AdapterSnapshot> {
    const device = await this.requireCamera(serial);
    const url = device.getPropertyValue(PropertyName.DevicePictureUrl);
    if (typeof url !== "string" || url === "") {
      throw new Error("No snapshot available for this camera yet");
    }
    const picture = await fetchBinary(url, { timeoutMs: SNAPSHOT_TIMEOUT_MS, maxBytes: SNAPSHOT_MAX_BYTES });
    return {
      data: picture.data,
      contentType: picture.contentType,
      capturedAtMs: picture.lastModifiedMs ?? Date.now(),
    };
  }

  // ---------------------------------------------------------------------------
  // Live stream
  // ---------------------------------------------------------------------------

  async startLivestream(serial: string, options?: { highDef?: boolean }): Promise<void> {
    const device = await this.requireCamera(serial);
    if (!device.hasCommand(CommandName.DeviceStartLivestream)) {
      throw new Error("Live streaming is not supported by this camera");
    }
    const eufy = this.requireEufy();
    await this.ensureStationConnected(device.getStationSerial());

    if (options?.highDef === true) {
      // Best effort: this changes the camera's streaming-quality setting. Cameras
      // without a writable quality property simply keep their current setting.
      const quality = highestStreamingQuality(device);
      if (
        quality !== undefined &&
        finiteNumber(device.getPropertyValue(PropertyName.DeviceVideoStreamingQuality)) !== quality
      ) {
        try {
          await eufy.setDeviceProperty(serial, PropertyName.DeviceVideoStreamingQuality, quality);
        } catch (error) {
          this.log("debug", `High-definition quality not applied: ${toError(error).message}`);
        }
      }
    }
    await eufy.startStationLivestream(serial);
  }

  async stopLivestream(serial: string): Promise<void> {
    await this.requireCamera(serial);
    await this.requireEufy().stopStationLivestream(serial);
  }

  // ---------------------------------------------------------------------------
  // PTZ
  // ---------------------------------------------------------------------------

  private requirePtz(device: Device): void {
    if (!device.hasCommand(CommandName.DevicePanAndTilt)) {
      throw new Error("Pan/tilt is not supported by this camera");
    }
  }

  /**
   * Starts a move. Bounded step timers (auto-stop) are owned by the PTZ handler, so
   * `durationMs` is accepted for interface compatibility but not scheduled here.
   */
  async panAndTilt(
    serial: string,
    direction: AdapterPtzDirection,
    options?: { durationMs?: number; speed?: number },
  ): Promise<void> {
    const device = await this.requireCamera(serial);
    this.requirePtz(device);
    const libraryDirection = PTZ_DIRECTIONS[direction];
    const station = await this.requireStation(device);
    await this.ensureStationConnected(station.getSerial());

    if (options?.speed !== undefined) {
      await this.applyRotationSpeed(device, options.speed);
    }

    if (DIRECTIONAL_MOVES.has(libraryDirection)) {
      this.ptzState.set(serial, libraryDirection);
    } else {
      // ROTATE360 must never be replayed as a stop address (it restarts the sweep).
      this.ptzState.delete(serial);
    }
    station.panAndTilt(device, libraryDirection, PAN_TILT_START);
  }

  /** Speed uses the camera's own scale (e.g. 1–5); out-of-range values are clamped. */
  private async applyRotationSpeed(device: Device, speed: number): Promise<void> {
    if (!Number.isFinite(speed) || !device.hasProperty(PropertyName.DeviceRotationSpeed)) return;
    const metadata = device.getPropertyMetadata(PropertyName.DeviceRotationSpeed);
    if (!isNumericMetadata(metadata) || !metadata.writeable) return;
    let target = Math.round(speed);
    if (metadata.min !== undefined) target = Math.max(metadata.min, target);
    if (metadata.max !== undefined) target = Math.min(metadata.max, target);
    if (finiteNumber(device.getPropertyValue(PropertyName.DeviceRotationSpeed)) === target) return;
    try {
      await this.requireEufy().setDeviceProperty(device.getSerial(), PropertyName.DeviceRotationSpeed, target);
    } catch (error) {
      this.log("debug", `Rotation speed not applied: ${toError(error).message}`);
    }
  }

  async stopPanTilt(serial: string): Promise<void> {
    const device = await this.requireCamera(serial);
    this.requirePtz(device);
    const lastDirection = this.ptzState.get(serial);
    this.ptzState.delete(serial);

    const station = await this.requireStation(device);
    await this.ensureStationConnected(station.getSerial());
    // Address the stop with the last directional move; never ROTATE360, which makes
    // outdoor PTZ models restart instead of stopping.
    station.panAndTilt(device, lastDirection ?? PanTiltDirection.LEFT, PAN_TILT_STOP);
  }

  async goToPreset(serial: string, presetId: string): Promise<void> {
    const device = await this.requireCamera(serial);
    if (!device.hasCommand(CommandName.DevicePresetPosition)) {
      throw new Error("Presets are not supported by this camera");
    }
    const match = /^(?:preset[_-]?)?([1-4])$/i.exec(presetId.trim());
    const position = match?.[1] === undefined ? undefined : PRESETS[Number(match[1]) - 1];
    if (position === undefined) {
      throw new Error("Invalid preset id; expected 1-4");
    }
    this.ptzState.delete(serial);
    const station = await this.requireStation(device);
    await this.ensureStationConnected(station.getSerial());
    station.presetPosition(device, position);
  }

  async calibratePtz(serial: string): Promise<void> {
    const device = await this.requireCamera(serial);
    if (!device.hasCommand(CommandName.DeviceCalibrate)) {
      throw new Error("Calibration is not supported by this camera");
    }
    this.ptzState.delete(serial);
    const station = await this.requireStation(device);
    await this.ensureStationConnected(station.getSerial());
    station.calibrate(device);
  }

  // ---------------------------------------------------------------------------
  // SD card recordings
  // ---------------------------------------------------------------------------

  async listSdRecordings(
    serial: string,
    options?: { fromMs?: number; toMs?: number; limit?: number },
  ): Promise<AdapterSdRecording[]> {
    const device = await this.requireCamera(serial);
    const station = await this.requireStation(device);
    const toMs = finiteNumber(options?.toMs) ?? Date.now();
    const fromMs = finiteNumber(options?.fromMs) ?? toMs - SD_QUERY_DEFAULT_WINDOW_MS;
    if (fromMs > toMs) {
      throw new Error("fromMs must not be after toMs");
    }
    const limit = Math.min(
      SD_QUERY_MAX_LIMIT,
      Math.max(1, Math.floor(finiteNumber(options?.limit) ?? SD_QUERY_DEFAULT_LIMIT)),
    );
    const stationSerial = station.getSerial();

    const rows = await this.withQueryLock(stationSerial, async () => {
      await this.ensureStationConnected(stationSerial);
      return this.queryRecordings(station, serial, fromMs, toMs);
    });

    const recordings = rows
      .filter((row) => row.endMs >= fromMs && row.startMs <= toMs)
      .sort((a, b) => b.startMs - a.startMs)
      .slice(0, limit)
      .map((row): AdapterSdRecording => {
        const recording: AdapterSdRecording = {
          recordingId: `rec-${row.recordId}`,
          serial,
          startTimeMs: row.startMs,
          endTimeMs: row.endMs,
          durationMs: Math.max(0, row.endMs - row.startMs),
          triggerKind: mapTrigger(row.trigger),
          cipherId: row.cipherId,
        };
        if (row.storagePath !== "") recording.storagePath = row.storagePath;
        if (row.sizeBytes !== undefined) recording.sizeBytes = row.sizeBytes;
        // Device-side thumbnail paths are not fetchable; only pass real URLs through.
        if (row.thumbPath !== undefined && /^https:\/\//i.test(row.thumbPath)) {
          recording.thumbnailUrl = row.thumbPath;
        }
        return recording;
      });

    for (const recording of recordings) {
      if (recording.storagePath !== undefined && recording.cipherId !== undefined) {
        this.rememberRecording(serial, recording.recordingId, recording.storagePath, recording.cipherId);
      }
    }
    return recordings;
  }

  private rememberRecording(serial: string, recordingId: string, storagePath: string, cipherId: number): void {
    const key = `${serial}|${recordingId}`;
    this.sdIndex.delete(key);
    this.sdIndex.set(key, { storagePath, cipherId });
    while (this.sdIndex.size > SD_INDEX_MAX_ENTRIES) {
      const oldest = this.sdIndex.keys().next();
      if (oldest.done) break;
      this.sdIndex.delete(oldest.value);
    }
  }

  private async withQueryLock<T>(stationSerial: string, task: () => Promise<T>): Promise<T> {
    const previous = this.queryLocks.get(stationSerial) ?? Promise.resolve();
    const run = previous.then(task, task);
    const tail = run.then(
      () => undefined,
      () => undefined,
    );
    this.queryLocks.set(stationSerial, tail);
    void tail.then(() => {
      if (this.queryLocks.get(stationSerial) === tail) this.queryLocks.delete(stationSerial);
    });
    return run;
  }

  private queryRecordings(
    station: Station,
    deviceSerial: string,
    fromMs: number,
    toMs: number,
  ): Promise<RawSdRecord[]> {
    const stationSerial = station.getSerial();
    return new Promise<RawSdRecord[]>((resolve, reject) => {
      const timer = setTimeout(() => {
        if (this.pendingQueries.get(stationSerial) === pending) {
          this.pendingQueries.delete(stationSerial);
        }
        reject(new Error("Timed out waiting for the SD card recording list"));
      }, SD_QUERY_TIMEOUT_MS);
      const pending: PendingSdQuery = { deviceSerial, resolve, reject, timer };
      this.pendingQueries.set(stationSerial, pending);

      try {
        const start = new Date(fromMs);
        const end = new Date(toMs);
        if (station.hasCommand(CommandName.StationDatabaseQueryLocal)) {
          station.databaseQueryLocal(
            [deviceSerial],
            start,
            end,
            FilterEventType.ALL,
            FilterDetectType.NOT_SUPPORT,
            FilterStorageType.NONE,
          );
        } else if (station.hasCommand(CommandName.StationDatabaseQueryByDate)) {
          station.databaseQueryByDate(
            [deviceSerial],
            start,
            end,
            FilterEventType.ALL,
            FilterDetectType.NOT_SUPPORT,
            FilterStorageType.NONE,
          );
        } else {
          throw new Error("SD card recording queries are not supported by this camera");
        }
      } catch (error) {
        clearTimeout(timer);
        if (this.pendingQueries.get(stationSerial) === pending) {
          this.pendingQueries.delete(stationSerial);
        }
        reject(toError(error));
      }
    });
  }

  private handleQueryResult(
    stationSerial: string,
    returnCode: DatabaseReturnCode,
    mapRows: () => RawSdRecord[],
  ): void {
    const pending = this.pendingQueries.get(stationSerial);
    if (pending === undefined) return;
    this.pendingQueries.delete(stationSerial);
    clearTimeout(pending.timer);
    if (returnCode !== DatabaseReturnCode.SUCCESSFUL) {
      pending.reject(new Error(`SD card recording query failed (code ${returnCode})`));
      return;
    }
    try {
      const rows = mapRows().filter(
        (row) => row.deviceSerial === undefined || row.deviceSerial === pending.deviceSerial,
      );
      pending.resolve(rows);
    } catch (error) {
      pending.reject(toError(error));
    }
  }

  async startSdPlayback(
    serial: string,
    options: { recordingId: string; storagePath?: string; cipherId?: number; startOffsetMs?: number },
  ): Promise<void> {
    const device = await this.requireCamera(serial);
    if (!device.hasCommand(CommandName.DeviceStartDownload)) {
      throw new Error("SD card playback is not supported by this camera");
    }
    const cached = this.sdIndex.get(`${serial}|${options.recordingId}`);
    const storagePath = options.storagePath ?? cached?.storagePath;
    if (storagePath === undefined || storagePath === "") {
      throw new Error("Unknown recording; list SD recordings first or pass storagePath");
    }
    const cipherId = options.cipherId ?? cached?.cipherId;
    if (cipherId === undefined) {
      throw new Error("cipherId is required for SD card playback");
    }
    if (options.startOffsetMs !== undefined && options.startOffsetMs > 0) {
      // The camera streams a recording from its start; seeking is not available.
      this.log("debug", "SD playback start offset ignored: seeking is not supported");
    }
    await this.ensureStationConnected(device.getStationSerial());
    await this.requireEufy().startStationDownload(serial, storagePath, cipherId);
  }

  async stopSdPlayback(serial: string): Promise<void> {
    await this.requireCamera(serial);
    await this.requireEufy().cancelStationDownload(serial);
  }
}

// -----------------------------------------------------------------------------
// SD query row mapping
// -----------------------------------------------------------------------------

function normaliseEventTime(eventTime: number): number {
  const now = Date.now();
  const oneDayMs = 24 * 60 * 60 * 1000;
  return Number.isFinite(eventTime) && Math.abs(now - eventTime) < oneDayMs ? eventTime : now;
}

function rawFromLocal(row: DatabaseQueryLocal): RawSdRecord {
  return {
    deviceSerial: row.device_sn,
    recordId: row.record_id,
    startMs: row.history.start_time.getTime(),
    endMs: row.history.end_time.getTime(),
    storagePath: row.history.storage_path,
    thumbPath: row.history.thumb_path === "" ? undefined : row.history.thumb_path,
    cipherId: row.history.cipher_id,
    sizeBytes: undefined,
    trigger: row.history.trigger_type,
  };
}

function rawFromByDate(row: DatabaseQueryByDate): RawSdRecord {
  return {
    deviceSerial: row.device_sn,
    recordId: row.record_id,
    startMs: row.start_time.getTime(),
    endMs: row.end_time.getTime(),
    storagePath: row.storage_path,
    thumbPath: row.thumb_path === "" ? undefined : row.thumb_path,
    cipherId: row.cipher_id,
    sizeBytes: positiveNumber(row.folder_size),
    trigger: row.trigger_type,
  };
}
