import type {
  AcpConfigOption,
  AcpModeInfo,
  AcpModelInfo,
  AcpSlashCommand,
  AttachmentRef,
  SwarmRole,
  ToolActivityItem,
  UsageStats,
} from "../acp/types.js";

export interface WuwaPullRecord {
  id: string;
  playerId: string;
  poolType: number;
  resourceId: number;
  qualityLevel: number;
  resourceType: string;
  name: string;
  count: number;
  pulledAt: string;
  languageCode: string;
  occurrence: number;
  importedAt: string;
}

export interface WuwaResonatorHistoryEntry {
  id: number;
  gameRoleId: string;
  resonatorId: number;
  fingerprint: string;
  recordedAt: string;
  level: number;
  chainLevel: number;
  weaponName: string;
  weaponLevel: number;
  weaponResonanceLevel: number;
  attributes: unknown[];
  echoes: unknown[];
  detail: Record<string, unknown> | null;
}

export interface ZzzAgentHistoryEntry {
  id: number;
  gameRoleId: string;
  agentId: number;
  fingerprint: string;
  recordedAt: string;
  level: number;
  rank: number;
  weaponName: string;
  weaponLevel: number;
  weaponStar: number;
  validHits: number;
  equipRating: string;
  properties: unknown[];
  discs: unknown[];
  detail: Record<string, unknown> | null;
}

export interface SilverPullRecord {
  id: string;
  roleId: string;
  poolId: number;
  poolTypeName: string;
  itemTypeName: string;
  itemName: string;
  level: number;
  pulledAt: string;
  seq: number;
  occurrence: number;
  importedAt: string;
}

export interface SessionSummary {
  id: string;
  agentId: string;
  acpSessionId: string | null;
  title: string;
  cwd: string;
  currentModelId: string | null;
  currentModeId: string | null;
  availableModels: AcpModelInfo[];
  availableModes: AcpModeInfo[];
  configOptions: AcpConfigOption[];
  availableCommands: AcpSlashCommand[];
  contextUsed: number;
  contextSize: number;
  totalCredits: number;
  isRunning: boolean;
  swarmId: string | null;
  swarmRole: SwarmRole | null;
  swarmMemberName: string | null;
  worktreeBranch: string | null;
  pinned: boolean;
  titleCustomized?: boolean;
  createdAt: number;
  updatedAt: number;
}

export type MessageStatus = "completed" | "streaming" | "cancelled" | "error";

export interface MessageRecord {
  id: string;
  sessionId: string;
  role: "user" | "assistant";
  content: string;
  thinking: string;
  attachments: AttachmentRef[];
  toolCalls: ToolActivityItem[];
  usage: UsageStats | null;
  status: MessageStatus;
  createdAt: number;
}

export interface UploadRecord {
  id: string;
  filename: string;
  mimeType: string;
  sizeBytes: number;
  diskPath: string;
  createdAt: number;
}

export interface RelayDatabaseOptions {
  /**
   * Reset interrupted `streaming` messages to `error` and `working` swarm members to `waiting`.
   * Defaults to true for primary server startup; pass false for secondary read-only/inspection connections.
   */
  recoverInterruptedState?: boolean;
}

export function safeJson<T>(raw: unknown, fallback: T): T {
  if (typeof raw !== "string" || !raw) {
    return fallback;
  }
  try {
    return JSON.parse(raw) as T;
  } catch {
    return fallback;
  }
}

export function roundCredits4(value: number): number {
  return Number.isFinite(value) ? Math.round(value * 10_000) / 10_000 : 0;
}

export function parseIsoTimestampMs(raw: string): number {
  const trimmed = String(raw || "").trim();
  if (!trimmed) return Number.NaN;
  const withT = trimmed.includes("T") ? trimmed : trimmed.replace(" ", "T");
  const normalized = withT.replace(/(\.\d{3})\d+/, "$1");
  return Date.parse(normalized);
}

export function compareRecordedAtAsc(a: string, b: string): number {
  const msA = parseIsoTimestampMs(a);
  const msB = parseIsoTimestampMs(b);
  if (Number.isFinite(msA) && Number.isFinite(msB) && msA !== msB) {
    return msA - msB;
  }
  return a.localeCompare(b);
}
