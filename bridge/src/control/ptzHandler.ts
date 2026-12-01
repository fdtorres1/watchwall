import type { EufyClientAdapter } from "../eufy/adapter.js";
import type { CameraRegistry } from "../eufy/cameraRegistry.js";
import { BridgeOperationError, requireCamera } from "../media/p2pStreamManager.js";
import type { BridgeCameraDescriptor, PtzCommand, PtzCommandResponse } from "../protocol/types.js";
import type { Logger } from "../util/logger.js";

export interface PtzHandlerOptions {
  adapter: EufyClientAdapter;
  registry: CameraRegistry;
  getCamera: (cameraId: string) => BridgeCameraDescriptor | undefined;
  logger: Logger;
  maxStepDurationMs?: number;
}

interface Step {
  serial: string;
  starting?: Promise<void>;
  stopping?: Promise<void>;
  timer?: NodeJS.Timeout;
}

export class PtzHandler {
  private readonly steps = new Map<string, Step>();
  private disposed = false;

  constructor(private readonly options: PtzHandlerOptions) {}

  async execute(cameraId: string, command: PtzCommand): Promise<PtzCommandResponse> {
    if (this.disposed) {
      throw new BridgeOperationError({ code: "internal", message: "PTZ handler is disposed" });
    }
    const { serial } = requireCamera(this.options, cameraId, "ptz");
    const { adapter } = this.options;
    if (command.action === "preset" && command.preset_id.trim() === "") {
      return { camera_id: cameraId, accepted: false, message: "preset_id must not be empty" };
    }

    this.clearStep(cameraId);
    try {
      switch (command.action) {
        case "step":
          await this.step(cameraId, serial, command);
          break;
        case "stop":
          await adapter.stopPanTilt(serial);
          break;
        case "preset":
          await adapter.goToPreset(serial, command.preset_id);
          break;
        case "sweep_360":
          await adapter.panAndTilt(serial, "rotate360");
          break;
        case "calibrate":
          await adapter.calibratePtz(serial);
          break;
      }
      return { camera_id: cameraId, accepted: true };
    } catch {
      throw new BridgeOperationError({ code: "upstream_error", message: "Could not execute the PTZ command" });
    }
  }

  private async step(cameraId: string, serial: string, command: Extract<PtzCommand, { action: "step" }>): Promise<void> {
    const { adapter, maxStepDurationMs = 10_000 } = this.options;
    const { duration_ms: durationMs, speed } = command;
    if (durationMs === undefined || durationMs <= 0) {
      await adapter.panAndTilt(serial, command.direction, { durationMs, speed });
      return;
    }

    const step: Step = { serial };
    this.steps.set(cameraId, step);
    try {
      step.starting = adapter.panAndTilt(serial, command.direction, { durationMs, speed });
      await step.starting;
    } catch (error) {
      if (this.steps.get(cameraId) === step) this.steps.delete(cameraId);
      throw error;
    } finally {
      step.starting = undefined;
    }
    if (this.steps.get(cameraId) === step) {
      step.timer = setTimeout(async () => {
        step.stopping = this.stopStep(cameraId, serial);
        await step.stopping;
        if (this.steps.get(cameraId) === step) this.steps.delete(cameraId);
      }, Math.min(durationMs, maxStepDurationMs));
    }
  }

  private clearStep(cameraId: string): void {
    clearTimeout(this.steps.get(cameraId)?.timer);
    this.steps.delete(cameraId);
  }

  private async stopStep(cameraId: string, serial: string): Promise<void> {
    try {
      await this.options.adapter.stopPanTilt(serial);
    } catch {
      if (!this.disposed) this.options.logger.debug("Could not stop PTZ step", { cameraId });
    }
  }

  async stopAll(): Promise<void> {
    const active = [...this.steps];
    for (const [cameraId] of active) this.clearStep(cameraId);

    await Promise.allSettled(active.map(async ([cameraId, step]) => {
      if (step.stopping) return step.stopping;
      // The adapter can send the move after asynchronous station setup.
      if (step.starting) await step.starting.catch(() => {});
      await this.stopStep(cameraId, step.serial);
    }));
  }

  dispose(): void {
    this.disposed = true;
    for (const cameraId of this.steps.keys()) this.clearStep(cameraId);
  }
}
