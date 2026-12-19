import assert from "node:assert/strict";
import fs from "node:fs";
import http from "node:http";
import net from "node:net";
import os from "node:os";
import path from "node:path";
import { afterEach, describe, it } from "node:test";
import { createRelayServer, type RelayServerInstance } from "../src/app.js";
import { AcpClient, buildSanitizedChildEnv } from "../src/acp/client.js";
import {
  isLoopbackAddress,
  redactSensitiveUrl,
  signScopedToken,
  verifyScopedToken,
  verifyToken,
} from "../src/auth.js";
import {
  isLoopbackHost,
  loadAgentProfiles,
  loadConfig,
  parseAcpPermissionPolicy,
  parsePort,
  type AppConfig,
} from "../src/config.js";
import { sendBarkNotification, validateBarkUrl } from "../src/utils/bark.js";
import { normalizeDiskPathForPlatform } from "../src/utils/uploads-cleanup.js";

function makeConfig(tmpDir: string, overrides?: Partial<AppConfig>): AppConfig {
  const dataDir = path.join(tmpDir, "data");
  const uploadsDir = path.join(dataDir, "uploads");
  const defaultCwd = path.join(tmpDir, "workspace");
  fs.mkdirSync(uploadsDir, { recursive: true });
  fs.mkdirSync(defaultCwd, { recursive: true });
  return {
    host: "127.0.0.1",
    port: 0,
    relayToken: "strong-test-token",
    dataDir,
    uploadsDir,
    dbPath: path.join(dataDir, "relay.db"),
    agentsConfigPath: path.join(tmpDir, "agents.json"),
    defaultCwd,
    homeDir: tmpDir,
    stUrl: "http://127.0.0.1:8000",
    stPublicUrl: "http://127.0.0.1:8000",
    tavernProfileDir: path.join(dataDir, "tp"),
    tavernAuthPath: path.join(dataDir, "ta.json"),
    tavernEnabled: false,
    stDataDir: null,
    ...overrides,
  };
}

function buildMultipartBody(
  boundary: string,
  filename: string,
  contentType: string,
  content: Buffer
): Uint8Array<ArrayBuffer> {
  const header = Buffer.from(
    `--${boundary}\r\n` +
      `Content-Disposition: form-data; name="file"; filename="${filename}"\r\n` +
      `Content-Type: ${contentType}\r\n\r\n`,
    "utf8"
  );
  const footer = Buffer.from(`\r\n--${boundary}--\r\n`, "utf8");
  const out = new Uint8Array(new ArrayBuffer(header.byteLength + content.byteLength + footer.byteLength));
  out.set(header, 0);
  out.set(content, header.byteLength);
  out.set(footer, header.byteLength + content.byteLength);
  return out;
}

describe("Auth, Config, Uploads, Bark SSRF, WS Heartbeat & Graceful Shutdown", () => {
  let tmpDir: string | null = null;
  let server: RelayServerInstance | null = null;
  let mockHttpServer: http.Server | null = null;

  afterEach(async () => {
    await server?.close();
    server = null;
    if (mockHttpServer) {
      await new Promise<void>((resolve) => mockHttpServer!.close(() => resolve()));
      mockHttpServer = null;
    }
    if (tmpDir) {
      fs.rmSync(tmpDir, { recursive: true, force: true, maxRetries: 6, retryDelay: 80 });
      tmpDir = null;
    }
  });

  it("enforces Fail-Closed verifyToken, scoped HMAC tokens, loopback checks, and URL redaction", () => {
    // Fail-closed: empty expected token NEVER passes
    assert.equal(verifyToken("", ""), false);
    assert.equal(verifyToken("anything", ""), false);
    assert.equal(verifyToken(undefined, "secret"), false);
    assert.equal(verifyToken("wrong", "secret"), false);
    assert.equal(verifyToken("secret", "secret"), true);

    // Scoped HMAC tokens
    const secret = "super-secret-signing-key";
    const now = 1_700_000_000_000;
    const tok = signScopedToken(secret, "swarm:s1:worker-a", 60, now);
    assert.equal(verifyScopedToken(secret, tok, "swarm:s1:worker-a", now + 30_000), true);
    assert.equal(verifyScopedToken(secret, tok, "swarm:s1:coordinator", now + 30_000), false);
    assert.equal(verifyScopedToken(secret, tok, "swarm:s2:worker-a", now + 30_000), false);
    assert.equal(verifyScopedToken("other-secret", tok, "swarm:s1:worker-a", now + 30_000), false);
    assert.equal(verifyScopedToken(secret, tok, "swarm:s1:worker-a", now + 61_000), false);
    assert.equal(verifyScopedToken(secret, `${tok}tamper`, "swarm:s1:worker-a", now + 1000), false);

    // Strict loopback validation
    assert.equal(isLoopbackAddress("127.0.0.1"), true);
    assert.equal(isLoopbackAddress("127.0.0.42"), true);
    assert.equal(isLoopbackAddress("::1"), true);
    assert.equal(isLoopbackAddress("::ffff:127.0.0.1"), true);
    assert.equal(isLoopbackAddress("192.168.1.5"), false);
    assert.equal(isLoopbackAddress("10.0.0.1"), false);
    assert.equal(isLoopbackAddress("203.0.113.10"), false);
    assert.equal(isLoopbackAddress(undefined), false);

    assert.equal(isLoopbackHost("localhost"), true);
    assert.equal(isLoopbackHost("127.0.0.1"), true);
    assert.equal(isLoopbackHost("0.0.0.0"), false);

    // URL query redaction
    assert.equal(
      redactSensitiveUrl("/api/tg/stream/1/2?token=secret123&start=10&sig=abc.def"),
      "/api/tg/stream/1/2?token=[REDACTED]&start=10&sig=[REDACTED]"
    );
    assert.equal(redactSensitiveUrl("/healthz"), "/healthz");

    // Windows case-insensitive path normalization
    assert.equal(
      normalizeDiskPathForPlatform("C:\\Relay\\Uploads\\File.PNG", "win32"),
      normalizeDiskPathForPlatform("c:\\relay\\uploads\\file.png", "win32")
    );
  });

  it("validates loadConfig fail-closed defaults, PORT range, and loadAgentProfiles schema", () => {
    tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "relay-config-test-"));
    const savedEnv = { ...process.env };
    try {
      process.env.DATA_DIR = path.join(tmpDir, "data");
      process.env.DEFAULT_CWD = path.join(tmpDir, "cwd");
      process.env.AGENTS_CONFIG = path.join(tmpDir, "agents.json");
      delete process.env.RELAY_TOKEN;
      delete process.env.RELAY_ALLOW_UNAUTHENTICATED;
      delete process.env.ST_PUBLIC_URL;
      delete process.env.RELAY_ACP_PERMISSION_POLICY;
      process.env.HOST = "127.0.0.1";
      process.env.PORT = "18660";

      // Fail-closed by default when RELAY_TOKEN is absent
      assert.throws(() => loadConfig(), /RELAY_TOKEN must be configured/);

      // Reject RELAY_ALLOW_UNAUTHENTICATED=1 on non-loopback HOST
      process.env.RELAY_ALLOW_UNAUTHENTICATED = "1";
      process.env.HOST = "0.0.0.0";
      assert.throws(() => loadConfig(), /not permitted on non-loopback HOST/);

      // Allow RELAY_ALLOW_UNAUTHENTICATED=1 on loopback HOST and verify no personal makima.sbs default
      process.env.HOST = "127.0.0.1";
      delete process.env.TG_DOWNLOAD_POOL_SIZE;
      delete process.env.TG_STORYBOARD_CACHE_MAX_GB;
      delete process.env.TG_BACKGROUND_FILL_MAX_GB;
      delete process.env.TG_BACKGROUND_FILL_ENABLED;
      const cfg = loadConfig();
      assert.equal(cfg.allowUnauthenticated, true);
      assert.equal(cfg.acpPermissionPolicy, "auto_always");
      assert.equal(cfg.stPublicUrl.includes("makima.sbs"), false);
      assert.equal(cfg.tgDownloadPoolSize, 12);
      assert.equal(cfg.tgStoryboardCacheMaxBytes, 2 * 1024 * 1024 * 1024);
      assert.equal(cfg.tgBackgroundFillMaxBytes, 2 * 1024 * 1024 * 1024);
      assert.equal(cfg.tgBackgroundFillEnabled, true);

      // ACP permission policy remains configurable via RELAY_ACP_PERMISSION_POLICY
      process.env.RELAY_ACP_PERMISSION_POLICY = "auto_once";
      assert.equal(loadConfig().acpPermissionPolicy, "auto_once");
      process.env.RELAY_ACP_PERMISSION_POLICY = "reject";
      assert.equal(loadConfig().acpPermissionPolicy, "reject");
      process.env.RELAY_ACP_PERMISSION_POLICY = "auto_always";
      assert.equal(loadConfig().acpPermissionPolicy, "auto_always");
      delete process.env.RELAY_ACP_PERMISSION_POLICY;
      assert.equal(parseAcpPermissionPolicy(undefined), "auto_always");
      assert.equal(parseAcpPermissionPolicy(""), "auto_always");
      assert.equal(parseAcpPermissionPolicy("unknown"), "auto_always");
      assert.equal(parseAcpPermissionPolicy("AUTO_ONCE"), "auto_once");
      assert.equal(parseAcpPermissionPolicy("REJECT"), "reject");

      // PORT validation
      assert.equal(parsePort("0"), 0);
      assert.equal(parsePort("18660"), 18660);
      assert.throws(() => parsePort("abc"), /Invalid PORT/);
      assert.throws(() => parsePort("70000"), /Invalid PORT/);
      assert.throws(() => parsePort("-1"), /Invalid PORT/);

      // Agent profiles validation
      const badAgentsPath = path.join(tmpDir, "bad-agents.json");
      fs.writeFileSync(badAgentsPath, JSON.stringify([{ id: "a", name: "A", command: "node" }]));
      assert.throws(() => loadAgentProfiles(badAgentsPath), /args must be an array/);

      const dupAgentsPath = path.join(tmpDir, "dup-agents.json");
      fs.writeFileSync(
        dupAgentsPath,
        JSON.stringify([
          { id: "a", name: "A1", command: "node", args: [] },
          { id: "a", name: "A2", command: "node", args: [] },
        ])
      );
      assert.throws(() => loadAgentProfiles(dupAgentsPath), /duplicate agent id/);
    } finally {
      for (const k of Object.keys(process.env)) {
        if (!(k in savedEnv)) delete process.env[k];
      }
      Object.assign(process.env, savedEnv);
    }
  });

  it("rejects empty relayToken by default at runtime and supports scoped upload ?sig= tickets", async () => {
    tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "relay-auth-runtime-"));

    // 1. Server with empty relayToken and allowUnauthenticated=false MUST reject with 401
    server = await createRelayServer(makeConfig(tmpDir, { relayToken: "" }), []);
    const resUnauth = await server.app.inject({ method: "GET", url: "/api/sessions" });
    assert.equal(resUnauth.statusCode, 401);
    const resHealth = await server.app.inject({ method: "GET", url: "/healthz" });
    assert.equal(resHealth.statusCode, 200);
    await server.close();
    server = null;

    // 2. Server with token enforces 401 without token and accepts scoped ?sig= on /api/uploads/:id
    const cfg = makeConfig(tmpDir, { relayToken: "main-secret" });
    server = await createRelayServer(cfg, []);
    const filePath = path.join(cfg.uploadsDir, "u1-pic.png");
    fs.writeFileSync(filePath, Buffer.from("pngbytes"));
    server.db.createUpload({
      id: "u1",
      filename: "pic.png",
      mimeType: "image/png",
      sizeBytes: 8,
      diskPath: filePath,
      createdAt: Date.now(),
    });

    const denied = await server.app.inject({ method: "GET", url: "/api/uploads/u1" });
    assert.equal(denied.statusCode, 401);

    const wrongScopeSig = server.signScopedToken("upload:u2", 60);
    const wrongScopeRes = await server.app.inject({
      method: "GET",
      url: `/api/uploads/u1?sig=${encodeURIComponent(wrongScopeSig)}`,
    });
    assert.equal(wrongScopeRes.statusCode, 401);

    const validSig = server.signScopedToken("upload:u1", 60);
    const allowedRes = await server.app.inject({
      method: "GET",
      url: `/api/uploads/u1?sig=${encodeURIComponent(validSig)}`,
    });
    assert.equal(allowedRes.statusCode, 200);
    assert.equal(allowedRes.headers["x-content-type-options"], "nosniff");
    assert.equal(allowedRes.headers["content-security-policy"], "default-src 'none'; sandbox");
  });

  it("returns 413 and deletes partial file on >25MB upload truncation and forces attachment for HTML/SVG", async () => {
    tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "relay-uploads-sec-"));
    const cfg = makeConfig(tmpDir);
    server = await createRelayServer(cfg, []);
    const { baseUrl } = await server.listen();

    const authHeaders = { Authorization: `Bearer ${cfg.relayToken}` };

    // 1. HTML upload -> isImage=false, download forces attachment + application/octet-stream + nosniff + sandbox CSP
    const b1 = "----RelayTestHtmlBoundary";
    const htmlBody = buildMultipartBody(
      b1,
      "xss.html",
      "text/html",
      Buffer.from("<script>alert(1)</script>")
    );
    const htmlUp = await fetch(`${baseUrl}/api/uploads`, {
      method: "POST",
      headers: { ...authHeaders, "Content-Type": `multipart/form-data; boundary=${b1}` },
      body: htmlBody,
    });
    assert.equal(htmlUp.status, 201);
    const htmlMeta = (await htmlUp.json()) as { id: string; isImage: boolean };
    assert.equal(htmlMeta.isImage, false);

    const htmlDown = await fetch(`${baseUrl}/api/uploads/${htmlMeta.id}`, { headers: authHeaders });
    assert.equal(htmlDown.status, 200);
    assert.equal(htmlDown.headers.get("x-content-type-options"), "nosniff");
    assert.equal(htmlDown.headers.get("content-security-policy"), "default-src 'none'; sandbox");
    assert.equal(htmlDown.headers.get("content-type"), "application/octet-stream");
    assert.match(htmlDown.headers.get("content-disposition") ?? "", /^attachment;/);

    // 2. SVG upload -> isImage=false and attachment download
    const b2 = "----RelayTestSvgBoundary";
    const svgBody = buildMultipartBody(
      b2,
      "icon.svg",
      "image/svg+xml",
      Buffer.from("<svg onload=alert(1)></svg>")
    );
    const svgUp = await fetch(`${baseUrl}/api/uploads`, {
      method: "POST",
      headers: { ...authHeaders, "Content-Type": `multipart/form-data; boundary=${b2}` },
      body: svgBody,
    });
    assert.equal(svgUp.status, 201);
    const svgMeta = (await svgUp.json()) as { id: string; isImage: boolean };
    assert.equal(svgMeta.isImage, false);

    const svgDown = await fetch(`${baseUrl}/api/uploads/${svgMeta.id}`, { headers: authHeaders });
    assert.equal(svgDown.headers.get("content-type"), "application/octet-stream");
    assert.match(svgDown.headers.get("content-disposition") ?? "", /^attachment;/);

    // 3. Oversized (>25MB) upload -> MUST return 413 (not silent truncation 201) and leave zero partial file
    const b3 = "----RelayTestBigBoundary";
    const oversized = Buffer.alloc(25 * 1024 * 1024 + 4096, 0x61);
    const bigBody = buildMultipartBody(b3, "huge.bin", "application/octet-stream", oversized);
    const filesBefore = fs.readdirSync(cfg.uploadsDir).length;
    const rowsBefore = server.db.listUploads().length;

    const bigUp = await fetch(`${baseUrl}/api/uploads`, {
      method: "POST",
      headers: { ...authHeaders, "Content-Type": `multipart/form-data; boundary=${b3}` },
      body: bigBody,
    });
    assert.equal(bigUp.status, 413);
    assert.equal(fs.readdirSync(cfg.uploadsDir).length, filesBefore);
    assert.equal(server.db.listUploads().length, rowsBefore);
  });

  it("validates Bark http/https URLs without blocking self-hosted LAN Bark and surfaces real testBark failures", async () => {
    tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "relay-bark-sec-"));

    // Basic URL format & protocol validation (both http and https allowed for self-hosted personal use)
    assert.equal(validateBarkUrl(""), "");
    assert.equal(validateBarkUrl("https://api.day.app/abc/"), "https://api.day.app/abc");
    assert.equal(validateBarkUrl("http://192.168.1.10:8080/key/"), "http://192.168.1.10:8080/key");
    assert.throws(() => validateBarkUrl("file:///etc/passwd"), /must use http:\/\/ or https:\/\//);
    assert.throws(() => validateBarkUrl("ftp://example.com/key"), /must use http:\/\/ or https:\/\//);
    assert.throws(() => validateBarkUrl("not-a-valid-url"), /Invalid Bark URL format/);

    // Local mock Bark server that fails with 500 first, then succeeds with 200
    let respondStatus = 500;
    mockHttpServer = http.createServer((_req, res) => {
      res.writeHead(respondStatus, { "Content-Type": "text/plain" });
      res.end(respondStatus === 200 ? "ok" : "upstream error");
    });
    await new Promise<void>((resolve) => mockHttpServer!.listen(0, "127.0.0.1", () => resolve()));
    const addr = mockHttpServer.address();
    assert.ok(addr && typeof addr === "object");
    const localBarkUrl = `http://127.0.0.1:${addr.port}/mykey`;
    assert.equal(validateBarkUrl(localBarkUrl), localBarkUrl);

    // Works out of the box without requiring RELAY_ALLOW_PRIVATE_BARK, surfacing real 502/200 test results
    server = await createRelayServer(makeConfig(tmpDir), []);
    const failRes = await server.app.inject({
      method: "PUT",
      url: "/api/settings",
      headers: { Authorization: "Bearer strong-test-token" },
      payload: { barkUrl: localBarkUrl, testBark: true },
    });
    assert.equal(failRes.statusCode, 502);
    assert.equal((failRes.json() as { testOk?: boolean }).testOk, false);

    respondStatus = 200;
    const okRes = await server.app.inject({
      method: "PUT",
      url: "/api/settings",
      headers: { Authorization: "Bearer strong-test-token" },
      payload: { barkUrl: localBarkUrl, testBark: true },
    });
    assert.equal(okRes.statusCode, 200);
    assert.equal((okRes.json() as { testOk?: boolean }).testOk, true);

    const invalidProtoRes = await sendBarkNotification("file:///etc/passwd", "t", "b");
    assert.equal(invalidProtoRes.ok, false);
  });

  it("strips RELAY_TOKEN from child process env, validates core route types with 400, and closes without deadlock during active swarm_wait", async () => {
    tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "relay-hardening-reg-"));

    // 1. Child env sanitization strips RELAY_TOKEN from both helper and live AcpClient child process
    const prevToken = process.env.RELAY_TOKEN;
    const prevMarker = process.env.RELAY_TEST_KEEP_ENV;
    process.env.RELAY_TOKEN = "super-secret-master-token";
    process.env.RELAY_TEST_KEEP_ENV = "keep-me";
    const envScript = path.join(tmpDir, "env-check.cjs");
    fs.writeFileSync(
      envScript,
      `
      const readline = require("node:readline");
      const rl = readline.createInterface({ input: process.stdin, crlfDelay: Infinity });
      rl.on("line", (line) => {
        if (!line.trim()) return;
        const msg = JSON.parse(line);
        if (msg.method === "initialize") {
          process.stdout.write(JSON.stringify({
            jsonrpc: "2.0",
            id: msg.id,
            result: {
              protocolVersion: 1,
              hasRelayToken: Object.prototype.hasOwnProperty.call(process.env, "RELAY_TOKEN"),
              relayTokenVal: process.env.RELAY_TOKEN ?? null,
              keptMarker: process.env.RELAY_TEST_KEEP_ENV ?? null,
            }
          }) + "\\n");
        }
      });
      `,
      "utf8"
    );

    const sanitized = buildSanitizedChildEnv();
    assert.equal(sanitized.RELAY_TOKEN, undefined);
    assert.equal(sanitized.RELAY_TEST_KEEP_ENV, "keep-me");

    const client = new AcpClient(process.execPath, [envScript]);
    try {
      client.start(tmpDir);
      const initRes = (await client.initialize()) as {
        hasRelayToken?: boolean;
        relayTokenVal?: string | null;
        keptMarker?: string | null;
      };
      assert.equal(initRes.hasRelayToken, false);
      assert.equal(initRes.relayTokenVal, null);
      assert.equal(initRes.keptMarker, "keep-me");
    } finally {
      await client.dispose();
      if (prevToken === undefined) delete process.env.RELAY_TOKEN;
      else process.env.RELAY_TOKEN = prevToken;
      if (prevMarker === undefined) delete process.env.RELAY_TEST_KEEP_ENV;
      else process.env.RELAY_TEST_KEEP_ENV = prevMarker;
    }

    // 2. Core REST routes return 400 (never 500) on malformed field types
    const cfg = makeConfig(tmpDir);
    server = await createRelayServer(cfg, [], { closeTimeoutMs: 1500 });
    const { baseUrl } = await server.listen();
    const authHeaders = { Authorization: `Bearer ${cfg.relayToken}` };

    const invalidRequests: Array<{ method: "POST" | "PATCH" | "PUT"; url: string; payload: unknown }> = [
      { method: "POST", url: "/api/sessions", payload: { agentId: 123 } },
      { method: "POST", url: "/api/sessions", payload: { agentId: "agy", cwd: 123 } },
      { method: "POST", url: "/api/sessions", payload: { agentId: "agy", title: 123 } },
      { method: "PATCH", url: "/api/sessions/s1", payload: { title: 123 } },
      { method: "PATCH", url: "/api/sessions/s1", payload: { pinned: "true" } },
      { method: "POST", url: "/api/sessions/s1/config", payload: { kind: "model", value: 123 } },
      { method: "POST", url: "/api/sessions/s1/config", payload: { kind: "config", configId: 123, value: "x" } },
      { method: "POST", url: "/api/sessions/s1/prompt", payload: { text: 123 } },
      { method: "POST", url: "/api/sessions/s1/prompt", payload: { text: "hi", attachmentIds: [{}] } },
      { method: "POST", url: "/api/swarms", payload: { title: 123 } },
      { method: "PATCH", url: "/api/swarms/sw1", payload: { title: 123 } },
      { method: "POST", url: "/api/swarms/sw1/workers", payload: { name: 123, brief: "work" } },
      { method: "POST", url: "/api/swarms/sw1/board", payload: { text: 123 } },
      { method: "POST", url: "/api/swarms/sw1/workers/w1/kill", payload: { removeWorktree: "yes" } },
      { method: "PUT", url: "/api/settings", payload: { barkUrl: 123 } },
      { method: "PUT", url: "/api/settings", payload: { barkUrl: "", testBark: "yes" } },
    ];
    const srv = server;
    for (const testReq of invalidRequests) {
      const injectRes = await srv.app.inject({
        method: testReq.method,
        url: testReq.url,
        headers: authHeaders,
        payload: testReq.payload as Record<string, unknown>,
      });
      assert.equal(
        injectRes.statusCode,
        400,
        `Expected 400 for ${testReq.method} ${testReq.url} ${JSON.stringify(testReq.payload)}, got ${injectRes.statusCode}: ${injectRes.body}`
      );
    }

    // 3. Graceful shutdown does NOT deadlock when an MCP swarm_wait long-poll is active
    const now = Date.now();
    server.db.createSession({
      id: "coord-sd-1",
      agentId: "agy",
      acpSessionId: null,
      title: "Shutdown Swarm",
      cwd: cfg.defaultCwd,
      currentModelId: null,
      currentModeId: null,
      availableModels: [],
      availableModes: [],
      configOptions: [],
      availableCommands: [],
      swarmId: "swarm-sd-1",
      swarmRole: "coordinator",
      swarmMemberName: "coordinator",
      now,
    });
    server.db.createSwarm({
      id: "swarm-sd-1",
      title: "Shutdown Swarm",
      cwd: cfg.defaultCwd,
      coordinatorSessionId: "coord-sd-1",
      coordinatorAgentId: "agy",
      defaultWorkerAgentId: "codebuddy",
      defaultWorkerModelId: null,
      now,
    });
    server.db.addSwarmMember({
      swarmId: "swarm-sd-1",
      name: "coordinator",
      role: "coordinator",
      sessionId: "coord-sd-1",
      agentId: "agy",
      modelId: null,
      now,
    });
    const scopedTok = server.swarmManager.issueMemberToken("swarm-sd-1", "coordinator");
    const waitPromise = fetch(`${baseUrl}/internal/mcp/swarms/swarm-sd-1/members/coordinator`, {
      method: "POST",
      headers: {
        "Content-Type": "application/json",
        "x-relay-internal-token": scopedTok,
      },
      body: JSON.stringify({
        jsonrpc: "2.0",
        id: 1,
        method: "tools/call",
        params: { name: "swarm_wait", arguments: { since: 0, timeoutSeconds: 60 } },
      }),
    }).then(async (r) => ({ status: r.status, text: await r.text() }));

    // Wait until swarm_wait waiter is registered
    const startWait = Date.now();
    while (!server.swarmManager.hasActiveWaiter("swarm-sd-1", "coordinator")) {
      if (Date.now() - startWait > 3000) {
        throw new Error("Timed out waiting for swarm_wait waiter registration");
      }
      await new Promise((r) => setTimeout(r, 20));
    }

    const closeStart = Date.now();
    await server.close();
    const closeElapsedMs = Date.now() - closeStart;
    server = null;

    assert.ok(closeElapsedMs < 2000, `Expected server.close() without deadlock, took ${closeElapsedMs}ms`);
    const waitRes = await waitPromise;
    assert.equal(waitRes.status, 200);
    const waitRpc = JSON.parse(waitRes.text) as {
      result?: { content?: Array<{ text?: string }> };
    };
    const waitPayload = JSON.parse(waitRpc.result?.content?.[0]?.text || "{}") as {
      reason?: string;
    };
    assert.equal(waitPayload.reason, "closed");
  });

  it("terminates dead WS connections via server heartbeat and closes idempotently", async () => {
    tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "relay-ws-hb-"));
    const cfg = makeConfig(tmpDir);
    server = await createRelayServer(cfg, [], { wsHeartbeatIntervalMs: 80 });
    const { port } = await server.listen();

    // Open a raw TCP WS client that drains frames (so FIN/RST delivers "close") but NEVER replies to Ping frames
    const closedByServer = await new Promise<boolean>((resolve, reject) => {
      const sock = net.connect(port, "127.0.0.1", () => {
        const key = Buffer.from("1234567890123456").toString("base64");
        sock.write(
          [
            `GET /ws?token=${cfg.relayToken} HTTP/1.1`,
            `Host: 127.0.0.1:${port}`,
            "Upgrade: websocket",
            "Connection: Upgrade",
            `Sec-WebSocket-Key: ${key}`,
            "Sec-WebSocket-Version: 13",
            "",
            "",
          ].join("\r\n")
        );
      });
      sock.resume();
      const timer = setTimeout(() => {
        sock.destroy();
        reject(new Error("Expected server heartbeat to terminate unresponsive WS socket"));
      }, 2000);
      sock.on("close", () => {
        clearTimeout(timer);
        resolve(true);
      });
      sock.on("error", () => {
        clearTimeout(timer);
        resolve(true);
      });
    });

    assert.equal(closedByServer, true);

    // Idempotent concurrent close() must not throw
    await Promise.all([server.close(), server.close()]);
    server = null;
  });
});
