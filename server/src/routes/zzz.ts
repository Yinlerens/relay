import type { FastifyInstance } from "fastify";
import type { RelayDatabase, ZzzAgentHistoryEntry } from "../db.js";

const MAX_HISTORIES_BATCH = 5_000;
const MAX_ID_LEN = 64;
const ISO_OR_SQL_DATETIME_RE =
  /^\d{4}-\d{2}-\d{2}(?:[T ]\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{2}:?\d{2})?)?$/;

function isPlainObject(val: unknown): val is Record<string, unknown> {
  return Boolean(val) && typeof val === "object" && !Array.isArray(val);
}

function isValidNonEmptyString(val: unknown, maxLen: number): val is string {
  return typeof val === "string" && val.trim().length > 0 && val.trim().length <= maxLen;
}

function isValidOptionalString(val: unknown, maxLen: number): boolean {
  return val === undefined || (typeof val === "string" && val.length <= maxLen);
}

function isValidIntInRange(val: unknown, min: number, max: number): val is number {
  return typeof val === "number" && Number.isSafeInteger(val) && val >= min && val <= max;
}

function isValidDateString(val: unknown): val is string {
  if (typeof val !== "string") return false;
  const trimmed = val.trim();
  if (!trimmed || trimmed.length > 64 || !ISO_OR_SQL_DATETIME_RE.test(trimmed)) {
    return false;
  }
  return Number.isFinite(Date.parse(trimmed));
}

function parseOptionalRoleId(
  raw: unknown
): { ok: true; value: string | undefined } | { ok: false; error: string } {
  if (raw === undefined || raw === "") {
    return { ok: true, value: undefined };
  }
  if (typeof raw !== "string" || !raw.trim() || raw.trim().length > MAX_ID_LEN) {
    return { ok: false, error: `gameRoleId must be a non-empty string (<= ${MAX_ID_LEN} chars)` };
  }
  return { ok: true, value: raw.trim() };
}

function validateZzzHistories(
  rawHistories: unknown,
  fallbackGameRoleId?: string
): { ok: true; histories: ZzzAgentHistoryEntry[] } | { ok: false; error: string } {
  if (!Array.isArray(rawHistories)) {
    return { ok: false, error: "histories must be an array" };
  }
  if (rawHistories.length > MAX_HISTORIES_BATCH) {
    return { ok: false, error: `histories exceeds maximum batch size (${MAX_HISTORIES_BATCH})` };
  }

  const normalized: ZzzAgentHistoryEntry[] = [];
  for (let i = 0; i < rawHistories.length; i++) {
    const item = rawHistories[i];
    if (!isPlainObject(item)) {
      return { ok: false, error: `histories[${i}] must be an object` };
    }
    const rawRoleId = item.gameRoleId !== undefined ? item.gameRoleId : fallbackGameRoleId;
    if (!isValidNonEmptyString(rawRoleId, MAX_ID_LEN)) {
      return { ok: false, error: `histories[${i}].gameRoleId must be a non-empty string` };
    }
    if (!isValidIntInRange(item.agentId, 1, Number.MAX_SAFE_INTEGER)) {
      return { ok: false, error: `histories[${i}].agentId must be a positive integer` };
    }
    if (!isValidNonEmptyString(item.fingerprint, 256)) {
      return { ok: false, error: `histories[${i}].fingerprint must be a non-empty string` };
    }
    if (!isValidDateString(item.recordedAt)) {
      return { ok: false, error: `histories[${i}].recordedAt must be a valid date/time string` };
    }
    if (!isValidIntInRange(item.level, 0, 200)) {
      return { ok: false, error: `histories[${i}].level must be an integer between 0 and 200` };
    }
    if (item.id !== undefined && !isValidIntInRange(item.id, 0, Number.MAX_SAFE_INTEGER)) {
      return { ok: false, error: `histories[${i}].id must be a non-negative integer` };
    }
    if (item.rank !== undefined && !isValidIntInRange(item.rank, 0, 20)) {
      return { ok: false, error: `histories[${i}].rank must be an integer between 0 and 20` };
    }
    if (item.weaponLevel !== undefined && !isValidIntInRange(item.weaponLevel, 0, 200)) {
      return { ok: false, error: `histories[${i}].weaponLevel must be an integer between 0 and 200` };
    }
    if (item.weaponStar !== undefined && !isValidIntInRange(item.weaponStar, 0, 20)) {
      return { ok: false, error: `histories[${i}].weaponStar must be an integer between 0 and 20` };
    }
    if (item.validHits !== undefined && !isValidIntInRange(item.validHits, 0, 500)) {
      return { ok: false, error: `histories[${i}].validHits must be an integer between 0 and 500` };
    }
    if (
      !isValidOptionalString(item.weaponName, 200) ||
      !isValidOptionalString(item.equipRating, 64)
    ) {
      return { ok: false, error: `histories[${i}] contains invalid string metadata` };
    }
    if (
      item.properties !== undefined &&
      (!Array.isArray(item.properties) || item.properties.length > 200)
    ) {
      return { ok: false, error: `histories[${i}].properties must be an array (<= 200 items)` };
    }
    if (item.discs !== undefined && (!Array.isArray(item.discs) || item.discs.length > 50)) {
      return { ok: false, error: `histories[${i}].discs must be an array (<= 50 items)` };
    }
    if (item.detail !== undefined && item.detail !== null && !isPlainObject(item.detail)) {
      return { ok: false, error: `histories[${i}].detail must be an object or null` };
    }

    normalized.push({
      id: typeof item.id === "number" ? item.id : 0,
      gameRoleId: rawRoleId.trim(),
      agentId: item.agentId,
      fingerprint: item.fingerprint.trim(),
      recordedAt: item.recordedAt.trim(),
      level: item.level,
      rank: typeof item.rank === "number" ? item.rank : 0,
      weaponName: typeof item.weaponName === "string" ? item.weaponName : "",
      weaponLevel: typeof item.weaponLevel === "number" ? item.weaponLevel : 0,
      weaponStar: typeof item.weaponStar === "number" ? item.weaponStar : 0,
      validHits: typeof item.validHits === "number" ? item.validHits : 0,
      equipRating: typeof item.equipRating === "string" ? item.equipRating : "",
      properties: Array.isArray(item.properties) ? item.properties : [],
      discs: Array.isArray(item.discs) ? item.discs : [],
      detail: isPlainObject(item.detail) ? item.detail : null,
    });
  }

  return { ok: true, histories: normalized };
}

export function registerZzzRoutes(app: FastifyInstance, db: RelayDatabase): void {
  app.get<{ Querystring: { gameRoleId?: string } }>("/api/zzz/sync", async (req, reply) => {
    const parsedRole = parseOptionalRoleId(req.query?.gameRoleId);
    if (!parsedRole.ok) {
      return reply.code(400).send({ error: parsedRole.error });
    }
    const histories = db.listZzzAgentHistory(parsedRole.value);
    return {
      histories,
      stats: {
        historyCount: histories.length,
      },
    };
  });

  app.post<{ Body: { histories?: unknown; entries?: unknown; gameRoleId?: unknown } }>(
    "/api/zzz/sync/history",
    { bodyLimit: 25 * 1024 * 1024 },
    async (req, reply) => {
      if (!isPlainObject(req.body)) {
        return reply.code(400).send({ error: "Request body must be a JSON object" });
      }
      const parsedRole = parseOptionalRoleId(req.body.gameRoleId);
      if (!parsedRole.ok) {
        return reply.code(400).send({ error: parsedRole.error });
      }
      const rawHistories = req.body.histories !== undefined ? req.body.histories : req.body.entries;
      const validated = validateZzzHistories(rawHistories, parsedRole.value);
      if (!validated.ok) {
        return reply.code(400).send({ error: validated.error });
      }
      const { added, total } = db.mergeZzzAgentHistory(validated.histories);
      const scopedTotal = parsedRole.value
        ? db.countZzzAgentHistory(parsedRole.value)
        : total;
      return { ok: true, added, total: scopedTotal };
    }
  );

  app.post<{ Body: { histories?: unknown; entries?: unknown; gameRoleId?: unknown } }>(
    "/api/zzz/sync",
    { bodyLimit: 30 * 1024 * 1024 },
    async (req, reply) => {
      if (!isPlainObject(req.body)) {
        return reply.code(400).send({ error: "Request body must be a JSON object" });
      }
      const parsedRole = parseOptionalRoleId(req.body.gameRoleId);
      if (!parsedRole.ok) {
        return reply.code(400).send({ error: parsedRole.error });
      }
      const rawHistories = req.body.histories !== undefined ? req.body.histories : req.body.entries;

      let validHistories: ZzzAgentHistoryEntry[] | undefined;
      if (rawHistories !== undefined) {
        const validated = validateZzzHistories(rawHistories, parsedRole.value);
        if (!validated.ok) {
          return reply.code(400).send({ error: validated.error });
        }
        validHistories = validated.histories;
      }

      const historiesResult = validHistories
        ? db.mergeZzzAgentHistory(validHistories)
        : { added: 0, total: db.countZzzAgentHistory(parsedRole.value) };
      const historiesTotal = parsedRole.value
        ? db.countZzzAgentHistory(parsedRole.value)
        : historiesResult.total;
      return {
        ok: true,
        historiesAdded: historiesResult.added,
        historiesTotal,
      };
    }
  );
}
