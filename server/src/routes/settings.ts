import type { FastifyInstance } from "fastify";
import type { AppConfig } from "../config.js";
import type { RelayDatabase } from "../db.js";
import { sendBarkNotification, validateBarkUrl } from "../utils/bark.js";

function isPlainObject(value: unknown): value is Record<string, unknown> {
  return Boolean(value) && typeof value === "object" && !Array.isArray(value);
}

export function registerSettingsRoutes(
  app: FastifyInstance,
  db: RelayDatabase,
  config?: AppConfig
): void {
  app.get("/api/settings", async () => ({
    barkUrl: db.getSetting("bark_url") || "",
  }));

  app.put<{ Body: { barkUrl?: string; testBark?: boolean } }>(
    "/api/settings",
    async (req, reply) => {
      if (!isPlainObject(req.body)) {
        return reply.code(400).send({ error: "Invalid request body" });
      }
      const body = req.body as Record<string, unknown>;
      if (body.barkUrl !== undefined && typeof body.barkUrl !== "string") {
        return reply.code(400).send({ error: "barkUrl must be a string" });
      }
      if (body.testBark !== undefined && typeof body.testBark !== "boolean") {
        return reply.code(400).send({ error: "testBark must be a boolean" });
      }

      const rawBarkUrl = ((body.barkUrl as string | undefined) ?? "").trim();
      const allowPrivate = Boolean(config?.allowPrivateBarkUrl);
      const barkUrl = validateBarkUrl(rawBarkUrl, { allowPrivate });
      db.setSetting("bark_url", barkUrl);

      if (body.testBark && barkUrl) {
        const result = await sendBarkNotification(
          barkUrl,
          "Relay",
          "Bark 通知测试成功",
          { allowPrivate }
        );
        if (!result.ok) {
          return reply.code(502).send({
            error: result.error || "Bark notification failed",
            barkUrl,
            testOk: false,
          });
        }
        return { barkUrl, testOk: true };
      }

      return { barkUrl };
    }
  );
}
