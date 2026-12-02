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
  withDetail = true
): ZzzAgentHistoryEntry {
  return {
    id: 1,
    gameRoleId: "130012345",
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
});
