import { execFile } from "node:child_process";
import fs from "node:fs";
import path from "node:path";
import readline from "node:readline";
import { promisify } from "node:util";
import type { FastifyInstance } from "fastify";
import { buildSanitizedChildEnv } from "../acp/client.js";
import type { AppConfig } from "../config.js";

const execFileAsync = promisify(execFile);

const CACHE_TTL_MS = 30_000;
const AGY_TIMEOUT_MS = 15_000;
const CODEBUDDY_CONSOLE_URL = "https://copilot.tencent.com/console";
const CODEBUDDY_NOTE =
  "CodeBuddy CLI 不直接返回账户剩余总额度；此处精确统计本机累计/当月/今日消耗，可点下方前往控制台查看剩余总积分。";

export interface AntigravityQuotaBucket {
  id: string;
  name: string;
  description: string;
  window: string;
  remainingFraction: number;
  resetTime: string | null;
}

export interface AntigravityQuotaGroup {
  name: string;
  description: string;
  buckets: AntigravityQuotaBucket[];
}

export interface AntigravityQuotaInfo {
  available: boolean;
  error: string | null;
  description: string;
  remainingCredits: number;
  upgradeUri: string | null;
  groups: AntigravityQuotaGroup[];
}

export interface CodeBuddyModelSummary {
  modelId: string;
  credits: number;
  savedCredits: number;
  calls: number;
  totalTokens: number;
}

export interface CodeBuddyRateQuota {
  model: string;
  percent: number;
  resetAt: number;
}

export interface CodeBuddyQuotaInfo {
  available: boolean;
  error: string | null;
  todayCredits: number;
  monthCredits: number;
  totalCredits: number;
  totalSavedCredits: number;
  byModel: CodeBuddyModelSummary[];
  rateQuotas: CodeBuddyRateQuota[];
  consoleUrl: string;
  note: string;
}

export interface QuotaOverview {
  updatedAt: number;
  antigravity: AntigravityQuotaInfo;
  codebuddy: CodeBuddyQuotaInfo;
}

export interface CachedJsonlFileSummary {
  mtimeMs: number;
  size: number;
  totalCredits: number;
  totalSavedCredits: number;
  byModel: CodeBuddyModelSummary[];
  latestQuotas: Array<{ tsMs: number; quota: CodeBuddyRateQuota }>;
  datedCredits: Array<{ tsMs: number; credit: number }>;
}

export interface ScanCodeBuddyOptions {
  /**
   * Optional timezone offset from UTC in minutes (e.g. `480` for UTC+8).
   * Defaults to the host machine's local timezone.
   */
  tzOffsetMinutes?: number;
  /** Optional incremental per-file `(mtimeMs, size)` cache shared across scans. */
  fileCache?: Map<string, CachedJsonlFileSummary>;
}

function round4(n: number): number {
  return Math.round(n * 10_000) / 10_000;
}

/** Parse JSON from CLI stdout even if leading or trailing log lines are present. */
export function parseJsonFromStdout(stdout: string): Record<string, unknown> {
  const trimmed = stdout.trim();
  if (!trimmed) {
    throw new Error("Empty CLI output");
  }
  try {
    return JSON.parse(trimmed) as Record<string, unknown>;
  } catch {
    // Fallback: inspect lines starting with '{' or slice first '{' to last '}'
  }
  for (const line of trimmed.split(/\r?\n/)) {
    const candidate = line.trim();
    if (candidate.startsWith("{") && candidate.endsWith("}")) {
      try {
        return JSON.parse(candidate) as Record<string, unknown>;
      } catch {
        // continue
      }
    }
  }
  const firstBrace = trimmed.indexOf("{");
  const lastBrace = trimmed.lastIndexOf("}");
  if (firstBrace !== -1 && lastBrace > firstBrace) {
    return JSON.parse(trimmed.slice(firstBrace, lastBrace + 1)) as Record<string, unknown>;
  }
  throw new Error("Unable to locate JSON object in CLI output");
}

export function resolveAgyBinary(
  homeDir: string,
  platform: NodeJS.Platform = process.platform
): string {
  const localBin = path.join(homeDir, ".local", "bin");
  const names = platform === "win32" ? ["agy.exe", "agy.cmd", "agy.bat", "agy"] : ["agy"];
  for (const name of names) {
    const candidate = path.join(localBin, name);
    if (fs.existsSync(candidate)) {
      return candidate;
    }
  }
  return "agy";
}

function buildExecEnv(homeDir: string): NodeJS.ProcessEnv {
  const localBin = path.join(homeDir, ".local", "bin");
  const currentPath = process.env.PATH || "";
  const sep = path.delimiter;
  const nextPath = currentPath.includes(localBin) ? currentPath : `${localBin}${sep}${currentPath}`;
  return buildSanitizedChildEnv({ PATH: nextPath });
}

function execCliCommand(
  bin: string,
  args: string[],
  env: NodeJS.ProcessEnv
): Promise<{ stdout: string; stderr: string }> {
  const opts = {
    timeout: AGY_TIMEOUT_MS,
    env,
    maxBuffer: 2 * 1024 * 1024,
    windowsHide: true,
  };
  if (process.platform === "win32" && /\.(cmd|bat)$/i.test(bin)) {
    const comspec = process.env.ComSpec || "cmd.exe";
    return execFileAsync(comspec, ["/d", "/c", bin, ...args], opts);
  }
  return execFileAsync(bin, args, opts);
}

async function fetchAntigravityQuotas(homeDir: string): Promise<AntigravityQuotaInfo> {
  const bin = resolveAgyBinary(homeDir);
  const env = buildExecEnv(homeDir);

  try {
    const [usageResult, creditsResult] = await Promise.allSettled([
      execCliCommand(bin, ["-p", "/usage", "--output-format", "json"], env),
      execCliCommand(bin, ["-p", "/credits", "--output-format", "json"], env),
    ]);

    if (usageResult.status === "rejected") {
      throw usageResult.reason;
    }

    const usageJson = parseJsonFromStdout(usageResult.value.stdout);
    const usageData = ((usageJson.command as Record<string, unknown> | undefined)?.data ??
      {}) as Record<string, unknown>;

    const rawGroups = Array.isArray(usageData.groups)
      ? (usageData.groups as Array<Record<string, unknown>>)
      : [];

    const groups: AntigravityQuotaGroup[] = rawGroups.map((g) => {
      const rawBuckets = Array.isArray(g.buckets)
        ? (g.buckets as Array<Record<string, unknown>>)
        : [];
      const buckets: AntigravityQuotaBucket[] = rawBuckets.map((b) => ({
        id: String(b.id ?? ""),
        name: String(b.name ?? ""),
        description: String(b.description ?? ""),
        window: String(b.window ?? ""),
        remainingFraction:
          typeof b.remaining_fraction === "number" && Number.isFinite(b.remaining_fraction)
            ? b.remaining_fraction
            : typeof b.remainingFraction === "number" && Number.isFinite(b.remainingFraction)
              ? b.remainingFraction
              : 0,
        resetTime:
          typeof b.reset_time === "string"
            ? b.reset_time
            : typeof b.resetTime === "string"
              ? b.resetTime
              : null,
      }));

      return {
        name: String(g.name ?? ""),
        description: String(g.description ?? ""),
        buckets,
      };
    });

    let remainingCredits = 0;
    let upgradeUri: string | null = null;
    if (creditsResult.status === "fulfilled") {
      try {
        const creditsJson = parseJsonFromStdout(creditsResult.value.stdout);
        const creditsData = ((creditsJson.command as Record<string, unknown> | undefined)?.data ??
          {}) as Record<string, unknown>;
        if (
          typeof creditsData.remaining_credits === "number" &&
          Number.isFinite(creditsData.remaining_credits)
        ) {
          remainingCredits = creditsData.remaining_credits;
        }
        if (typeof creditsData.upgrade_uri === "string" && creditsData.upgrade_uri) {
          upgradeUri = creditsData.upgrade_uri;
        }
      } catch {
        // Non-fatal: keep defaults if /credits output could not be parsed
      }
    }

    return {
      available: true,
      error: null,
      description: String(usageData.description ?? ""),
      remainingCredits,
      upgradeUri,
      groups,
    };
  } catch (err) {
    return {
      available: false,
      error: err instanceof Error ? err.message : String(err),
      description: "",
      remainingCredits: 0,
      upgradeUri: null,
      groups: [],
    };
  }
}

function parseTimestampMs(raw: unknown): number {
  if (typeof raw === "number" && Number.isFinite(raw)) {
    return raw < 1e12 ? raw * 1000 : raw;
  }
  if (typeof raw === "string" && raw.trim()) {
    const asNum = Number(raw);
    if (Number.isFinite(asNum)) {
      return asNum < 1e12 ? asNum * 1000 : asNum;
    }
    const parsed = Date.parse(raw);
    if (Number.isFinite(parsed)) {
      return parsed;
    }
  }
  return 0;
}

function computePeriodBoundaries(
  nowMs: number,
  tzOffsetMinutes?: number
): { todayStartMs: number; monthStartMs: number } {
  if (typeof tzOffsetMinutes === "number" && Number.isFinite(tzOffsetMinutes)) {
    const offsetMs = tzOffsetMinutes * 60 * 1000;
    const shifted = new Date(nowMs + offsetMs);
    const todayStartMs =
      Date.UTC(shifted.getUTCFullYear(), shifted.getUTCMonth(), shifted.getUTCDate()) - offsetMs;
    const monthStartMs =
      Date.UTC(shifted.getUTCFullYear(), shifted.getUTCMonth(), 1) - offsetMs;
    return { todayStartMs, monthStartMs };
  }
  const local = new Date(nowMs);
  const todayStartMs = new Date(
    local.getFullYear(),
    local.getMonth(),
    local.getDate()
  ).getTime();
  const monthStartMs = new Date(local.getFullYear(), local.getMonth(), 1).getTime();
  return { todayStartMs, monthStartMs };
}

async function parseJsonlFileStream(
  filePath: string,
  mtimeMs: number,
  size: number
): Promise<CachedJsonlFileSummary> {
  let totalCredits = 0;
  let totalSavedCredits = 0;
  const modelMap = new Map<string, CodeBuddyModelSummary>();
  const quotaLatestMap = new Map<string, { tsMs: number; quota: CodeBuddyRateQuota }>();
  const datedCredits: Array<{ tsMs: number; credit: number }> = [];

  const stream = fs.createReadStream(filePath, { encoding: "utf8" });
  const rl = readline.createInterface({ input: stream, crlfDelay: Infinity });

  try {
    for await (const line of rl) {
      if (!line.trim()) continue;
      let obj: Record<string, unknown>;
      try {
        obj = JSON.parse(line) as Record<string, unknown>;
      } catch {
        continue;
      }
      const pd = obj.providerData as Record<string, unknown> | undefined;
      const rawUsage = pd?.rawUsage as Record<string, unknown> | undefined;
      if (!rawUsage || typeof rawUsage !== "object") continue;

      const tsMs = parseTimestampMs(obj.timestamp);
      const rawCredit =
        typeof rawUsage.credit === "number" && Number.isFinite(rawUsage.credit)
          ? rawUsage.credit
          : 0;
      const origCredit =
        typeof rawUsage.original_credit === "number" &&
        Number.isFinite(rawUsage.original_credit)
          ? rawUsage.original_credit
          : null;
      const saved = origCredit !== null ? Math.max(0, origCredit - rawCredit) : 0;
      const tokens =
        typeof rawUsage.total_tokens === "number" && Number.isFinite(rawUsage.total_tokens)
          ? rawUsage.total_tokens
          : 0;

      totalCredits += rawCredit;
      totalSavedCredits += saved;
      if (rawCredit !== 0 && tsMs > 0) {
        datedCredits.push({ tsMs, credit: rawCredit });
      }

      const firstCall = Array.isArray(rawUsage.model_calls)
        ? (rawUsage.model_calls[0] as Record<string, unknown> | undefined)
        : undefined;
      const modelId = String(pd?.requestModelId || firstCall?.model || "unknown");

      const prev = modelMap.get(modelId) || {
        modelId,
        credits: 0,
        savedCredits: 0,
        calls: 0,
        totalTokens: 0,
      };
      prev.credits = round4(prev.credits + rawCredit);
      prev.savedCredits = round4(prev.savedCredits + saved);
      prev.calls += 1;
      prev.totalTokens += tokens;
      modelMap.set(modelId, prev);

      const q = rawUsage.quota as Record<string, unknown> | undefined;
      if (q && typeof q === "object" && typeof q.model === "string" && q.model) {
        const resetAt = parseTimestampMs(q.reset_at ?? q.resetAt);
        const percent =
          typeof q.percent === "number" && Number.isFinite(q.percent) ? q.percent : 0;
        const existing = quotaLatestMap.get(q.model);
        if (!existing || tsMs >= existing.tsMs) {
          quotaLatestMap.set(q.model, {
            tsMs,
            quota: { model: q.model, percent, resetAt },
          });
        }
      }
    }
  } finally {
    rl.close();
    stream.destroy();
  }

  return {
    mtimeMs,
    size,
    totalCredits,
    totalSavedCredits,
    byModel: Array.from(modelMap.values()),
    latestQuotas: Array.from(quotaLatestMap.values()),
    datedCredits,
  };
}

/**
 * Asynchronously streams and aggregates CodeBuddy credit usage & rate quotas
 * from local project JSONL logs with optional `(mtimeMs, size)` incremental caching.
 */
export async function scanCodeBuddyQuotas(
  projectsDir: string,
  nowMs = Date.now(),
  options?: ScanCodeBuddyOptions
): Promise<CodeBuddyQuotaInfo> {
  try {
    const { todayStartMs, monthStartMs } = computePeriodBoundaries(
      nowMs,
      options?.tzOffsetMinutes
    );

    let todayCredits = 0;
    let monthCredits = 0;
    let totalCredits = 0;
    let totalSavedCredits = 0;

    const modelMap = new Map<string, CodeBuddyModelSummary>();
    const quotaLatestMap = new Map<string, { tsMs: number; quota: CodeBuddyRateQuota }>();
    const fileCache = options?.fileCache;
    const seenPaths = new Set<string>();

    let dirExists = false;
    try {
      const st = await fs.promises.stat(projectsDir);
      dirExists = st.isDirectory();
    } catch {
      dirExists = false;
    }

    if (dirExists) {
      const projEntries = await fs.promises.readdir(projectsDir, { withFileTypes: true });
      for (const entry of projEntries) {
        if (!entry.isDirectory()) continue;
        const projPath = path.join(projectsDir, entry.name);
        let files: fs.Dirent[];
        try {
          files = await fs.promises.readdir(projPath, { withFileTypes: true });
        } catch {
          continue;
        }
        for (const file of files) {
          if (!file.isFile() || !file.name.endsWith(".jsonl")) continue;
          const filePath = path.join(projPath, file.name);
          seenPaths.add(filePath);

          let stat: fs.Stats;
          try {
            stat = await fs.promises.stat(filePath);
          } catch {
            continue;
          }

          let summary = fileCache?.get(filePath);
          if (!summary || summary.mtimeMs !== stat.mtimeMs || summary.size !== stat.size) {
            summary = await parseJsonlFileStream(filePath, stat.mtimeMs, stat.size);
            fileCache?.set(filePath, summary);
          }

          totalCredits += summary.totalCredits;
          totalSavedCredits += summary.totalSavedCredits;

          for (const dc of summary.datedCredits) {
            if (dc.tsMs >= monthStartMs) monthCredits += dc.credit;
            if (dc.tsMs >= todayStartMs) todayCredits += dc.credit;
          }

          for (const m of summary.byModel) {
            const prev = modelMap.get(m.modelId) || {
              modelId: m.modelId,
              credits: 0,
              savedCredits: 0,
              calls: 0,
              totalTokens: 0,
            };
            prev.credits = round4(prev.credits + m.credits);
            prev.savedCredits = round4(prev.savedCredits + m.savedCredits);
            prev.calls += m.calls;
            prev.totalTokens += m.totalTokens;
            modelMap.set(m.modelId, prev);
          }

          for (const qEntry of summary.latestQuotas) {
            const existing = quotaLatestMap.get(qEntry.quota.model);
            if (!existing || qEntry.tsMs >= existing.tsMs) {
              quotaLatestMap.set(qEntry.quota.model, qEntry);
            }
          }
        }
      }

      if (fileCache) {
        for (const key of Array.from(fileCache.keys())) {
          if (!seenPaths.has(key)) {
            fileCache.delete(key);
          }
        }
      }
    }

    const byModel = Array.from(modelMap.values()).sort(
      (a, b) => b.credits - a.credits || b.calls - a.calls || b.totalTokens - a.totalTokens
    );
    const rateQuotas = Array.from(quotaLatestMap.values())
      .map((entry) => entry.quota)
      .sort((a, b) => a.model.localeCompare(b.model));

    return {
      available: true,
      error: null,
      todayCredits: round4(todayCredits),
      monthCredits: round4(monthCredits),
      totalCredits: round4(totalCredits),
      totalSavedCredits: round4(totalSavedCredits),
      byModel,
      rateQuotas,
      consoleUrl: CODEBUDDY_CONSOLE_URL,
      note: CODEBUDDY_NOTE,
    };
  } catch (err) {
    return {
      available: false,
      error: err instanceof Error ? err.message : String(err),
      todayCredits: 0,
      monthCredits: 0,
      totalCredits: 0,
      totalSavedCredits: 0,
      byModel: [],
      rateQuotas: [],
      consoleUrl: CODEBUDDY_CONSOLE_URL,
      note: CODEBUDDY_NOTE,
    };
  }
}

export interface QuotaRoutesOptions {
  fetchAntigravity?: (homeDir: string) => Promise<AntigravityQuotaInfo>;
}

export function registerQuotaRoutes(
  app: FastifyInstance,
  config: AppConfig,
  options?: QuotaRoutesOptions
): void {
  let cachedOverview: QuotaOverview | null = null;
  let cachedAt = 0;
  let inFlight: Promise<QuotaOverview> | null = null;
  const fileCache = new Map<string, CachedJsonlFileSummary>();
  const fetchAgy = options?.fetchAntigravity ?? fetchAntigravityQuotas;

  const computeOverview = async (): Promise<QuotaOverview> => {
    const now = Date.now();
    const codebuddyProjectsDir = path.join(config.homeDir, ".codebuddy", "projects");
    const [antigravity, codebuddy] = await Promise.all([
      fetchAgy(config.homeDir),
      scanCodeBuddyQuotas(codebuddyProjectsDir, now, {
        tzOffsetMinutes: config.quotaTzOffsetMinutes,
        fileCache,
      }),
    ]);

    const overview: QuotaOverview = {
      updatedAt: Date.now(),
      antigravity,
      codebuddy,
    };
    cachedOverview = overview;
    cachedAt = overview.updatedAt;
    return overview;
  };

  app.get<{ Querystring: { refresh?: string } }>("/api/quotas", async (req) => {
    const forceRefresh = req.query?.refresh === "1" || req.query?.refresh === "true";
    const now = Date.now();
    if (!forceRefresh && cachedOverview && now - cachedAt < CACHE_TTL_MS) {
      return cachedOverview;
    }

    if (inFlight) {
      return inFlight;
    }

    const promise = computeOverview();
    inFlight = promise;
    try {
      return await promise;
    } finally {
      if (inFlight === promise) {
        inFlight = null;
      }
    }
  });
}
