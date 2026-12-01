import {
  DEFAULT_BRIDGE_IPC_HOST,
  DEFAULT_BRIDGE_IPC_PATH,
  DEFAULT_BRIDGE_IPC_PORT,
} from "./protocol/types.js";
import type { LogLevel } from "./util/logger.js";

export interface BridgeConfig {
  host: string;
  port: number;
  path: string;
  dataDir: string;
  eufyUsername?: string;
  eufyPassword?: string;
  eufyCountry: string;
  trustedDeviceName: string;
  batteryIdleTimeoutSecs: number;
  wakeTimeoutMs: number;
  backpressureBytes: number;
  logLevel: LogLevel;
  wakeOnMotion: boolean;
  cameraIdMap: Record<string, string>;
}

export function assertLoopbackHost(host: string): string {
  switch (host.toLowerCase()) {
    case "127.0.0.1":
    case "::1":
    case "[::1]":
    case "localhost":
      return host;
    default:
      throw new Error("WATCHWALL_BRIDGE_HOST must be a loopback address");
  }
}

function readInt(env: NodeJS.ProcessEnv, key: string, fallback: number, max = Number.MAX_SAFE_INTEGER): number {
  const raw = env[key];
  if (raw === undefined) return fallback;
  const value = Number(raw);
  if (!/^\d+$/.test(raw) || !Number.isSafeInteger(value) || value > max) {
    throw new Error(`${key} must be an integer between 0 and ${max}`);
  }
  return value;
}

function readCameraIdMap(raw: string | undefined): Record<string, string> {
  const result: Record<string, string> = Object.create(null);
  if (raw === undefined) return result;

  const error = "WATCHWALL_BRIDGE_CAMERA_ID_MAP must be a JSON object with string values";
  let value: unknown;
  try {
    value = JSON.parse(raw);
  } catch {
    throw new Error(error);
  }
  if (typeof value !== "object" || value === null || Array.isArray(value)) throw new Error(error);
  for (const [key, id] of Object.entries(value)) {
    if (typeof id !== "string") throw new Error(error);
    result[key] = id;
  }
  return result;
}

export function loadConfig(env: NodeJS.ProcessEnv = process.env): BridgeConfig {
  const host = assertLoopbackHost(env.WATCHWALL_BRIDGE_HOST ?? DEFAULT_BRIDGE_IPC_HOST);
  const path = env.WATCHWALL_BRIDGE_PATH ?? DEFAULT_BRIDGE_IPC_PATH;
  if (!path.startsWith("/")) throw new Error("WATCHWALL_BRIDGE_PATH must start with /");

  const logLevel = env.WATCHWALL_BRIDGE_LOG_LEVEL ?? "info";
  if (logLevel !== "debug" && logLevel !== "info" && logLevel !== "warn" && logLevel !== "error") {
    throw new Error("WATCHWALL_BRIDGE_LOG_LEVEL must be debug, info, warn, or error");
  }
  const motion = env.WATCHWALL_BRIDGE_WAKE_ON_MOTION;

  return {
    host,
    port: readInt(env, "WATCHWALL_BRIDGE_PORT", DEFAULT_BRIDGE_IPC_PORT, 65535),
    path,
    dataDir: env.WATCHWALL_BRIDGE_DATA_DIR ?? env.WATCHWALL_DATA_DIR ?? "./data",
    eufyUsername: env.EUFY_USERNAME?.trim() || undefined,
    eufyPassword: env.EUFY_PASSWORD || undefined,
    eufyCountry: (env.EUFY_COUNTRY?.trim() || "US").toUpperCase(),
    trustedDeviceName: env.EUFY_TRUSTED_DEVICE_NAME?.trim() || "watchwall-bridge",
    batteryIdleTimeoutSecs: readInt(env, "WATCHWALL_BRIDGE_BATTERY_IDLE_TIMEOUT_SECS", 60),
    wakeTimeoutMs: readInt(env, "WATCHWALL_BRIDGE_WAKE_TIMEOUT_MS", 15000),
    backpressureBytes: readInt(env, "WATCHWALL_BRIDGE_BACKPRESSURE_BYTES", 4 * 1024 * 1024),
    logLevel,
    wakeOnMotion: motion === "1" || motion === "true",
    cameraIdMap: readCameraIdMap(env.WATCHWALL_BRIDGE_CAMERA_ID_MAP),
  };
}
