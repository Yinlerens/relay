import type { DatabaseSync, StatementSync } from "node:sqlite";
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
import {
  roundCredits4,
  safeJson,
  type MessageRecord,
  type MessageStatus,
  type SessionSummary,
  type UploadRecord,
} from "./types.js";

function extractCredits(role: string, usage: UsageStats | null | undefined): number {
  if (role !== "assistant" || !usage) return 0;
  return typeof usage.credits === "number" && Number.isFinite(usage.credits) ? usage.credits : 0;
}

export class SessionsRepository {
  private readonly stmtListSessions: StatementSync;
  private readonly stmtGetSession: StatementSync;
  private readonly stmtInsertSession: StatementSync;
  private readonly stmtDeleteSession: StatementSync;
  private readonly stmtLatestAgentModels: StatementSync;
  private readonly stmtListMessages: StatementSync;
  private readonly stmtInsertMessage: StatementSync;
  private readonly stmtRecomputeSessionCredits: StatementSync;
  private readonly stmtRecomputeSessionCreditsByMsg: StatementSync;
  private readonly stmtInsertUpload: StatementSync;
  private readonly stmtGetUpload: StatementSync;
  private readonly stmtListUploads: StatementSync;
  private readonly stmtDeleteUpload: StatementSync;
  private readonly stmtSessionAttachmentJson: StatementSync;
  private readonly stmtAllAttachmentJson: StatementSync;
  private readonly stmtGetSetting: StatementSync;
  private readonly stmtSetSetting: StatementSync;

  constructor(private readonly db: DatabaseSync) {
    this.stmtListSessions = db.prepare(
      `SELECT * FROM sessions ORDER BY pinned DESC, updated_at DESC`
    );
    this.stmtGetSession = db.prepare(`SELECT * FROM sessions WHERE id = ?`);
    this.stmtInsertSession = db.prepare(
      `INSERT INTO sessions (
        id, agent_id, acp_session_id, title, cwd,
        current_model_id, current_mode_id,
        available_models_json, available_modes_json,
        config_options_json, available_commands_json,
        context_used, context_size, total_credits,
        swarm_id, swarm_role, swarm_member_name, worktree_branch,
        pinned, title_customized, created_at, updated_at
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 0, 0, 0, ?, ?, ?, ?, 0, ?, ?, ?)`
    );
    this.stmtDeleteSession = db.prepare(`DELETE FROM sessions WHERE id = ?`);
    this.stmtLatestAgentModels = db.prepare(
      `SELECT current_model_id, available_models_json
       FROM sessions
       WHERE agent_id = ?
         AND available_models_json IS NOT NULL
         AND available_models_json != '[]'
       ORDER BY updated_at DESC
       LIMIT 5`
    );
    this.stmtListMessages = db.prepare(
      `SELECT * FROM messages WHERE session_id = ? ORDER BY created_at ASC`
    );
    this.stmtInsertMessage = db.prepare(
      `INSERT INTO messages (
        id, session_id, role, content, thinking,
        attachments_json, tool_calls_json, usage_json,
        credits, has_attachments, status, created_at
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`
    );
    this.stmtRecomputeSessionCredits = db.prepare(
      `UPDATE sessions
       SET total_credits = COALESCE((
         SELECT SUM(credits) FROM messages WHERE session_id = sessions.id AND role = 'assistant'
       ), 0)
       WHERE id = ?`
    );
    this.stmtRecomputeSessionCreditsByMsg = db.prepare(
      `UPDATE sessions
       SET total_credits = COALESCE((
         SELECT SUM(credits) FROM messages WHERE session_id = sessions.id AND role = 'assistant'
       ), 0)
       WHERE id = (SELECT session_id FROM messages WHERE id = ?)`
    );
    this.stmtInsertUpload = db.prepare(
      `INSERT INTO uploads (id, filename, mime_type, size_bytes, disk_path, created_at)
       VALUES (?, ?, ?, ?, ?, ?)`
    );
    this.stmtGetUpload = db.prepare(`SELECT * FROM uploads WHERE id = ?`);
    this.stmtListUploads = db.prepare(`SELECT * FROM uploads ORDER BY created_at ASC`);
    this.stmtDeleteUpload = db.prepare(`DELETE FROM uploads WHERE id = ?`);
    this.stmtSessionAttachmentJson = db.prepare(
      `SELECT attachments_json
       FROM messages
       WHERE session_id = ? AND has_attachments = 1`
    );
    this.stmtAllAttachmentJson = db.prepare(
      `SELECT attachments_json
       FROM messages
       WHERE has_attachments = 1`
    );
    this.stmtGetSetting = db.prepare(`SELECT value FROM settings WHERE key = ?`);
    this.stmtSetSetting = db.prepare(
      `INSERT INTO settings (key, value) VALUES (?, ?)
       ON CONFLICT(key) DO UPDATE SET value = excluded.value`
    );
  }

  private mapSession(row: Record<string, unknown>, runningIds?: Set<string>): SessionSummary {
    const id = String(row.id);
    return {
      id,
      agentId: String(row.agent_id),
      acpSessionId: row.acp_session_id ? String(row.acp_session_id) : null,
      title: String(row.title),
      cwd: String(row.cwd),
      currentModelId: row.current_model_id ? String(row.current_model_id) : null,
      currentModeId: row.current_mode_id ? String(row.current_mode_id) : null,
      availableModels: safeJson<AcpModelInfo[]>(row.available_models_json, []),
      availableModes: safeJson<AcpModeInfo[]>(row.available_modes_json, []),
      configOptions: safeJson<AcpConfigOption[]>(row.config_options_json, []),
      availableCommands: safeJson<AcpSlashCommand[]>(row.available_commands_json, []),
      contextUsed: Number(row.context_used || 0),
      contextSize: Number(row.context_size || 0),
      totalCredits: roundCredits4(Number(row.total_credits || 0)),
      isRunning: runningIds ? runningIds.has(id) : false,
      swarmId: row.swarm_id ? String(row.swarm_id) : null,
      swarmRole:
        row.swarm_role === "coordinator" || row.swarm_role === "worker"
          ? row.swarm_role
          : null,
      swarmMemberName: row.swarm_member_name ? String(row.swarm_member_name) : null,
      worktreeBranch: row.worktree_branch ? String(row.worktree_branch) : null,
      pinned: Boolean(row.pinned),
      titleCustomized: Boolean(row.title_customized),
      createdAt: Number(row.created_at),
      updatedAt: Number(row.updated_at),
    };
  }

  private mapMessage(row: Record<string, unknown>): MessageRecord {
    return {
      id: String(row.id),
      sessionId: String(row.session_id),
      role: row.role === "user" ? "user" : "assistant",
      content: String(row.content || ""),
      thinking: String(row.thinking || ""),
      attachments: safeJson<AttachmentRef[]>(row.attachments_json, []),
      toolCalls: safeJson<ToolActivityItem[]>(row.tool_calls_json, []),
      usage: safeJson<UsageStats | null>(row.usage_json, null),
      status: (row.status as MessageStatus) || "completed",
      createdAt: Number(row.created_at),
    };
  }

  listSessions(runningIds?: Set<string>): SessionSummary[] {
    const rows = this.stmtListSessions.all() as Record<string, unknown>[];
    return rows.map((row) => this.mapSession(row, runningIds));
  }

  getSession(id: string, runningIds?: Set<string>): SessionSummary | null {
    const row = this.stmtGetSession.get(id) as Record<string, unknown> | undefined;
    return row ? this.mapSession(row, runningIds) : null;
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
    this.stmtInsertSession.run(
      input.id,
      input.agentId,
      input.acpSessionId,
      input.title,
      input.cwd,
      input.currentModelId,
      input.currentModeId,
      JSON.stringify(input.availableModels),
      JSON.stringify(input.availableModes),
      JSON.stringify(input.configOptions),
      JSON.stringify(input.availableCommands),
      input.swarmId ?? null,
      input.swarmRole ?? null,
      input.swarmMemberName ?? null,
      input.worktreeBranch ?? null,
      input.titleCustomized ? 1 : 0,
      input.now,
      input.now
    );
    return this.getSession(input.id)!;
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
    const sets: string[] = [];
    const values: unknown[] = [];

    const add = (col: string, val: unknown) => {
      sets.push(`${col} = ?`);
      values.push(val);
    };

    if (patch.acpSessionId !== undefined) add("acp_session_id", patch.acpSessionId);
    if (patch.title !== undefined) add("title", patch.title);
    if (patch.currentModelId !== undefined) add("current_model_id", patch.currentModelId);
    if (patch.currentModeId !== undefined) add("current_mode_id", patch.currentModeId);
    if (patch.availableModels !== undefined)
      add("available_models_json", JSON.stringify(patch.availableModels));
    if (patch.availableModes !== undefined)
      add("available_modes_json", JSON.stringify(patch.availableModes));
    if (patch.configOptions !== undefined)
      add("config_options_json", JSON.stringify(patch.configOptions));
    if (patch.availableCommands !== undefined)
      add("available_commands_json", JSON.stringify(patch.availableCommands));
    if (patch.contextUsed !== undefined) add("context_used", patch.contextUsed);
    if (patch.contextSize !== undefined) add("context_size", patch.contextSize);
    if (patch.swarmId !== undefined) add("swarm_id", patch.swarmId);
    if (patch.swarmRole !== undefined) add("swarm_role", patch.swarmRole);
    if (patch.swarmMemberName !== undefined) add("swarm_member_name", patch.swarmMemberName);
    if (patch.worktreeBranch !== undefined) add("worktree_branch", patch.worktreeBranch);
    if (patch.pinned !== undefined) add("pinned", patch.pinned ? 1 : 0);
    if (patch.titleCustomized !== undefined) add("title_customized", patch.titleCustomized ? 1 : 0);
    if (patch.updatedAt !== undefined) {
      add("updated_at", patch.updatedAt);
    } else if (patch.touchUpdatedAt !== false) {
      add("updated_at", Date.now());
    }

    if (sets.length === 0) return;
    values.push(id);
    this.db.prepare(`UPDATE sessions SET ${sets.join(", ")} WHERE id = ?`).run(...(values as never[]));
  }

  getLatestAgentModels(
    agentId: string
  ): { models: AcpModelInfo[]; defaultModelId: string | null } | null {
    const rows = this.stmtLatestAgentModels.all(agentId) as Record<string, unknown>[];
    for (const row of rows) {
      const models = safeJson<AcpModelInfo[]>(row.available_models_json, []);
      if (models.length > 0) {
        return {
          models,
          defaultModelId: row.current_model_id
            ? String(row.current_model_id)
            : models[0]?.modelId ?? null,
        };
      }
    }
    return null;
  }

  deleteSession(id: string): boolean {
    const res = this.stmtDeleteSession.run(id);
    return Number(res.changes) > 0;
  }

  listMessages(sessionId: string): MessageRecord[] {
    const rows = this.stmtListMessages.all(sessionId) as Record<string, unknown>[];
    return rows.map((row) => this.mapMessage(row));
  }

  createMessage(msg: MessageRecord): MessageRecord {
    const credits = extractCredits(msg.role, msg.usage);
    const hasAttachments = msg.attachments.length > 0 ? 1 : 0;
    this.stmtInsertMessage.run(
      msg.id,
      msg.sessionId,
      msg.role,
      msg.content,
      msg.thinking,
      JSON.stringify(msg.attachments),
      JSON.stringify(msg.toolCalls),
      msg.usage ? JSON.stringify(msg.usage) : null,
      credits,
      hasAttachments,
      msg.status,
      msg.createdAt
    );
    if (msg.role === "assistant" && credits !== 0) {
      this.stmtRecomputeSessionCredits.run(msg.sessionId);
    }
    return msg;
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
    const sets: string[] = [];
    const values: unknown[] = [];

    if (patch.content !== undefined) {
      sets.push("content = ?");
      values.push(patch.content);
    }
    if (patch.thinking !== undefined) {
      sets.push("thinking = ?");
      values.push(patch.thinking);
    }
    if (patch.attachments !== undefined) {
      sets.push("attachments_json = ?");
      values.push(JSON.stringify(patch.attachments));
      sets.push("has_attachments = ?");
      values.push(patch.attachments.length > 0 ? 1 : 0);
    }
    if (patch.toolCalls !== undefined) {
      sets.push("tool_calls_json = ?");
      values.push(JSON.stringify(patch.toolCalls));
    }
    if (patch.usage !== undefined) {
      sets.push("usage_json = ?");
      values.push(patch.usage ? JSON.stringify(patch.usage) : null);
      const rawCredits =
        patch.usage && typeof patch.usage.credits === "number" && Number.isFinite(patch.usage.credits)
          ? patch.usage.credits
          : 0;
      sets.push("credits = CASE WHEN role = 'assistant' THEN ? ELSE 0 END");
      values.push(rawCredits);
    }
    if (patch.status !== undefined) {
      sets.push("status = ?");
      values.push(patch.status);
    }
    if (sets.length === 0) return;

    values.push(id);
    this.db.prepare(`UPDATE messages SET ${sets.join(", ")} WHERE id = ?`).run(...(values as never[]));
    if (patch.usage !== undefined) {
      this.stmtRecomputeSessionCreditsByMsg.run(id);
    }
  }

  createUpload(upload: UploadRecord): UploadRecord {
    this.stmtInsertUpload.run(
      upload.id,
      upload.filename,
      upload.mimeType,
      upload.sizeBytes,
      upload.diskPath,
      upload.createdAt
    );
    return upload;
  }

  getUpload(id: string): UploadRecord | null {
    const row = this.stmtGetUpload.get(id) as Record<string, unknown> | undefined;
    if (!row) return null;
    return {
      id: String(row.id),
      filename: String(row.filename),
      mimeType: String(row.mime_type),
      sizeBytes: Number(row.size_bytes),
      diskPath: String(row.disk_path),
      createdAt: Number(row.created_at),
    };
  }

  listUploads(): UploadRecord[] {
    const rows = this.stmtListUploads.all() as Record<string, unknown>[];
    return rows.map((row) => ({
      id: String(row.id),
      filename: String(row.filename),
      mimeType: String(row.mime_type),
      sizeBytes: Number(row.size_bytes),
      diskPath: String(row.disk_path),
      createdAt: Number(row.created_at),
    }));
  }

  deleteUpload(id: string): boolean {
    const res = this.stmtDeleteUpload.run(id);
    return Number(res.changes) > 0;
  }

  listSessionAttachmentIds(sessionId: string): string[] {
    const rows = this.stmtSessionAttachmentJson.all(sessionId) as Array<{
      attachments_json?: string;
    }>;
    const ids = new Set<string>();
    for (const row of rows) {
      for (const att of safeJson<AttachmentRef[]>(row.attachments_json, [])) {
        if (att?.id) ids.add(att.id);
      }
    }
    return Array.from(ids);
  }

  listAllReferencedAttachmentIds(): Set<string> {
    const rows = this.stmtAllAttachmentJson.all() as Array<{ attachments_json?: string }>;
    const ids = new Set<string>();
    for (const row of rows) {
      for (const att of safeJson<AttachmentRef[]>(row.attachments_json, [])) {
        if (att?.id) ids.add(att.id);
      }
    }
    return ids;
  }

  getSetting(key: string): string | null {
    const row = this.stmtGetSetting.get(key) as Record<string, unknown> | undefined;
    return row ? String(row.value) : null;
  }

  setSetting(key: string, value: string): void {
    this.stmtSetSetting.run(key, value);
  }
}
