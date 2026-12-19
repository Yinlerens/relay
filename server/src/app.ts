import crypto from "node:crypto";
import multipart from "@fastify/multipart";
import websocket from "@fastify/websocket";
import Fastify, { type FastifyInstance } from "fastify";
import type { AcpPermissionAuditEntry } from "./acp/client.js";
import { RelayEventBus, SessionManager } from "./acp/manager.js";
import {
  makeAuthHook,
  redactSensitiveUrl,
  signScopedToken as signScopedHmacToken,
  verifyScopedToken as verifyScopedHmacToken,
} from "./auth.js";
import type { AgentProfile, AppConfig } from "./config.js";
import { RelayDatabase } from "./db.js";
import { registerQuotaRoutes } from "./routes/quotas.js";
import { registerSessionRoutes } from "./routes/sessions.js";
import { registerSettingsRoutes } from "./routes/settings.js";
import { registerSwarmRoutes } from "./routes/swarms.js";
import { registerTavernRoutes } from "./routes/tavern.js";
import { registerUploadRoutes } from "./routes/uploads.js";
import { registerWuwaRoutes } from "./routes/wuwa.js";
import { registerZzzRoutes } from "./routes/zzz.js";
import { registerSilverRoutes } from "./routes/silver.js";
import { registerTgRoutes } from "./routes/tg.js";
import { SwarmManager } from "./swarm/manager.js";
import { registerSwarmMcpRoutes } from "./swarm/mcp.js";
import { TavernBridge } from "./tavern/bridge.js";
import type { TavernBridgeLike } from "./tavern/types.js";
import { TgBridge } from "./tg/bridge.js";
import type { TgBridgeLike } from "./tg/types.js";
import { cleanupOrphanUploads } from "./utils/uploads-cleanup.js";

const DEFAULT_WS_HEARTBEAT_MS = 30_000;
const DEFAULT_WS_MAX_BUFFERED_BYTES = 4 * 1024 * 1024;
const DEFAULT_WS_MAX_PAYLOAD_BYTES = 64 * 1024;
const DEFAULT_WS_CLOSE_GRACE_MS = 500;
const DEFAULT_APP_CLOSE_TIMEOUT_MS = 3_000;

export interface RelayServerInstance {
  app: FastifyInstance;
  db: RelayDatabase;
  eventBus: RelayEventBus;
  manager: SessionManager;
  swarmManager: SwarmManager;
  tavernBridge: TavernBridgeLike;
  tgBridge: TgBridgeLike;
  /** Internal HMAC signing secret (alias kept as `internalMcpToken` for backward compatibility). */
  internalMcpToken: string;
  internalSecret: string;
  signScopedToken: (scope: string, ttlSec?: number) => string;
  verifyScopedToken: (token: string | undefined, expectedScope: string) => boolean;
  listen: () => Promise<{ host: string; port: number; baseUrl: string }>;
  close: () => Promise<void>;
}

export interface CreateRelayServerOptions {
  tavernBridge?: TavernBridgeLike;
  tgBridge?: TgBridgeLike;
  logger?: boolean | { level?: string };
  wsHeartbeatIntervalMs?: number;
  wsMaxBufferedBytes?: number;
  closeTimeoutMs?: number;
  swarmMaxAutoWorkerTurns?: number;
  swarmMaxAutoSwarmTurns?: number;
  allowLegacyTgInternalToken?: boolean;
  cancelGraceMs?: number;
  onPermissionAudit?: (entry: AcpPermissionAuditEntry) => void;
  silverFetch?: typeof fetch;
}

interface TrackedWsClient {
  socket: {
    readyState: number;
    bufferedAmount: number;
    send: (data: string, cb?: (err?: Error) => void) => void;
    ping: (data?: unknown, mask?: boolean, cb?: (err?: Error) => void) => void;
    close: (code?: number, reason?: string) => void;
    terminate: () => void;
  };
  isAlive: boolean;
}

export function normalizeIncomingUrl(rawUrl: string | undefined): string {
  const url = rawUrl || "/";
  if (url.startsWith("/")) return url;
  if (/^(?:https?|wss?):\/\//i.test(url)) {
    try {
      const parsed = new URL(url);
      return `${parsed.pathname || "/"}${parsed.search || ""}`;
    } catch {
      return url;
    }
  }
  return url;
}

function buildLoggerOption(
  rawLogger: boolean | { level?: string } | undefined
): boolean | Record<string, unknown> {
  if (!rawLogger) return false;
  const base = typeof rawLogger === "object" ? { ...rawLogger } : {};
  return {
    ...base,
    serializers: {
      req(request: { method?: string; url?: string; hostname?: string; remoteAddress?: string }) {
        return {
          method: request.method,
          url: redactSensitiveUrl(request.url),
          hostname: request.hostname,
          remoteAddress: request.remoteAddress,
        };
      },
    },
  };
}

export async function createRelayServer(
  config: AppConfig,
  agents: AgentProfile[],
  options?: CreateRelayServerOptions
): Promise<RelayServerInstance> {
  const loggingEnabled = Boolean(options?.logger);
  const app = Fastify({
    logger: buildLoggerOption(options?.logger) as never,
    rewriteUrl: (req) => normalizeIncomingUrl(req.url),
  });

  const db = new RelayDatabase(config.dbPath);
  const eventBus = new RelayEventBus();
  const internalSecret = crypto.randomBytes(32).toString("hex");
  const signScopedToken = (scope: string, ttlSec = 3600) =>
    signScopedHmacToken(internalSecret, scope, ttlSec);
  const verifyScopedToken = (token: string | undefined, expectedScope: string) =>
    verifyScopedHmacToken(internalSecret, token, expectedScope);

  const onPermissionAudit = (entry: AcpPermissionAuditEntry) => {
    if (loggingEnabled) {
      app.log.warn({ acpPermission: entry }, "acp permission decision");
    }
    options?.onPermissionAudit?.(entry);
  };

  const manager = new SessionManager(config, db, agents, {
    eventBus,
    cancelGraceMs: options?.cancelGraceMs,
    onPermissionAudit,
    onError: (err, context) => {
      if (loggingEnabled) {
        app.log.warn({ err, ...context }, "acp manager error");
      }
    },
  });

  let boundPort = config.port;
  const getBaseUrl = () => {
    const normalizedHost = config.host.trim().toLowerCase().replace(/^\[|\]$/g, "");
    let targetHost: string;
    if (
      !normalizedHost ||
      normalizedHost === "0.0.0.0" ||
      normalizedHost === "*" ||
      normalizedHost === "localhost" ||
      normalizedHost === "127.0.0.1"
    ) {
      targetHost = "127.0.0.1";
    } else if (normalizedHost === "::" || normalizedHost === "::1") {
      targetHost = "[::1]";
    } else if (normalizedHost.includes(":")) {
      targetHost = `[${normalizedHost}]`;
    } else {
      targetHost = normalizedHost;
    }
    return `http://${targetHost}:${boundPort}`;
  };

  const swarmManager = new SwarmManager(config, db, manager, internalSecret, getBaseUrl, {
    maxAutoWorkerTurns: options?.swarmMaxAutoWorkerTurns,
    maxAutoSwarmTurns: options?.swarmMaxAutoSwarmTurns,
  });
  const tavernBridge: TavernBridgeLike =
    options?.tavernBridge ?? new TavernBridge(config, db, manager);
  const tgBridge: TgBridgeLike =
    options?.tgBridge ?? new TgBridge(config, manager, internalSecret, getBaseUrl);

  let uploadCleanupTimer: NodeJS.Timeout | null = null;
  let initialUploadCleanup: NodeJS.Immediate | null = null;
  let wsHeartbeatTimer: NodeJS.Timeout | null = null;
  let isClosing = false;
  let closePromise: Promise<void> | null = null;

  await app.register(multipart, {
    limits: {
      fileSize: 25 * 1024 * 1024,
      files: 1,
    },
  });
  await app.register(websocket, {
    options: {
      maxPayload: DEFAULT_WS_MAX_PAYLOAD_BYTES,
    },
  });

  app.addHook(
    "onRequest",
    makeAuthHook(config.relayToken, internalSecret, {
      host: config.host,
      allowUnauthenticated: config.allowUnauthenticated,
      allowedOrigins: config.allowedOrigins,
      allowLegacyTgInternalToken: options?.allowLegacyTgInternalToken ?? false,
    })
  );

  if (loggingEnabled) {
    app.addHook("onError", async (req, _reply, err) => {
      app.log.error(
        { err, method: req.method, url: redactSensitiveUrl(req.url) },
        "relay request error"
      );
    });
    app.addHook("onResponse", async (req, reply) => {
      if (reply.statusCode >= 500 || reply.elapsedTime > 5000) {
        const level = reply.statusCode >= 500 ? "error" : "warn";
        app.log[level](
          {
            method: req.method,
            url: redactSensitiveUrl(req.url),
            statusCode: reply.statusCode,
            elapsedMs: Math.round(reply.elapsedTime),
          },
          "relay response anomaly"
        );
      }
    });
  }

  app.get("/healthz", async () => ({
    ok: true,
    service: "relay",
    agents: manager.getAgents().map((a) => a.id),
  }));

  registerSessionRoutes(app, config, db, manager, swarmManager);
  registerUploadRoutes(app, config, db);
  registerSettingsRoutes(app, db, config);
  registerQuotaRoutes(app, config);
  registerSwarmRoutes(app, swarmManager);
  registerSwarmMcpRoutes(app, swarmManager);
  registerTavernRoutes(app, config, tavernBridge);
  registerTgRoutes(app, tgBridge, internalSecret);
  registerWuwaRoutes(app, db);
  registerZzzRoutes(app, db);
  registerSilverRoutes(
    app,
    config,
    db,
    options?.silverFetch ? { fetchImpl: options.silverFetch } : undefined
  );

  const wsClients = new Set<TrackedWsClient>();
  const wsMaxBufferedBytes =
    typeof options?.wsMaxBufferedBytes === "number" && options.wsMaxBufferedBytes > 0
      ? options.wsMaxBufferedBytes
      : DEFAULT_WS_MAX_BUFFERED_BYTES;
  const wsHeartbeatIntervalMs =
    typeof options?.wsHeartbeatIntervalMs === "number" && options.wsHeartbeatIntervalMs > 0
      ? options.wsHeartbeatIntervalMs
      : DEFAULT_WS_HEARTBEAT_MS;

  const closeSocketGracefully = (
    sock: TrackedWsClient["socket"],
    code: number,
    reason: string,
    graceMs = DEFAULT_WS_CLOSE_GRACE_MS
  ) => {
    try {
      sock.close(code, reason);
    } catch {
      try {
        sock.terminate();
      } catch {
        // ignore
      }
      return;
    }
    const timer = setTimeout(() => {
      try {
        if (sock.readyState !== 3) {
          sock.terminate();
        }
      } catch {
        // ignore
      }
    }, graceMs);
    timer.unref();
  };

  const unsubscribeBroadcast = eventBus.subscribe((ev) => {
    if (wsClients.size === 0) return;
    const encoded = JSON.stringify(ev);
    for (const client of Array.from(wsClients)) {
      const sock = client.socket;
      if (sock.readyState !== 1) continue;
      if (sock.bufferedAmount > wsMaxBufferedBytes) {
        wsClients.delete(client);
        closeSocketGracefully(sock, 4008, "Backpressure limit exceeded");
        continue;
      }
      sock.send(encoded, (err) => {
        if (err && loggingEnabled) {
          app.log.warn({ err }, "relay websocket send error");
        }
      });
    }
  });

  const ensureWsHeartbeat = () => {
    if (wsHeartbeatTimer) return;
    wsHeartbeatTimer = setInterval(() => {
      for (const client of Array.from(wsClients)) {
        const sock = client.socket;
        if (sock.readyState !== 1) {
          wsClients.delete(client);
          continue;
        }
        if (!client.isAlive) {
          wsClients.delete(client);
          try {
            sock.terminate();
          } catch {
            // ignore
          }
          continue;
        }
        client.isAlive = false;
        try {
          sock.ping(undefined, undefined, () => {
            // ignore async ping send errors
          });
        } catch {
          wsClients.delete(client);
          try {
            sock.terminate();
          } catch {
            // ignore
          }
        }
      }
    }, wsHeartbeatIntervalMs);
    wsHeartbeatTimer.unref();
  };

  app.get("/ws", { websocket: true }, (socket) => {
    const tracked: TrackedWsClient = {
      socket: socket as unknown as TrackedWsClient["socket"],
      isAlive: true,
    };
    wsClients.add(tracked);
    ensureWsHeartbeat();

    socket.on("pong", () => {
      tracked.isAlive = true;
    });

    socket.on("message", (raw: Buffer | string) => {
      tracked.isAlive = true;
      try {
        const msg = JSON.parse(raw.toString()) as { type?: string };
        if (msg.type === "ping" && socket.readyState === 1) {
          socket.send(
            JSON.stringify({ type: "pong", ts: Date.now(), seq: eventBus.lastSeq }),
            () => {}
          );
        }
      } catch {
        // ignore malformed frames
      }
    });

    socket.on("error", (err: Error) => {
      if (loggingEnabled) {
        app.log.warn({ err }, "relay websocket error");
      }
    });

    socket.on("close", () => {
      wsClients.delete(tracked);
    });

    if (socket.readyState === 1) {
      socket.send(
        JSON.stringify({ type: "pong", ts: Date.now(), seq: eventBus.lastSeq }),
        () => {}
      );
    }
  });

  const runUploadCleanup = () => {
    if (isClosing) return;
    try {
      const result = cleanupOrphanUploads(db, config.uploadsDir);
      if (loggingEnabled && (result.removedRecords > 0 || result.removedStrayFiles > 0)) {
        app.log.warn(result, "cleaned orphan uploads");
      }
    } catch (err) {
      if (loggingEnabled) {
        app.log.warn({ err }, "orphan upload cleanup failed");
      }
    }
  };

  const listen = async () => {
    await app.listen({ host: config.host, port: config.port });
    const addr = app.server.address();
    if (addr && typeof addr === "object") {
      boundPort = addr.port;
    }
    if (tavernBridge instanceof TavernBridge && config.tavernEnabled) {
      tavernBridge.warmup();
    }
    if (tgBridge instanceof TgBridge && config.tgEnabled !== false) {
      tgBridge.warmup();
    }
    initialUploadCleanup = setImmediate(() => {
      initialUploadCleanup = null;
      runUploadCleanup();
    });
    if (!uploadCleanupTimer) {
      uploadCleanupTimer = setInterval(runUploadCleanup, 6 * 60 * 60 * 1000);
      uploadCleanupTimer.unref();
    }
    return {
      host: config.host,
      port: boundPort,
      baseUrl: getBaseUrl(),
    };
  };

  const appCloseTimeoutMs =
    typeof options?.closeTimeoutMs === "number" && options.closeTimeoutMs > 0
      ? options.closeTimeoutMs
      : DEFAULT_APP_CLOSE_TIMEOUT_MS;

  const close = (): Promise<void> => {
    if (closePromise) return closePromise;
    isClosing = true;
    closePromise = (async () => {
      if (initialUploadCleanup) {
        clearImmediate(initialUploadCleanup);
        initialUploadCleanup = null;
      }
      if (uploadCleanupTimer) {
        clearInterval(uploadCleanupTimer);
        uploadCleanupTimer = null;
      }
      if (wsHeartbeatTimer) {
        clearInterval(wsHeartbeatTimer);
        wsHeartbeatTimer = null;
      }
      unsubscribeBroadcast();

      // Abort all active swarm_wait long-polls BEFORE app.close() so HTTP drain never deadlocks
      try {
        swarmManager.disposeAll();
      } catch (err) {
        if (loggingEnabled) app.log.warn({ err }, "swarmManager.disposeAll failed during shutdown");
      }

      // Close open WS sockets with graceful Close frame + delayed terminate fallback
      for (const client of Array.from(wsClients)) {
        closeSocketGracefully(client.socket, 1001, "Server shutting down");
      }
      wsClients.clear();

      // 1. Stop accepting new HTTP/WS traffic with bounded timeout + force-close fallback
      let closeTimer: NodeJS.Timeout | null = null;
      const appClosePromise = app.close().catch((err) => {
        if (loggingEnabled) app.log.warn({ err }, "app.close failed during shutdown");
      });
      try {
        await Promise.race([
          appClosePromise,
          new Promise<void>((resolve) => {
            closeTimer = setTimeout(() => {
              if (loggingEnabled) {
                app.log.warn(
                  { timeoutMs: appCloseTimeoutMs },
                  "app.close timed out; forcing remaining HTTP connections closed"
                );
              }
              try {
                app.server.closeAllConnections?.();
              } catch {
                // ignore
              }
              resolve();
            }, appCloseTimeoutMs);
            closeTimer.unref();
          }),
        ]);
      } finally {
        if (closeTimer) {
          clearTimeout(closeTimer);
          closeTimer = null;
        }
      }

      // 2. Dispose subsystems safely
      try {
        await tgBridge.close();
      } catch (err) {
        if (loggingEnabled) app.log.warn({ err }, "tgBridge.close failed during shutdown");
      }
      try {
        await tavernBridge.dispose();
      } catch (err) {
        if (loggingEnabled) app.log.warn({ err }, "tavernBridge.dispose failed during shutdown");
      }
      try {
        swarmManager.disposeAll();
      } catch (err) {
        if (loggingEnabled) app.log.warn({ err }, "swarmManager.disposeAll failed during shutdown");
      }
      try {
        await manager.disposeAll();
      } catch (err) {
        if (loggingEnabled) app.log.warn({ err }, "manager.disposeAll failed during shutdown");
      }

      // 3. Close SQLite database last
      db.close();
    })();
    return closePromise;
  };

  return {
    app,
    db,
    eventBus,
    manager,
    swarmManager,
    tavernBridge,
    tgBridge,
    internalMcpToken: internalSecret,
    internalSecret,
    signScopedToken,
    verifyScopedToken,
    listen,
    close,
  };
}
