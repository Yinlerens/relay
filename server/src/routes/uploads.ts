import crypto from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import { Transform } from "node:stream";
import { pipeline } from "node:stream/promises";
import type { FastifyInstance } from "fastify";
import type { AppConfig } from "../config.js";
import type { RelayDatabase } from "../db.js";

const SAFE_RASTER_IMAGE_MIMES = new Set([
  "image/png",
  "image/jpeg",
  "image/jpg",
  "image/webp",
  "image/gif",
  "image/bmp",
  "image/avif",
  "image/heic",
  "image/heif",
]);

const SAFE_INLINE_MIMES = new Set([
  ...SAFE_RASTER_IMAGE_MIMES,
  "application/pdf",
  "text/plain",
  "audio/mpeg",
  "audio/mp4",
  "audio/ogg",
  "audio/wav",
  "audio/webm",
  "audio/aac",
  "audio/flac",
  "video/mp4",
  "video/webm",
  "video/quicktime",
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

function sanitizeFilename(name: string): string {
  const base = path.basename(name || "upload.bin");
  return base.replace(/[^\w.\-()\u4e00-\u9fa5]/g, "_").slice(0, 100) || "upload.bin";
}

function encodeContentDisposition(disposition: "inline" | "attachment", filename: string): string {
  const clean = filename.replace(/[\r\n"\\]/g, "_") || "upload.bin";
  return `${disposition}; filename*=UTF-8''${encodeURIComponent(clean)}`;
}

export function isSafeInlineUpload(mimeType: string, filename: string): boolean {
  const normalizedMime = (mimeType || "").split(";")[0]!.trim().toLowerCase();
  const ext = path.extname(filename || "").toLowerCase();
  if (UNSAFE_INLINE_EXTENSIONS.has(ext)) {
    return false;
  }
  return SAFE_INLINE_MIMES.has(normalizedMime);
}

export function registerUploadRoutes(
  app: FastifyInstance,
  config: AppConfig,
  db: RelayDatabase
): void {
  app.post("/api/uploads", async (req, reply) => {
    const data = await req.file();
    if (!data) {
      return reply.code(400).send({ error: "No file uploaded" });
    }

    const id = crypto.randomUUID();
    const safeName = sanitizeFilename(data.filename);
    const mimeType = (data.mimetype || "application/octet-stream").split(";")[0]!.trim() || "application/octet-stream";
    const diskPath = path.join(config.uploadsDir, `${id}-${safeName}`);

    await fs.promises.mkdir(config.uploadsDir, { recursive: true });

    let sizeBytes = 0;
    const counter = new Transform({
      transform(chunk, _encoding, callback) {
        sizeBytes += Buffer.isBuffer(chunk) ? chunk.byteLength : Buffer.byteLength(String(chunk));
        callback(null, chunk);
      },
    });

    try {
      await pipeline(data.file, counter, fs.createWriteStream(diskPath));
    } catch (err) {
      await fs.promises.rm(diskPath, { force: true }).catch(() => {});
      throw err;
    }

    if (data.file.truncated) {
      await fs.promises.rm(diskPath, { force: true }).catch(() => {});
      return reply.code(413).send({
        error: "File too large (exceeds 25MB upload limit)",
      });
    }

    const record = db.createUpload({
      id,
      filename: safeName,
      mimeType,
      sizeBytes,
      diskPath,
      createdAt: Date.now(),
    });

    return reply.code(201).send({
      id: record.id,
      filename: record.filename,
      mimeType: record.mimeType,
      sizeBytes: record.sizeBytes,
      isImage: SAFE_RASTER_IMAGE_MIMES.has(record.mimeType.toLowerCase()),
    });
  });

  app.get<{ Params: { id: string } }>("/api/uploads/:id", async (req, reply) => {
    const rec = db.getUpload(req.params.id);
    if (!rec || !fs.existsSync(rec.diskPath)) {
      return reply.code(404).send({ error: "Upload not found" });
    }

    const safeInline = isSafeInlineUpload(rec.mimeType, rec.filename);
    reply.header("X-Content-Type-Options", "nosniff");
    reply.header("Content-Security-Policy", "default-src 'none'; sandbox");
    reply.header("Cache-Control", "private, max-age=86400");

    if (safeInline) {
      reply.header("Content-Type", rec.mimeType);
      reply.header("Content-Disposition", encodeContentDisposition("inline", rec.filename));
    } else {
      reply.header("Content-Type", "application/octet-stream");
      reply.header("Content-Disposition", encodeContentDisposition("attachment", rec.filename));
    }

    return reply.send(fs.createReadStream(rec.diskPath));
  });
}
