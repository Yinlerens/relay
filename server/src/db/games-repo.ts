import type { DatabaseSync, StatementSync } from "node:sqlite";
import {
  compareRecordedAtAsc,
  safeJson,
  type SilverPullRecord,
  type WuwaPullRecord,
  type WuwaResonatorHistoryEntry,
  type ZzzAgentHistoryEntry,
} from "./types.js";

function toSafeInt(raw: unknown, fallback = 0): number {
  const n = Number(raw);
  return Number.isFinite(n) ? Math.trunc(n) : fallback;
}

function wuwaEntryCanonicalKey(item: WuwaResonatorHistoryEntry): string {
  return JSON.stringify([
    item.fingerprint,
    item.recordedAt,
    item.level,
    item.chainLevel,
    item.weaponName,
    item.weaponLevel,
    item.weaponResonanceLevel,
    item.attributes,
    item.echoes,
    item.detail,
  ]);
}

function zzzEntryCanonicalKey(item: ZzzAgentHistoryEntry): string {
  return JSON.stringify([
    item.fingerprint,
    item.recordedAt,
    item.level,
    item.rank,
    item.weaponName,
    item.weaponLevel,
    item.weaponStar,
    item.validHits,
    item.equipRating,
    item.properties,
    item.discs,
    item.detail,
  ]);
}

function countTrulyNewTransitions<T extends { fingerprint: string; recordedAt: string }>(
  existing: T[],
  next: T[]
): number {
  const existingCounts = new Map<string, number>();
  for (const row of existing) {
    const k = `${row.fingerprint}\0${row.recordedAt}`;
    existingCounts.set(k, (existingCounts.get(k) ?? 0) + 1);
  }
  let added = 0;
  for (const row of next) {
    const k = `${row.fingerprint}\0${row.recordedAt}`;
    const remaining = existingCounts.get(k) ?? 0;
    if (remaining > 0) {
      existingCounts.set(k, remaining - 1);
    } else {
      added += 1;
    }
  }
  return added;
}

export class GamesRepository {
  private readonly stmtListWuwaPulls: StatementSync;
  private readonly stmtListWuwaPullsByPlayer: StatementSync;
  private readonly stmtCountWuwaPulls: StatementSync;
  private readonly stmtCountWuwaPullsByPlayer: StatementSync;
  private readonly stmtInsertWuwaPull: StatementSync;

  private readonly stmtListWuwaHistAll: StatementSync;
  private readonly stmtListWuwaHistByRole: StatementSync;
  private readonly stmtCountWuwaHistAll: StatementSync;
  private readonly stmtCountWuwaHistByRole: StatementSync;
  private readonly stmtSelectWuwaHistGroup: StatementSync;
  private readonly stmtDeleteWuwaHistGroup: StatementSync;
  private readonly stmtInsertWuwaHist: StatementSync;

  private readonly stmtListZzzHistAll: StatementSync;
  private readonly stmtListZzzHistByRole: StatementSync;
  private readonly stmtCountZzzHistAll: StatementSync;
  private readonly stmtCountZzzHistByRole: StatementSync;
  private readonly stmtSelectZzzHistGroup: StatementSync;
  private readonly stmtDeleteZzzHistGroup: StatementSync;
  private readonly stmtInsertZzzHist: StatementSync;

  private readonly stmtListSilverPulls: StatementSync;
  private readonly stmtListSilverPullsByRole: StatementSync;
  private readonly stmtCountSilverPulls: StatementSync;
  private readonly stmtCountSilverPullsByRole: StatementSync;
  private readonly stmtInsertSilverPull: StatementSync;

  constructor(private readonly db: DatabaseSync) {
    this.stmtListWuwaPulls = db.prepare(
      `SELECT * FROM wuwa_pulls ORDER BY pulled_at DESC, occurrence DESC, id DESC`
    );
    this.stmtListWuwaPullsByPlayer = db.prepare(
      `SELECT * FROM wuwa_pulls WHERE player_id = ? ORDER BY pulled_at DESC, occurrence DESC, id DESC`
    );
    this.stmtCountWuwaPulls = db.prepare(`SELECT COUNT(*) AS cnt FROM wuwa_pulls`);
    this.stmtCountWuwaPullsByPlayer = db.prepare(
      `SELECT COUNT(*) AS cnt FROM wuwa_pulls WHERE player_id = ?`
    );
    this.stmtInsertWuwaPull = db.prepare(
      `INSERT OR IGNORE INTO wuwa_pulls (
        id, player_id, pool_type, resource_id, quality_level, resource_type,
        name, count, pulled_at, language_code, occurrence, imported_at
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`
    );

    this.stmtListWuwaHistAll = db.prepare(
      `SELECT * FROM wuwa_resonator_history ORDER BY recorded_at DESC, id DESC`
    );
    this.stmtListWuwaHistByRole = db.prepare(
      `SELECT * FROM wuwa_resonator_history WHERE game_role_id = ? ORDER BY recorded_at DESC, id DESC`
    );
    this.stmtCountWuwaHistAll = db.prepare(
      `SELECT COUNT(*) AS cnt FROM wuwa_resonator_history`
    );
    this.stmtCountWuwaHistByRole = db.prepare(
      `SELECT COUNT(*) AS cnt FROM wuwa_resonator_history WHERE game_role_id = ?`
    );
    this.stmtSelectWuwaHistGroup = db.prepare(
      `SELECT * FROM wuwa_resonator_history WHERE game_role_id = ? AND resonator_id = ?`
    );
    this.stmtDeleteWuwaHistGroup = db.prepare(
      `DELETE FROM wuwa_resonator_history WHERE game_role_id = ? AND resonator_id = ?`
    );
    this.stmtInsertWuwaHist = db.prepare(
      `INSERT INTO wuwa_resonator_history (
        game_role_id, resonator_id, fingerprint, recorded_at,
        level, chain_level, weapon_name, weapon_level, weapon_resonance_level,
        attributes_json, echoes_json, detail_json
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`
    );

    this.stmtListZzzHistAll = db.prepare(
      `SELECT * FROM zzz_agent_history ORDER BY recorded_at DESC, id DESC`
    );
    this.stmtListZzzHistByRole = db.prepare(
      `SELECT * FROM zzz_agent_history WHERE game_role_id = ? ORDER BY recorded_at DESC, id DESC`
    );
    this.stmtCountZzzHistAll = db.prepare(
      `SELECT COUNT(*) AS cnt FROM zzz_agent_history`
    );
    this.stmtCountZzzHistByRole = db.prepare(
      `SELECT COUNT(*) AS cnt FROM zzz_agent_history WHERE game_role_id = ?`
    );
    this.stmtSelectZzzHistGroup = db.prepare(
      `SELECT * FROM zzz_agent_history WHERE game_role_id = ? AND agent_id = ?`
    );
    this.stmtDeleteZzzHistGroup = db.prepare(
      `DELETE FROM zzz_agent_history WHERE game_role_id = ? AND agent_id = ?`
    );
    this.stmtInsertZzzHist = db.prepare(
      `INSERT INTO zzz_agent_history (
        game_role_id, agent_id, fingerprint, recorded_at,
        level, rank, weapon_name, weapon_level, weapon_star,
        valid_hits, equip_rating, properties_json, discs_json, detail_json
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`
    );

    this.stmtListSilverPulls = db.prepare(
      `SELECT * FROM silver_pulls ORDER BY pulled_at DESC, seq DESC, id DESC`
    );
    this.stmtListSilverPullsByRole = db.prepare(
      `SELECT * FROM silver_pulls WHERE role_id = ? ORDER BY pulled_at DESC, seq DESC, id DESC`
    );
    this.stmtCountSilverPulls = db.prepare(`SELECT COUNT(*) AS cnt FROM silver_pulls`);
    this.stmtCountSilverPullsByRole = db.prepare(
      `SELECT COUNT(*) AS cnt FROM silver_pulls WHERE role_id = ?`
    );
    this.stmtInsertSilverPull = db.prepare(
      `INSERT OR IGNORE INTO silver_pulls (
        id, role_id, pool_id, pool_type_name, item_type_name,
        item_name, level, pulled_at, seq, occurrence, imported_at
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`
    );
  }

  private mapWuwaPull(row: Record<string, unknown>): WuwaPullRecord {
    return {
      id: String(row.id),
      playerId: String(row.player_id),
      poolType: Number(row.pool_type),
      resourceId: Number(row.resource_id),
      qualityLevel: Number(row.quality_level),
      resourceType: String(row.resource_type),
      name: String(row.name),
      count: Number(row.count || 1),
      pulledAt: String(row.pulled_at),
      languageCode: String(row.language_code || "zh-Hans"),
      occurrence: Number(row.occurrence || 1),
      importedAt: String(row.imported_at || ""),
    };
  }

  private mapWuwaHistory(row: Record<string, unknown>): WuwaResonatorHistoryEntry {
    const detail = row.detail_json
      ? safeJson<Record<string, unknown> | null>(row.detail_json, null)
      : null;
    const rawResLevel = Number(row.weapon_resonance_level || 0);
    const detailWeapon = detail?.weapon as Record<string, unknown> | undefined;
    const weaponResonanceLevel =
      rawResLevel > 0 ? rawResLevel : Number(detailWeapon?.resonanceLevel || 0);
    return {
      id: Number(row.id),
      gameRoleId: String(row.game_role_id),
      resonatorId: Number(row.resonator_id),
      fingerprint: String(row.fingerprint),
      recordedAt: String(row.recorded_at),
      level: Number(row.level),
      chainLevel: Number(row.chain_level),
      weaponName: String(row.weapon_name || ""),
      weaponLevel: Number(row.weapon_level || 0),
      weaponResonanceLevel,
      attributes: safeJson<unknown[]>(row.attributes_json, []),
      echoes: safeJson<unknown[]>(row.echoes_json, []),
      detail,
    };
  }

  private mapZzzHistory(row: Record<string, unknown>): ZzzAgentHistoryEntry {
    const detail = row.detail_json
      ? safeJson<Record<string, unknown> | null>(row.detail_json, null)
      : null;
    return {
      id: Number(row.id),
      gameRoleId: String(row.game_role_id),
      agentId: Number(row.agent_id),
      fingerprint: String(row.fingerprint),
      recordedAt: String(row.recorded_at),
      level: Number(row.level),
      rank: Number(row.rank || 0),
      weaponName: String(row.weapon_name || ""),
      weaponLevel: Number(row.weapon_level || 0),
      weaponStar: Number(row.weapon_star || 0),
      validHits: Number(row.valid_hits || 0),
      equipRating: String(row.equip_rating || ""),
      properties: safeJson<unknown[]>(row.properties_json, []),
      discs: safeJson<unknown[]>(row.discs_json, []),
      detail,
    };
  }

  countWuwaPulls(playerId?: string): number {
    const trimmed = playerId?.trim();
    const row = (
      trimmed ? this.stmtCountWuwaPullsByPlayer.get(trimmed) : this.stmtCountWuwaPulls.get()
    ) as { cnt?: number } | undefined;
    return Number(row?.cnt || 0);
  }

  listWuwaPulls(playerId?: string): WuwaPullRecord[] {
    const trimmed = playerId?.trim();
    const rows = (
      trimmed ? this.stmtListWuwaPullsByPlayer.all(trimmed) : this.stmtListWuwaPulls.all()
    ) as Record<string, unknown>[];
    return rows.map((row) => this.mapWuwaPull(row));
  }

  mergeWuwaPulls(records: WuwaPullRecord[]): { added: number; total: number } {
    if (records.length === 0) {
      return { added: 0, total: this.countWuwaPulls() };
    }

    let added = 0;
    this.db.exec("BEGIN IMMEDIATE");
    try {
      for (const rec of records) {
        if (!rec || typeof rec !== "object") continue;
        const id = typeof rec.id === "string" ? rec.id.trim() : "";
        const playerId = typeof rec.playerId === "string" ? rec.playerId.trim() : "";
        const pulledAt = typeof rec.pulledAt === "string" ? rec.pulledAt.trim() : "";
        if (!id || !playerId || !pulledAt) continue;

        const poolType = toSafeInt(rec.poolType, Number.NaN);
        const resourceId = toSafeInt(rec.resourceId, Number.NaN);
        const qualityLevel = toSafeInt(rec.qualityLevel, Number.NaN);
        if (!Number.isFinite(poolType) || !Number.isFinite(resourceId) || !Number.isFinite(qualityLevel)) {
          continue;
        }

        const res = this.stmtInsertWuwaPull.run(
          id,
          playerId,
          poolType,
          resourceId,
          qualityLevel,
          String(rec.resourceType || "未知"),
          String(rec.name || ""),
          Math.max(1, toSafeInt(rec.count, 1)),
          pulledAt,
          String(rec.languageCode || "zh-Hans"),
          Math.max(1, toSafeInt(rec.occurrence, 1)),
          String(rec.importedAt || "")
        );
        added += Number(res.changes || 0);
      }
      this.db.exec("COMMIT");
    } catch (err) {
      this.db.exec("ROLLBACK");
      throw err;
    }

    return { added, total: this.countWuwaPulls() };
  }

  countWuwaResonatorHistory(gameRoleId?: string): number {
    const trimmed = gameRoleId?.trim();
    const row = (
      trimmed ? this.stmtCountWuwaHistByRole.get(trimmed) : this.stmtCountWuwaHistAll.get()
    ) as { cnt?: number } | undefined;
    return Number(row?.cnt || 0);
  }

  listWuwaResonatorHistory(gameRoleId?: string): WuwaResonatorHistoryEntry[] {
    const trimmed = gameRoleId?.trim();
    const rows = (
      trimmed ? this.stmtListWuwaHistByRole.all(trimmed) : this.stmtListWuwaHistAll.all()
    ) as Record<string, unknown>[];
    return rows
      .map((row) => this.mapWuwaHistory(row))
      .sort((a, b) => compareRecordedAtAsc(b.recordedAt, a.recordedAt) || b.id - a.id);
  }

  mergeWuwaResonatorHistory(entries: WuwaResonatorHistoryEntry[]): {
    added: number;
    total: number;
  } {
    if (entries.length === 0) {
      return { added: 0, total: this.countWuwaResonatorHistory() };
    }

    const groups = new Map<
      string,
      { gameRoleId: string; resonatorId: number; items: WuwaResonatorHistoryEntry[] }
    >();
    for (const raw of entries) {
      if (!raw || typeof raw !== "object") continue;
      if (!raw.gameRoleId || !raw.resonatorId || !raw.fingerprint || !raw.recordedAt) continue;
      const gameRoleId = String(raw.gameRoleId).trim();
      const resonatorId = toSafeInt(raw.resonatorId, 0);
      const fingerprint = String(raw.fingerprint).trim();
      const recordedAt = String(raw.recordedAt).trim();
      if (!gameRoleId || resonatorId <= 0 || !fingerprint || !recordedAt) continue;

      const key = `${gameRoleId}::${resonatorId}`;
      const existingGroup = groups.get(key);
      const detail = raw.detail && typeof raw.detail === "object" && !Array.isArray(raw.detail)
        ? raw.detail
        : null;
      const detailWeapon = detail?.weapon as Record<string, unknown> | undefined;
      const normalized: WuwaResonatorHistoryEntry = {
        id: toSafeInt(raw.id, 0),
        gameRoleId,
        resonatorId,
        fingerprint,
        recordedAt,
        level: Math.max(0, toSafeInt(raw.level, 0)),
        chainLevel: Math.max(0, toSafeInt(raw.chainLevel, 0)),
        weaponName: String(raw.weaponName || ""),
        weaponLevel: Math.max(0, toSafeInt(raw.weaponLevel, 0)),
        weaponResonanceLevel:
          Math.max(0, toSafeInt(raw.weaponResonanceLevel, 0)) ||
          Math.max(0, toSafeInt(detailWeapon?.resonanceLevel, 0)),
        attributes: Array.isArray(raw.attributes) ? raw.attributes : [],
        echoes: Array.isArray(raw.echoes) ? raw.echoes : [],
        detail,
      };
      if (existingGroup) {
        existingGroup.items.push(normalized);
      } else {
        groups.set(key, { gameRoleId, resonatorId, items: [normalized] });
      }
    }

    if (groups.size === 0) {
      return { added: 0, total: this.countWuwaResonatorHistory() };
    }

    let netAdded = 0;
    this.db.exec("BEGIN IMMEDIATE");
    try {
      for (const group of groups.values()) {
        const existingRows = (
          this.stmtSelectWuwaHistGroup.all(group.gameRoleId, group.resonatorId) as Record<
            string,
            unknown
          >[]
        )
          .map((row) => this.mapWuwaHistory(row))
          .sort((a, b) => compareRecordedAtAsc(a.recordedAt, b.recordedAt) || a.id - b.id);

        const combined = [...existingRows, ...group.items].sort((a, b) =>
          compareRecordedAtAsc(a.recordedAt, b.recordedAt)
        );

        const folded: WuwaResonatorHistoryEntry[] = [];
        for (const item of combined) {
          const prev = folded[folded.length - 1];
          if (prev && prev.fingerprint === item.fingerprint) {
            folded[folded.length - 1] = {
              ...prev,
              detail: prev.detail ?? item.detail,
              attributes: prev.attributes.length > 0 ? prev.attributes : item.attributes,
              echoes: prev.echoes.length > 0 ? prev.echoes : item.echoes,
              weaponName: prev.weaponName || item.weaponName,
              weaponLevel: prev.weaponLevel || item.weaponLevel,
              weaponResonanceLevel: prev.weaponResonanceLevel || item.weaponResonanceLevel,
            };
          } else {
            folded.push(item);
          }
        }

        const capped = folded.slice(-50);
        const unchanged =
          capped.length === existingRows.length &&
          capped.every((item, i) => wuwaEntryCanonicalKey(item) === wuwaEntryCanonicalKey(existingRows[i]!));
        if (unchanged) {
          continue;
        }

        netAdded += countTrulyNewTransitions(existingRows, capped);

        this.stmtDeleteWuwaHistGroup.run(group.gameRoleId, group.resonatorId);
        for (const item of capped) {
          this.stmtInsertWuwaHist.run(
            item.gameRoleId,
            item.resonatorId,
            item.fingerprint,
            item.recordedAt,
            item.level,
            item.chainLevel,
            item.weaponName,
            item.weaponLevel,
            item.weaponResonanceLevel,
            JSON.stringify(item.attributes),
            JSON.stringify(item.echoes),
            item.detail ? JSON.stringify(item.detail) : null
          );
        }
      }
      this.db.exec("COMMIT");
    } catch (err) {
      this.db.exec("ROLLBACK");
      throw err;
    }

    return { added: netAdded, total: this.countWuwaResonatorHistory() };
  }

  countZzzAgentHistory(gameRoleId?: string): number {
    const trimmed = gameRoleId?.trim();
    const row = (
      trimmed ? this.stmtCountZzzHistByRole.get(trimmed) : this.stmtCountZzzHistAll.get()
    ) as { cnt?: number } | undefined;
    return Number(row?.cnt || 0);
  }

  listZzzAgentHistory(gameRoleId?: string): ZzzAgentHistoryEntry[] {
    const trimmed = gameRoleId?.trim();
    const rows = (
      trimmed ? this.stmtListZzzHistByRole.all(trimmed) : this.stmtListZzzHistAll.all()
    ) as Record<string, unknown>[];
    return rows
      .map((row) => this.mapZzzHistory(row))
      .sort((a, b) => compareRecordedAtAsc(b.recordedAt, a.recordedAt) || b.id - a.id);
  }

  mergeZzzAgentHistory(entries: ZzzAgentHistoryEntry[]): {
    added: number;
    total: number;
  } {
    if (entries.length === 0) {
      return { added: 0, total: this.countZzzAgentHistory() };
    }

    const groups = new Map<
      string,
      { gameRoleId: string; agentId: number; items: ZzzAgentHistoryEntry[] }
    >();
    for (const raw of entries) {
      if (!raw || typeof raw !== "object") continue;
      if (!raw.gameRoleId || !raw.agentId || !raw.fingerprint || !raw.recordedAt) continue;
      const gameRoleId = String(raw.gameRoleId).trim();
      const agentId = toSafeInt(raw.agentId, 0);
      const fingerprint = String(raw.fingerprint).trim();
      const recordedAt = String(raw.recordedAt).trim();
      if (!gameRoleId || agentId <= 0 || !fingerprint || !recordedAt) continue;

      const key = `${gameRoleId}::${agentId}`;
      const existingGroup = groups.get(key);
      const detail = raw.detail && typeof raw.detail === "object" && !Array.isArray(raw.detail)
        ? raw.detail
        : null;
      const detailWeapon = detail?.weapon as Record<string, unknown> | undefined;
      const normalized: ZzzAgentHistoryEntry = {
        id: toSafeInt(raw.id, 0),
        gameRoleId,
        agentId,
        fingerprint,
        recordedAt,
        level: Math.max(0, toSafeInt(raw.level, 0)),
        rank: Math.max(0, toSafeInt(raw.rank, 0)),
        weaponName: String(raw.weaponName || detailWeapon?.name || ""),
        weaponLevel:
          Math.max(0, toSafeInt(raw.weaponLevel, 0)) ||
          Math.max(0, toSafeInt(detailWeapon?.level, 0)),
        weaponStar:
          Math.max(0, toSafeInt(raw.weaponStar, 0)) ||
          Math.max(0, toSafeInt(detailWeapon?.star, 0)),
        validHits: Math.max(0, toSafeInt(raw.validHits, 0)),
        equipRating: String(raw.equipRating || ""),
        properties: Array.isArray(raw.properties) ? raw.properties : [],
        discs: Array.isArray(raw.discs) ? raw.discs : [],
        detail,
      };
      if (existingGroup) {
        existingGroup.items.push(normalized);
      } else {
        groups.set(key, { gameRoleId, agentId, items: [normalized] });
      }
    }

    if (groups.size === 0) {
      return { added: 0, total: this.countZzzAgentHistory() };
    }

    let netAdded = 0;
    this.db.exec("BEGIN IMMEDIATE");
    try {
      for (const group of groups.values()) {
        const existingRows = (
          this.stmtSelectZzzHistGroup.all(group.gameRoleId, group.agentId) as Record<
            string,
            unknown
          >[]
        )
          .map((row) => this.mapZzzHistory(row))
          .sort((a, b) => compareRecordedAtAsc(a.recordedAt, b.recordedAt) || a.id - b.id);

        const combined = [...existingRows, ...group.items].sort((a, b) =>
          compareRecordedAtAsc(a.recordedAt, b.recordedAt)
        );

        const folded: ZzzAgentHistoryEntry[] = [];
        for (const item of combined) {
          const prev = folded[folded.length - 1];
          if (prev && prev.fingerprint === item.fingerprint) {
            folded[folded.length - 1] = {
              ...prev,
              detail: prev.detail ?? item.detail,
              properties: prev.properties.length > 0 ? prev.properties : item.properties,
              discs: prev.discs.length > 0 ? prev.discs : item.discs,
              weaponName: prev.weaponName || item.weaponName,
              weaponLevel: prev.weaponLevel || item.weaponLevel,
              weaponStar: prev.weaponStar || item.weaponStar,
              validHits: prev.validHits || item.validHits,
              equipRating: prev.equipRating || item.equipRating,
            };
          } else {
            folded.push(item);
          }
        }

        const capped = folded.slice(-50);
        const unchanged =
          capped.length === existingRows.length &&
          capped.every((item, i) => zzzEntryCanonicalKey(item) === zzzEntryCanonicalKey(existingRows[i]!));
        if (unchanged) {
          continue;
        }

        netAdded += countTrulyNewTransitions(existingRows, capped);

        this.stmtDeleteZzzHistGroup.run(group.gameRoleId, group.agentId);
        for (const item of capped) {
          this.stmtInsertZzzHist.run(
            item.gameRoleId,
            item.agentId,
            item.fingerprint,
            item.recordedAt,
            item.level,
            item.rank,
            item.weaponName,
            item.weaponLevel,
            item.weaponStar,
            item.validHits,
            item.equipRating,
            JSON.stringify(item.properties),
            JSON.stringify(item.discs),
            item.detail ? JSON.stringify(item.detail) : null
          );
        }
      }
      this.db.exec("COMMIT");
    } catch (err) {
      this.db.exec("ROLLBACK");
      throw err;
    }

    return { added: netAdded, total: this.countZzzAgentHistory() };
  }

  private mapSilverPull(row: Record<string, unknown>): SilverPullRecord {
    return {
      id: String(row.id),
      roleId: String(row.role_id),
      poolId: Number(row.pool_id),
      poolTypeName: String(row.pool_type_name || ""),
      itemTypeName: String(row.item_type_name || ""),
      itemName: String(row.item_name || ""),
      level: Number(row.level || 0),
      pulledAt: String(row.pulled_at),
      seq: Number(row.seq || 1),
      occurrence: Number(row.occurrence || 1),
      importedAt: String(row.imported_at || ""),
    };
  }

  countSilverPulls(roleId?: string): number {
    const trimmed = roleId?.trim();
    const row = (
      trimmed ? this.stmtCountSilverPullsByRole.get(trimmed) : this.stmtCountSilverPulls.get()
    ) as { cnt?: number } | undefined;
    return Number(row?.cnt || 0);
  }

  listSilverPulls(roleId?: string): SilverPullRecord[] {
    const trimmed = roleId?.trim();
    const rows = (
      trimmed ? this.stmtListSilverPullsByRole.all(trimmed) : this.stmtListSilverPulls.all()
    ) as Record<string, unknown>[];
    return rows.map((row) => this.mapSilverPull(row));
  }

  mergeSilverPulls(records: SilverPullRecord[]): { added: number; total: number } {
    if (records.length === 0) {
      return { added: 0, total: this.countSilverPulls() };
    }

    let added = 0;
    this.db.exec("BEGIN IMMEDIATE");
    try {
      for (const rec of records) {
        if (!rec || typeof rec !== "object") continue;
        const id = typeof rec.id === "string" ? rec.id.trim() : "";
        const roleId = typeof rec.roleId === "string" ? rec.roleId.trim() : "";
        const itemName = typeof rec.itemName === "string" ? rec.itemName.trim() : "";
        const pulledAt = typeof rec.pulledAt === "string" ? rec.pulledAt.trim() : "";
        if (!id || !roleId || !itemName || !pulledAt) continue;

        const poolId = toSafeInt(rec.poolId, Number.NaN);
        const level = toSafeInt(rec.level, Number.NaN);
        if (!Number.isFinite(poolId) || !Number.isFinite(level)) continue;

        const res = this.stmtInsertSilverPull.run(
          id,
          roleId,
          poolId,
          String(rec.poolTypeName || ""),
          String(rec.itemTypeName || ""),
          itemName,
          Math.max(0, Math.min(10, level)),
          pulledAt,
          Math.max(1, toSafeInt(rec.seq, 1)),
          Math.max(1, toSafeInt(rec.occurrence, 1)),
          String(rec.importedAt || "")
        );
        added += Number(res.changes || 0);
      }
      this.db.exec("COMMIT");
    } catch (err) {
      this.db.exec("ROLLBACK");
      throw err;
    }

    return { added, total: this.countSilverPulls() };
  }
}
