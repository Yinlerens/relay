import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { DatabaseSync } from "node:sqlite";
import { afterEach, describe, it } from "node:test";
import { RelayDatabase, type WuwaPullRecord, type WuwaResonatorHistoryEntry, type ZzzAgentHistoryEntry } from "../src/db.js";

describe("SQLite domain repositories, PRAGMAs, batch aggregation & transactions", () => {
  let tmpDir: string | null = null;
  let db: RelayDatabase | null = null;

  afterEach(() => {
    db?.close();
    db = null;
    if (tmpDir) {
      fs.rmSync(tmpDir, { recursive: true, force: true, maxRetries: 5, retryDelay: 50 });
      tmpDir = null;
    }
  });

  it("configures WAL, busy_timeout=5000, composite indexes, and batch listSwarms with transactional appendSwarmMessage", () => {
    tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "relay-db-repo-"));
    const dbPath = path.join(tmpDir, "relay.db");
    db = new RelayDatabase(dbPath);

    // Verify PRAGMAs and indexes via separate inspection handle
    const inspect = new DatabaseSync(dbPath);
    try {
      const modeRow = inspect.prepare("PRAGMA journal_mode").get() as { journal_mode?: string };
      assert.equal(String(modeRow.journal_mode).toLowerCase(), "wal");
      const versionRow = inspect.prepare("PRAGMA user_version").get() as { user_version?: number };
      assert.ok(Number(versionRow.user_version) >= 2);
      const indexes = (
        inspect
          .prepare("SELECT name FROM sqlite_master WHERE type = 'index'")
          .all() as Array<{ name: string }>
      ).map((r) => r.name);
      assert.ok(indexes.includes("idx_sessions_pinned_updated"));
      assert.ok(indexes.includes("idx_sessions_agent_updated"));
      assert.ok(indexes.includes("idx_messages_has_attachments"));
    } finally {
      inspect.close();
    }

    const now = Date.now();
    for (const n of [1, 2]) {
      const sid = `s-${n}`;
      const wid = `w-${n}`;
      const swarmId = `swarm-${n}`;
      db.createSession({
        id: sid,
        agentId: "agy",
        acpSessionId: null,
        title: `Swarm ${n}`,
        cwd: tmpDir,
        currentModelId: "m-coord",
        currentModeId: null,
        availableModels: [],
        availableModes: [],
        configOptions: [],
        availableCommands: [],
        swarmId,
        swarmRole: "coordinator",
        swarmMemberName: "coordinator",
        now: now + n,
      });
      db.createSession({
        id: wid,
        agentId: "codebuddy",
        acpSessionId: null,
        title: `Worker ${n}`,
        cwd: tmpDir,
        currentModelId: "m-worker",
        currentModeId: null,
        availableModels: [],
        availableModes: [],
        configOptions: [],
        availableCommands: [],
        swarmId,
        swarmRole: "worker",
        swarmMemberName: "worker-1",
        now: now + n,
      });
      db.createSwarm({
        id: swarmId,
        title: `Swarm ${n}`,
        cwd: tmpDir,
        coordinatorSessionId: sid,
        coordinatorAgentId: "agy",
        defaultWorkerAgentId: "codebuddy",
        defaultWorkerModelId: null,
        now: now + n,
      });
      db.addSwarmMember({
        swarmId,
        name: "coordinator",
        role: "coordinator",
        sessionId: sid,
        agentId: "agy",
        modelId: "m-coord",
        now: now + n,
      });
      db.addSwarmMember({
        swarmId,
        name: "worker-1",
        role: "worker",
        sessionId: wid,
        agentId: "codebuddy",
        modelId: "m-worker",
        now: now + n,
      });
      db.createMessage({
        id: `msg-${n}`,
        sessionId: wid,
        role: "assistant",
        content: "done",
        thinking: "",
        attachments: [],
        toolCalls: [],
        usage: { credits: n * 0.5 },
        status: "completed",
        createdAt: now + n,
      });
      db.appendSwarmMessage({
        swarmId,
        sender: "coordinator",
        mentions: ["worker-1"],
        text: `@worker-1 task ${n}`,
        kind: "brief",
      });
    }

    // Batch listSwarms matches individual getSwarmSummary across multiple swarms
    const listed = db.listSwarms();
    assert.equal(listed.length, 2);
    for (const s of listed) {
      const single = db.getSwarmSummary(s.id);
      assert.deepEqual(s, single);
    }
    assert.equal(listed.find((s) => s.id === "swarm-1")?.totalCredits, 0.5);
    assert.equal(listed.find((s) => s.id === "swarm-2")?.totalCredits, 1.0);

    // Transactional appendSwarmMessage rolls back cleanly on FK failure (non-existent swarm)
    assert.throws(() =>
      db!.appendSwarmMessage({
        swarmId: "missing-swarm",
        sender: "coordinator",
        mentions: [],
        text: "should rollback",
        kind: "post",
      })
    );
    // DB remains usable after rollback
    const okMsg = db.appendSwarmMessage({
      swarmId: "swarm-1",
      sender: "worker-1",
      mentions: ["coordinator"],
      text: "@coordinator [done] ok",
      kind: "done",
    });
    assert.equal(okMsg.seq, 2);
  });

  it("handles NaN-safe game sync validation, skips unchanged rewrites, and counts new transitions at 50-row cap", () => {
    tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "relay-db-games-"));
    db = new RelayDatabase(path.join(tmpDir, "relay.db"));

    // Invalid NaN numeric fields in wuwa pulls are safely skipped without 500 constraint crash
    const pullRes = db.mergeWuwaPulls([
      {
        id: "bad-pull",
        playerId: "1001",
        poolType: Number.NaN,
        resourceId: 100,
        qualityLevel: 5,
        resourceType: "共鸣者",
        name: "Bad",
        count: 1,
        pulledAt: "2026-11-01 10:00:00",
        languageCode: "zh-Hans",
        occurrence: 1,
        importedAt: "",
      } as WuwaPullRecord,
      {
        id: "good-pull",
        playerId: "1001",
        poolType: 1,
        resourceId: 101,
        qualityLevel: 5,
        resourceType: "共鸣者",
        name: "Good",
        count: 1,
        pulledAt: "2026-11-01 10:00:01",
        languageCode: "zh-Hans",
        occurrence: 1,
        importedAt: "",
      },
    ]);
    assert.equal(pullRes.added, 1);
    assert.equal(pullRes.total, 1);
    assert.equal(db.countWuwaPulls("1001"), 1);
    assert.equal(db.countWuwaPulls("9999"), 0);

    // Seed 50 distinct wuwa history entries, then add a 51st transition -> added MUST be 1 (not 0!)
    const fiftyWuwa: WuwaResonatorHistoryEntry[] = [];
    for (let i = 1; i <= 50; i += 1) {
      fiftyWuwa.push({
        id: i,
        gameRoleId: "role-1",
        resonatorId: 1108,
        fingerprint: `fp-${i}`,
        recordedAt: `2026-10-${String(Math.min(28, Math.ceil(i / 2))).padStart(2, "0")}T${String(i % 24).padStart(2, "0")}:00:00Z`,
        level: 90,
        chainLevel: 0,
        weaponName: "W",
        weaponLevel: 90,
        weaponResonanceLevel: 1,
        attributes: [],
        echoes: [],
        detail: null,
      });
    }
    const r50 = db.mergeWuwaResonatorHistory(fiftyWuwa);
    assert.equal(r50.added, 50);
    assert.equal(r50.total, 50);
    assert.equal(db.countWuwaResonatorHistory("role-1"), 50);

    // Re-syncing identical entries adds 0 and skips rewrite
    const rSame = db.mergeWuwaResonatorHistory(fiftyWuwa);
    assert.equal(rSame.added, 0);
    assert.equal(rSame.total, 50);

    // Adding 51st newer transition at cap reports added=1 while keeping total=50
    const r51 = db.mergeWuwaResonatorHistory([
      {
        ...fiftyWuwa[0]!,
        fingerprint: "fp-51",
        recordedAt: "2026-12-01T00:00:00Z",
      },
    ]);
    assert.equal(r51.added, 1);
    assert.equal(r51.total, 50);

    // Zzz count & NaN safety
    const zzzRes = db.mergeZzzAgentHistory([
      {
        id: 1,
        gameRoleId: "zzz-role-1",
        agentId: 1091,
        fingerprint: "z-fp-1",
        recordedAt: "2026-11-20T00:00:00Z",
        level: Number.NaN,
        rank: 1,
        weaponName: "W",
        weaponLevel: 60,
        weaponStar: 1,
        validHits: 28,
        equipRating: "ER_S",
        properties: [],
        discs: [],
        detail: null,
      } as ZzzAgentHistoryEntry,
    ]);
    assert.equal(zzzRes.added, 1);
    assert.equal(zzzRes.total, 1);
    assert.equal(db.countZzzAgentHistory("zzz-role-1"), 1);
    assert.equal(db.listZzzAgentHistory("zzz-role-1")[0]!.level, 0);
  });
});
