import fs from "node:fs";
import path from "node:path";
import { pathToFileURL } from "node:url";
import { computeAccountHash } from "./auth/authManager.js";
import { SessionStore } from "./auth/sessionStore.js";
import { BridgeService } from "./bridgeService.js";
import { loadConfig } from "./config.js";
import { EufySecurityAdapter } from "./eufy/eufySecurityAdapter.js";
import { IpcServer } from "./ipc/ipcServer.js";
import { createLogger } from "./util/logger.js";

export * from "./auth/authManager.js";
export * from "./auth/sessionStore.js";
export * from "./bridgeService.js";
export * from "./config.js";
export * from "./control/ptzHandler.js";
export * from "./eufy/adapter.js";
export * from "./eufy/cameraRegistry.js";
export * from "./eufy/eufySecurityAdapter.js";
export * from "./events/eventMapper.js";
export * from "./ipc/ipcServer.js";
export { P2pStreamManager } from "./media/p2pStreamManager.js";
export type { P2pStreamManagerOptions } from "./media/p2pStreamManager.js";
export * from "./media/sdPlaybackManager.js";
export * from "./media/streamFramer.js";
export * from "./protocol/frame.js";
export * from "./protocol/types.js";
export * from "./util/logger.js";

export async function startBridgeFromEnv(env?: NodeJS.ProcessEnv) {
  const config = loadConfig(env);
  const logger = createLogger({ level: config.logLevel });
  const sessionStore = new SessionStore({ dataDir: config.dataDir });
  let persistentData: string | undefined;
  if (config.eufyUsername && config.eufyPassword) {
    const savedSession = await sessionStore.load().catch(() => {
      logger.warn("Saved Eufy session is unreadable and will be ignored");
      return null;
    });
    const accountHash = computeAccountHash(config.eufyUsername);
    if (savedSession?.accountHash === accountHash) persistentData = savedSession.persistentData;
  }
  const adapter = new EufySecurityAdapter({
    username: config.eufyUsername ?? "",
    password: config.eufyPassword ?? "",
    country: config.eufyCountry,
    trustedDeviceName: config.trustedDeviceName,
    persistentData,
    persistentDir: config.dataDir,
    onLog: (level, message) => logger[level](message),
  });

  const bridgeService = new BridgeService({
    config, adapter, sessionStore, logger,
    shouldDropNonKeyframe: () => ipcServer.isBackpressured(),
    onBroadcast: (message) => ipcServer.broadcast(message),
    onBinaryFrame: (frame) => ipcServer.sendBinaryFrame(frame),
  });
  const ipcServer: IpcServer = new IpcServer({
    config, service: bridgeService, logger,
    onShutdown: () => logger.info("IPC shutdown complete"),
  });

  async function shutdown(): Promise<void> {
    try {
      await bridgeService.shutdown();
    } finally {
      await ipcServer.close();
    }
  }

  try {
    const address = await ipcServer.start();
    await bridgeService.start();
    return { config, logger, ipcServer, bridgeService, address, shutdown };
  } catch (error) {
    await shutdown().catch(() => logger.error("Bridge cleanup failed"));
    throw error;
  }
}

async function main(): Promise<void> {
  const { address, logger, shutdown } = await startBridgeFromEnv();
  const handleSignal = (): void => {
    void shutdown().catch(() => {
      logger.error("Bridge shutdown failed");
      process.exitCode = 1;
    });
  };
  process.once("SIGINT", handleSignal);
  process.once("SIGTERM", handleSignal);
  logger.info("IPC server listening", { port: address.port });
}

function isMainEntry(entryArg: string | undefined): boolean {
  if (!entryArg) return false;
  const resolved = path.resolve(entryArg);
  try {
    return import.meta.url === pathToFileURL(fs.realpathSync(resolved)).href;
  } catch {
    return import.meta.url === pathToFileURL(resolved).href;
  }
}

if (isMainEntry(process.argv[1])) {
  void main().catch(() => {
    createLogger().error("Bridge startup failed");
    process.exitCode = 1;
  });
}
