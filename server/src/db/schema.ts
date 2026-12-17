import type { DatabaseSync } from "node:sqlite";
import type { RelayDatabaseOptions } from "./types.js";

export const CURRENT_SCHEMA_VERSION = 2;

export function initializeDatabase(
  db: DatabaseSync,
  options?: RelayDatabaseOptions
): void {
  db.exec("PRAGMA journal_mode = WAL;");
  db.exec("PRAGMA busy_timeout = 5000;");
  db.exec("PRAGMA foreign_keys = ON;");
  db.exec("PRAGMA synchronous = NORMAL;");

  db.exec(`
    CREATE TABLE IF NOT EXISTS sessions (
      id TEXT PRIMARY KEY,
      agent_id TEXT NOT NULL,
      acp_session_id TEXT,
      title TEXT NOT NULL,
      cwd TEXT NOT NULL,
      current_model_id TEXT,
      current_mode_id TEXT,
      available_models_json TEXT NOT NULL DEFAULT '[]',
      available_modes_json TEXT NOT NULL DEFAULT '[]',
      config_options_json TEXT NOT NULL DEFAULT '[]',
      available_commands_json TEXT NOT NULL DEFAULT '[]',
      context_used INTEGER NOT NULL DEFAULT 0,
      context_size INTEGER NOT NULL DEFAULT 0,
      total_credits REAL NOT NULL DEFAULT 0,
      swarm_id TEXT,
      swarm_role TEXT,
      swarm_member_name TEXT,
      worktree_branch TEXT,
      pinned INTEGER NOT NULL DEFAULT 0,
      title_customized INTEGER NOT NULL DEFAULT 0,
      created_at INTEGER NOT NULL,
      updated_at INTEGER NOT NULL
    );

    CREATE TABLE IF NOT EXISTS messages (
      id TEXT PRIMARY KEY,
      session_id TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
      role TEXT NOT NULL,
      content TEXT NOT NULL DEFAULT '',
      thinking TEXT NOT NULL DEFAULT '',
      attachments_json TEXT NOT NULL DEFAULT '[]',
      tool_calls_json TEXT NOT NULL DEFAULT '[]',
      usage_json TEXT,
      credits REAL NOT NULL DEFAULT 0,
      has_attachments INTEGER NOT NULL DEFAULT 0,
      status TEXT NOT NULL DEFAULT 'completed',
      created_at INTEGER NOT NULL
    );

    CREATE TABLE IF NOT EXISTS uploads (
      id TEXT PRIMARY KEY,
      filename TEXT NOT NULL,
      mime_type TEXT NOT NULL,
      size_bytes INTEGER NOT NULL,
      disk_path TEXT NOT NULL,
      created_at INTEGER NOT NULL
    );

    CREATE TABLE IF NOT EXISTS settings (
      key TEXT PRIMARY KEY,
      value TEXT NOT NULL
    );

    CREATE TABLE IF NOT EXISTS swarms (
      id TEXT PRIMARY KEY,
      title TEXT NOT NULL,
      cwd TEXT NOT NULL,
      coordinator_session_id TEXT NOT NULL,
      coordinator_agent_id TEXT NOT NULL,
      default_worker_agent_id TEXT NOT NULL,
      default_worker_model_id TEXT,
      status TEXT NOT NULL DEFAULT 'active',
      created_at INTEGER NOT NULL,
      updated_at INTEGER NOT NULL
    );

    CREATE TABLE IF NOT EXISTS swarm_members (
      swarm_id TEXT NOT NULL REFERENCES swarms(id) ON DELETE CASCADE,
      name TEXT NOT NULL,
      role TEXT NOT NULL,
      session_id TEXT NOT NULL,
      agent_id TEXT NOT NULL,
      model_id TEXT,
      state TEXT NOT NULL DEFAULT 'waiting',
      workspace_mode TEXT NOT NULL DEFAULT 'inherit',
      worktree_path TEXT,
      worktree_branch TEXT,
      brief TEXT NOT NULL DEFAULT '',
      last_read_seq INTEGER NOT NULL DEFAULT 0,
      last_post_seq INTEGER NOT NULL DEFAULT 0,
      created_at INTEGER NOT NULL,
      updated_at INTEGER NOT NULL,
      PRIMARY KEY (swarm_id, name)
    );

    CREATE TABLE IF NOT EXISTS swarm_messages (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      swarm_id TEXT NOT NULL REFERENCES swarms(id) ON DELETE CASCADE,
      seq INTEGER NOT NULL,
      sender TEXT NOT NULL,
      mentions_json TEXT NOT NULL DEFAULT '[]',
      text TEXT NOT NULL,
      kind TEXT NOT NULL DEFAULT 'post',
      created_at INTEGER NOT NULL,
      UNIQUE(swarm_id, seq)
    );

    CREATE TABLE IF NOT EXISTS wuwa_pulls (
      id TEXT PRIMARY KEY,
      player_id TEXT NOT NULL,
      pool_type INTEGER NOT NULL,
      resource_id INTEGER NOT NULL,
      quality_level INTEGER NOT NULL,
      resource_type TEXT NOT NULL,
      name TEXT NOT NULL,
      count INTEGER NOT NULL DEFAULT 1,
      pulled_at TEXT NOT NULL,
      language_code TEXT NOT NULL DEFAULT 'zh-Hans',
      occurrence INTEGER NOT NULL DEFAULT 1,
      imported_at TEXT NOT NULL DEFAULT ''
    );

    CREATE TABLE IF NOT EXISTS wuwa_resonator_history (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      game_role_id TEXT NOT NULL,
      resonator_id INTEGER NOT NULL,
      fingerprint TEXT NOT NULL,
      recorded_at TEXT NOT NULL,
      level INTEGER NOT NULL,
      chain_level INTEGER NOT NULL,
      weapon_name TEXT NOT NULL DEFAULT '',
      weapon_level INTEGER NOT NULL DEFAULT 0,
      weapon_resonance_level INTEGER NOT NULL DEFAULT 0,
      attributes_json TEXT NOT NULL DEFAULT '[]',
      echoes_json TEXT NOT NULL DEFAULT '[]',
      detail_json TEXT
    );

    CREATE TABLE IF NOT EXISTS zzz_agent_history (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      game_role_id TEXT NOT NULL,
      agent_id INTEGER NOT NULL,
      fingerprint TEXT NOT NULL,
      recorded_at TEXT NOT NULL,
      level INTEGER NOT NULL,
      rank INTEGER NOT NULL DEFAULT 0,
      weapon_name TEXT NOT NULL DEFAULT '',
      weapon_level INTEGER NOT NULL DEFAULT 0,
      weapon_star INTEGER NOT NULL DEFAULT 0,
      valid_hits INTEGER NOT NULL DEFAULT 0,
      equip_rating TEXT NOT NULL DEFAULT '',
      properties_json TEXT NOT NULL DEFAULT '[]',
      discs_json TEXT NOT NULL DEFAULT '[]',
      detail_json TEXT
    );

    CREATE TABLE IF NOT EXISTS silver_pulls (
      id TEXT PRIMARY KEY,
      role_id TEXT NOT NULL,
      pool_id INTEGER NOT NULL,
      pool_type_name TEXT NOT NULL DEFAULT '',
      item_type_name TEXT NOT NULL DEFAULT '',
      item_name TEXT NOT NULL,
      level INTEGER NOT NULL DEFAULT 0,
      pulled_at TEXT NOT NULL,
      seq INTEGER NOT NULL DEFAULT 1,
      occurrence INTEGER NOT NULL DEFAULT 1,
      imported_at TEXT NOT NULL DEFAULT ''
    );
  `);

  const readColumns = (table: string): Set<string> =>
    new Set(
      (
        db.prepare(`PRAGMA table_info(${table})`).all() as Array<{ name?: string }>
      ).map((c) => String(c.name || ""))
    );

  const sessionCols = readColumns("sessions");
  const addSessionCol = (name: string, ddl: string): boolean => {
    if (!sessionCols.has(name)) {
      db.exec(`ALTER TABLE sessions ADD COLUMN ${name} ${ddl}`);
      return true;
    }
    return false;
  };
  addSessionCol("swarm_id", "TEXT");
  addSessionCol("swarm_role", "TEXT");
  addSessionCol("swarm_member_name", "TEXT");
  addSessionCol("worktree_branch", "TEXT");
  addSessionCol("pinned", "INTEGER NOT NULL DEFAULT 0");
  addSessionCol("title_customized", "INTEGER NOT NULL DEFAULT 0");
  const addedTotalCredits = addSessionCol("total_credits", "REAL NOT NULL DEFAULT 0");

  const messageCols = readColumns("messages");
  const addMessageCol = (name: string, ddl: string): boolean => {
    if (!messageCols.has(name)) {
      db.exec(`ALTER TABLE messages ADD COLUMN ${name} ${ddl}`);
      return true;
    }
    return false;
  };
  const addedMessageCredits = addMessageCol("credits", "REAL NOT NULL DEFAULT 0");
  const addedHasAttachments = addMessageCol("has_attachments", "INTEGER NOT NULL DEFAULT 0");

  // Create indexes after ensuring all migrated columns exist
  db.exec(`
    CREATE INDEX IF NOT EXISTS idx_sessions_updated ON sessions(updated_at DESC);
    CREATE INDEX IF NOT EXISTS idx_sessions_pinned_updated ON sessions(pinned DESC, updated_at DESC);
    CREATE INDEX IF NOT EXISTS idx_sessions_agent_updated ON sessions(agent_id, updated_at DESC);
    CREATE INDEX IF NOT EXISTS idx_sessions_swarm ON sessions(swarm_id);

    CREATE INDEX IF NOT EXISTS idx_messages_session ON messages(session_id, created_at ASC);
    CREATE INDEX IF NOT EXISTS idx_messages_session_role ON messages(session_id, role);
    CREATE INDEX IF NOT EXISTS idx_messages_has_attachments
      ON messages(has_attachments) WHERE has_attachments = 1;

    CREATE INDEX IF NOT EXISTS idx_swarms_updated ON swarms(updated_at DESC);
    CREATE INDEX IF NOT EXISTS idx_swarm_members_session ON swarm_members(session_id);
    CREATE INDEX IF NOT EXISTS idx_swarm_messages_swarm_seq ON swarm_messages(swarm_id, seq ASC);

    CREATE INDEX IF NOT EXISTS idx_wuwa_pulls_time ON wuwa_pulls(pulled_at DESC, occurrence DESC);
    CREATE INDEX IF NOT EXISTS idx_wuwa_pulls_player ON wuwa_pulls(player_id, pulled_at DESC);
    CREATE INDEX IF NOT EXISTS idx_wuwa_hist_role_res
      ON wuwa_resonator_history(game_role_id, resonator_id, recorded_at DESC, id DESC);
    CREATE INDEX IF NOT EXISTS idx_zzz_hist_role_agent
      ON zzz_agent_history(game_role_id, agent_id, recorded_at DESC, id DESC);
    CREATE INDEX IF NOT EXISTS idx_silver_pulls_time
      ON silver_pulls(pulled_at DESC, seq DESC);
    CREATE INDEX IF NOT EXISTS idx_silver_pulls_role_pool
      ON silver_pulls(role_id, pool_id, pulled_at DESC, seq DESC);
  `);

  const versionRow = db.prepare("PRAGMA user_version").get() as { user_version?: number } | undefined;
  const userVersion = Number(versionRow?.user_version || 0);

  if (userVersion < CURRENT_SCHEMA_VERSION || addedTotalCredits || addedMessageCredits || addedHasAttachments) {
    db.exec("BEGIN IMMEDIATE");
    try {
      db.exec(`
        UPDATE messages
        SET credits = CASE
          WHEN role = 'assistant'
            AND usage_json IS NOT NULL
            AND json_valid(usage_json) = 1
            AND typeof(json_extract(usage_json, '$.credits')) IN ('integer', 'real')
          THEN CAST(json_extract(usage_json, '$.credits') AS REAL)
          ELSE 0
        END,
        has_attachments = CASE
          WHEN attachments_json IS NOT NULL AND attachments_json != '' AND attachments_json != '[]'
          THEN 1
          ELSE 0
        END;

        UPDATE sessions
        SET total_credits = COALESCE((
          SELECT SUM(m.credits)
          FROM messages m
          WHERE m.session_id = sessions.id AND m.role = 'assistant'
        ), 0);
      `);
      db.exec(`PRAGMA user_version = ${CURRENT_SCHEMA_VERSION};`);
      db.exec("COMMIT");
    } catch (err) {
      db.exec("ROLLBACK");
      throw err;
    }
  }

  if (options?.recoverInterruptedState !== false) {
    db.prepare("UPDATE messages SET status = 'error' WHERE status = 'streaming'").run();
    db.prepare("UPDATE swarm_members SET state = 'waiting' WHERE state = 'working'").run();
  }
}
