import { createHash, randomUUID } from "node:crypto";

import type { AdapterLoginOptions, EufyClientAdapter } from "../eufy/adapter.js";
import type {
  AuthChallengeResponse,
  AuthChallengeSubmission,
  AuthState,
  CaptchaChallenge,
  TwoFactorChallenge,
} from "../protocol/types.js";
import { normalizeTwoFactorMethod } from "../protocol/types.js";
import type { Logger } from "../util/logger.js";
import { SessionStoreError } from "./sessionStore.js";
import type { SessionRecord, SessionStore } from "./sessionStore.js";

export interface AuthManagerOptions {
  adapter: EufyClientAdapter;
  sessionStore: SessionStore;
  logger: Logger;
  username?: string;
  password?: string;
  /** How long a CAPTCHA / 2FA challenge stays answerable. Default 5 minutes. */
  challengeTtlMs?: number;
  now?: () => number;
  onAuthStateChanged?: (auth: AuthState, updatedAtMs: number) => void;
}

const DEFAULT_CHALLENGE_TTL_MS = 5 * 60 * 1000;
const MAX_AUTH_MESSAGE_LENGTH = 200;
const DATA_URI_PREFIX = /^data:([^;,\s]+);base64,/i;

type PendingChallenge =
  | { kind: "captcha"; challengeId: string; upstreamCaptchaId: string; expiresAtMs: number }
  | { kind: "two_factor"; challengeId: string; expiresAtMs: number };

/** Non-reversible identifier of the configured account (full sha256 hex of the normalised username). */
export function computeAccountHash(username: string): string {
  return createHash("sha256").update(username.trim().toLowerCase(), "utf8").digest("hex");
}

/**
 * Masks an email address or phone number so it can be shown to a user without
 * exposing the raw value (`alice@example.com` → `a***@example.com`,
 * `+15551234567` → `+1***4567`). Already-masked hints (containing `*`) are kept.
 */
export function maskDestination(value: string): string {
  const raw = value.trim();
  if (raw === "") return "";
  if (raw.includes("*")) return raw;

  const at = raw.lastIndexOf("@");
  if (at > 0) {
    return `${raw.slice(0, 1)}***${raw.slice(at)}`;
  }
  if (at === 0) return "***";

  const digits = raw.replace(/\D/g, "");
  if (/^\+?[\d\s\-().]{7,}$/.test(raw) && digits.length >= 7) {
    const prefix = raw.startsWith("+") ? `+${digits.slice(0, 1)}` : digits.slice(0, 1);
    return `${prefix}***${digits.slice(-4)}`;
  }
  return `${raw.slice(0, 1)}***`;
}

/**
 * Produces a message that is safe to put on the wire / in logs: configured
 * secrets, email addresses, `key=value` credentials and long token-like strings
 * are redacted, and the result is length-limited.
 */
export function sanitizeAuthMessage(
  message: string | undefined,
  secrets: ReadonlyArray<string | undefined> = [],
): string {
  let out = (message ?? "").replace(/\s+/g, " ").trim();
  for (const secret of secrets) {
    if (secret !== undefined && secret !== "") out = out.split(secret).join("<redacted>");
  }
  out = out
    .replace(/[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}/gi, "<redacted-email>")
    .replace(/\b(bearer|token|password|passwd|pwd|secret|code|captcha)\b(\s*[=:]\s*|\s+)\S+/gi, "$1 <redacted>")
    .replace(/[A-Za-z0-9+/_=-]{32,}/g, "<redacted>");
  if (out.length > MAX_AUTH_MESSAGE_LENGTH) out = `${out.slice(0, MAX_AUTH_MESSAGE_LENGTH)}…`;
  return out === "" ? "Eufy authentication failed" : out;
}

/** Extracts an optional absolute session-expiry (ms) from the library's persistent-data JSON. */
function parseSessionExpiryMs(persistentData: string): number | undefined {
  let parsed: unknown;
  try {
    parsed = JSON.parse(persistentData);
  } catch {
    return undefined;
  }
  if (typeof parsed !== "object" || parsed === null) return undefined;
  const raw = (parsed as Record<string, unknown>).cloud_token_expiration;
  const value = typeof raw === "string" && raw.trim() !== "" ? Number(raw) : raw;
  if (typeof value !== "number" || !Number.isFinite(value) || value <= 0) return undefined;
  return Math.trunc(value > 1e12 ? value : value * 1000);
}

function splitCaptchaImage(captchaImage: string): { imageBase64: string; mimeType: string } {
  const trimmed = captchaImage.trim();
  const match = DATA_URI_PREFIX.exec(trimmed);
  if (match) {
    return { imageBase64: trimmed.slice(match[0].length), mimeType: match[1]?.toLowerCase() ?? "image/png" };
  }
  if (trimmed.startsWith("/9j/")) return { imageBase64: trimmed, mimeType: "image/jpeg" };
  return { imageBase64: trimmed, mimeType: "image/png" };
}

/**
 * Drives the Eufy account authentication lifecycle on top of an
 * {@link EufyClientAdapter} and a {@link SessionStore}. Secrets (password,
 * CAPTCHA answers, 2FA codes, persistent data) are never logged.
 */
export class AuthManager {
  private readonly adapter: EufyClientAdapter;
  private readonly sessionStore: SessionStore;
  private readonly logger: Logger;
  private readonly username: string | undefined;
  private readonly password: string | undefined;
  private readonly accountHash: string | undefined;
  private readonly challengeTtlMs: number;
  private readonly now: () => number;
  private readonly onAuthStateChanged: ((auth: AuthState, updatedAtMs: number) => void) | undefined;

  private state: AuthState = { state: "unconfigured" };
  private updatedAtMs: number;
  private pending: PendingChallenge | undefined;
  private sessionExpiresAtMs: number | undefined;
  private disposed = false;
  private persistChain: Promise<void> = Promise.resolve();

  private readonly onConnected = (): void => {
    if (this.disposed) return;
    this.pending = undefined;
    this.setState({
      state: "authenticated",
      authenticated_at_ms: this.now(),
      ...(this.sessionExpiresAtMs !== undefined ? { session_expires_at_ms: this.sessionExpiresAtMs } : {}),
    });
  };

  private readonly onDisconnected = (reason?: string): void => {
    if (this.disposed || this.state.state !== "authenticated") return;
    this.logger.info("Eufy session disconnected");
    this.setState({
      state: "failed",
      code: "disconnected",
      message: reason ? sanitizeAuthMessage(reason, this.secrets()) : "Eufy session disconnected",
      retryable: true,
    });
  };

  private readonly onConnectionError = (error: Error): void => {
    if (this.disposed || this.awaitingChallenge()) return;
    const message = sanitizeAuthMessage(error.message, this.secrets());
    this.logger.warn("Eufy connection error", { message });
    this.setState({ state: "failed", code: "connection_error", message, retryable: true });
  };

  private readonly onCaptchaRequired = (payload: { captchaId: string; captchaImage: string }): void => {
    if (this.disposed) return;
    const { imageBase64, mimeType } = splitCaptchaImage(payload.captchaImage);
    const challengeId = `captcha-${randomUUID()}`;
    const expiresAtMs = this.now() + this.challengeTtlMs;
    this.pending = { kind: "captcha", challengeId, upstreamCaptchaId: payload.captchaId, expiresAtMs };
    const challenge: CaptchaChallenge = {
      challenge_id: challengeId,
      image_base64: imageBase64,
      mime_type: mimeType,
      expires_at_ms: expiresAtMs,
    };
    this.logger.info("Eufy CAPTCHA challenge required");
    this.setState({ state: "captcha_required", challenge });
  };

  private readonly onTwoFactorRequired = (payload: { method?: string; destinationHint?: string }): void => {
    if (this.disposed) return;
    const challengeId = `2fa-${randomUUID()}`;
    const expiresAtMs = this.now() + this.challengeTtlMs;
    this.pending = { kind: "two_factor", challengeId, expiresAtMs };
    const method = normalizeTwoFactorMethod(
      payload.method ?? (this.username?.includes("@") ? "email" : "unknown"),
    );
    const hintSource = payload.destinationHint ?? this.username;
    const destinationHint = hintSource !== undefined ? maskDestination(hintSource) : "";
    const challenge: TwoFactorChallenge = {
      challenge_id: challengeId,
      method,
      ...(destinationHint !== "" ? { destination_hint: destinationHint } : {}),
      expires_at_ms: expiresAtMs,
    };
    this.logger.info("Eufy two-factor challenge required", { method });
    this.setState({ state: "two_factor_required", challenge });
  };

  private readonly onPersistentData = (data: string): void => {
    if (this.disposed) return;
    const expiry = parseSessionExpiryMs(data);
    if (expiry !== undefined) {
      this.sessionExpiresAtMs = expiry;
      if (this.state.state === "authenticated" && this.state.session_expires_at_ms !== expiry) {
        this.setState({ ...this.state, session_expires_at_ms: expiry });
      }
    }
    const record: SessionRecord = {
      persistentData: data,
      updatedAtMs: this.now(),
      ...(this.accountHash !== undefined ? { accountHash: this.accountHash } : {}),
      ...(this.sessionExpiresAtMs !== undefined ? { sessionExpiresAtMs: this.sessionExpiresAtMs } : {}),
    };
    // Serialise saves so the newest blob always wins; never log the blob.
    this.persistChain = this.persistChain
      .then(() => this.sessionStore.save(record))
      .catch((error: unknown) => {
        this.logger.warn("Failed to persist Eufy session", {
          reason: error instanceof SessionStoreError ? error.message : "unexpected error",
        });
      });
  };

  constructor(options: AuthManagerOptions) {
    this.adapter = options.adapter;
    this.sessionStore = options.sessionStore;
    this.logger = options.logger;
    this.username = options.username !== undefined && options.username !== "" ? options.username : undefined;
    this.password = options.password !== undefined && options.password !== "" ? options.password : undefined;
    this.accountHash = this.username !== undefined ? computeAccountHash(this.username) : undefined;
    this.challengeTtlMs = options.challengeTtlMs ?? DEFAULT_CHALLENGE_TTL_MS;
    this.now = options.now ?? Date.now;
    this.onAuthStateChanged = options.onAuthStateChanged;
    this.updatedAtMs = this.now();

    this.adapter.on("connected", this.onConnected);
    this.adapter.on("disconnected", this.onDisconnected);
    this.adapter.on("connectionError", this.onConnectionError);
    this.adapter.on("captchaRequired", this.onCaptchaRequired);
    this.adapter.on("twoFactorRequired", this.onTwoFactorRequired);
    this.adapter.on("persistentData", this.onPersistentData);
  }

  /** Loads any saved session and, when credentials or a usable session exist, connects. */
  async start(): Promise<AuthState> {
    if (this.disposed) return this.state;

    let saved: SessionRecord | null = null;
    try {
      saved = await this.sessionStore.load();
    } catch (error) {
      // SessionStoreError messages never echo file contents.
      this.logger.warn("Saved Eufy session is unreadable and will be ignored", {
        reason: error instanceof SessionStoreError ? error.message : "unexpected error",
      });
    }

    let savedUsable = saved?.persistentData !== undefined && saved.persistentData !== "";
    // Matches index.ts: a saved session without a matching account hash is not reused
    // when this process is configured for a specific account.
    if (savedUsable && this.accountHash !== undefined && saved?.accountHash !== this.accountHash) {
      this.logger.info("Saved Eufy session belongs to a different account and will be ignored");
      savedUsable = false;
    }
    if (savedUsable && saved?.sessionExpiresAtMs !== undefined) {
      this.sessionExpiresAtMs = saved.sessionExpiresAtMs;
    }

    const hasCredentials = this.username !== undefined && this.password !== undefined;
    if (!hasCredentials && !savedUsable) {
      this.setState({ state: "unconfigured" });
      return this.state;
    }

    this.setState({ state: "connecting" });
    await this.runConnect();
    return this.state;
  }

  getStatus(): { auth: AuthState; updated_at_ms: number } {
    return { auth: this.state, updated_at_ms: this.updatedAtMs };
  }

  isAuthenticated(): boolean {
    return this.state.state === "authenticated";
  }

  async submitChallenge(submission: AuthChallengeSubmission): Promise<AuthChallengeResponse> {
    const reject = (message: string): AuthChallengeResponse => ({
      accepted: false,
      auth: this.state,
      message,
    });

    const pending = this.pending;
    if (this.disposed) return reject("Authentication manager is shut down");
    if (pending === undefined) return reject("No authentication challenge is pending");
    if (pending.kind !== submission.kind) return reject("Challenge type does not match the pending challenge");
    if (pending.challengeId !== submission.challenge_id) {
      return reject("Challenge id does not match the pending challenge");
    }
    if (this.now() >= pending.expiresAtMs) return reject("Challenge has expired");

    let options: AdapterLoginOptions;
    if (pending.kind === "captcha" && submission.kind === "captcha") {
      const captchaCode = submission.answer.trim();
      if (captchaCode === "") return reject("CAPTCHA answer must not be empty");
      options = { captcha: { captchaId: pending.upstreamCaptchaId, captchaCode } };
    } else if (submission.kind === "two_factor") {
      const verifyCode = submission.code.trim();
      if (verifyCode === "") return reject("Verification code must not be empty");
      options = { verifyCode };
    } else {
      return reject("Challenge type does not match the pending challenge");
    }

    this.pending = undefined;
    this.setState({ state: "connecting" });
    await this.runConnect(options);

    if (this.state.state === "failed") {
      return { accepted: false, auth: this.state, message: this.state.message };
    }
    return { accepted: true, auth: this.state };
  }

  /** Resolves once every queued session save has settled (useful at shutdown and in tests). */
  flushPersistence(): Promise<void> {
    return this.persistChain;
  }

  dispose(): void {
    if (this.disposed) return;
    this.disposed = true;
    this.pending = undefined;
    this.adapter.off("connected", this.onConnected);
    this.adapter.off("disconnected", this.onDisconnected);
    this.adapter.off("connectionError", this.onConnectionError);
    this.adapter.off("captchaRequired", this.onCaptchaRequired);
    this.adapter.off("twoFactorRequired", this.onTwoFactorRequired);
    this.adapter.off("persistentData", this.onPersistentData);
  }

  private async runConnect(options?: AdapterLoginOptions): Promise<void> {
    try {
      if (options === undefined) await this.adapter.connect();
      else await this.adapter.connect(options);
    } catch (error) {
      if (this.disposed) return;
      // A challenge / connected / connectionError event may already have moved the state on.
      if (this.state.state !== "connecting") return;
      const message = sanitizeAuthMessage(error instanceof Error ? error.message : undefined, this.secrets());
      this.logger.warn("Eufy connect failed", { message });
      this.setState({ state: "failed", code: "connect_failed", message, retryable: true });
    }
  }

  private awaitingChallenge(): boolean {
    return this.state.state === "captcha_required" || this.state.state === "two_factor_required";
  }

  private secrets(): Array<string | undefined> {
    return [this.password, this.username];
  }

  private setState(next: AuthState): void {
    this.state = next;
    this.updatedAtMs = this.now();
    if (this.onAuthStateChanged === undefined) return;
    try {
      this.onAuthStateChanged(next, this.updatedAtMs);
    } catch {
      this.logger.warn("onAuthStateChanged listener threw");
    }
  }
}
