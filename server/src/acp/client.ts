import { spawn, type ChildProcessWithoutNullStreams } from "node:child_process";
import os from "node:os";
import path from "node:path";
import { parseAcpPermissionPolicy, type AcpPermissionPolicy } from "../config.js";
import type {
  AcpSessionLaunchOptions,
  ConfigValue,
  JsonRpcNotification,
  JsonRpcRequest,
  JsonRpcResponse,
} from "./types.js";

interface PendingRequest {
  resolve: (value: unknown) => void;
  reject: (err: Error) => void;
  timer: NodeJS.Timeout;
}

export interface AcpPermissionOption {
  optionId?: string;
  kind?: string;
  name?: string;
}

export interface AcpPermissionAuditEntry {
  ts: number;
  sessionId: string | null;
  requestId: string | number;
  policy: AcpPermissionPolicy;
  decision: "approved" | "cancelled";
  optionId: string | null;
  toolName: string | null;
  title: string | null;
  availableOptions: string[];
}

export interface AcpClientCallbacks {
  onNotification?: (msg: JsonRpcNotification) => void;
  onExit?: (code: number | null, signal: NodeJS.Signals | null) => void;
  onError?: (err: Error) => void;
  onPermissionAudit?: (entry: AcpPermissionAuditEntry) => void;
  permissionPolicy?: AcpPermissionPolicy;
  maxStdoutBufferBytes?: number;
}

const DEFAULT_MAX_STDOUT_BUFFER_BYTES = 16 * 1024 * 1024;

/**
 * Builds a sanitized child process environment based on `process.env`,
 * stripping `RELAY_TOKEN` (case-insensitively) so spawned agents/CLIs/git hooks
 * cannot read the Relay master token.
 */
export function buildSanitizedChildEnv(
  overrides?: Record<string, string | undefined>
): NodeJS.ProcessEnv {
  const env: NodeJS.ProcessEnv = {};
  for (const [key, value] of Object.entries(process.env)) {
    if (key.toUpperCase() === "RELAY_TOKEN") continue;
    if (value !== undefined) {
      env[key] = value;
    }
  }
  if (overrides) {
    for (const [key, value] of Object.entries(overrides)) {
      if (process.platform === "win32") {
        const upper = key.toUpperCase();
        for (const existing of Object.keys(env)) {
          if (existing !== key && existing.toUpperCase() === upper) {
            delete env[existing];
          }
        }
      }
      if (value === undefined) {
        delete env[key];
      } else {
        env[key] = value;
      }
    }
  }
  return env;
}

function isRejectLikeOption(opt: AcpPermissionOption): boolean {
  const kind = (opt.kind || "").toLowerCase();
  const id = (opt.optionId || "").toLowerCase();
  return (
    kind.includes("reject") ||
    kind.includes("deny") ||
    kind.includes("cancel") ||
    id.includes("reject") ||
    id.includes("deny") ||
    id.includes("cancel")
  );
}

/**
 * Selects a permission option according to `policy`:
 * - `auto_always` (default): prefers `allow_always`, falls back to `allow_once`, then allow-like option.
 * - `auto_once`: prefers `allow_once`, falls back to `allow_always`, then allow-like option.
 * - `reject`: always returns `null` so the request is cancelled.
 */
export function pickAutoApproveOption(
  options: AcpPermissionOption[],
  policy: AcpPermissionPolicy = "auto_always"
): string | null {
  if (policy === "reject" || !Array.isArray(options) || options.length === 0) {
    return null;
  }

  const preferredOrder =
    policy === "auto_once"
      ? (["allow_once", "allow_always"] as const)
      : (["allow_always", "allow_once"] as const);

  for (const kind of preferredOrder) {
    const matched = options.find((o) => o.kind === kind && o.optionId);
    if (matched?.optionId) return matched.optionId;
  }

  const byId = options.find(
    (o) => o.optionId && o.optionId.toLowerCase().includes("allow") && !isRejectLikeOption(o)
  );
  if (byId?.optionId) return byId.optionId;

  const firstNonReject = options.find((o) => o.optionId && !isRejectLikeOption(o));
  return firstNonReject?.optionId ?? null;
}

function extractPermissionMeta(params: Record<string, unknown>): {
  sessionId: string | null;
  toolName: string | null;
  title: string | null;
} {
  const sessionId = typeof params.sessionId === "string" ? params.sessionId : null;
  const toolCall =
    params.toolCall && typeof params.toolCall === "object"
      ? (params.toolCall as Record<string, unknown>)
      : null;
  const toolName =
    typeof toolCall?.name === "string"
      ? toolCall.name
      : typeof params.toolName === "string"
        ? params.toolName
        : null;
  const title =
    typeof toolCall?.title === "string"
      ? toolCall.title
      : typeof params.title === "string"
        ? params.title
        : null;
  return { sessionId, toolName, title };
}

export class AcpClient {
  private proc: ChildProcessWithoutNullStreams | null = null;
  private nextId = 1;
  private pending = new Map<string, PendingRequest>();
  private stdoutBuffer = "";
  private closed = false;
  private stderrTail = "";
  private agentCapabilities: Record<string, unknown> = {};
  private disposePromise: Promise<void> | null = null;
  private readonly maxStdoutBufferBytes: number;

  constructor(
    private readonly command: string,
    private readonly args: string[],
    private readonly extraEnv?: Record<string, string>,
    private readonly callbacks: AcpClientCallbacks = {}
  ) {
    const configuredMax = callbacks.maxStdoutBufferBytes;
    this.maxStdoutBufferBytes =
      typeof configuredMax === "number" && Number.isFinite(configuredMax) && configuredMax >= 1024
        ? Math.trunc(configuredMax)
        : DEFAULT_MAX_STDOUT_BUFFER_BYTES;
  }

  get isAlive(): boolean {
    return (
      this.proc !== null &&
      !this.closed &&
      this.proc.exitCode === null &&
      this.proc.signalCode === null &&
      !this.proc.stdin.destroyed &&
      this.proc.stdin.writable
    );
  }

  get supportsLoadSession(): boolean {
    return Boolean(this.agentCapabilities.loadSession);
  }

  get supportsResumeSession(): boolean {
    const caps = this.agentCapabilities.sessionCapabilities as
      | Record<string, unknown>
      | undefined;
    return Boolean(caps && typeof caps === "object" && caps.resume !== undefined);
  }

  get supportsImagePrompt(): boolean {
    const caps = this.agentCapabilities.promptCapabilities as
      | Record<string, unknown>
      | undefined;
    if (caps && typeof caps === "object" && caps.image === false) {
      return false;
    }
    return true;
  }

  private reportError(err: Error): void {
    try {
      this.callbacks.onError?.(err);
    } catch {
      // isolate callback error
    }
  }

  private handleStdinError(err: Error): void {
    this.stderrTail = `${this.stderrTail}\n[stdin error] ${err.message}`.slice(-4000);
    this.closed = true;
    this.rejectAllPending(new Error(`ACP stdin error: ${err.message}`));
    this.reportError(err);
  }

  start(cwd?: string): void {
    if (this.proc) return;
    const localBin = path.join(os.homedir(), ".local", "bin");
    const currentPath = process.env.PATH || "";
    const mergedPath = currentPath.includes(localBin)
      ? currentPath
      : `${localBin}${path.delimiter}${currentPath}`;

    this.proc = spawn(this.command, this.args, {
      cwd: cwd || os.homedir(),
      stdio: ["pipe", "pipe", "pipe"],
      windowsHide: true,
      env: buildSanitizedChildEnv({
        PATH: mergedPath,
        ...this.extraEnv,
      }),
    });

    this.proc.stdin.on("error", (err: Error) => {
      this.handleStdinError(err);
    });

    this.proc.stdout.setEncoding("utf8");
    this.proc.stderr.setEncoding("utf8");

    this.proc.stdout.on("data", (chunk: string) => {
      if (this.closed) return;
      this.stdoutBuffer += chunk;

      let cursor = 0;
      let idx = this.stdoutBuffer.indexOf("\n", cursor);
      while (idx !== -1) {
        const line = this.stdoutBuffer.slice(cursor, idx).trim();
        cursor = idx + 1;
        if (line) {
          try {
            this.handleLine(line);
          } catch (err) {
            this.reportError(err instanceof Error ? err : new Error(String(err)));
          }
        }
        if (this.closed) {
          this.stdoutBuffer = "";
          return;
        }
        idx = this.stdoutBuffer.indexOf("\n", cursor);
      }

      if (cursor > 0) {
        this.stdoutBuffer = this.stdoutBuffer.slice(cursor);
      }

      if (Buffer.byteLength(this.stdoutBuffer, "utf8") > this.maxStdoutBufferBytes) {
        this.stdoutBuffer = "";
        const err = new Error(
          `ACP stdout line exceeded max buffer limit (${this.maxStdoutBufferBytes} bytes)`
        );
        this.reportError(err);
        this.rejectAllPending(err);
        void this.dispose();
      }
    });

    this.proc.stdout.on("error", (err: Error) => {
      this.reportError(err);
    });

    this.proc.stderr.on("data", (chunk: string) => {
      this.stderrTail = (this.stderrTail + chunk).slice(-4000);
    });

    this.proc.stderr.on("error", (err: Error) => {
      this.reportError(err);
    });

    this.proc.on("error", (err) => {
      this.closed = true;
      this.rejectAllPending(new Error(`ACP process error: ${err.message}`));
      this.reportError(err);
    });

    this.proc.on("exit", (code, signal) => {
      this.closed = true;
      this.stdoutBuffer = "";
      const tail = this.stderrTail.trim();
      const suffix = tail ? ` (${tail.slice(-300)})` : "";
      this.rejectAllPending(
        new Error(`ACP process exited with code=${code} signal=${signal}${suffix}`)
      );
      try {
        this.callbacks.onExit?.(code, signal);
      } catch (err) {
        this.reportError(err instanceof Error ? err : new Error(String(err)));
      }
    });
  }

  private rejectAllPending(err: Error): void {
    for (const [, entry] of this.pending) {
      clearTimeout(entry.timer);
      entry.reject(err);
    }
    this.pending.clear();
  }

  private tryWriteJson(payload: unknown): boolean {
    if (
      !this.proc ||
      this.closed ||
      this.proc.exitCode !== null ||
      this.proc.signalCode !== null ||
      !this.proc.stdin ||
      this.proc.stdin.destroyed ||
      !this.proc.stdin.writable
    ) {
      return false;
    }
    try {
      const serialized = `${JSON.stringify(payload)}\n`;
      this.proc.stdin.write(serialized, (err) => {
        if (err) {
          this.handleStdinError(err);
        }
      });
      return true;
    } catch (err) {
      this.handleStdinError(err instanceof Error ? err : new Error(String(err)));
      return false;
    }
  }

  private handleLine(line: string): void {
    let msg: Record<string, unknown>;
    try {
      msg = JSON.parse(line) as Record<string, unknown>;
    } catch {
      return;
    }
    if (!msg || typeof msg !== "object" || Array.isArray(msg)) {
      return;
    }

    const hasId = Object.prototype.hasOwnProperty.call(msg, "id") && msg.id !== undefined;
    const hasMethod = typeof msg.method === "string";

    if (hasId && !hasMethod) {
      const resp = msg as unknown as JsonRpcResponse;
      const key = `${typeof resp.id}:${String(resp.id)}`;
      const entry = this.pending.get(key);
      if (!entry) return;
      this.pending.delete(key);
      clearTimeout(entry.timer);
      if (resp.error) {
        entry.reject(new Error(`ACP RPC ${resp.error.code}: ${resp.error.message}`));
      } else {
        entry.resolve(resp.result);
      }
      return;
    }

    if (hasId && hasMethod) {
      try {
        this.handleServerRequest(msg as unknown as JsonRpcRequest);
      } catch (err) {
        this.reportError(err instanceof Error ? err : new Error(String(err)));
      }
      return;
    }

    if (hasMethod) {
      try {
        this.callbacks.onNotification?.(msg as unknown as JsonRpcNotification);
      } catch (err) {
        this.reportError(err instanceof Error ? err : new Error(String(err)));
      }
    }
  }

  private handleServerRequest(req: JsonRpcRequest): void {
    // Preserve exact JSON-RPC id type (string for agy, integer for codebuddy)
    if (req.method === "session/request_permission") {
      const params = req.params || {};
      const options = Array.isArray(params.options)
        ? (params.options as AcpPermissionOption[])
        : [];
      const policy =
        this.callbacks.permissionPolicy ??
        parseAcpPermissionPolicy(process.env.RELAY_ACP_PERMISSION_POLICY);
      const chosen = pickAutoApproveOption(options, policy);
      const meta = extractPermissionMeta(params);

      const audit: AcpPermissionAuditEntry = {
        ts: Date.now(),
        sessionId: meta.sessionId,
        requestId: req.id,
        policy,
        decision: chosen ? "approved" : "cancelled",
        optionId: chosen,
        toolName: meta.toolName,
        title: meta.title,
        availableOptions: options.map((o) => `${o.kind || "unknown"}:${o.optionId || ""}`),
      };
      try {
        this.callbacks.onPermissionAudit?.(audit);
      } catch {
        // isolate audit callback error
      }

      if (chosen) {
        this.tryWriteJson({
          jsonrpc: "2.0",
          id: req.id,
          result: {
            outcome: {
              outcome: "selected",
              optionId: chosen,
            },
          },
        });
      } else {
        this.tryWriteJson({
          jsonrpc: "2.0",
          id: req.id,
          result: {
            outcome: {
              outcome: "cancelled",
            },
          },
        });
      }
      return;
    }

    this.tryWriteJson({
      jsonrpc: "2.0",
      id: req.id,
      error: {
        code: -32601,
        message: `Relay client does not implement method: ${req.method}`,
      },
    });
  }

  request<T = unknown>(
    method: string,
    params: Record<string, unknown>,
    timeoutMs = 60_000
  ): Promise<T> {
    if (!this.isAlive) {
      return Promise.reject(new Error("ACP worker is not running"));
    }
    const id = this.nextId++;
    const key = `number:${id}`;
    return new Promise<T>((resolve, reject) => {
      const timer = setTimeout(() => {
        this.pending.delete(key);
        reject(new Error(`ACP request timeout after ${timeoutMs}ms: ${method}`));
      }, timeoutMs);
      timer.unref();

      this.pending.set(key, {
        resolve: resolve as (v: unknown) => void,
        reject,
        timer,
      });

      const ok = this.tryWriteJson({
        jsonrpc: "2.0",
        id,
        method,
        params,
      });
      if (!ok) {
        clearTimeout(timer);
        if (this.pending.delete(key)) {
          reject(new Error("ACP stdin is not writable"));
        }
      }
    });
  }

  notify(method: string, params: Record<string, unknown>): boolean {
    if (!this.isAlive) return false;
    return this.tryWriteJson({
      jsonrpc: "2.0",
      method,
      params,
    });
  }

  async initialize(): Promise<unknown> {
    const res = await this.request<Record<string, unknown>>(
      "initialize",
      {
        protocolVersion: 1,
        clientCapabilities: {},
        clientInfo: { name: "Relay", version: "1.0.0" },
      },
      20_000
    );
    if (res && typeof res === "object" && res.agentCapabilities && typeof res.agentCapabilities === "object") {
      this.agentCapabilities = res.agentCapabilities as Record<string, unknown>;
    }
    return res;
  }

  async newSession(
    cwd: string,
    options?: AcpSessionLaunchOptions
  ): Promise<Record<string, unknown>> {
    const params: Record<string, unknown> = {
      cwd,
      mcpServers: options?.mcpServers ?? [],
    };
    if (options?.meta && Object.keys(options.meta).length > 0) {
      params._meta = options.meta;
    }
    return this.request<Record<string, unknown>>("session/new", params, 30_000);
  }

  async loadSession(
    sessionId: string,
    cwd: string,
    options?: AcpSessionLaunchOptions
  ): Promise<Record<string, unknown>> {
    const params: Record<string, unknown> = {
      sessionId,
      cwd,
      mcpServers: options?.mcpServers ?? [],
    };
    if (options?.meta && Object.keys(options.meta).length > 0) {
      params._meta = options.meta;
    }
    return this.request<Record<string, unknown>>("session/load", params, 30_000);
  }

  async resumeSession(
    sessionId: string,
    cwd: string,
    options?: AcpSessionLaunchOptions
  ): Promise<Record<string, unknown>> {
    const params: Record<string, unknown> = {
      sessionId,
      cwd,
      mcpServers: options?.mcpServers ?? [],
    };
    if (options?.meta && Object.keys(options.meta).length > 0) {
      params._meta = options.meta;
    }
    return this.request<Record<string, unknown>>("session/resume", params, 30_000);
  }

  async listSessions(): Promise<Record<string, unknown>> {
    return this.request<Record<string, unknown>>("session/list", {}, 15_000);
  }

  async prompt(
    sessionId: string,
    promptBlocks: Array<Record<string, unknown>>
  ): Promise<Record<string, unknown>> {
    // Allow up to 30 minutes for complex agent turns
    return this.request<Record<string, unknown>>(
      "session/prompt",
      { sessionId, prompt: promptBlocks },
      30 * 60_000
    );
  }

  async setModel(sessionId: string, modelId: string): Promise<Record<string, unknown>> {
    return this.request<Record<string, unknown>>(
      "session/set_model",
      { sessionId, modelId },
      15_000
    );
  }

  async setMode(sessionId: string, modeId: string): Promise<Record<string, unknown>> {
    return this.request<Record<string, unknown>>(
      "session/set_mode",
      { sessionId, modeId },
      15_000
    );
  }

  async setConfigOption(
    sessionId: string,
    configId: string,
    value: ConfigValue
  ): Promise<Record<string, unknown>> {
    return this.request<Record<string, unknown>>(
      "session/set_config_option",
      { sessionId, configId, value },
      15_000
    );
  }

  cancel(sessionId: string): void {
    this.notify("session/cancel", { sessionId });
  }

  dispose(): Promise<void> {
    if (this.disposePromise) {
      return this.disposePromise;
    }
    if (!this.proc) {
      this.closed = true;
      this.stdoutBuffer = "";
      this.rejectAllPending(new Error("ACP worker disposed"));
      return Promise.resolve();
    }
    this.closed = true;
    this.stdoutBuffer = "";
    const proc = this.proc;
    this.rejectAllPending(new Error("ACP worker disposed"));

    this.disposePromise = new Promise<void>((resolve) => {
      if (proc.exitCode !== null || proc.signalCode !== null || proc.pid === undefined) {
        resolve();
        return;
      }
      let finished = false;
      const done = () => {
        if (finished) return;
        finished = true;
        clearTimeout(forceTimer);
        resolve();
      };
      proc.once("exit", done);
      try {
        if (!proc.stdin.destroyed) {
          proc.stdin.end();
        }
        proc.kill("SIGTERM");
      } catch {
        // ignore
      }
      const forceTimer = setTimeout(() => {
        try {
          if (proc.exitCode === null && proc.signalCode === null) proc.kill("SIGKILL");
        } catch {
          // ignore
        }
        done();
      }, 2000);
      forceTimer.unref();
    });

    return this.disposePromise;
  }
}
