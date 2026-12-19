import type { FastifyInstance } from "fastify";
import type {
  RelayDatabase,
  WuwaPullRecord,
  WuwaResonatorHistoryEntry,
} from "../db.js";

const MAX_PULLS_BATCH = 50_000;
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

function parseOptionalIdParam(
  raw: unknown,
  fieldName: string
): { ok: true; value: string | undefined } | { ok: false; error: string } {
  if (raw === undefined || raw === "") {
    return { ok: true, value: undefined };
  }
  if (typeof raw !== "string" || !raw.trim() || raw.trim().length > MAX_ID_LEN) {
    return { ok: false, error: `${fieldName} must be a non-empty string (<= ${MAX_ID_LEN} chars)` };
  }
  return { ok: true, value: raw.trim() };
}

function validateWuwaPulls(
  rawPulls: unknown
): { ok: true; pulls: WuwaPullRecord[] } | { ok: false; error: string } {
  if (!Array.isArray(rawPulls)) {
    return { ok: false, error: "pulls must be an array" };
  }
  if (rawPulls.length > MAX_PULLS_BATCH) {
    return { ok: false, error: `pulls exceeds maximum batch size (${MAX_PULLS_BATCH})` };
  }

  const normalized: WuwaPullRecord[] = [];
  for (let i = 0; i < rawPulls.length; i++) {
    const item = rawPulls[i];
    if (!isPlainObject(item)) {
      return { ok: false, error: `pulls[${i}] must be an object` };
    }
    if (!isValidNonEmptyString(item.id, 200)) {
      return { ok: false, error: `pulls[${i}].id must be a non-empty string` };
    }
    if (!isValidNonEmptyString(item.playerId, MAX_ID_LEN)) {
      return { ok: false, error: `pulls[${i}].playerId must be a non-empty string` };
    }
    if (!isValidIntInRange(item.poolType, 0, 1_000_000)) {
      return { ok: false, error: `pulls[${i}].poolType must be a non-negative integer` };
    }
    if (!isValidIntInRange(item.resourceId, 0, Number.MAX_SAFE_INTEGER)) {
      return { ok: false, error: `pulls[${i}].resourceId must be a non-negative integer` };
    }
    if (!isValidIntInRange(item.qualityLevel, 1, 10)) {
      return { ok: false, error: `pulls[${i}].qualityLevel must be an integer between 1 and 10` };
    }
    if (!isValidDateString(item.pulledAt)) {
      return { ok: false, error: `pulls[${i}].pulledAt must be a valid date/time string` };
    }
    if (item.count !== undefined && !isValidIntInRange(item.count, 1, 10_000)) {
      return { ok: false, error: `pulls[${i}].count must be a positive integer` };
    }
    if (item.occurrence !== undefined && !isValidIntInRange(item.occurrence, 1, 1_000_000)) {
      return { ok: false, error: `pulls[${i}].occurrence must be a positive integer` };
    }
    if (
      !isValidOptionalString(item.resourceType, 100) ||
      !isValidOptionalString(item.name, 200) ||
      !isValidOptionalString(item.languageCode, 32) ||
      !isValidOptionalString(item.importedAt, 64)
    ) {
      return { ok: false, error: `pulls[${i}] contains invalid string metadata` };
    }

    normalized.push({
      id: item.id.trim(),
      playerId: item.playerId.trim(),
      poolType: item.poolType,
      resourceId: item.resourceId,
      qualityLevel: item.qualityLevel,
      resourceType: typeof item.resourceType === "string" ? item.resourceType : "未知",
      name: typeof item.name === "string" ? item.name : "",
      count: typeof item.count === "number" ? item.count : 1,
      pulledAt: item.pulledAt.trim(),
      languageCode: typeof item.languageCode === "string" ? item.languageCode : "zh-Hans",
      occurrence: typeof item.occurrence === "number" ? item.occurrence : 1,
      importedAt: typeof item.importedAt === "string" ? item.importedAt : "",
    });
  }

  return { ok: true, pulls: normalized };
}

function validateWuwaHistories(
  rawHistories: unknown,
  fallbackGameRoleId?: string
): { ok: true; histories: WuwaResonatorHistoryEntry[] } | { ok: false; error: string } {
  if (!Array.isArray(rawHistories)) {
    return { ok: false, error: "histories must be an array" };
  }
  if (rawHistories.length > MAX_HISTORIES_BATCH) {
    return { ok: false, error: `histories exceeds maximum batch size (${MAX_HISTORIES_BATCH})` };
  }

  const normalized: WuwaResonatorHistoryEntry[] = [];
  for (let i = 0; i < rawHistories.length; i++) {
    const item = rawHistories[i];
    if (!isPlainObject(item)) {
      return { ok: false, error: `histories[${i}] must be an object` };
    }
    const rawRoleId = item.gameRoleId !== undefined ? item.gameRoleId : fallbackGameRoleId;
    if (!isValidNonEmptyString(rawRoleId, MAX_ID_LEN)) {
      return { ok: false, error: `histories[${i}].gameRoleId must be a non-empty string` };
    }
    if (!isValidIntInRange(item.resonatorId, 1, Number.MAX_SAFE_INTEGER)) {
      return { ok: false, error: `histories[${i}].resonatorId must be a positive integer` };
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
    if (!isValidIntInRange(item.chainLevel, 0, 20)) {
      return { ok: false, error: `histories[${i}].chainLevel must be an integer between 0 and 20` };
    }
    if (item.id !== undefined && !isValidIntInRange(item.id, 0, Number.MAX_SAFE_INTEGER)) {
      return { ok: false, error: `histories[${i}].id must be a non-negative integer` };
    }
    if (item.weaponLevel !== undefined && !isValidIntInRange(item.weaponLevel, 0, 200)) {
      return { ok: false, error: `histories[${i}].weaponLevel must be an integer between 0 and 200` };
    }
    if (
      item.weaponResonanceLevel !== undefined &&
      !isValidIntInRange(item.weaponResonanceLevel, 0, 20)
    ) {
      return {
        ok: false,
        error: `histories[${i}].weaponResonanceLevel must be an integer between 0 and 20`,
      };
    }
    if (!isValidOptionalString(item.weaponName, 200)) {
      return { ok: false, error: `histories[${i}].weaponName must be a string` };
    }
    if (
      item.attributes !== undefined &&
      (!Array.isArray(item.attributes) || item.attributes.length > 200)
    ) {
      return { ok: false, error: `histories[${i}].attributes must be an array (<= 200 items)` };
    }
    if (item.echoes !== undefined && (!Array.isArray(item.echoes) || item.echoes.length > 50)) {
      return { ok: false, error: `histories[${i}].echoes must be an array (<= 50 items)` };
    }
    if (item.detail !== undefined && item.detail !== null && !isPlainObject(item.detail)) {
      return { ok: false, error: `histories[${i}].detail must be an object or null` };
    }

    normalized.push({
      id: typeof item.id === "number" ? item.id : 0,
      gameRoleId: rawRoleId.trim(),
      resonatorId: item.resonatorId,
      fingerprint: item.fingerprint.trim(),
      recordedAt: item.recordedAt.trim(),
      level: item.level,
      chainLevel: item.chainLevel,
      weaponName: typeof item.weaponName === "string" ? item.weaponName : "",
      weaponLevel: typeof item.weaponLevel === "number" ? item.weaponLevel : 0,
      weaponResonanceLevel:
        typeof item.weaponResonanceLevel === "number" ? item.weaponResonanceLevel : 0,
      attributes: Array.isArray(item.attributes) ? item.attributes : [],
      echoes: Array.isArray(item.echoes) ? item.echoes : [],
      detail: isPlainObject(item.detail) ? item.detail : null,
    });
  }

  return { ok: true, histories: normalized };
}

export function registerWuwaRoutes(app: FastifyInstance, db: RelayDatabase): void {
  app.get<{ Querystring: { gameRoleId?: string; playerId?: string } }>(
    "/api/wuwa/sync",
    async (req, reply) => {
      const parsedRole = parseOptionalIdParam(req.query?.gameRoleId, "gameRoleId");
      if (!parsedRole.ok) {
        return reply.code(400).send({ error: parsedRole.error });
      }
      const parsedPlayer = parseOptionalIdParam(req.query?.playerId, "playerId");
      if (!parsedPlayer.ok) {
        return reply.code(400).send({ error: parsedPlayer.error });
      }

      const effectivePlayerId = parsedPlayer.value ?? parsedRole.value;
      const effectiveRoleId = parsedRole.value ?? parsedPlayer.value;

      const pulls = db.listWuwaPulls(effectivePlayerId);
      const histories = db.listWuwaResonatorHistory(effectiveRoleId);
      return {
        pulls,
        histories,
        stats: {
          pullCount: pulls.length,
          historyCount: histories.length,
        },
      };
    }
  );

  app.post<{ Body: { pulls?: unknown } }>(
    "/api/wuwa/sync/pulls",
    { bodyLimit: 15 * 1024 * 1024 },
    async (req, reply) => {
      if (!isPlainObject(req.body)) {
        return reply.code(400).send({ error: "Request body must be a JSON object" });
      }
      const validated = validateWuwaPulls(req.body.pulls);
      if (!validated.ok) {
        return reply.code(400).send({ error: validated.error });
      }
      const { added, total } = db.mergeWuwaPulls(validated.pulls);
      return { ok: true, added, total };
    }
  );

  app.post<{ Body: { histories?: unknown; entries?: unknown; gameRoleId?: unknown } }>(
    "/api/wuwa/sync/history",
    { bodyLimit: 25 * 1024 * 1024 },
    async (req, reply) => {
      if (!isPlainObject(req.body)) {
        return reply.code(400).send({ error: "Request body must be a JSON object" });
      }
      const parsedRole = parseOptionalIdParam(req.body.gameRoleId, "gameRoleId");
      if (!parsedRole.ok) {
        return reply.code(400).send({ error: parsedRole.error });
      }
      const rawHistories = req.body.histories !== undefined ? req.body.histories : req.body.entries;
      const validated = validateWuwaHistories(rawHistories, parsedRole.value);
      if (!validated.ok) {
        return reply.code(400).send({ error: validated.error });
      }
      const { added, total } = db.mergeWuwaResonatorHistory(validated.histories);
      const scopedTotal = parsedRole.value
        ? db.countWuwaResonatorHistory(parsedRole.value)
        : total;
      return { ok: true, added, total: scopedTotal };
    }
  );

  app.post<{ Body: { pulls?: unknown; histories?: unknown; entries?: unknown; gameRoleId?: unknown } }>(
    "/api/wuwa/sync",
    { bodyLimit: 30 * 1024 * 1024 },
    async (req, reply) => {
      if (!isPlainObject(req.body)) {
        return reply.code(400).send({ error: "Request body must be a JSON object" });
      }
      const parsedRole = parseOptionalIdParam(req.body.gameRoleId, "gameRoleId");
      if (!parsedRole.ok) {
        return reply.code(400).send({ error: parsedRole.error });
      }

      let validPulls: WuwaPullRecord[] | undefined;
      if (req.body.pulls !== undefined) {
        const validated = validateWuwaPulls(req.body.pulls);
        if (!validated.ok) {
          return reply.code(400).send({ error: validated.error });
        }
        validPulls = validated.pulls;
      }

      let validHistories: WuwaResonatorHistoryEntry[] | undefined;
      const rawHistories = req.body.histories !== undefined ? req.body.histories : req.body.entries;
      if (rawHistories !== undefined) {
        const validated = validateWuwaHistories(rawHistories, parsedRole.value);
        if (!validated.ok) {
          return reply.code(400).send({ error: validated.error });
        }
        validHistories = validated.histories;
      }

      // Both payloads are fully validated before persistence; totals consistently follow optional gameRoleId scope
      const pullsResult = validPulls
        ? db.mergeWuwaPulls(validPulls)
        : { added: 0, total: db.countWuwaPulls(parsedRole.value) };
      const historiesResult = validHistories
        ? db.mergeWuwaResonatorHistory(validHistories)
        : { added: 0, total: db.countWuwaResonatorHistory(parsedRole.value) };
      const pullsTotal = parsedRole.value
        ? db.countWuwaPulls(parsedRole.value)
        : pullsResult.total;
      const historiesTotal = parsedRole.value
        ? db.countWuwaResonatorHistory(parsedRole.value)
        : historiesResult.total;
      return {
        ok: true,
        pullsAdded: pullsResult.added,
        pullsTotal,
        historiesAdded: historiesResult.added,
        historiesTotal,
      };
    }
  );
}
