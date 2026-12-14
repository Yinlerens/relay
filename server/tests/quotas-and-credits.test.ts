import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { afterEach, describe, it } from "node:test";
import Fastify from "fastify";
import { accumulateUsageFromMeta, mergeUsageStats } from "../src/acp/manager.js";
import type { UsageStats } from "../src/acp/types.js";
import type { AppConfig } from "../src/config.js";
import { RelayDatabase } from "../src/db.js";
import {
  parseJsonFromStdout,
  registerQuotaRoutes,
  resolveAgyBinary,
  scanCodeBuddyQuotas,
  type AntigravityQuotaInfo,
  type CachedJsonlFileSummary,
} from "../src/routes/quotas.js";

describe("CodeBuddy credit tracking, async quota scanning & DB aggregation", () => {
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

  it("accumulates CodeBuddy _meta.usage with deduplication and rounding", () => {
    const seen = new Set<string>();
    let usage: UsageStats | null = null;

    usage = accumulateUsageFromMeta(usage, seen, {
      "codebuddy.ai/messageId": "msg-1",
      usage: {
        prompt_tokens: 1000,
        completion_tokens: 120,
        cache_read_input_tokens: 400,
        completion_thinking_tokens: 30,
        total_tokens: 1120,
        credit: 0.1234,
        original_credit: 0.5,
      },
    });

    usage = accumulateUsageFromMeta(usage, seen, {
      "codebuddy.ai/messageId": "msg-1",
      usage: {
        prompt_tokens: 1000,
        completion_tokens: 120,
        total_tokens: 1120,
        credit: 0.1234,
        original_credit: 0.5,
      },
    });

    usage = accumulateUsageFromMeta(usage, seen, {
      "codebuddy.ai/requestId": "req-2",
      usage: {
        prompt_tokens: 500,
        completion_tokens: 80,
        cache_read_input_tokens: 100,
        completion_thinking_tokens: 10,
        total_tokens: 580,
        credit: 0.2,
        original_credit: 0.2,
      },
    });

    assert.deepEqual(usage, {
      inputTokens: 1500,
      outputTokens: 200,
      cachedReadTokens: 500,
      thoughtTokens: 40,
      totalTokens: 1700,
      credits: 0.3234,
      originalCredits: 0.7,
    });

    assert.deepEqual(mergeUsageStats(null, usage), usage);

    const merged = mergeUsageStats(
      { inputTokens: 2000, outputTokens: 300, totalTokens: 2300 },
      usage
    );
    assert.deepEqual(merged, {
      inputTokens: 2000,
      outputTokens: 300,
      cachedReadTokens: 500,
      thoughtTokens: 40,
      totalTokens: 2300,
      credits: 0.3234,
      originalCredits: 0.7,
    });
  });

  it("computes totalCredits across assistant messages in listSessions and getSession", () => {
    tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "relay-db-credits-"));
    db = new RelayDatabase(path.join(tmpDir, "relay.db"));

    const now = Date.now();
    db.createSession({
      id: "sess-1",
      agentId: "codebuddy",
      acpSessionId: "acp-1",
      title: "Credits test",
      cwd: tmpDir,
      currentModelId: "m1",
      currentModeId: "bypassPermissions",
      availableModels: [],
      availableModes: [],
      configOptions: [],
      availableCommands: [],
      now,
    });

    db.createSession({
      id: "sess-empty",
      agentId: "agy",
      acpSessionId: "acp-2",
      title: "Empty session",
      cwd: tmpDir,
      currentModelId: null,
      currentModeId: null,
      availableModels: [],
      availableModes: [],
      configOptions: [],
      availableCommands: [],
      now: now - 1000,
    });

    // User message (must be ignored even if usage exists)
    db.createMessage({
      id: "u1",
      sessionId: "sess-1",
      role: "user",
      content: "hi",
      thinking: "",
      attachments: [],
      toolCalls: [],
      usage: { credits: 99 },
      status: "completed",
      createdAt: now + 1,
    });

    db.createMessage({
      id: "a1",
      sessionId: "sess-1",
      role: "assistant",
      content: "r1",
      thinking: "",
      attachments: [],
      toolCalls: [],
      usage: { inputTokens: 100, outputTokens: 20, credits: 0.1456, originalCredits: 0.44 },
      status: "completed",
      createdAt: now + 2,
    });

    db.createMessage({
      id: "a2",
      sessionId: "sess-1",
      role: "assistant",
      content: "r2",
      thinking: "",
      attachments: [],
      toolCalls: [],
      usage: { inputTokens: 200, outputTokens: 30, credits: 0.2544, originalCredits: 0.2544 },
      status: "completed",
      createdAt: now + 3,
    });

    const single = db.getSession("sess-1");
    assert.ok(single);
    assert.equal(single.totalCredits, 0.4);

    // Updating assistant message usage recomputes sessions.total_credits accurately
    db.updateMessage("a2", {
      usage: { inputTokens: 200, outputTokens: 30, credits: 0.3544, originalCredits: 0.3544 },
    });
    assert.equal(db.getSession("sess-1")?.totalCredits, 0.5);

    const list = db.listSessions();
    assert.equal(list.length, 2);
    assert.equal(list.find((s) => s.id === "sess-1")?.totalCredits, 0.5);
    assert.equal(list.find((s) => s.id === "sess-empty")?.totalCredits, 0);
  });

  it("streams CodeBuddy JSONL logs asynchronously with configurable timezone, file cache, and Windows binary resolution", async () => {
    tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "relay-quota-scan-"));
    const projDir = path.join(tmpDir, "home-ubuntu");
    fs.mkdirSync(projDir, { recursive: true });

    // Fixed reference time: 2026-11-25 11:00:00 +08:00 (2026-11-25T03:00:00Z)
    const nowMs = Date.parse("2026-11-25T03:00:00Z");
    const todayTs = Date.parse("2026-11-24T16:05:00Z"); // 2026-11-25 00:05 +08:00 (today in UTC+8)
    const yesterdayMonthTs = Date.parse("2026-11-24T15:55:00Z"); // 2026-11-24 23:55 +08:00 (this month, not today in UTC+8)
    const prevMonthTs = Date.parse("2026-10-31T15:50:00Z"); // 2026-10-31 23:50 +08:00 (last month in UTC+8)

    const lines = [
      JSON.stringify({
        timestamp: todayTs,
        providerData: {
          requestModelId: "hy4flash-free",
          rawUsage: {
            total_tokens: 1000,
            credit: 0,
            original_credit: 0.44,
            quota: { model: "hy4-flash", percent: 5, reset_at: "1795618937" },
          },
        },
      }),
      JSON.stringify({
        timestamp: yesterdayMonthTs,
        providerData: {
          requestModelId: "deepseek-v4.1-flash",
          rawUsage: {
            total_tokens: 2000,
            credit: 1.5,
            original_credit: 1.5,
            quota: { model: "hy4-flash", percent: 0, reset_at: "1795500000" },
          },
        },
      }),
      JSON.stringify({
        timestamp: prevMonthTs,
        providerData: {
          requestModelId: "deepseek-v4.1-flash",
          rawUsage: {
            total_tokens: 3000,
            credit: 2.0,
            original_credit: 2.0,
          },
        },
      }),
      "not-valid-json",
    ];
    const jsonlPath = path.join(projDir, "session.jsonl");
    fs.writeFileSync(jsonlPath, lines.join("\n"), "utf8");

    const fileCache = new Map<string, CachedJsonlFileSummary>();
    const res = await scanCodeBuddyQuotas(tmpDir, nowMs, {
      tzOffsetMinutes: 480,
      fileCache,
    });
    assert.equal(res.available, true);
    assert.equal(res.todayCredits, 0);
    assert.equal(res.monthCredits, 1.5);
    assert.equal(res.totalCredits, 3.5);
    assert.equal(res.totalSavedCredits, 0.44);
    assert.equal(res.byModel[0]!.modelId, "deepseek-v4.1-flash");
    assert.equal(res.byModel[0]!.credits, 3.5);
    assert.equal(res.byModel[0]!.calls, 2);
    assert.equal(res.byModel[0]!.totalTokens, 5000);
    assert.equal(res.byModel[1]!.modelId, "hy4flash-free");
    assert.equal(res.byModel[1]!.savedCredits, 0.44);
    assert.deepEqual(res.rateQuotas, [
      { model: "hy4-flash", percent: 5, resetAt: 1795618937000 },
    ]);
    assert.equal(fileCache.size, 1);

    // Same file cached, evaluated in UTC (tzOffsetMinutes=0) -> yesterdayMonthTs (Nov 24 15:55Z) is still not Nov 25 UTC,
    // while prevMonthTs (Oct 31 15:50Z) is Oct -> verify cache supports dynamic timezone boundaries cleanly
    const resUtc = await scanCodeBuddyQuotas(tmpDir, Date.parse("2026-11-24T20:00:00Z"), {
      tzOffsetMinutes: 0,
      fileCache,
    });
    assert.equal(resUtc.todayCredits, 1.5);

    // Windows executable resolution prefers agy.exe / agy.cmd
    const localBin = path.join(tmpDir, ".local", "bin");
    fs.mkdirSync(localBin, { recursive: true });
    const fakeCmd = path.join(localBin, "agy.cmd");
    fs.writeFileSync(fakeCmd, "@echo off\r\n", "utf8");
    assert.equal(resolveAgyBinary(tmpDir, "win32"), fakeCmd);

    const parsed = parseJsonFromStdout(
      '[warn] debug line\n{"status":"SUCCESS","command":{"data":{"remaining_credits":0}}}\n[info] bye\n'
    );
    assert.equal(parsed.status, "SUCCESS");
  });

  it("deduplicates concurrent /api/quotas calls, serves TTL cache, and handles errors gracefully", async () => {
    tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "relay-quota-route-"));
    const config: AppConfig = {
      host: "127.0.0.1",
      port: 0,
      relayToken: "tok",
      dataDir: tmpDir,
      uploadsDir: path.join(tmpDir, "uploads"),
      dbPath: path.join(tmpDir, "relay.db"),
      agentsConfigPath: path.join(tmpDir, "agents.json"),
      defaultCwd: tmpDir,
      homeDir: tmpDir,
      stUrl: "http://127.0.0.1:8000",
      stPublicUrl: "http://127.0.0.1:8000",
      tavernProfileDir: path.join(tmpDir, "tp"),
      tavernAuthPath: path.join(tmpDir, "ta.json"),
      tavernEnabled: false,
    };

    let fetchCount = 0;
    const mockFetchAgy = async (): Promise<AntigravityQuotaInfo> => {
      fetchCount += 1;
      await new Promise((r) => setTimeout(r, 60));
      if (fetchCount === 2) {
        return {
          available: false,
          error: "agy CLI unavailable",
          description: "",
          remainingCredits: 0,
          upgradeUri: null,
          groups: [],
        };
      }
      return {
        available: true,
        error: null,
        description: "Pro",
        remainingCredits: 42,
        upgradeUri: null,
        groups: [],
      };
    };

    const app = Fastify();
    registerQuotaRoutes(app, config, { fetchAntigravity: mockFetchAgy });
    try {
      // Concurrent cold requests share single-flight fetch
      const [r1, r2, r3] = await Promise.all([
        app.inject({ method: "GET", url: "/api/quotas" }),
        app.inject({ method: "GET", url: "/api/quotas" }),
        app.inject({ method: "GET", url: "/api/quotas" }),
      ]);
      assert.equal(r1.statusCode, 200);
      assert.equal(r2.statusCode, 200);
      assert.equal(r3.statusCode, 200);
      assert.equal(fetchCount, 1);
      assert.equal((r1.json() as { antigravity: { remainingCredits: number } }).antigravity.remainingCredits, 42);

      // Cached hit does not re-fetch
      const rCached = await app.inject({ method: "GET", url: "/api/quotas" });
      assert.equal(rCached.statusCode, 200);
      assert.equal(fetchCount, 1);

      // Explicit refresh=1 bypasses cache and surfaces degraded agy info cleanly
      const rRefresh = await app.inject({ method: "GET", url: "/api/quotas?refresh=1" });
      assert.equal(rRefresh.statusCode, 200);
      assert.equal(fetchCount, 2);
      const body = rRefresh.json() as {
        antigravity: { available: boolean; error: string | null };
        codebuddy: { available: boolean };
      };
      assert.equal(body.antigravity.available, false);
      assert.match(body.antigravity.error ?? "", /unavailable/);
      assert.equal(body.codebuddy.available, true);
    } finally {
      await app.close();
    }
  });
});
