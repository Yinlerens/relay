import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { afterEach, describe, it } from "node:test";
import {
  AcpClient,
  pickAutoApproveOption,
  type AcpPermissionAuditEntry,
} from "../src/acp/client.js";
import type { JsonRpcNotification } from "../src/acp/types.js";

const mockAgentScript = `
const readline = require("node:readline");
const rl = readline.createInterface({ input: process.stdin, crlfDelay: Infinity });
let pendingTurnTimer = null;

function send(obj) {
  process.stdout.write(JSON.stringify(obj) + "\\n");
}

rl.on("line", (line) => {
  if (!line.trim()) return;
  const msg = JSON.parse(line);

  if (msg.method === "initialize") {
    send({ jsonrpc: "2.0", id: msg.id, result: { protocolVersion: 1 } });
    return;
  }

  if (msg.method === "session/new") {
    send({
      jsonrpc: "2.0",
      id: msg.id,
      result: {
        sessionId: "mock-sess-1",
        models: { currentModelId: "m1", availableModels: [{ modelId: "m1", name: "Model 1" }] },
        modes: { currentModeId: "bypassPermissions", availableModes: [{ id: "bypassPermissions", name: "Bypass" }] },
        configOptions: [{ id: "multitask", name: "Multitask", type: "boolean", currentValue: false }]
      }
    });
    return;
  }

  if (msg.method === "session/set_config_option") {
    send({
      jsonrpc: "2.0",
      id: msg.id,
      result: {
        configOptions: [{ id: msg.params.configId, name: "Opt", type: typeof msg.params.value === "boolean" ? "boolean" : "select", currentValue: msg.params.value }]
      }
    });
    return;
  }

  if (msg.method === "session/prompt") {
    // Emit permission request with integer id = 0 (like codebuddy)
    send({
      jsonrpc: "2.0",
      id: 0,
      method: "session/request_permission",
      params: {
        sessionId: msg.params.sessionId,
        toolCall: { name: "Bash", title: "Run command" },
        options: [
          { optionId: "reject", name: "Reject", kind: "reject_once" },
          { optionId: "allow", name: "Allow", kind: "allow_once" }
        ]
      }
    });

    globalThis.__promptId = msg.id;
    return;
  }

  if (msg.method === "session/cancel") {
    if (pendingTurnTimer) {
      clearTimeout(pendingTurnTimer);
      pendingTurnTimer = null;
    }
    if (globalThis.__promptId !== undefined) {
      const pid = globalThis.__promptId;
      globalThis.__promptId = undefined;
      send({ jsonrpc: "2.0", id: pid, result: { stopReason: "cancelled" } });
    }
    return;
  }

  // Response to our permission request
  if (msg.id === 0 && msg.result) {
    // Also test string permission id = "perm-str"
    send({
      jsonrpc: "2.0",
      id: "perm-str",
      method: "session/request_permission",
      params: {
        sessionId: "mock-sess-1",
        toolCall: { name: "Write", title: "Edit file" },
        options: [
          { optionId: "allow_always", name: "Always", kind: "allow_always" },
          { optionId: "allow", name: "Allow", kind: "allow_once" }
        ]
      }
    });
    return;
  }

  if (msg.id === "perm-str" && msg.result) {
    send({
      jsonrpc: "2.0",
      method: "session/update",
      params: { sessionId: "mock-sess-1", update: { sessionUpdate: "agent_thought_chunk", content: { type: "text", text: "thinking..." } } }
    });
    send({
      jsonrpc: "2.0",
      method: "session/update",
      params: { sessionId: "mock-sess-1", update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text: "hello " } } }
    });
    send({
      jsonrpc: "2.0",
      method: "session/update",
      params: { sessionId: "mock-sess-1", update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text: "world" } } }
    });
    const pid = globalThis.__promptId;
    pendingTurnTimer = setTimeout(() => {
      send({ jsonrpc: "2.0", id: pid, result: { stopReason: "end_turn" } });
    }, 30);
  }
});
`;

describe("AcpClient", () => {
  let tmpDir: string | null = null;
  let client: AcpClient | null = null;

  afterEach(async () => {
    await client?.dispose();
    client = null;
    if (tmpDir) {
      fs.rmSync(tmpDir, { recursive: true, force: true, maxRetries: 5, retryDelay: 50 });
      tmpDir = null;
    }
  });

  it("applies permission policies: auto_always (default), auto_once, and reject", () => {
    const options = [
      { optionId: "deny", kind: "reject_once" },
      { optionId: "allow_always", kind: "allow_always" },
      { optionId: "allow_once", kind: "allow_once" },
    ];
    assert.equal(pickAutoApproveOption(options), "allow_always");
    assert.equal(pickAutoApproveOption(options, "auto_always"), "allow_always");
    assert.equal(
      pickAutoApproveOption([
        { optionId: "deny", kind: "reject_once" },
        { optionId: "allow_once", kind: "allow_once" },
      ]),
      "allow_once"
    );
    assert.equal(pickAutoApproveOption(options, "auto_once"), "allow_once");
    assert.equal(
      pickAutoApproveOption(
        [
          { optionId: "deny", kind: "reject_once" },
          { optionId: "allow_always", kind: "allow_always" },
        ],
        "auto_once"
      ),
      "allow_always"
    );
    assert.equal(pickAutoApproveOption(options, "reject"), null);
    assert.equal(pickAutoApproveOption([{ optionId: "deny", kind: "reject_once" }]), null);
    assert.equal(
      pickAutoApproveOption([{ optionId: "deny", kind: "reject_once" }], "auto_once"),
      null
    );
  });

  it("handles initialize, config booleans, numeric & string permission IDs, default auto_always audit logs, and streaming", async () => {
    tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "relay-acp-test-"));
    const scriptPath = path.join(tmpDir, "mock-acp.cjs");
    fs.writeFileSync(scriptPath, mockAgentScript, "utf8");

    const prevPolicy = process.env.RELAY_ACP_PERMISSION_POLICY;
    delete process.env.RELAY_ACP_PERMISSION_POLICY;
    try {
      const notifications: JsonRpcNotification[] = [];
      const audits: AcpPermissionAuditEntry[] = [];
      client = new AcpClient(process.execPath, [scriptPath], undefined, {
        onNotification: (n) => notifications.push(n),
        onPermissionAudit: (entry) => audits.push(entry),
      });
      client.start(tmpDir);

      const init = (await client.initialize()) as { protocolVersion: number };
      assert.equal(init.protocolVersion, 1);

      const sess = await client.newSession(tmpDir);
      assert.equal(sess.sessionId, "mock-sess-1");

      const cfgRes = await client.setConfigOption("mock-sess-1", "multitask", true);
      const opts = cfgRes.configOptions as Array<{ currentValue: unknown }>;
      assert.equal(opts[0]!.currentValue, true);

      const promptRes = await client.prompt("mock-sess-1", [{ type: "text", text: "hi" }]);
      assert.equal(promptRes.stopReason, "end_turn");

      assert.equal(audits.length, 2);
      assert.equal(audits[0]!.requestId, 0);
      assert.equal(audits[0]!.policy, "auto_always");
      assert.equal(audits[0]!.decision, "approved");
      assert.equal(audits[0]!.optionId, "allow");
      assert.equal(audits[0]!.toolName, "Bash");
      assert.equal(audits[1]!.requestId, "perm-str");
      assert.equal(audits[1]!.policy, "auto_always");
      assert.equal(audits[1]!.decision, "approved");
      assert.equal(audits[1]!.optionId, "allow_always");

      const updates = notifications.map((n) => (n.params?.update as { sessionUpdate?: string })?.sessionUpdate);
      assert.deepEqual(updates, [
        "agent_thought_chunk",
        "agent_message_chunk",
        "agent_message_chunk",
      ]);
    } finally {
      if (prevPolicy === undefined) {
        delete process.env.RELAY_ACP_PERMISSION_POLICY;
      } else {
        process.env.RELAY_ACP_PERMISSION_POLICY = prevPolicy;
      }
    }
  });

  it("supports explicit auto_once and reject permission policies with structured audit logs", async () => {
    tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "relay-acp-policy-test-"));
    const scriptPath = path.join(tmpDir, "mock-acp.cjs");
    fs.writeFileSync(scriptPath, mockAgentScript, "utf8");

    const onceAudits: AcpPermissionAuditEntry[] = [];
    client = new AcpClient(process.execPath, [scriptPath], undefined, {
      permissionPolicy: "auto_once",
      onPermissionAudit: (entry) => onceAudits.push(entry),
    });
    client.start(tmpDir);
    await client.initialize();
    await client.newSession(tmpDir);
    await client.prompt("mock-sess-1", [{ type: "text", text: "hi" }]);

    assert.equal(onceAudits.length, 2);
    assert.equal(onceAudits[0]!.policy, "auto_once");
    assert.equal(onceAudits[0]!.decision, "approved");
    assert.equal(onceAudits[0]!.optionId, "allow");
    assert.equal(onceAudits[1]!.policy, "auto_once");
    assert.equal(onceAudits[1]!.decision, "approved");
    assert.equal(onceAudits[1]!.optionId, "allow");

    await client.dispose();
    client = null;

    const rejectAudits: AcpPermissionAuditEntry[] = [];
    client = new AcpClient(process.execPath, [scriptPath], undefined, {
      permissionPolicy: "reject",
      onPermissionAudit: (entry) => rejectAudits.push(entry),
    });
    client.start(tmpDir);
    await client.initialize();
    await client.newSession(tmpDir);
    await client.prompt("mock-sess-1", [{ type: "text", text: "hi" }]);

    assert.equal(rejectAudits.length, 2);
    assert.equal(rejectAudits[0]!.policy, "reject");
    assert.equal(rejectAudits[0]!.decision, "cancelled");
    assert.equal(rejectAudits[0]!.optionId, null);
    assert.equal(rejectAudits[1]!.policy, "reject");
    assert.equal(rejectAudits[1]!.decision, "cancelled");
    assert.equal(rejectAudits[1]!.optionId, null);
  });

  it("survives broken stdin pipe, crashing child, and unwritable notify without uncaughtException", async () => {
    tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "relay-acp-epipe-"));
    const scriptPath = path.join(tmpDir, "crash-acp.cjs");
    // Emits a permission request immediately and exits so writing back hits a closed pipe
    fs.writeFileSync(
      scriptPath,
      `
      process.stdout.write(JSON.stringify({
        jsonrpc: "2.0",
        id: 77,
        method: "session/request_permission",
        params: { sessionId: "s", options: [{ optionId: "ok", kind: "allow_once" }] }
      }) + "\\n");
      process.exit(1);
      `,
      "utf8"
    );

    let exited = false;
    client = new AcpClient(process.execPath, [scriptPath], undefined, {
      onNotification: () => {
        throw new Error("notification handler boom");
      },
      onExit: () => {
        exited = true;
      },
    });
    client.start(tmpDir);

    await assert.rejects(() => client!.request("initialize", {}, 2000));
    await new Promise((r) => setTimeout(r, 120));
    assert.equal(exited, true);
    // notify after child exit must return false and NEVER throw
    assert.equal(client.notify("session/cancel", { sessionId: "s" }), false);
    assert.equal(client.isAlive, false);
  });

  it("enforces request timeouts and max stdout buffer limit cleanly", async () => {
    tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "relay-acp-limits-"));
    const hangScript = path.join(tmpDir, "hang-acp.cjs");
    fs.writeFileSync(
      hangScript,
      `
      const readline = require("node:readline");
      const rl = readline.createInterface({ input: process.stdin });
      rl.on("line", (line) => {
        const msg = JSON.parse(line);
        if (msg.method === "flood") {
          process.stdout.write("x".repeat(20_000));
        }
      });
      `,
      "utf8"
    );

    const errors: Error[] = [];
    client = new AcpClient(process.execPath, [hangScript], undefined, {
      maxStdoutBufferBytes: 4096,
      onError: (e) => errors.push(e),
    });
    client.start(tmpDir);

    // 1. Timeout rejection
    await assert.rejects(
      () => client!.request("never_replies", {}, 120),
      /ACP request timeout/
    );

    // 2. Oversized non-newline stdout line triggers buffer limit error and disposes client
    await assert.rejects(
      () => client!.request("flood", {}, 3000),
      /max buffer limit|disposed|exited/
    );
    assert.ok(errors.some((e) => e.message.includes("max buffer limit")));
    await Promise.all([client.dispose(), client.dispose()]);
  });
});
