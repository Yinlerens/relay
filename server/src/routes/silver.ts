import fs from "node:fs";
import path from "node:path";
import type { FastifyInstance } from "fastify";
import type { AppConfig } from "../config.js";
import type { RelayDatabase, SilverPullRecord } from "../db.js";

const MAX_PULLS_BATCH = 50_000;
const MAX_ID_LEN = 200;
const MAX_ROLE_ID_LEN = 64;
const MAX_LOG_FILES = 30;
const MAX_LOG_FILE_BYTES = 16 * 1024 * 1024;
const MAX_GACHA_PAGES = 500;
const MAX_SILVER_REDIRECT_HOPS = 5;
const MAX_SILVER_HTML_BYTES = 2 * 1024 * 1024;
const MAX_SILVER_API_BYTES = 4 * 1024 * 1024;
const MAX_TOTAL_SILVER_ROWS = 50_000;

const ISO_OR_SQL_DATETIME_RE =
  /^\d{4}-\d{2}-\d{2}(?:[T ]\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{2}:?\d{2})?)?$/;

const ALLOWED_GACHA_HOST_SUFFIXES = [
  "happyelement.com.cn",
  "happyelement.com",
  "silverpalacegame.com",
  "elementagames.com",
  "leyuansu.com",
] as const;

const KNOWN_POOL_NAMES: Record<number, string> = {
  2001: "限时剧目",
  3001: "限时独白",
  1001: "固定剧目",
  1002: "固定独白",
  4001: "首演剧目",
};

const GACHA_ERROR_MESSAGES: Record<string, string> = {
  invalid_lang: "语言参数有误，请在游戏内重新打开破幕记录。",
  invalid_params: "链接参数不完整，请在游戏内重新打开破幕记录。",
  invalid_sign: "链接签名无效，请在游戏内重新打开对应卡池的破幕记录。",
  invalid_time: "链接已超时，请在游戏内重新打开破幕记录后立即抓取。",
  invalid_ticket:
    "官方登录票据为一次性票据，已被游戏消费；请先在电脑运行 server/scripts/silver-capture.ps1 抓取并同步。",
  gacha_login_expired: "登录已过期，请在游戏内重新打开破幕记录。",
  network_busy: "官方破幕记录接口繁忙，请稍后再试。",
  query_failed: "破幕记录查询失败，请在游戏内重新打开破幕记录。",
};

export interface DiscoveredSilverRedirect {
  url: string;
  poolId: number;
  poolName: string;
  roleId: string;
  worldId: string;
  timestamp: number;
  sourceFile: string;
}

export interface SilverLocalPoolScanResult {
  poolId: number;
  poolName: string;
  roleId: string;
  timestamp: number;
  status: "ok" | "error";
  fetched: number;
  added: number;
  error?: string;
}

export interface SilverFetchOptions {
  fetchImpl?: typeof fetch;
  timeoutMs?: number;
}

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
  if (typeof raw !== "string" || !raw.trim() || raw.trim().length > MAX_ROLE_ID_LEN) {
    return { ok: false, error: `roleId must be a non-empty string (<= ${MAX_ROLE_ID_LEN} chars)` };
  }
  return { ok: true, value: raw.trim() };
}

export function silverPoolName(poolId: number, fallback?: string): string {
  const cleanFallback = (fallback || "").trim();
  if (cleanFallback) return cleanFallback;
  return KNOWN_POOL_NAMES[poolId] ?? `卡池 ${poolId}`;
}

export function isAllowedSilverGachaHost(hostname: string): boolean {
  const host = hostname.trim().toLowerCase().replace(/\.$/, "");
  if (!host) return false;
  return ALLOWED_GACHA_HOST_SUFFIXES.some(
    (suffix) => host === suffix || host.endsWith(`.${suffix}`)
  );
}

export function parseAllowedSilverRedirectUrl(rawUrl: string): {
  url: URL;
  poolId: number;
  roleId: string;
  worldId: string;
  timestamp: number;
} | null {
  let parsed: URL;
  try {
    parsed = new URL(rawUrl.trim());
  } catch {
    return null;
  }
  if (parsed.protocol !== "https:") return null;
  if (parsed.username || parsed.password) return null;
  if (parsed.port && parsed.port !== "443") return null;
  if (!isAllowedSilverGachaHost(parsed.hostname)) return null;
  if (!parsed.pathname.includes("/gacha/redirect")) return null;

  const poolIdRaw = parsed.searchParams.get("pool_id") || "";
  const poolId = Number.parseInt(poolIdRaw, 10);
  const ticket = (parsed.searchParams.get("ticket") || "").trim();
  const sign = (parsed.searchParams.get("sign") || "").trim();
  if (!Number.isSafeInteger(poolId) || poolId <= 0 || !ticket || !sign) {
    return null;
  }

  const roleId = (
    parsed.searchParams.get("role_id") ||
    parsed.searchParams.get("user_id") ||
    "default"
  ).trim();
  const worldId = (parsed.searchParams.get("world_id") || "").trim();
  const tsRaw = Number.parseInt(parsed.searchParams.get("timestamp") || "0", 10);
  const timestamp = Number.isFinite(tsRaw) && tsRaw > 0 ? tsRaw : 0;

  return {
    url: parsed,
    poolId,
    roleId: roleId || "default",
    worldId,
    timestamp,
  };
}

/**
 * Extracts official Silver Palace `/gacha/redirect?...` URLs from a `cef3*.log` text block.
 * Keeps the latest occurrence per `(roleId, poolId)` based on query `timestamp` and order.
 */
export function extractSilverRedirectUrlsFromLog(
  logText: string,
  sourceFile = "cef3.log"
): DiscoveredSilverRedirect[] {
  const re = /https:\/\/[a-zA-Z0-9.-]+\/gacha\/redirect\?[^\s"'<>)\]]+/g;
  const bestByKey = new Map<string, DiscoveredSilverRedirect>();

  let match: RegExpExecArray | null;
  while ((match = re.exec(logText)) !== null) {
    const raw = match[0].replace(/[.,;]+$/, "");
    const parsed = parseAllowedSilverRedirectUrl(raw);
    if (!parsed) continue;
    const key = `${parsed.roleId}::${parsed.poolId}`;
    const existing = bestByKey.get(key);
    if (!existing || parsed.timestamp >= existing.timestamp) {
      bestByKey.set(key, {
        url: parsed.url.toString(),
        poolId: parsed.poolId,
        poolName: silverPoolName(parsed.poolId),
        roleId: parsed.roleId,
        worldId: parsed.worldId,
        timestamp: parsed.timestamp,
        sourceFile,
      });
    }
  }

  return Array.from(bestByKey.values()).sort(
    (a, b) => b.timestamp - a.timestamp || a.poolId - b.poolId
  );
}

/**
 * Read-only scan of Silver Palace's `Saved/Logs` directory (`cef3.log` + `cef3-backup-*.log`).
 * Returns the newest signed redirect URL discovered for each `(roleId, poolId)`.
 */
export function scanSilverPalaceLogDir(logDir: string): DiscoveredSilverRedirect[] {
  if (!logDir || !fs.existsSync(logDir)) {
    return [];
  }
  let entries: fs.Dirent[];
  try {
    entries = fs.readdirSync(logDir, { withFileTypes: true });
  } catch {
    return [];
  }

  const logFiles = entries
    .filter((entry) => entry.isFile() && /^cef3.*\.log$/i.test(entry.name))
    .map((entry) => {
      const fullPath = path.join(logDir, entry.name);
      try {
        const stat = fs.statSync(fullPath);
        return { name: entry.name, fullPath, mtimeMs: stat.mtimeMs, size: stat.size };
      } catch {
        return null;
      }
    })
    .filter(
      (item): item is { name: string; fullPath: string; mtimeMs: number; size: number } =>
        item !== null && item.size > 0
    )
    .sort((a, b) => b.mtimeMs - a.mtimeMs)
    .slice(0, MAX_LOG_FILES);

  const bestByKey = new Map<string, DiscoveredSilverRedirect & { fileMtimeMs: number }>();

  for (const file of logFiles) {
    let text = "";
    try {
      if (file.size <= MAX_LOG_FILE_BYTES) {
        text = fs.readFileSync(file.fullPath, "utf8");
      } else {
        // Read tail chunk (most recent logs) if file exceeds safety cap
        const fd = fs.openSync(file.fullPath, "r");
        try {
          const buf = Buffer.allocUnsafe(MAX_LOG_FILE_BYTES);
          const bytesRead = fs.readSync(
            fd,
            buf,
            0,
            MAX_LOG_FILE_BYTES,
            file.size - MAX_LOG_FILE_BYTES
          );
          text = buf.subarray(0, bytesRead).toString("utf8");
        } finally {
          fs.closeSync(fd);
        }
      }
    } catch {
      continue;
    }

    const found = extractSilverRedirectUrlsFromLog(text, file.name);
    for (const item of found) {
      const key = `${item.roleId}::${item.poolId}`;
      const existing = bestByKey.get(key);
      const isNewer =
        !existing ||
        item.timestamp > existing.timestamp ||
        (item.timestamp === existing.timestamp && file.mtimeMs > existing.fileMtimeMs);
      if (isNewer) {
        bestByKey.set(key, { ...item, fileMtimeMs: file.mtimeMs });
      }
    }
  }

  return Array.from(bestByKey.values())
    .map(({ fileMtimeMs: _ignored, ...rest }) => rest)
    .sort((a, b) => b.timestamp - a.timestamp || a.poolId - b.poolId);
}

/**
 * Non-blocking async variant of `scanSilverPalaceLogDir` using `fs.promises`
 * so scanning multi-megabyte `cef3*.log` files never blocks the Node.js event loop.
 */
export async function scanSilverPalaceLogDirAsync(
  logDir: string
): Promise<DiscoveredSilverRedirect[]> {
  if (!logDir) return [];
  let entries: fs.Dirent[];
  try {
    entries = await fs.promises.readdir(logDir, { withFileTypes: true });
  } catch {
    return [];
  }

  const candidateFiles = entries.filter(
    (entry) => entry.isFile() && /^cef3.*\.log$/i.test(entry.name)
  );
  const stated = await Promise.all(
    candidateFiles.map(async (entry) => {
      const fullPath = path.join(logDir, entry.name);
      try {
        const stat = await fs.promises.stat(fullPath);
        if (stat.size <= 0) return null;
        return { name: entry.name, fullPath, mtimeMs: stat.mtimeMs, size: stat.size };
      } catch {
        return null;
      }
    })
  );

  const logFiles = stated
    .filter(
      (item): item is { name: string; fullPath: string; mtimeMs: number; size: number } =>
        item !== null
    )
    .sort((a, b) => b.mtimeMs - a.mtimeMs)
    .slice(0, MAX_LOG_FILES);

  const bestByKey = new Map<string, DiscoveredSilverRedirect & { fileMtimeMs: number }>();

  for (const file of logFiles) {
    let text = "";
    try {
      if (file.size <= MAX_LOG_FILE_BYTES) {
        text = await fs.promises.readFile(file.fullPath, "utf8");
      } else {
        const fh = await fs.promises.open(file.fullPath, "r");
        try {
          const buf = Buffer.allocUnsafe(MAX_LOG_FILE_BYTES);
          let totalRead = 0;
          const startPos = file.size - MAX_LOG_FILE_BYTES;
          while (totalRead < MAX_LOG_FILE_BYTES) {
            const { bytesRead } = await fh.read(
              buf,
              totalRead,
              MAX_LOG_FILE_BYTES - totalRead,
              startPos + totalRead
            );
            if (bytesRead <= 0) break;
            totalRead += bytesRead;
          }
          text = buf.subarray(0, totalRead).toString("utf8");
        } finally {
          await fh.close().catch(() => {});
        }
      }
    } catch {
      continue;
    }

    const found = extractSilverRedirectUrlsFromLog(text, file.name);
    for (const item of found) {
      const key = `${item.roleId}::${item.poolId}`;
      const existing = bestByKey.get(key);
      const isNewer =
        !existing ||
        item.timestamp > existing.timestamp ||
        (item.timestamp === existing.timestamp && file.mtimeMs > existing.fileMtimeMs);
      if (isNewer) {
        bestByKey.set(key, { ...item, fileMtimeMs: file.mtimeMs });
      }
    }
  }

  return Array.from(bestByKey.values())
    .map(({ fileMtimeMs: _ignored, ...rest }) => rest)
    .sort((a, b) => b.timestamp - a.timestamp || a.poolId - b.poolId);
}

interface RawGachaLogRow {
  id?: string | number;
  record_id?: string | number;
  log_id?: string | number;
  item_type_name?: string;
  item_name?: string;
  pool_type_name?: string;
  date?: string;
  level?: number | string;
}

/**
 * Normalizes newest-first `log_data` rows from Silver Palace `get_list` into deterministic
 * `SilverPullRecord[]` with chronological `seq` and `occurrence` preserved across re-imports.
 */
export function normalizeSilverRawRows(
  rowsNewestFirst: RawGachaLogRow[],
  meta: { roleId: string; poolId: number; importedAt?: string }
): SilverPullRecord[] {
  const importedAt = meta.importedAt || new Date().toISOString();
  const roleId = meta.roleId.trim() || "default";
  const chronological = [...rowsNewestFirst].reverse();

  const seqByDate = new Map<string, number>();
  const occByDateAndItem = new Map<string, number>();
  const normalized: SilverPullRecord[] = [];

  for (const row of chronological) {
    const itemName = String(row.item_name ?? "").trim();
    const pulledAt = String(row.date ?? "").trim();
    if (!itemName || !pulledAt) continue;

    const seq = (seqByDate.get(pulledAt) ?? 0) + 1;
    seqByDate.set(pulledAt, seq);

    const occKey = `${pulledAt}\0${itemName}`;
    const occurrence = (occByDateAndItem.get(occKey) ?? 0) + 1;
    occByDateAndItem.set(occKey, occurrence);

    const rawExplicitId = row.id ?? row.record_id ?? row.log_id;
    const explicitId =
      rawExplicitId !== undefined && rawExplicitId !== null && String(rawExplicitId).trim()
        ? String(rawExplicitId).trim()
        : "";
    const id = explicitId
      ? `${roleId}:${meta.poolId}:${explicitId}`
      : `${roleId}:${meta.poolId}:${pulledAt}:${itemName}:${occurrence}`;

    const parsedLevel = Number.parseInt(String(row.level ?? 0), 10);
    const level = Number.isFinite(parsedLevel) ? Math.max(0, Math.min(10, parsedLevel)) : 0;

    normalized.push({
      id,
      roleId,
      poolId: meta.poolId,
      poolTypeName: silverPoolName(meta.poolId, String(row.pool_type_name ?? "")),
      itemTypeName: String(row.item_type_name ?? "").trim(),
      itemName,
      level,
      pulledAt,
      seq,
      occurrence,
      importedAt,
    });
  }

  // Return newest-first (matches DB listing order)
  return normalized.reverse();
}

export function extractGachaPageSession(
  html: string,
  finalUrl: string
): { accessToken: string; listUrl: string } {
  try {
    const parsed = new URL(finalUrl);
    const resultCode = (parsed.searchParams.get("result") || "").trim();
    if (resultCode && resultCode !== "success") {
      throw new Error(GACHA_ERROR_MESSAGES[resultCode] ?? `破幕记录验证失败（${resultCode}）。`);
    }
  } catch (err) {
    if (err instanceof Error && !err.message.includes("Invalid URL")) {
      throw err;
    }
  }

  const tokenMatch = html.match(/window\.GACHA_ACCESS_TOKEN\s*=\s*["']([^"']*)["']/);
  const accessToken = (tokenMatch?.[1] || "").trim();
  if (!accessToken) {
    throw new Error("破幕链接已失效或未返回访问令牌，请在游戏内重新打开该卡池的破幕记录。");
  }

  const listMatch = html.match(/window\.GACHA_LIST_URL\s*=\s*["']([^"']*)["']/);
  const listUrl = (listMatch?.[1] || "/server/index.php/gacha/get_list").trim();

  return { accessToken, listUrl };
}

async function readResponseTextWithLimit(resp: Response, maxBytes: number): Promise<string> {
  const declared = resp.headers.get("content-length");
  if (declared && /^\d+$/.test(declared.trim())) {
    const n = Number(declared.trim());
    if (Number.isFinite(n) && n > maxBytes) {
      await resp.body?.cancel().catch(() => {});
      throw new Error(`破幕记录上游响应体积超出安全上限（>${maxBytes} 字节）。`);
    }
  }

  if (!resp.body) {
    const buf = Buffer.from(await resp.arrayBuffer());
    if (buf.byteLength > maxBytes) {
      throw new Error(`破幕记录上游响应体积超出安全上限（>${maxBytes} 字节）。`);
    }
    return buf.toString("utf8");
  }

  const reader = resp.body.getReader();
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
        throw new Error(`破幕记录上游响应体积超出安全上限（>${maxBytes} 字节）。`);
      }
      chunks.push(Buffer.from(value.buffer, value.byteOffset, value.byteLength));
    }
  } finally {
    reader.releaseLock();
  }
  return Buffer.concat(chunks, total).toString("utf8");
}

function isAllowedSilverHttpsUrl(url: URL): boolean {
  if (url.protocol !== "https:") return false;
  if (url.username || url.password) return false;
  if (url.port && url.port !== "443") return false;
  return isAllowedSilverGachaHost(url.hostname);
}

/**
 * Fetches all pages of pull records for a single signed `/gacha/redirect?...` URL.
 */
export async function fetchSilverPoolPulls(
  redirectUrl: string,
  options?: SilverFetchOptions
): Promise<{ roleId: string; poolId: number; poolName: string; pulls: SilverPullRecord[] }> {
  const parsed = parseAllowedSilverRedirectUrl(redirectUrl);
  if (!parsed) {
    throw new Error("无效的白银之城破幕记录链接（仅允许官方 gacha/redirect HTTPS 链接）。");
  }

  const fetchImpl = options?.fetchImpl ?? fetch;
  const timeoutMs = options?.timeoutMs ?? 20_000;

  let currentUrl = parsed.url;
  let redirectResp!: Response;
  for (let hop = 0; hop <= MAX_SILVER_REDIRECT_HOPS; hop += 1) {
    if (!isAllowedSilverHttpsUrl(currentUrl)) {
      throw new Error("破幕记录重定向目标不在官方域名白名单内。");
    }
    redirectResp = await fetchImpl(currentUrl.toString(), {
      method: "GET",
      redirect: "manual",
      signal: AbortSignal.timeout(timeoutMs),
      headers: {
        "User-Agent":
          "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36",
        Accept: "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
      },
    });

    if (redirectResp.status >= 300 && redirectResp.status < 400) {
      const location = redirectResp.headers.get("location");
      await redirectResp.body?.cancel().catch(() => {});
      if (!location) {
        throw new Error(`破幕记录重定向响应缺少 Location（HTTP ${redirectResp.status}）。`);
      }
      if (hop >= MAX_SILVER_REDIRECT_HOPS) {
        throw new Error("破幕记录重定向次数过多。");
      }
      let nextUrl: URL;
      try {
        nextUrl = new URL(location, currentUrl);
      } catch {
        throw new Error("破幕记录重定向目标 URL 无效。");
      }
      if (!isAllowedSilverHttpsUrl(nextUrl)) {
        throw new Error("破幕记录重定向目标不在官方域名白名单内。");
      }
      currentUrl = nextUrl;
      continue;
    }
    break;
  }

  if (!redirectResp.ok) {
    await redirectResp.body?.cancel().catch(() => {});
    throw new Error(`破幕记录页面返回 HTTP ${redirectResp.status}。`);
  }

  const finalUrlStr = redirectResp.url || currentUrl.toString();
  const finalUrl = new URL(finalUrlStr);
  if (!isAllowedSilverHttpsUrl(finalUrl)) {
    await redirectResp.body?.cancel().catch(() => {});
    throw new Error("破幕记录重定向目标不在官方域名白名单内。");
  }

  const html = await readResponseTextWithLimit(redirectResp, MAX_SILVER_HTML_BYTES);
  const { accessToken, listUrl } = extractGachaPageSession(html, finalUrlStr);

  const listEndpoint = new URL(listUrl, finalUrl.origin);
  if (!isAllowedSilverHttpsUrl(listEndpoint)) {
    throw new Error("破幕记录列表接口不在官方域名白名单内。");
  }

  const allRows: RawGachaLogRow[] = [];
  let page = 1;
  let totalPages = 1;
  let cursor = "";
  const seenCursors = new Set<string>();

  while (page <= totalPages && page <= MAX_GACHA_PAGES) {
    const pageUrl = new URL(listEndpoint.toString());
    pageUrl.searchParams.set("page", String(page));
    pageUrl.searchParams.set("cursor", cursor);
    pageUrl.searchParams.set("t", String(Date.now()));

    const apiResp = await fetchImpl(pageUrl.toString(), {
      method: "GET",
      redirect: "manual",
      signal: AbortSignal.timeout(timeoutMs),
      headers: {
        Authorization: `Bearer ${accessToken}`,
        Accept: "application/json",
      },
    });

    if (apiResp.status >= 300 && apiResp.status < 400) {
      await apiResp.body?.cancel().catch(() => {});
      throw new Error(`破幕记录接口返回非预期重定向（HTTP ${apiResp.status}）。`);
    }

    if (!apiResp.ok) {
      await apiResp.body?.cancel().catch(() => {});
      throw new Error(`破幕记录接口返回 HTTP ${apiResp.status}（第 ${page} 页）。`);
    }

    const rawApiText = await readResponseTextWithLimit(apiResp, MAX_SILVER_API_BYTES);
    const body = JSON.parse(rawApiText) as {
      code?: number;
      desc?: string;
      message?: string;
      data?: {
        total_page?: number | string;
        next_cursor?: string | number;
        log_data?: RawGachaLogRow[];
      };
    };

    if (body.code !== 0 || !body.data) {
      const codeKey = String(body.desc || body.message || "").trim();
      throw new Error(
        GACHA_ERROR_MESSAGES[codeKey] ||
          codeKey ||
          `破幕记录接口返回异常（code=${String(body.code)}）。`
      );
    }

    const rows = Array.isArray(body.data.log_data) ? body.data.log_data : [];
    if (page === 1) {
      const parsedTotal = Number.parseInt(String(body.data.total_page ?? 1), 10);
      totalPages = Number.isFinite(parsedTotal) && parsedTotal > 0 ? parsedTotal : 1;
    }

    if (allRows.length + rows.length > MAX_TOTAL_SILVER_ROWS) {
      allRows.push(...rows.slice(0, MAX_TOTAL_SILVER_ROWS - allRows.length));
      break;
    }
    allRows.push(...rows);
    if (rows.length === 0 || page >= totalPages) {
      break;
    }

    const nextCursor =
      body.data.next_cursor !== undefined && body.data.next_cursor !== null
        ? String(body.data.next_cursor)
        : "";
    if (nextCursor && seenCursors.has(nextCursor)) {
      break;
    }
    if (nextCursor) {
      seenCursors.add(nextCursor);
    }
    cursor = nextCursor;
    page += 1;
  }

  const pulls = normalizeSilverRawRows(allRows, {
    roleId: parsed.roleId,
    poolId: parsed.poolId,
  });
  const poolName = pulls[0]?.poolTypeName || silverPoolName(parsed.poolId);

  return {
    roleId: parsed.roleId,
    poolId: parsed.poolId,
    poolName,
    pulls,
  };
}

function validateSilverPulls(
  rawPulls: unknown
): { ok: true; pulls: SilverPullRecord[] } | { ok: false; error: string } {
  if (!Array.isArray(rawPulls)) {
    return { ok: false, error: "pulls must be an array" };
  }
  if (rawPulls.length > MAX_PULLS_BATCH) {
    return { ok: false, error: `pulls exceeds maximum batch size (${MAX_PULLS_BATCH})` };
  }

  const normalized: SilverPullRecord[] = [];
  for (let i = 0; i < rawPulls.length; i += 1) {
    const item = rawPulls[i];
    if (!isPlainObject(item)) {
      return { ok: false, error: `pulls[${i}] must be an object` };
    }
    if (!isValidNonEmptyString(item.id, MAX_ID_LEN)) {
      return { ok: false, error: `pulls[${i}].id must be a non-empty string` };
    }
    if (!isValidNonEmptyString(item.roleId, MAX_ROLE_ID_LEN)) {
      return { ok: false, error: `pulls[${i}].roleId must be a non-empty string` };
    }
    if (!isValidIntInRange(item.poolId, 0, 1_000_000)) {
      return { ok: false, error: `pulls[${i}].poolId must be a non-negative integer` };
    }
    if (!isValidNonEmptyString(item.itemName, 200)) {
      return { ok: false, error: `pulls[${i}].itemName must be a non-empty string` };
    }
    if (!isValidIntInRange(item.level, 0, 10)) {
      return { ok: false, error: `pulls[${i}].level must be an integer between 0 and 10` };
    }
    if (!isValidDateString(item.pulledAt)) {
      return { ok: false, error: `pulls[${i}].pulledAt must be a valid date/time string` };
    }
    if (item.seq !== undefined && !isValidIntInRange(item.seq, 1, 1_000_000)) {
      return { ok: false, error: `pulls[${i}].seq must be a positive integer` };
    }
    if (item.occurrence !== undefined && !isValidIntInRange(item.occurrence, 1, 1_000_000)) {
      return { ok: false, error: `pulls[${i}].occurrence must be a positive integer` };
    }
    if (
      !isValidOptionalString(item.poolTypeName, 120) ||
      !isValidOptionalString(item.itemTypeName, 120) ||
      !isValidOptionalString(item.importedAt, 64)
    ) {
      return { ok: false, error: `pulls[${i}] contains invalid string metadata` };
    }

    normalized.push({
      id: item.id.trim(),
      roleId: item.roleId.trim(),
      poolId: item.poolId,
      poolTypeName:
        typeof item.poolTypeName === "string" && item.poolTypeName.trim()
          ? item.poolTypeName.trim()
          : silverPoolName(item.poolId),
      itemTypeName: typeof item.itemTypeName === "string" ? item.itemTypeName.trim() : "",
      itemName: item.itemName.trim(),
      level: item.level,
      pulledAt: item.pulledAt.trim(),
      seq: typeof item.seq === "number" ? item.seq : 1,
      occurrence: typeof item.occurrence === "number" ? item.occurrence : 1,
      importedAt: typeof item.importedAt === "string" ? item.importedAt : "",
    });
  }

  return { ok: true, pulls: normalized };
}

export function registerSilverRoutes(
  app: FastifyInstance,
  config: AppConfig,
  db: RelayDatabase,
  options?: SilverFetchOptions
): void {
  app.get<{ Querystring: { roleId?: string } }>("/api/silver/sync", async (req, reply) => {
    const parsedRole = parseOptionalRoleId(req.query?.roleId);
    if (!parsedRole.ok) {
      return reply.code(400).send({ error: parsedRole.error });
    }
    const pulls = db.listSilverPulls(parsedRole.value);
    return {
      pulls,
      stats: {
        pullCount: pulls.length,
      },
    };
  });

  app.post<{ Body: { pulls?: unknown } }>(
    "/api/silver/sync/pulls",
    { bodyLimit: 15 * 1024 * 1024 },
    async (req, reply) => {
      if (!isPlainObject(req.body)) {
        return reply.code(400).send({ error: "Request body must be a JSON object" });
      }
      const validated = validateSilverPulls(req.body.pulls);
      if (!validated.ok) {
        return reply.code(400).send({ error: validated.error });
      }
      const { added, total } = db.mergeSilverPulls(validated.pulls);
      return { ok: true, added, total };
    }
  );

  app.post<{ Body: { pulls?: unknown } }>(
    "/api/silver/sync",
    { bodyLimit: 20 * 1024 * 1024 },
    async (req, reply) => {
      if (!isPlainObject(req.body)) {
        return reply.code(400).send({ error: "Request body must be a JSON object" });
      }
      let validPulls: SilverPullRecord[] | undefined;
      if (req.body.pulls !== undefined) {
        const validated = validateSilverPulls(req.body.pulls);
        if (!validated.ok) {
          return reply.code(400).send({ error: validated.error });
        }
        validPulls = validated.pulls;
      }

      const result = validPulls
        ? db.mergeSilverPulls(validPulls)
        : { added: 0, total: db.countSilverPulls() };
      return {
        ok: true,
        pullsAdded: result.added,
        pullsTotal: result.total,
      };
    }
  );

  let scanLocalInFlight: Promise<{
    ok: true;
    discoveredCount: number;
    poolResults: SilverLocalPoolScanResult[];
    pulls: SilverPullRecord[];
    pullsAdded: number;
    pullsTotal: number;
    message?: string;
  }> | null = null;

  // Read-only status of Windows PC node's local Silver Palace log directory (never leaks ticket/sign)
  app.get("/api/silver/local-status", async () => {
    const logDir = config.silverPalaceLogDir ?? null;
    if (!logDir || !fs.existsSync(logDir)) {
      return {
        available: false,
        logDirConfigured: Boolean(logDir),
        discoveredPools: [],
        storedPullCount: db.countSilverPulls(),
      };
    }
    const discovered = await scanSilverPalaceLogDirAsync(logDir);
    return {
      available: true,
      logDirConfigured: true,
      discoveredPools: discovered.map((item) => ({
        poolId: item.poolId,
        poolName: item.poolName,
        roleId: item.roleId,
        timestamp: item.timestamp,
        sourceFile: item.sourceFile,
      })),
      storedPullCount: db.countSilverPulls(),
    };
  });

  // Scans local `cef3*.log`, fetches all discovered pools from official API, merges into DB, and returns pulls
  app.post("/api/silver/scan-local", async (_req, reply) => {
    const logDir = config.silverPalaceLogDir ?? null;
    if (!logDir || !fs.existsSync(logDir)) {
      return reply.code(404).send({
        error:
          "当前节点未检测到《白银之城》日志目录，请确认游戏已安装或在电脑节点配置 SILVER_PALACE_LOG_DIR。",
      });
    }

    if (scanLocalInFlight) {
      return scanLocalInFlight;
    }

    const task = (async () => {
      const discovered = await scanSilverPalaceLogDirAsync(logDir);
      if (discovered.length === 0) {
        return {
          ok: true as const,
          discoveredCount: 0,
          poolResults: [] as SilverLocalPoolScanResult[],
          pulls: db.listSilverPulls(),
          pullsAdded: 0,
          pullsTotal: db.countSilverPulls(),
          message: "日志中未找到破幕记录链接，请先在游戏内打开各卡池的「破幕记录」页面后再试。",
        };
      }

      const poolResults: SilverLocalPoolScanResult[] = [];
      let totalAdded = 0;

      for (const item of discovered) {
        try {
          const fetched = await fetchSilverPoolPulls(item.url, options);
          const merged = db.mergeSilverPulls(fetched.pulls);
          totalAdded += merged.added;
          poolResults.push({
            poolId: item.poolId,
            poolName: fetched.poolName || item.poolName,
            roleId: fetched.roleId,
            timestamp: item.timestamp,
            status: "ok",
            fetched: fetched.pulls.length,
            added: merged.added,
          });
        } catch (err) {
          const message = err instanceof Error ? err.message : String(err);
          poolResults.push({
            poolId: item.poolId,
            poolName: item.poolName,
            roleId: item.roleId,
            timestamp: item.timestamp,
            status: "error",
            fetched: 0,
            added: 0,
            error: message,
          });
        }
      }

      const allPulls = db.listSilverPulls();
      const okCount = poolResults.filter((r) => r.status === "ok").length;
      let message: string | undefined;
      if (okCount === 0) {
        message =
          allPulls.length > 0
            ? `cef3.log 中的一次性票据已被游戏消费，已直接同步电脑节点已存档的 ${allPulls.length} 条记录；获取最新抽卡请先在电脑运行 silver-capture.ps1。`
            : "官方破幕票据为一次性用完即焚，无法事后重放 cef3.log；请先在电脑运行 server/scripts/silver-capture.ps1 抓取，再在手机点击同步。";
      }
      return {
        ok: true as const,
        discoveredCount: discovered.length,
        poolResults,
        pulls: allPulls,
        pullsAdded: totalAdded,
        pullsTotal: allPulls.length,
        ...(message ? { message } : {}),
      };
    })().finally(() => {
      if (scanLocalInFlight === task) {
        scanLocalInFlight = null;
      }
    });

    scanLocalInFlight = task;
    return task;
  });
}
