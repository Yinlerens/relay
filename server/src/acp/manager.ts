import crypto from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import type { AgentProfile, AppConfig } from "../config.js";
import type {
  MessageRecord,
  MessageStatus,
  RelayDatabase,
  SessionSummary,
} from "../db.js";
import { sendBarkNotification } from "../utils/bark.js";
import { cleanupUploadsByIds } from "../utils/uploads-cleanup.js";
import { AcpClient, type AcpPermissionAuditEntry } from "./client.js";
import { RelayEventBus, type WsEventEnvelope } from "./event-bus.js";
import type {
  AcpConfigOption,
  AcpConfigOptionChoice,
  AcpModeInfo,
  AcpModelInfo,
  AcpSessionLaunchOptions,
  AcpSlashCommand,
  AttachmentRef,
  ConfigValue,
  JsonRpcNotification,
  SwarmRole,
  ToolActivityItem,
  UsageStats,
} from "./types.js";

export { RelayEventBus, type WsEventEnvelope } from "./event-bus.js";

export type SessionLaunchHook = (
  session: SessionSummary,
  agent: AgentProfile
) => AcpSessionLaunchOptions | undefined;

export interface BeforePromptResult {
  prefixSystemNote?: string;
}

export type BeforePromptHook = (
  session: SessionSummary,
  input: { text: string; source: "user" | "swarm" }
) => BeforePromptResult | void;

export interface TurnFinishedEvent {
  sessionId: string;
  session: SessionSummary | null;
  assistantMessageId: string;
  content: string;
  thinking: string;
  status: MessageStatus;
  stopReason: string;
  error?: string;
  userCancelled: boolean;
}

export type TurnFinishedHook = (ev: TurnFinishedEvent) => void | Promise<void>;
export type SessionDeletedHook = (session: SessionSummary) => void | Promise<void>;

export interface SessionManagerOptions {
  eventBus?: RelayEventBus;
  cancelGraceMs?: number;
  onPermissionAudit?: (entry: AcpPermissionAuditEntry) => void;
  onError?: (err: Error, context: { source: string; sessionId?: string; agentId?: string }) => void;
}

interface WorkerEntry {
  sessionId: string;
  acpSessionId: string;
  agent: AgentProfile;
  client: AcpClient;
  usesConfigModel: boolean;
  idleTimer: NodeJS.Timeout | null;
}

interface PreparedPromptBlock {
  block: Record<string, unknown>;
  fallbackText?: string;
}

interface ActiveTurn {
  sessionId: string;
  cwd: string;
  assistantMessageId: string;
  content: string;
  thinking: string;
  attachments: AttachmentRef[];
  seenAttachmentHashes: Set<string>;
  toolCalls: ToolActivityItem[];
  usage: UsageStats | null;
  seenUsageIds: Set<string>;
  cancelled: boolean;
  userCancelled: boolean;
  acceptingUpdates: boolean;
  sawToolSinceLastText: boolean;
  lastFlushAt: number;
  cancelGraceTimer: NodeJS.Timeout | null;
}

const IDLE_TTL_MS = 30 * 60_000;
const MODEL_PROBE_TTL_MS = 10 * 60_000;
const DEFAULT_CANCEL_GRACE_MS = 10_000;
const MAX_TURN_IMAGES = 12;
const MAX_TURN_IMAGE_BYTES = 25 * 1024 * 1024;
const MAX_PROMPT_ATTACHMENTS = 16;
const MAX_PROMPT_ATTACHMENTS_TOTAL_BYTES = 50 * 1024 * 1024;

const IMAGE_EXT_TO_MIME: Record<string, string> = {
  ".png": "image/png",
  ".jpg": "image/jpeg",
  ".jpeg": "image/jpeg",
  ".webp": "image/webp",
  ".gif": "image/gif",
  ".bmp": "image/bmp",
};

const MIME_TO_IMAGE_EXT: Record<string, string> = {
  "image/png": ".png",
  "image/jpeg": ".jpg",
  "image/jpg": ".jpg",
  "image/webp": ".webp",
  "image/gif": ".gif",
  "image/bmp": ".bmp",
};

const SAFE_PROMPT_IMAGE_MIMES = new Set([
  "image/png",
  "image/jpeg",
  "image/jpg",
  "image/webp",
  "image/gif",
  "image/bmp",
]);

function httpError(statusCode: number, message: string): Error & { statusCode: number } {
  const err = new Error(message) as Error & { statusCode: number };
  err.statusCode = statusCode;
  return err;
}

function normalizeForPlatformCompare(p: string): string {
  const resolved = path.resolve(p);
  return process.platform === "win32" ? resolved.toLowerCase() : resolved;
}

function canonicalizeNearestExisting(targetPath: string): string {
  const resolved = path.resolve(targetPath);
  try {
    return fs.realpathSync(resolved);
  } catch {
    // Walk up until we find an existing ancestor so symlinked roots are still resolved.
    const pending: string[] = [];
    let current = resolved;
    while (true) {
      const parent = path.dirname(current);
      if (parent === current) {
        return resolved;
      }
      pending.unshift(path.basename(current));
      current = parent;
      try {
        const realAncestor = fs.realpathSync(current);
        return path.join(realAncestor, ...pending);
      } catch {
        // continue walking up
      }
    }
  }
}

export function isPathInsideDir(candidatePath: string, rootDir: string): boolean {
  const normRoot = normalizeForPlatformCompare(canonicalizeNearestExisting(rootDir));
  const normTarget = normalizeForPlatformCompare(canonicalizeNearestExisting(candidatePath));
  const rel = path.relative(normRoot, normTarget);
  return rel === "" || (!rel.startsWith("..") && !path.isAbsolute(rel));
}

const FORBIDDEN_SYSTEM_DIRS_POSIX = ["/etc", "/proc", "/sys", "/dev", "/boot"];
const FORBIDDEN_SYSTEM_DIRS_WIN = ["c:\\windows\\system32", "c:\\windows\\syswow64"];

export function resolveAndValidateCwd(rawCwd: string | undefined, config: AppConfig): string {
  const trimmed = (rawCwd ?? "").trim();
  if (trimmed.includes("\0")) {
    throw httpError(400, "Invalid cwd: contains null byte");
  }
  if (/^\\\\[?.]\\/.test(trimmed)) {
    throw httpError(400, "Invalid cwd: device paths are not allowed");
  }

  const resolved = trimmed
    ? path.isAbsolute(trimmed)
      ? path.resolve(trimmed)
      : path.resolve(config.defaultCwd, trimmed)
    : path.resolve(config.defaultCwd);

  const parsedRoot = path.parse(resolved).root;
  if (normalizeForPlatformCompare(resolved) === normalizeForPlatformCompare(parsedRoot)) {
    throw httpError(400, "Invalid cwd: filesystem root directory is not allowed");
  }

  const canonical = canonicalizeNearestExisting(resolved);
  const canonicalNorm = normalizeForPlatformCompare(canonical);
  const forbiddenDirs =
    process.platform === "win32" ? FORBIDDEN_SYSTEM_DIRS_WIN : FORBIDDEN_SYSTEM_DIRS_POSIX;
  for (const forbidden of forbiddenDirs) {
    const fNorm = normalizeForPlatformCompare(forbidden);
    if (canonicalNorm === fNorm || canonicalNorm.startsWith(`${fNorm}${path.sep}`)) {
      throw httpError(400, `Invalid cwd: system directory is not allowed (${resolved})`);
    }
  }

  if (config.allowedCwdRoots && config.allowedCwdRoots.length > 0) {
    const allowedRoots = [
      ...config.allowedCwdRoots,
      config.defaultCwd,
      path.join(config.dataDir, "worktrees"),
    ];
    const allowed = allowedRoots.some((root) => isPathInsideDir(canonical, root));
    if (!allowed) {
      throw httpError(400, "Invalid cwd: outside configured allowed workspace roots");
    }
  }

  return resolved;
}

export function roundCredits(value: number): number {
  return Math.round(value * 10_000) / 10_000;
}

export function resolvePreferredDefaultModelId(
  agent: Pick<AgentProfile, "id" | "defaultModelId">,
  availableModels: AcpModelInfo[],
  reportedModelId: string | null
): string | null {
  const configured = agent.defaultModelId?.trim();
  if (configured && availableModels.some((m) => m.modelId === configured)) {
    return configured;
  }
  if (agent.id === "codebuddy") {
    const exactFree = availableModels.find((m) => m.modelId === "hy4flash-free");
    if (exactFree) return exactFree.modelId;
    const anyFree = availableModels.find(
      (m) =>
        m.modelId.toLowerCase().endsWith("-free") ||
        Boolean(m.description?.toLowerCase().includes("x0.00"))
    );
    if (anyFree) return anyFree.modelId;
  }
  return reportedModelId ?? availableModels[0]?.modelId ?? null;
}

function syncModelConfigOption(
  configOptions: AcpConfigOption[],
  modelId: string | null
): AcpConfigOption[] {
  if (!modelId || configOptions.length === 0) return configOptions;
  let changed = false;
  const next = configOptions.map((opt) => {
    if (opt.id !== "model" || opt.currentValue === modelId) return opt;
    changed = true;
    return { ...opt, currentValue: modelId };
  });
  return changed ? next : configOptions;
}

/** Accumulate per-call CodeBuddy usage metadata onto an active turn with deduplication. */
export function accumulateUsageFromMeta(
  usage: UsageStats | null,
  seenUsageIds: Set<string>,
  meta: Record<string, unknown>
): UsageStats | null {
  const rawUsage = meta.usage;
  if (!rawUsage || typeof rawUsage !== "object") {
    return usage;
  }

  const dedupeKey = String(meta["codebuddy.ai/messageId"] || meta["codebuddy.ai/requestId"] || "").trim();
  if (dedupeKey) {
    if (seenUsageIds.has(dedupeKey)) {
      return usage;
    }
    seenUsageIds.add(dedupeKey);
  }

  const src = rawUsage as Record<string, unknown>;
  const acc: UsageStats = usage ? { ...usage } : {};
  let touched = false;

  const addInt = (
    targetKey: "inputTokens" | "outputTokens" | "cachedReadTokens" | "thoughtTokens" | "totalTokens",
    rawVal: unknown
  ) => {
    if (typeof rawVal === "number" && Number.isFinite(rawVal)) {
      acc[targetKey] = (acc[targetKey] ?? 0) + rawVal;
      touched = true;
    }
  };

  addInt("inputTokens", src.prompt_tokens);
  addInt("outputTokens", src.completion_tokens);
  addInt("cachedReadTokens", src.cache_read_input_tokens);
  addInt("thoughtTokens", src.completion_thinking_tokens);
  addInt("totalTokens", src.total_tokens);

  if (typeof src.credit === "number" && Number.isFinite(src.credit)) {
    acc.credits = roundCredits((acc.credits ?? 0) + src.credit);
    touched = true;
  }
  if (typeof src.original_credit === "number" && Number.isFinite(src.original_credit)) {
    acc.originalCredits = roundCredits((acc.originalCredits ?? 0) + src.original_credit);
    touched = true;
  }

  return touched ? acc : usage;
}

/** Merge ACP prompt result usage (e.g. agy) with accumulated turn usage (e.g. codebuddy credits). */
export function mergeUsageStats(
  resUsage: UsageStats | null,
  turnUsage: UsageStats | null
): UsageStats | null {
  if (!resUsage && !turnUsage) {
    return null;
  }
  const merged: UsageStats = turnUsage ? { ...turnUsage } : {};
  if (resUsage) {
    const keys: Array<keyof UsageStats> = [
      "inputTokens",
      "outputTokens",
      "cachedReadTokens",
      "thoughtTokens",
      "totalTokens",
      "credits",
      "originalCredits",
    ];
    for (const k of keys) {
      const val = resUsage[k];
      if (typeof val === "number" && Number.isFinite(val)) {
        merged[k] = val;
      }
    }
  }
  return Object.keys(merged).length > 0 ? merged : null;
}

function extractModels(raw: unknown): {
  currentModelId: string | null;
  availableModels: AcpModelInfo[];
} {
  const modelsObj = raw as Record<string, unknown> | undefined;
  const currentModelId =
    typeof modelsObj?.currentModelId === "string" ? modelsObj.currentModelId : null;
  const list = Array.isArray(modelsObj?.availableModels)
    ? (modelsObj!.availableModels as Array<Record<string, unknown>>)
    : [];
  const availableModels: AcpModelInfo[] = [];
  for (const item of list) {
    if (typeof item.modelId !== "string" || typeof item.name !== "string") continue;
    const desc =
      typeof item.description === "string"
        ? item.description
        : typeof (item._meta as Record<string, unknown> | undefined)?.credits === "string"
          ? String((item._meta as Record<string, unknown>).credits)
          : undefined;
    availableModels.push({
      modelId: item.modelId,
      name: item.name,
      ...(desc ? { description: desc } : {}),
    });
  }
  return { currentModelId, availableModels };
}

function extractModes(raw: unknown): {
  currentModeId: string | null;
  availableModes: AcpModeInfo[];
} {
  const modesObj = raw as Record<string, unknown> | undefined;
  const currentModeId =
    typeof modesObj?.currentModeId === "string" ? modesObj.currentModeId : null;
  const list = Array.isArray(modesObj?.availableModes)
    ? (modesObj!.availableModes as Array<Record<string, unknown>>)
    : [];
  const availableModes: AcpModeInfo[] = [];
  for (const item of list) {
    if (typeof item.id !== "string" || typeof item.name !== "string") continue;
    availableModes.push({
      id: item.id,
      name: item.name,
      ...(typeof item.description === "string" ? { description: item.description } : {}),
    });
  }
  return { currentModeId, availableModes };
}

export function extractConfigOptions(raw: unknown): AcpConfigOption[] {
  if (!Array.isArray(raw)) return [];
  const result: AcpConfigOption[] = [];
  for (const item of raw as Array<Record<string, unknown>>) {
    if (typeof item.id !== "string" || typeof item.name !== "string") continue;
    const type = item.type === "boolean" ? "boolean" : "select";
    const val = item.currentValue;
    const currentValue: ConfigValue =
      typeof val === "boolean" ? val : typeof val === "string" ? val : "";

    let options: AcpConfigOptionChoice[] | undefined;
    if (Array.isArray(item.options)) {
      const collected: Array<{
        value: string;
        name: string;
        description?: string;
        groupName?: string;
      }> = [];
      for (const entry of item.options as Array<Record<string, unknown>>) {
        if (!entry || typeof entry !== "object") continue;
        if (typeof entry.value === "string" && typeof entry.name === "string") {
          collected.push({
            value: String(entry.value),
            name: String(entry.name),
            ...(typeof entry.description === "string" ? { description: entry.description } : {}),
          });
        } else if (Array.isArray(entry.options)) {
          const groupName =
            typeof entry.name === "string" && entry.name.trim()
              ? entry.name.trim()
              : typeof entry.group === "string"
                ? entry.group.trim()
                : "";
          for (const sub of entry.options as Array<Record<string, unknown>>) {
            if (!sub || typeof sub !== "object") continue;
            if (typeof sub.value !== "string" || typeof sub.name !== "string") continue;
            collected.push({
              value: String(sub.value),
              name: String(sub.name),
              ...(typeof sub.description === "string" ? { description: sub.description } : {}),
              ...(groupName ? { groupName } : {}),
            });
          }
        }
      }

      const groupsPerName = new Map<string, Set<string>>();
      for (const c of collected) {
        if (!c.groupName) continue;
        let set = groupsPerName.get(c.name);
        if (!set) {
          set = new Set<string>();
          groupsPerName.set(c.name, set);
        }
        set.add(c.groupName);
      }

      options = collected.map((c) => {
        const duplicateAcrossGroups = Boolean(c.groupName && (groupsPerName.get(c.name)?.size ?? 0) > 1);
        const displayName = duplicateAcrossGroups && c.groupName ? `${c.name} (${c.groupName})` : c.name;
        const description =
          duplicateAcrossGroups || !c.groupName
            ? c.description
            : c.description
              ? `[${c.groupName}] ${c.description}`
              : c.groupName;
        return {
          value: c.value,
          name: displayName,
          ...(description ? { description } : {}),
        };
      });
    }

    result.push({
      id: item.id,
      name: item.name,
      ...(typeof item.description === "string" ? { description: item.description } : {}),
      ...(typeof item.category === "string" ? { category: item.category } : {}),
      type,
      currentValue,
      ...(options ? { options } : {}),
    });
  }
  return result;
}

export function extractEffectiveModels(
  rawModels: unknown,
  configOptions: AcpConfigOption[]
): {
  currentModelId: string | null;
  availableModels: AcpModelInfo[];
  usesConfigModel: boolean;
} {
  const direct = extractModels(rawModels);
  if (direct.availableModels.length > 0) {
    return { ...direct, usesConfigModel: false };
  }
  const modelOpt = configOptions.find(
    (c) => (c.id === "model" || c.category === "model") && (c.options?.length ?? 0) > 0
  );
  if (!modelOpt || !modelOpt.options) {
    return { ...direct, usesConfigModel: false };
  }
  const availableModels: AcpModelInfo[] = modelOpt.options.map((o) => ({
    modelId: o.value,
    name: o.name,
    ...(o.description ? { description: o.description } : {}),
  }));
  const currentModelId =
    typeof modelOpt.currentValue === "string" && modelOpt.currentValue
      ? modelOpt.currentValue
      : direct.currentModelId;
  return { currentModelId, availableModels, usesConfigModel: true };
}

function isMethodNotFoundError(err: unknown): boolean {
  const msg = err instanceof Error ? err.message : String(err);
  return msg.includes("-32601") || /method not found/i.test(msg);
}

async function applyModelOnClient(
  client: AcpClient,
  acpSessionId: string,
  modelId: string,
  preferConfigOption: boolean
): Promise<Record<string, unknown>> {
  if (preferConfigOption) {
    return client.setConfigOption(acpSessionId, "model", modelId);
  }
  try {
    return await client.setModel(acpSessionId, modelId);
  } catch (err) {
    if (!isMethodNotFoundError(err)) throw err;
    return client.setConfigOption(acpSessionId, "model", modelId);
  }
}

function extractCommands(raw: unknown): AcpSlashCommand[] {
  if (!Array.isArray(raw)) return [];
  const out: AcpSlashCommand[] = [];
  for (const item of raw as Array<Record<string, unknown>>) {
    if (typeof item.name !== "string") continue;
    const input = item.input as Record<string, unknown> | undefined;
    const hint =
      typeof input?.hint === "string"
        ? input.hint
        : typeof item.hint === "string"
          ? item.hint
          : undefined;
    out.push({
      name: item.name,
      description: typeof item.description === "string" ? item.description : "",
      ...(hint ? { hint } : {}),
    });
  }
  return out;
}

export class SessionManager {
  readonly eventBus: RelayEventBus;
  private readonly workers = new Map<string, WorkerEntry>();
  private readonly pendingWorkers = new Map<string, Promise<WorkerEntry>>();
  private readonly spawningClients = new Map<string, AcpClient>();
  private readonly activeClients = new Set<AcpClient>();
  private readonly loadingSessions = new Set<string>();
  private readonly deletedSessions = new Set<string>();
  private readonly startingTurns = new Set<string>();
  private readonly activeTurns = new Map<string, ActiveTurn>();
  private primaryLaunchHook: SessionLaunchHook | null = null;
  private readonly extraLaunchHooks = new Set<SessionLaunchHook>();
  private primaryBeforePromptHook: BeforePromptHook | null = null;
  private readonly extraBeforePromptHooks = new Set<BeforePromptHook>();
  private readonly turnFinishedListeners = new Set<TurnFinishedHook>();
  private readonly sessionDeletedListeners = new Set<SessionDeletedHook>();
  private readonly modelProbeCache = new Map<
    string,
    { models: AcpModelInfo[]; defaultModelId: string | null; fetchedAt: number }
  >();
  private readonly pendingModelProbes = new Map<
    string,
    Promise<{ agentId: string; models: AcpModelInfo[]; defaultModelId: string | null }>
  >();
  private readonly cancelGraceMs: number;
  private readonly onPermissionAudit?: (entry: AcpPermissionAuditEntry) => void;
  private readonly onError?: (
    err: Error,
    context: { source: string; sessionId?: string; agentId?: string }
  ) => void;
  private disposed = false;

  constructor(
    private readonly config: AppConfig,
    private readonly db: RelayDatabase,
    private agents: AgentProfile[],
    options?: SessionManagerOptions
  ) {
    this.eventBus = options?.eventBus ?? new RelayEventBus();
    this.cancelGraceMs =
      typeof options?.cancelGraceMs === "number" && options.cancelGraceMs > 0
        ? options.cancelGraceMs
        : DEFAULT_CANCEL_GRACE_MS;
    this.onPermissionAudit = options?.onPermissionAudit;
    this.onError = options?.onError;
  }

  private logError(
    err: unknown,
    context: { source: string; sessionId?: string; agentId?: string }
  ): void {
    const error = err instanceof Error ? err : new Error(String(err));
    if (this.onError) {
      try {
        this.onError(error, context);
        return;
      } catch {
        // fall through
      }
    }
    console.warn(
      `[SessionManager:${context.source}]`,
      context.sessionId ?? context.agentId ?? "",
      error.message
    );
  }

  setAgents(agents: AgentProfile[]): void {
    this.agents = agents;
  }

  getAgents(): AgentProfile[] {
    return this.agents;
  }

  hasAgent(agentId: string): boolean {
    return this.agents.some((a) => a.id === agentId);
  }

  getRunningSessionIds(): Set<string> {
    return new Set(this.activeTurns.keys());
  }

  isSessionRunning(sessionId: string): boolean {
    return this.activeTurns.has(sessionId);
  }

  subscribe(fn: (ev: WsEventEnvelope) => void): () => void {
    return this.eventBus.subscribe(fn);
  }

  setSessionLaunchHook(hook: SessionLaunchHook | null): void {
    this.primaryLaunchHook = hook;
  }

  addSessionLaunchHook(hook: SessionLaunchHook): () => void {
    this.extraLaunchHooks.add(hook);
    return () => {
      this.extraLaunchHooks.delete(hook);
    };
  }

  setBeforePromptHook(hook: BeforePromptHook | null): void {
    this.primaryBeforePromptHook = hook;
  }

  addBeforePromptHook(hook: BeforePromptHook): () => void {
    this.extraBeforePromptHooks.add(hook);
    return () => {
      this.extraBeforePromptHooks.delete(hook);
    };
  }

  onTurnFinished(hook: TurnFinishedHook): () => void {
    this.turnFinishedListeners.add(hook);
    return () => this.turnFinishedListeners.delete(hook);
  }

  onSessionDeleted(hook: SessionDeletedHook): () => void {
    this.sessionDeletedListeners.add(hook);
    return () => this.sessionDeletedListeners.delete(hook);
  }

  emitExternal(type: string, sessionId: string, payload: unknown): void {
    this.emit(type, sessionId, payload);
  }

  private emit(type: string, sessionId: string, payload: unknown): void {
    this.eventBus.emit(type, sessionId, payload);
  }

  private runSessionLaunchHooks(
    session: SessionSummary,
    agent: AgentProfile
  ): AcpSessionLaunchOptions | undefined {
    const hooks: SessionLaunchHook[] = [];
    if (this.primaryLaunchHook) hooks.push(this.primaryLaunchHook);
    for (const h of this.extraLaunchHooks) hooks.push(h);
    if (hooks.length === 0) return undefined;

    const mcpServers: NonNullable<AcpSessionLaunchOptions["mcpServers"]> = [];
    let meta: Record<string, unknown> | undefined;

    for (const hook of hooks) {
      const res = hook(session, agent);
      if (!res) continue;
      if (Array.isArray(res.mcpServers) && res.mcpServers.length > 0) {
        mcpServers.push(...res.mcpServers);
      }
      if (res.meta && Object.keys(res.meta).length > 0) {
        meta = { ...(meta ?? {}), ...res.meta };
      }
    }

    if (mcpServers.length === 0 && !meta) return undefined;
    return {
      ...(mcpServers.length > 0 ? { mcpServers } : {}),
      ...(meta ? { meta } : {}),
    };
  }

  private runBeforePromptHooks(
    session: SessionSummary,
    input: { text: string; source: "user" | "swarm" }
  ): BeforePromptResult | undefined {
    const hooks: BeforePromptHook[] = [];
    if (this.primaryBeforePromptHook) hooks.push(this.primaryBeforePromptHook);
    for (const h of this.extraBeforePromptHooks) hooks.push(h);
    if (hooks.length === 0) return undefined;

    const notes: string[] = [];
    for (const hook of hooks) {
      const res = hook(session, input);
      if (res?.prefixSystemNote && res.prefixSystemNote.trim()) {
        notes.push(res.prefixSystemNote);
      }
    }
    return notes.length > 0 ? { prefixSystemNote: notes.join("\n\n") } : undefined;
  }

  private notifyTurnFinished(ev: TurnFinishedEvent): void {
    for (const hook of this.turnFinishedListeners) {
      try {
        const res = hook(ev);
        if (res && typeof (res as Promise<void>).catch === "function") {
          (res as Promise<void>).catch((err) => {
            this.logError(err, { source: "turnFinishedHook", sessionId: ev.sessionId });
          });
        }
      } catch (err) {
        this.logError(err, { source: "turnFinishedHook", sessionId: ev.sessionId });
      }
    }
  }

  private async notifySessionDeleted(session: SessionSummary): Promise<void> {
    const pending: Promise<unknown>[] = [];
    for (const hook of this.sessionDeletedListeners) {
      try {
        const res = hook(session);
        if (res && typeof (res as Promise<void>).then === "function") {
          pending.push(res);
        }
      } catch {
        // ignore hook failure
      }
    }
    if (pending.length > 0) {
      await Promise.allSettled(pending);
    }
  }

  private findAgent(agentId: string): AgentProfile {
    const found = this.agents.find((a) => a.id === agentId);
    if (!found) {
      throw httpError(404, `Unknown agent: ${agentId}`);
    }
    return found;
  }

  async probeAgentModels(agentId: string): Promise<{
    agentId: string;
    models: AcpModelInfo[];
    defaultModelId: string | null;
  }> {
    const agent = this.findAgent(agentId);
    const now = Date.now();

    const fromDb = this.db.getLatestAgentModels(agent.id);
    if (fromDb && fromDb.models.length > 0) {
      const defaultModelId = resolvePreferredDefaultModelId(
        agent,
        fromDb.models,
        fromDb.defaultModelId
      );
      this.modelProbeCache.set(agent.id, {
        models: fromDb.models,
        defaultModelId,
        fetchedAt: now,
      });
      return {
        agentId: agent.id,
        models: fromDb.models,
        defaultModelId,
      };
    }

    const cached = this.modelProbeCache.get(agent.id);
    if (cached && now - cached.fetchedAt < MODEL_PROBE_TTL_MS) {
      return {
        agentId: agent.id,
        models: cached.models,
        defaultModelId: cached.defaultModelId,
      };
    }

    const inFlight = this.pendingModelProbes.get(agent.id);
    if (inFlight) {
      return inFlight;
    }

    const probePromise = (async () => {
      if (this.disposed) {
        throw httpError(503, "SessionManager is disposed");
      }
      const client = new AcpClient(agent.command, agent.args, agent.env, {
        permissionPolicy: this.config.acpPermissionPolicy,
        onPermissionAudit: this.onPermissionAudit,
        onError: (err) => this.logError(err, { source: "acpProbe", agentId: agent.id }),
        onExit: () => {
          this.activeClients.delete(client);
        },
      });
      this.activeClients.add(client);
      client.start(this.config.defaultCwd);
      try {
        await client.initialize();
        const res = await client.newSession(this.config.defaultCwd);
        const cfg = extractConfigOptions(res.configOptions);
        const extracted = extractEffectiveModels(res.models, cfg);
        const defaultModelId = resolvePreferredDefaultModelId(
          agent,
          extracted.availableModels,
          extracted.currentModelId
        );
        this.modelProbeCache.set(agent.id, {
          models: extracted.availableModels,
          defaultModelId,
          fetchedAt: Date.now(),
        });
        return {
          agentId: agent.id,
          models: extracted.availableModels,
          defaultModelId,
        };
      } finally {
        this.activeClients.delete(client);
        await client.dispose();
      }
    })();

    this.pendingModelProbes.set(agent.id, probePromise);
    try {
      return await probePromise;
    } finally {
      if (this.pendingModelProbes.get(agent.id) === probePromise) {
        this.pendingModelProbes.delete(agent.id);
      }
    }
  }

  private refreshIdleTimer(entry: WorkerEntry): void {
    if (entry.idleTimer) clearTimeout(entry.idleTimer);
    entry.idleTimer = setTimeout(() => {
      if (!this.activeTurns.has(entry.sessionId)) {
        const current = this.workers.get(entry.sessionId);
        if (current === entry) {
          this.workers.delete(entry.sessionId);
        }
        void entry.client.dispose();
      }
    }, IDLE_TTL_MS);
    entry.idleTimer.unref();
  }

  private spawnClient(sessionId: string, agent: AgentProfile, cwd: string): AcpClient {
    const client = new AcpClient(agent.command, agent.args, agent.env, {
      permissionPolicy: this.config.acpPermissionPolicy,
      onPermissionAudit: this.onPermissionAudit,
      onNotification: (msg) => this.handleNotification(sessionId, msg),
      onError: (err) => this.logError(err, { source: "acpClient", sessionId, agentId: agent.id }),
      onExit: () => {
        this.activeClients.delete(client);
        const w = this.workers.get(sessionId);
        if (w?.client === client) {
          if (w.idleTimer) clearTimeout(w.idleTimer);
          this.workers.delete(sessionId);
        }
      },
    });
    this.activeClients.add(client);
    client.start(cwd);
    return client;
  }

  private applySessionInitMetadata(
    sessionId: string,
    result: Record<string, unknown>,
    opts?: { preserveExistingModel?: boolean }
  ): void {
    const configOptions = extractConfigOptions(result.configOptions);
    const models = extractEffectiveModels(result.models, configOptions);
    const modes = extractModes(result.modes);

    const modeFromConfig = configOptions.find((c) => c.id === "mode")?.currentValue;
    const modelFromConfig = configOptions.find((c) => c.id === "model")?.currentValue;
    const existing = opts?.preserveExistingModel ? this.db.getSession(sessionId) : null;

    const patch: Parameters<RelayDatabase["updateSession"]>[1] = {};
    if (models.availableModels.length > 0) patch.availableModels = models.availableModels;
    if (!(opts?.preserveExistingModel && existing?.currentModelId)) {
      if (models.currentModelId) {
        patch.currentModelId = models.currentModelId;
      } else if (typeof modelFromConfig === "string" && modelFromConfig) {
        patch.currentModelId = modelFromConfig;
      }
    }

    if (modes.availableModes.length > 0) patch.availableModes = modes.availableModes;
    if (modes.currentModeId) {
      patch.currentModeId = modes.currentModeId;
    } else if (typeof modeFromConfig === "string" && modeFromConfig) {
      patch.currentModeId = modeFromConfig;
    }

    const effectiveModelId = existing?.currentModelId ?? patch.currentModelId ?? null;
    if (configOptions.length > 0) {
      patch.configOptions = syncModelConfigOption(configOptions, effectiveModelId);
    }
    this.db.updateSession(sessionId, patch);
  }

  private async ensureWorker(session: SessionSummary): Promise<WorkerEntry> {
    if (this.disposed || this.deletedSessions.has(session.id)) {
      throw httpError(404, "Session not found");
    }
    const existing = this.workers.get(session.id);
    if (existing && existing.client.isAlive) {
      this.refreshIdleTimer(existing);
      return existing;
    }

    const inFlight = this.pendingWorkers.get(session.id);
    if (inFlight) {
      return inFlight;
    }

    const workerPromise = this.spawnAndAttachWorker(session);
    this.pendingWorkers.set(session.id, workerPromise);
    try {
      return await workerPromise;
    } finally {
      if (this.pendingWorkers.get(session.id) === workerPromise) {
        this.pendingWorkers.delete(session.id);
      }
    }
  }

  private async spawnAndAttachWorker(session: SessionSummary): Promise<WorkerEntry> {
    const agent = this.findAgent(session.agentId);
    const cwd = fs.existsSync(session.cwd) ? session.cwd : this.config.defaultCwd;
    const launchOptions = this.runSessionLaunchHooks(session, agent);
    const savedModelId = session.currentModelId;
    const client = this.spawnClient(session.id, agent, cwd);
    this.spawningClients.set(session.id, client);

    try {
      await client.initialize();

      let acpSessionId = session.acpSessionId;
      let initRes: Record<string, unknown> | null = null;
      let createdFresh = false;

      if (acpSessionId) {
        this.loadingSessions.add(session.id);
        try {
          if (client.supportsResumeSession && !client.supportsLoadSession) {
            try {
              initRes = await client.resumeSession(acpSessionId, cwd, launchOptions);
            } catch {
              initRes = null;
              acpSessionId = null;
            }
          } else {
            try {
              initRes = await client.loadSession(acpSessionId, cwd, launchOptions);
            } catch (err) {
              if (isMethodNotFoundError(err)) {
                try {
                  initRes = await client.resumeSession(acpSessionId, cwd, launchOptions);
                } catch {
                  initRes = null;
                  acpSessionId = null;
                }
              } else {
                initRes = null;
                acpSessionId = null;
              }
            }
          }
        } finally {
          this.loadingSessions.delete(session.id);
        }
      }

      if (this.disposed || this.deletedSessions.has(session.id) || !this.db.getSession(session.id)) {
        throw httpError(404, "Session not found");
      }

      if (!initRes || !acpSessionId) {
        initRes = await client.newSession(cwd, launchOptions);
        createdFresh = true;
        acpSessionId = String(initRes.sessionId || "");
        if (!acpSessionId) {
          throw new Error("ACP session/new did not return sessionId");
        }
        if (this.disposed || this.deletedSessions.has(session.id) || !this.db.getSession(session.id)) {
          throw httpError(404, "Session not found");
        }
        this.db.updateSession(session.id, { acpSessionId });
      }

      this.applySessionInitMetadata(session.id, initRes, {
        preserveExistingModel: Boolean(savedModelId),
      });

      const initConfigOptions = extractConfigOptions(initRes.configOptions);
      const initModels = extractEffectiveModels(initRes.models, initConfigOptions);
      const desiredModelId =
        savedModelId ??
        resolvePreferredDefaultModelId(
          agent,
          initModels.availableModels,
          initModels.currentModelId
        );

      // Re-apply desired model on fresh fallback or resumed CodeBuddy sessions (where session/load clears runtime model).
      if (
        desiredModelId &&
        (createdFresh ||
          agent.id === "codebuddy" ||
          initModels.currentModelId !== desiredModelId)
      ) {
        try {
          const setRes = await applyModelOnClient(
            client,
            acpSessionId,
            desiredModelId,
            initModels.usesConfigModel
          );
          if (!this.deletedSessions.has(session.id) && this.db.getSession(session.id)) {
            const patch: Parameters<RelayDatabase["updateSession"]>[1] = {
              currentModelId: desiredModelId,
              touchUpdatedAt: false,
            };
            const setCfg = extractConfigOptions(setRes?.configOptions);
            const baseCfg = setCfg.length > 0 ? setCfg : initConfigOptions;
            if (baseCfg.length > 0) {
              patch.configOptions = syncModelConfigOption(baseCfg, desiredModelId);
              if (initModels.usesConfigModel) {
                const refreshedModels = extractEffectiveModels(setRes?.models, baseCfg);
                if (refreshedModels.availableModels.length > 0) {
                  patch.availableModels = refreshedModels.availableModels;
                }
              }
            }
            this.db.updateSession(session.id, patch);
          }
        } catch {
          // ignore if model is no longer selectable
        }
      }

      if (this.disposed || this.deletedSessions.has(session.id) || !this.db.getSession(session.id)) {
        throw httpError(404, "Session not found");
      }

      const prevWorker = this.workers.get(session.id);
      if (prevWorker && prevWorker.client !== client) {
        if (prevWorker.idleTimer) clearTimeout(prevWorker.idleTimer);
        void prevWorker.client.dispose();
      }

      const entry: WorkerEntry = {
        sessionId: session.id,
        acpSessionId,
        agent,
        client,
        usesConfigModel: initModels.usesConfigModel,
        idleTimer: null,
      };
      this.workers.set(session.id, entry);
      this.refreshIdleTimer(entry);
      return entry;
    } catch (err) {
      this.activeClients.delete(client);
      await client.dispose();
      throw err;
    } finally {
      if (this.spawningClients.get(session.id) === client) {
        this.spawningClients.delete(session.id);
      }
    }
  }

  async createSession(input: {
    agentId: string;
    cwd?: string;
    title?: string;
    swarmId?: string | null;
    swarmRole?: SwarmRole | null;
    swarmMemberName?: string | null;
    worktreeBranch?: string | null;
    initialModelId?: string | null;
    launchOptions?: AcpSessionLaunchOptions;
  }): Promise<SessionSummary> {
    if (this.disposed) {
      throw httpError(503, "SessionManager is disposed");
    }
    const agent = this.findAgent(input.agentId);
    const cwd = resolveAndValidateCwd(input.cwd, this.config);
    fs.mkdirSync(cwd, { recursive: true });

    const id = crypto.randomUUID();
    const now = Date.now();
    const explicitTitle = (input.title || "").trim();
    const title = explicitTitle || "新对话";
    const titleCustomized = Boolean(explicitTitle && explicitTitle !== "新对话");

    const client = this.spawnClient(id, agent, cwd);
    try {
      await client.initialize();
      if (this.disposed) {
        throw httpError(503, "SessionManager is disposed");
      }
      const res = await client.newSession(cwd, input.launchOptions);
      if (this.disposed) {
        throw httpError(503, "SessionManager is disposed");
      }
      const acpSessionId = String(res.sessionId || "");
      if (!acpSessionId) {
        throw new Error("ACP session/new missing sessionId");
      }

      let configOptions = extractConfigOptions(res.configOptions);
      let models = extractEffectiveModels(res.models, configOptions);
      const modes = extractModes(res.modes);
      const requestedModelId = input.initialModelId?.trim() || null;
      const targetModelId =
        requestedModelId ??
        resolvePreferredDefaultModelId(agent, models.availableModels, models.currentModelId);
      let currentModelId = models.currentModelId;

      if (
        targetModelId &&
        (targetModelId !== currentModelId || agent.id === "codebuddy")
      ) {
        try {
          const setRes = await applyModelOnClient(
            client,
            acpSessionId,
            targetModelId,
            models.usesConfigModel
          );
          currentModelId = targetModelId;
          const updatedCfg = extractConfigOptions(setRes?.configOptions);
          if (updatedCfg.length > 0) {
            configOptions = updatedCfg;
            if (models.usesConfigModel) {
              const refreshedModels = extractEffectiveModels(setRes?.models, updatedCfg);
              if (refreshedModels.availableModels.length > 0) {
                models = { ...refreshedModels, usesConfigModel: true };
              }
            }
          }
        } catch {
          // Keep agent default model if targetModelId is rejected
        }
      }
      configOptions = syncModelConfigOption(configOptions, currentModelId);

      if (this.disposed) {
        throw httpError(503, "SessionManager is disposed");
      }

      const created = this.db.createSession({
        id,
        agentId: agent.id,
        acpSessionId,
        title,
        cwd,
        currentModelId,
        currentModeId: modes.currentModeId,
        availableModels: models.availableModels,
        availableModes: modes.availableModes,
        configOptions,
        availableCommands: [],
        swarmId: input.swarmId ?? null,
        swarmRole: input.swarmRole ?? null,
        swarmMemberName: input.swarmMemberName ?? null,
        worktreeBranch: input.worktreeBranch ?? null,
        titleCustomized,
        now,
      });

      const entry: WorkerEntry = {
        sessionId: id,
        acpSessionId,
        agent,
        client,
        usesConfigModel: models.usesConfigModel,
        idleTimer: null,
      };
      this.workers.set(id, entry);
      this.refreshIdleTimer(entry);

      // Yield once for any already-buffered initial notifications without artificial delay
      await new Promise<void>((r) => setImmediate(r));
      const latest = this.db.getSession(id, this.getRunningSessionIds()) || created;
      this.emit("session_created", id, { session: latest });
      return latest;
    } catch (err) {
      this.activeClients.delete(client);
      await client.dispose();
      throw err;
    }
  }

  async disposeSessionWorker(sessionId: string): Promise<void> {
    const turn = this.activeTurns.get(sessionId);
    if (turn) {
      turn.cancelled = true;
      turn.acceptingUpdates = false;
      if (turn.cancelGraceTimer) {
        clearTimeout(turn.cancelGraceTimer);
        turn.cancelGraceTimer = null;
      }
      if (this.activeTurns.get(sessionId) === turn) {
        this.activeTurns.delete(sessionId);
      }
    }

    const spawning = this.spawningClients.get(sessionId);
    if (spawning) {
      this.spawningClients.delete(sessionId);
      this.activeClients.delete(spawning);
      await spawning.dispose();
    }

    const pendingWorker = this.pendingWorkers.get(sessionId);
    if (pendingWorker) {
      try {
        const entry = await pendingWorker;
        if (entry.idleTimer) clearTimeout(entry.idleTimer);
        if (this.workers.get(sessionId) === entry) {
          this.workers.delete(sessionId);
        }
        this.activeClients.delete(entry.client);
        await entry.client.dispose();
      } catch {
        // spawnAndAttachWorker already disposed its client on abort
      }
    }

    const worker = this.workers.get(sessionId);
    if (worker) {
      if (worker.idleTimer) clearTimeout(worker.idleTimer);
      this.workers.delete(sessionId);
      this.activeClients.delete(worker.client);
      await worker.client.dispose();
    }
  }

  async deleteSession(
    sessionId: string,
    opts?: { skipDeletedHooks?: boolean }
  ): Promise<boolean> {
    this.deletedSessions.add(sessionId);
    const existing = this.db.getSession(sessionId, this.getRunningSessionIds());
    const candidateUploadIds = this.db.listSessionAttachmentIds(sessionId);

    const turn = this.activeTurns.get(sessionId);
    if (turn) {
      turn.cancelled = true;
      turn.acceptingUpdates = false;
      if (turn.cancelGraceTimer) {
        clearTimeout(turn.cancelGraceTimer);
        turn.cancelGraceTimer = null;
      }
      if (this.activeTurns.get(sessionId) === turn) {
        this.activeTurns.delete(sessionId);
      }
    }

    const spawning = this.spawningClients.get(sessionId);
    if (spawning) {
      this.spawningClients.delete(sessionId);
      this.activeClients.delete(spawning);
      await spawning.dispose();
    }

    const pendingWorker = this.pendingWorkers.get(sessionId);
    if (pendingWorker) {
      try {
        const entry = await pendingWorker;
        if (entry.idleTimer) clearTimeout(entry.idleTimer);
        if (this.workers.get(sessionId) === entry) {
          this.workers.delete(sessionId);
        }
        this.activeClients.delete(entry.client);
        await entry.client.dispose();
      } catch {
        // spawnAndAttachWorker already disposed its client on abort
      }
    }

    const worker = this.workers.get(sessionId);
    if (worker) {
      if (worker.idleTimer) clearTimeout(worker.idleTimer);
      this.workers.delete(sessionId);
      this.activeClients.delete(worker.client);
      await worker.client.dispose();
    }

    const deleted = this.db.deleteSession(sessionId);
    if (deleted) {
      if (candidateUploadIds.length > 0) {
        cleanupUploadsByIds(this.db, candidateUploadIds);
      }
      this.emit("session_deleted", sessionId, { sessionId });
      if (!opts?.skipDeletedHooks && existing) {
        await this.notifySessionDeleted(existing);
      }
    }
    return deleted;
  }

  async updateSessionConfig(
    sessionId: string,
    input: { kind: "model" | "mode" | "config"; configId?: string; value: ConfigValue }
  ): Promise<SessionSummary> {
    const session = this.db.getSession(sessionId, this.getRunningSessionIds());
    if (!session) {
      throw httpError(404, "Session not found");
    }

    if (input.kind === "model") {
      if (typeof input.value !== "string" || !input.value.trim()) {
        throw httpError(400, "Model ID must be a string");
      }
    } else if (input.kind === "mode") {
      if (typeof input.value !== "string" || !input.value.trim()) {
        throw httpError(400, "Mode ID must be a string");
      }
    } else if (input.kind === "config") {
      if (!input.configId || !input.configId.trim()) {
        throw httpError(400, "configId is required");
      }
    } else {
      throw httpError(400, "Unsupported config kind");
    }

    const worker = await this.ensureWorker(session);

    if (input.kind === "model") {
      const modelVal = String(input.value);
      const res = await applyModelOnClient(
        worker.client,
        worker.acpSessionId,
        modelVal,
        worker.usesConfigModel
      );
      const patch: Parameters<RelayDatabase["updateSession"]>[1] = {
        currentModelId: modelVal,
      };
      const cfg = extractConfigOptions(res.configOptions);
      if (cfg.length > 0) {
        patch.configOptions = syncModelConfigOption(cfg, modelVal);
        if (worker.usesConfigModel) {
          const refreshedModels = extractEffectiveModels(res.models, cfg);
          if (refreshedModels.availableModels.length > 0) {
            patch.availableModels = refreshedModels.availableModels;
          }
        }
      } else if (session.configOptions.length > 0) {
        patch.configOptions = syncModelConfigOption(session.configOptions, modelVal);
      }
      this.db.updateSession(sessionId, patch);
    } else if (input.kind === "mode") {
      const modeVal = String(input.value);
      const res = await worker.client.setMode(worker.acpSessionId, modeVal);
      const patch: Parameters<RelayDatabase["updateSession"]>[1] = {
        currentModeId: modeVal,
      };
      const cfg = extractConfigOptions(res.configOptions);
      if (cfg.length > 0) patch.configOptions = cfg;
      this.db.updateSession(sessionId, patch);
    } else if (input.kind === "config") {
      const configId = input.configId!;
      const res = await worker.client.setConfigOption(
        worker.acpSessionId,
        configId,
        input.value
      );
      const cfg = extractConfigOptions(res.configOptions);
      if (cfg.length > 0) {
        const syncedCfg =
          configId === "model" && typeof input.value === "string"
            ? syncModelConfigOption(cfg, input.value)
            : cfg;
        const patch: Parameters<RelayDatabase["updateSession"]>[1] = { configOptions: syncedCfg };
        const modeOpt = syncedCfg.find((c) => c.id === "mode");
        if (modeOpt && typeof modeOpt.currentValue === "string") {
          patch.currentModeId = modeOpt.currentValue;
        }
        if (configId === "model" && typeof input.value === "string") {
          patch.currentModelId = input.value;
        }
        this.db.updateSession(sessionId, patch);
      } else {
        const updatedOpts = session.configOptions.map((opt) =>
          opt.id === configId ? { ...opt, currentValue: input.value } : opt
        );
        const patch: Parameters<RelayDatabase["updateSession"]>[1] = {
          configOptions: updatedOpts,
        };
        if (configId === "model" && typeof input.value === "string") {
          patch.currentModelId = input.value;
        }
        this.db.updateSession(sessionId, patch);
      }
    }

    const updated = this.db.getSession(sessionId, this.getRunningSessionIds());
    if (!updated) {
      throw httpError(404, "Session not found");
    }
    this.emit("config_updated", sessionId, { session: updated });
    return updated;
  }

  async startPrompt(
    sessionId: string,
    input: {
      text: string;
      attachmentIds?: string[];
      prefixSystemNote?: string;
      source?: "user" | "swarm";
    }
  ): Promise<{ userMessage: MessageRecord; assistantMessage: MessageRecord }> {
    const session = this.db.getSession(sessionId, this.getRunningSessionIds());
    if (!session) {
      throw httpError(404, "Session not found");
    }
    if (this.activeTurns.has(sessionId) || this.startingTurns.has(sessionId)) {
      throw httpError(409, "Session already has an active turn");
    }

    const uploadIds = Array.isArray(input.attachmentIds) ? input.attachmentIds : [];
    if (uploadIds.length > MAX_PROMPT_ATTACHMENTS) {
      throw httpError(400, `Too many attachments (max ${MAX_PROMPT_ATTACHMENTS})`);
    }

    this.startingTurns.add(sessionId);
    try {
      const attachmentRefs: AttachmentRef[] = [];
      const preparedBlocks: PreparedPromptBlock[] = [];
      const fileNotes: string[] = [];
      let totalAttachmentBytes = 0;

      for (const uploadId of uploadIds) {
        const rec = this.db.getUpload(uploadId);
        if (!rec) continue;
        let stat: fs.Stats;
        try {
          stat = await fs.promises.stat(rec.diskPath);
        } catch {
          continue;
        }
        if (!stat.isFile()) continue;
        totalAttachmentBytes += stat.size;
        if (totalAttachmentBytes > MAX_PROMPT_ATTACHMENTS_TOTAL_BYTES) {
          throw httpError(400, "Total attachment size exceeds limit");
        }

        const lowerMime = rec.mimeType.toLowerCase();
        const isImage = SAFE_PROMPT_IMAGE_MIMES.has(lowerMime);
        attachmentRefs.push({
          id: rec.id,
          filename: rec.filename,
          mimeType: rec.mimeType,
          sizeBytes: rec.sizeBytes,
          isImage,
        });

        if (isImage) {
          const buf = await fs.promises.readFile(rec.diskPath);
          const b64 = buf.toString("base64");
          preparedBlocks.push({
            block: {
              type: "image",
              data: b64,
              mimeType: rec.mimeType,
            },
            fallbackText: `[已上传图片附件: ${rec.filename} (${rec.mimeType}) -> ${rec.diskPath}]`,
          });
        } else {
          let snippet = "";
          const isTextLike =
            lowerMime.startsWith("text/") ||
            lowerMime.includes("json") ||
            lowerMime.includes("xml") ||
            lowerMime.includes("yaml") ||
            /\.(txt|md|json|yaml|yml|py|ts|tsx|js|jsx|swift|sh|csv|log)$/i.test(rec.filename);
          if (isTextLike && stat.size <= 32 * 1024) {
            const textContent = await fs.promises.readFile(rec.diskPath, "utf8");
            snippet = `\n\`\`\`\n${textContent}\n\`\`\``;
          }
          fileNotes.push(
            `[已上传附件: ${rec.filename} (${rec.mimeType}) -> ${rec.diskPath}]${snippet}`
          );
        }
      }

      if (this.disposed || this.deletedSessions.has(sessionId) || !this.db.getSession(sessionId)) {
        throw httpError(404, "Session not found");
      }
      if (this.activeTurns.has(sessionId)) {
        throw httpError(409, "Session already has an active turn");
      }

      const rawText = (input.text || "").trim();
      const explicitPrefix =
        typeof input.prefixSystemNote === "string" && input.prefixSystemNote.trim().length > 0
          ? input.prefixSystemNote.trim()
          : "";

      // Validate non-empty payload BEFORE triggering beforePromptHook so hooks never transition state on invalid input
      if (!rawText && !explicitPrefix && fileNotes.length === 0 && preparedBlocks.length === 0) {
        throw httpError(400, "Prompt cannot be empty");
      }

      const hookResult = this.runBeforePromptHooks(session, {
        text: rawText,
        source: input.source ?? "user",
      });
      const prefixNote = [hookResult?.prefixSystemNote, input.prefixSystemNote]
        .filter((s): s is string => typeof s === "string" && s.trim().length > 0)
        .join("\n\n");

      const combinedText = [prefixNote, rawText, ...fileNotes].filter(Boolean).join("\n\n");
      if (combinedText) {
        preparedBlocks.unshift({ block: { type: "text", text: combinedText } });
      }
      if (preparedBlocks.length === 0) {
        throw httpError(400, "Prompt cannot be empty");
      }

      // Auto-title standalone session from first user message if still default
      if (!session.swarmId && session.title === "新对话" && rawText) {
        const autoTitle = rawText.replace(/\s+/g, " ").slice(0, 28);
        this.db.updateSession(sessionId, { title: autoTitle, titleCustomized: false });
      }

      const now = Date.now();
      const userMessage = this.db.createMessage({
        id: crypto.randomUUID(),
        sessionId,
        role: "user",
        content: rawText || (attachmentRefs.length > 0 ? "[附件]" : ""),
        thinking: "",
        attachments: attachmentRefs,
        toolCalls: [],
        usage: null,
        status: "completed",
        createdAt: now,
      });

      const assistantMessage = this.db.createMessage({
        id: crypto.randomUUID(),
        sessionId,
        role: "assistant",
        content: "",
        thinking: "",
        attachments: [],
        toolCalls: [],
        usage: null,
        status: "streaming",
        createdAt: now + 1,
      });

      const turn: ActiveTurn = {
        sessionId,
        cwd: session.cwd,
        assistantMessageId: assistantMessage.id,
        content: "",
        thinking: "",
        attachments: [],
        seenAttachmentHashes: new Set<string>(),
        toolCalls: [],
        usage: null,
        seenUsageIds: new Set<string>(),
        cancelled: false,
        userCancelled: false,
        acceptingUpdates: false,
        sawToolSinceLastText: false,
        lastFlushAt: Date.now(),
        cancelGraceTimer: null,
      };
      this.activeTurns.set(sessionId, turn);

      this.emit("turn_started", sessionId, {
        userMessage,
        assistantMessage,
        session: this.db.getSession(sessionId, this.getRunningSessionIds()),
      });

      void this.runTurn(session, turn, preparedBlocks);

      return { userMessage, assistantMessage };
    } finally {
      this.startingTurns.delete(sessionId);
    }
  }

  private clearActiveTurnIfSame(sessionId: string, turn: ActiveTurn): void {
    if (this.activeTurns.get(sessionId) === turn) {
      this.activeTurns.delete(sessionId);
    }
  }

  private async runTurn(
    session: SessionSummary,
    turn: ActiveTurn,
    preparedBlocks: PreparedPromptBlock[]
  ): Promise<void> {
    let worker: WorkerEntry | null = null;
    try {
      worker = await this.ensureWorker(session);
      if (this.disposed || this.deletedSessions.has(session.id)) {
        this.clearActiveTurnIfSame(session.id, turn);
        return;
      }

      if (turn.cancelled) {
        this.db.updateMessage(turn.assistantMessageId, {
          content: turn.content,
          thinking: turn.thinking,
          attachments: turn.attachments,
          toolCalls: turn.toolCalls,
          usage: turn.usage,
          status: "cancelled",
        });
        this.db.updateSession(session.id, { updatedAt: Date.now() });
        this.clearActiveTurnIfSame(session.id, turn);

        const latestSession = this.db.getSession(session.id, this.getRunningSessionIds());
        this.emit("turn_completed", session.id, {
          messageId: turn.assistantMessageId,
          stopReason: "cancelled",
          status: "cancelled",
          attachments: turn.attachments,
          usage: turn.usage,
          session: latestSession,
        });
        this.notifyTurnFinished({
          sessionId: session.id,
          session: latestSession,
          assistantMessageId: turn.assistantMessageId,
          content: turn.content,
          thinking: turn.thinking,
          status: "cancelled",
          stopReason: "cancelled",
          userCancelled: turn.userCancelled,
        });
        return;
      }

      const supportsImages = worker.client.supportsImagePrompt;
      const promptBlocks: Array<Record<string, unknown>> = [];
      const imageFallbackNotes: string[] = [];
      for (const item of preparedBlocks) {
        if (item.block.type === "image" && !supportsImages) {
          if (item.fallbackText) imageFallbackNotes.push(item.fallbackText);
        } else {
          promptBlocks.push({ ...item.block });
        }
      }
      if (imageFallbackNotes.length > 0) {
        const noteText = imageFallbackNotes.join("\n");
        const firstText = promptBlocks.find(
          (b) => b.type === "text" && typeof b.text === "string"
        );
        if (firstText) {
          firstText.text = `${String(firstText.text)}\n\n${noteText}`;
        } else {
          promptBlocks.push({ type: "text", text: noteText });
        }
      }

      turn.acceptingUpdates = true;
      const res = await worker.client.prompt(worker.acpSessionId, promptBlocks);
      turn.acceptingUpdates = false;

      const stopReason = typeof res.stopReason === "string" ? res.stopReason : "end_turn";
      if (this.disposed || this.deletedSessions.has(session.id)) {
        this.clearActiveTurnIfSame(session.id, turn);
        return;
      }
      this.collectMarkdownTurnImages(turn, session.id);
      const resUsage =
        res.usage && typeof res.usage === "object" ? (res.usage as UsageStats) : null;
      const usage = mergeUsageStats(resUsage, turn.usage);
      const finalStatus =
        turn.cancelled || stopReason === "cancelled" ? "cancelled" : "completed";

      if (this.db.getSession(session.id)) {
        this.db.updateMessage(turn.assistantMessageId, {
          content: turn.content,
          thinking: turn.thinking,
          attachments: turn.attachments,
          toolCalls: turn.toolCalls,
          usage,
          status: finalStatus,
        });
        this.db.updateSession(session.id, { updatedAt: Date.now() });
      }

      this.clearActiveTurnIfSame(session.id, turn);

      const latestSession = this.db.getSession(session.id, this.getRunningSessionIds());
      this.emit("turn_completed", session.id, {
        messageId: turn.assistantMessageId,
        stopReason,
        status: finalStatus,
        attachments: turn.attachments,
        usage,
        session: latestSession,
      });

      this.notifyTurnFinished({
        sessionId: session.id,
        session: latestSession,
        assistantMessageId: turn.assistantMessageId,
        content: turn.content,
        thinking: turn.thinking,
        status: finalStatus,
        stopReason,
        userCancelled: turn.userCancelled,
      });

      const barkUrl = this.db.getSetting("bark_url");
      if (barkUrl && finalStatus === "completed" && session.swarmRole !== "worker") {
        const preview = turn.content.replace(/\s+/g, " ").trim().slice(0, 90) || "任务已完成";
        void sendBarkNotification(
          barkUrl,
          `Relay · ${latestSession?.title || "会话"}`,
          preview,
          { allowPrivate: this.config.allowPrivateBarkUrl }
        );
      }
    } catch (err) {
      turn.acceptingUpdates = false;
      this.clearActiveTurnIfSame(session.id, turn);
      if (this.disposed || this.deletedSessions.has(session.id)) {
        return;
      }

      const sessionStillExists = Boolean(this.db.getSession(session.id));
      const errMsg = err instanceof Error ? err.message : String(err);

      this.collectMarkdownTurnImages(turn, session.id);

      if (turn.cancelled) {
        if (sessionStillExists) {
          this.db.updateMessage(turn.assistantMessageId, {
            content: turn.content,
            thinking: turn.thinking,
            attachments: turn.attachments,
            toolCalls: turn.toolCalls,
            usage: turn.usage,
            status: "cancelled",
          });
          this.db.updateSession(session.id, { updatedAt: Date.now() });
        }

        const latestSession = this.db.getSession(session.id, this.getRunningSessionIds());
        this.emit("turn_completed", session.id, {
          messageId: turn.assistantMessageId,
          stopReason: "cancelled",
          status: "cancelled",
          attachments: turn.attachments,
          usage: turn.usage,
          session: latestSession,
        });

        this.notifyTurnFinished({
          sessionId: session.id,
          session: latestSession,
          assistantMessageId: turn.assistantMessageId,
          content: turn.content,
          thinking: turn.thinking,
          status: "cancelled",
          stopReason: "cancelled",
          userCancelled: turn.userCancelled,
        });
        return;
      }

      const finalContent = turn.content
        ? `${turn.content}\n\n> 请求出错: ${errMsg}`
        : `请求出错: ${errMsg}`;

      if (sessionStillExists) {
        this.db.updateMessage(turn.assistantMessageId, {
          content: finalContent,
          thinking: turn.thinking,
          attachments: turn.attachments,
          toolCalls: turn.toolCalls,
          usage: turn.usage,
          status: "error",
        });
        this.db.updateSession(session.id, { updatedAt: Date.now() });
      }

      const latestSession = this.db.getSession(session.id, this.getRunningSessionIds());
      this.emit("turn_error", session.id, {
        messageId: turn.assistantMessageId,
        error: errMsg,
        usage: turn.usage,
        session: latestSession,
      });

      this.notifyTurnFinished({
        sessionId: session.id,
        session: latestSession,
        assistantMessageId: turn.assistantMessageId,
        content: turn.content,
        thinking: turn.thinking,
        status: "error",
        stopReason: "error",
        error: errMsg,
        userCancelled: turn.userCancelled,
      });

      const barkUrl = this.db.getSetting("bark_url");
      if (barkUrl && session.swarmRole !== "worker") {
        void sendBarkNotification(
          barkUrl,
          `Relay · ${latestSession?.title || "会话出错"}`,
          errMsg.slice(0, 90),
          { allowPrivate: this.config.allowPrivateBarkUrl }
        );
      }
    } finally {
      if (turn.cancelGraceTimer) {
        clearTimeout(turn.cancelGraceTimer);
        turn.cancelGraceTimer = null;
      }
      if (
        !this.disposed &&
        worker &&
        this.workers.get(session.id) === worker &&
        worker.client.isAlive
      ) {
        this.refreshIdleTimer(worker);
      }
    }
  }

  cancelTurn(sessionId: string): boolean {
    const turn = this.activeTurns.get(sessionId);
    if (!turn) return false;
    turn.cancelled = true;
    turn.userCancelled = true;
    const worker = this.workers.get(sessionId);
    if (worker?.client.isAlive) {
      worker.client.cancel(worker.acpSessionId);
    }

    if (!turn.cancelGraceTimer) {
      turn.cancelGraceTimer = setTimeout(() => {
        turn.cancelGraceTimer = null;
        if (this.activeTurns.get(sessionId) === turn) {
          void this.disposeSessionWorker(sessionId);
        }
      }, this.cancelGraceMs);
      turn.cancelGraceTimer.unref();
    }
    return true;
  }

  private flushTurnIfNeeded(turn: ActiveTurn): void {
    const now = Date.now();
    if (now - turn.lastFlushAt >= 250) {
      turn.lastFlushAt = now;
      this.db.updateMessage(turn.assistantMessageId, {
        content: turn.content,
        thinking: turn.thinking,
        attachments: turn.attachments,
        toolCalls: turn.toolCalls,
      });
    }
  }

  private persistTurnImage(
    turn: ActiveTurn,
    input: { buffer: Buffer; mimeType: string; filename: string }
  ): boolean {
    if (
      input.buffer.byteLength <= 0 ||
      input.buffer.byteLength > MAX_TURN_IMAGE_BYTES ||
      turn.attachments.length >= MAX_TURN_IMAGES
    ) {
      return false;
    }
    const hash = crypto.createHash("sha256").update(input.buffer).digest("hex");
    if (turn.seenAttachmentHashes.has(hash)) {
      return false;
    }

    const lowerMime = input.mimeType.toLowerCase();
    const mimeType = SAFE_PROMPT_IMAGE_MIMES.has(lowerMime) ? lowerMime : "image/png";
    const expectedExt = MIME_TO_IMAGE_EXT[mimeType] || ".png";
    const rawBase = path.basename(input.filename || `image${expectedExt}`);
    let safeName =
      rawBase.replace(/[^\w.\-()\u4e00-\u9fa5]/g, "_").slice(0, 100) ||
      `image${expectedExt}`;
    const ext = path.extname(safeName).toLowerCase();
    if (!IMAGE_EXT_TO_MIME[ext]) {
      safeName = `${safeName}${expectedExt}`.slice(0, 100);
    }

    const id = crypto.randomUUID();
    const diskPath = path.join(this.config.uploadsDir, `${id}-${safeName}`);
    try {
      fs.mkdirSync(this.config.uploadsDir, { recursive: true });
      fs.writeFileSync(diskPath, input.buffer);
      const record = this.db.createUpload({
        id,
        filename: safeName,
        mimeType,
        sizeBytes: input.buffer.byteLength,
        diskPath,
        createdAt: Date.now(),
      });
      turn.seenAttachmentHashes.add(hash);
      turn.attachments.push({
        id: record.id,
        filename: record.filename,
        mimeType: record.mimeType,
        sizeBytes: record.sizeBytes,
        isImage: true,
      });
      return true;
    } catch {
      try {
        fs.rmSync(diskPath, { force: true });
      } catch {
        // best-effort cleanup
      }
      return false;
    }
  }

  private tryReadOriginalLocalImage(
    candidatePaths: string[],
    allowedRoots: string[],
    baseDir?: string
  ): { buffer: Buffer; mimeType: string; filename: string } | null {
    for (const candidate of candidatePaths) {
      try {
        const resolvedCandidate =
          baseDir && !path.isAbsolute(candidate) ? path.resolve(baseDir, candidate) : candidate;
        const realPath = fs.realpathSync(resolvedCandidate);
        const permitted = allowedRoots.some((root) => root && isPathInsideDir(realPath, root));
        if (!permitted) {
          continue;
        }
        const stat = fs.statSync(realPath);
        if (!stat.isFile() || stat.size <= 0 || stat.size > MAX_TURN_IMAGE_BYTES) {
          continue;
        }
        const ext = path.extname(realPath).toLowerCase();
        const mimeType = IMAGE_EXT_TO_MIME[ext];
        if (!mimeType) continue;
        const buffer = fs.readFileSync(realPath);
        if (buffer.byteLength <= 0 || buffer.byteLength > MAX_TURN_IMAGE_BYTES) {
          continue;
        }
        return {
          buffer,
          mimeType,
          filename: path.basename(realPath),
        };
      } catch {
        // fallback to next candidate or ACP base64 payload
      }
    }
    return null;
  }

  private collectAcpImages(
    turn: ActiveTurn,
    sessionId: string,
    rawContent: unknown,
    candidatePaths: string[]
  ): void {
    const blocks = extractAcpImageBlocks(rawContent);
    if (blocks.length === 0) return;

    const allowedRoots = [turn.cwd, this.config.uploadsDir];
    let added = 0;
    const original =
      blocks.length === 1 && candidatePaths.length > 0
        ? this.tryReadOriginalLocalImage(candidatePaths, allowedRoots, turn.cwd)
        : null;

    for (let i = 0; i < blocks.length; i += 1) {
      if (turn.attachments.length >= MAX_TURN_IMAGES) break;
      const block = blocks[i]!;
      if (i === 0 && original) {
        if (this.persistTurnImage(turn, original)) {
          added += 1;
          continue;
        }
      }
      let buf: Buffer;
      try {
        buf = Buffer.from(block.data, "base64");
      } catch {
        continue;
      }
      const ext = MIME_TO_IMAGE_EXT[block.mimeType.toLowerCase()] || ".png";
      const fallbackName =
        candidatePaths[i] && IMAGE_EXT_TO_MIME[path.extname(candidatePaths[i]!).toLowerCase()]
          ? path.basename(candidatePaths[i]!)
          : `image-${turn.attachments.length + 1}${ext}`;
      if (
        this.persistTurnImage(turn, {
          buffer: buf,
          mimeType: block.mimeType,
          filename: fallbackName,
        })
      ) {
        added += 1;
      }
    }

    if (added > 0) {
      this.db.updateMessage(turn.assistantMessageId, {
        attachments: turn.attachments,
      });
      this.emit("message_attachments", sessionId, {
        messageId: turn.assistantMessageId,
        attachments: [...turn.attachments],
      });
    }
  }

  private collectMarkdownTurnImages(turn: ActiveTurn, sessionId: string): void {
    const paths = extractMarkdownLocalImagePaths(turn.content, turn.cwd);
    if (paths.length === 0) return;

    const allowedRoots = [turn.cwd, this.config.uploadsDir];
    let added = 0;
    for (const filePath of paths) {
      if (turn.attachments.length >= MAX_TURN_IMAGES) break;
      const loaded = this.tryReadOriginalLocalImage([filePath], allowedRoots, turn.cwd);
      if (!loaded) continue;
      if (this.persistTurnImage(turn, loaded)) {
        added += 1;
      }
    }

    if (added > 0) {
      this.db.updateMessage(turn.assistantMessageId, {
        attachments: turn.attachments,
      });
      this.emit("message_attachments", sessionId, {
        messageId: turn.assistantMessageId,
        attachments: [...turn.attachments],
      });
    }
  }

  private handleNotification(sessionId: string, msg: JsonRpcNotification): void {
    if (this.disposed || this.deletedSessions.has(sessionId)) {
      return;
    }
    if (msg.method !== "session/update") {
      return;
    }
    const params = msg.params || {};
    const update = params.update as Record<string, unknown> | undefined;
    if (!update || typeof update !== "object") return;

    const kind = typeof update.sessionUpdate === "string" ? update.sessionUpdate : "";
    const activeTurn = this.activeTurns.get(sessionId);
    const turn = activeTurn?.acceptingUpdates ? activeTurn : undefined;

    switch (kind) {
      case "agent_thought_chunk": {
        const text = extractChunkText(update.content);
        if (!text || !turn) return;
        turn.thinking += text;
        this.flushTurnIfNeeded(turn);
        this.emit("thought_delta", sessionId, {
          messageId: turn.assistantMessageId,
          delta: text,
        });
        break;
      }

      case "agent_message_chunk": {
        if (!turn) return;
        this.collectAcpImages(turn, sessionId, update.content, []);
        const text = extractChunkText(update.content);
        if (!text) return;
        let delta = text;
        if (turn.sawToolSinceLastText) {
          turn.sawToolSinceLastText = false;
          if (turn.content.length > 0 && !text.startsWith("\n")) {
            if (!turn.content.endsWith("\n")) {
              delta = `\n\n${text}`;
            } else if (!turn.content.endsWith("\n\n")) {
              delta = `\n${text}`;
            }
          }
        }
        turn.content += delta;
        this.flushTurnIfNeeded(turn);
        this.emit("text_delta", sessionId, {
          messageId: turn.assistantMessageId,
          delta,
        });
        break;
      }

      case "tool_call":
      case "tool_call_update": {
        if (!turn) return;
        const toolCallId =
          typeof update.toolCallId === "string" ? update.toolCallId : crypto.randomUUID();
        const meta = (update._meta as Record<string, unknown> | undefined) || {};
        const name =
          typeof update.name === "string"
            ? update.name
            : typeof meta["codebuddy.ai/toolName"] === "string"
              ? String(meta["codebuddy.ai/toolName"])
              : "tool";
        const rawTitle = typeof update.title === "string" ? update.title : "";
        const cleanTitle = rawTitle.replace(/^`|`$/g, "").slice(0, 120);
        const toolKind = typeof update.kind === "string" ? update.kind : "other";
        const status = typeof update.status === "string" ? update.status : "";
        const inputPreview = summarizeToolPayload(update.rawInput);
        const outputPreview =
          summarizeToolPayload(update.rawOutput) ?? extractToolContentText(update.content);
        const locations = extractToolLocations(update.locations);

        const idx = turn.toolCalls.findIndex((t) => t.id === toolCallId);
        if (idx === -1) {
          if (turn.content.length > 0) {
            turn.sawToolSinceLastText = true;
          }
          turn.toolCalls.push({
            id: toolCallId,
            name,
            title: cleanTitle || name,
            kind: toolKind,
            status: status || "in_progress",
            ...(inputPreview ? { inputPreview } : {}),
            ...(outputPreview ? { outputPreview } : {}),
            ...(locations ? { locations } : {}),
          });
        } else {
          const prev = turn.toolCalls[idx]!;
          const nextInput = inputPreview || prev.inputPreview;
          const nextOutput = outputPreview || prev.outputPreview;
          const nextLocations = locations || prev.locations;
          turn.toolCalls[idx] = {
            id: toolCallId,
            name: name !== "tool" ? name : prev.name,
            title: cleanTitle || prev.title,
            kind: toolKind !== "other" ? toolKind : prev.kind,
            status: status || prev.status,
            ...(nextInput ? { inputPreview: nextInput } : {}),
            ...(nextOutput ? { outputPreview: nextOutput } : {}),
            ...(nextLocations ? { locations: nextLocations } : {}),
          };
        }

        const candidatePaths = extractToolImagePaths(
          update.rawInput,
          idx === -1 ? inputPreview : turn.toolCalls[idx]?.inputPreview,
          outputPreview,
          locations
        );
        this.collectAcpImages(turn, sessionId, update.content, candidatePaths);

        this.flushTurnIfNeeded(turn);
        this.emit("tool_activity", sessionId, {
          messageId: turn.assistantMessageId,
          toolCalls: turn.toolCalls,
        });
        break;
      }

      case "usage_update": {
        if (this.loadingSessions.has(sessionId)) {
          return;
        }
        const used =
          typeof update.used === "number" && Number.isFinite(update.used)
            ? update.used
            : undefined;
        const size =
          typeof update.size === "number" && Number.isFinite(update.size) && update.size > 0
            ? update.size
            : undefined;
        if (size !== undefined) {
          const existing = this.db.getSession(sessionId);
          const nextUsed = used ?? existing?.contextUsed ?? 0;
          this.db.updateSession(sessionId, {
            contextUsed: nextUsed,
            contextSize: size,
            touchUpdatedAt: false,
          });
          this.emit("usage_updated", sessionId, {
            contextUsed: nextUsed,
            contextSize: size,
          });
        }
        if (turn && update._meta && typeof update._meta === "object") {
          turn.usage = accumulateUsageFromMeta(
            turn.usage,
            turn.seenUsageIds,
            update._meta as Record<string, unknown>
          );
        }
        break;
      }

      case "available_commands_update": {
        const commands = extractCommands(update.availableCommands);
        this.db.updateSession(sessionId, { availableCommands: commands, touchUpdatedAt: false });
        this.emit("commands_updated", sessionId, { commands });
        break;
      }

      case "config_option_update": {
        const cfg = extractConfigOptions(update.configOptions);
        if (cfg.length > 0) {
          const current = this.db.getSession(sessionId);
          const patch: Parameters<RelayDatabase["updateSession"]>[1] = {
            configOptions: syncModelConfigOption(cfg, current?.currentModelId ?? null),
            touchUpdatedAt: false,
          };
          const modeOpt = cfg.find((c) => c.id === "mode");
          if (modeOpt && typeof modeOpt.currentValue === "string") {
            patch.currentModeId = modeOpt.currentValue;
          }
          const modelOpt = cfg.find((c) => c.id === "model");
          if (modelOpt && typeof modelOpt.currentValue === "string") {
            if (!current?.currentModelId) {
              patch.currentModelId = modelOpt.currentValue;
            }
          }
          this.db.updateSession(sessionId, patch);
          const latest = this.db.getSession(sessionId, this.getRunningSessionIds());
          this.emit("config_updated", sessionId, { session: latest });
        }
        break;
      }

      case "session_info_update": {
        const title = typeof update.title === "string" ? update.title.trim() : "";
        if (title) {
          const existing = this.db.getSession(sessionId);
          if (existing && !existing.swarmId && !existing.titleCustomized) {
            this.db.updateSession(sessionId, {
              title: title.slice(0, 60),
              touchUpdatedAt: false,
            });
            const latest = this.db.getSession(sessionId, this.getRunningSessionIds());
            this.emit("session_updated", sessionId, { session: latest });
          }
        }
        break;
      }
    }
  }

  async disposeAll(): Promise<void> {
    this.disposed = true;
    for (const [, turn] of this.activeTurns) {
      turn.cancelled = true;
      turn.acceptingUpdates = false;
      if (turn.cancelGraceTimer) {
        clearTimeout(turn.cancelGraceTimer);
        turn.cancelGraceTimer = null;
      }
    }
    this.activeTurns.clear();

    const disposals: Promise<void>[] = [];
    for (const [, worker] of this.workers) {
      if (worker.idleTimer) clearTimeout(worker.idleTimer);
      this.activeClients.delete(worker.client);
      disposals.push(worker.client.dispose());
    }
    this.workers.clear();

    for (const [, spawning] of this.spawningClients) {
      this.activeClients.delete(spawning);
      disposals.push(spawning.dispose());
    }
    this.spawningClients.clear();

    for (const client of Array.from(this.activeClients)) {
      disposals.push(client.dispose());
    }
    this.activeClients.clear();

    for (const [, pending] of this.pendingWorkers) {
      disposals.push(
        pending
          .then((entry) => {
            if (entry.idleTimer) clearTimeout(entry.idleTimer);
            return entry.client.dispose();
          })
          .catch(() => {})
      );
    }
    this.pendingWorkers.clear();
    this.deletedSessions.clear();

    await Promise.all(disposals);
  }
}

function extractChunkText(content: unknown): string {
  if (!content || typeof content !== "object") return "";
  const obj = content as Record<string, unknown>;
  if (obj.type === "text" && typeof obj.text === "string") {
    return obj.text;
  }
  return "";
}

function asImageBlock(raw: unknown): { mimeType: string; data: string } | null {
  if (!raw || typeof raw !== "object") return null;
  const obj = raw as Record<string, unknown>;
  if (obj.type === "image" && typeof obj.data === "string" && obj.data.trim().length > 0) {
    const mimeRaw = typeof obj.mimeType === "string" ? obj.mimeType.trim().toLowerCase() : "";
    const mimeType = SAFE_PROMPT_IMAGE_MIMES.has(mimeRaw) ? mimeRaw : "image/png";
    return { mimeType, data: obj.data.trim() };
  }
  if (obj.type === "content" && obj.content && typeof obj.content === "object") {
    return asImageBlock(obj.content);
  }
  return null;
}

export function extractAcpImageBlocks(
  raw: unknown
): Array<{ mimeType: string; data: string }> {
  const out: Array<{ mimeType: string; data: string }> = [];
  if (Array.isArray(raw)) {
    for (const item of raw) {
      const parsed = asImageBlock(item);
      if (parsed) out.push(parsed);
    }
    return out;
  }
  const single = asImageBlock(raw);
  if (single) out.push(single);
  return out;
}

function addCandidateImagePath(target: string[], seen: Set<string>, rawPath: unknown): void {
  if (typeof rawPath !== "string") return;
  const trimmed = rawPath.trim();
  if (!trimmed) return;
  const ext = path.extname(trimmed).toLowerCase();
  if (!IMAGE_EXT_TO_MIME[ext]) return;
  if (!seen.has(trimmed)) {
    seen.add(trimmed);
    target.push(trimmed);
  }
}

function collectPathsFromObject(
  obj: unknown,
  target: string[],
  seen: Set<string>
): void {
  if (!obj || typeof obj !== "object") return;
  const rec = obj as Record<string, unknown>;
  for (const key of ["file_path", "filePath", "path", "imagePath", "image_path", "outputPath", "output_path"]) {
    addCandidateImagePath(target, seen, rec[key]);
  }
}

export function extractToolImagePaths(
  rawInput: unknown,
  inputPreview: string | undefined,
  outputPreview: string | undefined,
  locations?: string[]
): string[] {
  const out: string[] = [];
  const seen = new Set<string>();

  collectPathsFromObject(rawInput, out, seen);

  if (inputPreview) {
    try {
      collectPathsFromObject(JSON.parse(inputPreview), out, seen);
    } catch {
      // ignore non-JSON input preview
    }
  }

  if (outputPreview) {
    const pathTagRegex = /<path>([^<\r\n]+)<\/path>/gi;
    let m: RegExpExecArray | null;
    while ((m = pathTagRegex.exec(outputPreview)) !== null) {
      addCandidateImagePath(out, seen, m[1]);
    }
  }

  if (Array.isArray(locations)) {
    for (const loc of locations) {
      if (typeof loc !== "string") continue;
      const cleaned = loc.replace(/:\d+$/, "");
      addCandidateImagePath(out, seen, cleaned);
    }
  }

  return out;
}

export function extractMarkdownLocalImagePaths(markdown: string, baseDir?: string): string[] {
  if (!markdown) return [];
  const out: string[] = [];
  const seen = new Set<string>();
  const regex = /!\[[^\]]*\]\(([^)\r\n]+)\)/g;
  let match: RegExpExecArray | null;
  while ((match = regex.exec(markdown)) !== null) {
    let rawTarget = (match[1] || "").trim();
    if (!rawTarget) continue;
    if (rawTarget.startsWith("<") && rawTarget.includes(">")) {
      rawTarget = rawTarget.slice(1, rawTarget.indexOf(">")).trim();
    } else {
      rawTarget = rawTarget.replace(/\s+(?:"[^"]*"|'[^']*')\s*$/, "").trim();
    }
    if (!rawTarget || /^(?:https?|data|blob|relay-st):/i.test(rawTarget)) {
      continue;
    }
    let fsPath = rawTarget;
    if (/^file:\/\//i.test(rawTarget)) {
      try {
        fsPath = fileURLToPath(rawTarget);
      } catch {
        continue;
      }
    } else {
      fsPath = fsPath.replace(/\\ /g, " ");
    }
    const ext = path.extname(fsPath).toLowerCase();
    if (!IMAGE_EXT_TO_MIME[ext]) continue;
    const resolvedPath =
      baseDir && !path.isAbsolute(fsPath) ? path.resolve(baseDir, fsPath) : fsPath;
    try {
      if (!fs.existsSync(resolvedPath)) continue;
      if (!seen.has(resolvedPath)) {
        seen.add(resolvedPath);
        out.push(resolvedPath);
      }
    } catch {
      // ignore invalid paths
    }
  }
  return out;
}

const ANSI_ESCAPE_REGEX = /\u001B(?:[@-Z\\-_]|\[[0-?]*[ -/]*[@-~])/g;

function truncateText(raw: string, maxLen: number): string {
  const clean = raw.replace(ANSI_ESCAPE_REGEX, "").trim();
  if (!clean) return "";
  if (clean.length <= maxLen) return clean;
  return `${clean.slice(0, Math.max(0, maxLen - 1))}…`;
}

export function summarizeToolPayload(raw: unknown, maxLen = 1200): string | undefined {
  if (raw === undefined || raw === null) return undefined;
  if (typeof raw === "string") {
    const s = truncateText(raw, maxLen);
    return s || undefined;
  }
  if (typeof raw === "number" || typeof raw === "boolean") {
    return String(raw);
  }
  try {
    const serialized = JSON.stringify(raw, null, 2);
    if (!serialized || serialized === "{}" || serialized === "[]") return undefined;
    const s = truncateText(serialized, maxLen);
    return s || undefined;
  } catch {
    return undefined;
  }
}

export function extractToolContentText(content: unknown, maxLen = 1200): string | undefined {
  if (!Array.isArray(content) || content.length === 0) return undefined;
  const parts: string[] = [];
  for (const item of content) {
    if (!item || typeof item !== "object") continue;
    const block = item as Record<string, unknown>;
    if (block.type === "content" && block.content && typeof block.content === "object") {
      const inner = block.content as Record<string, unknown>;
      if (inner.type === "text" && typeof inner.text === "string" && inner.text.trim()) {
        parts.push(inner.text.trim());
      }
    } else if (block.type === "text" && typeof block.text === "string" && block.text.trim()) {
      parts.push(block.text.trim());
    } else if (block.type === "diff" && typeof block.path === "string") {
      const oldLen = typeof block.oldText === "string" ? block.oldText.split("\n").length : 0;
      const newLen = typeof block.newText === "string" ? block.newText.split("\n").length : 0;
      parts.push(`[diff] ${block.path} (-${oldLen}/+${newLen})`);
    } else if (block.type === "terminal" && typeof block.terminalId === "string") {
      parts.push(`[terminal:${block.terminalId}]`);
    }
  }
  if (parts.length === 0) return undefined;
  const combined = truncateText(parts.join("\n\n"), maxLen);
  return combined || undefined;
}

export function extractToolLocations(raw: unknown): string[] | undefined {
  if (!Array.isArray(raw) || raw.length === 0) return undefined;
  const out: string[] = [];
  for (const item of raw) {
    if (out.length >= 8) break;
    if (!item || typeof item !== "object") continue;
    const obj = item as Record<string, unknown>;
    const filePath = typeof obj.path === "string" ? obj.path.trim() : "";
    if (!filePath) continue;
    const line = typeof obj.line === "number" && Number.isFinite(obj.line) ? Math.trunc(obj.line) : null;
    const loc = line && line > 0 ? `${filePath}:${line}` : filePath;
    if (!out.includes(loc)) out.push(loc);
  }
  return out.length > 0 ? out : undefined;
}
