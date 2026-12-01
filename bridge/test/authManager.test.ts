import assert from "node:assert/strict";
import { mkdir, mkdtemp, rm, stat, writeFile } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { after, before, describe, it } from "node:test";

import {
  AuthManager,
  computeAccountHash,
  maskDestination,
  sanitizeAuthMessage,
} from "../src/auth/authManager.js";
import { SessionStore } from "../src/auth/sessionStore.js";
import type { AuthState } from "../src/protocol/types.js";
import type { Logger } from "../src/util/logger.js";
import { MockEufyAdapter } from "./helpers/mockEufyAdapter.js";

const isPosix = process.platform !== "win32";
const EMAIL = "alice@example.com";
const PASSWORD = "S3cretPass!word";
const CAPTCHA_ANSWER = "XK7Q9";
const TFA_CODE = "834201";
const PERSISTENT_BLOB_MARKER = "PD_BLOB_SECRET_marker";

interface LogSpy extends Logger {
  entries: string[];
}

function createLogSpy(): LogSpy {
  const entries: string[] = [];
  const record = (level: string) => (message: string, fields?: unknown) => {
    entries.push(JSON.stringify({ level, message, fields }));
  };
  return {
    entries,
    debug: record("debug"),
    info: record("info"),
    warn: record("warn"),
    error: record("error"),
  };
}

describe("AuthManager", () => {
  let root: string;
  let counter = 0;

  before(async () => {
    root = await mkdtemp(path.join(process.env.TMPDIR ?? os.tmpdir(), "watchwall-auth-"));
  });

  after(async () => {
    await rm(root, { recursive: true, force: true });
  });

  function makeEnv(opts: { username?: string; password?: string; dataDir?: string } = {}) {
    counter += 1;
    const dataDir = opts.dataDir ?? path.join(root, `case-${counter}`);
    const adapter = new MockEufyAdapter();
    const sessionStore = new SessionStore({ dataDir });
    const logger = createLogSpy();
    const clock = { ms: 1_700_000_000_000 };
    const states: AuthState[] = [];
    const manager = new AuthManager({
      adapter,
      sessionStore,
      logger,
      ...(opts.username !== undefined ? { username: opts.username } : {}),
      ...(opts.password !== undefined ? { password: opts.password } : {}),
      now: () => clock.ms,
      onAuthStateChanged: (auth) => states.push(auth),
    });
    return { adapter, sessionStore, logger, clock, states, manager, dataDir };
  }

  it("stays unconfigured with no credentials and no saved session", async () => {
    const { manager, adapter, states } = makeEnv();
    const state = await manager.start();
    assert.deepEqual(state, { state: "unconfigured" });
    assert.equal(adapter.connectCalls.length, 0);
    assert.equal(manager.isAuthenticated(), false);
    assert.equal(manager.getStatus().auth.state, "unconfigured");
    assert.equal(states[0]?.state, "unconfigured");
  });

  it("connects with credentials and reaches authenticated", async () => {
    const { manager, adapter, states, clock } = makeEnv({ username: EMAIL, password: PASSWORD });
    const state = await manager.start();
    assert.equal(state.state, "authenticated");
    assert.deepEqual(
      states.map((s) => s.state),
      ["connecting", "authenticated"],
    );
    assert.equal(adapter.connectCalls.length, 1);
    assert.equal(adapter.connectCalls[0], undefined);
    assert.equal(manager.isAuthenticated(), true);
    assert.deepEqual(manager.getStatus(), { auth: state, updated_at_ms: clock.ms });
    assert.equal(state.state === "authenticated" && state.authenticated_at_ms, clock.ms);
  });

  for (const [missing, credentials] of [
    ["username", { password: PASSWORD }],
    ["password", { username: EMAIL }],
  ] as const) {
    it(`ignores a saved session without a ${missing}`, async () => {
      const { manager, adapter, sessionStore } = makeEnv(credentials);
      await sessionStore.save({
        persistentData: "opaque",
        accountHash: computeAccountHash(EMAIL),
        updatedAtMs: 1,
        sessionExpiresAtMs: 1_900_000_000_000,
      });
      assert.deepEqual(await manager.start(), { state: "unconfigured" });
      assert.equal(adapter.connectCalls.length, 0);
    });
  }

  it("ignores a saved session that belongs to a different account", async () => {
    const { manager, adapter, sessionStore } = makeEnv({ username: EMAIL, password: PASSWORD });
    await sessionStore.save({
      persistentData: "opaque",
      accountHash: computeAccountHash("someone-else@example.com"),
      updatedAtMs: 1,
      sessionExpiresAtMs: 1_900_000_000_000,
    });
    assert.deepEqual(await manager.start(), { state: "authenticated", authenticated_at_ms: 1_700_000_000_000 });
    assert.equal(adapter.connectCalls.length, 1);
  });

  it("accepts a saved session whose account hash matches", async () => {
    const { manager, adapter, sessionStore } = makeEnv({ username: EMAIL, password: PASSWORD });
    await sessionStore.save({
      persistentData: "opaque",
      accountHash: computeAccountHash(EMAIL),
      updatedAtMs: 1,
      sessionExpiresAtMs: 1_900_000_000_000,
    });
    assert.deepEqual(await manager.start(), {
      state: "authenticated",
      authenticated_at_ms: 1_700_000_000_000,
      session_expires_at_ms: 1_900_000_000_000,
    });
    assert.equal(adapter.connectCalls.length, 1);
  });

  it("survives a corrupt session file", { skip: !isPosix }, async () => {
    async function corrupt(env: ReturnType<typeof makeEnv>): Promise<void> {
      await mkdir(env.dataDir, { recursive: true });
      await writeFile(env.sessionStore.getFilePath(), "{not json", { mode: 0o600 });
    }

    const withCreds = makeEnv({ username: EMAIL, password: PASSWORD });
    await corrupt(withCreds);
    assert.equal((await withCreds.manager.start()).state, "authenticated");
    assert.ok(withCreds.logger.entries.some((l) => l.includes('"level":"warn"')));

    const noCreds = makeEnv();
    await corrupt(noCreds);
    assert.deepEqual(await noCreds.manager.start(), { state: "unconfigured" });
    assert.equal(noCreds.adapter.connectCalls.length, 0);
  });

  it("walks CAPTCHA (data-URI) -> 2FA (masked email) -> authenticated", { skip: !isPosix }, async () => {
    const { manager, adapter, clock, sessionStore } = makeEnv({ username: EMAIL, password: PASSWORD });
    adapter.onConnect = (options) => {
      if (options === undefined) adapter.emitCaptcha("upstream-captcha-1", "data:image/jpeg;base64,/9j/AAEC");
      else if (options.captcha !== undefined) adapter.emitTwoFactor();
      else if (options.verifyCode !== undefined) {
        adapter.emitPersistentData(
          JSON.stringify({ cloud_token_expiration: 1_893_456_000, token: PERSISTENT_BLOB_MARKER }),
        );
        adapter.emitConnected();
      }
    };

    const first = await manager.start();
    assert.equal(first.state, "captcha_required");
    if (first.state !== "captcha_required") return;
    assert.equal(first.challenge.image_base64, "/9j/AAEC");
    assert.equal(first.challenge.mime_type, "image/jpeg");
    assert.equal(first.challenge.expires_at_ms, clock.ms + 5 * 60 * 1000);
    assert.notEqual(first.challenge.challenge_id, "");

    // wrong id / wrong kind / no code are rejected without touching the adapter
    const wrongId = await manager.submitChallenge({ kind: "captcha", challenge_id: "nope", answer: CAPTCHA_ANSWER });
    assert.equal(wrongId.accepted, false);
    assert.equal(wrongId.auth.state, "captcha_required");
    const wrongKind = await manager.submitChallenge({
      kind: "two_factor",
      challenge_id: first.challenge.challenge_id,
      code: TFA_CODE,
    });
    assert.equal(wrongKind.accepted, false);
    assert.equal(adapter.connectCalls.length, 1);

    // valid CAPTCHA answer forwards the upstream captcha id
    const captchaResult = await manager.submitChallenge({
      kind: "captcha",
      challenge_id: first.challenge.challenge_id,
      answer: CAPTCHA_ANSWER,
    });
    assert.equal(captchaResult.accepted, true);
    assert.deepEqual(adapter.connectCalls[1], {
      captcha: { captchaId: "upstream-captcha-1", captchaCode: CAPTCHA_ANSWER },
    });
    const tfa = captchaResult.auth;
    assert.equal(tfa.state, "two_factor_required");
    if (tfa.state !== "two_factor_required") return;
    assert.equal(tfa.challenge.method, "email");
    assert.equal(tfa.challenge.destination_hint, "a***@example.com");

    // the CAPTCHA challenge is spent
    const replay = await manager.submitChallenge({
      kind: "captcha",
      challenge_id: first.challenge.challenge_id,
      answer: CAPTCHA_ANSWER,
    });
    assert.equal(replay.accepted, false);

    const done = await manager.submitChallenge({
      kind: "two_factor",
      challenge_id: tfa.challenge.challenge_id,
      code: TFA_CODE,
    });
    assert.equal(done.accepted, true);
    assert.deepEqual(adapter.connectCalls[2], { verifyCode: TFA_CODE });
    assert.deepEqual(done.auth, {
      state: "authenticated",
      authenticated_at_ms: clock.ms,
      session_expires_at_ms: 1_893_456_000_000,
    });

    // persistence: 0600 file with expiry, then a fresh manager reuses it
    await manager.flushPersistence();
    const saved = await sessionStore.load();
    assert.equal(saved?.accountHash, computeAccountHash(EMAIL));
    assert.equal(saved?.sessionExpiresAtMs, 1_893_456_000_000);
    assert.ok(saved?.persistentData?.includes(PERSISTENT_BLOB_MARKER));
    assert.equal((await stat(sessionStore.getFilePath())).mode & 0o777, 0o600);

    const fresh = makeEnv({
      username: EMAIL, password: PASSWORD, dataDir: path.dirname(sessionStore.getFilePath()),
    });
    const restored = await fresh.manager.start();
    assert.deepEqual(restored, {
      state: "authenticated",
      authenticated_at_ms: 1_700_000_000_000,
      session_expires_at_ms: 1_893_456_000_000,
    });
  });

  it("accepts raw base64 CAPTCHAs, rejects expired challenges and masks phone hints", async () => {
    const { manager, adapter, clock } = makeEnv({ username: "+15551234567", password: PASSWORD });
    adapter.onConnect = (options) => {
      if (options === undefined) adapter.emitCaptcha("c-1", "iVBORw0KGgo=");
      else adapter.emitTwoFactor({ method: "sms" });
    };
    const state = await manager.start();
    assert.equal(state.state, "captcha_required");
    if (state.state !== "captcha_required") return;
    assert.equal(state.challenge.image_base64, "iVBORw0KGgo=");
    assert.equal(state.challenge.mime_type, "image/png");

    clock.ms += 5 * 60 * 1000 + 1;
    const expired = await manager.submitChallenge({
      kind: "captcha",
      challenge_id: state.challenge.challenge_id,
      answer: CAPTCHA_ANSWER,
    });
    assert.equal(expired.accepted, false);
    assert.match(expired.message ?? "", /expired/i);
    assert.equal(adapter.connectCalls.length, 1);
    assert.equal(manager.getStatus().auth.state, "captcha_required");

    // a fresh challenge replaces the expired one and works
    adapter.emitCaptcha("c-2", "iVBORw0KGgo=");
    const renewed = manager.getStatus().auth;
    assert.equal(renewed.state, "captcha_required");
    if (renewed.state !== "captcha_required") return;
    const accepted = await manager.submitChallenge({
      kind: "captcha",
      challenge_id: renewed.challenge.challenge_id,
      answer: CAPTCHA_ANSWER,
    });
    assert.equal(accepted.accepted, true);
    assert.deepEqual(adapter.connectCalls[1], { captcha: { captchaId: "c-2", captchaCode: CAPTCHA_ANSWER } });
    assert.equal(accepted.auth.state, "two_factor_required");
    if (accepted.auth.state !== "two_factor_required") return;
    assert.equal(accepted.auth.challenge.method, "sms");
    assert.equal(accepted.auth.challenge.destination_hint, "+1***4567");
  });

  it("masks upstream destination hints and defaults the method from the username", () => {
    assert.equal(maskDestination("alice@example.com"), "a***@example.com");
    assert.equal(maskDestination("a***@example.com"), "a***@example.com");
    assert.equal(maskDestination("+15551234567"), "+1***4567");
    assert.equal(maskDestination("5551234567"), "5***4567");
    assert.equal(maskDestination("whatever"), "w***");
  });

  it("uses the upstream hint (masked) when provided and unknown method without an email username", async () => {
    const { manager, adapter } = makeEnv({ username: "no-at-sign", password: PASSWORD });
    adapter.onConnect = () => adapter.emitTwoFactor({ destinationHint: "bob@mail.test" });
    const state = await manager.start();
    assert.equal(state.state, "two_factor_required");
    if (state.state !== "two_factor_required") return;
    assert.equal(state.challenge.method, "unknown");
    assert.equal(state.challenge.destination_hint, "b***@mail.test");
  });

  it("rejects a submission when no challenge is pending", async () => {
    const { manager } = makeEnv({ username: EMAIL, password: PASSWORD });
    await manager.start();
    const result = await manager.submitChallenge({ kind: "two_factor", challenge_id: "x", code: TFA_CODE });
    assert.equal(result.accepted, false);
    assert.equal(result.auth.state, "authenticated");
  });

  it("parses cloud_token_expiration in seconds and milliseconds", { skip: !isPosix }, async () => {
    for (const [raw, expected] of [
      [1_893_456_000, 1_893_456_000_000],
      [1_893_456_000_123, 1_893_456_000_123],
    ] as const) {
      const env = makeEnv({ username: EMAIL, password: PASSWORD });
      env.adapter.onConnect = () => {
        env.adapter.emitPersistentData(JSON.stringify({ cloud_token_expiration: raw }));
        env.adapter.emitConnected();
      };
      const state = await env.manager.start();
      assert.equal(state.state === "authenticated" && state.session_expires_at_ms, expected);
      await env.manager.flushPersistence();
      assert.equal((await env.sessionStore.load())?.sessionExpiresAtMs, expected);
    }
  });

  it("does not save a bogus expiry for non-JSON persistent data", { skip: !isPosix }, async () => {
    const env = makeEnv({ username: EMAIL, password: PASSWORD });
    env.adapter.onConnect = () => {
      env.adapter.emitPersistentData("not-json");
      env.adapter.emitConnected();
    };
    const state = await env.manager.start();
    assert.deepEqual(state, { state: "authenticated", authenticated_at_ms: 1_700_000_000_000 });
    await env.manager.flushPersistence();
    const saved = await env.sessionStore.load();
    assert.equal(saved?.persistentData, "not-json");
    assert.equal(saved?.sessionExpiresAtMs, undefined);
  });

  it("transitions to failed (without secrets) when connect throws", async () => {
    const { manager, adapter } = makeEnv({ username: EMAIL, password: PASSWORD });
    adapter.onConnect = () => {
      throw new Error(
        `login failed for ${EMAIL} password ${PASSWORD} token abcdefghijklmnopqrstuvwxyz0123456789ABCD`,
      );
    };
    const state = await manager.start();
    assert.equal(state.state, "failed");
    if (state.state !== "failed") return;
    assert.equal(state.code, "connect_failed");
    assert.equal(state.retryable, true);
    for (const secret of [PASSWORD, EMAIL, "abcdefghijklmnopqrstuvwxyz0123456789ABCD"]) {
      assert.ok(!state.message.includes(secret), `message leaks ${secret}`);
    }
  });

  it("maps connectionError and disconnect events, and ignores them after dispose", async () => {
    const env = makeEnv({ username: EMAIL, password: PASSWORD });
    await env.manager.start();
    env.adapter.emitConnectionError(`bad password ${PASSWORD} for ${EMAIL}`);
    const failed = env.manager.getStatus().auth;
    assert.equal(failed.state, "failed");
    if (failed.state !== "failed") return;
    assert.equal(failed.code, "connection_error");
    assert.ok(!failed.message.includes(PASSWORD) && !failed.message.includes(EMAIL));

    env.adapter.emitConnected();
    assert.equal(env.manager.isAuthenticated(), true);
    env.adapter.emitDisconnected("socket closed");
    assert.deepEqual(env.manager.getStatus().auth, {
      state: "failed",
      code: "disconnected",
      message: "socket closed",
      retryable: true,
    });

    env.adapter.emitConnected();
    env.manager.dispose();
    assert.equal(env.adapter.listenerCount("connected"), 0);
    assert.equal(env.adapter.listenerCount("persistentData"), 0);
    env.adapter.emitDisconnected("shutdown");
    assert.equal(env.manager.isAuthenticated(), true);
  });

  it("ignores connectionError while a challenge is pending", async () => {
    const { manager, adapter } = makeEnv({ username: EMAIL, password: PASSWORD });
    adapter.onConnect = () => adapter.emitCaptcha("c", "iVBORw0KGgo=");
    await manager.start();
    adapter.emitConnectionError("noise");
    assert.equal(manager.getStatus().auth.state, "captcha_required");
  });

  it("reports a failed submission when the follow-up connect throws", async () => {
    const { manager, adapter } = makeEnv({ username: EMAIL, password: PASSWORD });
    adapter.onConnect = (options) => {
      if (options === undefined) adapter.emitTwoFactor({ method: "email" });
      else throw new Error("upstream said no");
    };
    const state = await manager.start();
    if (state.state !== "two_factor_required") return assert.fail("expected 2FA");
    const result = await manager.submitChallenge({
      kind: "two_factor",
      challenge_id: state.challenge.challenge_id,
      code: TFA_CODE,
    });
    assert.equal(result.accepted, false);
    assert.equal(result.auth.state, "failed");
    assert.match(result.message ?? "", /upstream said no/);
  });

  it("sanitizeAuthMessage redacts secrets, emails and long tokens", () => {
    const out = sanitizeAuthMessage(`oops ${EMAIL} password=hunter2 ${"A".repeat(40)} ${PASSWORD}`, [PASSWORD]);
    assert.ok(!out.includes(EMAIL) && !out.includes("hunter2") && !out.includes("AAAAAAAAAA") && !out.includes(PASSWORD));
    assert.equal(sanitizeAuthMessage(undefined), "Eufy authentication failed");
    assert.ok(sanitizeAuthMessage("x ".repeat(400)).length <= 201);
  });

  it("never logs passwords, answers, codes or persistent data", { skip: !isPosix }, async () => {
    const env = makeEnv({ username: EMAIL, password: PASSWORD });
    env.adapter.onConnect = (options) => {
      if (options === undefined) env.adapter.emitCaptcha("up-1", "data:image/png;base64,iVBORw0KGgo=");
      else if (options.captcha !== undefined) env.adapter.emitTwoFactor();
      else {
        env.adapter.emitPersistentData(JSON.stringify({ token: PERSISTENT_BLOB_MARKER, cloud_token_expiration: 1 }));
        env.adapter.emitConnected();
      }
    };
    const captcha = await env.manager.start();
    if (captcha.state !== "captcha_required") return assert.fail("expected captcha");
    await env.manager.submitChallenge({ kind: "captcha", challenge_id: "wrong", answer: CAPTCHA_ANSWER });
    const tfa = (await env.manager.submitChallenge({
      kind: "captcha",
      challenge_id: captcha.challenge.challenge_id,
      answer: CAPTCHA_ANSWER,
    })).auth;
    if (tfa.state !== "two_factor_required") return assert.fail("expected 2fa");
    await env.manager.submitChallenge({ kind: "two_factor", challenge_id: "wrong", code: TFA_CODE });
    await env.manager.submitChallenge({ kind: "two_factor", challenge_id: tfa.challenge.challenge_id, code: TFA_CODE });
    env.adapter.emitConnectionError(`password ${PASSWORD} rejected`);
    await env.manager.flushPersistence();

    assert.ok(env.logger.entries.length > 0);
    const joined = env.logger.entries.join("\n");
    for (const secret of [PASSWORD, CAPTCHA_ANSWER, TFA_CODE, PERSISTENT_BLOB_MARKER, EMAIL]) {
      assert.ok(!joined.includes(secret), `log output leaked ${secret}`);
    }
  });
});
