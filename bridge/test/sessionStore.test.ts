import assert from "node:assert/strict";
import { chmod, mkdtemp, readdir, rm, stat, writeFile } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { after, before, describe, it } from "node:test";

import { SessionStore, SessionStoreError } from "../src/auth/sessionStore.js";
import type { SessionRecord } from "../src/auth/sessionStore.js";

const isPosix = process.platform !== "win32";

describe("SessionStore", { skip: !isPosix && "POSIX permission bits required" }, () => {
  let root: string;
  let counter = 0;

  before(async () => {
    root = await mkdtemp(path.join(process.env.TMPDIR ?? os.tmpdir(), "watchwall-session-"));
  });

  after(async () => {
    await rm(root, { recursive: true, force: true });
  });

  function freshStore(fileName?: string): { store: SessionStore; dataDir: string } {
    counter += 1;
    const dataDir = path.join(root, `case-${counter}`, "data");
    const store = new SessionStore(fileName === undefined ? { dataDir } : { dataDir, fileName });
    return { store, dataDir };
  }

  async function modeOf(target: string): Promise<number> {
    return (await stat(target)).mode & 0o777;
  }

  const sample: SessionRecord = {
    persistentData: "opaque-persistent-blob",
    accountHash: "hash-of-account",
    updatedAtMs: 1_700_000_000_000,
    sessionExpiresAtMs: 1_700_086_400_000,
  };

  it("uses the default file name and reports its path", () => {
    const { store, dataDir } = freshStore();
    assert.equal(store.getFilePath(), path.join(dataDir, "eufy-session.json"));
    const custom = freshStore("custom.json");
    assert.equal(custom.store.getFilePath(), path.join(custom.dataDir, "custom.json"));
  });

  it("rejects file names that contain path separators", () => {
    assert.throws(
      () => new SessionStore({ dataDir: root, fileName: "../escape.json" }),
      SessionStoreError,
    );
  });

  it("returns null when no session file exists", async () => {
    const { store } = freshStore();
    assert.equal(await store.load(), null);
  });

  it("round-trips a record and creates 0700 dir + 0600 file under a permissive umask", async () => {
    const { store, dataDir } = freshStore();
    const previousUmask = process.umask(0o000);
    try {
      await store.save(sample);
    } finally {
      process.umask(previousUmask);
    }

    assert.equal(await modeOf(dataDir), 0o700);
    assert.equal(await modeOf(store.getFilePath()), 0o600);
    assert.deepEqual(await store.load(), sample);
  });

  it("tightens an existing loose directory on save", async () => {
    const { store, dataDir } = freshStore();
    await store.save(sample);
    await chmod(dataDir, 0o755);
    await store.save(sample);
    assert.equal(await modeOf(dataDir), 0o700);
  });

  it("overwrites atomically and leaves no temp files behind", async () => {
    const { store, dataDir } = freshStore();
    await store.save(sample);
    const next: SessionRecord = { updatedAtMs: sample.updatedAtMs + 1, persistentData: "second" };
    await store.save(next);

    assert.deepEqual(await store.load(), next);
    assert.deepEqual(await readdir(dataDir), ["eufy-session.json"]);
    assert.equal(await modeOf(store.getFilePath()), 0o600);
  });

  it("tightens a loosened 0644 file back to 0600 on load", async () => {
    const { store } = freshStore();
    await store.save(sample);
    await chmod(store.getFilePath(), 0o644);
    assert.equal(await modeOf(store.getFilePath()), 0o644);

    assert.deepEqual(await store.load(), sample);
    assert.equal(await modeOf(store.getFilePath()), 0o600);
  });

  it("throws a descriptive SessionStoreError on corrupt JSON without leaking contents", async () => {
    const { store } = freshStore();
    await store.save(sample);
    await writeFile(store.getFilePath(), "{ not json secret-token", { mode: 0o600 });

    await assert.rejects(store.load(), (error: unknown) => {
      assert.ok(error instanceof SessionStoreError);
      assert.match(error.message, /corrupt/i);
      assert.doesNotMatch(error.message, /secret-token/);
      return true;
    });
  });

  it("rejects well-formed JSON with the wrong shape", async () => {
    const { store } = freshStore();
    await store.save(sample);
    await writeFile(store.getFilePath(), JSON.stringify({ updatedAtMs: "yesterday" }), { mode: 0o600 });
    await assert.rejects(store.load(), SessionStoreError);

    await writeFile(store.getFilePath(), JSON.stringify([1, 2, 3]), { mode: 0o600 });
    await assert.rejects(store.load(), SessionStoreError);
  });

  it("refuses to save an invalid record", async () => {
    const { store } = freshStore();
    const invalid: unknown = { updatedAtMs: Number.NaN };
    await assert.rejects(store.save(invalid as SessionRecord), SessionStoreError);
    assert.equal(await store.load(), null);
  });

  it("clear() removes the file and tolerates a missing one", async () => {
    const { store } = freshStore();
    await store.save(sample);
    await store.clear();
    assert.equal(await store.load(), null);
    await store.clear();
  });
});
