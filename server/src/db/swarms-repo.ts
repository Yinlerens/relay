import type { DatabaseSync, StatementSync } from "node:sqlite";
import type {
  SwarmBoardMessage,
  SwarmBoardMessageKind,
  SwarmMember,
  SwarmMemberState,
  SwarmRole,
  SwarmStatus,
  SwarmSummary,
  SwarmWorkspaceMode,
} from "../acp/types.js";
import { roundCredits4, safeJson } from "./types.js";

export class SwarmsRepository {
  private readonly stmtInsertSwarm: StatementSync;
  private readonly stmtDeleteSwarm: StatementSync;
  private readonly stmtGetSwarmRow: StatementSync;
  private readonly stmtListSwarmRows: StatementSync;
  private readonly stmtInsertMember: StatementSync;
  private readonly stmtListMembersBySwarm: StatementSync;
  private readonly stmtListAllMembers: StatementSync;
  private readonly stmtGetMember: StatementSync;
  private readonly stmtGetMemberBySession: StatementSync;
  private readonly stmtGetHeadSeq: StatementSync;
  private readonly stmtListAllHeadSeqs: StatementSync;
  private readonly stmtInsertMessage: StatementSync;
  private readonly stmtTouchSwarmUpdated: StatementSync;
  private readonly stmtUpdateMemberLastPost: StatementSync;
  private readonly stmtListMessagesSince: StatementSync;
  private readonly stmtListMessagesLimit: StatementSync;
  private readonly stmtListMessagesAll: StatementSync;

  constructor(private readonly db: DatabaseSync) {
    this.stmtInsertSwarm = db.prepare(
      `INSERT INTO swarms (
        id, title, cwd, coordinator_session_id, coordinator_agent_id,
        default_worker_agent_id, default_worker_model_id, status,
        created_at, updated_at
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`
    );
    this.stmtDeleteSwarm = db.prepare(`DELETE FROM swarms WHERE id = ?`);
    this.stmtGetSwarmRow = db.prepare(`SELECT * FROM swarms WHERE id = ?`);
    this.stmtListSwarmRows = db.prepare(`SELECT * FROM swarms ORDER BY updated_at DESC`);
    this.stmtInsertMember = db.prepare(
      `INSERT INTO swarm_members (
        swarm_id, name, role, session_id, agent_id, model_id,
        state, workspace_mode, worktree_path, worktree_branch,
        brief, last_read_seq, last_post_seq, created_at, updated_at
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 0, 0, ?, ?)`
    );
    this.stmtListMembersBySwarm = db.prepare(
      `SELECT sm.*,
              COALESCE(s.current_model_id, sm.model_id) AS resolved_model_id,
              COALESCE(s.total_credits, 0) AS total_credits
       FROM swarm_members sm
       LEFT JOIN sessions s ON s.id = sm.session_id
       WHERE sm.swarm_id = ?
       ORDER BY CASE WHEN sm.role = 'coordinator' THEN 0 ELSE 1 END, sm.created_at ASC`
    );
    this.stmtListAllMembers = db.prepare(
      `SELECT sm.*,
              COALESCE(s.current_model_id, sm.model_id) AS resolved_model_id,
              COALESCE(s.total_credits, 0) AS total_credits
       FROM swarm_members sm
       LEFT JOIN sessions s ON s.id = sm.session_id
       ORDER BY sm.swarm_id ASC, CASE WHEN sm.role = 'coordinator' THEN 0 ELSE 1 END, sm.created_at ASC`
    );
    this.stmtGetMember = db.prepare(
      `SELECT sm.*,
              COALESCE(s.current_model_id, sm.model_id) AS resolved_model_id,
              COALESCE(s.total_credits, 0) AS total_credits
       FROM swarm_members sm
       LEFT JOIN sessions s ON s.id = sm.session_id
       WHERE sm.swarm_id = ? AND sm.name = ?`
    );
    this.stmtGetMemberBySession = db.prepare(
      `SELECT sm.*,
              COALESCE(s.current_model_id, sm.model_id) AS resolved_model_id,
              COALESCE(s.total_credits, 0) AS total_credits
       FROM swarm_members sm
       LEFT JOIN sessions s ON s.id = sm.session_id
       WHERE sm.session_id = ?`
    );
    this.stmtGetHeadSeq = db.prepare(
      `SELECT COALESCE(MAX(seq), 0) AS head_seq FROM swarm_messages WHERE swarm_id = ?`
    );
    this.stmtListAllHeadSeqs = db.prepare(
      `SELECT swarm_id, COALESCE(MAX(seq), 0) AS head_seq
       FROM swarm_messages
       GROUP BY swarm_id`
    );
    this.stmtInsertMessage = db.prepare(
      `INSERT INTO swarm_messages (swarm_id, seq, sender, mentions_json, text, kind, created_at)
       VALUES (?, ?, ?, ?, ?, ?, ?)`
    );
    this.stmtTouchSwarmUpdated = db.prepare(`UPDATE swarms SET updated_at = ? WHERE id = ?`);
    this.stmtUpdateMemberLastPost = db.prepare(
      `UPDATE swarm_members SET last_post_seq = ?, updated_at = ? WHERE swarm_id = ? AND name = ?`
    );
    this.stmtListMessagesSince = db.prepare(
      `SELECT * FROM swarm_messages WHERE swarm_id = ? AND seq > ? ORDER BY seq ASC LIMIT ?`
    );
    this.stmtListMessagesLimit = db.prepare(
      `SELECT * FROM (
         SELECT * FROM swarm_messages WHERE swarm_id = ? ORDER BY seq DESC LIMIT ?
       ) ORDER BY seq ASC`
    );
    this.stmtListMessagesAll = db.prepare(
      `SELECT * FROM swarm_messages WHERE swarm_id = ? ORDER BY seq ASC`
    );
  }

  private mapSwarmMember(row: Record<string, unknown>, runningIds?: Set<string>): SwarmMember {
    const sessionId = String(row.session_id);
    const state = (String(row.state || "waiting") as SwarmMemberState) || "waiting";
    const isRunning = state !== "killed" && (runningIds ? runningIds.has(sessionId) : false);
    const rawCredits = Number(row.total_credits || 0);
    return {
      swarmId: String(row.swarm_id),
      name: String(row.name),
      role: row.role === "coordinator" ? "coordinator" : "worker",
      sessionId,
      agentId: String(row.agent_id),
      modelId: row.resolved_model_id
        ? String(row.resolved_model_id)
        : row.model_id
          ? String(row.model_id)
          : null,
      state,
      workspaceMode: row.workspace_mode === "worktree" ? "worktree" : "inherit",
      worktreePath: row.worktree_path ? String(row.worktree_path) : null,
      worktreeBranch: row.worktree_branch ? String(row.worktree_branch) : null,
      brief: String(row.brief || ""),
      totalCredits: roundCredits4(rawCredits),
      isRunning,
      lastReadSeq: Number(row.last_read_seq || 0),
      lastPostSeq: Number(row.last_post_seq || 0),
      createdAt: Number(row.created_at),
      updatedAt: Number(row.updated_at),
    };
  }

  private mapSwarmMessage(row: Record<string, unknown>): SwarmBoardMessage {
    return {
      id: Number(row.id),
      swarmId: String(row.swarm_id),
      seq: Number(row.seq),
      sender: String(row.sender),
      mentions: safeJson<string[]>(row.mentions_json, []),
      text: String(row.text || ""),
      kind: (String(row.kind || "post") as SwarmBoardMessageKind) || "post",
      createdAt: Number(row.created_at),
    };
  }

  private assembleSummary(
    row: Record<string, unknown>,
    members: SwarmMember[],
    headSeq: number
  ): SwarmSummary {
    const totalCredits = roundCredits4(members.reduce((sum, m) => sum + m.totalCredits, 0));
    const activeWorkerCount = members.filter(
      (m) => m.role === "worker" && m.state !== "killed" && (m.isRunning || m.state === "working")
    ).length;

    return {
      id: String(row.id),
      title: String(row.title),
      cwd: String(row.cwd),
      coordinatorSessionId: String(row.coordinator_session_id),
      coordinatorAgentId: String(row.coordinator_agent_id),
      defaultWorkerAgentId: String(row.default_worker_agent_id),
      defaultWorkerModelId: row.default_worker_model_id
        ? String(row.default_worker_model_id)
        : null,
      status: (String(row.status || "active") as SwarmStatus) || "active",
      headSeq,
      totalCredits,
      activeWorkerCount,
      members,
      createdAt: Number(row.created_at),
      updatedAt: Number(row.updated_at),
    };
  }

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
    this.stmtInsertSwarm.run(
      input.id,
      input.title,
      input.cwd,
      input.coordinatorSessionId,
      input.coordinatorAgentId,
      input.defaultWorkerAgentId,
      input.defaultWorkerModelId,
      input.status ?? "active",
      input.now,
      input.now
    );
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
    const sets: string[] = [];
    const values: unknown[] = [];

    const add = (col: string, val: unknown) => {
      sets.push(`${col} = ?`);
      values.push(val);
    };

    if (patch.title !== undefined) add("title", patch.title);
    if (patch.status !== undefined) add("status", patch.status);
    if (patch.defaultWorkerAgentId !== undefined)
      add("default_worker_agent_id", patch.defaultWorkerAgentId);
    if (patch.defaultWorkerModelId !== undefined)
      add("default_worker_model_id", patch.defaultWorkerModelId);
    add("updated_at", patch.updatedAt ?? Date.now());

    values.push(id);
    this.db.prepare(`UPDATE swarms SET ${sets.join(", ")} WHERE id = ?`).run(...(values as never[]));
  }

  deleteSwarm(id: string): boolean {
    const res = this.stmtDeleteSwarm.run(id);
    return Number(res.changes) > 0;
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
    this.stmtInsertMember.run(
      input.swarmId,
      input.name,
      input.role,
      input.sessionId,
      input.agentId,
      input.modelId,
      input.state ?? "waiting",
      input.workspaceMode ?? "inherit",
      input.worktreePath ?? null,
      input.worktreeBranch ?? null,
      input.brief ?? "",
      input.now,
      input.now
    );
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
    const sets: string[] = [];
    const values: unknown[] = [];

    const add = (col: string, val: unknown) => {
      sets.push(`${col} = ?`);
      values.push(val);
    };

    if (patch.modelId !== undefined) add("model_id", patch.modelId);
    if (patch.state !== undefined) add("state", patch.state);
    if (patch.workspaceMode !== undefined) add("workspace_mode", patch.workspaceMode);
    if (patch.worktreePath !== undefined) add("worktree_path", patch.worktreePath);
    if (patch.worktreeBranch !== undefined) add("worktree_branch", patch.worktreeBranch);
    if (patch.brief !== undefined) add("brief", patch.brief);
    if (patch.lastReadSeq !== undefined) add("last_read_seq", patch.lastReadSeq);
    if (patch.lastPostSeq !== undefined) add("last_post_seq", patch.lastPostSeq);
    add("updated_at", patch.updatedAt ?? Date.now());

    values.push(swarmId, name);
    this.db
      .prepare(`UPDATE swarm_members SET ${sets.join(", ")} WHERE swarm_id = ? AND name = ?`)
      .run(...(values as never[]));
  }

  listSwarmMembers(swarmId: string, runningIds?: Set<string>): SwarmMember[] {
    const rows = this.stmtListMembersBySwarm.all(swarmId) as Record<string, unknown>[];
    return rows.map((row) => this.mapSwarmMember(row, runningIds));
  }

  getSwarmMember(
    swarmId: string,
    name: string,
    runningIds?: Set<string>
  ): SwarmMember | null {
    const row = this.stmtGetMember.get(swarmId, name) as Record<string, unknown> | undefined;
    return row ? this.mapSwarmMember(row, runningIds) : null;
  }

  getSwarmMemberBySessionId(
    sessionId: string,
    runningIds?: Set<string>
  ): SwarmMember | null {
    const row = this.stmtGetMemberBySession.get(sessionId) as Record<string, unknown> | undefined;
    return row ? this.mapSwarmMember(row, runningIds) : null;
  }

  getSwarmHeadSeq(swarmId: string): number {
    const row = this.stmtGetHeadSeq.get(swarmId) as { head_seq?: number } | undefined;
    return Number(row?.head_seq || 0);
  }

  getSwarmSummary(id: string, runningIds?: Set<string>): SwarmSummary | null {
    const row = this.stmtGetSwarmRow.get(id) as Record<string, unknown> | undefined;
    if (!row) return null;
    const members = this.listSwarmMembers(id, runningIds);
    const headSeq = this.getSwarmHeadSeq(id);
    return this.assembleSummary(row, members, headSeq);
  }

  /**
   * Batch-loads all swarms with O(1) SQL queries (zero N+1, zero full messages scan).
   */
  listSwarms(runningIds?: Set<string>): SwarmSummary[] {
    const swarmRows = this.stmtListSwarmRows.all() as Record<string, unknown>[];
    if (swarmRows.length === 0) return [];

    const membersBySwarm = new Map<string, SwarmMember[]>();
    const allMemberRows = this.stmtListAllMembers.all() as Record<string, unknown>[];
    for (const row of allMemberRows) {
      const member = this.mapSwarmMember(row, runningIds);
      const list = membersBySwarm.get(member.swarmId);
      if (list) {
        list.push(member);
      } else {
        membersBySwarm.set(member.swarmId, [member]);
      }
    }

    const headSeqBySwarm = new Map<string, number>();
    const headRows = this.stmtListAllHeadSeqs.all() as Array<{
      swarm_id: string;
      head_seq: number;
    }>;
    for (const row of headRows) {
      headSeqBySwarm.set(String(row.swarm_id), Number(row.head_seq || 0));
    }

    return swarmRows.map((row) => {
      const id = String(row.id);
      return this.assembleSummary(
        row,
        membersBySwarm.get(id) ?? [],
        headSeqBySwarm.get(id) ?? 0
      );
    });
  }

  appendSwarmMessage(input: {
    swarmId: string;
    sender: string;
    mentions: string[];
    text: string;
    kind: SwarmBoardMessageKind;
    createdAt?: number;
  }): SwarmBoardMessage {
    const now = input.createdAt ?? Date.now();
    this.db.exec("BEGIN IMMEDIATE");
    try {
      const seq = this.getSwarmHeadSeq(input.swarmId) + 1;
      const res = this.stmtInsertMessage.run(
        input.swarmId,
        seq,
        input.sender,
        JSON.stringify(input.mentions),
        input.text,
        input.kind,
        now
      );
      this.stmtTouchSwarmUpdated.run(now, input.swarmId);
      this.stmtUpdateMemberLastPost.run(seq, now, input.swarmId, input.sender);
      this.db.exec("COMMIT");

      return {
        id: Number(res.lastInsertRowid),
        swarmId: input.swarmId,
        seq,
        sender: input.sender,
        mentions: input.mentions,
        text: input.text,
        kind: input.kind,
        createdAt: now,
      };
    } catch (err) {
      this.db.exec("ROLLBACK");
      throw err;
    }
  }

  listSwarmMessages(
    swarmId: string,
    opts?: { since?: number; seqs?: number[]; limit?: number }
  ): SwarmBoardMessage[] {
    if (opts?.seqs && opts.seqs.length > 0) {
      const cleanSeqs = opts.seqs
        .map((n) => Math.trunc(Number(n)))
        .filter((n) => Number.isFinite(n) && n > 0);
      if (cleanSeqs.length === 0) return [];
      const placeholders = cleanSeqs.map(() => "?").join(", ");
      const rows = this.db
        .prepare(
          `SELECT * FROM swarm_messages WHERE swarm_id = ? AND seq IN (${placeholders}) ORDER BY seq ASC`
        )
        .all(swarmId, ...cleanSeqs) as Record<string, unknown>[];
      return rows.map((row) => this.mapSwarmMessage(row));
    }

    if (opts?.since !== undefined) {
      const since = Math.max(0, Math.trunc(Number(opts.since) || 0));
      const limit = Math.min(200, Math.max(1, Math.trunc(Number(opts.limit ?? 50) || 50)));
      const rows = this.stmtListMessagesSince.all(swarmId, since, limit) as Record<string, unknown>[];
      return rows.map((row) => this.mapSwarmMessage(row));
    }

    if (opts?.limit !== undefined) {
      const limit = Math.min(200, Math.max(1, Math.trunc(Number(opts.limit) || 20)));
      const rows = this.stmtListMessagesLimit.all(swarmId, limit) as Record<string, unknown>[];
      return rows.map((row) => this.mapSwarmMessage(row));
    }

    const rows = this.stmtListMessagesAll.all(swarmId) as Record<string, unknown>[];
    return rows.map((row) => this.mapSwarmMessage(row));
  }
}
