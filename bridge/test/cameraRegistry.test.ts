import assert from "node:assert/strict";
import { describe, it } from "node:test";

import { CameraRegistry } from "../src/eufy/cameraRegistry.js";

// Synthetic serials only; these are not real hardware identifiers.
const SERIAL_A = "TESTSERIAL0000A1";
const SERIAL_B = "TESTSERIAL0000B2";
const SERIAL_C = "TESTSERIAL0000C3";

describe("CameraRegistry", () => {
  it("derives deterministic IDs across fresh instances", () => {
    const first = new CameraRegistry().registerDevice(SERIAL_A, "Front Door");
    const second = new CameraRegistry().registerDevice(SERIAL_A, "Front Door");
    assert.equal(first, second);
    assert.match(first, /^cam-front-door-[0-9a-f]{8}$/);
  });

  it("is idempotent per serial and keeps the ID when the camera is renamed", () => {
    const registry = new CameraRegistry();
    const id = registry.registerDevice(SERIAL_A, "Garage");
    assert.equal(registry.registerDevice(SERIAL_A, "Renamed Camera"), id);
    assert.equal(registry.entries().length, 1);
  });

  it("gives distinct IDs to different serials with identical names", () => {
    const registry = new CameraRegistry();
    const a = registry.registerDevice(SERIAL_A, "Backyard");
    const b = registry.registerDevice(SERIAL_B, "Backyard");
    assert.notEqual(a, b);
    assert.equal(registry.getSerial(a), SERIAL_A);
    assert.equal(registry.getSerial(b), SERIAL_B);
  });

  it("falls back to a hash-only ID when the name has no usable characters", () => {
    const registry = new CameraRegistry();
    const id = registry.registerDevice(SERIAL_A, "  ***  ");
    assert.match(id, /^cam-[0-9a-f]{12}$/);
  });

  it("slugifies names to lowercase ASCII, collapsed hyphens, max 24 chars", () => {
    const registry = new CameraRegistry();
    const id = registry.registerDevice(
      SERIAL_A,
      "  Café   --  Ünder the VERY long & winding Porch Roof Cam ",
    );
    const slug = /^cam-(.+)-[0-9a-f]{8}$/.exec(id)?.[1];
    assert.ok(slug !== undefined, `unexpected id shape: ${id}`);
    assert.match(slug, /^[a-z0-9]+(?:-[a-z0-9]+)*$/);
    assert.ok(slug.length <= 24);
    assert.ok(slug.startsWith("cafe-under-the-very"));
  });

  it("honours serialToCameraId overrides and supports reverse lookup", () => {
    const registry = new CameraRegistry({ [SERIAL_A]: "front-door" });
    assert.equal(registry.registerDevice(SERIAL_A, "Whatever Name"), "front-door");
    assert.equal(registry.getCameraId(SERIAL_A), "front-door");
    assert.equal(registry.getSerial("front-door"), SERIAL_A);
    assert.equal(registry.hasCameraId("front-door"), true);
    assert.equal(registry.hasCameraId("unknown"), false);
    assert.equal(registry.getSerial("unknown"), undefined);
  });

  it("validates overrides: empty, malformed, duplicate and serial-leaking IDs", () => {
    assert.throws(() => new CameraRegistry({ [SERIAL_A]: "" }), /non-empty/);
    assert.throws(() => new CameraRegistry({ [SERIAL_A]: "has space" }), /must match/);
    assert.throws(() => new CameraRegistry({ [SERIAL_A]: "same", [SERIAL_B]: "same" }), /same cameraId/);
    assert.throws(() => new CameraRegistry({ [SERIAL_A]: `cam-${SERIAL_A.toLowerCase()}` }), /serial/);
    assert.throws(() => new CameraRegistry({ "": "ok-id" }), /empty serial/);
  });

  it("never lets a derived ID take an ID reserved by an override", () => {
    const probe = new CameraRegistry().registerDevice(SERIAL_B, "Shed");
    const registry = new CameraRegistry({ [SERIAL_A]: probe });
    const derived = registry.registerDevice(SERIAL_B, "Shed");
    assert.notEqual(derived, probe);
    assert.equal(registry.registerDevice(SERIAL_A, "Anything"), probe);
    assert.equal(registry.getSerial(probe), SERIAL_A);
    assert.equal(registry.getSerial(derived), SERIAL_B);
  });

  it("removeBySerial frees the mapping in both directions", () => {
    const registry = new CameraRegistry();
    const id = registry.registerDevice(SERIAL_A, "Porch");
    assert.equal(registry.removeBySerial(SERIAL_A), id);
    assert.equal(registry.getCameraId(SERIAL_A), undefined);
    assert.equal(registry.getSerial(id), undefined);
    assert.equal(registry.hasCameraId(id), false);
    assert.equal(registry.removeBySerial(SERIAL_A), undefined);
  });

  it("lists entries and clear() empties the registry", () => {
    const registry = new CameraRegistry();
    const a = registry.registerDevice(SERIAL_A, "One");
    const b = registry.registerDevice(SERIAL_B, "Two");
    assert.deepEqual(
      registry.entries().sort((x, y) => x.cameraId.localeCompare(y.cameraId)),
      [
        { cameraId: a, serial: SERIAL_A },
        { cameraId: b, serial: SERIAL_B },
      ].sort((x, y) => x.cameraId.localeCompare(y.cameraId)),
    );
    registry.clear();
    assert.deepEqual(registry.entries(), []);
  });

  it("never embeds the hardware serial in a generated cameraId", () => {
    const registry = new CameraRegistry();
    const names = [
      "Front Door",
      "",
      SERIAL_A, // a camera named after its own serial
      SERIAL_B.toLowerCase(),
      `Cam ${SERIAL_C}`,
    ];
    const serials = [SERIAL_A, SERIAL_B, SERIAL_C, "TESTSERIAL0000D4", "TESTSERIAL0000E5"];
    serials.forEach((serial, index) => {
      const id = registry.registerDevice(serial, names[index] ?? "");
      assert.ok(
        !id.toLowerCase().includes(serial.toLowerCase()),
        `cameraId must not contain the serial (got ${id})`,
      );
    });
    for (const { cameraId, serial } of registry.entries()) {
      assert.ok(!cameraId.toLowerCase().includes(serial.toLowerCase()));
    }
  });
});
