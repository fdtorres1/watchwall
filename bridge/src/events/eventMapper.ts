import { createHash, randomUUID } from "node:crypto";

import type {
  AdapterBatteryTelemetry,
  AdapterDeviceEvent,
  AdapterDeviceInfo,
  EufyClientAdapter,
} from "../eufy/adapter.js";
import type { CameraRegistry } from "../eufy/cameraRegistry.js";
import type {
  BatterySolarTelemetry,
  BridgeCameraDescriptor,
  BridgeError,
  BridgeErrorCode,
  EventKind,
  EventRecord,
  SnapshotMetadata,
} from "../protocol/types.js";
import { normalizeChargingStatus, normalizeEventKind } from "../protocol/types.js";
import type { Logger } from "../util/logger.js";

export interface PushEventPayload {
  event: EventRecord;
  thumbnail_base64?: string;
  thumbnail_mime_type?: string;
}

export interface EventMapperOptions {
  adapter: EufyClientAdapter;
  registry: CameraRegistry;
  logger: Logger;
  /** Suppress repeated `(camera_id, kind)` events within this window. Default 2000 ms. */
  dedupWindowMs?: number;
  now?: () => number;
  onCameraStateUpdated?: (camera: BridgeCameraDescriptor) => void;
  onPushEvent?: (payload: PushEventPayload) => void;
  onMotionDetected?: (cameraId: string, camera: BridgeCameraDescriptor) => void;
}

/**
 * Domain error carrying a wire-ready {@link BridgeError}. Callers (e.g. the IPC
 * service) read `err.bridgeError` to build an `error` message.
 */
export class BridgeOperationError extends Error {
  readonly bridgeError: BridgeError;

  constructor(code: BridgeErrorCode, message: string, retryable?: boolean) {
    super(message);
    this.name = "BridgeOperationError";
    this.bridgeError = {
      code,
      message,
      ...(retryable !== undefined ? { retryable } : {}),
    };
  }
}

export function bridgeOperationError(
  code: BridgeErrorCode,
  message: string,
  retryable?: boolean,
): BridgeOperationError {
  return new BridgeOperationError(code, message, retryable);
}

/** Extracts the wire error from a thrown value, falling back to `internal`. */
export function toBridgeError(error: unknown, fallback: BridgeErrorCode = "internal"): BridgeError {
  if (error instanceof BridgeOperationError) return error.bridgeError;
  if (typeof error === "object" && error !== null && "bridgeError" in error) {
    const candidate = (error as { bridgeError?: unknown }).bridgeError;
    if (typeof candidate === "object" && candidate !== null
      && typeof (candidate as BridgeError).code === "string"
      && typeof (candidate as BridgeError).message === "string") {
      return candidate as BridgeError;
    }
  }
  return { code: fallback, message: "Unexpected bridge error" };
}

const DEFAULT_DEDUP_WINDOW_MS = 2000;
const MOTION_KINDS: ReadonlySet<EventKind> = new Set<EventKind>(["motion", "person", "pet", "vehicle", "ring"]);
const MAX_ERROR_DETAIL_LENGTH = 200;

function escapeRegExp(value: string): string {
  return value.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
}

/** Strips raw serials from an error message so it is safe for the wire and logs. */
function scrubMessage(message: string, serials: readonly string[]): string {
  let out = message.replace(/\s+/g, " ").trim();
  for (const serial of serials) {
    if (serial !== "") out = out.replace(new RegExp(escapeRegExp(serial), "gi"), "<device>");
  }
  return out.length > MAX_ERROR_DETAIL_LENGTH ? `${out.slice(0, MAX_ERROR_DETAIL_LENGTH)}…` : out;
}

function mapBattery(telemetry: AdapterBatteryTelemetry | undefined): BatterySolarTelemetry | undefined {
  if (telemetry === undefined) return undefined;
  const mapped: BatterySolarTelemetry = {};
  if (telemetry.batteryPercent !== undefined) mapped.battery_percent = telemetry.batteryPercent;
  if (telemetry.chargingStatus !== undefined) {
    mapped.charging_status = normalizeChargingStatus(telemetry.chargingStatus);
  }
  if (telemetry.solarPanelConnected !== undefined) mapped.solar_panel_connected = telemetry.solarPanelConnected;
  if (telemetry.solarChargingMw !== undefined) mapped.solar_charging_mw = telemetry.solarChargingMw;
  if (telemetry.temperatureC !== undefined) mapped.temperature_c = telemetry.temperatureC;
  if (telemetry.wifiRssiDbm !== undefined) mapped.wifi_rssi_dbm = telemetry.wifiRssiDbm;
  if (telemetry.updatedAtMs !== undefined) mapped.updated_at_ms = telemetry.updatedAtMs;
  return Object.keys(mapped).length > 0 ? mapped : undefined;
}

function cloneDescriptor(descriptor: BridgeCameraDescriptor): BridgeCameraDescriptor {
  return {
    ...descriptor,
    ...(descriptor.capabilities !== undefined ? { capabilities: [...descriptor.capabilities] } : {}),
    ...(descriptor.battery_solar !== undefined ? { battery_solar: { ...descriptor.battery_solar } } : {}),
  };
}

interface DedupEntry {
  atMs: number;
  hadThumbnail: boolean;
  record: EventRecord;
}

/**
 * Translates adapter device inventory and events into wire DTOs. Raw hardware
 * serials stay inside this class and the {@link CameraRegistry}.
 */
export class EventMapper {
  private readonly adapter: EufyClientAdapter;
  private readonly registry: CameraRegistry;
  private readonly logger: Logger;
  private readonly dedupWindowMs: number;
  private readonly now: () => number;
  private readonly onCameraStateUpdated: ((camera: BridgeCameraDescriptor) => void) | undefined;
  private readonly onPushEvent: ((payload: PushEventPayload) => void) | undefined;
  private readonly onMotionDetected: ((cameraId: string, camera: BridgeCameraDescriptor) => void) | undefined;

  private readonly cameras = new Map<string, BridgeCameraDescriptor>();
  private readonly dedup = new Map<string, DedupEntry>();
  private disposed = false;

  private readonly handleDeviceAdded = (device: AdapterDeviceInfo): void => {
    if (this.disposed) return;
    this.safely(() => this.applyDevice(device, true));
  };

  private readonly handleDeviceUpdated = (device: AdapterDeviceInfo): void => {
    if (this.disposed) return;
    this.safely(() => this.applyDevice(device, true));
  };

  private readonly handleDeviceRemoved = (serial: string): void => {
    if (this.disposed) return;
    this.safely(() => this.applyRemoval(serial));
  };

  private readonly handleDeviceEvent = (event: AdapterDeviceEvent): void => {
    if (this.disposed) return;
    const cameraId = this.registry.getCameraId(event.serial);
    if (cameraId !== undefined && this.cameras.has(cameraId)) {
      this.safely(() => this.processEvent(cameraId, event));
      return;
    }
    // Unknown device: try to learn about it before dropping the event.
    void this.adapter.getDevice(event.serial).then(
      (device) => {
        if (this.disposed) return;
        if (device === undefined) {
          this.logger.warn("Dropping event for unknown device");
          return;
        }
        this.safely(() => {
          const id = this.applyDevice(device, true);
          this.processEvent(id, event);
        });
      },
      () => {
        this.logger.warn("Dropping event for device that could not be resolved");
      },
    );
  };

  constructor(options: EventMapperOptions) {
    this.adapter = options.adapter;
    this.registry = options.registry;
    this.logger = options.logger;
    this.dedupWindowMs = options.dedupWindowMs ?? DEFAULT_DEDUP_WINDOW_MS;
    this.now = options.now ?? Date.now;
    this.onCameraStateUpdated = options.onCameraStateUpdated;
    this.onPushEvent = options.onPushEvent;
    this.onMotionDetected = options.onMotionDetected;

    this.adapter.on("deviceAdded", this.handleDeviceAdded);
    this.adapter.on("deviceUpdated", this.handleDeviceUpdated);
    this.adapter.on("deviceRemoved", this.handleDeviceRemoved);
    this.adapter.on("deviceEvent", this.handleDeviceEvent);
  }

  /** Re-reads the device inventory from the adapter. Does not fire `onCameraStateUpdated`. */
  async syncDevices(): Promise<BridgeCameraDescriptor[]> {
    const devices = await this.adapter.listDevices();
    for (const device of devices) this.applyDevice(device, false);
    return this.listCameras();
  }

  listCameras(): BridgeCameraDescriptor[] {
    return [...this.cameras.values()].map(cloneDescriptor);
  }

  getCamera(cameraId: string): BridgeCameraDescriptor | undefined {
    const camera = this.cameras.get(cameraId);
    return camera === undefined ? undefined : cloneDescriptor(camera);
  }

  resolveSerial(cameraId: string): string | undefined {
    return this.registry.getSerial(cameraId);
  }

  async refreshSnapshot(cameraId: string): Promise<{ metadata: SnapshotMetadata; image_base64: string }> {
    const serial = this.registry.getSerial(cameraId);
    if (serial === undefined || !this.cameras.has(cameraId)) {
      throw new BridgeOperationError("camera_not_found", "Unknown camera", false);
    }

    let snapshot;
    try {
      snapshot = await this.adapter.captureSnapshot(serial);
    } catch (error) {
      const detail = error instanceof Error ? scrubMessage(error.message, [serial]) : "";
      const timedOut = error instanceof Error && (error.name === "TimeoutError" || /timed? ?out/i.test(error.message));
      this.logger.warn("Snapshot capture failed", { camera_id: cameraId, detail });
      throw new BridgeOperationError(
        timedOut ? "timeout" : "upstream_error",
        detail === "" ? "Snapshot capture failed" : `Snapshot capture failed: ${detail}`,
        true,
      );
    }

    const etag = createHash("sha256").update(snapshot.data).digest("hex").slice(0, 16);
    const metadata: SnapshotMetadata = {
      camera_id: cameraId,
      captured_at_ms: snapshot.capturedAtMs,
      content_type: snapshot.contentType,
      byte_len: snapshot.data.byteLength,
      ...(snapshot.width !== undefined ? { width: snapshot.width } : {}),
      ...(snapshot.height !== undefined ? { height: snapshot.height } : {}),
      etag,
    };
    return { metadata, image_base64: Buffer.from(snapshot.data).toString("base64") };
  }

  dispose(): void {
    if (this.disposed) return;
    this.disposed = true;
    this.adapter.off("deviceAdded", this.handleDeviceAdded);
    this.adapter.off("deviceUpdated", this.handleDeviceUpdated);
    this.adapter.off("deviceRemoved", this.handleDeviceRemoved);
    this.adapter.off("deviceEvent", this.handleDeviceEvent);
    this.dedup.clear();
  }

  // ---------------------------------------------------------------------------

  private toDescriptor(device: AdapterDeviceInfo, cameraId: string): BridgeCameraDescriptor {
    const battery = mapBattery(device.batterySolar);
    return {
      id: cameraId,
      name: device.name,
      ...(device.model !== undefined ? { model: device.model } : {}),
      power_mode: device.powerMode,
      capabilities: [...device.capabilities],
      ...(battery !== undefined ? { battery_solar: battery } : {}),
      online: device.online,
    };
  }

  /** Registers/updates the cached descriptor; returns the public camera id. */
  private applyDevice(device: AdapterDeviceInfo, notify: boolean): string {
    const cameraId = this.registry.registerDevice(device.serial, device.name);
    const descriptor = this.toDescriptor(device, cameraId);
    this.cameras.set(cameraId, descriptor);
    if (notify) this.emitCameraState(descriptor);
    return cameraId;
  }

  private applyRemoval(serial: string): void {
    const cameraId = this.registry.getCameraId(serial);
    if (cameraId === undefined) return;
    const cached = this.cameras.get(cameraId);
    if (cached !== undefined) {
      const offline: BridgeCameraDescriptor = { ...cached, online: false };
      this.cameras.set(cameraId, offline);
      this.emitCameraState(offline);
    }
    this.emitEvent(cameraId, { serial, kind: "camera_offline", occurredAtMs: this.now() });
    this.cameras.delete(cameraId);
    this.registry.removeBySerial(serial);
  }

  private processEvent(cameraId: string, event: AdapterDeviceEvent): void {
    this.emitEvent(cameraId, event);
  }

  private emitEvent(cameraId: string, event: AdapterDeviceEvent): void {
    const kind = normalizeEventKind(event.kind);
    const hasThumbnail = event.thumbnail !== undefined && event.thumbnail.byteLength > 0;
    const nowMs = this.now();

    this.pruneDedup(nowMs);
    const key = `${cameraId}\u0000${kind}`;
    const previous = this.dedup.get(key);
    let upgradeFrom: EventRecord | undefined;
    if (previous !== undefined && nowMs - previous.atMs < this.dedupWindowMs) {
      if (hasThumbnail && !previous.hadThumbnail) {
        // Upgrade: let the richer duplicate through once, without extending the window.
        previous.hadThumbnail = true;
        upgradeFrom = previous.record;
      } else {
        return;
      }
    }

    const occurredAtMs = upgradeFrom !== undefined
      ? upgradeFrom.occurred_at_ms
      : (Number.isFinite(event.occurredAtMs) ? Math.max(0, Math.trunc(event.occurredAtMs)) : nowMs);
    const label = event.label ?? upgradeFrom?.label;
    const confidence = event.confidence ?? upgradeFrom?.confidence;
    const recordingId = event.recordingId ?? upgradeFrom?.recording_id;
    const record: EventRecord = {
      id: upgradeFrom !== undefined ? upgradeFrom.id : `evt-${randomUUID()}`,
      camera_id: cameraId,
      kind,
      occurred_at_ms: occurredAtMs,
      ...(label !== undefined ? { label } : {}),
      ...(confidence !== undefined ? { confidence } : {}),
      ...(recordingId !== undefined ? { recording_id: recordingId } : {}),
      acknowledged: false,
    };
    if (previous !== undefined && upgradeFrom !== undefined) {
      previous.record = record;
    } else {
      this.dedup.set(key, { atMs: nowMs, hadThumbnail: hasThumbnail, record });
    }
    const payload: PushEventPayload = { event: { ...record } };
    if (hasThumbnail && event.thumbnail !== undefined) {
      payload.thumbnail_base64 = Buffer.from(event.thumbnail).toString("base64");
      payload.thumbnail_mime_type = event.thumbnailMimeType ?? "image/jpeg";
    }

    this.safely(() => this.onPushEvent?.(payload));

    const camera = this.cameras.get(cameraId);
    if (upgradeFrom === undefined && camera !== undefined && camera.power_mode === "battery_solar" && MOTION_KINDS.has(kind)) {
      const snapshot = cloneDescriptor(camera);
      this.safely(() => this.onMotionDetected?.(cameraId, snapshot));
    }
  }

  private pruneDedup(nowMs: number): void {
    for (const [key, entry] of this.dedup) {
      if (nowMs - entry.atMs >= this.dedupWindowMs) this.dedup.delete(key);
    }
  }

  private emitCameraState(descriptor: BridgeCameraDescriptor): void {
    const snapshot = cloneDescriptor(descriptor);
    this.safely(() => this.onCameraStateUpdated?.(snapshot));
  }

  private safely(fn: () => void): void {
    try {
      fn();
    } catch (error) {
      // Never let a listener bug (or an unexpected adapter payload) tear down the adapter emitter.
      this.logger.warn("Event mapper handler failed", { error: error instanceof Error ? error.name : "unknown" });
    }
  }
}
