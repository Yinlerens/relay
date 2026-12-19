import fs from "node:fs";
import os from "node:os";
import path from "node:path";

export type AcpPermissionPolicy = "auto_once" | "auto_always" | "reject";

export interface AgentProfile {
  id: string;
  name: string;
  subtitle: string;
  icon: string;
  accent: string;
  command: string;
  args: string[];
  env?: Record<string, string>;
  defaultModelId?: string;
}

export interface AppConfig {
  host: string;
  port: number;
  relayToken: string;
  allowUnauthenticated?: boolean;
  allowedOrigins?: string[];
  acpPermissionPolicy?: AcpPermissionPolicy;
  allowedCwdRoots?: string[];
  allowPrivateBarkUrl?: boolean;
  swarmMaxWorkers?: number;
  quotaTzOffsetMinutes?: number;
  dataDir: string;
  uploadsDir: string;
  dbPath: string;
  agentsConfigPath: string;
  defaultCwd: string;
  homeDir: string;
  stUrl: string;
  stPublicUrl: string;
  tavernProfileDir: string;
  tavernAuthPath: string;
  tavernEnabled: boolean;
  tavernMaxPages?: number;
  stDataDir?: string | null;
  tgDir?: string;
  tgEnabled?: boolean;
  tgCacheMaxBytes?: number;
  tgDownloadPoolSize?: number;
  tgStoryboardCacheMaxBytes?: number;
  tgBackgroundFillMaxBytes?: number;
  tgBackgroundFillEnabled?: boolean;
  silverPalaceLogDir?: string | null;
}

export function isLoopbackHost(host: string | undefined): boolean {
  const normalized = (host || "").trim().toLowerCase().replace(/^\[|\]$/g, "");
  if (!normalized) return false;
  if (normalized === "localhost" || normalized === "::1" || normalized === "0:0:0:0:0:0:0:1") {
    return true;
  }
  const v4 = normalized.startsWith("::ffff:") ? normalized.slice(7) : normalized;
  return /^127(?:\.(?:25[0-5]|2[0-4]\d|1?\d?\d)){3}$/.test(v4);
}

export function parseAcpPermissionPolicy(raw: string | undefined): AcpPermissionPolicy {
  const normalized = (raw || "").trim().toLowerCase();
  if (normalized === "auto_once") return "auto_once";
  if (normalized === "reject") return "reject";
  return "auto_always";
}

export function parsePort(raw: string | undefined, fallback = 18660): number {
  const value = (raw ?? String(fallback)).trim();
  if (!/^\d+$/.test(value)) {
    throw new Error(`Invalid PORT value: "${raw ?? ""}" (must be an integer between 0 and 65535)`);
  }
  const port = Number.parseInt(value, 10);
  if (!Number.isSafeInteger(port) || port < 0 || port > 65535) {
    throw new Error(`Invalid PORT value: ${port} (must be between 0 and 65535)`);
  }
  return port;
}

function parseBoolEnv(raw: string | undefined, defaultValue: boolean): boolean {
  if (raw === undefined || raw.trim() === "") return defaultValue;
  const v = raw.trim().toLowerCase();
  if (["1", "true", "yes", "on"].includes(v)) return true;
  if (["0", "false", "no", "off"].includes(v)) return false;
  return defaultValue;
}

function parseListEnv(raw: string | undefined): string[] {
  if (!raw || !raw.trim()) return [];
  return raw
    .split(/[,\n;]/)
    .map((s) => s.trim())
    .filter(Boolean);
}

export function loadConfig(): AppConfig {
  const dataDir = path.resolve(process.env.DATA_DIR || "./data");
  const uploadsDir = path.join(dataDir, "uploads");
  const defaultCwd = path.resolve(
    process.env.DEFAULT_CWD || path.join(os.homedir(), "workspace")
  );
  const agentsConfigPath = path.resolve(
    process.env.AGENTS_CONFIG || "./agents.json"
  );

  fs.mkdirSync(dataDir, { recursive: true });
  fs.mkdirSync(uploadsDir, { recursive: true });
  fs.mkdirSync(defaultCwd, { recursive: true });

  if (!fs.existsSync(agentsConfigPath)) {
    const exampleCandidates = [
      path.resolve("./agents.example.json"),
      path.resolve(path.dirname(agentsConfigPath), "agents.example.json"),
    ];
    for (const candidate of exampleCandidates) {
      if (fs.existsSync(candidate)) {
        fs.copyFileSync(candidate, agentsConfigPath);
        break;
      }
    }
  }

  const host = (process.env.HOST || "127.0.0.1").trim() || "127.0.0.1";
  const port = parsePort(process.env.PORT, 18660);
  const relayToken = (process.env.RELAY_TOKEN || "").trim();
  const allowUnauthenticated = parseBoolEnv(process.env.RELAY_ALLOW_UNAUTHENTICATED, false);

  if (!relayToken) {
    if (!allowUnauthenticated) {
      throw new Error(
        "RELAY_TOKEN must be configured (set RELAY_ALLOW_UNAUTHENTICATED=1 on a loopback HOST only for local development)"
      );
    }
    if (!isLoopbackHost(host)) {
      throw new Error(
        `RELAY_ALLOW_UNAUTHENTICATED=1 is not permitted on non-loopback HOST (${host}); configure RELAY_TOKEN`
      );
    }
  }

  const allowedOrigins = parseListEnv(process.env.RELAY_ALLOWED_ORIGINS);
  const acpPermissionPolicy = parseAcpPermissionPolicy(process.env.RELAY_ACP_PERMISSION_POLICY);
  const allowedCwdRoots = parseListEnv(process.env.RELAY_ALLOWED_CWD_ROOTS).map((p) =>
    path.resolve(p)
  );
  const allowPrivateBarkUrl = parseBoolEnv(process.env.RELAY_ALLOW_PRIVATE_BARK, false);

  const rawMaxWorkers = Number.parseInt(process.env.RELAY_SWARM_MAX_WORKERS || "16", 10);
  const swarmMaxWorkers = Number.isFinite(rawMaxWorkers)
    ? Math.min(64, Math.max(1, rawMaxWorkers))
    : 16;

  let quotaTzOffsetMinutes: number | undefined;
  if (process.env.RELAY_QUOTA_TZ_OFFSET_MINUTES?.trim()) {
    const parsedTz = Number.parseInt(process.env.RELAY_QUOTA_TZ_OFFSET_MINUTES.trim(), 10);
    if (Number.isFinite(parsedTz) && parsedTz >= -720 && parsedTz <= 840) {
      quotaTzOffsetMinutes = parsedTz;
    }
  }

  const stUrl = (process.env.ST_URL || "http://127.0.0.1:8000").replace(/\/+$/, "");
  const stPublicUrl = (process.env.ST_PUBLIC_URL || stUrl).replace(/\/+$/, "");
  const tavernProfileDir = path.join(dataDir, "tavern-profile");
  const tavernAuthPath = path.join(dataDir, "tavern-auth.enc.json");
  const tavernEnabled = parseBoolEnv(process.env.TAVERN_ENABLED, true);
  const rawMaxPages = Number.parseInt(process.env.TAVERN_MAX_PAGES || "4", 10);
  const tavernMaxPages = Number.isFinite(rawMaxPages)
    ? Math.min(6, Math.max(1, rawMaxPages))
    : 4;
  const rawStDataDir = (process.env.ST_DATA_DIR || "").trim();
  let stDataDir: string | null = null;
  if (rawStDataDir) {
    stDataDir = path.resolve(rawStDataDir);
  } else if (fs.existsSync("/opt/sillytavern/data")) {
    stDataDir = "/opt/sillytavern/data";
  }

  const tgDir = path.join(dataDir, "tg");
  fs.mkdirSync(tgDir, { recursive: true });
  const tgEnabled = parseBoolEnv(process.env.TG_ENABLED, true);
  const rawCacheGb = Number.parseFloat(process.env.TG_CACHE_MAX_GB || "40");
  const tgCacheMaxBytes =
    Number.isFinite(rawCacheGb) && rawCacheGb >= 1
      ? Math.round(rawCacheGb * 1024 * 1024 * 1024)
      : 40 * 1024 * 1024 * 1024;
  const rawPoolSize = Number.parseInt(process.env.TG_DOWNLOAD_POOL_SIZE || "12", 10);
  const tgDownloadPoolSize = Number.isFinite(rawPoolSize)
    ? Math.min(24, Math.max(2, rawPoolSize))
    : 12;
  const rawStoryboardGb = Number.parseFloat(process.env.TG_STORYBOARD_CACHE_MAX_GB || "2");
  const tgStoryboardCacheMaxBytes =
    Number.isFinite(rawStoryboardGb) && rawStoryboardGb >= 0.1
      ? Math.round(rawStoryboardGb * 1024 * 1024 * 1024)
      : 2 * 1024 * 1024 * 1024;
  const rawBgFillGb = Number.parseFloat(process.env.TG_BACKGROUND_FILL_MAX_GB || "2");
  const tgBackgroundFillMaxBytes =
    Number.isFinite(rawBgFillGb) && rawBgFillGb >= 0.1
      ? Math.round(rawBgFillGb * 1024 * 1024 * 1024)
      : 2 * 1024 * 1024 * 1024;
  const tgBackgroundFillEnabled = parseBoolEnv(process.env.TG_BACKGROUND_FILL_ENABLED, true);

  const rawSilverLogDir = (process.env.SILVER_PALACE_LOG_DIR || "").trim();
  let silverPalaceLogDir: string | null = null;
  if (rawSilverLogDir) {
    silverPalaceLogDir = path.resolve(rawSilverLogDir);
  } else if (process.platform === "win32") {
    const candidates = [
      "D:\\Program Files\\SilverPalaceGames\\Silver Palace\\SilverPalace\\Saved\\Logs",
      "C:\\Program Files\\SilverPalaceGames\\Silver Palace\\SilverPalace\\Saved\\Logs",
      "E:\\Program Files\\SilverPalaceGames\\Silver Palace\\SilverPalace\\Saved\\Logs",
    ];
    for (const candidate of candidates) {
      if (fs.existsSync(candidate)) {
        silverPalaceLogDir = candidate;
        break;
      }
    }
  }

  return {
    host,
    port,
    relayToken,
    allowUnauthenticated,
    allowedOrigins,
    acpPermissionPolicy,
    allowedCwdRoots,
    allowPrivateBarkUrl,
    swarmMaxWorkers,
    ...(quotaTzOffsetMinutes !== undefined ? { quotaTzOffsetMinutes } : {}),
    dataDir,
    uploadsDir,
    dbPath: path.join(dataDir, "relay.db"),
    agentsConfigPath,
    defaultCwd,
    homeDir: os.homedir(),
    stUrl,
    stPublicUrl,
    tavernProfileDir,
    tavernAuthPath,
    tavernEnabled,
    tavernMaxPages,
    stDataDir,
    tgDir,
    tgEnabled,
    tgCacheMaxBytes,
    tgDownloadPoolSize,
    tgStoryboardCacheMaxBytes,
    tgBackgroundFillMaxBytes,
    tgBackgroundFillEnabled,
    silverPalaceLogDir,
  };
}

export function validateAgentProfile(raw: unknown, index: number): AgentProfile {
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) {
    throw new Error(`agents.json[${index}] must be an object`);
  }
  const obj = raw as Record<string, unknown>;
  const id = typeof obj.id === "string" ? obj.id.trim() : "";
  const name = typeof obj.name === "string" ? obj.name.trim() : "";
  const command = typeof obj.command === "string" ? obj.command.trim() : "";

  if (!id) throw new Error(`agents.json[${index}].id must be a non-empty string`);
  if (!name) throw new Error(`agents.json[${index}].name must be a non-empty string`);
  if (!command) throw new Error(`agents.json[${index}].command must be a non-empty string`);
  if (!Array.isArray(obj.args) || !obj.args.every((item) => typeof item === "string")) {
    throw new Error(`agents.json[${index}].args must be an array of strings`);
  }

  let env: Record<string, string> | undefined;
  if (obj.env !== undefined) {
    if (!obj.env || typeof obj.env !== "object" || Array.isArray(obj.env)) {
      throw new Error(`agents.json[${index}].env must be a string map`);
    }
    env = {};
    for (const [k, v] of Object.entries(obj.env as Record<string, unknown>)) {
      if (typeof v !== "string") {
        throw new Error(`agents.json[${index}].env.${k} must be a string`);
      }
      env[k] = v;
    }
  }

  let defaultModelId: string | undefined;
  if (obj.defaultModelId !== undefined) {
    if (typeof obj.defaultModelId !== "string") {
      throw new Error(`agents.json[${index}].defaultModelId must be a string`);
    }
    if (obj.defaultModelId.trim()) {
      defaultModelId = obj.defaultModelId.trim();
    }
  }

  return {
    id,
    name,
    subtitle: typeof obj.subtitle === "string" ? obj.subtitle : "",
    icon: typeof obj.icon === "string" && obj.icon.trim() ? obj.icon.trim() : "terminal",
    accent: typeof obj.accent === "string" && obj.accent.trim() ? obj.accent.trim() : "indigo",
    command,
    args: [...obj.args],
    ...(env ? { env } : {}),
    ...(defaultModelId ? { defaultModelId } : {}),
  };
}

export function loadAgentProfiles(configPath: string): AgentProfile[] {
  if (!fs.existsSync(configPath)) {
    return [];
  }
  const raw = fs.readFileSync(configPath, "utf8");
  const parsed = JSON.parse(raw) as unknown;
  if (!Array.isArray(parsed)) {
    throw new Error("agents.json must be a JSON array");
  }
  const profiles: AgentProfile[] = [];
  const seenIds = new Set<string>();
  for (let i = 0; i < parsed.length; i += 1) {
    const profile = validateAgentProfile(parsed[i], i);
    if (seenIds.has(profile.id)) {
      throw new Error(`agents.json contains duplicate agent id: "${profile.id}"`);
    }
    seenIds.add(profile.id);
    profiles.push(profile);
  }
  return profiles;
}
