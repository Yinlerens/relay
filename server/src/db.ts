import { DatabaseSync } from "node:sqlite";
import type {
  AcpConfigOption,
  AcpModeInfo,
  AcpModelInfo,
  AcpSlashCommand,
  AttachmentRef,
  SwarmBoardMessage,
  SwarmBoardMessageKind,
  SwarmMember,
  SwarmMemberState,
  SwarmRole,
  SwarmStatus,
  SwarmSummary,
  SwarmWorkspaceMode,
  ToolActivityItem,
  UsageStats,
} from "./acp/types.js";
import { GamesRepository } from "./db/games-repo.js";
import { initializeDatabase } from "./db/schema.js";
import { SessionsRepository } from "./db/sessions-repo.js";
import { SwarmsRepository } from "./db/swarms-repo.js";
import type {
  MessageRecord,
  MessageStatus,
  RelayDatabaseOptions,
  SessionSummary,
  SilverPullRecord,
  UploadRecord,
  WuwaPullRecord,
  WuwaResonatorHistoryEntry,
  ZzzAgentHistoryEntry,
} from "./db/types.js";

export type {
  MessageRecord,
  MessageStatus,
  RelayDatabaseOptions,
  SessionSummary,
  SilverPullRecord,
  UploadRecord,
  WuwaPullRecord,
  WuwaResonatorHistoryEntry,
  ZzzAgentHistoryEntry,
} from "./db/types.js";

/**
 * Facade over domain-split SQLite repositories (`sessions`, `swarms`, `games`).
 * Preserves full backward compatibility for existing callers while exposing modular repos.
 */
export class RelayDatabase {
  private readonly db: DatabaseSync;
  readonly sessions: SessionsRepository;
  readonly swarms: SwarmsRepository;
  readonly games: GamesRepository;
  private closed = false;

  constructor(dbPath: string, options?: RelayDatabaseOptions) {
    this.db = new DatabaseSync(dbPath);
    initializeDatabase(this.db, options);
    this.sessions = new SessionsRepository(this.db);
    this.swarms = new SwarmsRepository(this.db);
    this.games = new GamesRepository(this.db);
  }

  // MARK: - Sessions, Messages, Uploads & Settings

  listSessions(runningIds?: Set<string>): SessionSummary[] {
    return this.sessions.listSessions(runningIds);
  }

  getSession(id: string, runningIds?: Set<string>): SessionSummary | null {
    return this.sessions.getSession(id, runningIds);
  }

  createSession(input: {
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
    swarmId?: string | null;
    swarmRole?: SwarmRole | null;
    swarmMemberName?: string | null;
    worktreeBranch?: string | null;
    titleCustomized?: boolean;
    now: number;
  }): SessionSummary {
    return this.sessions.createSession(input);
  }

  updateSession(
    id: string,
    patch: Partial<{
      acpSessionId: string | null;
      title: string;
      currentModelId: string | null;
      currentModeId: string | null;
      availableModels: AcpModelInfo[];
      availableModes: AcpModeInfo[];
      configOptions: AcpConfigOption[];
      availableCommands: AcpSlashCommand[];
      contextUsed: number;
      contextSize: number;
      swarmId: string | null;
      swarmRole: SwarmRole | null;
      swarmMemberName: string | null;
      worktreeBranch: string | null;
      pinned: boolean;
      titleCustomized: boolean;
      updatedAt: number;
      touchUpdatedAt: boolean;
    }>
  ): void {
    this.sessions.updateSession(id, patch);
  }

  getLatestAgentModels(
    agentId: string
  ): { models: AcpModelInfo[]; defaultModelId: string | null } | null {
    return this.sessions.getLatestAgentModels(agentId);
  }

  deleteSession(id: string): boolean {
    return this.sessions.deleteSession(id);
  }

  listMessages(sessionId: string): MessageRecord[] {
    return this.sessions.listMessages(sessionId);
  }

  createMessage(msg: MessageRecord): MessageRecord {
    return this.sessions.createMessage(msg);
  }

  updateMessage(
    id: string,
    patch: Partial<{
      content: string;
      thinking: string;
      attachments: AttachmentRef[];
      toolCalls: ToolActivityItem[];
      usage: UsageStats | null;
      status: MessageStatus;
    }>
  ): void {
    this.sessions.updateMessage(id, patch);
  }

  createUpload(upload: UploadRecord): UploadRecord {
    return this.sessions.createUpload(upload);
  }

  getUpload(id: string): UploadRecord | null {
    return this.sessions.getUpload(id);
  }

  listUploads(): UploadRecord[] {
    return this.sessions.listUploads();
  }

  deleteUpload(id: string): boolean {
    return this.sessions.deleteUpload(id);
  }

  listSessionAttachmentIds(sessionId: string): string[] {
    return this.sessions.listSessionAttachmentIds(sessionId);
  }

  listAllReferencedAttachmentIds(): Set<string> {
    return this.sessions.listAllReferencedAttachmentIds();
  }

  getSetting(key: string): string | null {
    return this.sessions.getSetting(key);
  }

  setSetting(key: string, value: string): void {
    this.sessions.setSetting(key, value);
  }

  // MARK: - Swarms

  createSwarm(input: {
    id: string;
    title: string;
    cwd: string;
    coordinatorSessionId: string;
    coordinatorAgentId: string;
    defaultWorkerAgentId: string;
    defaultWorkerModelId: string | null;
    status?: SwarmStatus;
    now: number;
  }): void {
    this.swarms.createSwarm(input);
  }

  updateSwarm(
    id: string,
    patch: Partial<{
      title: string;
      status: SwarmStatus;
      defaultWorkerAgentId: string;
      defaultWorkerModelId: string | null;
      updatedAt: number;
    }>
  ): void {
    this.swarms.updateSwarm(id, patch);
  }

  deleteSwarm(id: string): boolean {
    return this.swarms.deleteSwarm(id);
  }

  addSwarmMember(input: {
    swarmId: string;
    name: string;
    role: SwarmRole;
    sessionId: string;
    agentId: string;
    modelId: string | null;
    state?: SwarmMemberState;
    workspaceMode?: SwarmWorkspaceMode;
    worktreePath?: string | null;
    worktreeBranch?: string | null;
    brief?: string;
    now: number;
  }): void {
    this.swarms.addSwarmMember(input);
  }

  updateSwarmMember(
    swarmId: string,
    name: string,
    patch: Partial<{
      modelId: string | null;
      state: SwarmMemberState;
      workspaceMode: SwarmWorkspaceMode;
      worktreePath: string | null;
      worktreeBranch: string | null;
      brief: string;
      lastReadSeq: number;
      lastPostSeq: number;
      updatedAt: number;
    }>
  ): void {
    this.swarms.updateSwarmMember(swarmId, name, patch);
  }

  listSwarmMembers(swarmId: string, runningIds?: Set<string>): SwarmMember[] {
    return this.swarms.listSwarmMembers(swarmId, runningIds);
  }

  getSwarmMember(
    swarmId: string,
    name: string,
    runningIds?: Set<string>
  ): SwarmMember | null {
    return this.swarms.getSwarmMember(swarmId, name, runningIds);
  }

  getSwarmMemberBySessionId(
    sessionId: string,
    runningIds?: Set<string>
  ): SwarmMember | null {
    return this.swarms.getSwarmMemberBySessionId(sessionId, runningIds);
  }

  getSwarmHeadSeq(swarmId: string): number {
    return this.swarms.getSwarmHeadSeq(swarmId);
  }

  getSwarmSummary(id: string, runningIds?: Set<string>): SwarmSummary | null {
    return this.swarms.getSwarmSummary(id, runningIds);
  }

  listSwarms(runningIds?: Set<string>): SwarmSummary[] {
    return this.swarms.listSwarms(runningIds);
  }

  appendSwarmMessage(input: {
    swarmId: string;
    sender: string;
    mentions: string[];
    text: string;
    kind: SwarmBoardMessageKind;
    createdAt?: number;
  }): SwarmBoardMessage {
    return this.swarms.appendSwarmMessage(input);
  }

  listSwarmMessages(
    swarmId: string,
    opts?: { since?: number; seqs?: number[]; limit?: number }
  ): SwarmBoardMessage[] {
    return this.swarms.listSwarmMessages(swarmId, opts);
  }

  // MARK: - WaveShelf (鸣潮) & Zenless Zone Zero (绝区零)

  countWuwaPulls(playerId?: string): number {
    return this.games.countWuwaPulls(playerId);
  }

  listWuwaPulls(playerId?: string): WuwaPullRecord[] {
    return this.games.listWuwaPulls(playerId);
  }

  mergeWuwaPulls(records: WuwaPullRecord[]): { added: number; total: number } {
    return this.games.mergeWuwaPulls(records);
  }

  countWuwaResonatorHistory(gameRoleId?: string): number {
    return this.games.countWuwaResonatorHistory(gameRoleId);
  }

  listWuwaResonatorHistory(gameRoleId?: string): WuwaResonatorHistoryEntry[] {
    return this.games.listWuwaResonatorHistory(gameRoleId);
  }

  mergeWuwaResonatorHistory(entries: WuwaResonatorHistoryEntry[]): {
    added: number;
    total: number;
  } {
    return this.games.mergeWuwaResonatorHistory(entries);
  }

  countZzzAgentHistory(gameRoleId?: string): number {
    return this.games.countZzzAgentHistory(gameRoleId);
  }

  listZzzAgentHistory(gameRoleId?: string): ZzzAgentHistoryEntry[] {
    return this.games.listZzzAgentHistory(gameRoleId);
  }

  mergeZzzAgentHistory(entries: ZzzAgentHistoryEntry[]): {
    added: number;
    total: number;
  } {
    return this.games.mergeZzzAgentHistory(entries);
  }

  // MARK: - Silver Palace (白银之城)

  countSilverPulls(roleId?: string): number {
    return this.games.countSilverPulls(roleId);
  }

  listSilverPulls(roleId?: string): SilverPullRecord[] {
    return this.games.listSilverPulls(roleId);
  }

  mergeSilverPulls(records: SilverPullRecord[]): { added: number; total: number } {
    return this.games.mergeSilverPulls(records);
  }

  close(): void {
    if (this.closed) return;
    this.closed = true;
    this.db.close();
  }
}
