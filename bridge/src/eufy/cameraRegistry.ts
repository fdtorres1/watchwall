import { createHash } from "node:crypto";

const MAX_SLUG_LENGTH = 24;
const MAX_CAMERA_ID_LENGTH = 64;
/** URL/path-safe, no whitespace; what a wire camera ID may look like. */
const CAMERA_ID_PATTERN = /^[A-Za-z0-9._~-]+$/;

function sha256Hex(value: string): string {
  return createHash("sha256").update(value, "utf8").digest("hex");
}

/** Lowercase ASCII `[a-z0-9-]`, collapsed hyphens, trimmed, max 24 chars. */
function slugify(name: string): string {
  const slug = name
    .normalize("NFKD")
    .replace(/\p{M}+/gu, "")
    .toLowerCase()
    .replace(/[^a-z0-9]+/g, "-")
    .replace(/^-+|-+$/g, "")
    .slice(0, MAX_SLUG_LENGTH)
    .replace(/-+$/g, "");
  return slug;
}

/** True when `cameraId` embeds the raw serial (case-insensitive). */
function leaksSerial(cameraId: string, serial: string): boolean {
  return cameraId.toLowerCase().includes(serial.toLowerCase());
}

function validateCameraId(cameraId: unknown): string {
  if (typeof cameraId !== "string" || cameraId.length === 0) {
    throw new Error("cameraId overrides must be non-empty strings");
  }
  if (cameraId.length > MAX_CAMERA_ID_LENGTH || !CAMERA_ID_PATTERN.test(cameraId)) {
    // Do not echo the value: it is operator-provided config and may be mistyped.
    throw new Error(
      `cameraId overrides must match ${CAMERA_ID_PATTERN.source} and be at most ${MAX_CAMERA_ID_LENGTH} characters`,
    );
  }
  return cameraId;
}

/**
 * Maps internal Eufy device serial numbers to opaque, public camera IDs.
 *
 * Raw hardware serial numbers must never reach the wire or the logs; every
 * outward-facing identifier goes through this registry.
 */
export class CameraRegistry {
  private readonly serialToId = new Map<string, string>();
  private readonly idToSerial = new Map<string, string>();
  private readonly overrides = new Map<string, string>();
  /** cameraId → serial for configured overrides, so derived IDs never steal one. */
  private readonly reservedIds = new Map<string, string>();

  constructor(serialToCameraId?: Record<string, string>) {
    if (serialToCameraId === undefined) {
      return;
    }
    for (const [serial, rawId] of Object.entries(serialToCameraId)) {
      if (serial.length === 0) {
        throw new Error("serialToCameraId contains an empty serial");
      }
      const cameraId = validateCameraId(rawId);
      if (leaksSerial(cameraId, serial)) {
        throw new Error("cameraId overrides must not contain the device serial");
      }
      const existing = this.reservedIds.get(cameraId);
      if (existing !== undefined && existing !== serial) {
        throw new Error("serialToCameraId maps multiple serials to the same cameraId");
      }
      this.overrides.set(serial, cameraId);
      this.reservedIds.set(cameraId, serial);
    }
  }

  /**
   * Registers a device and returns its public camera ID. Idempotent: an already
   * registered serial keeps its ID even if the camera is renamed later.
   */
  registerDevice(serial: string, name: string): string {
    if (typeof serial !== "string" || serial.length === 0) {
      throw new Error("serial must be a non-empty string");
    }
    const existing = this.serialToId.get(serial);
    if (existing !== undefined) {
      return existing;
    }

    const override = this.overrides.get(serial);
    const cameraId = override ?? this.deriveCameraId(serial, name);
    this.serialToId.set(serial, cameraId);
    this.idToSerial.set(cameraId, serial);
    return cameraId;
  }

  getCameraId(serial: string): string | undefined {
    return this.serialToId.get(serial);
  }

  getSerial(cameraId: string): string | undefined {
    return this.idToSerial.get(cameraId);
  }

  hasCameraId(cameraId: string): boolean {
    return this.idToSerial.has(cameraId);
  }

  removeBySerial(serial: string): string | undefined {
    const cameraId = this.serialToId.get(serial);
    if (cameraId === undefined) {
      return undefined;
    }
    this.serialToId.delete(serial);
    this.idToSerial.delete(cameraId);
    return cameraId;
  }

  entries(): Array<{ cameraId: string; serial: string }> {
    return [...this.serialToId.entries()].map(([serial, cameraId]) => ({ cameraId, serial }));
  }

  clear(): void {
    this.serialToId.clear();
    this.idToSerial.clear();
  }

  private deriveCameraId(serial: string, name: string): string {
    const digest = sha256Hex(serial);
    const slug = slugify(name);

    const bases: string[] = [];
    if (slug !== "") {
      bases.push(`cam-${slug}-${digest.slice(0, 8)}`);
    }
    // Fallbacks: used when there is no usable name, or the name/hash happens to
    // contain the serial. Longer hash prefixes make accidental overlap with a
    // (very short) serial ever less likely.
    for (const length of [12, 16, 24, 32, 64]) {
      bases.push(`cam-${digest.slice(0, length)}`);
    }

    for (const base of bases) {
      if (leaksSerial(base, serial)) {
        continue;
      }
      let candidate = base;
      for (let suffix = 2; this.isTakenByOther(candidate, serial); suffix += 1) {
        candidate = `${base}-${suffix}`;
      }
      if (!leaksSerial(candidate, serial)) {
        return candidate;
      }
    }
    throw new Error("Unable to derive a camera ID that does not embed the device serial");
  }

  private isTakenByOther(cameraId: string, serial: string): boolean {
    const assigned = this.idToSerial.get(cameraId);
    if (assigned !== undefined && assigned !== serial) {
      return true;
    }
    const reservedFor = this.reservedIds.get(cameraId);
    return reservedFor !== undefined && reservedFor !== serial;
  }
}
