import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { afterEach, describe, it } from "node:test";
import { createRelayServer, type RelayServerInstance } from "../src/app.js";
import type { AppConfig } from "../src/config.js";
import type { ZzzAgentHistoryEntry } from "../src/db.js";

function makeTempConfig(token: string): AppConfig {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "relay-zzz-test-"));
  const uploadsDir = path.join(dir, "uploads");
  const defaultCwd = path.join(dir, "cwd");
  fs.mkdirSync(uploadsDir, { recursive: true });
  fs.mkdirSync(defaultCwd, { recursive: true });
  return {
    host: "127.0.0.1",
    port: 0,
    relayToken: token,
    dataDir: dir,
    uploadsDir,
    dbPath: path.join(dir, "relay.db"),
    agentsConfigPath: path.join(dir, "agents.json"),
    defaultCwd,
    homeDir: dir,
    stUrl: "http://127.0.0.1:8000",
    stPublicUrl: "https://st.example.com",
    tavernProfileDir: path.join(dir, "tavern-profile"),
    tavernAuthPath: path.join(dir, "tavern-auth.json"),
    tavernEnabled: false,
    stDataDir: null,
  };
}

function sampleZzzHistory(
  agentId: number,
  fp: string,
  recordedAt: string,
  validHits = 28,
  withDetail = true,
  gameRoleId = "130012345"
): ZzzAgentHistoryEntry {
  return {
    id: 1,
    gameRoleId,
    agentId,
    fingerprint: fp,
    recordedAt,
    level: 60,
    rank: 2,
    weaponName: "霰落星殿",
    weaponLevel: 60,
    weaponStar: withDetail ? 1 : 0,
    validHits,
    equipRating: validHits >= 30 ? "ER_S" : "ER_A",
    properties: [{ propertyName: "攻击力", propertyId: 12101, base: "1550", add: "1400", final: "2950" }],
    discs: [],
    detail: withDetail
      ? {
          id: agentId,
          name_mi18n: "星见雅",
          level: 60,
          rank: 2,
          weapon: { id: 14109, name: "霰落星殿", level: 60, star: 1 },
          equip: [],
          properties: [],
        }
      : null,
  };
}

describe("zzz sync routes and deduplication", () => {
  const servers: RelayServerInstance[] = [];
  const tempDirs: string[] = [];

  afterEach(async () => {
    while (servers.length > 0) {
      await servers.pop()!.close();
    }
    while (tempDirs.length > 0) {
      fs.rmSync(tempDirs.pop()!, { recursive: true, force: true });
    }
  });

  it("enforces bearer auth and merges agent history with A->B->A preservation", async () => {
    const token = "secret-zzz-token";
    const config = makeTempConfig(token);
    tempDirs.push(config.dataDir);
    const server = await createRelayServer(config, []);
    servers.push(server);
    const { baseUrl } = await server.listen();

    const unauth = await fetch(`${baseUrl}/api/zzz/sync`);
    assert.equal(unauth.status, 401);

    const headers = {
      Authorization: `Bearer ${token}`,
      "Content-Type": "application/json",
    };

    const res1 = await fetch(`${baseUrl}/api/zzz/sync`, {
      method: "POST",
      headers,
      body: JSON.stringify({
        histories: [
          sampleZzzHistory(1091, "fp-a", "2026-11-18T10:00:00.123456789Z", 26, true),
          sampleZzzHistory(1091, "fp-b", "2026-11-22T12:00:00Z", 31, true),
          sampleZzzHistory(1261, "fp-astrid", "2026-11-20T08:00:00Z", 24, true),
        ],
      }),
    });
    assert.equal(res1.status, 200);
    const body1 = (await res1.json()) as {
      ok: boolean;
      historiesAdded: number;
      historiesTotal: number;
    };
    assert.equal(body1.ok, true);
    assert.equal(body1.historiesAdded, 3);
    assert.equal(body1.historiesTotal, 3);

    // Adjacent duplicate (without detail) folds with earlier fp-b, while A->B->A preserves transition
    const res2 = await fetch(`${baseUrl}/api/zzz/sync/history`, {
      method: "POST",
      headers,
      body: JSON.stringify({
        entries: [
          sampleZzzHistory(1091, "fp-b", "2026-11-24T09:00:00Z", 31, false),
          sampleZzzHistory(1091, "fp-a", "2026-11-27T01:00:00Z", 26, true),
        ],
      }),
    });
    assert.equal(res2.status, 200);
    const body2 = (await res2.json()) as {
      ok: boolean;
      added: number;
      total: number;
    };
    assert.equal(body2.ok, true);
    assert.equal(body2.added, 1);
    assert.equal(body2.total, 4);

    const getRes = await fetch(`${baseUrl}/api/zzz/sync?gameRoleId=130012345`, {
      headers: { Authorization: `Bearer ${token}` },
    });
    assert.equal(getRes.status, 200);
    const payload = (await getRes.json()) as {
      histories: ZzzAgentHistoryEntry[];
      stats: { historyCount: number };
    };
    assert.equal(payload.stats.historyCount, 4);

    const miyabiHist = payload.histories.filter((h) => h.agentId === 1091);
    assert.equal(miyabiHist.length, 3);
    assert.equal(miyabiHist[0].fingerprint, "fp-a");
    assert.equal(miyabiHist[0].recordedAt, "2026-11-27T01:00:00Z");
    assert.equal(miyabiHist[1].fingerprint, "fp-b");
    assert.equal(miyabiHist[1].recordedAt, "2026-11-22T12:00:00Z");
    assert.ok(miyabiHist[1].detail);
    assert.equal(miyabiHist[2].fingerprint, "fp-a");
    assert.equal(miyabiHist[2].recordedAt, "2026-11-18T10:00:00.123456789Z");

    const otherRes = await fetch(`${baseUrl}/api/zzz/sync?gameRoleId=999999999`, {
      headers: { Authorization: `Bearer ${token}` },
    });
    const otherPayload = (await otherRes.json()) as {
      histories: ZzzAgentHistoryEntry[];
      stats: { historyCount: number };
    };
    assert.equal(otherPayload.histories.length, 0);
    assert.equal(otherPayload.stats.historyCount, 0);
  });

  it("supports unified entries alias + top-level gameRoleId across /sync and /sync/history and counts transitions at 50-row cap", async () => {
    const token = "secret-zzz-compat";
    const config = makeTempConfig(token);
    tempDirs.push(config.dataDir);
    const server = await createRelayServer(config, []);
    servers.push(server);
    const { baseUrl } = await server.listen();

    const headers = {
      Authorization: `Bearer ${token}`,
      "Content-Type": "application/json",
    };

    // POST /api/zzz/sync now accepts `entries` alias and inherits top-level `gameRoleId`
    const itemWithoutRole: Record<string, unknown> = { ...sampleZzzHistory(1091, "fp-top", "2026-11-20T00:00:00Z") };
    delete itemWithoutRole.gameRoleId;

    const resAlias = await fetch(`${baseUrl}/api/zzz/sync`, {
      method: "POST",
      headers,
      body: JSON.stringify({
        gameRoleId: "zzz-acct-1",
        entries: [itemWithoutRole],
      }),
    });
    assert.equal(resAlias.status, 200);
    const aliasJson = (await resAlias.json()) as { historiesAdded: number; historiesTotal: number };
    assert.equal(aliasJson.historiesAdded, 1);
    assert.equal(aliasJson.historiesTotal, 1);

    // POST /api/zzz/sync/history also inherits top-level gameRoleId
    const item2: Record<string, unknown> = { ...sampleZzzHistory(1091, "fp-top2", "2026-11-21T00:00:00Z") };
    delete item2.gameRoleId;
    const resHist = await fetch(`${baseUrl}/api/zzz/sync/history`, {
      method: "POST",
      headers,
      body: JSON.stringify({
        gameRoleId: "zzz-acct-2",
        histories: [item2],
      }),
    });
    assert.equal(resHist.status, 200);
    assert.equal(((await resHist.json()) as { total: number }).total, 1);

    // Omitted histories uses fast count filtered by optional top-level gameRoleId
    const countOnly = await fetch(`${baseUrl}/api/zzz/sync`, {
      method: "POST",
      headers,
      body: JSON.stringify({ gameRoleId: "zzz-acct-1" }),
    });
    assert.equal(countOnly.status, 200);
    const countJson = (await countOnly.json()) as { historiesAdded: number; historiesTotal: number };
    assert.equal(countJson.historiesAdded, 0);
    assert.equal(countJson.historiesTotal, 1);

    // 50-row cap overflow accurately reports added count
    const batch50: ZzzAgentHistoryEntry[] = [];
    for (let i = 0; i < 50; i++) {
      const day = String(1 + Math.floor(i / 24)).padStart(2, "0");
      const hour = String(i % 24).padStart(2, "0");
      batch50.push(sampleZzzHistory(1301, `zfp-${i}`, `2026-10-${day}T${hour}:00:00Z`, 25, false, "zzz-cap"));
    }
    const rFill = await fetch(`${baseUrl}/api/zzz/sync/history`, {
      method: "POST",
      headers,
      body: JSON.stringify({ histories: batch50 }),
    });
    assert.equal(rFill.status, 200);
    assert.equal(((await rFill.json()) as { added: number }).added, 50);

    const rMore = await fetch(`${baseUrl}/api/zzz/sync/history`, {
      method: "POST",
      headers,
      body: JSON.stringify({
        histories: [
          sampleZzzHistory(1301, "zfp-50", "2026-10-10T01:00:00Z", 30, false, "zzz-cap"),
        ],
      }),
    });
    assert.equal(rMore.status, 200);
    assert.equal(((await rMore.json()) as { added: number }).added, 1);
  });

  it("rejects malformed/NaN payloads and invalid dates with 400 instead of 500", async () => {
    const token = "secret-zzz-valid";
    const config = makeTempConfig(token);
    tempDirs.push(config.dataDir);
    const server = await createRelayServer(config, []);
    servers.push(server);
    const { baseUrl } = await server.listen();

    const headers = {
      Authorization: `Bearer ${token}`,
      "Content-Type": "application/json",
    };

    const badPayloads: Array<{ path: string; body: unknown }> = [
      { path: "/api/zzz/sync/history", body: { histories: [{ ...sampleZzzHistory(1091, "fp", "2026-11-18T10:00:00Z"), agentId: "bad" }] } },
      { path: "/api/zzz/sync/history", body: { histories: [{ ...sampleZzzHistory(1091, "fp", "not-a-date") }] } },
      { path: "/api/zzz/sync/history", body: { histories: [{ ...sampleZzzHistory(1091, "fp", "2026-11-18T10:00:00Z"), level: -1 }] } },
      { path: "/api/zzz/sync/history", body: { histories: [{ ...sampleZzzHistory(1091, "fp", "2026-11-18T10:00:00Z"), validHits: 9999 }] } },
      { path: "/api/zzz/sync/history", body: { histories: [{ ...sampleZzzHistory(1091, "fp", "2026-11-18T10:00:00Z"), discs: "not-array" }] } },
      { path: "/api/zzz/sync/history", body: { histories: [{ ...sampleZzzHistory(1091, "fp", "2026-11-18T10:00:00Z"), detail: ["bad"] }] } },
      { path: "/api/zzz/sync", body: { gameRoleId: 12345 } },
      { path: "/api/zzz/sync", body: { entries: "not-an-array" } },
    ];

    for (const tc of badPayloads) {
      const res = await fetch(`${baseUrl}${tc.path}`, {
        method: "POST",
        headers,
        body: JSON.stringify(tc.body),
      });
      assert.equal(res.status, 400, `Expected 400 for ${tc.path}`);
    }

    const badQuery = await fetch(`${baseUrl}/api/zzz/sync?gameRoleId=${"x".repeat(80)}`, {
      headers: { Authorization: `Bearer ${token}` },
    });
    assert.equal(badQuery.status, 400);
  });
});
