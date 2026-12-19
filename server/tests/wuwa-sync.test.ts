import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { afterEach, describe, it } from "node:test";
import { createRelayServer, type RelayServerInstance } from "../src/app.js";
import type { AppConfig } from "../src/config.js";
import type { WuwaPullRecord, WuwaResonatorHistoryEntry } from "../src/db.js";

function makeTempConfig(token: string): AppConfig {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "relay-wuwa-test-"));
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

function samplePull(
  id: string,
  name: string,
  pulledAt: string,
  quality = 5,
  playerId = "100385406"
): WuwaPullRecord {
  return {
    id,
    playerId,
    poolType: 1,
    resourceId: 1108,
    qualityLevel: quality,
    resourceType: "共鸣者",
    name,
    count: 1,
    pulledAt,
    languageCode: "zh-Hans",
    occurrence: 1,
    importedAt: "2026-11-27T00:00:00Z",
  };
}

function sampleHistory(
  resonatorId: number,
  fp: string,
  recordedAt: string,
  withDetail = true,
  gameRoleId = "100385406"
): WuwaResonatorHistoryEntry {
  return {
    id: 1,
    gameRoleId,
    resonatorId,
    fingerprint: fp,
    recordedAt,
    level: 90,
    chainLevel: 3,
    weaponName: "灼霜",
    weaponLevel: 90,
    weaponResonanceLevel: withDetail ? 1 : 0,
    attributes: [{ name: "暴击", value: "75.0%", iconUrl: "", sort: 5000 }],
    echoes: [],
    detail: withDetail
      ? {
          role: { roleId: resonatorId, name: "绯雪", level: 90, chainLevel: 3 },
          weapon: { weaponId: 21010016, name: "灼霜", level: 90, resonanceLevel: 1 },
          echoes: [],
          attributes: [],
        }
      : null,
  };
}

describe("wuwa sync routes and deduplication", () => {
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

  it("enforces bearer auth and merges pulls + resonator history with A->B->A preservation", async () => {
    const token = "secret-wuwa-token";
    const config = makeTempConfig(token);
    tempDirs.push(config.dataDir);
    const server = await createRelayServer(config, []);
    servers.push(server);
    const { baseUrl } = await server.listen();

    // Unauthenticated request rejected with 401
    const unauth = await fetch(`${baseUrl}/api/wuwa/sync`);
    assert.equal(unauth.status, 401);

    const headers = {
      Authorization: `Bearer ${token}`,
      "Content-Type": "application/json",
    };

    // Push pulls + nanosecond PC histories
    const res1 = await fetch(`${baseUrl}/api/wuwa/sync`, {
      method: "POST",
      headers,
      body: JSON.stringify({
        pulls: [
          samplePull("p1", "绯雪", "2026-11-12 19:35:38"),
          samplePull("p2", "白芷", "2026-11-12 19:35:39", 4),
        ],
        histories: [
          sampleHistory(1108, "fp-a", "2026-11-13T20:00:27.149363700+00:00", true),
          sampleHistory(1108, "fp-b", "2026-11-22T18:33:39.100000000+00:00", true),
          sampleHistory(1307, "fp-buling", "2026-11-14T10:00:00.000000000+00:00", true),
        ],
      }),
    });
    assert.equal(res1.status, 200);
    const body1 = (await res1.json()) as {
      ok: boolean;
      pullsAdded: number;
      pullsTotal: number;
      historiesAdded: number;
      historiesTotal: number;
    };
    assert.equal(body1.ok, true);
    assert.equal(body1.pullsAdded, 2);
    assert.equal(body1.pullsTotal, 2);
    assert.equal(body1.historiesAdded, 3);
    assert.equal(body1.historiesTotal, 3);

    // Push duplicate pull, same-fingerprint iOS snapshot at later timestamp (folds with earlier),
    // and A->B->A return to fp-a (preserved as distinct transition!)
    const res2 = await fetch(`${baseUrl}/api/wuwa/sync`, {
      method: "POST",
      headers,
      body: JSON.stringify({
        pulls: [samplePull("p1", "绯雪", "2026-11-12 19:35:38")],
        histories: [
          sampleHistory(1108, "fp-b", "2026-11-26T09:00:00Z", false),
          sampleHistory(1108, "fp-a", "2026-11-27T01:00:00Z", true),
        ],
      }),
    });
    assert.equal(res2.status, 200);
    const body2 = (await res2.json()) as {
      pullsAdded: number;
      pullsTotal: number;
      historiesAdded: number;
      historiesTotal: number;
    };
    assert.equal(body2.pullsAdded, 0);
    assert.equal(body2.pullsTotal, 2);
    assert.equal(body2.historiesAdded, 1);
    assert.equal(body2.historiesTotal, 4);

    // Verify GET /api/wuwa/sync ordering & gameRoleId filter
    const getRes = await fetch(`${baseUrl}/api/wuwa/sync?gameRoleId=100385406`, {
      headers: { Authorization: `Bearer ${token}` },
    });
    assert.equal(getRes.status, 200);
    const payload = (await getRes.json()) as {
      pulls: WuwaPullRecord[];
      histories: WuwaResonatorHistoryEntry[];
      stats: { pullCount: number; historyCount: number };
    };
    assert.equal(payload.stats.pullCount, 2);
    assert.equal(payload.stats.historyCount, 4);

    const feixueHist = payload.histories.filter((h) => h.resonatorId === 1108);
    assert.equal(feixueHist.length, 3);
    assert.equal(feixueHist[0].fingerprint, "fp-a");
    assert.equal(feixueHist[0].recordedAt, "2026-11-27T01:00:00Z");
    assert.equal(feixueHist[1].fingerprint, "fp-b");
    // Folded fp-b preserves earlier PC recordedAt and non-null detail
    assert.equal(feixueHist[1].recordedAt, "2026-11-22T18:33:39.100000000+00:00");
    assert.ok(feixueHist[1].detail);
    assert.equal(feixueHist[2].fingerprint, "fp-a");
    assert.equal(feixueHist[2].recordedAt, "2026-11-13T20:00:27.149363700+00:00");

    // Non-matching gameRoleId isolates BOTH pulls and histories (0 pulls, 0 histories)
    const otherRes = await fetch(`${baseUrl}/api/wuwa/sync?gameRoleId=999999999`, {
      headers: { Authorization: `Bearer ${token}` },
    });
    const otherPayload = (await otherRes.json()) as {
      pulls: WuwaPullRecord[];
      histories: WuwaResonatorHistoryEntry[];
      stats: { pullCount: number; historyCount: number };
    };
    assert.equal(otherPayload.pulls.length, 0);
    assert.equal(otherPayload.stats.pullCount, 0);
    assert.equal(otherPayload.histories.length, 0);
    assert.equal(otherPayload.stats.historyCount, 0);
  });

  it("isolates multiple playerId/gameRoleId accounts, supports fast-count omits, and counts new transitions past 50-row cap", async () => {
    const token = "secret-wuwa-multi";
    const config = makeTempConfig(token);
    tempDirs.push(config.dataDir);
    const server = await createRelayServer(config, []);
    servers.push(server);
    const { baseUrl } = await server.listen();

    const headers = {
      Authorization: `Bearer ${token}`,
      "Content-Type": "application/json",
    };

    // Seed two distinct accounts
    const seedRes = await fetch(`${baseUrl}/api/wuwa/sync`, {
      method: "POST",
      headers,
      body: JSON.stringify({
        pulls: [
          samplePull("a-1", "椿", "2026-11-01 10:00:00", 5, "acct-A"),
          samplePull("b-1", "今汐", "2026-11-01 11:00:00", 5, "acct-B"),
        ],
        histories: [
          sampleHistory(1108, "fp-a1", "2026-11-01T10:00:00Z", true, "acct-A"),
          sampleHistory(1108, "fp-b1", "2026-11-01T11:00:00Z", true, "acct-B"),
        ],
      }),
    });
    assert.equal(seedRes.status, 200);

    // Filter by playerId only -> filters both pulls and histories
    const resB = await fetch(`${baseUrl}/api/wuwa/sync?playerId=acct-B`, {
      headers: { Authorization: `Bearer ${token}` },
    });
    assert.equal(resB.status, 200);
    const dataB = (await resB.json()) as {
      pulls: WuwaPullRecord[];
      histories: WuwaResonatorHistoryEntry[];
      stats: { pullCount: number; historyCount: number };
    };
    assert.equal(dataB.pulls.length, 1);
    assert.equal(dataB.pulls[0]!.id, "b-1");
    assert.equal(dataB.histories.length, 1);
    assert.equal(dataB.histories[0]!.gameRoleId, "acct-B");

    // Mixed query: gameRoleId=acct-A & playerId=acct-B filters each table by its respective param
    const resMixed = await fetch(`${baseUrl}/api/wuwa/sync?gameRoleId=acct-A&playerId=acct-B`, {
      headers: { Authorization: `Bearer ${token}` },
    });
    const dataMixed = (await resMixed.json()) as {
      pulls: WuwaPullRecord[];
      histories: WuwaResonatorHistoryEntry[];
    };
    assert.equal(dataMixed.pulls[0]!.playerId, "acct-B");
    assert.equal(dataMixed.histories[0]!.gameRoleId, "acct-A");

    // Empty POST /api/wuwa/sync uses fast COUNT(*) path without deserializing JSON
    const emptySync = await fetch(`${baseUrl}/api/wuwa/sync`, {
      method: "POST",
      headers,
      body: JSON.stringify({}),
    });
    assert.equal(emptySync.status, 200);
    const emptyBody = (await emptySync.json()) as {
      pullsAdded: number;
      pullsTotal: number;
      historiesAdded: number;
      historiesTotal: number;
    };
    assert.equal(emptyBody.pullsAdded, 0);
    assert.equal(emptyBody.pullsTotal, 2);
    assert.equal(emptyBody.historiesAdded, 0);
    assert.equal(emptyBody.historiesTotal, 2);

    // Top-level gameRoleId scopes both pullsTotal and historiesTotal consistently on POST /api/wuwa/sync
    const scopedEmpty = await fetch(`${baseUrl}/api/wuwa/sync`, {
      method: "POST",
      headers,
      body: JSON.stringify({ gameRoleId: "acct-A" }),
    });
    assert.equal(scopedEmpty.status, 200);
    const scopedEmptyBody = (await scopedEmpty.json()) as {
      pullsTotal: number;
      historiesTotal: number;
    };
    assert.equal(scopedEmptyBody.pullsTotal, 1);
    assert.equal(scopedEmptyBody.historiesTotal, 1);

    // Fill resonator 2001 to 50 distinct entries, then push 2 newer transitions -> added must be 2, total stays capped
    const initial50: WuwaResonatorHistoryEntry[] = [];
    for (let i = 0; i < 50; i++) {
      const day = String(1 + Math.floor(i / 24)).padStart(2, "0");
      const hour = String(i % 24).padStart(2, "0");
      initial50.push(sampleHistory(2001, `fp-${i}`, `2026-10-${day}T${hour}:00:00Z`, false, "acct-cap"));
    }
    const fillRes = await fetch(`${baseUrl}/api/wuwa/sync/history`, {
      method: "POST",
      headers,
      body: JSON.stringify({ histories: initial50 }),
    });
    assert.equal(fillRes.status, 200);
    assert.equal(((await fillRes.json()) as { added: number }).added, 50);

    const overflowRes = await fetch(`${baseUrl}/api/wuwa/sync/history`, {
      method: "POST",
      headers,
      body: JSON.stringify({
        histories: [
          sampleHistory(2001, "fp-50", "2026-10-10T01:00:00Z", false, "acct-cap"),
          sampleHistory(2001, "fp-51", "2026-10-10T02:00:00Z", false, "acct-cap"),
        ],
      }),
    });
    assert.equal(overflowRes.status, 200);
    const overflowJson = (await overflowRes.json()) as { added: number; total: number };
    assert.equal(overflowJson.added, 2);

    const capCheck = await fetch(`${baseUrl}/api/wuwa/sync?gameRoleId=acct-cap`, {
      headers: { Authorization: `Bearer ${token}` },
    });
    const capData = (await capCheck.json()) as { histories: WuwaResonatorHistoryEntry[] };
    assert.equal(capData.histories.length, 50);
    assert.equal(capData.histories[0]!.fingerprint, "fp-51");
  });

  it("rejects malformed/NaN payloads and invalid dates with 400 instead of 500", async () => {
    const token = "secret-wuwa-valid";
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
      { path: "/api/wuwa/sync/pulls", body: { pulls: [{ ...samplePull("p1", "x", "2026-11-12 19:35:38"), poolType: "not-a-num" }] } },
      { path: "/api/wuwa/sync/pulls", body: { pulls: [{ ...samplePull("p1", "x", "not-a-date") }] } },
      { path: "/api/wuwa/sync/pulls", body: { pulls: [{ ...samplePull("p1", "x", "2026-11-12 19:35:38"), qualityLevel: 99 }] } },
      { path: "/api/wuwa/sync/history", body: { histories: [{ ...sampleHistory(1108, "fp", "2026-11-12T10:00:00Z"), resonatorId: "abc" }] } },
      { path: "/api/wuwa/sync/history", body: { histories: [{ ...sampleHistory(1108, "fp", "invalid-date") }] } },
      { path: "/api/wuwa/sync/history", body: { histories: [{ ...sampleHistory(1108, "fp", "2026-11-12T10:00:00Z"), level: -5 }] } },
      { path: "/api/wuwa/sync/history", body: { histories: [{ ...sampleHistory(1108, "fp", "2026-11-12T10:00:00Z"), detail: ["array-not-object"] }] } },
      { path: "/api/wuwa/sync", body: { pulls: "not-an-array" } },
    ];

    for (const tc of badPayloads) {
      const res = await fetch(`${baseUrl}${tc.path}`, {
        method: "POST",
        headers,
        body: JSON.stringify(tc.body),
      });
      assert.equal(res.status, 400, `Expected 400 for ${tc.path} with ${JSON.stringify(tc.body)}`);
    }

    // Overlong query param rejected with 400
    const badQuery = await fetch(`${baseUrl}/api/wuwa/sync?gameRoleId=${"x".repeat(80)}`, {
      headers: { Authorization: `Bearer ${token}` },
    });
    assert.equal(badQuery.status, 400);
  });
});
