import { createServer } from "node:http";
import type { IncomingMessage, Server, ServerResponse } from "node:http";
import { WebSocket, WebSocketServer } from "ws";
import type { RawData } from "ws";
import { DEFAULT_BRIDGE_VERSION } from "../bridgeService.js";
import type { BridgeService } from "../bridgeService.js";
import { assertLoopbackHost } from "../config.js";
import type { BridgeConfig } from "../config.js";
import { buildBridgeEnvelope, parseHubToBridgeEnvelope, PROTOCOL_VERSION } from "../protocol/types.js";
import type { AuthChallengeSubmission, BridgeToHubMessage } from "../protocol/types.js";
import type { Logger } from "../util/logger.js";

const MAX_CHALLENGE_BODY_BYTES = 64 * 1024;
const MAX_IPC_PAYLOAD_BYTES = 256 * 1024;
const MAX_IN_FLIGHT_REQUESTS = 64;
const CLOSE_TIMEOUT_MS = 1000;

export interface IpcServerOptions {
  config: BridgeConfig;
  service: BridgeService;
  logger: Logger;
  bridgeVersion?: string;
  onShutdown?: () => void;
}

export interface IpcServerAddress {
  host: string;
  port: number;
  path: string;
  wsUrl: string;
  httpUrl: string;
}

function writeJson(response: ServerResponse, status: number, body: unknown): void {
  response.writeHead(status, { "Content-Type": "application/json; charset=utf-8" });
  response.end(JSON.stringify(body));
}

function isLoopbackHostHeader(hostHeader: string | undefined): boolean {
  return hostHeader === undefined || hostHeader === "::1"
    || /^(?:127\.0\.0\.1|localhost|\[::1\])(?::[0-9]+)?$/i.test(hostHeader);
}

function isLocalRequest(request: IncomingMessage): boolean {
  return request.headers.origin === undefined && isLoopbackHostHeader(request.headers.host);
}

function parseChallenge(body: string): AuthChallengeSubmission | undefined {
  const value: unknown = JSON.parse(body);
  if (typeof value !== "object" || value === null || Array.isArray(value)) return;
  const { kind, challenge_id, answer, code } = value as Record<string, unknown>;
  if (typeof challenge_id !== "string") return;
  if (kind === "captcha" && typeof answer === "string") return { kind, challenge_id, answer };
  if (kind === "two_factor" && typeof code === "string") return { kind, challenge_id, code };
}

function unsupportedOperation(message: string): BridgeToHubMessage {
  return { type: "error", error: { code: "unsupported_operation", message, retryable: false } };
}

function decodeText(data: RawData): string {
  if (Array.isArray(data)) return Buffer.concat(data).toString("utf8");
  return (Buffer.isBuffer(data) ? data : Buffer.from(data)).toString("utf8");
}

export class IpcServer {
  private readonly server: Server;
  private readonly wss = new WebSocketServer({ noServer: true, maxPayload: MAX_IPC_PAYLOAD_BYTES });
  private readonly clients = new Set<WebSocket>();
  private readonly inFlight = new Set<Promise<void>>();
  private starting?: Promise<IpcServerAddress>;
  private closing?: Promise<void>;
  private shutdownRequested = false;

  constructor(private readonly options: IpcServerOptions) {
    assertLoopbackHost(options.config.host);
    this.server = createServer((request, response) => {
      void this.handleHttp(request, response).catch(() => {
        if (response.destroyed) return;
        if (!response.headersSent) writeJson(response, 500, { error: "internal" });
        else response.destroy();
      });
    });
    this.server.on("upgrade", (request, socket, head) => {
      socket.on("error", () => socket.destroy());
      if (!isLocalRequest(request)) {
        socket.end("HTTP/1.1 403 Forbidden\r\nConnection: close\r\n\r\n", () => socket.destroy());
        return;
      }
      let pathname: string;
      try {
        pathname = new URL(request.url ?? "/", "http://127.0.0.1").pathname;
      } catch {
        pathname = "";
      }
      if (pathname !== options.config.path) {
        socket.end("HTTP/1.1 404 Not Found\r\nConnection: close\r\n\r\n", () => socket.destroy());
        return;
      }
      if (this.closing || this.shutdownRequested) {
        socket.destroy();
        return;
      }
      this.wss.handleUpgrade(request, socket, head, (ws) => this.attachClient(ws));
    });
  }

  start(): Promise<IpcServerAddress> {
    if (this.closing) return Promise.reject(new Error("IPC server is closed"));
    return this.starting ??= this.listen().catch((error: unknown) => {
      this.starting = undefined;
      throw error;
    });
  }

  private async listen(): Promise<IpcServerAddress> {
    const { config, logger } = this.options;
    const host = assertLoopbackHost(config.host).replace(/^\[(::1)\]$/, "$1");
    const bindHost = host.toLowerCase() === "localhost" ? "127.0.0.1" : host;
    await new Promise<void>((resolve, reject) => {
      const onListening = (): void => {
        this.server.off("error", onListenError);
        this.server.on("error", () => logger.error("IPC server error"));
        resolve();
      };
      const onListenError = (error: Error): void => {
        this.server.off("listening", onListening);
        this.server.off("error", onListenError);
        reject(error);
      };
      this.server.once("error", onListenError);
      this.server.once("listening", onListening);
      try {
        this.server.listen(config.port, bindHost);
      } catch (error) {
        if (error instanceof Error) onListenError(error);
        else onListenError(new Error("IPC listen failed"));
      }
    });
    const address = this.server.address();
    if (address === null || typeof address === "string") throw new Error("IPC server did not bind a TCP port");
    const urlHost = bindHost.includes(":") ? `[${bindHost}]` : bindHost;
    const authority = `${urlHost}:${address.port}`;
    return {
      host: bindHost, port: address.port, path: config.path,
      wsUrl: `ws://${authority}${config.path}`,
      httpUrl: `http://${authority}`,
    };
  }

  private async handleHttp(request: IncomingMessage, response: ServerResponse): Promise<void> {
    if (!isLocalRequest(request)) {
      writeJson(response, 403, { error: "forbidden" });
      return;
    }
    const { service, bridgeVersion = DEFAULT_BRIDGE_VERSION } = this.options;
    let pathname: string;
    try {
      pathname = new URL(request.url ?? "/", "http://127.0.0.1").pathname;
    } catch {
      writeJson(response, 404, { error: "not_found" });
      return;
    }
    if (request.method === "GET" && pathname === "/health") {
      writeJson(response, 200, {
        status: "ok", bridge_version: bridgeVersion, protocol_version: PROTOCOL_VERSION,
        auth_state: service.getAuthStatusResponse().auth.state,
      });
    } else if (request.method === "GET" && pathname === "/auth/status") {
      writeJson(response, 200, service.getAuthStatusResponse(true));
    } else if (request.method === "POST" && pathname === "/auth/challenge") {
      await this.handleChallenge(request, response);
    } else {
      writeJson(response, 404, { error: "not_found" });
    }
  }

  private async handleChallenge(request: IncomingMessage, response: ServerResponse): Promise<void> {
    const chunks: Buffer[] = [];
    let byteLength = 0;
    if (Number(request.headers["content-length"]) <= MAX_CHALLENGE_BODY_BYTES
      || request.headers["content-length"] === undefined) {
      for await (const chunk of request.iterator({ destroyOnReturn: false }) as AsyncIterable<Buffer>) {
        byteLength += chunk.length;
        if (byteLength > MAX_CHALLENGE_BODY_BYTES) break;
        chunks.push(chunk);
      }
    } else {
      byteLength = MAX_CHALLENGE_BODY_BYTES + 1;
    }
    if (byteLength > MAX_CHALLENGE_BODY_BYTES) {
      response.setHeader("Connection", "close");
      writeJson(response, 413, { error: "body_too_large" });
      request.resume();
      return;
    }
    let submission: AuthChallengeSubmission | undefined;
    try {
      submission = parseChallenge(Buffer.concat(chunks, byteLength).toString("utf8"));
    } catch {
      // JSON parse errors can embed the request body.
    }
    if (!submission) {
      writeJson(response, 400, { error: "invalid_challenge" });
      return;
    }
    const result = await this.options.service.submitAuthChallenge(submission);
    writeJson(response, result.accepted ? 200 : 409, result);
  }

  private attachClient(ws: WebSocket): void {
    this.clients.add(ws);
    const disconnect = (): void => {
      if (this.clients.delete(ws) && this.clients.size === 0 && !this.closing && !this.shutdownRequested) {
        void this.options.service.stopActiveStreams("client_disconnected").catch(() => {
          this.options.logger.warn("Could not stop streams after IPC disconnect");
        });
      }
    };
    ws.once("close", disconnect);
    ws.on("error", () => {
      disconnect();
      ws.terminate();
    });
    this.sendMessage(ws, this.options.service.getReadyMessage());

    ws.on("message", (data, isBinary) => {
      void this.dispatch(ws, data, isBinary).catch(() => {
        this.options.logger.error("IPC dispatch failed");
        ws.close(1011, "IPC dispatch failed");
      });
    });
  }

  private async dispatch(ws: WebSocket, data: RawData, isBinary: boolean): Promise<void> {
    if (ws.readyState !== WebSocket.OPEN || this.closing || this.shutdownRequested) return;
    if (isBinary) {
      this.sendMessage(ws, unsupportedOperation("Binary media frames are bridge-to-hub only"));
      return;
    }
    const parsed = parseHubToBridgeEnvelope(decodeText(data));
    if (!parsed.ok) {
      this.sendMessage(ws, unsupportedOperation(parsed.message), parsed.requestId);
      if (parsed.kind === "unsupported_version") ws.close(1002, "Unsupported protocol version");
      return;
    }
    const { message, request_id } = parsed.envelope;
    const shutdown = message.type === "shutdown";
    if (shutdown) {
      this.shutdownRequested = true;
      try {
        // Initiate cancellation of pending streams before waiting for their replies.
        const reply = await this.options.service.handleMessage(message);
        await Promise.allSettled(this.inFlight);
        if (reply) this.sendMessage(ws, reply, request_id);
        await this.close();
      } finally {
        this.options.onShutdown?.();
      }
      return;
    }
    if (this.inFlight.size >= MAX_IN_FLIGHT_REQUESTS) {
      this.sendMessage(ws, {
        type: "error", error: { code: "internal", message: "Too many IPC requests in flight", retryable: true },
      }, request_id);
      return;
    }
    const pending = this.options.service.handleMessage(message).then((reply) => {
      if (reply) this.sendMessage(ws, reply, request_id);
    });
    this.inFlight.add(pending);
    try {
      await pending;
    } finally {
      this.inFlight.delete(pending);
    }
  }

  private sendMessage(ws: WebSocket, message: BridgeToHubMessage, requestId?: string): void {
    if (ws.readyState === WebSocket.OPEN) ws.send(JSON.stringify(buildBridgeEnvelope(message, requestId)));
  }

  broadcast(message: BridgeToHubMessage): void {
    const text = JSON.stringify(buildBridgeEnvelope(message));
    for (const ws of this.clients) {
      if (ws.readyState === WebSocket.OPEN) ws.send(text);
    }
  }

  sendBinaryFrame(frame: Uint8Array): void {
    for (const ws of this.clients) {
      if (ws.readyState === WebSocket.OPEN) ws.send(frame, { binary: true });
    }
  }

  isBackpressured(): boolean {
    for (const ws of this.clients) {
      if (ws.readyState === WebSocket.OPEN && ws.bufferedAmount > this.options.config.backpressureBytes) return true;
    }
    return false;
  }

  close(): Promise<void> {
    return this.closing ??= this.closeServers();
  }

  private async closeServers(): Promise<void> {
    await this.starting?.catch(() => undefined);
    const timer = setTimeout(() => {
      for (const ws of this.wss.clients) ws.terminate();
    }, CLOSE_TIMEOUT_MS);
    try {
      for (const ws of this.wss.clients) ws.close(1001, "Bridge shutting down");
      await Promise.all([
        new Promise<void>((resolve, reject) => this.wss.close((error) => error ? reject(error) : resolve())),
        new Promise<void>((resolve, reject) => {
          if (!this.server.listening) return resolve();
          this.server.close((error) => error ? reject(error) : resolve());
          this.server.closeAllConnections();
        }),
      ]);
    } finally {
      clearTimeout(timer);
    }
  }
}
