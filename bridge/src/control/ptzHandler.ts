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
  defaultStepDurationMs?: number;
  maxStepDurationMs?: number;
}

interface Step {
  stopping?: Promise<void>;
  timer?: NodeJS.Timeout;
}

interface CameraSteps {
  serial: string;
  starting: Set<Promise<void>>;
  active?: Step;
}

export class PtzHandler {
  private readonly steps = new Map<string, CameraSteps>();
  private readonly queues = new Map<string, Promise<void>>();
  private stopGeneration = 0;
  private disposed = false;

  constructor(private readonly options: PtzHandlerOptions) {}

  async execute(cameraId: string, command: PtzCommand): Promise<PtzCommandResponse> {
    if (this.disposed) {
      throw new BridgeOperationError({ code: "internal", message: "PTZ handler is disposed" });
    }
    const { serial } = requireCamera(this.options, cameraId, "ptz");
    if (command.action === "preset" && command.preset_id.trim() === "") {
      return { camera_id: cameraId, accepted: false, message: "preset_id must not be empty" };
    }

    const generation = this.stopGeneration;
    return await this.enqueue(cameraId, () => this.executeSerialized(cameraId, serial, command, generation));
  }

  private enqueue<T>(cameraId: string, run: () => Promise<T>): Promise<T> {
    const previous = this.queues.get(cameraId);
    const task = previous ? previous.then(run, run) : run();
    const settled = task.then(() => undefined, () => undefined).finally(() => {
      if (this.queues.get(cameraId) === settled) {
        this.queues.delete(cameraId);
      }
    });
    this.queues.set(cameraId, settled);
    return task;
  }

  private async executeSerialized(
    cameraId: string,
    serial: string,
    command: PtzCommand,
    generation: number,
  ): Promise<PtzCommandResponse> {
    if (this.disposed || this.stopGeneration !== generation) {
      throw new BridgeOperationError({ code: "internal", message: "PTZ command canceled" });
    }
    const { adapter } = this.options;
    const steps = this.steps.get(cameraId);
    const previousStep = steps?.active;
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
      if (command.action !== "step" && steps && previousStep) {
        this.clearStep(cameraId, steps, previousStep);
      }
      return { camera_id: cameraId, accepted: true };
    } catch {
      throw new BridgeOperationError({ code: "upstream_error", message: "Could not execute the PTZ command" });
    }
  }

  private async step(cameraId: string, serial: string, command: Extract<PtzCommand, { action: "step" }>): Promise<void> {
    const { adapter, defaultStepDurationMs = 500, maxStepDurationMs = 10_000 } = this.options;
    const { duration_ms: durationMs, speed } = command;
    const requestedDurationMs = durationMs !== undefined && durationMs > 0 ? durationMs : defaultStepDurationMs;
    const boundedDurationMs = Math.max(1, Math.min(requestedDurationMs, maxStepDurationMs));
    const steps: CameraSteps = this.steps.get(cameraId) ?? { serial, starting: new Set() };
    const previousStep = steps.active;
    const starting = adapter.panAndTilt(serial, command.direction, { durationMs, speed });
    steps.starting.add(starting);
    this.steps.set(cameraId, steps);
    try {
      await starting;
      if (this.steps.get(cameraId) !== steps || (steps.active && steps.active !== previousStep)) return;
      if (previousStep) this.clearStep(cameraId, steps, previousStep);

      const step: Step = {};
      steps.active = step;
      step.timer = setTimeout(() => {
        if (this.disposed || this.steps.get(cameraId) !== steps || steps.active !== step) {
          return;
        }
        void this.enqueue(cameraId, async () => {
          if (this.disposed || this.steps.get(cameraId) !== steps || steps.active !== step) {
            return;
          }
          step.stopping = this.stopStep(cameraId, serial);
          await step.stopping;
          this.clearStep(cameraId, steps, step);
        });
      }, boundedDurationMs);
    } finally {
      steps.starting.delete(starting);
      this.removeIdleSteps(cameraId, steps);
    }
  }

  private clearStep(cameraId: string, steps: CameraSteps, step: Step): void {
    if (steps.active !== step) return;
    clearTimeout(step.timer);
    steps.active = undefined;
    this.removeIdleSteps(cameraId, steps);
  }

  private removeIdleSteps(cameraId: string, steps: CameraSteps): void {
    if (!steps.active && steps.starting.size === 0 && this.steps.get(cameraId) === steps) {
      this.steps.delete(cameraId);
    }
  }

  private async stopStep(cameraId: string, serial: string): Promise<void> {
    try {
      await this.options.adapter.stopPanTilt(serial);
    } catch {
      if (!this.disposed) this.options.logger.debug("Could not stop PTZ step", { cameraId });
    }
  }

  async stopAll(): Promise<void> {
    this.stopGeneration += 1;
    const active = [...this.steps];
    const queued = [...this.queues.values()];
    this.steps.clear();

    await Promise.allSettled([
      ...queued,
      ...active.map(async ([cameraId, steps]) => {
        clearTimeout(steps.active?.timer);
        const stopping = steps.active && (steps.active.stopping ?? this.stopStep(cameraId, steps.serial));
        if (steps.starting.size === 0) return stopping;

        // A replacement can send a move after the first stop, during station setup.
        await Promise.allSettled(steps.starting);
        await stopping;
        await this.stopStep(cameraId, steps.serial);
      }),
    ]);
  }

  dispose(): void {
    this.disposed = true;
    for (const steps of this.steps.values()) clearTimeout(steps.active?.timer);
    this.steps.clear();
  }
}
