import path from "node:path";
import type { FastifyInstance } from "fastify";
import type { AppConfig } from "../config.js";
import { sanitizeStAssetPath } from "../tavern/dom-extractor.js";
import type { TavernBridgeLike, TavernSwipeDirection } from "../tavern/types.js";

const MAX_TAVERN_ASSET_BYTES = 20 * 1024 * 1024; // 20 MB cap on proxied ST assets
const TAVERN_ASSET_FETCH_TIMEOUT_MS = 15_000;

const DANGEROUS_ASSET_MIMES = new Set([
  "text/html",
  "application/xhtml+xml",
  "image/svg+xml",
  "text/xml",
  "application/xml",
  "application/javascript",
  "text/javascript",
]);

const DANGEROUS_ASSET_EXTS = new Set([
  ".html",
  ".htm",
  ".xhtml",
  ".shtml",
  ".svg",
  ".svgz",
  ".xml",
  ".xsl",
  ".swf",
]);

function inferMimeType(assetPath: string): string {
  const clean = assetPath.split("?")[0].toLowerCase();
  const ext = path.extname(clean);
  switch (ext) {
    case ".png":
      return "image/png";
    case ".jpg":
    case ".jpeg":
      return "image/jpeg";
    case ".webp":
      return "image/webp";
    case ".gif":
      return "image/gif";
    case ".svg":
      return "image/svg+xml";
    case ".css":
      return "text/css; charset=utf-8";
    case ".js":
    case ".mjs":
      return "application/javascript; charset=utf-8";
    case ".woff2":
      return "font/woff2";
    case ".woff":
      return "font/woff";
    case ".mp3":
      return "audio/mpeg";
    case ".ogg":
      return "audio/ogg";
    default:
      return "application/octet-stream";
  }
}

const LONG_CACHE_STATIC_PREFIXES = [
  "/scripts/",
  "/css/",
  "/assets/",
  "/img/",
  "/characters/",
  "/user/",
  "/backgrounds/",
  "/User Avatars/",
  "/User%20Avatars/",
  "/default-expressions/",
  "/uploads/",
];

function sanitizeKnownHashes(raw: unknown): Record<string, string> | undefined {
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) {
    return undefined;
  }
  const out: Record<string, string> = {};
  let count = 0;
  for (const [key, val] of Object.entries(raw as Record<string, unknown>)) {
    if (count >= 300) break;
    if (!/^\d+$/.test(key)) continue;
    if (typeof val !== "string") continue;
    const cleanVal = val.trim();
    if (!cleanVal || cleanVal.length > 64) continue;
    out[key] = cleanVal;
    count++;
  }
  return count > 0 ? out : undefined;
}

function resolveAssetCacheSeconds(safePath: string): number {
  const pathname = safePath.split("?")[0];
  if (pathname === "/thumbnail") {
    return 1800;
  }
  if (LONG_CACHE_STATIC_PREFIXES.some((prefix) => pathname.startsWith(prefix))) {
    return 604800;
  }
  return 3600;
}

/**
 * Strictly parses a non-negative integer from path/query/body.
 * Rejects trailing junk (e.g. "5?characterId=2" or "12abc"), floats, negatives, and non-numeric types.
 */
function parseStrictNonNegativeInt(raw: unknown): number | null {
  if (typeof raw === "number") {
    return Number.isSafeInteger(raw) && raw >= 0 ? raw : null;
  }
  if (typeof raw === "string") {
    const trimmed = raw.trim();
    if (!/^\d+$/.test(trimmed)) return null;
    const parsed = Number(trimmed);
    return Number.isSafeInteger(parsed) && parsed >= 0 ? parsed : null;
  }
  return null;
}

function parseOptionalStrictCharacterId(
  raw: unknown
): { ok: true; value: number | undefined } | { ok: false } {
  if (raw === undefined || raw === null || raw === "") {
    return { ok: true, value: undefined };
  }
  const parsed = parseStrictNonNegativeInt(raw);
  if (parsed === null) {
    return { ok: false };
  }
  return { ok: true, value: parsed };
}

function encodeAttachmentDisposition(safePath: string): string {
  const pathname = safePath.split("?")[0] || "";
  const base = path.basename(pathname).replace(/[\r\n"\\]/g, "_") || "asset.bin";
  return `attachment; filename*=UTF-8''${encodeURIComponent(base)}`;
}

async function readResponseWithLimit(
  upstream: Response,
  maxBytes: number
): Promise<{ ok: true; buffer: Buffer } | { ok: false }> {
  const declaredLen = upstream.headers.get("content-length");
  if (declaredLen && /^\d+$/.test(declaredLen.trim())) {
    const num = Number(declaredLen.trim());
    if (Number.isFinite(num) && num > maxBytes) {
      try {
        await upstream.body?.cancel();
      } catch {
        // ignore
      }
      return { ok: false };
    }
  }

  if (!upstream.body) {
    const buf = Buffer.from(await upstream.arrayBuffer());
    return buf.byteLength <= maxBytes ? { ok: true, buffer: buf } : { ok: false };
  }

  const reader = upstream.body.getReader();
  const chunks: Buffer[] = [];
  let total = 0;
  try {
    while (true) {
      const { done, value } = await reader.read();
      if (done) break;
      if (!value) continue;
      total += value.byteLength;
      if (total > maxBytes) {
        await reader.cancel().catch(() => {});
        return { ok: false };
      }
      chunks.push(Buffer.from(value.buffer, value.byteOffset, value.byteLength));
    }
  } finally {
    reader.releaseLock();
  }
  return { ok: true, buffer: Buffer.concat(chunks, total) };
}

export function registerTavernRoutes(
  app: FastifyInstance,
  config: AppConfig,
  bridge: TavernBridgeLike
): void {
  app.get("/api/tavern/status", async () => {
    return bridge.getStatus();
  });

  app.post<{ Body: { handle?: unknown; password?: unknown } }>(
    "/api/tavern/login",
    async (req, reply) => {
      if (typeof req.body?.handle !== "string" || !req.body.handle.trim()) {
        return reply.code(400).send({ error: "handle must be a non-empty string" });
      }
      if (req.body.password !== undefined && typeof req.body.password !== "string") {
        return reply.code(400).send({ error: "password must be a string" });
      }
      return bridge.login(req.body.handle.trim(), req.body.password ?? "");
    }
  );

  app.post("/api/tavern/reload", async () => {
    return bridge.reload();
  });

  app.get("/api/tavern/characters", async () => {
    return bridge.listCharacters();
  });

  app.get<{ Params: { id: string } }>("/api/tavern/characters/:id/chats", async (req, reply) => {
    const id = parseStrictNonNegativeInt(req.params.id);
    if (id === null) {
      return reply.code(400).send({ error: "Invalid character id" });
    }
    return bridge.listCharacterChats(id);
  });

  app.post<{
    Body: {
      characterId?: unknown;
      chatFile?: unknown;
      createNew?: unknown;
      knownChatFile?: unknown;
      knownHashes?: Record<string, unknown>;
    };
  }>("/api/tavern/select", async (req, reply) => {
    const characterId = parseStrictNonNegativeInt(req.body?.characterId);
    if (characterId === null) {
      return reply.code(400).send({ error: "characterId must be a non-negative integer" });
    }
    if (req.body?.chatFile !== undefined && typeof req.body.chatFile !== "string") {
      return reply.code(400).send({ error: "chatFile must be a string" });
    }
    const knownChatFile =
      typeof req.body?.knownChatFile === "string" && req.body.knownChatFile.trim()
        ? req.body.knownChatFile.trim().slice(0, 300)
        : undefined;
    const knownHashes = sanitizeKnownHashes(req.body?.knownHashes);
    return bridge.selectCharacter({
      characterId,
      chatFile: req.body?.chatFile,
      createNew: Boolean(req.body?.createNew),
      knownChatFile,
      knownHashes,
    });
  });

  app.get<{ Querystring: { characterId?: string; limit?: string; before?: string } }>(
    "/api/tavern/current",
    async (req, reply) => {
      const parsedChar = parseOptionalStrictCharacterId(req.query?.characterId);
      if (!parsedChar.ok) {
        return reply.code(400).send({ error: "Invalid characterId" });
      }

      let limit: number | undefined;
      if (req.query?.limit !== undefined && req.query.limit !== "") {
        const parsedLimit = parseStrictNonNegativeInt(req.query.limit);
        if (parsedLimit === null || parsedLimit <= 0) {
          return reply.code(400).send({ error: "Invalid limit" });
        }
        limit = Math.min(200, parsedLimit);
      }

      let beforeMesId: number | undefined;
      if (req.query?.before !== undefined && req.query.before !== "") {
        const parsedBefore = parseStrictNonNegativeInt(req.query.before);
        if (parsedBefore === null) {
          return reply.code(400).send({ error: "Invalid before parameter" });
        }
        beforeMesId = parsedBefore;
      }

      const characterId = parsedChar.value;
      return bridge.getCurrentState(
        characterId !== undefined || limit !== undefined || beforeMesId !== undefined
          ? { characterId, limit, beforeMesId }
          : undefined
      );
    }
  );

  app.post<{ Body: { text?: unknown; characterId?: unknown } }>(
    "/api/tavern/send",
    async (req, reply) => {
      if (typeof req.body?.text !== "string" || !req.body.text.trim()) {
        return reply.code(400).send({ error: "text must be a non-empty string" });
      }
      const parsedChar = parseOptionalStrictCharacterId(req.body?.characterId);
      if (!parsedChar.ok) {
        return reply.code(400).send({ error: "Invalid characterId" });
      }
      const res = await bridge.sendMessage(req.body.text, parsedChar.value);
      return reply.code(202).send(res);
    }
  );

  app.post<{ Body?: { characterId?: unknown } }>("/api/tavern/stop", async (req, reply) => {
    const parsedChar = parseOptionalStrictCharacterId(req.body?.characterId);
    if (!parsedChar.ok) {
      return reply.code(400).send({ error: "Invalid characterId" });
    }
    return bridge.stopGeneration(parsedChar.value);
  });

  app.post<{ Body?: { characterId?: unknown } }>("/api/tavern/regenerate", async (req, reply) => {
    const parsedChar = parseOptionalStrictCharacterId(req.body?.characterId);
    if (!parsedChar.ok) {
      return reply.code(400).send({ error: "Invalid characterId" });
    }
    const res = await bridge.regenerate(parsedChar.value);
    return reply.code(202).send(res);
  });

  app.post<{ Body?: { characterId?: unknown } }>("/api/tavern/continue", async (req, reply) => {
    const parsedChar = parseOptionalStrictCharacterId(req.body?.characterId);
    if (!parsedChar.ok) {
      return reply.code(400).send({ error: "Invalid characterId" });
    }
    const res = await bridge.continueGeneration(parsedChar.value);
    return reply.code(202).send(res);
  });

  app.post<{ Body?: { characterId?: unknown } }>("/api/tavern/clear-error", async (req, reply) => {
    const parsedChar = parseOptionalStrictCharacterId(req.body?.characterId);
    if (!parsedChar.ok) {
      return reply.code(400).send({ error: "Invalid characterId" });
    }
    return bridge.clearGenerationError(parsedChar.value);
  });

  app.post<{
    Body: { mesId?: unknown; direction?: unknown; characterId?: unknown };
  }>("/api/tavern/swipe", async (req, reply) => {
    const mesId = parseStrictNonNegativeInt(req.body?.mesId);
    const direction = req.body?.direction;
    if (mesId === null) {
      return reply.code(400).send({ error: "mesId must be a non-negative integer" });
    }
    if (direction !== "left" && direction !== "right" && direction !== "new") {
      return reply.code(400).send({ error: "direction must be left, right, or new" });
    }
    const parsedChar = parseOptionalStrictCharacterId(req.body?.characterId);
    if (!parsedChar.ok) {
      return reply.code(400).send({ error: "Invalid characterId" });
    }
    return bridge.swipe(mesId, direction as TavernSwipeDirection, parsedChar.value);
  });

  app.patch<{
    Params: { mesId: string };
    Body: { text?: unknown; characterId?: unknown };
  }>("/api/tavern/messages/:mesId", async (req, reply) => {
    const mesId = parseStrictNonNegativeInt(req.params.mesId);
    if (mesId === null) {
      return reply.code(400).send({ error: "Invalid mesId" });
    }
    if (typeof req.body?.text !== "string") {
      return reply.code(400).send({ error: "text must be a string" });
    }
    const parsedChar = parseOptionalStrictCharacterId(req.body?.characterId);
    if (!parsedChar.ok) {
      return reply.code(400).send({ error: "Invalid characterId" });
    }
    return bridge.editMessage(mesId, req.body.text, parsedChar.value);
  });

  app.delete<{
    Params: { mesId: string };
    Querystring: { characterId?: string };
    Body?: { characterId?: unknown };
  }>("/api/tavern/messages/:mesId", async (req, reply) => {
    const mesId = parseStrictNonNegativeInt(req.params.mesId);
    if (mesId === null) {
      return reply.code(400).send({ error: "Invalid mesId" });
    }
    const rawCharId =
      req.query?.characterId !== undefined ? req.query.characterId : req.body?.characterId;
    const parsedChar = parseOptionalStrictCharacterId(rawCharId);
    if (!parsedChar.ok) {
      return reply.code(400).send({ error: "Invalid characterId" });
    }
    return bridge.deleteMessage(mesId, parsedChar.value);
  });

  app.post<{ Body: { command?: unknown; characterId?: unknown } }>(
    "/api/tavern/slash",
    async (req, reply) => {
      if (typeof req.body?.command !== "string" || !req.body.command.trim()) {
        return reply.code(400).send({ error: "command must be a non-empty string" });
      }
      const parsedChar = parseOptionalStrictCharacterId(req.body?.characterId);
      if (!parsedChar.ok) {
        return reply.code(400).send({ error: "Invalid characterId" });
      }
      return bridge.runSlash(req.body.command, parsedChar.value);
    }
  );

  app.get<{ Querystring: { path?: string } }>("/api/tavern/asset", async (req, reply) => {
    if (!config.tavernEnabled) {
      return reply.code(503).send({ error: "Tavern bridge is disabled" });
    }
    const rawPath = req.query?.path;
    if (typeof rawPath !== "string" || !rawPath.trim()) {
      return reply.code(400).send({ error: "path query parameter is required" });
    }
    const safePath = sanitizeStAssetPath(rawPath);
    if (!safePath) {
      return reply.code(403).send({ error: "Disallowed asset path" });
    }

    const cookieHeader = await bridge.getAssetCookieHeader();
    const targetUrl = `${config.stUrl}${safePath}`;
    const headers: Record<string, string> = {};
    if (cookieHeader) {
      headers.Cookie = cookieHeader;
    }

    let upstream: Response;
    try {
      upstream = await fetch(targetUrl, {
        method: "GET",
        headers,
        redirect: "manual",
        signal: AbortSignal.timeout(TAVERN_ASSET_FETCH_TIMEOUT_MS),
      });
    } catch (err) {
      const name = err instanceof Error ? err.name : "";
      if (name === "TimeoutError" || name === "AbortError") {
        return reply.code(504).send({ error: "Upstream asset request timed out" });
      }
      return reply.code(502).send({ error: "Upstream asset request failed" });
    }

    if (upstream.status >= 300 && upstream.status < 400) {
      try {
        await upstream.body?.cancel();
      } catch {
        // ignore
      }
      reply.header("x-relay-upstream-error", "tavern-auth");
      return reply.code(401).send({ error: "Tavern session requires login" });
    }

    if (!upstream.ok) {
      try {
        await upstream.body?.cancel();
      } catch {
        // ignore
      }
      return reply.code(upstream.status).send({ error: `Upstream asset error (${upstream.status})` });
    }

    const bodyResult = await readResponseWithLimit(upstream, MAX_TAVERN_ASSET_BYTES);
    if (!bodyResult.ok) {
      return reply.code(413).send({ error: "Upstream asset exceeds maximum allowed size" });
    }

    const cleanPath = safePath.split("?")[0].toLowerCase();
    const ext = path.extname(cleanPath);
    let contentType = upstream.headers.get("content-type") || inferMimeType(safePath);
    if (cleanPath.endsWith(".js") || cleanPath.endsWith(".mjs")) {
      contentType = "application/javascript; charset=utf-8";
    } else if (cleanPath.endsWith(".css")) {
      contentType = "text/css; charset=utf-8";
    }
    const baseMime = contentType.split(";")[0]!.trim().toLowerCase();
    const isDangerous =
      DANGEROUS_ASSET_MIMES.has(baseMime) || DANGEROUS_ASSET_EXTS.has(ext);

    const cacheSeconds = resolveAssetCacheSeconds(safePath);
    reply.header("X-Content-Type-Options", "nosniff");
    reply.header("Content-Security-Policy", "default-src 'none'; sandbox");
    if (isDangerous) {
      reply.header("Content-Disposition", encodeAttachmentDisposition(safePath));
    }
    reply.header("Content-Type", contentType);
    reply.header("Cache-Control", `private, max-age=${cacheSeconds}`);
    return reply.send(bodyResult.buffer);
  });
}
