import { EventEmitter } from "node:events";

import type {
  AdapterDeviceEvent,
  AdapterDeviceInfo,
  AdapterEventMap,
  AdapterLiveStream,
  AdapterLoginOptions,
  AdapterPtzDirection,
  AdapterSdRecording,
  AdapterSnapshot,
  EufyClientAdapter,
} from "../../src/eufy/adapter.js";

type Maybe<T> = T | Promise<T>;

export interface PanTiltCall {
  serial: string;
  direction: AdapterPtzDirection;
  options?: { durationMs?: number; speed?: number };
}

export interface ListSdCall {
  serial: string;
  options?: { fromMs?: number; toMs?: number; limit?: number };
}

export interface StartSdCall {
  serial: string;
  options: { recordingId: string; storagePath?: string; cipherId?: number; startOffsetMs?: number };
}

/** Minimal JPEG-ish payload (SOI + JFIF marker + EOI) used as the default snapshot. */
export const MOCK_JPEG_BYTES = new Uint8Array([0xff, 0xd8, 0xff, 0xe0, 0x00, 0x10, 0x4a, 0x46, 0xff, 0xd9]);

/**
 * Programmable in-memory {@link EufyClientAdapter}. Records every call, lets
 * tests inject behaviour via hooks, and exposes `emit*` helpers to simulate
 * upstream events. Shared by the auth, event-mapper and IPC tests.
 */
export class MockEufyAdapter implements EufyClientAdapter {
  private readonly emitter = new EventEmitter();

  // --- programmable state ---------------------------------------------------
  connected = false;
  pushConnected = false;
  readonly devices = new Map<string, AdapterDeviceInfo>();
  readonly sdRecordings = new Map<string, AdapterSdRecording[]>();
  snapshot: AdapterSnapshot = {
    data: MOCK_JPEG_BYTES,
    contentType: "image/jpeg",
    capturedAtMs: 1_700_000_000_000,
    width: 1920,
    height: 1080,
  };

  // --- call history ---------------------------------------------------------
  readonly connectCalls: Array<AdapterLoginOptions | undefined> = [];
  closeCalls = 0;
  readonly panTiltCalls: PanTiltCall[] = [];
  readonly stopPanTiltCalls: string[] = [];
  readonly presetCalls: Array<{ serial: string; presetId: string }> = [];
  readonly calibrateCalls: string[] = [];
  readonly startLivestreamCalls: Array<{ serial: string; options?: { highDef?: boolean } }> = [];
  readonly stopLivestreamCalls: string[] = [];
  readonly prewarmCalls: string[] = [];
  readonly listSdCalls: ListSdCall[] = [];
  readonly startSdCalls: StartSdCall[] = [];
  readonly stopSdCalls: string[] = [];
  readonly snapshotCalls: string[] = [];

  // --- hooks (a hook fully replaces the default behaviour; throw to inject errors) ---
  /** Default (no hook): marks the adapter connected and emits `connected`. */
  onConnect?: (options?: AdapterLoginOptions) => Maybe<void>;
  onStartLivestream?: (serial: string, options?: { highDef?: boolean }) => Maybe<void>;
  onStartSdPlayback?: (serial: string, options: StartSdCall["options"]) => Maybe<void>;
  onCaptureSnapshot?: (serial: string) => Maybe<AdapterSnapshot>;

  // --- listener plumbing ----------------------------------------------------
  on<K extends keyof AdapterEventMap>(event: K, listener: AdapterEventMap[K]): void {
    this.emitter.on(event, listener);
  }

  off<K extends keyof AdapterEventMap>(event: K, listener: AdapterEventMap[K]): void {
    this.emitter.off(event, listener);
  }

  listenerCount(event: keyof AdapterEventMap): number {
    return this.emitter.listenerCount(event);
  }

  private emit<K extends keyof AdapterEventMap>(event: K, ...args: Parameters<AdapterEventMap[K]>): void {
    this.emitter.emit(event, ...args);
  }

  // --- EufyClientAdapter ----------------------------------------------------
  async connect(options?: AdapterLoginOptions): Promise<void> {
    this.connectCalls.push(options);
    if (this.onConnect !== undefined) {
      await this.onConnect(options);
      return;
    }
    this.emitConnected();
  }

  async close(): Promise<void> {
    this.closeCalls += 1;
    this.connected = false;
    this.pushConnected = false;
  }

  isConnected(): boolean {
    return this.connected;
  }

  isPushConnected(): boolean {
    return this.pushConnected;
  }

  async listDevices(): Promise<AdapterDeviceInfo[]> {
    return [...this.devices.values()];
  }

  async getDevice(serial: string): Promise<AdapterDeviceInfo | undefined> {
    return this.devices.get(serial);
  }

  async captureSnapshot(serial: string): Promise<AdapterSnapshot> {
    this.snapshotCalls.push(serial);
    if (this.onCaptureSnapshot !== undefined) return this.onCaptureSnapshot(serial);
    return this.snapshot;
  }

  async startLivestream(serial: string, options?: { highDef?: boolean }): Promise<void> {
    this.startLivestreamCalls.push(options === undefined ? { serial } : { serial, options });
    await this.onStartLivestream?.(serial, options);
  }

  async stopLivestream(serial: string): Promise<void> {
    this.stopLivestreamCalls.push(serial);
  }

  async prewarmConnection(serial: string): Promise<void> {
    this.prewarmCalls.push(serial);
  }

  async panAndTilt(
    serial: string,
    direction: AdapterPtzDirection,
    options?: { durationMs?: number; speed?: number },
  ): Promise<void> {
    this.panTiltCalls.push(options === undefined ? { serial, direction } : { serial, direction, options });
  }

  async stopPanTilt(serial: string): Promise<void> {
    this.stopPanTiltCalls.push(serial);
  }

  async goToPreset(serial: string, presetId: string): Promise<void> {
    this.presetCalls.push({ serial, presetId });
  }

  async calibratePtz(serial: string): Promise<void> {
    this.calibrateCalls.push(serial);
  }

  async listSdRecordings(
    serial: string,
    options?: { fromMs?: number; toMs?: number; limit?: number },
  ): Promise<AdapterSdRecording[]> {
    this.listSdCalls.push(options === undefined ? { serial } : { serial, options });
    let recordings = (this.sdRecordings.get(serial) ?? []).filter(
      (r) =>
        (options?.fromMs === undefined || r.endTimeMs >= options.fromMs)
        && (options?.toMs === undefined || r.startTimeMs <= options.toMs),
    );
    if (options?.limit !== undefined) recordings = recordings.slice(0, options.limit);
    return recordings;
  }

  async startSdPlayback(serial: string, options: StartSdCall["options"]): Promise<void> {
    this.startSdCalls.push({ serial, options });
    await this.onStartSdPlayback?.(serial, options);
  }

  async stopSdPlayback(serial: string): Promise<void> {
    this.stopSdCalls.push(serial);
  }

  // --- test helpers: trigger upstream events --------------------------------
  emitConnected(): void {
    this.connected = true;
    this.emit("connected");
  }

  emitDisconnected(reason?: string): void {
    this.connected = false;
    this.emit("disconnected", reason);
  }

  emitConnectionError(error: Error | string): void {
    this.emit("connectionError", typeof error === "string" ? new Error(error) : error);
  }

  /** `rawOrDataUriImage` may be raw base64 or a `data:<mime>;base64,` URI. */
  emitCaptcha(captchaId: string, rawOrDataUriImage: string): void {
    this.emit("captchaRequired", { captchaId, captchaImage: rawOrDataUriImage });
  }

  emitTwoFactor(payload: Parameters<AdapterEventMap["twoFactorRequired"]>[0] = {}): void {
    this.emit("twoFactorRequired", payload);
  }

  emitPersistentData(data: string): void {
    this.emit("persistentData", data);
  }

  /** Adds (`deviceAdded`) or replaces (`deviceUpdated`) a device. */
  addOrUpdateDevice(device: AdapterDeviceInfo): void {
    const existed = this.devices.has(device.serial);
    this.devices.set(device.serial, device);
    this.emit(existed ? "deviceUpdated" : "deviceAdded", device);
  }

  removeDevice(serial: string): void {
    this.devices.delete(serial);
    this.emit("deviceRemoved", serial);
  }

  emitDeviceEvent(event: AdapterDeviceEvent): void {
    this.emit("deviceEvent", event);
  }

  emitLivestream(serial: string, stream: AdapterLiveStream): void {
    this.emit("livestreamStarted", serial, stream);
  }

  emitLivestreamStopped(serial: string, reason?: string): void {
    this.emit("livestreamStopped", serial, reason);
  }

  emitSdPlayback(serial: string, stream: AdapterLiveStream): void {
    this.emit("sdPlaybackStarted", serial, stream);
  }

  emitSdPlaybackStopped(serial: string, reason?: string): void {
    this.emit("sdPlaybackStopped", serial, reason);
  }

  setSdRecordings(serial: string, recordings: AdapterSdRecording[]): void {
    this.sdRecordings.set(serial, recordings);
  }
}
