import assert from "node:assert/strict";
import { describe, it } from "node:test";

import type { AdapterDeviceEvent, AdapterDeviceInfo } from "../src/eufy/adapter.js";
import { CameraRegistry } from "../src/eufy/cameraRegistry.js";
import { BridgeOperationError, EventMapper, toBridgeError } from "../src/events/eventMapper.js";
import type { PushEventPayload } from "../src/events/eventMapper.js";
import type { BridgeCameraDescriptor, EventKind } from "../src/protocol/types.js";
import type { Logger } from "../src/util/logger.js";
import { MOCK_JPEG_BYTES, MockEufyAdapter } from "./helpers/mockEufyAdapter.js";

const WIRED_SERIAL = "MOCK-SERIAL-WIRED-01";
const SOLAR_SERIAL = "MOCK-SERIAL-SOLAR-02";
const STATION_SERIAL = "MOCK-SERIAL-STATION-09";

const wired: AdapterDeviceInfo = {
  serial: WIRED_SERIAL,
  stationSerial: STATION_SERIAL,
  name: "Living Room",
  model: "eufyCam E330",
  powerMode: "wired",
  capabilities: ["rtsp", "p2p", "ptz"],
  online: true,
};

const solar: AdapterDeviceInfo = {
  serial: SOLAR_SERIAL,
  stationSerial: STATION_SERIAL,
  name: "Porch",
  powerMode: "battery_solar",
  capabilities: ["p2p", "sd_playback"],
  batterySolar: {
    batteryPercent: 82,
    chargingStatus: "solar_charging",
    solarPanelConnected: true,
    solarChargingMw: 1200,
    temperatureC: 21,
    wifiRssiDbm: -55,
    updatedAtMs: 1_700_000_000_000,
  },
  online: true,
};

function setup(overrides: { dedupWindowMs?: number } = {}) {
  const adapter = new MockEufyAdapter();
  const registry = new CameraRegistry();
  const warnings: string[] = [];
  const logger: Logger = {
    debug: () => undefined,
    info: () => undefined,
    warn: (message, fields) => warnings.push(JSON.stringify({ message, fields })),
    error: () => undefined,
  };
  const clock = { ms: 1_700_000_000_000 };
  const cameraUpdates: BridgeCameraDescriptor[] = [];
  const pushes: PushEventPayload[] = [];
  const motion: Array<{ cameraId: string; camera: BridgeCameraDescriptor }> = [];
  const mapper = new EventMapper({
    adapter,
    registry,
    logger,
    now: () => clock.ms,
    ...overrides,
    onCameraStateUpdated: (camera) => cameraUpdates.push(camera),
    onPushEvent: (payload) => pushes.push(payload),
    onMotionDetected: (cameraId, camera) => motion.push({ cameraId, camera }),
  });
  adapter.devices.set(wired.serial, wired);
  adapter.devices.set(solar.serial, solar);
  return { adapter, registry, mapper, clock, cameraUpdates, pushes, motion, warnings };
}

function event(serial: string, kind: AdapterDeviceEvent["kind"], extra: Partial<AdapterDeviceEvent> = {}): AdapterDeviceEvent {
  return { serial, kind, occurredAtMs: 1_700_000_000_500, ...extra };
}

const tick = () => new Promise<void>((resolve) => setImmediate(resolve));

describe("EventMapper inventory", () => {
  it("maps wired and battery_solar devices to opaque descriptors", async () => {
    const { mapper, registry, cameraUpdates } = setup();
    const cameras = await mapper.syncDevices();
    assert.equal(cameras.length, 2);
    assert.equal(cameraUpdates.length, 0, "syncDevices must not emit state updates");

    const living = cameras.find((c) => c.name === "Living Room");
    const porch = cameras.find((c) => c.name === "Porch");
    assert.ok(living && porch);
    assert.equal(living.id, registry.getCameraId(WIRED_SERIAL));
    assert.equal(living.model, "eufyCam E330");
    assert.equal(living.power_mode, "wired");
    assert.deepEqual(living.capabilities, ["rtsp", "p2p", "ptz"]);
    assert.equal(living.online, true);
    assert.equal("battery_solar" in living, false);

    assert.equal("model" in porch, false);
    assert.equal(porch.power_mode, "battery_solar");
    assert.deepEqual(porch.battery_solar, {
      battery_percent: 82,
      charging_status: "solar_charging",
      solar_panel_connected: true,
      solar_charging_mw: 1200,
      temperature_c: 21,
      wifi_rssi_dbm: -55,
      updated_at_ms: 1_700_000_000_000,
    });

    const wire = JSON.stringify(cameras);
    for (const serial of [WIRED_SERIAL, SOLAR_SERIAL, STATION_SERIAL]) {
      assert.ok(!wire.includes(serial), "raw serial leaked into descriptor");
    }

    assert.equal(mapper.getCamera(living.id)?.name, "Living Room");
    assert.equal(mapper.getCamera("missing"), undefined);
    assert.equal(mapper.resolveSerial(living.id), WIRED_SERIAL);
    assert.equal(mapper.resolveSerial("missing"), undefined);
    assert.deepEqual(mapper.listCameras(), cameras);
  });

  it("returns defensive copies", async () => {
    const { mapper } = setup();
    const [first] = await mapper.syncDevices();
    assert.ok(first);
    first.name = "tampered";
    first.capabilities?.push("talkback");
    assert.notEqual(mapper.getCamera(first.id)?.name, "tampered");
    assert.ok(!mapper.getCamera(first.id)?.capabilities?.includes("talkback"));
  });

  it("emits cameraStateUpdated for battery/solar updates and new devices", async () => {
    const { mapper, adapter, cameraUpdates } = setup();
    await mapper.syncDevices();

    adapter.addOrUpdateDevice({
      ...solar,
      batterySolar: { ...solar.batterySolar, batteryPercent: 40, chargingStatus: "not_charging" },
    });
    assert.equal(cameraUpdates.length, 1);
    assert.equal(cameraUpdates[0]?.battery_solar?.battery_percent, 40);
    assert.equal(cameraUpdates[0]?.battery_solar?.charging_status, "not_charging");
    assert.equal(mapper.listCameras().find((c) => c.name === "Porch")?.battery_solar?.battery_percent, 40);

    adapter.addOrUpdateDevice({ ...solar, batterySolar: {} });
    assert.equal("battery_solar" in (cameraUpdates[1] ?? {}), false, "empty telemetry omits battery_solar");

    adapter.addOrUpdateDevice({ ...wired, serial: "MOCK-SERIAL-NEW-03", name: "Garage", online: false });
    assert.equal(cameraUpdates.length, 3);
    assert.equal(cameraUpdates[2]?.name, "Garage");
    assert.equal(cameraUpdates[2]?.online, false);
    assert.equal(mapper.listCameras().length, 3);
    assert.ok(!JSON.stringify(cameraUpdates).includes("MOCK-SERIAL-NEW-03"));
  });

  it("marks removed devices offline, emits camera_offline and forgets them", async () => {
    const { mapper, adapter, registry, cameraUpdates, pushes } = setup();
    await mapper.syncDevices();
    const id = registry.getCameraId(SOLAR_SERIAL);
    assert.ok(id);

    adapter.removeDevice(SOLAR_SERIAL);
    assert.equal(cameraUpdates.at(-1)?.id, id);
    assert.equal(cameraUpdates.at(-1)?.online, false);
    assert.equal(pushes.length, 1);
    assert.equal(pushes[0]?.event.kind, "camera_offline");
    assert.equal(pushes[0]?.event.camera_id, id);
    assert.equal(mapper.getCamera(id), undefined);
    assert.equal(mapper.resolveSerial(id), undefined);

    adapter.removeDevice("MOCK-SERIAL-UNKNOWN-99");
    assert.equal(pushes.length, 1);
  });
});

describe("EventMapper events", () => {
  it("maps every event kind, falling back to unknown", async () => {
    const { mapper, adapter, pushes, registry } = setup();
    await mapper.syncDevices();
    const id = registry.getCameraId(WIRED_SERIAL);

    const kinds: EventKind[] = [
      "motion", "person", "pet", "vehicle", "ring", "sound", "crying", "battery_low", "camera_offline", "camera_online",
    ];
    for (const kind of kinds) adapter.emitDeviceEvent(event(WIRED_SERIAL, kind));
    adapter.emitDeviceEvent(event(WIRED_SERIAL, "definitely-not-a-kind" as EventKind));

    assert.deepEqual(pushes.map((p) => p.event.kind), [...kinds, "unknown"]);
    const ids = new Set(pushes.map((p) => p.event.id));
    assert.equal(ids.size, pushes.length, "event ids are unique");
    for (const { event: record } of pushes) {
      assert.equal(record.camera_id, id);
      assert.equal(record.acknowledged, false);
      assert.equal(record.occurred_at_ms, 1_700_000_000_500);
      assert.ok(record.id.startsWith("evt-"));
      assert.equal("duration_ms" in record, false);
    }
    assert.ok(!JSON.stringify(pushes).includes(WIRED_SERIAL));
  });

  it("carries label, confidence, recording id and inline thumbnails", async () => {
    const { mapper, adapter, pushes } = setup();
    await mapper.syncDevices();

    adapter.emitDeviceEvent(
      event(WIRED_SERIAL, "person", {
        label: "Courier",
        confidence: 0.91,
        recordingId: "rec-1",
        thumbnail: MOCK_JPEG_BYTES,
      }),
    );
    adapter.emitDeviceEvent(
      event(SOLAR_SERIAL, "pet", { thumbnail: new Uint8Array([1, 2, 3]), thumbnailMimeType: "image/png" }),
    );
    adapter.emitDeviceEvent(event(SOLAR_SERIAL, "sound"));

    const [person, pet, sound] = pushes;
    assert.equal(person?.event.label, "Courier");
    assert.equal(person?.event.confidence, 0.91);
    assert.equal(person?.event.recording_id, "rec-1");
    assert.equal(person?.thumbnail_base64, Buffer.from(MOCK_JPEG_BYTES).toString("base64"));
    assert.equal(person?.thumbnail_mime_type, "image/jpeg");
    assert.equal(pet?.thumbnail_base64, "AQID");
    assert.equal(pet?.thumbnail_mime_type, "image/png");
    assert.equal(sound && "thumbnail_base64" in sound, false);
    assert.equal(sound && "thumbnail_mime_type" in sound, false);
    assert.equal(sound?.event.label, undefined);
    assert.equal(sound && "label" in sound.event, false);
  });

  it("suppresses duplicate (camera, kind) events inside the dedup window", async () => {
    const { mapper, adapter, pushes, clock } = setup({ dedupWindowMs: 2000 });
    await mapper.syncDevices();

    adapter.emitDeviceEvent(event(WIRED_SERIAL, "motion"));
    clock.ms += 1999;
    adapter.emitDeviceEvent(event(WIRED_SERIAL, "motion"));
    adapter.emitDeviceEvent(event(SOLAR_SERIAL, "motion")); // different camera
    adapter.emitDeviceEvent(event(WIRED_SERIAL, "person")); // different kind
    assert.equal(pushes.length, 3);

    clock.ms += 2;
    adapter.emitDeviceEvent(event(WIRED_SERIAL, "motion"));
    assert.equal(pushes.length, 4);
  });

  it("lets a thumbnail-bearing duplicate through once", async () => {
    const { mapper, adapter, pushes } = setup();
    await mapper.syncDevices();

    adapter.emitDeviceEvent(event(WIRED_SERIAL, "motion"));
    adapter.emitDeviceEvent(event(WIRED_SERIAL, "motion", { thumbnail: MOCK_JPEG_BYTES }));
    adapter.emitDeviceEvent(event(WIRED_SERIAL, "motion", { thumbnail: MOCK_JPEG_BYTES }));
    adapter.emitDeviceEvent(event(WIRED_SERIAL, "motion"));
    assert.equal(pushes.length, 2);
    assert.equal(pushes[0]?.thumbnail_base64, undefined);
    assert.ok(pushes[1]?.thumbnail_base64);
    assert.equal(pushes[1]?.event.id, pushes[0]?.event.id);
  });

  it("preserves event identity and metadata on thumbnail enrichment without re-triggering motion", async () => {
    const { mapper, adapter, pushes, motion, clock } = setup({ dedupWindowMs: 2000 });
    await mapper.syncDevices();

    adapter.emitDeviceEvent(
      event(SOLAR_SERIAL, "person", {
        label: "Courier",
        confidence: 0.91,
        recordingId: "rec-1",
        occurredAtMs: 1_700_000_000_500,
      }),
    );
    clock.ms += 700;
    adapter.emitDeviceEvent(
      event(SOLAR_SERIAL, "person", {
        occurredAtMs: 1_700_000_001_200,
        thumbnail: MOCK_JPEG_BYTES,
      }),
    );
    adapter.emitDeviceEvent(
      event(SOLAR_SERIAL, "person", {
        occurredAtMs: 1_700_000_001_500,
        thumbnail: MOCK_JPEG_BYTES,
      }),
    );
    adapter.emitDeviceEvent(event(SOLAR_SERIAL, "person", { occurredAtMs: 1_700_000_001_600 }));

    assert.equal(pushes.length, 2);
    assert.equal(motion.length, 1);
    const [initial, enriched] = pushes;
    assert.ok(initial && enriched);
    assert.equal(enriched.event.id, initial.event.id);
    assert.equal(enriched.event.occurred_at_ms, 1_700_000_000_500);
    assert.equal(enriched.event.label, "Courier");
    assert.equal(enriched.event.confidence, 0.91);
    assert.equal(enriched.event.recording_id, "rec-1");
    assert.equal(enriched.thumbnail_base64, Buffer.from(MOCK_JPEG_BYTES).toString("base64"));

    clock.ms += 1301;
    adapter.emitDeviceEvent(event(SOLAR_SERIAL, "person", { occurredAtMs: 1_700_000_003_000 }));
    assert.equal(pushes.length, 3);
    assert.equal(motion.length, 2);
    assert.notEqual(pushes[2]?.event.id, initial.event.id);
  });

  it("triggers onMotionDetected only for battery_solar cameras and motion-like kinds", async () => {
    const { mapper, adapter, motion, registry, clock } = setup({ dedupWindowMs: 0 });
    await mapper.syncDevices();
    const solarId = registry.getCameraId(SOLAR_SERIAL);

    for (const kind of ["motion", "person", "pet", "vehicle", "ring"] as const) {
      adapter.emitDeviceEvent(event(SOLAR_SERIAL, kind));
      clock.ms += 1;
    }
    assert.equal(motion.length, 5);
    assert.ok(motion.every((m) => m.cameraId === solarId && m.camera.power_mode === "battery_solar"));
    assert.ok(!JSON.stringify(motion).includes(SOLAR_SERIAL));

    for (const kind of ["sound", "crying", "battery_low", "camera_online", "camera_offline"] as const) {
      adapter.emitDeviceEvent(event(SOLAR_SERIAL, kind));
    }
    adapter.emitDeviceEvent(event(WIRED_SERIAL, "motion"));
    adapter.emitDeviceEvent(event(WIRED_SERIAL, "ring"));
    assert.equal(motion.length, 5);
  });

  it("resolves events for devices that were never synced via getDevice", async () => {
    const { mapper, adapter, pushes, cameraUpdates, warnings } = setup();
    // never call syncDevices(); the adapter knows the device but the mapper does not
    adapter.emitDeviceEvent(event(SOLAR_SERIAL, "motion"));
    await tick();
    assert.equal(pushes.length, 1);
    assert.equal(cameraUpdates.length, 1, "newly discovered camera is announced");
    assert.equal(mapper.listCameras().length, 1);

    adapter.emitDeviceEvent(event("MOCK-SERIAL-UNKNOWN-99", "motion"));
    await tick();
    assert.equal(pushes.length, 1);
    assert.equal(warnings.length, 1);
    assert.ok(!warnings[0]?.includes("MOCK-SERIAL-UNKNOWN-99"));
  });

  it("isolates listener failures and stops after dispose", async () => {
    const adapter = new MockEufyAdapter();
    adapter.devices.set(wired.serial, wired);
    const warnings: string[] = [];
    const mapper = new EventMapper({
      adapter,
      registry: new CameraRegistry(),
      logger: { debug() {}, info() {}, warn: (m) => warnings.push(m), error() {} },
      onPushEvent: () => {
        throw new Error("listener bug");
      },
    });
    await mapper.syncDevices();
    assert.doesNotThrow(() => adapter.emitDeviceEvent(event(WIRED_SERIAL, "motion")));
    assert.equal(warnings.length, 1);

    mapper.dispose();
    for (const name of ["deviceAdded", "deviceUpdated", "deviceRemoved", "deviceEvent"] as const) {
      assert.equal(adapter.listenerCount(name), 0);
    }
  });
});

describe("EventMapper snapshots", () => {
  it("returns metadata and base64 image bytes", async () => {
    const { mapper, adapter, registry } = setup();
    await mapper.syncDevices();
    const id = registry.getCameraId(WIRED_SERIAL);
    assert.ok(id);

    const result = await mapper.refreshSnapshot(id);
    assert.deepEqual(adapter.snapshotCalls, [WIRED_SERIAL]);
    assert.equal(result.image_base64, Buffer.from(MOCK_JPEG_BYTES).toString("base64"));
    assert.equal(result.metadata.camera_id, id);
    assert.equal(result.metadata.content_type, "image/jpeg");
    assert.equal(result.metadata.byte_len, MOCK_JPEG_BYTES.byteLength);
    assert.equal(result.metadata.captured_at_ms, adapter.snapshot.capturedAtMs);
    assert.equal(result.metadata.width, 1920);
    assert.equal(result.metadata.height, 1080);
    assert.match(result.metadata.etag ?? "", /^[0-9a-f]{16}$/);

    const again = await mapper.refreshSnapshot(id);
    assert.equal(again.metadata.etag, result.metadata.etag, "etag is deterministic");

    adapter.snapshot = { data: new Uint8Array([9, 9, 9]), contentType: "image/jpeg", capturedAtMs: 5 };
    const other = await mapper.refreshSnapshot(id);
    assert.notEqual(other.metadata.etag, result.metadata.etag);
    assert.equal("width" in other.metadata, false);
    assert.ok(!JSON.stringify(result.metadata).includes(WIRED_SERIAL));
  });

  it("throws camera_not_found for unknown cameras", async () => {
    const { mapper } = setup();
    await mapper.syncDevices();
    await assert.rejects(mapper.refreshSnapshot("cam-nope"), (error: unknown) => {
      assert.ok(error instanceof BridgeOperationError);
      assert.equal(error.bridgeError.code, "camera_not_found");
      assert.deepEqual(toBridgeError(error), error.bridgeError);
      return true;
    });
  });

  it("throws upstream_error without leaking the serial when capture fails", async () => {
    const { mapper, adapter, registry } = setup();
    await mapper.syncDevices();
    const id = registry.getCameraId(WIRED_SERIAL);
    assert.ok(id);
    adapter.onCaptureSnapshot = (serial) => {
      throw new Error(`device ${serial} refused snapshot`);
    };
    await assert.rejects(mapper.refreshSnapshot(id), (error: unknown) => {
      assert.ok(error instanceof BridgeOperationError);
      assert.equal(error.bridgeError.code, "upstream_error");
      assert.equal(error.bridgeError.retryable, true);
      assert.ok(!error.bridgeError.message.includes(WIRED_SERIAL));
      assert.ok(!error.message.includes(WIRED_SERIAL));
      return true;
    });
  });

  it("toBridgeError falls back for foreign errors", () => {
    assert.deepEqual(toBridgeError(new Error("boom")), { code: "internal", message: "Unexpected bridge error" });
    assert.equal(toBridgeError("x", "upstream_error").code, "upstream_error");
  });
});
