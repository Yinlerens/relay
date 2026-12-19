import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { afterEach, describe, it } from "node:test";
import { createRelayServer, type RelayServerInstance } from "../src/app.js";
import {
  SessionManager,
  extractAcpImageBlocks,
  extractConfigOptions,
  extractEffectiveModels,
  extractMarkdownLocalImagePaths,
  extractToolImagePaths,
  type WsEventEnvelope,
} from "../src/acp/manager.js";
import type { AgentProfile, AppConfig } from "../src/config.js";
import { RelayDatabase } from "../src/db.js";
import { cleanupOrphanUploads } from "../src/utils/uploads-cleanup.js";

const mockSessionAgentScript = `
const fs = require("node:fs");
const readline = require("node:readline");

const rl = readline.createInterface({ input: process.stdin, crlfDelay: Infinity });
const scenario = process.env.MOCK_SCENARIO || "replay";
const traceFile = process.env.MOCK_TRACE_FILE || "";

function trace(entry) {
  if (!traceFile) return;
  fs.appendFileSync(traceFile, JSON.stringify(entry) + "\\n");
}

function send(obj) {
  process.stdout.write(JSON.stringify(obj) + "\\n");
}

rl.on("line", (line) => {
  if (!line.trim()) return;
  const msg = JSON.parse(line);
  trace({ method: msg.method, id: msg.id ?? null, modelId: msg.params?.modelId ?? null });

  if (msg.method === "initialize") {
    send({ jsonrpc: "2.0", id: msg.id, result: { protocolVersion: 1 } });
    return;
  }

  if (msg.method === "session/set_model") {
    send({
      jsonrpc: "2.0",
      id: msg.id,
      result: {
        configOptions:
          scenario === "codebuddy_model_quirk"
            ? [
                {
                  id: "model",
                  name: "Model",
                  type: "select",
                  currentValue: msg.params?.modelId || "hy4std",
                  options: [
                    { value: "hy4std", name: "Hy4" },
                    { value: "hy4flash-free", name: "Hy4 flash" },
                  ],
                },
              ]
            : [],
      },
    });
    return;
  }

  if (msg.method === "session/new") {
    if (scenario === "codebuddy_model_quirk") {
      send({
        jsonrpc: "2.0",
        id: msg.id,
        result: {
          sessionId: "cb-acp-sess",
          models: {
            currentModelId: "hy4std",
            availableModels: [
              { modelId: "hy4std", name: "Hy4", description: "x0.29 credits" },
              { modelId: "hy4flash-free", name: "Hy4 flash", description: "x0.00 credits" },
            ],
          },
          modes: { currentModeId: "bypassPermissions", availableModes: [{ id: "bypassPermissions", name: "Bypass" }] },
          configOptions: [
            {
              id: "model",
              name: "Model",
              type: "select",
              currentValue: "hy4std",
              options: [
                { value: "hy4std", name: "Hy4" },
                { value: "hy4flash-free", name: "Hy4 flash" },
              ],
            },
          ],
        },
      });
      return;
    }
    send({
      jsonrpc: "2.0",
      id: msg.id,
      result: {
        sessionId: "mock-sess-reload",
        models: { currentModelId: "m1", availableModels: [{ modelId: "m1", name: "Model 1" }] },
        modes: { currentModeId: "default", availableModes: [{ id: "default", name: "Default" }] },
        configOptions: [],
      },
    });
    return;
  }

  if (msg.method === "session/load") {
    const sid = msg.params?.sessionId || "mock-sess-reload";
    if (scenario === "codebuddy_model_quirk") {
      send({
        jsonrpc: "2.0",
        id: msg.id,
        result: {
          sessionId: sid,
          models: {
            currentModelId: "hy4std",
            availableModels: [
              { modelId: "hy4std", name: "Hy4", description: "x0.29 credits" },
              { modelId: "hy4flash-free", name: "Hy4 flash", description: "x0.00 credits" },
            ],
          },
          modes: { currentModeId: "bypassPermissions", availableModes: [{ id: "bypassPermissions", name: "Bypass" }] },
          configOptions: [
            {
              id: "model",
              name: "Model",
              type: "select",
              currentValue: "hy4std",
              options: [
                { value: "hy4std", name: "Hy4" },
                { value: "hy4flash-free", name: "Hy4 flash" },
              ],
            },
          ],
        },
      });
      return;
    }
    if (scenario === "cancel_during_load") {
      setTimeout(() => {
        send({
          jsonrpc: "2.0",
          method: "session/update",
          params: {
            sessionId: sid,
            update: {
              sessionUpdate: "agent_message_chunk",
              content: { type: "text", text: "replayed before cancel" },
            },
          },
        });
        send({
          jsonrpc: "2.0",
          id: msg.id,
          result: {
            sessionId: sid,
            models: { currentModelId: "m1", availableModels: [{ modelId: "m1", name: "Model 1" }] },
            modes: { currentModeId: "default", availableModes: [{ id: "default", name: "Default" }] },
            configOptions: [],
          },
        });
      }, 120);
      return;
    }

    // Replay history during session/load before resolving session/load
    send({
      jsonrpc: "2.0",
      method: "session/update",
      params: {
        sessionId: sid,
        update: { sessionUpdate: "agent_thought_chunk", content: { type: "text", text: "old thought" } },
      },
    });
    send({
      jsonrpc: "2.0",
      method: "session/update",
      params: {
        sessionId: sid,
        update: {
          sessionUpdate: "tool_call",
          toolCallId: "old-tool-1",
          name: "Bash",
          title: "old_tool",
          kind: "execute",
          status: "completed",
        },
      },
    });
    send({
      jsonrpc: "2.0",
      method: "session/update",
      params: {
        sessionId: sid,
        update: {
          sessionUpdate: "agent_message_chunk",
          content: { type: "text", text: "历史消息\`\`\`\\nTotal duration (API): 0s\\n\`\`\`" },
        },
      },
    });
    send({
      jsonrpc: "2.0",
      method: "session/update",
      params: {
        sessionId: sid,
        update: {
          sessionUpdate: "usage_update",
          used: 100,
          size: 1000,
          _meta: {
            "codebuddy.ai/requestId": "req-old-1",
            usage: { credit: 9.0, total_tokens: 500 },
          },
        },
      },
    });
    send({
      jsonrpc: "2.0",
      id: msg.id,
      result: {
        sessionId: sid,
        models: { currentModelId: "m1", availableModels: [{ modelId: "m1", name: "Model 1" }] },
        modes: { currentModeId: "default", availableModes: [{ id: "default", name: "Default" }] },
        configOptions: [],
      },
    });
    return;
  }

  if (msg.method === "session/prompt") {
    const sid = msg.params?.sessionId || "mock-sess-reload";
    if (scenario === "tool_spacing") {
      send({
        jsonrpc: "2.0",
        method: "session/update",
        params: {
          sessionId: sid,
          update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text: "先查一下。" } },
        },
      });
      send({
        jsonrpc: "2.0",
        method: "session/update",
        params: {
          sessionId: sid,
          update: {
            sessionUpdate: "tool_call",
            toolCallId: "tool-web-1",
            name: "WebSearch",
            title: "WebSearch",
            kind: "fetch",
            status: "completed",
          },
        },
      });
      send({
        jsonrpc: "2.0",
        method: "session/update",
        params: {
          sessionId: sid,
          update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text: "查到了。" } },
        },
      });
      send({ jsonrpc: "2.0", id: msg.id, result: { stopReason: "end_turn" } });
      return;
    }

    if (scenario === "tool_details") {
      send({
        jsonrpc: "2.0",
        method: "session/update",
        params: {
          sessionId: sid,
          update: {
            sessionUpdate: "tool_call",
            toolCallId: "tool-bash-1",
            name: "Bash",
            title: "Run tests",
            kind: "execute",
            status: "in_progress",
            rawInput: { command: "npm test", cwd: "/opt/relay" },
            locations: [{ path: "/opt/relay/package.json", line: 11 }],
          },
        },
      });
      send({
        jsonrpc: "2.0",
        method: "session/update",
        params: {
          sessionId: sid,
          update: {
            sessionUpdate: "tool_call_update",
            toolCallId: "tool-bash-1",
            status: "completed",
            rawOutput: "\\u001b[32m18 passing\\u001b[0m",
          },
        },
      });
      send({
        jsonrpc: "2.0",
        method: "session/update",
        params: {
          sessionId: sid,
          update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text: "Done." } },
        },
      });
      send({ jsonrpc: "2.0", id: msg.id, result: { stopReason: "end_turn" } });
      return;
    }

    send({
      jsonrpc: "2.0",
      method: "session/update",
      params: {
        sessionId: sid,
        update: { sessionUpdate: "agent_thought_chunk", content: { type: "text", text: "new thought" } },
      },
    });
    send({
      jsonrpc: "2.0",
      method: "session/update",
      params: {
        sessionId: sid,
        update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text: "这是新回复" } },
      },
    });
    send({
      jsonrpc: "2.0",
      method: "session/update",
      params: {
        sessionId: sid,
        update: {
          sessionUpdate: "usage_update",
          used: 150,
          size: 1000,
          _meta: {
            "codebuddy.ai/requestId": "req-new-1",
            usage: { credit: 1.5, total_tokens: 120 },
          },
        },
      },
    });
    send({ jsonrpc: "2.0", id: msg.id, result: { stopReason: "end_turn" } });
    return;
  }
});
`;

function makeTestConfig(tmpDir: string): AppConfig {
  const dataDir = path.join(tmpDir, "data");
  const uploadsDir = path.join(dataDir, "uploads");
  const defaultCwd = path.join(tmpDir, "workspace");
  fs.mkdirSync(uploadsDir, { recursive: true });
  fs.mkdirSync(defaultCwd, { recursive: true });
  return {
    host: "127.0.0.1",
    port: 0,
    relayToken: "test-token",
    dataDir,
    uploadsDir,
    dbPath: path.join(dataDir, "relay.db"),
    agentsConfigPath: path.join(tmpDir, "agents.json"),
    defaultCwd,
    homeDir: tmpDir,
    stUrl: "http://127.0.0.1:8000",
    stPublicUrl: "https://st.example.com",
    tavernProfileDir: path.join(dataDir, "tavern-profile"),
    tavernAuthPath: path.join(dataDir, "tavern-auth.json"),
    tavernEnabled: false,
    stDataDir: null,
  };
}

function waitForEvent(
  manager: SessionManager,
  sessionId: string,
  predicate: (ev: WsEventEnvelope) => boolean,
  timeoutMs = 5000
): Promise<WsEventEnvelope> {
  return new Promise((resolve, reject) => {
    const timer = setTimeout(() => {
      unsub();
      reject(new Error(`Timed out waiting for WS event on ${sessionId}`));
    }, timeoutMs);
    const unsub = manager.subscribe((ev) => {
      if (ev.sessionId === sessionId && predicate(ev)) {
        clearTimeout(timer);
        unsub();
        resolve(ev);
      }
    });
  });
}

describe("SessionManager ACP turn isolation & spacing", () => {
  let tmpDir: string | null = null;
  let manager: SessionManager | null = null;
  let db: RelayDatabase | null = null;

  afterEach(async () => {
    await manager?.disposeAll();
    manager = null;
    db?.close();
    db = null;
    if (tmpDir) {
      fs.rmSync(tmpDir, { recursive: true, force: true, maxRetries: 6, retryDelay: 80 });
      tmpDir = null;
    }
  });

  it("ignores session/load replay updates so old history never pollutes the new assistant turn", async () => {
    tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "relay-sm-replay-"));
    const scriptPath = path.join(tmpDir, "mock-agent.cjs");
    fs.writeFileSync(scriptPath, mockSessionAgentScript, "utf8");

    const config = makeTestConfig(tmpDir);
    db = new RelayDatabase(config.dbPath);
    const agent: AgentProfile = {
      id: "codebuddy",
      name: "CodeBuddy",
      subtitle: "Mock",
      icon: "terminal",
      accent: "#6C8CFF",
      command: process.execPath,
      args: [scriptPath],
      env: { MOCK_SCENARIO: "replay" },
    };
    manager = new SessionManager(config, db, [agent]);

    const session = await manager.createSession({ agentId: "codebuddy", cwd: config.defaultCwd });
    assert.equal(session.acpSessionId, "mock-sess-reload");

    await manager.disposeSessionWorker(session.id);

    const streamedDeltas: string[] = [];
    const unsub = manager.subscribe((ev) => {
      if (ev.sessionId === session.id && ev.type === "text_delta") {
        const delta = (ev.payload as { delta?: string })?.delta ?? "";
        streamedDeltas.push(delta);
      }
    });

    const completedPromise = waitForEvent(manager, session.id, (ev) => ev.type === "turn_completed");
    const { assistantMessage } = await manager.startPrompt(session.id, { text: "新问题" });
    await completedPromise;
    unsub();

    const stored = db.listMessages(session.id).find((m) => m.id === assistantMessage.id);
    assert.ok(stored, "stored assistant message should exist");
    assert.equal(stored.status, "completed");
    assert.equal(stored.content, "这是新回复");
    assert.equal(stored.thinking, "new thought");
    assert.equal(stored.toolCalls.length, 0);
    assert.equal(stored.usage?.credits, 1.5);
    assert.equal(streamedDeltas.join(""), "这是新回复");
  });

  it("inserts paragraph separator between text chunks separated by a tool call", async () => {
    tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "relay-sm-spacing-"));
    const scriptPath = path.join(tmpDir, "mock-agent.cjs");
    fs.writeFileSync(scriptPath, mockSessionAgentScript, "utf8");

    const config = makeTestConfig(tmpDir);
    db = new RelayDatabase(config.dbPath);
    const agent: AgentProfile = {
      id: "codebuddy",
      name: "CodeBuddy",
      subtitle: "Mock",
      icon: "terminal",
      accent: "#6C8CFF",
      command: process.execPath,
      args: [scriptPath],
      env: { MOCK_SCENARIO: "tool_spacing" },
    };
    manager = new SessionManager(config, db, [agent]);

    const session = await manager.createSession({ agentId: "codebuddy", cwd: config.defaultCwd });

    const streamedDeltas: string[] = [];
    const unsub = manager.subscribe((ev) => {
      if (ev.sessionId === session.id && ev.type === "text_delta") {
        const delta = (ev.payload as { delta?: string })?.delta ?? "";
        streamedDeltas.push(delta);
      }
    });

    const completedPromise = waitForEvent(manager, session.id, (ev) => ev.type === "turn_completed");
    const { assistantMessage } = await manager.startPrompt(session.id, { text: "查天气" });
    await completedPromise;
    unsub();

    const stored = db.listMessages(session.id).find((m) => m.id === assistantMessage.id);
    assert.ok(stored);
    assert.equal(stored.content, "先查一下。\n\n查到了。");
    assert.equal(streamedDeltas.join(""), "先查一下。\n\n查到了。");
  });

  it("cancels cleanly during ensureWorker/session/load without sending session/prompt", async () => {
    tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "relay-sm-cancel-"));
    const scriptPath = path.join(tmpDir, "mock-agent.cjs");
    const traceFile = path.join(tmpDir, "trace.jsonl");
    fs.writeFileSync(scriptPath, mockSessionAgentScript, "utf8");

    const config = makeTestConfig(tmpDir);
    db = new RelayDatabase(config.dbPath);
    const agent: AgentProfile = {
      id: "codebuddy",
      name: "CodeBuddy",
      subtitle: "Mock",
      icon: "terminal",
      accent: "#6C8CFF",
      command: process.execPath,
      args: [scriptPath],
      env: { MOCK_SCENARIO: "cancel_during_load", MOCK_TRACE_FILE: traceFile },
    };
    manager = new SessionManager(config, db, [agent]);

    const session = await manager.createSession({ agentId: "codebuddy", cwd: config.defaultCwd });
    await manager.disposeSessionWorker(session.id);

    const completedPromise = waitForEvent(manager, session.id, (ev) => ev.type === "turn_completed");
    const { assistantMessage } = await manager.startPrompt(session.id, { text: "取消我" });
    assert.equal(manager.cancelTurn(session.id), true);

    const doneEv = await completedPromise;
    assert.equal((doneEv.payload as { status?: string })?.status, "cancelled");

    const stored = db.listMessages(session.id).find((m) => m.id === assistantMessage.id);
    assert.ok(stored);
    assert.equal(stored.status, "cancelled");
    assert.equal(stored.content, "");

    const methods = fs
      .readFileSync(traceFile, "utf8")
      .trim()
      .split("\n")
      .filter(Boolean)
      .map((line) => (JSON.parse(line) as { method?: string }).method);
    assert.ok(methods.includes("session/load"), "session/load should have been called");
    assert.equal(methods.includes("session/prompt"), false, "session/prompt should NOT be sent");
  });

  it("captures and merges tool_call inputPreview, outputPreview and locations across updates", async () => {
    tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "relay-sm-tooldetails-"));
    const scriptPath = path.join(tmpDir, "mock-agent.cjs");
    fs.writeFileSync(scriptPath, mockSessionAgentScript, "utf8");

    const config = makeTestConfig(tmpDir);
    db = new RelayDatabase(config.dbPath);
    const agent: AgentProfile = {
      id: "codebuddy",
      name: "CodeBuddy",
      subtitle: "Mock",
      icon: "terminal",
      accent: "#6C8CFF",
      command: process.execPath,
      args: [scriptPath],
      env: { MOCK_SCENARIO: "tool_details" },
    };
    manager = new SessionManager(config, db, [agent]);

    const session = await manager.createSession({ agentId: "codebuddy", cwd: config.defaultCwd });
    const toolEvents: WsEventEnvelope[] = [];
    const unsub = manager.subscribe((ev) => {
      if (ev.sessionId === session.id && ev.type === "tool_activity") {
        toolEvents.push(ev);
      }
    });

    const completedPromise = waitForEvent(manager, session.id, (ev) => ev.type === "turn_completed");
    const { assistantMessage } = await manager.startPrompt(session.id, { text: "run tests" });
    await completedPromise;
    unsub();

    assert.equal(toolEvents.length, 2);
    const stored = db.listMessages(session.id).find((m) => m.id === assistantMessage.id);
    assert.ok(stored);
    assert.equal(stored.toolCalls.length, 1);
    const tool = stored.toolCalls[0];
    assert.equal(tool.status, "completed");
    assert.match(tool.inputPreview ?? "", /npm test/);
    assert.equal(tool.outputPreview, "18 passing");
    assert.deepEqual(tool.locations, ["/opt/relay/package.json:11"]);
  });
});

describe("Session pinning & upload cleanup", () => {
  let tmpDir: string | null = null;
  let server: RelayServerInstance | null = null;
  let db: RelayDatabase | null = null;

  afterEach(async () => {
    await server?.close();
    server = null;
    db?.close();
    db = null;
    if (tmpDir) {
      fs.rmSync(tmpDir, { recursive: true, force: true, maxRetries: 6, retryDelay: 80 });
      tmpDir = null;
    }
  });

  it("pins/unpins sessions via PATCH without altering updatedAt and orders pinned first", async () => {
    tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "relay-pin-"));
    const config = makeTestConfig(tmpDir);
    server = await createRelayServer(config, []);

    server.db.createSession({
      id: "sess-older",
      agentId: "agy",
      acpSessionId: null,
      title: "Older",
      cwd: config.defaultCwd,
      currentModelId: null,
      currentModeId: null,
      availableModels: [],
      availableModes: [],
      configOptions: [],
      availableCommands: [],
      now: 1000,
    });
    server.db.createSession({
      id: "sess-newer",
      agentId: "agy",
      acpSessionId: null,
      title: "Newer",
      cwd: config.defaultCwd,
      currentModelId: null,
      currentModeId: null,
      availableModels: [],
      availableModes: [],
      configOptions: [],
      availableCommands: [],
      now: 2000,
    });

    const patchRes = await server.app.inject({
      method: "PATCH",
      url: "/api/sessions/sess-older",
      headers: { Authorization: `Bearer ${config.relayToken}` },
      payload: { pinned: true },
    });
    assert.equal(patchRes.statusCode, 200);
    const patched = patchRes.json() as { session: { pinned: boolean; updatedAt: number } };
    assert.equal(patched.session.pinned, true);
    assert.equal(patched.session.updatedAt, 1000);

    const ordered = server.db.listSessions().map((s) => s.id);
    assert.deepEqual(ordered, ["sess-older", "sess-newer"]);

    const unpinRes = await server.app.inject({
      method: "PATCH",
      url: "/api/sessions/sess-older",
      headers: { Authorization: `Bearer ${config.relayToken}` },
      payload: { pinned: false },
    });
    assert.equal(unpinRes.statusCode, 200);
    assert.deepEqual(
      server.db.listSessions().map((s) => s.id),
      ["sess-newer", "sess-older"]
    );
  });

  it("removes unreferenced session uploads on delete and purges aged orphans", async () => {
    tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "relay-uploads-"));
    const config = makeTestConfig(tmpDir);
    db = new RelayDatabase(config.dbPath);
    const manager = new SessionManager(config, db, []);

    for (const id of ["sess-a", "sess-b"]) {
      db.createSession({
        id,
        agentId: "agy",
        acpSessionId: null,
        title: id,
        cwd: config.defaultCwd,
        currentModelId: null,
        currentModeId: null,
        availableModels: [],
        availableModes: [],
        configOptions: [],
        availableCommands: [],
        now: 1000,
      });
    }

    const fileOnlyA = path.join(config.uploadsDir, "only-a.txt");
    const fileShared = path.join(config.uploadsDir, "shared.txt");
    const fileAgedOrphan = path.join(config.uploadsDir, "aged-orphan.txt");
    const fileFreshOrphan = path.join(config.uploadsDir, "fresh-orphan.txt");
    const fileStrayAged = path.join(config.uploadsDir, "stray-aged.bin");
    for (const f of [fileOnlyA, fileShared, fileAgedOrphan, fileFreshOrphan, fileStrayAged]) {
      fs.writeFileSync(f, "data");
    }
    const oldMs = Date.now() - 48 * 60 * 60 * 1000;
    const oldSec = oldMs / 1000;
    fs.utimesSync(fileStrayAged, oldSec, oldSec);

    db.createUpload({ id: "u-only-a", filename: "only-a.txt", mimeType: "text/plain", sizeBytes: 4, diskPath: fileOnlyA, createdAt: Date.now() });
    db.createUpload({ id: "u-shared", filename: "shared.txt", mimeType: "text/plain", sizeBytes: 4, diskPath: fileShared, createdAt: Date.now() });
    db.createUpload({ id: "u-aged-orphan", filename: "aged-orphan.txt", mimeType: "text/plain", sizeBytes: 4, diskPath: fileAgedOrphan, createdAt: oldMs });
    db.createUpload({ id: "u-fresh-orphan", filename: "fresh-orphan.txt", mimeType: "text/plain", sizeBytes: 4, diskPath: fileFreshOrphan, createdAt: Date.now() });

    db.createMessage({
      id: "m-a",
      sessionId: "sess-a",
      role: "user",
      content: "hi",
      thinking: "",
      attachments: [
        { id: "u-only-a", filename: "only-a.txt", mimeType: "text/plain", sizeBytes: 4, isImage: false },
        { id: "u-shared", filename: "shared.txt", mimeType: "text/plain", sizeBytes: 4, isImage: false },
      ],
      toolCalls: [],
      usage: null,
      status: "completed",
      createdAt: 1001,
    });
    db.createMessage({
      id: "m-b",
      sessionId: "sess-b",
      role: "user",
      content: "hi",
      thinking: "",
      attachments: [
        { id: "u-shared", filename: "shared.txt", mimeType: "text/plain", sizeBytes: 4, isImage: false },
      ],
      toolCalls: [],
      usage: null,
      status: "completed",
      createdAt: 1002,
    });

    assert.equal(await manager.deleteSession("sess-a"), true);
    assert.equal(db.getUpload("u-only-a"), null);
    assert.equal(fs.existsSync(fileOnlyA), false);
    assert.ok(db.getUpload("u-shared"));
    assert.equal(fs.existsSync(fileShared), true);

    const stats = cleanupOrphanUploads(db, config.uploadsDir, 24 * 60 * 60 * 1000);
    assert.equal(stats.removedRecords, 1);
    assert.equal(stats.removedStrayFiles, 1);
    assert.equal(db.getUpload("u-aged-orphan"), null);
    assert.equal(fs.existsSync(fileAgedOrphan), false);
    assert.equal(fs.existsSync(fileStrayAged), false);
    assert.ok(db.getUpload("u-fresh-orphan"));
    assert.equal(fs.existsSync(fileFreshOrphan), true);
  });

  it("defaults codebuddy sessions to hy4flash-free and explicitly re-applies selected model after session/load", async () => {
    tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "relay-codebuddy-model-"));
    const config = makeTestConfig(tmpDir);
    const traceFile = path.join(tmpDir, "trace.jsonl");
    const scriptPath = path.join(tmpDir, "mock-cb.cjs");
    fs.writeFileSync(scriptPath, mockSessionAgentScript, "utf8");

    db = new RelayDatabase(config.dbPath);
    const agent: AgentProfile = {
      id: "codebuddy",
      name: "CodeBuddy",
      subtitle: "Mock",
      icon: "cpu",
      accent: "emerald",
      command: process.execPath,
      args: [scriptPath],
      env: {
        MOCK_SCENARIO: "codebuddy_model_quirk",
        MOCK_TRACE_FILE: traceFile,
      },
    };
    const manager = new SessionManager(config, db, [agent]);

    try {
      // 1) createSession defaults CodeBuddy to hy4flash-free despite ACP reporting hy4std
      const created = await manager.createSession({ agentId: "codebuddy", title: "Free default" });
      assert.equal(created.currentModelId, "hy4flash-free");
      assert.equal(created.configOptions.find((c) => c.id === "model")?.currentValue, "hy4flash-free");

      const firstTrace = fs
        .readFileSync(traceFile, "utf8")
        .trim()
        .split("\n")
        .map((l) => JSON.parse(l) as { method: string; modelId: string | null });
      assert.ok(
        firstTrace.some((e) => e.method === "session/set_model" && e.modelId === "hy4flash-free"),
        "expected session/set_model(hy4flash-free) during createSession"
      );

      // 2) Switch to hy4std, dispose worker, then prompt -> session/load MUST force set_model(hy4std)
      const switched = await manager.updateSessionConfig(created.id, {
        kind: "model",
        value: "hy4std",
      });
      assert.equal(switched.currentModelId, "hy4std");
      assert.equal(switched.configOptions.find((c) => c.id === "model")?.currentValue, "hy4std");

      await manager.disposeSessionWorker(created.id);
      fs.writeFileSync(traceFile, "", "utf8");

      const donePromise = waitForEvent(
        manager,
        created.id,
        (ev) => ev.type === "turn_completed"
      );
      await manager.startPrompt(created.id, { text: "continue on hy4std" });
      await donePromise;

      const afterSession = db.getSession(created.id)!;
      assert.equal(afterSession.currentModelId, "hy4std");
      assert.equal(afterSession.configOptions.find((c) => c.id === "model")?.currentValue, "hy4std");

      const reloadTrace = fs
        .readFileSync(traceFile, "utf8")
        .trim()
        .split("\n")
        .map((l) => JSON.parse(l) as { method: string; modelId: string | null });
      const loadIdx = reloadTrace.findIndex((e) => e.method === "session/load");
      const setIdx = reloadTrace.findIndex(
        (e) => e.method === "session/set_model" && e.modelId === "hy4std"
      );
      const promptIdx = reloadTrace.findIndex((e) => e.method === "session/prompt");
      assert.ok(loadIdx >= 0 && setIdx > loadIdx && promptIdx > setIdx, `unexpected trace: ${JSON.stringify(reloadTrace)}`);

      // 3) probeAgentModels returns hy4flash-free as defaultModelId even when a DB session switched to hy4std
      const probed = await manager.probeAgentModels("codebuddy");
      assert.equal(probed.defaultModelId, "hy4flash-free");
    } finally {
      await manager.disposeAll();
    }
  });

  it("flattens grouped ACP configOptions cleanly and derives availableModels for resume-only agents like dsh", async () => {
    const groupedRaw = [
      {
        id: "model",
        name: "Model",
        category: "model",
        type: "select",
        currentValue: '["deepseek-official","deepseek-v4-flash"]',
        options: [
          {
            group: "deepseek-official",
            name: "DeepSeek",
            options: [
              { value: '["deepseek-official","deepseek-v4-flash"]', name: "deepseek-v4-flash" },
              { value: '["deepseek-official","deepseek-flash"]', name: "DeepSeek-V4.1-Flash" },
            ],
          },
          {
            group: "deepseek-account",
            name: "DeepSeek Account",
            options: [
              { value: '["deepseek-account","deepseek-flash"]', name: "DeepSeek-V4.1-Flash" },
            ],
          },
        ],
      },
    ];
    const flatCfg = extractConfigOptions(groupedRaw);
    const modelCfg = flatCfg.find((c) => c.id === "model");
    assert.ok(modelCfg?.options);
    assert.deepEqual(
      modelCfg.options.map((o) => o.name),
      [
        "deepseek-v4-flash",
        "DeepSeek-V4.1-Flash (DeepSeek)",
        "DeepSeek-V4.1-Flash (DeepSeek Account)",
      ]
    );
    const eff = extractEffectiveModels(undefined, flatCfg);
    assert.equal(eff.usesConfigModel, true);
    assert.equal(eff.currentModelId, '["deepseek-official","deepseek-v4-flash"]');
    assert.equal(eff.availableModels.length, 3);

    // End-to-end mock dsh ACP agent test:
    // - sessionCapabilities.resume = true, loadSession absent
    // - promptCapabilities.image = false
    // - session/load & session/set_model return -32601
    // - models only in grouped configOptions
    tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "relay-dsh-compat-"));
    const config = makeTestConfig(tmpDir);
    const traceFile = path.join(tmpDir, "dsh-trace.jsonl");
    const mockDshScript = `
const fs = require("node:fs");
const readline = require("node:readline");
const rl = readline.createInterface({ input: process.stdin, crlfDelay: Infinity });
const traceFile = ${JSON.stringify(traceFile)};
let curModel = '["deepseek-official","deepseek-v4-flash"]';
let curEffort = "high";
function send(o) { process.stdout.write(JSON.stringify(o) + "\\n"); }
function cfg() {
  return [
    {
      id: "model",
      name: "Model",
      category: "model",
      type: "select",
      currentValue: curModel,
      options: [
        { group: "deepseek-official", name: "DeepSeek", options: [
          { value: '["deepseek-official","deepseek-v4-flash"]', name: "deepseek-v4-flash" },
          { value: '["deepseek-official","deepseek-flash"]', name: "DeepSeek-V4.1-Flash" }
        ]},
        { group: "deepseek-account", name: "DeepSeek Account", options: [
          { value: '["deepseek-account","deepseek-flash"]', name: "DeepSeek-V4.1-Flash" }
        ]}
      ]
    },
    {
      id: "reasoning_effort",
      name: "Reasoning effort",
      category: "thought_level",
      type: "select",
      currentValue: curEffort,
      options: [{ value: "off", name: "Off" }, { value: "high", name: "High" }]
    }
  ];
}
rl.on("line", (line) => {
  if (!line.trim()) return;
  const msg = JSON.parse(line);
  fs.appendFileSync(traceFile, JSON.stringify({ method: msg.method, params: msg.params || {} }) + "\\n");
  if (msg.method === "initialize") {
    send({
      jsonrpc: "2.0",
      id: msg.id,
      result: {
        protocolVersion: 1,
        agentCapabilities: {
          promptCapabilities: { image: false },
          sessionCapabilities: { close: {}, list: {}, resume: {} }
        }
      }
    });
    return;
  }
  if (msg.method === "session/new") {
    send({ jsonrpc: "2.0", id: msg.id, result: { sessionId: "dsh-sess-1", configOptions: cfg() } });
    return;
  }
  if (msg.method === "session/resume") {
    send({ jsonrpc: "2.0", id: msg.id, result: { configOptions: cfg() } });
    return;
  }
  if (msg.method === "session/load" || msg.method === "session/set_model") {
    send({ jsonrpc: "2.0", id: msg.id, error: { code: -32601, message: "Method not found" } });
    return;
  }
  if (msg.method === "session/set_config_option") {
    if (msg.params?.configId === "model") curModel = String(msg.params.value);
    if (msg.params?.configId === "reasoning_effort") curEffort = String(msg.params.value);
    send({ jsonrpc: "2.0", id: msg.id, result: { configOptions: cfg() } });
    return;
  }
  if (msg.method === "session/prompt") {
    send({
      jsonrpc: "2.0",
      method: "session/update",
      params: {
        sessionId: msg.params?.sessionId,
        update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text: "DSH reply OK" } }
      }
    });
    send({ jsonrpc: "2.0", id: msg.id, result: { stopReason: "end_turn" } });
    return;
  }
});
`;
    const scriptPath = path.join(tmpDir, "mock-dsh.cjs");
    fs.writeFileSync(scriptPath, mockDshScript, "utf8");

    db = new RelayDatabase(config.dbPath);
    const uploadPath = path.join(config.uploadsDir, "img-1.png");
    fs.writeFileSync(uploadPath, Buffer.from("fake-png"));
    const uploadId = "dsh-upload-img-1";
    db.createUpload({
      id: uploadId,
      filename: "screen.png",
      mimeType: "image/png",
      sizeBytes: 8,
      diskPath: uploadPath,
      createdAt: Date.now(),
    });

    const dshAgent: AgentProfile = {
      id: "dsh",
      name: "DeepSeek Harness",
      subtitle: "PC LAN",
      icon: "brain",
      accent: "amber",
      command: process.execPath,
      args: [scriptPath],
    };
    const manager = new SessionManager(config, db, [dshAgent]);

    try {
      const created = await manager.createSession({ agentId: "dsh", title: "DSH Test" });
      assert.equal(created.availableModels.length, 3);
      assert.equal(created.currentModelId, '["deepseek-official","deepseek-v4-flash"]');

      // Switch model via config option
      const switched = await manager.updateSessionConfig(created.id, {
        kind: "model",
        value: '["deepseek-account","deepseek-flash"]',
      });
      assert.equal(switched.currentModelId, '["deepseek-account","deepseek-flash"]');

      // Dispose worker, then send prompt with an image attachment -> must use session/resume and downgrade image block to text path note
      await manager.disposeSessionWorker(created.id);
      fs.writeFileSync(traceFile, "", "utf8");

      const donePromise = waitForEvent(manager, created.id, (ev) => ev.type === "turn_completed");
      await manager.startPrompt(created.id, {
        text: "Look at this screenshot",
        attachmentIds: [uploadId],
      });
      await donePromise;

      const traceEntries = fs
        .readFileSync(traceFile, "utf8")
        .trim()
        .split("\n")
        .map((l) => JSON.parse(l) as { method: string; params: Record<string, unknown> });
      assert.ok(traceEntries.some((e) => e.method === "session/resume"), "expected session/resume");
      assert.equal(traceEntries.some((e) => e.method === "session/load"), false, "should skip session/load");
      const promptEntry = traceEntries.find((e) => e.method === "session/prompt");
      assert.ok(promptEntry);
      const blocks = (promptEntry.params.prompt as Array<Record<string, unknown>>) || [];
      assert.equal(blocks.some((b) => b.type === "image"), false, "must not send image block when image=false");
      assert.ok(
        blocks.some((b) => typeof b.text === "string" && b.text.includes("screen.png")),
        "expected image fallback path note in prompt text"
      );
    } finally {
      await manager.disposeAll();
    }
  });
});

describe("Assistant image attachments & Markdown fallback", () => {
  let tmpDir: string | null = null;
  let server: RelayServerInstance | null = null;

  afterEach(async () => {
    await server?.close();
    server = null;
    if (tmpDir) {
      fs.rmSync(tmpDir, { recursive: true, force: true, maxRetries: 6, retryDelay: 80 });
      tmpDir = null;
    }
  });

  it("extracts ACP image blocks from chunks and tool_call_update content", () => {
    const chunkImages = extractAcpImageBlocks({
      type: "image",
      mimeType: "image/png",
      data: "AQID",
    });
    assert.deepEqual(chunkImages, [{ mimeType: "image/png", data: "AQID" }]);

    const toolImages = extractAcpImageBlocks([
      { type: "content", content: { type: "text", text: "ok" } },
      { type: "content", content: { type: "image", mimeType: "image/jpeg", data: "BAUG" } },
      { type: "image", data: "BwgJ" },
    ]);
    assert.deepEqual(toolImages, [
      { mimeType: "image/jpeg", data: "BAUG" },
      { mimeType: "image/png", data: "BwgJ" },
    ]);
  });

  it("persists lossless local tool images, pure image chunks, markdown fallback images, and deduplicates by SHA-256", async () => {
    tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "relay-assistant-img-"));
    const config = makeTestConfig(tmpDir);

    const originalPngPath = path.join(config.defaultCwd, "original-art.png");
    const originalPngBytes = Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 1, 2, 3, 4]);
    fs.writeFileSync(originalPngPath, originalPngBytes);

    const extraWebpPath = path.join(config.defaultCwd, "extra preview.webp");
    const extraWebpBytes = Buffer.from("RIFFxxxxWEBPVP8 ", "ascii");
    fs.writeFileSync(extraWebpPath, extraWebpBytes);

    // Outside workspace image MUST be rejected by tryReadOriginalLocalImage sandbox
    const outsideSecretPngPath = path.join(tmpDir, "outside-secret.png");
    fs.writeFileSync(outsideSecretPngPath, Buffer.from([0x89, 0x50, 0x4e, 0x47, 9, 9, 9, 9]));

    const inlineGifBytes = Buffer.from("GIF89a\x01\x00\x01\x00", "latin1");
    const inlineGifB64 = inlineGifBytes.toString("base64");
    const compressedJpgB64 = Buffer.from("compressed-jpeg-thumb").toString("base64");

    const mockImgAgentScript = `
const readline = require("node:readline");
const rl = readline.createInterface({ input: process.stdin, crlfDelay: Infinity });
function send(obj) { process.stdout.write(JSON.stringify(obj) + "\\n"); }
const originalPath = process.env.MOCK_ORIG_PNG;
const extraPath = process.env.MOCK_EXTRA_WEBP;
const outsidePath = process.env.MOCK_OUTSIDE_PNG;
const jpgB64 = process.env.MOCK_JPG_B64;
const gifB64 = process.env.MOCK_GIF_B64;
rl.on("line", (line) => {
  if (!line.trim()) return;
  const msg = JSON.parse(line);
  if (msg.method === "initialize") {
    send({ jsonrpc: "2.0", id: msg.id, result: { protocolVersion: 1, agentCapabilities: { promptCapabilities: { image: true } } } });
    return;
  }
  if (msg.method === "session/new") {
    send({ jsonrpc: "2.0", id: msg.id, result: { sessionId: "img-sess-1" } });
    return;
  }
  if (msg.method === "session/prompt") {
    const sid = msg.params.sessionId;
    send({
      jsonrpc: "2.0",
      method: "session/update",
      params: {
        sessionId: sid,
        update: {
          sessionUpdate: "tool_call",
          toolCallId: "tc-img-1",
          name: "read_image",
          title: "read_image",
          kind: "read",
          status: "in_progress",
          rawInput: { file_path: originalPath }
        }
      }
    });
    send({
      jsonrpc: "2.0",
      method: "session/update",
      params: {
        sessionId: sid,
        update: {
          sessionUpdate: "tool_call_update",
          toolCallId: "tc-img-1",
          status: "completed",
          content: [
            { type: "content", content: { type: "text", text: "<path>" + originalPath + "</path>" } },
            { type: "content", content: { type: "image", mimeType: "image/jpeg", data: jpgB64 } }
          ]
        }
      }
    });
    send({
      jsonrpc: "2.0",
      method: "session/update",
      params: {
        sessionId: sid,
        update: {
          sessionUpdate: "agent_message_chunk",
          content: { type: "image", mimeType: "image/gif", data: gifB64 }
        }
      }
    });
    send({
      jsonrpc: "2.0",
      method: "session/update",
      params: {
        sessionId: sid,
        update: {
          sessionUpdate: "agent_message_chunk",
          content: {
            type: "text",
            text: "Generated: ![dup](<" + originalPath + ">) ![extra](" + extraPath.replace(/ /g, "\\\\ ") + ") ![leak](<" + outsidePath + ">)"
          }
        }
      }
    });
    send({ jsonrpc: "2.0", id: msg.id, result: { stopReason: "end_turn" } });
  }
});
`;
    const scriptPath = path.join(tmpDir, "mock-img-agent.cjs");
    fs.writeFileSync(scriptPath, mockImgAgentScript, "utf8");

    const imgAgent: AgentProfile = {
      id: "img-agent",
      name: "Image Agent",
      subtitle: "Test",
      icon: "photo",
      accent: "amber",
      command: process.execPath,
      args: [scriptPath],
      env: {
        MOCK_ORIG_PNG: originalPngPath,
        MOCK_EXTRA_WEBP: extraWebpPath,
        MOCK_OUTSIDE_PNG: outsideSecretPngPath,
        MOCK_JPG_B64: compressedJpgB64,
        MOCK_GIF_B64: inlineGifB64,
      },
    };

    const parsedPaths = extractToolImagePaths(
      { file_path: originalPngPath },
      undefined,
      `<path>${originalPngPath}</path>`,
      [`${originalPngPath}:1`]
    );
    assert.deepEqual(parsedPaths, [originalPngPath]);
    assert.deepEqual(extractMarkdownLocalImagePaths(`![x](<${originalPngPath}>)`), [originalPngPath]);
    assert.deepEqual(
      extractMarkdownLocalImagePaths("![rel](./original-art.png)", config.defaultCwd),
      [originalPngPath]
    );

    server = await createRelayServer(config, [imgAgent]);
    const { baseUrl } = await server.listen();

    const created = await server.manager.createSession({ agentId: "img-agent", title: "Img Test" });
    const attachmentEvents: Array<Record<string, unknown>> = [];
    const unsubscribe = server.manager.subscribe((ev) => {
      if (ev.sessionId === created.id && ev.type === "message_attachments") {
        attachmentEvents.push(ev.payload as Record<string, unknown>);
      }
    });

    try {
      const donePromise = waitForEvent(server.manager, created.id, (ev) => ev.type === "turn_completed");
      await server.manager.startPrompt(created.id, { text: "Show images" });
      const doneEv = await donePromise;

      const donePayload = doneEv.payload as { attachments?: Array<{ id: string; filename: string; mimeType: string }> };
      assert.equal(attachmentEvents.length, 3);
      assert.equal(donePayload.attachments?.length, 3);

      const msgs = server.db.listMessages(created.id);
      const assistant = msgs.find((m) => m.role === "assistant");
      assert.ok(assistant);
      assert.equal(assistant.attachments.length, 3);
      assert.equal(assistant.attachments[0]?.filename, "original-art.png");
      assert.equal(assistant.attachments[0]?.mimeType, "image/png");
      assert.equal(assistant.attachments[1]?.mimeType, "image/gif");
      assert.equal(assistant.attachments[2]?.mimeType, "image/webp");

      const firstRes = await fetch(`${baseUrl}/api/uploads/${assistant.attachments[0]!.id}`, {
        headers: { Authorization: `Bearer ${config.relayToken}` },
      });
      assert.equal(firstRes.status, 200);
      const fetchedOriginal = Buffer.from(await firstRes.arrayBuffer());
      assert.deepEqual(fetchedOriginal, originalPngBytes);

      const thirdRes = await fetch(`${baseUrl}/api/uploads/${assistant.attachments[2]!.id}`, {
        headers: { Authorization: `Bearer ${config.relayToken}` },
      });
      assert.equal(thirdRes.status, 200);
      const fetchedExtra = Buffer.from(await thirdRes.arrayBuffer());
      assert.deepEqual(fetchedExtra, extraWebpBytes);

      const diskFilesBefore = fs.readdirSync(config.uploadsDir);
      assert.equal(diskFilesBefore.length, 3);

      assert.equal(await server.manager.deleteSession(created.id), true);
      const diskFilesAfter = fs.readdirSync(config.uploadsDir);
      assert.equal(diskFilesAfter.length, 0);
    } finally {
      unsubscribe();
    }
  });
});

describe("SessionManager concurrency, cancel grace, cwd sandbox & metadata guards", () => {
  let tmpDir: string | null = null;
  let manager: SessionManager | null = null;
  let db: RelayDatabase | null = null;

  afterEach(async () => {
    await manager?.disposeAll();
    manager = null;
    db?.close();
    db = null;
    if (tmpDir) {
      fs.rmSync(tmpDir, { recursive: true, force: true, maxRetries: 6, retryDelay: 80 });
      tmpDir = null;
    }
  });

  it("deduplicates concurrent ensureWorker & probeAgentModels, protects user short titles, and enforces cancel grace & cwd sandbox", async () => {
    tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "relay-sm-hardening-"));
    const spawnLog = path.join(tmpDir, "spawns.log");
    const scriptPath = path.join(tmpDir, "mock-race.cjs");
    fs.writeFileSync(
      scriptPath,
      `
const fs = require("node:fs");
const readline = require("node:readline");
const rl = readline.createInterface({ input: process.stdin, crlfDelay: Infinity });
fs.appendFileSync(process.env.SPAWN_LOG, "spawn\\n");
function send(o) { process.stdout.write(JSON.stringify(o) + "\\n"); }
rl.on("line", (line) => {
  if (!line.trim()) return;
  const msg = JSON.parse(line);
  if (msg.method === "initialize") {
    setTimeout(() => send({ jsonrpc: "2.0", id: msg.id, result: { protocolVersion: 1 } }), 60);
    return;
  }
  if (msg.method === "session/new") {
    send({
      jsonrpc: "2.0",
      id: msg.id,
      result: {
        sessionId: "race-acp-1",
        models: { currentModelId: "m1", availableModels: [{ modelId: "m1", name: "M1" }, { modelId: "m2", name: "M2" }] },
        modes: { currentModeId: "default", availableModes: [{ id: "default", name: "Default" }] },
      },
    });
    return;
  }
  if (msg.method === "session/load") {
    setTimeout(() => send({ jsonrpc: "2.0", id: msg.id, result: { sessionId: msg.params.sessionId } }), 80);
    return;
  }
  if (msg.method === "session/set_model" || msg.method === "session/set_mode") {
    send({ jsonrpc: "2.0", id: msg.id, result: {} });
    return;
  }
  if (msg.method === "session/prompt") {
    const text = (msg.params.prompt || []).map((b) => b.text || "").join(" ");
    if (text.includes("UNRESPONSIVE_CANCEL")) {
      // Emit credits usage, partial text, usage_update without size, and session_info_update, then ignore session/cancel
      send({
        jsonrpc: "2.0",
        method: "session/update",
        params: {
          sessionId: msg.params.sessionId,
          update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text: "partial work" } },
        },
      });
      send({
        jsonrpc: "2.0",
        method: "session/update",
        params: {
          sessionId: msg.params.sessionId,
          update: {
            sessionUpdate: "usage_update",
            used: 500,
            size: 2000,
            _meta: { "codebuddy.ai/requestId": "req-cancel-1", usage: { credit: 0.75 } },
          },
        },
      });
      send({
        jsonrpc: "2.0",
        method: "session/update",
        params: {
          sessionId: msg.params.sessionId,
          update: { sessionUpdate: "usage_update", used: 600 },
        },
      });
      send({
        jsonrpc: "2.0",
        method: "session/update",
        params: {
          sessionId: msg.params.sessionId,
          update: { sessionUpdate: "session_info_update", title: "Agent Overwrite Attempt" },
        },
      });
      return;
    }
    send({ jsonrpc: "2.0", id: msg.id, result: { stopReason: "end_turn" } });
  }
});
      `,
      "utf8"
    );

    const config = makeTestConfig(tmpDir);
    config.allowedCwdRoots = [config.defaultCwd];
    db = new RelayDatabase(config.dbPath);
    const agent: AgentProfile = {
      id: "race-agent",
      name: "Race",
      subtitle: "Mock",
      icon: "cpu",
      accent: "indigo",
      command: process.execPath,
      args: [scriptPath],
      env: { SPAWN_LOG: spawnLog },
    };
    manager = new SessionManager(config, db, [agent], { cancelGraceMs: 180 });

    // 1. probeAgentModels concurrent cold calls spawn only ONE child process
    const [p1, p2, p3] = await Promise.all([
      manager.probeAgentModels("race-agent"),
      manager.probeAgentModels("race-agent"),
      manager.probeAgentModels("race-agent"),
    ]);
    assert.equal(p1.models.length, 2);
    assert.equal(p2.models.length, 2);
    assert.equal(p3.models.length, 2);
    assert.equal(fs.readFileSync(spawnLog, "utf8").trim().split(/\r?\n/).length, 1);

    // 2. cwd outside allowedCwdRoots or filesystem root rejected with 400
    await assert.rejects(
      () => manager!.createSession({ agentId: "race-agent", cwd: tmpDir! }),
      (err: Error & { statusCode?: number }) => err.statusCode === 400
    );
    await assert.rejects(
      () => manager!.createSession({ agentId: "race-agent", cwd: path.parse(tmpDir!).root }),
      (err: Error & { statusCode?: number }) => err.statusCode === 400
    );

    // 3. Create session with short user-customized title ("Fix")
    const created = await manager.createSession({
      agentId: "race-agent",
      cwd: config.defaultCwd,
      title: "Fix",
    });
    await manager.disposeSessionWorker(created.id);
    fs.writeFileSync(spawnLog, "", "utf8");

    // 4. Concurrent ensureWorker via updateSessionConfig spawns only ONE process
    await Promise.all([
      manager.updateSessionConfig(created.id, { kind: "model", value: "m2" }),
      manager.updateSessionConfig(created.id, { kind: "mode", value: "default" }),
    ]);
    assert.equal(fs.readFileSync(spawnLog, "utf8").trim().split(/\r?\n/).length, 1);

    // 5. Missing/invalid inputs carry precise HTTP statusCodes
    await assert.rejects(
      () => manager!.updateSessionConfig("non-existent", { kind: "model", value: "m1" }),
      (err: Error & { statusCode?: number }) => err.statusCode === 404
    );
    await assert.rejects(
      () => manager!.updateSessionConfig(created.id, { kind: "config", value: "x" }),
      (err: Error & { statusCode?: number }) => err.statusCode === 400
    );
    await assert.rejects(
      () => manager!.startPrompt(created.id, { text: "   " }),
      (err: Error & { statusCode?: number }) => err.statusCode === 400
    );

    // 6. Unresponsive agent on cancelTurn is force-disposed after cancelGraceMs,
    // preserves credits & clean content (no "> 请求出错"), keeps contextSize=2000, and preserves user short title "Fix"
    const completedEvPromise = waitForEvent(
      manager,
      created.id,
      (ev) => ev.type === "turn_completed" || ev.type === "turn_error"
    );
    const { assistantMessage } = await manager.startPrompt(created.id, {
      text: "UNRESPONSIVE_CANCEL",
    });
    await new Promise((r) => setTimeout(r, 120));
    assert.equal(manager.cancelTurn(created.id), true);

    const endEv = await completedEvPromise;
    assert.equal(endEv.type, "turn_completed");
    assert.equal((endEv.payload as { status?: string }).status, "cancelled");
    assert.equal(manager.isSessionRunning(created.id), false);

    const storedMsg = db.listMessages(created.id).find((m) => m.id === assistantMessage.id);
    assert.ok(storedMsg);
    assert.equal(storedMsg.status, "cancelled");
    assert.equal(storedMsg.content, "partial work");
    assert.equal(storedMsg.usage?.credits, 0.75);

    const refreshedSession = db.getSession(created.id)!;
    assert.equal(refreshedSession.title, "Fix");
    assert.equal(refreshedSession.contextSize, 2000);
    assert.equal(refreshedSession.totalCredits, 0.75);
  });
});
