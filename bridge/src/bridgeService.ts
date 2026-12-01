import { AuthManager } from "./auth/authManager.js";
import type { SessionStore } from "./auth/sessionStore.js";
import type { BridgeConfig } from "./config.js";
import { PtzHandler } from "./control/ptzHandler.js";
import type { EufyClientAdapter } from "./eufy/adapter.js";
import { CameraRegistry } from "./eufy/cameraRegistry.js";
import { EventMapper, bridgeOperationError, toBridgeError } from "./events/eventMapper.js";
import { P2pStreamManager } from "./media/p2pStreamManager.js";
import { SdPlaybackManager } from "./media/sdPlaybackManager.js";
import { PROTOCOL_VERSION } from "./protocol/types.js";
import type {
  AuthChallengeResponse, AuthChallengeSubmission, AuthStatusResponse, BridgeToHubMessage, HubToBridgeMessage,
} from "./protocol/types.js";
import type { Logger } from "./util/logger.js";

export const DEFAULT_BRIDGE_VERSION = "0.1.0";

export interface BridgeServiceOptions {
  config: BridgeConfig;
  adapter: EufyClientAdapter;
  sessionStore: SessionStore;
  logger: Logger;
  bridgeVersion?: string;
  shouldDropNonKeyframe?: () => boolean;
  onBroadcast?: (message: BridgeToHubMessage) => void;
  onBinaryFrame?: (frame: Uint8Array) => void;
  onShutdownRequested?: () => void;
}

export class BridgeService {
  private readonly authManager: AuthManager;
  private readonly eventMapper: EventMapper;
  private readonly p2pStreamManager: P2pStreamManager;
  private readonly ptzHandler: PtzHandler;
  private readonly sdPlaybackManager: SdPlaybackManager;
  private syncingDevices?: Promise<void>;
  private stoppingStreams?: Promise<void>;
  private starting?: Promise<void>;
  private submittingChallenge?: Promise<AuthChallengeResponse>;
  private shuttingDown?: Promise<void>;

  constructor(private readonly options: BridgeServiceOptions) {
    const { adapter, config, logger, sessionStore } = options;
    const registry = new CameraRegistry(config.cameraIdMap);
    this.eventMapper = new EventMapper({
      adapter, registry, logger,
      onCameraStateUpdated: (camera) => this.broadcast({ type: "camera_state_updated", camera }),
      onPushEvent: (payload) => this.broadcast({ type: "push_event", ...payload }),
      onMotionDetected: config.wakeOnMotion ? (cameraId) => {
        if (!this.shuttingDown) void this.p2pStreamManager.prewarmOnMotion(cameraId);
      } : undefined,
    });
    const cameraOptions = {
      adapter, registry, logger,
      getCamera: (cameraId: string) => this.eventMapper.getCamera(cameraId),
    };
    const mediaOptions = {
      ...cameraOptions,
      shouldDropNonKeyframe: options.shouldDropNonKeyframe,
      onBinaryFrame: (frame: Uint8Array) => options.onBinaryFrame?.(frame),
    };
    this.p2pStreamManager = new P2pStreamManager({
      ...mediaOptions,
      defaultBatteryIdleTimeoutSecs: config.batteryIdleTimeoutSecs,
      wakeTimeoutMs: config.wakeTimeoutMs,
      onStreamStopped: (event) => {
        if (event.reason !== "requested") this.broadcast({ type: "p2p_stream_stopped", ...event });
      },
    });
    this.ptzHandler = new PtzHandler(cameraOptions);
    this.sdPlaybackManager = new SdPlaybackManager({
      ...mediaOptions,
      startTimeoutMs: config.wakeTimeoutMs,
      onPlaybackStopped: (event) => {
        if (event.reason !== "requested") this.broadcast({ type: "sd_playback_stopped", ...event });
      },
    });
    this.authManager = new AuthManager({
      adapter, sessionStore, logger,
      username: config.eufyUsername,
      password: config.eufyPassword,
      onAuthStateChanged: (auth, updated_at_ms) => {
        if (auth.state === "authenticated" && !this.shuttingDown) void this.syncDevices();
        this.broadcast({ type: "auth_state_changed", auth, updated_at_ms });
      },
    });
  }

  private broadcast(message: BridgeToHubMessage): void {
    if (!this.shuttingDown) this.options.onBroadcast?.(message);
  }

  start(): Promise<void> {
    if (this.shuttingDown) return Promise.reject(new Error("Bridge is shutting down"));
    return this.starting ??= this.startAuth();
  }

  private async startAuth(): Promise<void> {
    await this.authManager.start();
    if (!this.shuttingDown) await this.ensureInventory();
  }

  private async ensureInventory(): Promise<void> {
    if (this.authManager.isAuthenticated()) {
      if (this.syncingDevices) await this.syncingDevices;
      else if (this.eventMapper.listCameras().length === 0) await this.syncDevices();
    }
  }

  private syncDevices(): Promise<void> {
    return this.syncingDevices ??= this.eventMapper.syncDevices()
      .then(() => undefined)
      .catch(() => this.options.logger.warn("Could not sync Eufy cameras"))
      .finally(() => { this.syncingDevices = undefined; });
  }

  getReadyMessage(): Extract<BridgeToHubMessage, { type: "ready" }> {
    return {
      type: "ready",
      bridge_version: this.options.bridgeVersion ?? DEFAULT_BRIDGE_VERSION,
      protocol_version: PROTOCOL_VERSION,
      auth: this.authManager.getStatus().auth,
      cameras: this.eventMapper.listCameras(),
    };
  }

  getAuthStatusResponse(bridgeConnected = true): AuthStatusResponse {
    return { ...this.authManager.getStatus(), bridge_connected: bridgeConnected };
  }

  async submitAuthChallenge(submission: AuthChallengeSubmission): Promise<AuthChallengeResponse> {
    if (this.shuttingDown || this.submittingChallenge) {
      return {
        accepted: false,
        auth: this.authManager.getStatus().auth,
        message: this.shuttingDown ? "Bridge is shutting down" : "An authentication challenge is being processed",
      };
    }
    const pending = this.authManager.submitChallenge(submission);
    this.submittingChallenge = pending;
    try {
      return await pending;
    } finally {
      this.submittingChallenge = undefined;
    }
  }

  async handleMessage(message: HubToBridgeMessage): Promise<BridgeToHubMessage | null> {
    try {
      if (this.shuttingDown && message.type !== "shutdown") {
        throw bridgeOperationError("internal", "Bridge is shutting down", true);
      }
      switch (message.type) {
        case "ping":
          return { type: "pong", timestamp_ms: message.timestamp_ms, bridge_time_ms: Date.now() };
        case "get_auth_status":
          return { type: "auth_state_changed", ...this.authManager.getStatus() };
        case "submit_auth_challenge": {
          const result = await this.submitAuthChallenge(message.submission);
          if (!result.accepted) {
            throw bridgeOperationError("challenge_required", result.message ?? "Authentication challenge rejected", false);
          }
          return { type: "auth_state_changed", ...this.authManager.getStatus() };
        }
        case "list_cameras":
          await this.ensureInventory();
          return { type: "camera_list", cameras: this.eventMapper.listCameras() };
        case "refresh_snapshot":
          this.requireAuthentication();
          return { type: "snapshot_captured", ...await this.eventMapper.refreshSnapshot(message.camera_id) };
        case "start_p2p_stream": {
          this.requireAuthentication();
          const result = await this.p2pStreamManager.startStream({
            cameraId: message.camera_id, streamId: message.stream_id, profile: message.profile,
            idleTimeoutSecs: message.idle_timeout_secs,
          });
          return { type: "p2p_stream_started", ...result };
        }
        case "stop_p2p_stream":
          await this.p2pStreamManager.stopStream(message.camera_id, message.stream_id, "requested");
          return {
            type: "p2p_stream_stopped", camera_id: message.camera_id, stream_id: message.stream_id, reason: "requested",
          };
        case "ptz_command":
          this.requireAuthentication();
          return { type: "ptz_result", result: await this.ptzHandler.execute(message.camera_id, message.command) };
        case "list_sd_recordings":
          this.requireAuthentication();
          return { type: "sd_recording_list", response: await this.sdPlaybackManager.listRecordings(message.request) };
        case "start_sd_playback":
          this.requireAuthentication();
          return {
            type: "sd_playback_started",
            session: await this.sdPlaybackManager.startPlayback(message.stream_id, message.request),
          };
        case "stop_sd_playback":
          await this.sdPlaybackManager.stopPlayback(message.camera_id, message.session_id, message.stream_id, "requested");
          return {
            type: "sd_playback_stopped", camera_id: message.camera_id, session_id: message.session_id,
            stream_id: message.stream_id, reason: "requested",
          };
        case "shutdown":
          await this.shutdown();
          this.options.onShutdownRequested?.();
          return null;
      }
    } catch (error) {
      return { type: "error", error: toBridgeError(error) };
    }
  }

  private requireAuthentication(): void {
    const { state } = this.authManager.getStatus().auth;
    if (state === "captcha_required" || state === "two_factor_required") {
      throw bridgeOperationError("challenge_required", "Authentication challenge must be completed first", false);
    }
    if (state !== "authenticated") {
      throw bridgeOperationError("not_authenticated", "Bridge is not authenticated with Eufy", true);
    }
  }

  stopActiveStreams(reason = "client_disconnected"): Promise<void> {
    const stop = () => Promise.all([
      this.p2pStreamManager.stopAll(reason),
      this.sdPlaybackManager.stopAll(reason),
    ]).then(() => undefined);
    const pending = (this.stoppingStreams ? this.stoppingStreams.then(stop, stop) : stop())
      .finally(() => {
        if (this.stoppingStreams === pending) this.stoppingStreams = undefined;
      });
    this.stoppingStreams = pending;
    return pending;
  }

  shutdown(): Promise<void> {
    return this.shuttingDown ??= Promise.resolve().then(() => this.dispose());
  }

  private async dispose(): Promise<void> {
    try {
      const [streams] = await Promise.allSettled([
        this.stopActiveStreams("shutdown"),
        this.ptzHandler.stopAll(),
      ]);
      if (streams.status === "rejected") throw streams.reason;
    } finally {
      this.ptzHandler.dispose();
      this.p2pStreamManager.dispose();
      this.sdPlaybackManager.dispose();
      this.eventMapper.dispose();
      // Keep auth listeners active until any login can finish persisting its session.
      await Promise.allSettled([this.starting, this.submittingChallenge]);
      try {
        await this.options.adapter.close();
      } finally {
        this.authManager.dispose();
        await this.authManager.flushPersistence();
      }
    }
  }
}
