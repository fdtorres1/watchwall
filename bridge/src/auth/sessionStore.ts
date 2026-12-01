import { randomBytes } from "node:crypto";
import { chmod, mkdir, open, rename, rm } from "node:fs/promises";
import path from "node:path";

/** Strict permission bits for the session directory (owner-only). */
const DIR_MODE = 0o700;
/** Strict permission bits for the session file (owner read/write only). */
const FILE_MODE = 0o600;
/** Any group/other permission bit set on the file means it is too loose. */
const LOOSE_FILE_BITS = 0o077;

export interface SessionRecord {
  /** Opaque persistent-data blob produced by eufy-security-client. Contains secrets. */
  persistentData?: string;
  /** Non-reversible hash identifying the account the session belongs to. */
  accountHash?: string;
  updatedAtMs: number;
  sessionExpiresAtMs?: number;
}

export interface SessionStoreOptions {
  dataDir: string;
  fileName?: string;
}

export class SessionStoreError extends Error {
  constructor(message: string, options?: { cause?: unknown }) {
    super(message, options);
    this.name = "SessionStoreError";
  }
}

function isErrnoException(value: unknown): value is NodeJS.ErrnoException {
  return value instanceof Error && typeof (value as NodeJS.ErrnoException).code === "string";
}

function isNotFound(error: unknown): boolean {
  return isErrnoException(error) && error.code === "ENOENT";
}

function isFiniteNumber(value: unknown): value is number {
  return typeof value === "number" && Number.isFinite(value);
}

/**
 * Validates an untrusted value as a SessionRecord and returns a clean copy that
 * only contains known fields. Error messages never echo field values (they may
 * contain secrets).
 */
function parseSessionRecord(value: unknown, source: string): SessionRecord {
  if (typeof value !== "object" || value === null || Array.isArray(value)) {
    throw new SessionStoreError(`${source}: expected a JSON object`);
  }
  const raw = value as Record<string, unknown>;

  if (!isFiniteNumber(raw.updatedAtMs)) {
    throw new SessionStoreError(`${source}: "updatedAtMs" must be a finite number`);
  }
  const record: SessionRecord = { updatedAtMs: raw.updatedAtMs };

  if (raw.persistentData !== undefined) {
    if (typeof raw.persistentData !== "string") {
      throw new SessionStoreError(`${source}: "persistentData" must be a string`);
    }
    record.persistentData = raw.persistentData;
  }
  if (raw.accountHash !== undefined) {
    if (typeof raw.accountHash !== "string") {
      throw new SessionStoreError(`${source}: "accountHash" must be a string`);
    }
    record.accountHash = raw.accountHash;
  }
  if (raw.sessionExpiresAtMs !== undefined) {
    if (!isFiniteNumber(raw.sessionExpiresAtMs)) {
      throw new SessionStoreError(`${source}: "sessionExpiresAtMs" must be a finite number`);
    }
    record.sessionExpiresAtMs = raw.sessionExpiresAtMs;
  }
  return record;
}

/**
 * Persists the Eufy login session on local disk with owner-only permissions
 * (directory 0700, file 0600). Writes are atomic (temp file + rename).
 */
export class SessionStore {
  private readonly dataDir: string;
  private readonly fileName: string;

  constructor(options: SessionStoreOptions) {
    const fileName = options.fileName ?? "eufy-session.json";
    if (options.dataDir.trim() === "") {
      throw new SessionStoreError("dataDir must not be empty");
    }
    if (fileName === "" || fileName !== path.basename(fileName)) {
      throw new SessionStoreError("fileName must be a plain file name without path separators");
    }
    this.dataDir = options.dataDir;
    this.fileName = fileName;
  }

  getFilePath(): string {
    return path.join(this.dataDir, this.fileName);
  }

  async load(): Promise<SessionRecord | null> {
    const filePath = this.getFilePath();

    // Best-effort: tighten the directory if it already exists.
    try {
      await chmod(this.dataDir, DIR_MODE);
    } catch {
      // Missing or not owned by us; the file-level checks below still apply.
    }

    let handle;
    try {
      handle = await open(filePath, "r");
    } catch (error) {
      if (isNotFound(error)) {
        return null;
      }
      throw new SessionStoreError("Failed to open session file", { cause: error });
    }

    let text: string;
    try {
      // Work on the open handle so the permission check and the read refer to
      // the same inode.
      const info = await handle.stat();
      if ((info.mode & LOOSE_FILE_BITS) !== 0) {
        await handle.chmod(FILE_MODE);
      }
      text = await handle.readFile({ encoding: "utf8" });
    } catch (error) {
      throw new SessionStoreError("Failed to read session file", { cause: error });
    } finally {
      await handle.close();
    }

    let parsed: unknown;
    try {
      parsed = JSON.parse(text);
    } catch (error) {
      throw new SessionStoreError("Session file is corrupt: invalid JSON", { cause: error });
    }
    return parseSessionRecord(parsed, "Session file is invalid");
  }

  async save(record: SessionRecord): Promise<void> {
    const clean = parseSessionRecord(record, "Cannot save invalid session record");
    const filePath = this.getFilePath();
    const tmpPath = path.join(
      this.dataDir,
      `${this.fileName}.${process.pid}.${randomBytes(6).toString("hex")}.tmp`,
    );

    await mkdir(this.dataDir, { recursive: true, mode: DIR_MODE });
    // mkdir's mode is masked by umask and ignored for existing dirs.
    await chmod(this.dataDir, DIR_MODE);

    try {
      const handle = await open(tmpPath, "w", FILE_MODE);
      try {
        await handle.writeFile(`${JSON.stringify(clean, null, 2)}\n`, { encoding: "utf8" });
        await handle.sync();
      } finally {
        await handle.close();
      }
      // The creation mode is masked by umask; chmod makes 0600 unconditional.
      await chmod(tmpPath, FILE_MODE);
      await rename(tmpPath, filePath);
      await chmod(filePath, FILE_MODE);
    } catch (error) {
      await rm(tmpPath, { force: true }).catch(() => undefined);
      throw new SessionStoreError("Failed to save session file", { cause: error });
    }
  }

  async clear(): Promise<void> {
    try {
      await rm(this.getFilePath(), { force: true });
    } catch (error) {
      if (!isNotFound(error)) {
        throw new SessionStoreError("Failed to clear session file", { cause: error });
      }
    }
  }
}
