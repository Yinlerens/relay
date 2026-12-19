import crypto from "node:crypto";
import { once } from "node:events";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { PassThrough, type Readable } from "node:stream";
import { pipeline } from "node:stream/promises";
import type { FastifyInstance, FastifyReply, FastifyRequest } from "fastify";
import { signScopedToken } from "../auth.js";
import { parseHttpByteRange } from "../tg/sparse-cache.js";
import type { TgBridgeLike, TgSharedMediaFilter } from "../tg/types.js";

const TG_MEDIA_TICKET_TTL_SEC = 14400; // 4 hours
const PREWARM_MAX_CONCURRENT = 3;
const PREWARM_RATE_WINDOW_MS = 10_000;
const PREWARM_MAX_PER_WINDOW = 10;

const SAFE_INLINE_MIMES = new Set([
  "image/jpeg",
  "image/jpg",
  "image/png",
  "image/webp",
  "image/gif",
  "image/avif",
  "image/heic",
  "image/heif",
  "video/mp4",
  "video/quicktime",
  "video/webm",
  "audio/mpeg",
  "audio/mp4",
  "audio/ogg",
  "audio/wav",
  "audio/aac",
  "audio/flac",
  "audio/webm",
]);

const DANGEROUS_ACTIVE_MIMES = new Set([
  "text/html",
  "application/xhtml+xml",
  "image/svg+xml",
  "text/javascript",
  "application/javascript",
  "text/xml",
  "application/xml",
]);

const UNSAFE_INLINE_EXTENSIONS = new Set([
  ".html",
  ".htm",
  ".xhtml",
  ".shtml",
  ".svg",
  ".svgz",
  ".js",
  ".mjs",
  ".cjs",
  ".xml",
  ".xsl",
  ".swf",
]);

function makeHttpError(statusCode: number, message: string): Error & { statusCode: number } {
  const err = new Error(message) as Error & { statusCode: number };
  err.statusCode = statusCode;
  return err;
}

function parseChatId(raw: unknown): number {
  if (typeof raw === "number") {
    if (Number.isSafeInteger(raw) && raw !== 0) return raw;
    throw makeHttpError(400, "Invalid chatId");
  }
  if (typeof raw === "string") {
    const trimmed = raw.trim();
    if (/^-?\d+$/.test(trimmed)) {
      const n = Number(trimmed);
      if (Number.isSafeInteger(n) && n !== 0) return n;
    }
  }
  throw makeHttpError(400, "Invalid chatId");
}

function parseMsgId(raw: unknown): number {
  if (typeof raw === "number") {
    if (Number.isSafeInteger(raw) && raw > 0) return raw;
    throw makeHttpError(400, "Invalid msgId");
  }
  if (typeof raw === "string") {
    const trimmed = raw.trim();
    if (/^\d+$/.test(trimmed)) {
      const n = Number(trimmed);
      if (Number.isSafeInteger(n) && n > 0) return n;
    }
  }
  throw makeHttpError(400, "Invalid msgId");
}

function parseOptionalStrictInt(
  raw: unknown,
  fieldName: string,
  minValue: number
): number | undefined {
  if (raw === undefined || raw === null || raw === "") return undefined;
  if (typeof raw === "number") {
    if (Number.isSafeInteger(raw) && raw >= minValue) return raw;
    throw makeHttpError(400, `Invalid ${fieldName}`);
  }
  if (typeof raw === "string") {
    const trimmed = raw.trim();
    if (/^\d+$/.test(trimmed)) {
      const n = Number(trimmed);
      if (Number.isSafeInteger(n) && n >= minValue) return n;
    }
  }
  throw makeHttpError(400, `Invalid ${fieldName}`);
}

const VALID_FILTERS = new Set<TgSharedMediaFilter>([
  "videos",
  "photos",
  "files",
  "urls",
  "music",
  "voice",
]);

function encodeContentDisposition(disposition: "inline" | "attachment", name: string): string {
  const clean = name.replace(/[\r\n"\\]/g, "_") || "media.bin";
  return `${disposition}; filename*=UTF-8''${encodeURIComponent(clean)}`;
}

function isSafeInlineMedia(mimeType: string, fileName?: string): boolean {
  const baseMime = (mimeType || "").split(";")[0]!.trim().toLowerCase();
  const ext = fileName ? path.extname(fileName).toLowerCase() : "";
  if (UNSAFE_INLINE_EXTENSIONS.has(ext)) {
    return false;
  }
  return SAFE_INLINE_MIMES.has(baseMime);
}

function applySafeMediaHeaders(
  reply: FastifyReply,
  mimeType: string,
  fileName?: string,
  opts?: { alwaysDisposition?: boolean; defaultFileName?: string }
): void {
  const baseMime = (mimeType || "application/octet-stream").split(";")[0]!.trim().toLowerCase();
  const safeInline = isSafeInlineMedia(baseMime, fileName);
  const ext = fileName ? path.extname(fileName).toLowerCase() : "";
  const isDangerousActive =
    DANGEROUS_ACTIVE_MIMES.has(baseMime) || UNSAFE_INLINE_EXTENSIONS.has(ext);

  reply.header("X-Content-Type-Options", "nosniff");
  reply.header("Content-Security-Policy", "default-src 'none'; sandbox");

  if (safeInline) {
    reply.header("Content-Type", mimeType || "application/octet-stream");
    if (fileName || opts?.alwaysDisposition) {
      reply.header(
        "Content-Disposition",
        encodeContentDisposition("inline", fileName || opts?.defaultFileName || "media.bin")
      );
    }
  } else {
    reply.header(
      "Content-Type",
      isDangerousActive ? "application/octet-stream" : mimeType || "application/octet-stream"
    );
    reply.header(
      "Content-Disposition",
      encodeContentDisposition("attachment", fileName || opts?.defaultFileName || "download.bin")
    );
  }
}

interface FirstChunkHandoff {
  firstChunk: Buffer;
  handOffErrorListener: (target: (err: Error) => void) => Error | null;
}

async function waitForFirstChunk(
  stream: Readable,
  signal: AbortSignal
): Promise<FirstChunkHandoff | null> {
  if (signal.aborted) {
    stream.destroy();
    return null;
  }

  return await new Promise<FirstChunkHandoff | null>((resolve, reject) => {
    let settled = false;
    let windowError: Error | null = null;
    const onWindowError = (err: Error) => {
      windowError = err;
    };

    const cleanup = () => {
      stream.off("data", onData);
      stream.off("end", onEnd);
      stream.off("error", onError);
      stream.off("close", onClose);
      signal.removeEventListener("abort", onAbort);
    };

    const onData = (chunk: Buffer | string) => {
      const buf = Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk);
      if (buf.length === 0) return;
      if (settled) return;
      settled = true;
      stream.pause();
      // Attach handoff error listener BEFORE removing onError so an immediate nextTick
      // destroy(err) before the caller's await resumes can never crash Node with unhandled 'error'.
      stream.on("error", onWindowError);
      cleanup();
      resolve({
        firstChunk: buf,
        handOffErrorListener: (target: (err: Error) => void) => {
          stream.on("error", target);
          stream.off("error", onWindowError);
          return windowError;
        },
      });
    };

    const onEnd = () => {
      if (settled) return;
      settled = true;
      cleanup();
      reject(makeHttpError(502, "视频重封装未产出有效数据流"));
    };

    const onClose = () => {
      if (settled) return;
      settled = true;
      cleanup();
      if (signal.aborted) {
        resolve(null);
      } else {
        reject(makeHttpError(502, "视频重封装进程在输出首字节前异常终止"));
      }
    };

    const onError = (err: Error) => {
      if (settled) return;
      settled = true;
      cleanup();
      const e = err as Error & { statusCode?: number };
      if (!e.statusCode) {
        e.statusCode = 502;
      }
      reject(e);
    };

    const onAbort = () => {
      if (settled) return;
      settled = true;
      cleanup();
      stream.destroy();
      resolve(null);
    };

    signal.addEventListener("abort", onAbort, { once: true });
    stream.on("data", onData);
    stream.on("end", onEnd);
    stream.on("error", onError);
    stream.on("close", onClose);
  });
}

async function handleByteRangeStream(
  bridge: TgBridgeLike,
  req: FastifyRequest<{ Params: { chatId: string; msgId: string } }>,
  reply: FastifyReply,
  isHead = false
) {
  const chatId = parseChatId(req.params.chatId);
  const msgId = parseMsgId(req.params.msgId);
  const rangeHeader = typeof req.headers.range === "string" ? req.headers.range : undefined;

  if (isHead) {
    const desc = await bridge.getStreamDescriptor(chatId, msgId);
    const parsed = parseHttpByteRange(rangeHeader, desc.fileSize);
    if (parsed.kind === "unsatisfiable") {
      reply.header("Content-Range", `bytes */${desc.fileSize}`);
      return reply.code(416).send({ error: "Range Not Satisfiable" });
    }
    const chunkLen = parsed.end - parsed.start + 1;
    const etagKey = desc.cacheKey || `${chatId}_${msgId}`;
    reply
      .code(parsed.isPartial ? 206 : 200)
      .header("Accept-Ranges", "bytes")
      .header("ETag", `W/"tg-${etagKey}-${desc.fileSize}"`)
      .header("Content-Length", chunkLen)
      .header("Cache-Control", "private, max-age=3600");
    if (parsed.isPartial) {
      reply.header("Content-Range", `bytes ${parsed.start}-${parsed.end}/${desc.fileSize}`);
    }
    applySafeMediaHeaders(reply, desc.mimeType, desc.fileName, {
      alwaysDisposition: true,
      defaultFileName: "video.mp4",
    });
    return reply.send();
  }

  const abort = new AbortController();
  const onClose = () => abort.abort();
  req.raw.on("close", onClose);

  try {
    const handle = await bridge.openRangeStream(chatId, msgId, rangeHeader, abort.signal);

    const chunkLen = handle.end - handle.start + 1;
    const isPartial = handle.isPartial;
    const etagKey = handle.cacheKey || `${chatId}_${msgId}`;

    reply
      .code(isPartial ? 206 : 200)
      .header("Accept-Ranges", "bytes")
      .header("ETag", `W/"tg-${etagKey}-${handle.totalSize}"`)
      .header("Content-Length", chunkLen)
      .header("Cache-Control", "private, no-transform");

    if (isPartial) {
      reply.header(
        "Content-Range",
        `bytes ${handle.start}-${handle.end}/${handle.totalSize}`
      );
    }
    applySafeMediaHeaders(reply, handle.mimeType, handle.fileName, {
      alwaysDisposition: true,
      defaultFileName: "video.mp4",
    });

    handle.stream.on("close", () => {
      req.raw.off("close", onClose);
    });
    return reply.send(handle.stream);
  } catch (err) {
    req.raw.off("close", onClose);
    const e = err as Error & { statusCode?: number; totalSize?: number };
    if (e.statusCode === 416 && typeof e.totalSize === "number") {
      reply.header("Content-Range", `bytes */${e.totalSize}`);
      return reply.code(416).send({ error: "Range Not Satisfiable" });
    }
    throw err;
  }
}

export interface TgRoutesOptions {
  maxUploadBytes?: number;
}

export function registerTgRoutes(
  app: FastifyInstance,
  bridge: TgBridgeLike,
  internalSecret: string,
  options?: TgRoutesOptions
): void {
  const maxUploadBytes =
    typeof options?.maxUploadBytes === "number" && options.maxUploadBytes > 0
      ? options.maxUploadBytes
      : 250 * 1024 * 1024;
  const prewarmInFlight = new Map<string, Promise<void>>();
  const prewarmTimestamps: number[] = [];

  app.get("/api/tg/status", async () => ({
    status: bridge.getStatus(),
  }));

  app.post<{ Body: { apiId?: number | string; apiHash?: string } }>(
    "/api/tg/auth/credentials",
    async (req) => {
      const rawId = req.body?.apiId;
      const parsedId = parseOptionalStrictInt(rawId, "apiId", 1);
      if (req.body?.apiHash !== undefined && typeof req.body.apiHash !== "string") {
        throw makeHttpError(400, "Invalid apiHash");
      }
      const status = await bridge.configureCredentials(parsedId, req.body?.apiHash);
      return { status };
    }
  );

  app.post("/api/tg/auth/qr", async () => ({
    status: await bridge.startQrLogin(),
  }));

  app.post<{ Body: { phone?: string } }>("/api/tg/auth/phone", async (req) => ({
    status: await bridge.sendPhoneCode(String(req.body?.phone || "")),
  }));

  app.post<{ Body: { code?: string } }>("/api/tg/auth/code", async (req) => ({
    status: await bridge.submitPhoneCode(String(req.body?.code || "")),
  }));

  app.post<{ Body: { password?: string } }>("/api/tg/auth/password", async (req) => ({
    status: await bridge.submitPassword(String(req.body?.password || "")),
  }));

  app.post("/api/tg/auth/logout", async () => ({
    status: await bridge.logout(),
  }));

  app.post("/api/tg/cache/clear", async () => bridge.clearMediaCache());

  // Short-lived per-resource media ticket (replaces embedding main RELAY_TOKEN in stream/remux/media URLs)
  app.post<{ Body: { chatId?: string | number; msgId?: number | string } }>(
    "/api/tg/media-ticket",
    async (req) => {
      const chatId = parseChatId(req.body?.chatId);
      const msgId = parseMsgId(req.body?.msgId);
      const nowMs = Date.now();
      const scope = `tg:media:${chatId}:${msgId}`;
      const sig = signScopedToken(internalSecret, scope, TG_MEDIA_TICKET_TTL_SEC, nowMs);
      const expiresAt = nowMs + TG_MEDIA_TICKET_TTL_SEC * 1000;
      return {
        ok: true,
        sig,
        scope,
        expiresAt,
      };
    }
  );

  app.get<{ Querystring: { archived?: string; refresh?: string } }>(
    "/api/tg/dialogs",
    async (req) =>
      bridge.getDialogs({
        archived: req.query.archived === "1" || req.query.archived === "true",
        refresh: req.query.refresh === "1" || req.query.refresh === "true",
      })
  );

  app.get<{ Querystring: { q?: string } }>("/api/tg/dialogs/search", async (req) => ({
    dialogs: await bridge.searchDialogs(String(req.query.q || "")),
  }));

  app.get<{ Params: { chatId: string } }>(
    "/api/tg/chats/:chatId/topics",
    async (req) => ({
      topics: await bridge.getForumTopics(parseChatId(req.params.chatId)),
    })
  );

  app.get<{
    Params: { chatId: string };
    Querystring: {
      offsetId?: string;
      limit?: string;
      topicId?: string;
      q?: string;
      filter?: string;
    };
  }>("/api/tg/chats/:chatId/messages", async (req) => {
    const chatId = parseChatId(req.params.chatId);
    const offsetId = parseOptionalStrictInt(req.query.offsetId, "offsetId", 0);
    const limit = parseOptionalStrictInt(req.query.limit, "limit", 1);
    const topicId = parseOptionalStrictInt(req.query.topicId, "topicId", 1);
    const rawFilter = req.query.filter as TgSharedMediaFilter | undefined;
    const filter = rawFilter && VALID_FILTERS.has(rawFilter) ? rawFilter : undefined;

    return bridge.getHistory(chatId, {
      offsetId,
      limit,
      topicId,
      query: req.query.q,
      filter,
    });
  });

  app.get<{
    Params: { chatId: string; msgId: string };
    Querystring: { offsetId?: string; limit?: string };
  }>("/api/tg/chats/:chatId/messages/:msgId/discussion", async (req) => {
    const chatId = parseChatId(req.params.chatId);
    const msgId = parseMsgId(req.params.msgId);
    const offsetId = parseOptionalStrictInt(req.query.offsetId, "offsetId", 0);
    const limit = parseOptionalStrictInt(req.query.limit, "limit", 1);
    return bridge.getDiscussion(chatId, msgId, {
      offsetId,
      limit,
    });
  });

  app.post<{
    Params: { chatId: string };
    Body: { text?: string; replyToMsgId?: number; topicId?: number };
  }>("/api/tg/chats/:chatId/messages", async (req) => {
    const chatId = parseChatId(req.params.chatId);
    const replyToMsgId = parseOptionalStrictInt(req.body?.replyToMsgId, "replyToMsgId", 1);
    const topicId = parseOptionalStrictInt(req.body?.topicId, "topicId", 1);
    const message = await bridge.sendMessage(chatId, {
      text: String(req.body?.text || ""),
      replyToMsgId,
      topicId,
    });
    return { message };
  });

  app.post<{
    Params: { chatId: string };
    Querystring: {
      caption?: string;
      replyToMsgId?: string;
      topicId?: string;
      asDocument?: string;
    };
  }>("/api/tg/chats/:chatId/upload", async (req, reply) => {
    const chatId = parseChatId(req.params.chatId);
    const replyToMsgId = parseOptionalStrictInt(req.query.replyToMsgId, "replyToMsgId", 1);
    const topicId = parseOptionalStrictInt(req.query.topicId, "topicId", 1);

    const data = await req.file({
      limits: {
        fileSize: maxUploadBytes,
      },
    });
    if (!data) {
      return reply.code(400).send({ error: "未收到上传文件" });
    }

    // Pure UUID temp filename avoids ENAMETOOLONG / unsafe chars; cleanup guaranteed before 413 and on errors
    const tmpPath = path.join(os.tmpdir(), `relay-tg-up-${crypto.randomUUID()}.tmp`);
    const ws = fs.createWriteStream(tmpPath, { mode: 0o600 });
    let cleaned = false;
    const cleanupTmp = async () => {
      if (cleaned) return;
      cleaned = true;
      if (!ws.closed) {
        ws.destroy();
        await once(ws, "close").catch(() => {});
      }
      await fs.promises
        .rm(tmpPath, { force: true, maxRetries: 5, retryDelay: 25 })
        .catch(() => {});
    };

    try {
      await pipeline(data.file, ws);
      if (data.file.truncated) {
        await cleanupTmp();
        return reply.code(413).send({ error: "上传文件超过 250MB 大小限制" });
      }
      const message = await bridge.sendUploadedMedia(chatId, {
        diskPath: tmpPath,
        fileName: path.basename(data.filename || "upload.bin").slice(0, 200) || "upload.bin",
        mimeType: data.mimetype || "application/octet-stream",
        caption: req.query.caption,
        replyToMsgId,
        topicId,
        asDocument: req.query.asDocument === "1" || req.query.asDocument === "true",
      });
      await cleanupTmp();
      return { message };
    } finally {
      await cleanupTmp();
    }
  });

  app.patch<{
    Params: { chatId: string; msgId: string };
    Body: { text?: string };
  }>("/api/tg/chats/:chatId/messages/:msgId", async (req) => {
    const chatId = parseChatId(req.params.chatId);
    const msgId = parseMsgId(req.params.msgId);
    const message = await bridge.editMessage(
      chatId,
      msgId,
      String(req.body?.text || "")
    );
    return { message };
  });

  app.post<{
    Params: { chatId: string };
    Body: { messageIds?: number[]; revoke?: boolean };
  }>("/api/tg/chats/:chatId/messages/delete", async (req) => {
    const chatId = parseChatId(req.params.chatId);
    const ids = Array.isArray(req.body?.messageIds)
      ? req.body.messageIds.filter(
          (n): n is number => typeof n === "number" && Number.isSafeInteger(n) && n > 0
        )
      : [];
    await bridge.deleteMessages(chatId, ids, req.body?.revoke ?? true);
    return { ok: true };
  });

  app.post<{
    Params: { chatId: string };
    Body: { toChatId?: number | string; messageIds?: number[]; topicId?: number };
  }>("/api/tg/chats/:chatId/messages/forward", async (req) => {
    const fromChatId = parseChatId(req.params.chatId);
    const toChatId = parseChatId(req.body?.toChatId);
    const topicId = parseOptionalStrictInt(req.body?.topicId, "topicId", 1);
    const ids = Array.isArray(req.body?.messageIds)
      ? req.body.messageIds.filter(
          (n): n is number => typeof n === "number" && Number.isSafeInteger(n) && n > 0
        )
      : [];
    const messages = await bridge.forwardMessages(fromChatId, toChatId, ids, topicId);
    return { messages };
  });

  app.post<{
    Params: { chatId: string; msgId: string };
    Body: { callbackDataBase64?: string };
  }>("/api/tg/chats/:chatId/messages/:msgId/callback", async (req) => {
    const chatId = parseChatId(req.params.chatId);
    const msgId = parseMsgId(req.params.msgId);
    return bridge.clickInlineButton(
      chatId,
      msgId,
      String(req.body?.callbackDataBase64 || "")
    );
  });

  app.post<{
    Params: { chatId: string; msgId: string };
    Body: { emoji?: string; chosen?: boolean };
  }>("/api/tg/chats/:chatId/messages/:msgId/reaction", async (req) => {
    const chatId = parseChatId(req.params.chatId);
    const msgId = parseMsgId(req.params.msgId);
    const message = await bridge.toggleReaction(
      chatId,
      msgId,
      String(req.body?.emoji || "👍"),
      Boolean(req.body?.chosen)
    );
    return { message };
  });

  app.post<{
    Params: { chatId: string };
    Body: { maxId?: number };
  }>("/api/tg/chats/:chatId/read", async (req) => {
    const chatId = parseChatId(req.params.chatId);
    const maxId = parseOptionalStrictInt(req.body?.maxId, "maxId", 1);
    await bridge.markRead(chatId, maxId);
    return { ok: true };
  });

  // MARK: - Media, Avatars & High-Throughput Video Streams

  app.get<{ Params: { peerId: string } }>("/api/tg/avatar/:peerId", async (req, reply) => {
    const peerId = parseChatId(req.params.peerId);
    const asset = await bridge.getAvatar(peerId);
    if (!asset) {
      return reply.code(404).send({ error: "Avatar not found" });
    }
    applySafeMediaHeaders(reply, asset.mimeType, asset.fileName);
    return reply.header("Cache-Control", "private, max-age=86400").send(asset.bytes);
  });

  app.get<{
    Params: { chatId: string; msgId: string };
    Querystring: { thumb?: string };
  }>("/api/tg/media/:chatId/:msgId", async (req, reply) => {
    const chatId = parseChatId(req.params.chatId);
    const msgId = parseMsgId(req.params.msgId);
    const asset = await bridge.getSmallMedia(chatId, msgId, {
      thumb: req.query.thumb === "1" || req.query.thumb === "true",
    });
    if (!asset) {
      return reply.code(404).send({ error: "Media not found" });
    }
    applySafeMediaHeaders(reply, asset.mimeType, asset.fileName);
    return reply.header("Cache-Control", "private, max-age=86400").send(asset.bytes);
  });

  app.post<{ Params: { chatId: string; msgId: string } }>(
    "/api/tg/prewarm/:chatId/:msgId",
    async (req, reply) => {
      const chatId = parseChatId(req.params.chatId);
      const msgId = parseMsgId(req.params.msgId);
      const key = `${chatId}:${msgId}`;

      // Deduplicate identical in-flight prewarms cleanly
      if (prewarmInFlight.has(key)) {
        return { ok: true, deduplicated: true };
      }

      const now = Date.now();
      while (prewarmTimestamps.length > 0 && now - prewarmTimestamps[0]! > PREWARM_RATE_WINDOW_MS) {
        prewarmTimestamps.shift();
      }
      if (
        prewarmTimestamps.length >= PREWARM_MAX_PER_WINDOW ||
        prewarmInFlight.size >= PREWARM_MAX_CONCURRENT
      ) {
        return reply.code(429).send({ error: "Prewarm rate or concurrency limit exceeded" });
      }

      prewarmTimestamps.push(now);
      const task = bridge
        .prewarmVideo(chatId, msgId)
        .catch(() => {
          // non-fatal background prewarm
        })
        .finally(() => {
          if (prewarmInFlight.get(key) === task) {
            prewarmInFlight.delete(key);
          }
        });
      prewarmInFlight.set(key, task);
      return { ok: true };
    }
  );

  app.head<{ Params: { chatId: string; msgId: string } }>(
    "/api/tg/stream/:chatId/:msgId",
    async (req, reply) => handleByteRangeStream(bridge, req, reply, true)
  );

  app.get<{ Params: { chatId: string; msgId: string } }>(
    "/api/tg/stream/:chatId/:msgId",
    async (req, reply) => handleByteRangeStream(bridge, req, reply, false)
  );

  app.head<{ Params: { chatId: string; msgId: string } }>(
    "/internal/tg/raw/:chatId/:msgId",
    async (req, reply) => handleByteRangeStream(bridge, req, reply, true)
  );

  app.get<{ Params: { chatId: string; msgId: string } }>(
    "/internal/tg/raw/:chatId/:msgId",
    async (req, reply) => handleByteRangeStream(bridge, req, reply, false)
  );

  app.get<{
    Params: { chatId: string; msgId: string };
    Querystring: { start?: string };
  }>("/api/tg/remux/:chatId/:msgId", async (req, reply) => {
    const chatId = parseChatId(req.params.chatId);
    const msgId = parseMsgId(req.params.msgId);

    let startSec = 0;
    if (req.query.start !== undefined && req.query.start !== "") {
      const trimmed = req.query.start.trim();
      if (!/^\d+(?:\.\d+)?$/.test(trimmed)) {
        return reply.code(400).send({ error: "Invalid start parameter" });
      }
      const parsed = Number(trimmed);
      if (!Number.isFinite(parsed) || parsed < 0) {
        return reply.code(400).send({ error: "Invalid start parameter" });
      }
      startSec = parsed;
    }

    const abort = new AbortController();
    const onClose = () => abort.abort();
    req.raw.on("close", onClose);

    try {
      const { mimeType, stream } = await bridge.openRemuxStream(
        chatId,
        msgId,
        startSec,
        abort.signal
      );

      // Wait for first non-empty output byte BEFORE committing 200 OK so startup errors return 502 cleanly
      const handoff = await waitForFirstChunk(stream, abort.signal);
      if (!handoff) {
        req.raw.off("close", onClose);
        return reply.code(499).send();
      }

      const passThrough = new PassThrough();
      const onUpstreamError = (err: Error) => {
        if (!passThrough.destroyed) {
          passThrough.destroy(err);
        }
      };
      const bufferedErr = handoff.handOffErrorListener(onUpstreamError);
      if (bufferedErr) {
        req.raw.off("close", onClose);
        stream.off("error", onUpstreamError);
        passThrough.destroy();
        if (!stream.destroyed) {
          stream.destroy();
        }
        const e = bufferedErr as Error & { statusCode?: number };
        if (!e.statusCode) {
          e.statusCode = 502;
        }
        throw e;
      }

      if (abort.signal.aborted) {
        req.raw.off("close", onClose);
        stream.off("error", onUpstreamError);
        passThrough.destroy();
        if (!stream.destroyed) {
          stream.destroy();
        }
        return reply.code(499).send();
      }

      const onAbortPassThrough = () => {
        if (!passThrough.destroyed) {
          passThrough.destroy();
        }
        if (!stream.destroyed) {
          stream.destroy();
        }
      };
      abort.signal.addEventListener("abort", onAbortPassThrough, { once: true });

      passThrough.write(handoff.firstChunk);
      if (stream.readableEnded) {
        passThrough.end();
      } else {
        stream.pipe(passThrough);
      }

      passThrough.on("close", () => {
        req.raw.off("close", onClose);
        abort.signal.removeEventListener("abort", onAbortPassThrough);
        stream.off("error", onUpstreamError);
        if (!stream.destroyed) {
          stream.destroy();
        }
      });

      reply
        .code(200)
        .header("Content-Type", mimeType || "video/mp4")
        .header("X-Content-Type-Options", "nosniff")
        .header("Content-Security-Policy", "default-src 'none'; sandbox")
        .header("Cache-Control", "private, no-store");
      return reply.send(passThrough);
    } catch (err) {
      req.raw.off("close", onClose);
      throw err;
    }
  });

  // MARK: - Storyboard Sprite Sheets & Fast Single-Frame Scrub Previews

  app.get<{ Params: { chatId: string; msgId: string } }>(
    "/api/tg/storyboard/:chatId/:msgId",
    async (req, reply) => {
      const chatId = parseChatId(req.params.chatId);
      const msgId = parseMsgId(req.params.msgId);
      const manifest = await bridge.getStoryboardManifest(chatId, msgId);
      if (manifest.status === "generating") {
        return reply
          .code(202)
          .header("Cache-Control", "no-store")
          .send(manifest);
      }
      if (manifest.status === "ready") {
        return reply
          .code(200)
          .header("Cache-Control", "private, max-age=3600")
          .send(manifest);
      }
      return reply
        .code(200)
        .header("Cache-Control", "private, max-age=60")
        .send(manifest);
    }
  );

  app.get<{ Params: { chatId: string; msgId: string } }>(
    "/api/tg/storyboard/:chatId/:msgId/sheet.jpg",
    async (req, reply) => {
      const chatId = parseChatId(req.params.chatId);
      const msgId = parseMsgId(req.params.msgId);
      const asset = await bridge.getStoryboardSheet(chatId, msgId);
      if (!asset) {
        return reply.code(404).send({ error: "Storyboard sheet not ready" });
      }
      applySafeMediaHeaders(reply, asset.mimeType || "image/jpeg", asset.fileName || "storyboard.jpg", {
        alwaysDisposition: true,
        defaultFileName: "storyboard.jpg",
      });
      const etagKey = asset.cacheKey || `${chatId}_${msgId}`;
      return reply
        .header("ETag", `W/"tg-sb-${etagKey}"`)
        .header("Cache-Control", "private, max-age=86400")
        .send(asset.bytes);
    }
  );

  app.get<{
    Params: { chatId: string; msgId: string };
    Querystring: { t?: string };
  }>("/api/tg/frame/:chatId/:msgId", async (req, reply) => {
    const chatId = parseChatId(req.params.chatId);
    const msgId = parseMsgId(req.params.msgId);

    let timeSec = 0;
    if (req.query.t !== undefined && req.query.t !== "") {
      const trimmed = req.query.t.trim();
      if (!/^\d+(?:\.\d+)?$/.test(trimmed)) {
        return reply.code(400).send({ error: "Invalid t parameter" });
      }
      const parsed = Number(trimmed);
      if (!Number.isFinite(parsed) || parsed < 0) {
        return reply.code(400).send({ error: "Invalid t parameter" });
      }
      timeSec = parsed;
    }

    const abort = new AbortController();
    const onClose = () => abort.abort();
    req.raw.on("close", onClose);

    try {
      const asset = await bridge.getVideoFrame(chatId, msgId, timeSec, abort.signal);
      req.raw.off("close", onClose);
      if (abort.signal.aborted) {
        return reply.code(499).send();
      }
      if (!asset) {
        return reply.code(404).send({ error: "Frame unavailable" });
      }
      applySafeMediaHeaders(reply, asset.mimeType || "image/jpeg", asset.fileName || "frame.jpg", {
        alwaysDisposition: true,
        defaultFileName: "frame.jpg",
      });
      return reply
        .header("Cache-Control", "private, max-age=86400")
        .send(asset.bytes);
    } catch (err) {
      req.raw.off("close", onClose);
      throw err;
    }
  });
}
