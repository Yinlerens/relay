import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { afterEach, describe, it } from "node:test";
import { createRelayServer, type RelayServerInstance } from "../src/app.js";
import type { AppConfig } from "../src/config.js";
import type { SilverPullRecord } from "../src/db.js";
import {
  extractSilverRedirectUrlsFromLog,
  fetchSilverPoolPulls,
  isAllowedSilverGachaHost,
  normalizeSilverRawRows,
  scanSilverPalaceLogDir,
  scanSilverPalaceLogDirAsync,
} from "../src/routes/silver.js";

function makeTempConfig(token: string, silverPalaceLogDir: string | null = null): AppConfig {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "relay-silver-test-"));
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
    silverPalaceLogDir,
  };
}

function samplePull(
  id: string,
  itemName: string,
  pulledAt: string,
  level = 4,
  poolId = 2001,
  roleId = "88001234",
  seq = 1
): SilverPullRecord {
  return {
    id,
    roleId,
    poolId,
    poolTypeName: poolId === 2001 ? "限时剧目" : "限时独白",
    itemTypeName: poolId === 2001 ? "角色" : "动机",
    itemName,
    level,
    pulledAt,
    seq,
    occurrence: 1,
    importedAt: "2026-12-18T00:00:00Z",
  };
}

describe("silver palace log extraction, gacha fetcher, and sync routes", () => {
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

  it("enforces host allowlist and extracts newest redirect URL per (roleId, poolId)", () => {
    assert.equal(isAllowedSilverGachaHost("pd-release-cn-gacha.happyelement.com.cn"), true);
    assert.equal(isAllowedSilverGachaHost("pd-release-global-gacha.silverpalacegame.com"), true);
    assert.equal(isAllowedSilverGachaHost("gacha.elementagames.com"), true);
    assert.equal(isAllowedSilverGachaHost("evil.happyelement.com.cn.attacker.org"), false);
    assert.equal(isAllowedSilverGachaHost("127.0.0.1"), false);

    const logText = [
      "[100:200:1216/005138.412:VERBOSE1] NetworkDelegate: https://pd-release-cn-gacha.happyelement.com.cn/gacha/redirect?inapp=1&lang=c_zh&pool_id=2001&role_id=9001&ticket=old_ticket&timestamp=1797353496&sign=old_sign",
      "[100:200:1216/234635.465:VERBOSE1] NetworkDelegate: https://pd-release-cn-gacha.happyelement.com.cn/gacha/redirect?inapp=1&lang=c_zh&pool_id=2001&role_id=9001&ticket=new_ticket&timestamp=1797435994&sign=new_sign",
      "[100:200:1216/234700.100:VERBOSE1] NetworkDelegate: https://pd-release-cn-gacha.happyelement.com.cn/gacha/redirect?inapp=1&lang=c_zh&pool_id=3001&role_id=9001&ticket=motive_ticket&timestamp=1797436020&sign=motive_sign",
      "[100:200:1216/234705.100:VERBOSE1] NetworkDelegate: https://evil.example.com/gacha/redirect?pool_id=2001&role_id=9001&ticket=x&sign=y",
    ].join("\n");

    const found = extractSilverRedirectUrlsFromLog(logText, "cef3.log");
    assert.equal(found.length, 2);
    const pool2001 = found.find((x) => x.poolId === 2001);
    const pool3001 = found.find((x) => x.poolId === 3001);
    assert.ok(pool2001);
    assert.ok(pool3001);
    assert.equal(pool2001.timestamp, 1797435994);
    assert.ok(pool2001.url.includes("ticket=new_ticket"));
    assert.equal(pool3001.poolName, "限时独白");
  });

  it("normalizes 10-pull same-second rows deterministically across repeated imports", () => {
    // Newest-first API order: [itemC (newest), itemA, 5★ 灰姑娘, itemA (oldest)] all at same second
    const rowsNewestFirst = [
      { item_type_name: "动机", item_name: "铜怀表", pool_type_name: "限时剧目", date: "2026-12-16 20:00:00", level: 0 },
      { item_type_name: "动机", item_name: "旧铁钥匙", pool_type_name: "限时剧目", date: "2026-12-16 20:00:00", level: 0 },
      { item_type_name: "角色", item_name: "灰姑娘", pool_type_name: "限时剧目", date: "2026-12-16 20:00:00", level: 4 },
      { item_type_name: "动机", item_name: "旧铁钥匙", pool_type_name: "限时剧目", date: "2026-12-16 20:00:00", level: 0 },
    ];

    const firstPass = normalizeSilverRawRows(rowsNewestFirst, {
      roleId: "9001",
      poolId: 2001,
      importedAt: "2026-12-18T00:00:00Z",
    });
    assert.equal(firstPass.length, 4);
    // Returned newest-first: seq should be 4, 3, 2, 1
    assert.deepEqual(
      firstPass.map((r) => ({ name: r.itemName, seq: r.seq, occ: r.occurrence })),
      [
        { name: "铜怀表", seq: 4, occ: 1 },
        { name: "旧铁钥匙", seq: 3, occ: 2 },
        { name: "灰姑娘", seq: 2, occ: 1 },
        { name: "旧铁钥匙", seq: 1, occ: 1 },
      ]
    );

    // Next day, a newer pull arrives; older timestamp IDs & seqs must remain identical!
    const secondPass = normalizeSilverRawRows(
      [
        { item_type_name: "角色", item_name: "阿芙", pool_type_name: "限时剧目", date: "2026-12-17 10:00:00", level: 2 },
        ...rowsNewestFirst,
      ],
      {
        roleId: "9001",
        poolId: 2001,
        importedAt: "2026-12-18T01:00:00Z",
      }
    );
    assert.deepEqual(
      secondPass.slice(1).map((r) => r.id),
      firstPass.map((r) => r.id)
    );
  });

  it("paginates get_list with Bearer token and surfaces expired ticket errors", async () => {
    const requestedUrls: string[] = [];
    const mockFetch: typeof fetch = async (input, init) => {
      const url = typeof input === "string" ? input : input.toString();
      requestedUrls.push(url);
      if (url.includes("/gacha/redirect")) {
        if (url.includes("ticket=expired")) {
          return new Response("<html></html>", {
            status: 200,
            headers: { "Content-Type": "text/html" },
          });
        }
        const html = `
          <script>
            window.GACHA_LIST_URL = "/server/index.php/gacha/get_list";
            window.GACHA_ACCESS_TOKEN = "mock-bearer-token-123";
          </script>
        `;
        return new Response(html, {
          status: 200,
          headers: { "Content-Type": "text/html" },
        });
      }
      const auth = new Headers(init?.headers).get("Authorization");
      assert.equal(auth, "Bearer mock-bearer-token-123");
      const parsed = new URL(url);
      const page = parsed.searchParams.get("page");
      if (page === "1") {
        return Response.json({
          code: 0,
          data: {
            total_page: 2,
            next_cursor: "28758970182",
            log_data: [
              { item_type_name: "角色", item_name: "灰姑娘", pool_type_name: "限时剧目", date: "2026-12-16 21:00:00", level: 4 },
            ],
          },
        });
      }
      assert.equal(parsed.searchParams.get("cursor"), "28758970182");
      return Response.json({
        code: 0,
        data: {
          total_page: 2,
          next_cursor: "28758970177",
          log_data: [
            { item_type_name: "角色", item_name: "库拉蒂", pool_type_name: "限时剧目", date: "2026-12-16 20:55:00", level: 3 },
          ],
        },
      });
    };

    const res = await fetchSilverPoolPulls(
      "https://pd-release-cn-gacha.happyelement.com.cn/gacha/redirect?pool_id=2001&role_id=9001&ticket=good&timestamp=1797435994&sign=abc",
      { fetchImpl: mockFetch }
    );
    assert.equal(res.poolId, 2001);
    assert.equal(res.roleId, "9001");
    assert.equal(res.pulls.length, 2);
    assert.equal(res.pulls[0]!.itemName, "灰姑娘");
    assert.equal(res.pulls[0]!.level, 4);
    assert.equal(res.pulls[1]!.itemName, "库拉蒂");
    assert.equal(res.pulls[1]!.level, 3);
    assert.equal(requestedUrls.length, 3);

    await assert.rejects(
      () =>
        fetchSilverPoolPulls(
          "https://pd-release-cn-gacha.happyelement.com.cn/gacha/redirect?pool_id=2001&role_id=9001&ticket=expired&timestamp=1797435994&sign=abc",
          { fetchImpl: mockFetch }
        ),
      /失效|访问令牌/
    );

    await assert.rejects(
      () => fetchSilverPoolPulls("https://evil.example.com/gacha/redirect?pool_id=2001&ticket=a&sign=b"),
      /无效/
    );

    // Pre-hop redirect guard: 302 to disallowed host MUST be rejected BEFORE fetching the evil target
    const redirectFetches: string[] = [];
    const redirectMock: typeof fetch = async (input) => {
      const url = typeof input === "string" ? input : input.toString();
      redirectFetches.push(url);
      return new Response(null, {
        status: 302,
        headers: { Location: "https://evil.example.com/steal" },
      });
    };
    await assert.rejects(
      () =>
        fetchSilverPoolPulls(
          "https://pd-release-global-gacha.silverpalacegame.com/gacha/redirect?pool_id=2001&role_id=9001&ticket=t&timestamp=1797435994&sign=s",
          { fetchImpl: redirectMock }
        ),
      /白名单/
    );
    assert.equal(redirectFetches.length, 1, "must NOT follow redirect to disallowed host");

    // Oversized HTML response rejected cleanly
    const hugeMock: typeof fetch = async () =>
      new Response("x", {
        status: 200,
        headers: { "Content-Length": String(5 * 1024 * 1024) },
      });
    await assert.rejects(
      () =>
        fetchSilverPoolPulls(
          "https://pd-release-global-gacha.silverpalacegame.com/gacha/redirect?pool_id=2001&role_id=9001&ticket=t&timestamp=1797435994&sign=s",
          { fetchImpl: hugeMock }
        ),
      /上限/
    );
  });

  it("enforces bearer auth, syncs pulls idempotently, and scans local PC cef3 logs safely", async () => {
    const logDir = fs.mkdtempSync(path.join(os.tmpdir(), "relay-silver-logs-"));
    tempDirs.push(logDir);
    fs.writeFileSync(
      path.join(logDir, "cef3.log"),
      "[1:2:1218/020000.000:VERBOSE1] NetworkDelegate::NotifyBeforeURLRequest: https://pd-release-cn-gacha.happyelement.com.cn/gacha/redirect?inapp=1&lang=c_zh&pool_id=2001&role_id=88001234&ticket=secret_ticket_xyz&timestamp=1797530000&sign=secret_sign_xyz\n",
      "utf8"
    );

    const discovered = scanSilverPalaceLogDir(logDir);
    assert.equal(discovered.length, 1);
    assert.equal(discovered[0]!.poolId, 2001);
    const discoveredAsync = await scanSilverPalaceLogDirAsync(logDir);
    assert.deepEqual(discoveredAsync, discovered);

    const mockFetch: typeof fetch = async (input) => {
      const url = typeof input === "string" ? input : input.toString();
      if (url.includes("/gacha/redirect")) {
        return new Response(
          `<script>window.GACHA_LIST_URL="/server/index.php/gacha/get_list";window.GACHA_ACCESS_TOKEN="tok";</script>`,
          { status: 200 }
        );
      }
      return Response.json({
        code: 0,
        data: {
          total_page: 1,
          next_cursor: "",
          log_data: [
            { item_type_name: "角色", item_name: "灰姑娘", pool_type_name: "限时剧目", date: "2026-12-17 18:00:00", level: 4 },
            { item_type_name: "角色", item_name: "阿芙", pool_type_name: "限时剧目", date: "2026-12-17 18:00:00", level: 2 },
          ],
        },
      });
    };

    const token = "secret-silver-token";
    const config = makeTempConfig(token, logDir);
    tempDirs.push(config.dataDir);
    const server = await createRelayServer(config, [], { silverFetch: mockFetch });
    servers.push(server);
    const { baseUrl } = await server.listen();

    // Unauthenticated blocked
    const unauth = await fetch(`${baseUrl}/api/silver/sync`);
    assert.equal(unauth.status, 401);

    const headers = {
      Authorization: `Bearer ${token}`,
      "Content-Type": "application/json",
    };

    // Local status must NOT leak ticket or sign
    const statusResp = await fetch(`${baseUrl}/api/silver/local-status`, { headers });
    assert.equal(statusResp.status, 200);
    const statusText = await statusResp.text();
    assert.equal(statusText.includes("secret_ticket_xyz"), false);
    assert.equal(statusText.includes("secret_sign_xyz"), false);
    const statusJson = JSON.parse(statusText) as {
      available: boolean;
      discoveredPools: Array<{ poolId: number; poolName: string }>;
    };
    assert.equal(statusJson.available, true);
    assert.equal(statusJson.discoveredPools.length, 1);
    assert.equal(statusJson.discoveredPools[0]!.poolId, 2001);

    // Local scan fetches & persists
    const authOnly = { Authorization: `Bearer ${token}` };
    const scanResp = await fetch(`${baseUrl}/api/silver/scan-local`, { method: "POST", headers: authOnly });
    assert.equal(scanResp.status, 200);
    const scanJson = (await scanResp.json()) as {
      ok: boolean;
      pullsAdded: number;
      pullsTotal: number;
      poolResults: Array<{ status: string; fetched: number; added: number }>;
    };
    assert.equal(scanJson.ok, true);
    assert.equal(scanJson.pullsAdded, 2);
    assert.equal(scanJson.pullsTotal, 2);
    assert.equal(scanJson.poolResults[0]!.status, "ok");

    // Second scan is idempotent (0 newly added)
    const scanResp2 = await fetch(`${baseUrl}/api/silver/scan-local`, {
      method: "POST",
      headers,
      body: "{}",
    });
    const scanJson2 = (await scanResp2.json()) as { pullsAdded: number; pullsTotal: number };
    assert.equal(scanJson2.pullsAdded, 0);
    assert.equal(scanJson2.pullsTotal, 2);

    // Push additional motive pull via /api/silver/sync
    const pushResp = await fetch(`${baseUrl}/api/silver/sync`, {
      method: "POST",
      headers,
      body: JSON.stringify({
        pulls: [samplePull("88001234:3001:2026-12-17 19:00:00:石中流火之谜:1", "石中流火之谜", "2026-12-17 19:00:00", 4, 3001)],
      }),
    });
    assert.equal(pushResp.status, 200);
    const pushJson = (await pushResp.json()) as { ok: boolean; pullsAdded: number; pullsTotal: number };
    assert.equal(pushJson.pullsAdded, 1);
    assert.equal(pushJson.pullsTotal, 3);

    // GET /api/silver/sync returns all 3 pulls
    const getResp = await fetch(`${baseUrl}/api/silver/sync?roleId=88001234`, { headers });
    assert.equal(getResp.status, 200);
    const getJson = (await getResp.json()) as { pulls: SilverPullRecord[]; stats: { pullCount: number } };
    assert.equal(getJson.stats.pullCount, 3);
    assert.equal(getJson.pulls[0]!.itemName, "石中流火之谜");

    // Invalid payload rejected with 400
    const badResp = await fetch(`${baseUrl}/api/silver/sync`, {
      method: "POST",
      headers,
      body: JSON.stringify({ pulls: [{ id: "", roleId: "1", poolId: -1 }] }),
    });
    assert.equal(badResp.status, 400);
  });

  it("returns already-captured pulls and actionable message when cef3.log tickets are burned (invalid_ticket)", async () => {
    const logDir = fs.mkdtempSync(path.join(os.tmpdir(), "relay-silver-burned-"));
    tempDirs.push(logDir);
    fs.writeFileSync(
      path.join(logDir, "cef3.log"),
      "[1:2:1218/030000.000:VERBOSE1] https://pd-release-cn-gacha.happyelement.com.cn/gacha/redirect?pool_id=2001&role_id=88001234&ticket=burned&timestamp=1797530000&sign=sig\n",
      "utf8"
    );

    const burnedFetch: typeof fetch = async () => {
      const resp = new Response("<html></html>", { status: 200 });
      Object.defineProperty(resp, "url", {
        value: "https://pd-release-cn-gacha.happyelement.com.cn/c_zh/gacha?result=invalid_ticket",
      });
      return resp;
    };

    const token = "burned-ticket-token";
    const config = makeTempConfig(token, logDir);
    tempDirs.push(config.dataDir);
    const server = await createRelayServer(config, [], { silverFetch: burnedFetch });
    servers.push(server);
    const { baseUrl } = await server.listen();

    const headers = {
      Authorization: `Bearer ${token}`,
      "Content-Type": "application/json",
    };

    // Before capture script pushes anything, scan-local explains silver-capture.ps1
    const emptyScan = await fetch(`${baseUrl}/api/silver/scan-local`, {
      method: "POST",
      headers,
      body: "{}",
    });
    assert.equal(emptyScan.status, 200);
    const emptyJson = (await emptyScan.json()) as {
      pulls: SilverPullRecord[];
      message?: string;
      poolResults: Array<{ status: string; error?: string }>;
    };
    assert.equal(emptyJson.pulls.length, 0);
    assert.equal(emptyJson.poolResults[0]!.status, "error");
    assert.match(emptyJson.message ?? "", /silver-capture\.ps1/);

    // Simulate silver-capture.ps1 pushing captured records to local PC node
    const pushResp = await fetch(`${baseUrl}/api/silver/sync`, {
      method: "POST",
      headers,
      body: JSON.stringify({
        pulls: [samplePull("88001234:2001:2026-12-18 12:00:00:灰姑娘:1", "灰姑娘", "2026-12-18 12:00:00", 4, 2001)],
      }),
    });
    assert.equal(pushResp.status, 200);

    // Subsequent scan-local still returns stored pulls along with guidance message
    const storedScan = await fetch(`${baseUrl}/api/silver/scan-local`, {
      method: "POST",
      headers,
      body: "{}",
    });
    assert.equal(storedScan.status, 200);
    const storedJson = (await storedScan.json()) as {
      pulls: SilverPullRecord[];
      pullsTotal: number;
      message?: string;
    };
    assert.equal(storedJson.pullsTotal, 1);
    assert.equal(storedJson.pulls[0]!.itemName, "灰姑娘");
    assert.match(storedJson.message ?? "", /已存档的 1 条记录/);
  });
});
