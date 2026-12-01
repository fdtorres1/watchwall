export type LogLevel = "debug" | "info" | "warn" | "error";

export interface Logger {
  debug(message: string, fields?: unknown): void;
  info(message: string, fields?: unknown): void;
  warn(message: string, fields?: unknown): void;
  error(message: string, fields?: unknown): void;
}

export interface LoggerOptions {
  level?: LogLevel;
  write?: (line: string) => void;
}

const levelPriority: Record<LogLevel, number> = { debug: 0, info: 1, warn: 2, error: 3 };
// `code` is only sensitive as a bare key or as a verify/captcha/two-factor code; it must
// not swallow `codec`, `video_codec`, `audio_codec` or `error_code`.
const sensitiveKey = /password|token|secret|verify_?code|captcha|two_?factor_?code|^code$|answer|image_base64|thumbnail_base64|serial|device_?sn|station_?sn|^sn$|credentials|persistent_?data|authorization|pic(?:ture)?_?url/i;
const base64 = /^[a-z0-9+/_-]+={0,2}$/i;
const imageData = /data:image\/[^;,\s]+;base64,/i;
const REDACTED = "<redacted>";

export function redactForLog(value: unknown): unknown {
  return redact(value, new WeakSet());
}

function redact(value: unknown, ancestors: WeakSet<object>): unknown {
  if (typeof value === "string") {
    return (value.length > 256 && base64.test(value)) || imageData.test(value) ? REDACTED : value;
  }
  if (typeof value === "bigint") return value.toString();
  if (typeof value === "function") return undefined;
  if (value === null || typeof value !== "object") return value;
  if (ancestors.has(value)) return "<circular>";

  ancestors.add(value);
  const result = Array.isArray(value)
    ? value.map((item: unknown) => redact(item, ancestors))
    : Object.fromEntries(Object.entries(Object.getOwnPropertyDescriptors(value)).map(([key, descriptor]) => [
      key, sensitiveKey.test(key) ? REDACTED : redact(descriptor.value, ancestors),
    ]));
  ancestors.delete(value);
  return result;
}

export function createLogger(options: LoggerOptions = {}): Logger {
  const { level = "info", write = (line) => process.stderr.write(line) } = options;
  function log(entryLevel: LogLevel, message: string, fields?: unknown): void {
    if (levelPriority[entryLevel] < levelPriority[level]) return;
    const entry = redactForLog({ level: entryLevel, message, fields });
    write(`${JSON.stringify(entry)}\n`);
  }
  return {
    debug: (message, fields) => log("debug", message, fields),
    info: (message, fields) => log("info", message, fields),
    warn: (message, fields) => log("warn", message, fields),
    error: (message, fields) => log("error", message, fields),
  };
}
