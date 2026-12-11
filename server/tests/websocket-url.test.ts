import assert from "node:assert/strict";
import crypto from "node:crypto";
import fs from "node:fs";
import net from "node:net";
import os from "node:os";
import path from "node:path";
import { afterEach, describe, it } from "node:test";
import {
  createRelayServer,
  normalizeIncomingUrl,
  type RelayServerInstance,
} from "../src/app.js";
import type { AppConfig } from "../src/config.js";

function makeTestConfig(tmpDir: string): AppConfig {
  const dataDir = path.join(tmpDir, "data");
  const uploadsDir = path.join(dataDir, "uploads");
  const defaultCwd = path.join(tmpDir, "workspace");
  fs.mkdirSync(uploadsDir, { recursive: true });
  fs.mkdirSync(defaultCwd, { recursive: true });
  return {
    host: "127.0.0.1",
    port: 0,
    relayToken: "",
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

function sendMaskedTextFrame(socket: net.Socket, text: string): void {
  const payload = Buffer.from(text, "utf8");
  assert.ok(payload.length < 126);
  const mask = crypto.randomBytes(4);
  const frame = Buffer.alloc(6 + payload.length);
  frame[0] = 0x81; // FIN + text
  frame[1] = 0x80 | payload.length; // MASK + length
  mask.copy(frame, 2);
  for (let i = 0; i < payload.length; i += 1) {
    frame[6 + i] = payload[i]! ^ mask[i % 4]!;
  }
  socket.write(frame);
}

function extractTextFrames(buf: Buffer): { frames: string[]; rest: Buffer } {
  const frames: string[] = [];
  let offset = 0;
  while (offset + 2 <= buf.length) {
    const first = buf[offset]!;
    const second = buf[offset + 1]!;
    const len = second & 0x7f;
    if (len >= 126) break;
    if (offset + 2 + len > buf.length) break;
    const payload = buf.subarray(offset + 2, offset + 2 + len).toString("utf8");
    if ((first & 0x0f) === 0x01) {
      frames.push(payload);
    }
    offset += 2 + len;
  }
  return { frames, rest: buf.subarray(offset) };
}

describe("Absolute-form URL normalization & WebSocket proxy compatibility", () => {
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

  it("normalizes RFC 9112 absolute-form HTTP and WebSocket URLs", () => {
    assert.equal(normalizeIncomingUrl("/ws"), "/ws");
    assert.equal(normalizeIncomingUrl("ws://192.168.31.15:18661/ws"), "/ws");
    assert.equal(
      normalizeIncomingUrl("wss://example.com/ws?token=abc"),
      "/ws?token=abc"
    );
    assert.equal(
      normalizeIncomingUrl("http://192.168.31.15:18661/api/bootstrap?x=1"),
      "/api/bootstrap?x=1"
    );
  });

  it("upgrades GET ws://host:port/ws HTTP/1.1 requests and sends initial pong + ping/pong", async () => {
    tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "relay-ws-url-"));
    server = await createRelayServer(makeTestConfig(tmpDir), []);
    const { port } = await server.listen();

    const result = await new Promise<{ statusLine: string; messages: Array<{ type?: string }> }>(
      (resolve, reject) => {
        const sock = net.connect(port, "127.0.0.1", () => {
          const key = crypto.randomBytes(16).toString("base64");
          const req = [
            `GET ws://127.0.0.1:${port}/ws HTTP/1.1`,
            `Host: 127.0.0.1:${port}`,
            "Upgrade: websocket",
            "Connection: Upgrade",
            `Sec-WebSocket-Key: ${key}`,
            "Sec-WebSocket-Version: 13",
            "User-Agent: Relay/27 CFNetwork/3896.300.31 Darwin/27.3.0",
            "",
            "",
          ].join("\r\n");
          sock.write(req);
        });

        let buffer = Buffer.alloc(0);
        let headersDone = false;
        let statusLine = "";
        let sentPing = false;
        const messages: Array<{ type?: string }> = [];

        const timer = setTimeout(() => {
          sock.destroy();
          reject(new Error(`Timed out waiting for WebSocket pong (status=${statusLine}, msgs=${messages.length})`));
        }, 4000);

        sock.on("error", (err) => {
          clearTimeout(timer);
          reject(err);
        });

        sock.on("data", (chunk) => {
          buffer = Buffer.concat([buffer, chunk]);
          if (!headersDone) {
            const sep = buffer.indexOf("\r\n\r\n");
            if (sep === -1) return;
            const headerText = buffer.subarray(0, sep).toString("latin1");
            statusLine = headerText.split("\r\n")[0] || "";
            buffer = buffer.subarray(sep + 4);
            headersDone = true;
          }
          const parsed = extractTextFrames(buffer);
          buffer = Buffer.from(parsed.rest);
          for (const raw of parsed.frames) {
            messages.push(JSON.parse(raw) as { type?: string });
          }
          if (!sentPing && messages.length >= 1) {
            sentPing = true;
            sendMaskedTextFrame(sock, JSON.stringify({ type: "ping" }));
          }
          if (messages.length >= 2) {
            clearTimeout(timer);
            sock.destroy();
            resolve({ statusLine, messages });
          }
        });
      }
    );

    assert.match(result.statusLine, /^HTTP\/1\.1 101 /);
    assert.equal(result.messages[0]?.type, "pong");
    assert.equal(result.messages[1]?.type, "pong");
  });
});
