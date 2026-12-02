import type { FastifyInstance } from "fastify";
import type { RelayDatabase, ZzzAgentHistoryEntry } from "../db.js";

export function registerZzzRoutes(app: FastifyInstance, db: RelayDatabase): void {
  app.get<{ Querystring: { gameRoleId?: string } }>("/api/zzz/sync", async (req) => {
    const histories = db.listZzzAgentHistory(req.query?.gameRoleId);
    return {
      histories,
      stats: {
        historyCount: histories.length,
      },
    };
  });

  app.post<{ Body: { histories?: ZzzAgentHistoryEntry[]; entries?: ZzzAgentHistoryEntry[] } }>(
    "/api/zzz/sync/history",
    { bodyLimit: 25 * 1024 * 1024 },
    async (req, reply) => {
      const histories = req.body?.histories ?? req.body?.entries;
      if (!Array.isArray(histories)) {
        return reply.code(400).send({ error: "histories must be an array" });
      }
      const { added, total } = db.mergeZzzAgentHistory(histories);
      return { ok: true, added, total };
    }
  );

  app.post<{ Body: { histories?: ZzzAgentHistoryEntry[] } }>(
    "/api/zzz/sync",
    { bodyLimit: 30 * 1024 * 1024 },
    async (req, reply) => {
      const histories = req.body?.histories;
      if (histories !== undefined && !Array.isArray(histories)) {
        return reply.code(400).send({ error: "histories must be an array" });
      }
      const historiesResult = histories
        ? db.mergeZzzAgentHistory(histories)
        : { added: 0, total: db.listZzzAgentHistory().length };
      return {
        ok: true,
        historiesAdded: historiesResult.added,
        historiesTotal: historiesResult.total,
      };
    }
  );
}
