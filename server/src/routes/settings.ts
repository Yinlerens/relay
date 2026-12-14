import type { FastifyInstance } from "fastify";
import type { AppConfig } from "../config.js";
import type { RelayDatabase } from "../db.js";
import { sendBarkNotification, validateBarkUrl } from "../utils/bark.js";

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
      const rawBarkUrl = (req.body?.barkUrl ?? "").trim();
      const allowPrivate = Boolean(config?.allowPrivateBarkUrl);
      const barkUrl = validateBarkUrl(rawBarkUrl, { allowPrivate });
      db.setSetting("bark_url", barkUrl);

      if (req.body?.testBark && barkUrl) {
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
