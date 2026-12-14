import crypto from "node:crypto";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import type { FastifyInstance, FastifyReply, FastifyRequest } from "fastify";
import type { TgBridgeLike, TgSharedMediaFilter } from "../tg/types.js";

function parseChatId(raw: string): number {
  const n = Number.parseInt(raw, 10);
  if (!Number.isFinite(n) || n === 0) {
    const err = new Error("Invalid chatId") as Error & { statusCode: number };
    err.statusCode = 400;
    throw err;
  }
  return n;
}

function parseMsgId(raw: string): number {
  const n = Number.parseInt(raw, 10);
  if (!Number.isFinite(n) || n <= 0) {
    const err = new Error("Invalid msgId") as Error & { statusCode: number };
    err.statusCode = 400;
    throw err;
  }
  return n;
}

const VALID_FILTERS = new Set<TgSharedMediaFilter>([
  "videos",
  "photos",
  "files",
  "urls",
  "music",
  "voice",
]);

function encodeContentDispositionFilename(name: string): string {
  const clean = name.replace(/[\r\n"]/g, "_") || "video.mp4";
  return `inline; filename*=UTF-8''${encodeURIComponent(clean)}`;
}

async function handleByteRangeStream(
  bridge: TgBridgeLike,
  req: FastifyRequest<{ Params: { chatId: string; msgId: string } }>,
  reply: FastifyReply,
  isHead = false
) {
  const chatId = parseChatId(req.params.chatId);
  const msgId = parseMsgId(req.params.msgId);

  if (isHead) {
    const desc = await bridge.getStreamDescriptor(chatId, msgId);
    reply
      .code(200)
      .header("Accept-Ranges", "bytes")
      .header("Content-Type", desc.mimeType)
      .header("Content-Length", desc.fileSize)
      .header("Content-Disposition", encodeContentDispositionFilename(desc.fileName))
      .header("Cache-Control", "private, max-age=3600");
    return reply.send();
  }

  const abort = new AbortController();
  const onClose = () => abort.abort();
  req.raw.on("close", onClose);

  try {
    const rangeHeader =
      typeof req.headers.range === "string" ? req.headers.range : undefined;
    const handle = await bridge.openRangeStream(
      chatId,
      msgId,
      rangeHeader,
      abort.signal
    );

    const chunkLen = handle.end - handle.start + 1;
    const isPartial = Boolean(rangeHeader);

    reply
      .code(isPartial ? 206 : 200)
      .header("Accept-Ranges", "bytes")
      .header("Content-Type", handle.mimeType)
      .header("Content-Length", chunkLen)
      .header("Content-Disposition", encodeContentDispositionFilename(handle.fileName))
      .header("Cache-Control", "private, no-transform");

    if (isPartial) {
      reply.header(
        "Content-Range",
        `bytes ${handle.start}-${handle.end}/${handle.totalSize}`
      );
    }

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

export function registerTgRoutes(
  app: FastifyInstance,
  bridge: TgBridgeLike
): void {
  app.get("/api/tg/status", async () => ({
    status: bridge.getStatus(),
  }));

  app.post<{ Body: { apiId?: number | string; apiHash?: string } }>(
    "/api/tg/auth/credentials",
    async (req) => {
      const rawId = req.body?.apiId;
      const parsedId =
        typeof rawId === "number"
          ? rawId
          : typeof rawId === "string" && rawId.trim()
            ? Number.parseInt(rawId.trim(), 10)
            : undefined;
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
    const offsetId = req.query.offsetId ? Number.parseInt(req.query.offsetId, 10) : undefined;
    const limit = req.query.limit ? Number.parseInt(req.query.limit, 10) : undefined;
    const topicId = req.query.topicId ? Number.parseInt(req.query.topicId, 10) : undefined;
    const rawFilter = req.query.filter as TgSharedMediaFilter | undefined;
    const filter = rawFilter && VALID_FILTERS.has(rawFilter) ? rawFilter : undefined;

    return bridge.getHistory(chatId, {
      offsetId: Number.isFinite(offsetId) ? offsetId : undefined,
      limit: Number.isFinite(limit) ? limit : undefined,
      topicId: Number.isFinite(topicId) ? topicId : undefined,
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
    const offsetId = req.query.offsetId ? Number.parseInt(req.query.offsetId, 10) : undefined;
    const limit = req.query.limit ? Number.parseInt(req.query.limit, 10) : undefined;
    return bridge.getDiscussion(chatId, msgId, {
      offsetId: Number.isFinite(offsetId) ? offsetId : undefined,
      limit: Number.isFinite(limit) ? limit : undefined,
    });
  });

  app.post<{
    Params: { chatId: string };
    Body: { text?: string; replyToMsgId?: number; topicId?: number };
  }>("/api/tg/chats/:chatId/messages", async (req) => {
    const chatId = parseChatId(req.params.chatId);
    const message = await bridge.sendMessage(chatId, {
      text: String(req.body?.text || ""),
      replyToMsgId: req.body?.replyToMsgId,
      topicId: req.body?.topicId,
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
    const data = await req.file({
      limits: {
        fileSize: 250 * 1024 * 1024,
      },
    });
    if (!data) {
      return reply.code(400).send({ error: "未收到上传文件" });
    }

    const tmpPath = path.join(
      os.tmpdir(),
      `relay-tg-up-${crypto.randomUUID()}-${path.basename(data.filename || "upload.bin")}`
    );
    await fs.promises.writeFile(tmpPath, data.file);
    try {
      const replyToMsgId = req.query.replyToMsgId
        ? Number.parseInt(req.query.replyToMsgId, 10)
        : undefined;
      const topicId = req.query.topicId
        ? Number.parseInt(req.query.topicId, 10)
        : undefined;
      const message = await bridge.sendUploadedMedia(chatId, {
        diskPath: tmpPath,
        fileName: data.filename || "upload.bin",
        mimeType: data.mimetype || "application/octet-stream",
        caption: req.query.caption,
        replyToMsgId: Number.isFinite(replyToMsgId) ? replyToMsgId : undefined,
        topicId: Number.isFinite(topicId) ? topicId : undefined,
        asDocument: req.query.asDocument === "1" || req.query.asDocument === "true",
      });
      return { message };
    } finally {
      fs.rmSync(tmpPath, { force: true });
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
      ? req.body.messageIds.filter((n): n is number => typeof n === "number" && n > 0)
      : [];
    await bridge.deleteMessages(chatId, ids, req.body?.revoke ?? true);
    return { ok: true };
  });

  app.post<{
    Params: { chatId: string };
    Body: { toChatId?: number; messageIds?: number[]; topicId?: number };
  }>("/api/tg/chats/:chatId/messages/forward", async (req) => {
    const fromChatId = parseChatId(req.params.chatId);
    const toChatId = Number(req.body?.toChatId);
    if (!Number.isFinite(toChatId) || toChatId === 0) {
      const err = new Error("Invalid target chatId") as Error & { statusCode: number };
      err.statusCode = 400;
      throw err;
    }
    const ids = Array.isArray(req.body?.messageIds)
      ? req.body.messageIds.filter((n): n is number => typeof n === "number" && n > 0)
      : [];
    const messages = await bridge.forwardMessages(
      fromChatId,
      toChatId,
      ids,
      req.body?.topicId
    );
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
    await bridge.markRead(chatId, req.body?.maxId);
    return { ok: true };
  });

  // MARK: - Media, Avatars & High-Throughput Video Streams

  app.get<{ Params: { peerId: string } }>("/api/tg/avatar/:peerId", async (req, reply) => {
    const peerId = parseChatId(req.params.peerId);
    const asset = await bridge.getAvatar(peerId);
    if (!asset) {
      return reply.code(404).send({ error: "Avatar not found" });
    }
    return reply
      .header("Content-Type", asset.mimeType)
      .header("Cache-Control", "private, max-age=86400")
      .send(asset.bytes);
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
    if (asset.fileName) {
      reply.header("Content-Disposition", encodeContentDispositionFilename(asset.fileName));
    }
    return reply
      .header("Content-Type", asset.mimeType)
      .header("Cache-Control", "private, max-age=86400")
      .send(asset.bytes);
  });

  app.post<{ Params: { chatId: string; msgId: string } }>(
    "/api/tg/prewarm/:chatId/:msgId",
    async (req) => {
      const chatId = parseChatId(req.params.chatId);
      const msgId = parseMsgId(req.params.msgId);
      void bridge.prewarmVideo(chatId, msgId).catch(() => {
        // non-fatal background prewarm
      });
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
    const startSec = req.query.start ? Number.parseFloat(req.query.start) : 0;

    const abort = new AbortController();
    const onClose = () => abort.abort();
    req.raw.on("close", onClose);

    try {
      const { mimeType, stream } = await bridge.openRemuxStream(
        chatId,
        msgId,
        Number.isFinite(startSec) && startSec > 0 ? startSec : 0,
        abort.signal
      );
      stream.on("close", () => {
        req.raw.off("close", onClose);
      });
      return reply
        .code(200)
        .header("Content-Type", mimeType)
        .header("Cache-Control", "private, no-store")
        .send(stream);
    } catch (err) {
      req.raw.off("close", onClose);
      throw err;
    }
  });
}
