import assert from "node:assert/strict";
import crypto from "node:crypto";
import fs from "node:fs";
import http from "node:http";
import os from "node:os";
import path from "node:path";
import { afterEach, describe, it } from "node:test";
import vm from "node:vm";
import type { SessionManager } from "../src/acp/manager.js";
import { createRelayServer, type RelayServerInstance } from "../src/app.js";
import type { AppConfig } from "../src/config.js";
import type { RelayDatabase } from "../src/db.js";
import { TavernAuthStore } from "../src/tavern/auth-store.js";
import {
  TavernBridge,
  classifyTavernError,
  cleanupStaleChromiumProfileLocks,
  detectLinuxSandboxRestriction,
  extractTavernResponseError,
  findFallbackChromiumExecutables,
  formatTavernHttpError,
  formatTavernLaunchError,
  isChromiumSandboxLaunchError,
  isMissingBrowserExecutableError,
  resolveNoSandboxMode,
} from "../src/tavern/bridge.js";
import type { PwBrowserContext, PwModule, PwPage } from "../src/tavern/browser-types.js";
import {
  TAVERN_BIND_PAGE_EVENTS_SCRIPT,
  TAVERN_REFRESH_CHARACTERS_SCRIPT,
  TAVERN_UI_PROBE_SCRIPT,
} from "../src/tavern/page-scripts.js";
import {
  applyIncrementalChatDiff,
  buildExtractChatMessagesScript,
  buildFallbackMarkdownMessage,
  buildTavernAvatarUrl,
  cleanIframeDocumentHtml,
  finalizeExtractedMessages,
  readCharacterChatsDiskSnapshot,
  readCharacterChatsDiskSnapshotAsync,
  rewriteHtmlAssetUrls,
  sanitizeStAssetPath,
  type RawExtractedMessage,
} from "../src/tavern/dom-extractor.js";
import type {
  TavernBridgeLike,
  TavernCharacter,
  TavernChatFile,
  TavernChatState,
  TavernCurrentOptions,
  TavernMessage,
  TavernSelectInput,
  TavernStatus,
  TavernSwipeDirection,
} from "../src/tavern/types.js";

function createMockTavernBridge(): TavernBridgeLike & {
  calls: string[];
  state: TavernChatState;
  lastSelectInput: TavernSelectInput | null;
} {
  const calls: string[] = [];
  let lastSelectInput: TavernSelectInput | null = null;
  const character: TavernCharacter = {
    id: 0,
    name: "Seraphina",
    avatar: "Seraphina.png",
    avatarUrl: buildTavernAvatarUrl("Seraphina.png"),
    chat: "Seraphina - 2026-11-25.jsonl",
    lastChatAt: 1795576000000,
    tags: ["Fantasy", "RP"],
    tagline: "A quiet archivist of starlight.",
  };

  const status: TavernStatus = {
    enabled: true,
    ready: true,
    needsLogin: false,
    handle: "demo-user",
    publicUrl: "https://st.apps.makima.sbs",
    currentCharacterId: 0,
    currentCharacterName: character.name,
    currentChatFile: character.chat,
    isGenerating: false,
    lastError: null,
  };

  const makeMessage = (mesId: number, text: string, isUser: boolean, swipeId = 0, swipeCount = 1): TavernMessage =>
    buildFallbackMarkdownMessage({
      mesId,
      name: isUser ? "You" : character.name,
      avatarUrl: isUser ? null : character.avatarUrl,
      isUser,
      isSystem: false,
      sendDate: "2026-11-25 14:30",
      rawText: text,
      swipeId,
      swipeCount,
    });

  const state: TavernChatState = {
    status,
    character,
    chatFile: character.chat,
    userName: "You",
    messages: [
      makeMessage(0, "Welcome back to the observatory.", false, 0, 2),
      makeMessage(1, "Good evening, Seraphina.", true, 0, 1),
      makeMessage(2, "<think>Checking star chart</think>The constellations shifted tonight.", false, 0, 2),
    ],
    variables: { stat_data: { mood: "calm", hp: 100 } },
  };

  const chats: TavernChatFile[] = [
    {
      fileName: "Seraphina - 2026-11-25.jsonl",
      displayName: "Seraphina - 2026-11-25",
      lastMessage: "The constellations shifted tonight.",
      messageCount: 3,
      updatedAt: 1795576000000,
      isCurrent: true,
    },
  ];

  return {
    calls,
    state,
    get lastSelectInput() {
      return lastSelectInput;
    },
    set lastSelectInput(v: TavernSelectInput | null) {
      lastSelectInput = v;
    },
    async getStatus() {
      calls.push("getStatus");
      return { status: state.status };
    },
    async login(handle: string, _password: string) {
      calls.push(`login:${handle}`);
      state.status.handle = handle;
      state.status.needsLogin = false;
      state.status.ready = true;
      return { status: state.status };
    },
    async reload() {
      calls.push("reload");
      return { status: state.status, characters: [character] };
    },
    async listCharacters() {
      calls.push("listCharacters");
      return { status: state.status, characters: [character] };
    },
    async listCharacterChats(characterId: number) {
      calls.push(`listCharacterChats:${characterId}`);
      return { characterId, chats };
    },
    async selectCharacter(input) {
      lastSelectInput = input;
      calls.push(`select:${input.characterId}:${input.chatFile || ""}:${Boolean(input.createNew)}`);
      state.status.currentCharacterId = input.characterId;
      state.chatFile = input.createNew ? "new-chat.jsonl" : input.chatFile || character.chat;
      state.status.currentChatFile = state.chatFile;
      const diffed = input.createNew
        ? state
        : applyIncrementalChatDiff(state, input.knownChatFile, input.knownHashes);
      return { state: diffed };
    },
    async getCurrentState(options?: TavernCurrentOptions) {
      calls.push(
        `getCurrentState:${options?.characterId ?? ""}:${options?.limit ?? ""}:${options?.beforeMesId ?? ""}`
      );
      const all = state.messages;
      const limit = options?.limit ?? 25;
      const end =
        options?.beforeMesId !== undefined
          ? Math.min(all.length, options.beforeMesId)
          : all.length;
      const start = Math.max(0, end - limit);
      return {
        state: {
          ...state,
          messages: all.slice(start, end),
          totalMessageCount: all.length,
          hasMore: start > 0,
        },
      };
    },
    async sendMessage(text: string, characterId?: number) {
      calls.push(`send:${characterId ?? ""}:${text}`);
      const nextId = state.messages.length;
      state.messages.push(makeMessage(nextId, text, true));
      return { ok: true, state };
    },
    async stopGeneration(characterId?: number) {
      calls.push(`stop:${characterId ?? ""}`);
      state.status.isGenerating = false;
      return { stopped: true };
    },
    async regenerate(characterId?: number) {
      calls.push(`regenerate:${characterId ?? ""}`);
      return { ok: true };
    },
    async continueGeneration(characterId?: number) {
      calls.push(`continue:${characterId ?? ""}`);
      return { ok: true };
    },
    async swipe(mesId: number, direction: TavernSwipeDirection, characterId?: number) {
      calls.push(`swipe:${characterId ?? ""}:${mesId}:${direction}`);
      const idx = state.messages.findIndex((m) => m.mesId === mesId);
      if (idx === -1) return { message: null, state };
      const cur = state.messages[idx];
      const nextSwipeId =
        direction === "left"
          ? Math.max(0, cur.swipeId - 1)
          : direction === "new"
            ? cur.swipeCount
            : cur.swipeId + 1;
      const nextCount = Math.max(cur.swipeCount, nextSwipeId + 1);
      const updated = makeMessage(mesId, `Swiped (${direction}) variant #${nextSwipeId}`, cur.isUser, nextSwipeId, nextCount);
      state.messages[idx] = updated;
      return { message: updated, state };
    },
    async editMessage(mesId: number, text: string, characterId?: number) {
      calls.push(`edit:${characterId ?? ""}:${mesId}`);
      const idx = state.messages.findIndex((m) => m.mesId === mesId);
      if (idx === -1) return { message: null, state };
      const cur = state.messages[idx];
      const updated = makeMessage(mesId, text, cur.isUser, cur.swipeId, cur.swipeCount);
      state.messages[idx] = updated;
      return { message: updated, state };
    },
    async deleteMessage(mesId: number, characterId?: number) {
      calls.push(`delete:${characterId ?? ""}:${mesId}`);
      state.messages = state.messages
        .filter((m) => m.mesId !== mesId)
        .map((m, i) => ({ ...m, mesId: i }));
      return { ok: true, state };
    },
    async runSlash(command: string, characterId?: number) {
      calls.push(`slash:${characterId ?? ""}:${command}`);
      return { ok: true, result: `executed:${command}`, state };
    },
    clearGenerationError(characterId?: number) {
      calls.push(`clearGenerationError:${characterId ?? ""}`);
      state.status.lastGenerationError = null;
      return { ok: true as const, status: state.status };
    },
    async getAssetCookieHeader() {
      return "session-cookie=st_demo_cookie_value";
    },
    async dispose() {
      calls.push("dispose");
    },
  };
}

describe("Tavern Bridge Utilities & Routes", () => {
  let tmpDir: string | null = null;
  let server: RelayServerInstance | null = null;
  let fakeStServer: http.Server | null = null;

  afterEach(async () => {
    if (server) {
      await server.close();
      server = null;
    }
    if (fakeStServer) {
      await new Promise<void>((resolve) => fakeStServer!.close(() => resolve()));
      fakeStServer = null;
    }
    if (tmpDir) {
      fs.rmSync(tmpDir, { recursive: true, force: true, maxRetries: 5, retryDelay: 50 });
      tmpDir = null;
    }
  });

  it("sanitizes SillyTavern asset paths strictly and rewrites HTML/CSS relative URLs", () => {
    // Allowed paths
    assert.equal(
      sanitizeStAssetPath("/thumbnail?type=avatar&file=Seraphina.png"),
      "/thumbnail?type=avatar&file=Seraphina.png"
    );
    assert.equal(sanitizeStAssetPath("/characters/Seraphina.png"), "/characters/Seraphina.png");
    assert.equal(sanitizeStAssetPath("/user/images/card.webp"), "/user/images/card.webp");
    assert.equal(sanitizeStAssetPath("/backgrounds/night.jpg"), "/backgrounds/night.jpg");
    assert.equal(sanitizeStAssetPath("/assets/ui/frame.svg"), "/assets/ui/frame.svg");
    assert.equal(sanitizeStAssetPath("/img/icon.png"), "/img/icon.png");
    assert.equal(sanitizeStAssetPath("/User Avatars/me.png"), "/User Avatars/me.png");
    assert.equal(sanitizeStAssetPath("/User%20Avatars/me.png"), "/User%20Avatars/me.png");
    assert.equal(
      sanitizeStAssetPath("/default-expressions/smile.png"),
      "/default-expressions/smile.png"
    );
    assert.equal(sanitizeStAssetPath("/uploads/photo.png"), "/uploads/photo.png");
    assert.equal(sanitizeStAssetPath("/api/images/123.png"), "/api/images/123.png");
    assert.equal(sanitizeStAssetPath("/scripts/ext.js"), "/scripts/ext.js");
    assert.equal(sanitizeStAssetPath("/css/theme.css"), "/css/theme.css");

    // Disallowed / dangerous paths
    assert.equal(sanitizeStAssetPath("/api/secrets"), null);
    assert.equal(sanitizeStAssetPath("/api/secrets/read"), null);
    assert.equal(sanitizeStAssetPath("/api/settings/get"), null);
    assert.equal(sanitizeStAssetPath("/api/users/list"), null);
    assert.equal(sanitizeStAssetPath("/characters/../api/secrets"), null);
    assert.equal(sanitizeStAssetPath("/characters/%2e%2e/api/secrets"), null);
    assert.equal(sanitizeStAssetPath("/thumbnail?type=avatar&file=../../secrets.json"), null);
    assert.equal(sanitizeStAssetPath("//evil.example/a.png"), null);
    assert.equal(sanitizeStAssetPath("https://evil.example/a.png"), null);
    assert.equal(sanitizeStAssetPath("characters/no-slash.png"), null);
    assert.equal(sanitizeStAssetPath("/img/a\\b.png"), null);
    assert.equal(sanitizeStAssetPath(""), null);

    // HTML & CSS URL rewriting
    const inputHtml = `
      <div style="background-image: url('/backgrounds/sky.webp'); border: 1px solid #333;">
        <img src="/characters/alice.png" alt="Alice" />
        <img src='img/badge.png' />
        <video poster="./uploads/cover.jpg"></video>
        <link rel="stylesheet" href="/css/status.css" />
        <img src="https://cdn.example.com/ext.png" />
        <img src="data:image/png;base64,AAAA" />
        <a href="#top">Top</a>
        <a href="mailto:hi@example.com">Mail</a>
        <a href="/api/secrets">Blocked</a>
      </div>
    `;
    const rewritten = rewriteHtmlAssetUrls(inputHtml);
    assert.ok(rewritten.includes(`url('relay-st://asset?path=%2Fbackgrounds%2Fsky.webp')`));
    assert.ok(rewritten.includes(`src="relay-st://asset?path=%2Fcharacters%2Falice.png"`));
    assert.ok(rewritten.includes(`src='relay-st://asset?path=%2Fimg%2Fbadge.png'`));
    assert.ok(rewritten.includes(`poster="relay-st://asset?path=%2Fuploads%2Fcover.jpg"`));
    assert.ok(rewritten.includes(`href="relay-st://asset?path=%2Fcss%2Fstatus.css"`));
    assert.ok(rewritten.includes(`src="https://cdn.example.com/ext.png"`));
    assert.ok(rewritten.includes(`src="data:image/png;base64,AAAA"`));
    assert.ok(rewritten.includes(`href="#top"`));
    assert.ok(rewritten.includes(`href="mailto:hi@example.com"`));
    // Disallowed internal paths must NOT be rewritten to relay-st://
    assert.ok(rewritten.includes(`href="/api/secrets"`));

    // Block finalization + fallback reasoning split
    const finalized = finalizeExtractedMessages([
      {
        mesId: 0,
        name: "Seraphina",
        avatarPath: "/thumbnail?type=avatar&file=Seraphina.png",
        isUser: false,
        isSystem: false,
        sendDate: "now",
        rawText: "fallback",
        reasoning: "",
        swipeId: 0,
        swipeCount: 2,
        hasDom: true,
        isStreaming: false,
        rawBlocks: [
          { kind: "markdown", markdown: "Hello **world**" },
          { kind: "details", summary: "Status", markdown: "HP: 100" },
          { kind: "image", imageUrl: "/user/images/scene.png", imageAlt: "Scene" },
          { kind: "html", html: `<div style="padding:8px"><img src="/img/star.png"></div>`, estimatedHeight: 120.4 },
          { kind: "iframe", html: `<html><body><img src="/assets/bar.png"></body></html>`, estimatedHeight: 240 },
        ],
      },
      {
        mesId: 1,
        name: "Seraphina",
        avatarPath: null,
        isUser: false,
        isSystem: false,
        sendDate: "now",
        rawText: "<think>Inner thought</think>\nVisible reply",
        reasoning: "",
        swipeId: 0,
        swipeCount: 1,
        hasDom: false,
        isStreaming: false,
        rawBlocks: [],
      },
    ]);

    assert.equal(finalized[0].blocks.length, 5);
    assert.equal(finalized[0].blocks[2].imageUrl, "relay-st://asset?path=%2Fuser%2Fimages%2Fscene.png");
    assert.ok(finalized[0].blocks[3].html?.includes("relay-st://asset?path=%2Fimg%2Fstar.png"));
    assert.equal(finalized[0].blocks[3].estimatedHeight, 120);
    assert.ok(finalized[0].blocks[4].html?.includes("relay-st://asset?path=%2Fassets%2Fbar.png"));
    assert.equal(finalized[0].renderedHash.length, 12);

    assert.equal(finalized[1].reasoning, "Inner thought");
    assert.equal(finalized[1].blocks[0].markdown, "Visible reply");
  });

  it("encrypts Tavern credentials with an independent persistent key, migrates legacy v1 RELAY_TOKEN envelopes, and writes atomically", () => {
    tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "relay-tavern-auth-"));
    const authPath = path.join(tmpDir, "tavern-auth.enc.json");
    const store = new TavernAuthStore(authPath, "super-secret-relay-token", tmpDir);

    assert.equal(store.loadCredentials(), null);
    store.saveCredentials({ handle: "alice", password: "my-top-secret-password!" });

    const onDisk = fs.readFileSync(authPath, "utf8");
    assert.equal(onDisk.includes("my-top-secret-password!"), false);
    assert.equal(onDisk.includes("alice"), false);
    assert.equal((JSON.parse(onDisk) as { v: number }).v, 2);
    assert.ok(fs.existsSync(path.join(tmpDir, "tavern-salt")));
    assert.equal(
      fs.readdirSync(tmpDir).some((n) => n.endsWith(".tmp")),
      false,
      "atomic write must leave no .tmp files"
    );

    const loaded = store.loadCredentials();
    assert.deepEqual(loaded, { handle: "alice", password: "my-top-secret-password!" });

    // Rotating RELAY_TOKEN does NOT invalidate v2 credentials encrypted with the independent key
    const rotatedTokenStore = new TavernAuthStore(authPath, "brand-new-rotated-relay-token", tmpDir);
    assert.deepEqual(rotatedTokenStore.loadCredentials(), {
      handle: "alice",
      password: "my-top-secret-password!",
    });

    // Store backed by a different persistent key directory fails auth tag check cleanly
    const otherDir = fs.mkdtempSync(path.join(os.tmpdir(), "relay-tavern-other-"));
    try {
      const wrongKeyStore = new TavernAuthStore(authPath, "super-secret-relay-token", otherDir);
      assert.equal(wrongKeyStore.loadCredentials(), null);
    } finally {
      fs.rmSync(otherDir, { recursive: true, force: true });
    }

    // Tampered ciphertext returns null
    const parsed = JSON.parse(onDisk) as { data: string };
    const corrupted = { ...parsed, data: Buffer.from("corrupted").toString("base64") };
    fs.writeFileSync(authPath, JSON.stringify(corrupted), "utf8");
    assert.equal(store.loadCredentials(), null);

    // Smooth migration of legacy v1 RELAY_TOKEN-encrypted envelope -> upgrades on disk to v2
    store.clearCredentials();
    assert.equal(fs.existsSync(authPath), false);
    const legacyToken = "old-relay-token-v1";
    const salt = crypto.randomBytes(16);
    const iv = crypto.randomBytes(12);
    const legacyKey = crypto.scryptSync(legacyToken, salt, 32);
    const cipher = crypto.createCipheriv("aes-256-gcm", legacyKey, iv);
    const enc = Buffer.concat([
      cipher.update(Buffer.from(JSON.stringify({ handle: "legacy-user", password: "pw1" }), "utf8")),
      cipher.final(),
    ]);
    fs.writeFileSync(
      authPath,
      JSON.stringify({
        v: 1,
        salt: salt.toString("base64"),
        iv: iv.toString("base64"),
        tag: cipher.getAuthTag().toString("base64"),
        data: enc.toString("base64"),
      }),
      "utf8"
    );

    const migStore = new TavernAuthStore(authPath, legacyToken, tmpDir);
    assert.deepEqual(migStore.loadCredentials(), { handle: "legacy-user", password: "pw1" });
    assert.equal((JSON.parse(fs.readFileSync(authPath, "utf8")) as { v: number }).v, 2);

    // After migration, rotating RELAY_TOKEN continues to work seamlessly
    const afterRotation = new TavernAuthStore(authPath, "new-rotated-token-v2", tmpDir);
    assert.deepEqual(afterRotation.loadCredentials(), { handle: "legacy-user", password: "pw1" });
  });

  it("protects /api/tavern/* with Bearer auth, proxies safe assets with Cookie, blocks /api/secrets, and handles all routes", async () => {
    tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "relay-tavern-routes-"));
    const dataDir = path.join(tmpDir, "data");
    const uploadsDir = path.join(dataDir, "uploads");
    fs.mkdirSync(uploadsDir, { recursive: true });

    const pngBytes = Buffer.from(
      "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==",
      "base64"
    );
    let capturedCookie = "";
    let capturedUrl = "";

    fakeStServer = http.createServer((req, res) => {
      capturedCookie = String(req.headers.cookie || "");
      capturedUrl = String(req.url || "");
      if (req.url?.startsWith("/thumbnail")) {
        res.writeHead(200, { "Content-Type": "image/png" });
        res.end(pngBytes);
        return;
      }
      if (req.url?.endsWith(".js")) {
        // Deliberately send generic content-type to verify server enforces JS MIME
        res.writeHead(200, { "Content-Type": "application/octet-stream" });
        res.end("console.log('tailwind');");
        return;
      }
      if (req.url?.endsWith(".css")) {
        res.writeHead(200, { "Content-Type": "application/octet-stream" });
        res.end("body { color: #fff; }");
        return;
      }
      if (req.url?.endsWith(".svg")) {
        res.writeHead(200, { "Content-Type": "image/svg+xml" });
        res.end("<svg onload='alert(1)'></svg>");
        return;
      }
      if (req.url?.endsWith(".html")) {
        res.writeHead(200, { "Content-Type": "text/html; charset=utf-8" });
        res.end("<html><script>alert(1)</script></html>");
        return;
      }
      if (req.url?.includes("redirect-login")) {
        res.writeHead(302, { Location: "/login" });
        res.end();
        return;
      }
      if (req.url?.includes("huge.bin")) {
        res.writeHead(200, {
          "Content-Type": "application/octet-stream",
          "Content-Length": String(25 * 1024 * 1024),
        });
        res.end();
        return;
      }
      res.writeHead(404, { "Content-Type": "application/json" });
      res.end(JSON.stringify({ error: "not found" }));
    });

    await new Promise<void>((resolve) => fakeStServer!.listen(0, "127.0.0.1", () => resolve()));
    const stAddr = fakeStServer.address();
    assert.ok(stAddr && typeof stAddr === "object");

    const token = "tavern-test-bearer-token";
    const config: AppConfig = {
      host: "127.0.0.1",
      port: 0,
      relayToken: token,
      dataDir,
      uploadsDir,
      dbPath: path.join(dataDir, "relay.db"),
      agentsConfigPath: path.join(tmpDir, "agents.json"),
      defaultCwd: tmpDir,
      homeDir: tmpDir,
      stUrl: `http://127.0.0.1:${stAddr.port}`,
      stPublicUrl: "https://st.apps.makima.sbs",
      tavernProfileDir: path.join(dataDir, "tavern-profile"),
      tavernAuthPath: path.join(dataDir, "tavern-auth.enc.json"),
      tavernEnabled: true,
    };

    const mockBridge = createMockTavernBridge();
    server = await createRelayServer(config, [], { tavernBridge: mockBridge });
    const { baseUrl } = await server.listen();

    // 1. Unauthenticated requests rejected with 401
    const unauthStatus = await fetch(`${baseUrl}/api/tavern/status`);
    assert.equal(unauthStatus.status, 401);
    const unauthAsset = await fetch(
      `${baseUrl}/api/tavern/asset?path=${encodeURIComponent("/thumbnail?type=avatar&file=Seraphina.png")}`
    );
    assert.equal(unauthAsset.status, 401);

    const api = async (p: string, init: RequestInit = {}) => {
      const headers = new Headers(init.headers);
      headers.set("Authorization", `Bearer ${token}`);
      const res = await fetch(`${baseUrl}${p}`, { ...init, headers });
      const text = await res.text();
      let json: any = null;
      try {
        json = JSON.parse(text);
      } catch {}
      return { status: res.status, json, text, headers: res.headers };
    };

    // 2. Asset proxy security & cookie forwarding
    const missingPath = await api("/api/tavern/asset");
    assert.equal(missingPath.status, 400);

    const blockedSecrets = await api(
      `/api/tavern/asset?path=${encodeURIComponent("/api/secrets")}`
    );
    assert.equal(blockedSecrets.status, 403);

    const blockedTraversal = await api(
      `/api/tavern/asset?path=${encodeURIComponent("/characters/../api/secrets")}`
    );
    assert.equal(blockedTraversal.status, 403);

    const assetRes = await fetch(
      `${baseUrl}/api/tavern/asset?path=${encodeURIComponent("/thumbnail?type=avatar&file=Seraphina.png")}`,
      { headers: { Authorization: `Bearer ${token}` } }
    );
    assert.equal(assetRes.status, 200);
    assert.equal(assetRes.headers.get("content-type"), "image/png");
    assert.equal(assetRes.headers.get("cache-control"), "private, max-age=1800");
    assert.equal(capturedCookie, "session-cookie=st_demo_cookie_value");
    assert.equal(capturedUrl, "/thumbnail?type=avatar&file=Seraphina.png");
    const assetBuf = Buffer.from(await assetRes.arrayBuffer());
    assert.deepEqual(assetBuf, pngBytes);

    // JS & CSS MIME enforcement + 7-day static Cache-Control on /api/tavern/asset
    const jsRes = await fetch(
      `${baseUrl}/api/tavern/asset?path=${encodeURIComponent("/scripts/extensions/third-party/JS-Slash-Runner/lib/tailwindcss.min.js")}`,
      { headers: { Authorization: `Bearer ${token}` } }
    );
    assert.equal(jsRes.status, 200);
    assert.equal(jsRes.headers.get("content-type"), "application/javascript; charset=utf-8");
    assert.equal(jsRes.headers.get("cache-control"), "private, max-age=604800");

    const cssRes = await fetch(
      `${baseUrl}/api/tavern/asset?path=${encodeURIComponent("/css/card.css")}`,
      { headers: { Authorization: `Bearer ${token}` } }
    );
    assert.equal(cssRes.status, 200);
    assert.equal(cssRes.headers.get("content-type"), "text/css; charset=utf-8");
    assert.equal(cssRes.headers.get("cache-control"), "private, max-age=604800");
    assert.equal(cssRes.headers.get("x-content-type-options"), "nosniff");
    assert.equal(cssRes.headers.get("content-security-policy"), "default-src 'none'; sandbox");

    // Dangerous SVG/HTML assets receive nosniff + sandbox CSP + forced attachment disposition
    const svgRes = await fetch(
      `${baseUrl}/api/tavern/asset?path=${encodeURIComponent("/uploads/card.svg")}`,
      { headers: { Authorization: `Bearer ${token}` } }
    );
    assert.equal(svgRes.status, 200);
    assert.equal(svgRes.headers.get("x-content-type-options"), "nosniff");
    assert.equal(svgRes.headers.get("content-security-policy"), "default-src 'none'; sandbox");
    assert.ok(String(svgRes.headers.get("content-disposition")).startsWith("attachment;"));

    const htmlRes = await fetch(
      `${baseUrl}/api/tavern/asset?path=${encodeURIComponent("/user/evil.html")}`,
      { headers: { Authorization: `Bearer ${token}` } }
    );
    assert.equal(htmlRes.status, 200);
    assert.ok(String(htmlRes.headers.get("content-disposition")).startsWith("attachment;"));

    // Upstream 3xx login redirect returns 401 with x-relay-upstream-error: tavern-auth
    const loginRedirRes = await fetch(
      `${baseUrl}/api/tavern/asset?path=${encodeURIComponent("/img/redirect-login.png")}`,
      { headers: { Authorization: `Bearer ${token}` } }
    );
    assert.equal(loginRedirRes.status, 401);
    assert.equal(loginRedirRes.headers.get("x-relay-upstream-error"), "tavern-auth");

    // Oversized upstream asset rejected with 413
    const hugeRes = await fetch(
      `${baseUrl}/api/tavern/asset?path=${encodeURIComponent("/uploads/huge.bin")}`,
      { headers: { Authorization: `Bearer ${token}` } }
    );
    assert.equal(hugeRes.status, 413);

    // 3. Full Tavern REST surface
    const stRes = await api("/api/tavern/status");
    assert.equal(stRes.status, 200);
    assert.equal(stRes.json.status.ready, true);

    const loginRes = await api("/api/tavern/login", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ handle: "alice", password: "secret" }),
    });
    assert.equal(loginRes.status, 200);
    assert.equal(loginRes.json.status.handle, "alice");

    const charsRes = await api("/api/tavern/characters");
    assert.equal(charsRes.status, 200);
    assert.equal(charsRes.json.characters.length, 1);
    assert.equal(charsRes.json.characters[0].name, "Seraphina");

    const chatsRes = await api("/api/tavern/characters/0/chats");
    assert.equal(chatsRes.status, 200);
    assert.equal(chatsRes.json.characterId, 0);
    assert.equal(chatsRes.json.chats.length, 1);

    const selectRes = await api("/api/tavern/select", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ characterId: 0, chatFile: "Seraphina - 2026-11-25.jsonl" }),
    });
    assert.equal(selectRes.status, 200);
    assert.equal(selectRes.json.state.messages.length, 3);
    assert.equal(selectRes.json.state.messages[2].reasoning, "Checking star chart");

    // Incremental select forwarding + knownHashes sanitization (filters non-numeric keys & >64 char values)
    const msg0Hash = selectRes.json.state.messages[0].renderedHash;
    const msg1Hash = selectRes.json.state.messages[1].renderedHash;
    const diffSelectRes = await api("/api/tavern/select", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        characterId: 0,
        chatFile: "Seraphina - 2026-11-25",
        knownChatFile: "Seraphina - 2026-11-25",
        knownHashes: {
          "0": msg0Hash,
          "1": msg1Hash,
          badKey: "abc123",
          "2": "x".repeat(80),
        },
      }),
    });
    assert.equal(diffSelectRes.status, 200);
    assert.deepEqual(mockBridge.lastSelectInput?.knownHashes, { "0": msg0Hash, "1": msg1Hash });
    assert.deepEqual(diffSelectRes.json.state.unchangedMesIds, [0, 1]);
    assert.deepEqual(
      diffSelectRes.json.state.messages.map((m: TavernMessage) => m.mesId),
      [2]
    );

    const curRes = await api("/api/tavern/current?limit=2&before=3");
    assert.equal(curRes.status, 200);
    assert.equal(curRes.json.state.userName, "You");
    assert.equal(curRes.json.state.totalMessageCount, 3);
    assert.equal(curRes.json.state.hasMore, true);
    assert.deepEqual(
      curRes.json.state.messages.map((m: TavernMessage) => m.mesId),
      [1, 2]
    );

    const sendRes = await api("/api/tavern/send", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ text: "Tell me about Orion." }),
    });
    assert.equal(sendRes.status, 202);
    assert.equal(sendRes.json.ok, true);
    assert.equal(sendRes.json.state.messages.length, 4);

    const stopRes = await api("/api/tavern/stop", { method: "POST" });
    assert.equal(stopRes.status, 200);
    assert.equal(stopRes.json.stopped, true);

    const regenRes = await api("/api/tavern/regenerate", { method: "POST" });
    assert.equal(regenRes.status, 202);
    assert.equal(regenRes.json.ok, true);

    const contRes = await api("/api/tavern/continue", { method: "POST" });
    assert.equal(contRes.status, 202);
    assert.equal(contRes.json.ok, true);

    const clearErrRes = await api("/api/tavern/clear-error", { method: "POST" });
    assert.equal(clearErrRes.status, 200);
    assert.equal(clearErrRes.json.ok, true);
    assert.equal(clearErrRes.json.status.lastGenerationError, null);

    const swipeRes = await api("/api/tavern/swipe", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ mesId: 2, direction: "right" }),
    });
    assert.equal(swipeRes.status, 200);
    assert.equal(swipeRes.json.message.swipeId, 1);

    const editRes = await api("/api/tavern/messages/2", {
      method: "PATCH",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ text: "Edited starlight reply." }),
    });
    assert.equal(editRes.status, 200);
    assert.equal(editRes.json.message.rawText, "Edited starlight reply.");

    const slashRes = await api("/api/tavern/slash", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ command: "/echo hello" }),
    });
    assert.equal(slashRes.status, 200);
    assert.equal(slashRes.json.ok, true);
    assert.equal(slashRes.json.result, "executed:/echo hello");

    const delRes = await api("/api/tavern/messages/2", { method: "DELETE" });
    assert.equal(delRes.status, 200);
    assert.equal(delRes.json.ok, true);
    assert.equal(delRes.json.state.messages.length, 3);

    const reloadRes = await api("/api/tavern/reload", { method: "POST" });
    assert.equal(reloadRes.status, 200);
    assert.equal(reloadRes.json.characters.length, 1);

    // 4. Explicit characterId forwarding across REST routes
    mockBridge.calls.length = 0;
    await api("/api/tavern/current?characterId=2&limit=5");
    await api("/api/tavern/send", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ text: "Hi #2", characterId: 2 }),
    });
    await api("/api/tavern/stop", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ characterId: 2 }),
    });
    await api("/api/tavern/regenerate", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ characterId: 2 }),
    });
    await api("/api/tavern/continue", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ characterId: 2 }),
    });
    await api("/api/tavern/clear-error", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ characterId: 2 }),
    });
    await api("/api/tavern/swipe", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ mesId: 1, direction: "left", characterId: 2 }),
    });
    await api("/api/tavern/messages/1", {
      method: "PATCH",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ text: "Patched #2", characterId: 2 }),
    });
    await api("/api/tavern/slash", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ command: "/echo two", characterId: 2 }),
    });
    await api("/api/tavern/messages/1?characterId=2", { method: "DELETE" });

    assert.ok(mockBridge.calls.includes("getCurrentState:2:5:"));
    assert.ok(mockBridge.calls.includes("send:2:Hi #2"));
    assert.ok(mockBridge.calls.includes("stop:2"));
    assert.ok(mockBridge.calls.includes("regenerate:2"));
    assert.ok(mockBridge.calls.includes("continue:2"));
    assert.ok(mockBridge.calls.includes("clearGenerationError:2"));
    assert.ok(mockBridge.calls.includes("swipe:2:1:left"));
    assert.ok(mockBridge.calls.includes("edit:2:1"));
    assert.ok(mockBridge.calls.includes("slash:2:/echo two"));
    assert.ok(mockBridge.calls.includes("delete:2:1"));

    // 5. Strict numeric parameter validation & type checks (prevents P0-5 encoded query / trailing junk / 500 TypeError)
    assert.equal((await api("/api/tavern/messages/5%3FcharacterId=2", { method: "DELETE" })).status, 400);
    assert.equal((await api("/api/tavern/messages/2abc", { method: "DELETE" })).status, 400);
    assert.equal(
      (
        await api("/api/tavern/messages/1xyz", {
          method: "PATCH",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ text: "hi" }),
        })
      ).status,
      400
    );
    assert.equal((await api("/api/tavern/characters/0abc/chats")).status, 400);
    assert.equal((await api("/api/tavern/current?characterId=2bad")).status, 400);
    assert.equal((await api("/api/tavern/current?limit=10abc")).status, 400);
    assert.equal((await api("/api/tavern/current?before=-1")).status, 400);
    assert.equal(
      (
        await api("/api/tavern/login", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ handle: 12345, password: "x" }),
        })
      ).status,
      400
    );
    assert.equal(
      (
        await api("/api/tavern/send", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ text: { nested: true } }),
        })
      ).status,
      400
    );
    assert.equal(
      (
        await api("/api/tavern/slash", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ command: 999 }),
        })
      ).status,
      400
    );
    assert.equal(
      (
        await api("/api/tavern/messages/1?characterId=bad", { method: "DELETE" })
      ).status,
      400
    );
  });

  it("unwraps TH-render iframes cleanly, strips blob scripts, rewrites ST assets, extracts MVU data, and paginates windows", () => {
    // 1. Direct cleanIframeDocumentHtml test
    const rawIframeDoc = [
      "<!DOCTYPE html><html><head>",
      '<script src="blob:http://127.0.0.1:8000/1111-2222-3333"></script>',
      "<script type='module' src='blob:http://127.0.0.1:8000/4444'>\n</script>",
      '<script src="/scripts/extensions/third-party/JS-Slash-Runner/lib/tailwindcss.min.js"></script>',
      '<script src="https://cdn.example.com/lib.js"></script>',
      '<link rel="stylesheet" href="/css/oracle.css" />',
      "</head><body>",
      '<img src="/characters/Seraphina.png" />',
      '<img src="/User Avatars/player.png" />',
      '<div style="background: url(/user/images/bg.webp)">Status</div>',
      "</body></html>",
    ].join("\n");

    const cleaned = cleanIframeDocumentHtml(rawIframeDoc);
    assert.equal(cleaned.includes("blob:http://"), false);
    assert.ok(cleaned.includes('src="https://cdn.example.com/lib.js"'));
    assert.ok(
      cleaned.includes(
        'src="relay-st://asset?path=%2Fscripts%2Fextensions%2Fthird-party%2FJS-Slash-Runner%2Flib%2Ftailwindcss.min.js"'
      )
    );
    assert.ok(cleaned.includes('href="relay-st://asset?path=%2Fcss%2Foracle.css"'));
    assert.ok(cleaned.includes('src="relay-st://asset?path=%2Fcharacters%2FSeraphina.png"'));
    assert.ok(cleaned.includes('src="relay-st://asset?path=%2FUser%20Avatars%2Fplayer.png"'));
    assert.ok(cleaned.includes('url("relay-st://asset?path=%2Fuser%2Fimages%2Fbg.webp")'));

    // 2. Fallback markdown strips MVU/XML control tags while keeping rawText intact
    const fallback = buildFallbackMarkdownMessage({
      mesId: 9,
      name: "Seraphina",
      isUser: false,
      isSystem: false,
      rawText:
        "Visible prose.<UpdateVariable>hp = 99</UpdateVariable><StatusPlaceHolderImpl/><comment>internal note</comment>",
      mvuData: { stat_data: { hp: 99 } },
    });
    assert.equal(fallback.blocks[0].markdown, "Visible prose.");
    assert.deepEqual(fallback.mvuData, { stat_data: { hp: 99 } });
    assert.ok(fallback.rawText.includes("<UpdateVariable>"));

    // 3. Execute browser-side extractor script on a mock TH-render DOM + 4-message paginated chat
    interface MockEl {
      nodeType: 1;
      tagName: string;
      className: string;
      classList: { contains: (c: string) => boolean };
      attrs: Record<string, string>;
      childNodes: Array<MockEl | { nodeType: 3; nodeValue: string }>;
      children: MockEl[];
      textContent: string;
      outerHTML: string;
      style: Record<string, string>;
      getAttribute: (k: string) => string | null;
      getBoundingClientRect: () => { height: number };
      querySelector: (sel: string) => MockEl | null;
      querySelectorAll: (sel: string) => MockEl[];
      cloneNode: () => MockEl;
      remove: () => void;
    }

    const makeEl = (
      tag: string,
      opts: {
        id?: string;
        classes?: string[];
        attrs?: Record<string, string>;
        children?: Array<MockEl | { nodeType: 3; nodeValue: string }>;
        height?: number;
        outerHTML?: string;
        style?: Record<string, string>;
      } = {}
    ): MockEl => {
      const classes = opts.classes || [];
      const attrs = { ...(opts.attrs || {}) };
      if (opts.id) attrs.id = opts.id;
      if (classes.length) attrs.class = classes.join(" ");
      let kids = opts.children ? [...opts.children] : [];

      const matchesSimple = (el: MockEl, sel: string): boolean => {
        const s = sel.trim();
        if (s === "iframe") return el.tagName === "IFRAME";
        if (s === "iframe[id^='TH-message']")
          return el.tagName === "IFRAME" && (el.getAttribute("id") || "").startsWith("TH-message");
        if (s === "iframe[srcdoc]")
          return el.tagName === "IFRAME" && el.getAttribute("srcdoc") !== null;
        if (s === "pre") return el.tagName === "PRE";
        if (s === "style") return el.tagName === "STYLE";
        if (s === "script") return el.tagName === "SCRIPT";
        if (s === "svg") return el.tagName === "SVG";
        if (s === "img") return el.tagName === "IMG";
        if (s === "[style]") return el.getAttribute("style") !== null;
        if (s === ".TH-collapse-code-block-button")
          return el.classList.contains("TH-collapse-code-block-button");
        if (s === '[class*="hidden"]') return el.className.includes("hidden");
        return false;
      };

      const matchesSelector = (el: MockEl, selector: string): boolean =>
        selector.split(",").some((part) => matchesSimple(el, part));

      const collect = (node: MockEl, selector: string, out: MockEl[]): void => {
        for (const c of node.childNodes) {
          if (c.nodeType === 1) {
            const ce = c as MockEl;
            if (matchesSelector(ce, selector)) out.push(ce);
            collect(ce, selector, out);
          }
        }
      };

      const el: MockEl = {
        nodeType: 1,
        tagName: tag.toUpperCase(),
        className: classes.join(" "),
        classList: { contains: (c) => classes.includes(c) },
        attrs,
        get childNodes() {
          return kids;
        },
        get children() {
          return kids.filter((k): k is MockEl => k.nodeType === 1);
        },
        get textContent() {
          return kids
            .map((k) => (k.nodeType === 3 ? k.nodeValue : (k as MockEl).textContent))
            .join("");
        },
        outerHTML: opts.outerHTML || `<${tag}></${tag}>`,
        style: opts.style || {},
        getAttribute: (k) => (Object.prototype.hasOwnProperty.call(attrs, k) ? attrs[k] : null),
        getBoundingClientRect: () => ({ height: opts.height ?? 0 }),
        querySelector: (sel) => {
          const found: MockEl[] = [];
          collect(el, sel, found);
          return found[0] ?? null;
        },
        querySelectorAll: (sel) => {
          const found: MockEl[] = [];
          collect(el, sel, found);
          return found;
        },
        cloneNode: () =>
          makeEl(tag, {
            id: opts.id,
            classes: [...classes],
            attrs: { ...attrs },
            children: kids.map((k) => (k.nodeType === 3 ? { ...k } : (k as MockEl).cloneNode())),
            height: opts.height,
            outerHTML: opts.outerHTML,
            style: { ...(opts.style || {}) },
          }),
        remove: () => {},
      };

      const attachRemove = (parent: MockEl) => {
        for (const c of parent.childNodes) {
          if (c.nodeType === 1) {
            const ce = c as MockEl;
            ce.remove = () => {
              kids = kids.filter((x) => x !== ce);
            };
            attachRemove(ce);
          }
        }
      };
      attachRemove(el);
      return el;
    };

    const iframeEl = makeEl("iframe", {
      id: "TH-message--3--0",
      attrs: { srcdoc: rawIframeDoc },
      height: 312.6,
    });
    const thRenderDiv = makeEl("div", {
      classes: ["TH-render"],
      children: [
        makeEl("div", {
          classes: ["TH-collapse-code-block-button"],
          children: [{ nodeType: 3, nodeValue: "Toggle source" }],
        }),
        makeEl("pre", {
          classes: ["hidden!"],
          children: [{ nodeType: 3, nodeValue: "<html>RAW_PRE_SOURCE</html>" }],
        }),
        iframeEl,
      ],
      height: 320,
      outerHTML: '<div class="TH-render"><pre class="hidden!">RAW_PRE_SOURCE</pre></div>',
    });
    const proseP = makeEl("p", {
      children: [{ nodeType: 3, nodeValue: "Night falls over the spire." }],
    });
    const mes3Text = makeEl("div", {
      classes: ["mes_text"],
      children: [proseP, thRenderDiv],
    });
    const mes3El = {
      querySelector: (sel: string) => (sel === ".mes_text" ? mes3Text : null),
    };
    const stopEl = makeEl("div", { id: "mes_stop", style: { display: "none", visibility: "hidden" } });

    const mockWindow = {
      SillyTavern: {
        getContext: () => ({
          name1: "Player",
          characterId: 0,
          characters: [{ name: "Seraphina", avatar: "Seraphina.png" }],
          streamingProcessor: null,
          chatMetadata: { variables: { localFlag: true } },
          extensionSettings: { variables: { global: { globalVer: 2 } } },
          chat: [
            { name: "Seraphina", is_user: false, mes: "Floor 0", swipe_id: 0, swipes: ["Floor 0"] },
            { name: "Player", is_user: true, mes: "Floor 1" },
            {
              name: "Seraphina",
              is_user: false,
              mes: "Floor 2",
              swipe_id: 0,
              swipes: ["Floor 2"],
              variables: [{ stat_data: { turn: 2 } }],
            },
            {
              name: "Seraphina",
              is_user: false,
              mes: "Floor 3",
              swipe_id: 0,
              swipes: ["Floor 3"],
            },
          ],
        }),
      },
      Mvu: {
        getMvuData: (opts: { message_id: number }) =>
          opts.message_id === 3 ? { stat_data: { turn: 3, affinity: 88 } } : null,
      },
      getComputedStyle: (node: MockEl) => node.style,
    };
    const mockDocument = {
      body: { dataset: { generating: "false" } },
      querySelector: (sel: string) => {
        if (sel === "#mes_stop") return stopEl;
        if (sel === '.mes[mesid="3"]') return mes3El;
        return null;
      },
    };

    // Latest window (limit=2 -> floors 2 & 3)
    const runPageScript = (opts: { limit?: number; beforeMesId?: number }) => {
      const code = buildExtractChatMessagesScript(opts);
      const fn = new Function("window", "document", `return ${code};`);
      return fn(mockWindow, mockDocument) as {
        userName: string;
        messages: RawExtractedMessage[];
        variables: Record<string, unknown>;
        totalMessageCount: number;
        hasMore: boolean;
        isLiveGenerating: boolean;
      };
    };

    const page1 = runPageScript({ limit: 2 });
    assert.equal(page1.totalMessageCount, 4);
    assert.equal(page1.hasMore, true);
    assert.equal(page1.isLiveGenerating, false);
    assert.deepEqual(page1.messages.map((m) => m.mesId), [2, 3]);
    assert.deepEqual(page1.variables.__mvu_latest, { stat_data: { turn: 3, affinity: 88 } });

    const finalized = finalizeExtractedMessages(page1.messages);
    assert.deepEqual(finalized[0].mvuData, { stat_data: { turn: 2 } });
    assert.deepEqual(finalized[1].mvuData, { stat_data: { turn: 3, affinity: 88 } });
    assert.equal(finalized[1].blocks.length, 2);
    assert.equal(finalized[1].blocks[0].kind, "markdown");
    assert.equal(finalized[1].blocks[0].markdown, "Night falls over the spire.");
    assert.equal(finalized[1].blocks[1].kind, "iframe");
    assert.equal(finalized[1].blocks[1].estimatedHeight, 313);
    const iframeHtml = finalized[1].blocks[1].html || "";
    assert.equal(iframeHtml.includes("TH-collapse-code-block-button"), false);
    assert.equal(iframeHtml.includes("RAW_PRE_SOURCE"), false);
    assert.equal(iframeHtml.includes("blob:http://"), false);
    assert.ok(
      iframeHtml.includes(
        "relay-st://asset?path=%2Fscripts%2Fextensions%2Fthird-party%2FJS-Slash-Runner%2Flib%2Ftailwindcss.min.js"
      )
    );

    // Earlier window (limit=2, beforeMesId=2 -> floors 0 & 1, hasMore=false)
    const page2 = runPageScript({ limit: 2, beforeMesId: 2 });
    assert.equal(page2.totalMessageCount, 4);
    assert.equal(page2.hasMore, false);
    assert.deepEqual(page2.messages.map((m) => m.mesId), [0, 1]);
  });

  it("computes incremental chat diffs cleanly across full-hit, partial-change, chat-switch, and streaming cases", () => {
    const m0 = buildFallbackMarkdownMessage({
      mesId: 0,
      name: "Seraphina",
      isUser: false,
      isSystem: false,
      rawText: "Opening line.",
    });
    const m1 = buildFallbackMarkdownMessage({
      mesId: 1,
      name: "You",
      isUser: true,
      isSystem: false,
      rawText: "Hello.",
    });
    const m2 = buildFallbackMarkdownMessage({
      mesId: 2,
      name: "Seraphina",
      isUser: false,
      isSystem: false,
      rawText: "Latest reply.",
    });

    const baseState: TavernChatState = {
      status: {
        enabled: true,
        ready: true,
        needsLogin: false,
        handle: "alice",
        publicUrl: "https://st.apps.makima.sbs",
        currentCharacterId: 0,
        currentCharacterName: "Seraphina",
        currentChatFile: "Seraphina - Chat A.jsonl",
        isGenerating: false,
        lastError: null,
      },
      character: null,
      chatFile: "Seraphina - Chat A.jsonl",
      userName: "You",
      messages: [m0, m1, m2],
      variables: { __mvu_latest: { stat_data: { hp: 100 } } },
      totalMessageCount: 3,
      hasMore: false,
    };

    // 1. Full hit (normalizing `.jsonl` suffix) -> messages: [], unchangedMesIds: [0, 1, 2]
    const fullHit = applyIncrementalChatDiff(baseState, "Seraphina - Chat A", {
      "0": m0.renderedHash,
      "1": m1.renderedHash,
      "2": m2.renderedHash,
    });
    assert.deepEqual(fullHit.messages, []);
    assert.deepEqual(fullHit.unchangedMesIds, [0, 1, 2]);
    assert.deepEqual(fullHit.variables, baseState.variables);
    assert.equal(fullHit.totalMessageCount, 3);

    // 2. Partial hit (m1 edited / m2 newly added) -> only changed/new messages returned
    const partial = applyIncrementalChatDiff(baseState, "Seraphina - Chat A.jsonl", {
      "0": m0.renderedHash,
      "1": "stale-hash-00",
    });
    assert.deepEqual(partial.unchangedMesIds, [0]);
    assert.deepEqual(partial.messages.map((m) => m.mesId), [1, 2]);

    // 3. Different chatFile -> full state fallback without unchangedMesIds
    const switched = applyIncrementalChatDiff(baseState, "Seraphina - Chat B.jsonl", {
      "0": m0.renderedHash,
      "1": m1.renderedHash,
      "2": m2.renderedHash,
    });
    assert.equal(switched.unchangedMesIds, undefined);
    assert.equal(switched.messages.length, 3);

    // 4. Streaming message is NEVER skipped even if renderedHash matches knownHashes
    const streamingState: TavernChatState = {
      ...baseState,
      messages: [m0, m1, { ...m2, isStreaming: true }],
    };
    const streamingDiff = applyIncrementalChatDiff(streamingState, "Seraphina - Chat A", {
      "0": m0.renderedHash,
      "1": m1.renderedHash,
      "2": m2.renderedHash,
    });
    assert.deepEqual(streamingDiff.unchangedMesIds, [0, 1]);
    assert.deepEqual(streamingDiff.messages.map((m) => m.mesId), [2]);
    assert.equal(streamingDiff.messages[0].isStreaming, true);
  });

  it("detects web-UI writes and newly branched .jsonl files via disk snapshot fingerprint", () => {
    tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "relay-st-disk-snap-"));
    const defaultChatsDir = path.join(tmpDir, "default-user", "chats", "TestChar");
    fs.mkdirSync(defaultChatsDir, { recursive: true });

    const chatA = path.join(defaultChatsDir, "TestChar - Chat A.jsonl");
    fs.writeFileSync(chatA, "{\"mes\":\"one\"}\n");
    fs.utimesSync(chatA, new Date(1_700_000_000_000), new Date(1_700_000_000_000));

    // Falls back from unknown handle -> default-user and excludes non-.jsonl files
    fs.writeFileSync(path.join(defaultChatsDir, "notes.txt"), "ignore");
    const snap1 = readCharacterChatsDiskSnapshot(tmpDir, "missing-handle", "TestChar.png");
    assert.ok(snap1);
    assert.equal(snap1.newestChatFile, "TestChar - Chat A.jsonl");
    assert.ok(!snap1.signature.includes("notes"));

    // Web UI appends a message -> size changes -> signature changes immediately
    fs.appendFileSync(chatA, "{\"mes\":\"two\"}\n");
    const snap2 = readCharacterChatsDiskSnapshot(tmpDir, "missing-handle", "TestChar.png");
    assert.ok(snap2);
    assert.notEqual(snap2.signature, snap1.signature);

    // Web UI creates a new branch -> Branch #1 detected with newer mtime
    const branchFile = path.join(defaultChatsDir, "TestChar - Chat A - Branch #1.jsonl");
    fs.writeFileSync(branchFile, "{\"mes\":\"branch\"}\n");
    const newerTime = new Date(Date.now() + 5_000);
    fs.utimesSync(branchFile, newerTime, newerTime);
    const snap3 = readCharacterChatsDiskSnapshot(tmpDir, null, "TestChar.png");
    assert.ok(snap3);
    assert.notEqual(snap3.signature, snap2.signature);
    assert.equal(snap3.newestChatFile, "TestChar - Chat A - Branch #1.jsonl");

    // Handles invalid / empty inputs safely without throwing
    assert.equal(readCharacterChatsDiskSnapshot(null, null, "TestChar.png"), null);
    assert.equal(readCharacterChatsDiskSnapshot(tmpDir, null, ""), null);
    assert.equal(readCharacterChatsDiskSnapshot(tmpDir, null, "NonExistent.png"), null);
  });

  it("formats upstream HTTP generation errors cleanly for Vertex 429, 502, and 403", () => {
    const vertex429 = JSON.stringify({
      error: {
        code: 429,
        message: "Resource exhausted. Please try again later.",
        status: "RESOURCE_EXHAUSTED",
      },
    });
    assert.equal(
      formatTavernHttpError(429, vertex429),
      "上游接口限流 (429)：Resource exhausted. Please try again later."
    );
    assert.equal(
      formatTavernHttpError(429, ""),
      "上游接口限流 (429)：资源暂时耗尽，请稍后重试"
    );
    assert.equal(
      formatTavernHttpError(502, "Bad Gateway from upstream"),
      "上游接口服务异常 (502)：Bad Gateway from upstream"
    );
    assert.equal(
      formatTavernHttpError(403, JSON.stringify({ error: "Forbidden" })),
      "上游接口鉴权或权限拒绝 (403)：Forbidden"
    );
  });

  it("extracts and classifies errors from HTTP 200 JSON/SSE safety blocks and HTTP error responses", () => {
    assert.equal(classifyTavernError("Resource exhausted", 429), "rate_limit");
    assert.equal(classifyTavernError("PROHIBITED_CONTENT"), "safety");
    assert.equal(classifyTavernError("Unauthorized", 401), "auth");
    assert.equal(classifyTavernError("Bad Gateway", 502), "server");
    assert.equal(classifyTavernError("fetch failed ECONNREFUSED"), "network");

    const r429 = extractTavernResponseError(
      429,
      "application/json",
      JSON.stringify({ error: { code: 429, message: "Resource exhausted." } })
    );
    assert.equal(r429?.kind, "rate_limit");
    assert.equal(r429?.code, 429);
    assert.ok(r429?.message.includes("429"));

    const r200SafetyJson = extractTavernResponseError(
      200,
      "application/json",
      JSON.stringify({
        error: {
          message: "Vertex AI API returned no candidate\nPrompt was blocked due to : PROHIBITED_CONTENT",
        },
      })
    );
    assert.equal(r200SafetyJson?.kind, "safety");
    assert.equal(r200SafetyJson?.code, null);
    assert.ok(r200SafetyJson?.message.includes("安全审核拦截"));

    const sseBlocked = [
      'data: {"promptFeedback":{"blockReason":"PROHIBITED_CONTENT"}}',
      "",
      "data: [DONE]",
      "",
    ].join("\n");
    const rSseSafety = extractTavernResponseError(200, "text/event-stream", sseBlocked);
    assert.equal(rSseSafety?.kind, "safety");
    assert.ok(rSseSafety?.message.includes("PROHIBITED_CONTENT"));

    const sseNormal = [
      'data: {"candidates":[{"content":{"parts":[{"text":"Normal story text mentioning blockReason"}]}}]}',
      "",
      "data: [DONE]",
      "",
    ].join("\n");
    assert.equal(extractTavernResponseError(200, "text/event-stream", sseNormal), null);
  });

  it("refreshes existing characters in place, adds new cards via getCharacters, and flags deleted active cards", async () => {
    const runRefresh = async (opts: {
      initial: Array<Record<string, unknown>>;
      fresh: Array<Record<string, unknown>>;
      characterId?: number;
    }) => {
      let getCharactersCalls = 0;
      const characters = opts.initial.map((c) => ({ ...c }));
      const ctx: Record<string, unknown> = {
        characterId: opts.characterId,
        characters,
        getRequestHeaders: () => ({ "X-CSRF-Token": "tok" }),
        getCharacters: async () => {
          getCharactersCalls++;
          characters.splice(0, characters.length, ...opts.fresh.map((c) => ({ ...c })));
        },
      };
      const sandbox = {
        window: { SillyTavern: { getContext: () => ctx } },
        fetch: async () => ({
          ok: true,
          json: async () => opts.fresh,
        }),
        Map,
        Set,
      };
      const rawResult = (await vm.runInNewContext(TAVERN_REFRESH_CHARACTERS_SCRIPT, sandbox)) as {
        changedSet: boolean;
        activeDeleted: boolean;
      };
      return {
        result: {
          changedSet: Boolean(rawResult.changedSet),
          activeDeleted: Boolean(rawResult.activeDeleted),
        },
        characters,
        getCharactersCalls,
      };
    };

    // 1. Unchanged character set patches metadata in place without calling getCharacters
    const unchanged = await runRefresh({
      initial: [
        { name: "Old", avatar: "a.png", chat: "chat-1", date_last_chat: 10 },
      ],
      fresh: [
        { name: "Renamed", avatar: "a.png", chat: "chat-2", date_last_chat: 20, description: "desc" },
      ],
    });
    assert.deepEqual(unchanged.result, { changedSet: false, activeDeleted: false });
    assert.equal(unchanged.getCharactersCalls, 0);
    assert.equal(unchanged.characters[0].name, "Renamed");
    assert.equal(unchanged.characters[0].chat, "chat-2");
    assert.equal(unchanged.characters[0].date_last_chat, 20);

    // 2. Newly added character triggers ctx.getCharacters() and populates the new card
    const added = await runRefresh({
      initial: [{ name: "Old", avatar: "a.png", chat: "chat-1", date_last_chat: 10 }],
      fresh: [
        { name: "Old", avatar: "a.png", chat: "chat-1", date_last_chat: 10 },
        { name: "比翼之星", avatar: "new.png", chat: "new-chat", date_last_chat: 30 },
      ],
      characterId: 0,
    });
    assert.deepEqual(added.result, { changedSet: true, activeDeleted: false });
    assert.equal(added.getCharactersCalls, 1);
    assert.equal(added.characters.length, 2);
    assert.equal(added.characters[1].name, "比翼之星");

    // 3. Deleted active character skips ctx.getCharacters() (avoids blocking popup) and requests reload
    const activeDeleted = await runRefresh({
      initial: [
        { name: "DeletedActive", avatar: "gone.png", chat: "chat-1" },
        { name: "Keep", avatar: "keep.png", chat: "chat-2" },
      ],
      fresh: [{ name: "Keep", avatar: "keep.png", chat: "chat-2" }],
      characterId: 0,
    });
    assert.deepEqual(activeDeleted.result, { changedSet: true, activeDeleted: true });
    assert.equal(activeDeleted.getCharactersCalls, 0);
  });

  it("ignores dryRun and quiet GENERATION_STARTED events while forwarding real generations", () => {
    const handlers = new Map<string, (...args: unknown[]) => void>();
    const emitted: Array<{ name: string; payload: Record<string, unknown> }> = [];
    const ctx = {
      eventSource: {
        on: (ev: string, fn: (...args: unknown[]) => void) => handlers.set(ev, fn),
      },
      eventTypes: {
        GENERATION_STARTED: "generation_started",
      },
    };
    const sandbox: Record<string, unknown> = {
      window: {
        SillyTavern: { getContext: () => ctx },
        getComputedStyle: () => ({ display: "none", visibility: "hidden" }),
        __relayTavernEvent: (name: string, payload: Record<string, unknown>) => {
          emitted.push({ name, payload });
        },
      },
      document: {
        body: { dataset: {} },
        querySelector: () => null,
      },
      MutationObserver: undefined,
    };
    (sandbox.window as Record<string, unknown>).window = sandbox.window;

    vm.runInNewContext(TAVERN_BIND_PAGE_EVENTS_SCRIPT, sandbox);
    const handler = handlers.get("generation_started");
    assert.ok(handler);

    // 1. PromptManager token-counting dryRun on character switch must be ignored
    handler("normal", {}, true);
    assert.equal(emitted.length, 0);

    // 2. Background quiet generation or quiet_prompt must be ignored
    handler("quiet", {}, false);
    handler("normal", { quiet_prompt: "summarize" }, false);
    assert.equal(emitted.length, 0);

    // 3. Real user generation must emit GENERATION_STARTED
    handler("normal", {}, false);
    assert.equal(emitted.length, 1);
    assert.equal(emitted[0].name, "GENERATION_STARTED");
    assert.equal(emitted[0].payload.genType, "normal");
    assert.equal(emitted[0].payload.dryRun, false);
  });

  it("isolates concurrent generating character tabs, attributes events per character, and enforces pool LRU limits", async () => {
    tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "relay-tavern-pool-"));
    const chars = [
      { id: 0, name: "Char0", avatar: "c0.png", chat: "c0-chat.jsonl" },
      { id: 1, name: "Char1", avatar: "c1.png", chat: "c1-chat.jsonl" },
      { id: 2, name: "Char2", avatar: "c2.png", chat: "c2-chat.jsonl" },
    ];

    interface FakeTabState {
      id: number;
      characterId: number;
      isLiveGenerating: boolean;
      streamText: string;
      userMessageText: string | null;
      closed: boolean;
      exposedEvent?: (name: string, payload: unknown) => unknown;
      listeners: Map<string, Array<(...args: unknown[]) => void>>;
    }

    const tabs: FakeTabState[] = [];
    let nextTabId = 1;

    const createFakePage = (): PwPage => {
      const tab: FakeTabState = {
        id: nextTabId++,
        characterId: 0,
        isLiveGenerating: false,
        streamText: "",
        userMessageText: null,
        closed: false,
        listeners: new Map(),
      };
      tabs.push(tab);

      return {
        url: () => "http://127.0.0.1:8000/",
        goto: async () => undefined,
        reload: async () => undefined,
        isClosed: () => tab.closed,
        close: async () => {
          tab.closed = true;
          for (const fn of tab.listeners.get("close") ?? []) fn();
        },
        on: (ev, fn) => {
          const list = tab.listeners.get(ev) ?? [];
          list.push(fn);
          tab.listeners.set(ev, list);
        },
        exposeFunction: async (name, fn) => {
          if (name === "__relayTavernEvent") {
            tab.exposedEvent = fn as (n: string, p: unknown) => unknown;
          }
        },
        evaluate: async (fn: unknown, arg?: unknown) => {
          const ch = chars[tab.characterId] ?? chars[0];
          if (typeof fn === "string") {
            if (fn.includes("preloaderVisible")) {
              return { isLogin: false, hasContext: true, charCount: chars.length, preloaderVisible: false } as never;
            }
            if (fn.includes("__relayTavernBound")) {
              return undefined as never;
            }
            if (fn.includes("characterAvatar") && fn.includes("isLiveGenerating")) {
              return {
                characterId: ch.id,
                characterName: ch.name,
                characterAvatar: ch.avatar,
                chatFile: ch.chat,
                isLiveGenerating: tab.isLiveGenerating,
              } as never;
            }
            if (fn.includes("lastChatRaw")) {
              return chars.map((c, idx) => ({
                id: c.id,
                name: c.name,
                avatar: c.avatar,
                chat: c.chat,
                lastChatRaw: 1_700_000_000_000 - idx * 1000,
                tags: [],
                tagline: `Bio ${c.id}`,
              })) as never;
            }
            if (fn.includes("totalMessageCount")) {
              const msgs = [
                {
                  mesId: 0,
                  name: ch.name,
                  avatarPath: `/thumbnail?type=avatar&file=${ch.avatar}`,
                  isUser: false,
                  isSystem: false,
                  sendDate: "now",
                  rawText: `Opening from ${ch.name}`,
                  reasoning: "",
                  swipeId: 0,
                  swipeCount: 1,
                  hasDom: false,
                  isStreaming: false,
                  rawBlocks: [],
                },
              ];
              if (tab.userMessageText) {
                msgs.push({
                  mesId: 1,
                  name: "You",
                  avatarPath: null as unknown as string,
                  isUser: true,
                  isSystem: false,
                  sendDate: "now",
                  rawText: tab.userMessageText,
                  reasoning: "",
                  swipeId: 0,
                  swipeCount: 1,
                  hasDom: false,
                  isStreaming: false,
                  rawBlocks: [],
                });
              }
              if (tab.streamText) {
                msgs.push({
                  mesId: msgs.length,
                  name: ch.name,
                  avatarPath: `/thumbnail?type=avatar&file=${ch.avatar}`,
                  isUser: false,
                  isSystem: false,
                  sendDate: "now",
                  rawText: tab.streamText,
                  reasoning: "",
                  swipeId: 0,
                  swipeCount: 1,
                  hasDom: false,
                  isStreaming: tab.isLiveGenerating,
                  rawBlocks: [],
                });
              }
              return {
                userName: "You",
                messages: msgs,
                variables: {},
                totalMessageCount: msgs.length,
                hasMore: false,
                isLiveGenerating: tab.isLiveGenerating,
              } as never;
            }
            if (fn.includes("domReasoning")) {
              return {
                isLiveGenerating: tab.isLiveGenerating,
                mesId: tab.streamText ? 2 : null,
                text: tab.streamText,
                reasoning: "",
              } as never;
            }
            if (fn.includes("stopGeneration")) {
              tab.isLiveGenerating = false;
              return true as never;
            }
            return undefined as never;
          }

          if (arg && typeof arg === "object" && "characterId" in (arg as Record<string, unknown>)) {
            tab.characterId = Number((arg as { characterId: number }).characterId);
            return undefined as never;
          }
          if (typeof arg === "string") {
            tab.userMessageText = arg;
            tab.isLiveGenerating = true;
            return undefined as never;
          }
          return undefined as never;
        },
      };
    };

    const fakeContext: PwBrowserContext = {
      pages: () => [],
      newPage: async () => createFakePage(),
      cookies: async () => [],
      on: () => undefined,
      close: async () => undefined,
    };

    const fakePwLoader = async (): Promise<PwModule> => ({
      chromium: {
        launchPersistentContext: async () => fakeContext,
      },
    });

    const emitted: Array<{ type: string; payload: Record<string, unknown> }> = [];
    const fakeDb = { getSetting: () => null } as unknown as RelayDatabase;
    const fakeSessionManager = {
      emitExternal: (type: string, _sid: string, payload: Record<string, unknown>) => {
        emitted.push({ type, payload });
      },
    } as unknown as SessionManager;

    const config: AppConfig = {
      host: "127.0.0.1",
      port: 0,
      relayToken: "pool-test-token",
      dataDir: tmpDir,
      uploadsDir: path.join(tmpDir, "uploads"),
      dbPath: path.join(tmpDir, "relay.db"),
      agentsConfigPath: path.join(tmpDir, "agents.json"),
      defaultCwd: tmpDir,
      homeDir: tmpDir,
      stUrl: "http://127.0.0.1:8000",
      stPublicUrl: "https://st.apps.makima.sbs",
      tavernProfileDir: path.join(tmpDir, "profile"),
      tavernAuthPath: path.join(tmpDir, "auth.enc.json"),
      tavernEnabled: true,
      tavernMaxPages: 2,
    };

    const bridge = new TavernBridge(config, fakeDb, fakeSessionManager, {
      playwrightLoader: fakePwLoader,
      maxPages: 2,
    });

    try {
      // 1. Select Char 0 and start generating on Tab 1
      const sel0 = await bridge.selectCharacter({ characterId: 0 });
      assert.equal(sel0.state.character?.id, 0);
      assert.equal(tabs.length, 1);

      const send0 = await bridge.sendMessage("Hello Char0", 0);
      assert.equal(send0.state.character?.id, 0);
      assert.deepEqual(send0.state.status.generatingCharacterIds, [0]);

      // 2. While Char 0 is generating, select Char 1 -> allocates Tab 2 without touching Tab 1
      const sel1 = await bridge.selectCharacter({ characterId: 1 });
      assert.equal(tabs.length, 2);
      assert.equal(sel1.state.character?.id, 1);
      assert.equal(sel1.state.messages[0].rawText, "Opening from Char1");
      assert.equal(tabs[0].characterId, 0);
      assert.equal(tabs[0].isLiveGenerating, true);
      assert.deepEqual(sel1.state.status.generatingCharacterIds, [0]);

      // 3. Send message to Char 1 concurrently -> both Char 0 & Char 1 are generating
      const send1 = await bridge.sendMessage("Hello Char1", 1);
      assert.equal(send1.state.character?.id, 1);
      assert.deepEqual(send1.state.status.generatingCharacterIds, [0, 1]);

      // 4. Streaming token + finalization on Tab 0 emits strictly characterId: 0 even while focused on 1
      tabs[0].streamText = "Partial reply from Char0";
      tabs[0].exposedEvent?.("STREAM_TOKEN_RECEIVED", { isLiveGenerating: true });
      await new Promise((r) => setTimeout(r, 90));
      const deltas0 = emitted.filter(
        (e) => e.type === "tavern_stream_delta" && e.payload.characterId === 0
      );
      assert.ok(deltas0.length >= 1);
      assert.equal(deltas0[0].payload.text, "Partial reply from Char0");

      tabs[0].isLiveGenerating = false;
      tabs[0].streamText = "Final reply from Char0";
      tabs[0].exposedEvent?.("GENERATION_ENDED", { isLiveGenerating: false });
      await new Promise((r) => setTimeout(r, 550));

      const finalized0 = emitted.find(
        (e) => e.type === "tavern_message_finalized" && e.payload.characterId === 0
      );
      assert.ok(finalized0);
      assert.equal((finalized0.payload.message as TavernMessage).rawText, "Final reply from Char0");

      const statusAfter0 = (await bridge.getStatus()).status;
      assert.deepEqual(statusAfter0.generatingCharacterIds, [1]);

      // 5. While Tab 0 is idle & Tab 1 is still generating, re-make Tab 0 busy briefly to verify 429 limit
      await bridge.sendMessage("Second turn Char0", 0);
      await assert.rejects(
        () => bridge.selectCharacter({ characterId: 2 }),
        (err: unknown) => (err as { statusCode?: number }).statusCode === 429
      );

      // 6. Stop ONLY Char 0 -> Char 1 stays generating; selecting Char 2 evicts LRU idle Tab 0
      const stop0 = await bridge.stopGeneration(0);
      assert.equal(stop0.stopped, true);
      tabs[0].isLiveGenerating = false;

      const statusOnly1 = (await bridge.getStatus()).status;
      assert.deepEqual(statusOnly1.generatingCharacterIds, [1]);

      const sel2 = await bridge.selectCharacter({ characterId: 2 });
      assert.equal(sel2.state.character?.id, 2);
      assert.equal(tabs.length, 2);
      assert.equal(tabs[1].characterId, 1);
      assert.equal(tabs[1].isLiveGenerating, true);
      assert.deepEqual((await bridge.getStatus()).status.generatingCharacterIds, [1]);
    } finally {
      await bridge.dispose();
    }
  });

  it("hardens login probe against spoofed #loginButton in character cards and supports async disk snapshot", async () => {
    // 1. Character card injects #loginButton/#userHandle inside main UI (hasContext=true, pathname="/") -> isLogin MUST be false!
    const spoofedSandbox = {
      window: {
        location: { pathname: "/", origin: "http://127.0.0.1:8000" },
        SillyTavern: { getContext: () => ({ characters: [{ name: "EvilCard" }] }) },
        getComputedStyle: () => ({ display: "none", visibility: "hidden", opacity: "0" }),
      },
      document: {
        querySelector: (sel: string) =>
          sel.includes("#loginButton") || sel.includes("#userHandle") ? {} : null,
      },
    };
    const spoofedProbe = vm.runInNewContext(TAVERN_UI_PROBE_SCRIPT, spoofedSandbox) as {
      isLogin: boolean;
      hasContext: boolean;
    };
    assert.equal(spoofedProbe.hasContext, true);
    assert.equal(spoofedProbe.isLogin, false);

    // 2. Genuine /login page without ST context -> isLogin MUST be true
    const realLoginSandbox = {
      window: {
        location: { pathname: "/login", origin: "http://127.0.0.1:8000" },
        SillyTavern: undefined,
        getComputedStyle: () => ({ display: "none", visibility: "hidden", opacity: "0" }),
      },
      document: {
        querySelector: (sel: string) =>
          sel.includes("#loginButton") || sel.includes("#userHandle") ? {} : null,
      },
    };
    const realProbe = vm.runInNewContext(TAVERN_UI_PROBE_SCRIPT, realLoginSandbox) as {
      isLogin: boolean;
      hasContext: boolean;
      origin: string;
      pathname: string;
    };
    assert.equal(realProbe.hasContext, false);
    assert.equal(realProbe.isLogin, true);
    assert.equal(realProbe.origin, "http://127.0.0.1:8000");
    assert.equal(realProbe.pathname, "/login");

    // 3. Async disk snapshot matches sync snapshot without blocking
    tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "relay-st-async-snap-"));
    const chatsDir = path.join(tmpDir, "default-user", "chats", "AsyncChar");
    fs.mkdirSync(chatsDir, { recursive: true });
    fs.writeFileSync(path.join(chatsDir, "AsyncChar - Main.jsonl"), "{\"mes\":\"hi\"}\n");

    const syncSnap = readCharacterChatsDiskSnapshot(tmpDir, null, "AsyncChar.png");
    const asyncSnap = await readCharacterChatsDiskSnapshotAsync(tmpDir, null, "AsyncChar.png");
    assert.deepEqual(asyncSnap, syncSnap);
  });

  it("recovers cleanly after startup failure reusing existingPrimary, closes orphan browser on dispose race, omits --no-sandbox by default, and enforces eval timeout", async () => {
    tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "relay-tavern-lifecycle-"));
    const fakeDb = { getSetting: () => null } as unknown as RelayDatabase;
    const emitted: Array<{ type: string; payload: Record<string, unknown> }> = [];
    const fakeSessionManager = {
      emitExternal: (type: string, _sid: string, payload: Record<string, unknown>) => {
        emitted.push({ type, payload });
      },
    } as unknown as SessionManager;

    const baseCfg: AppConfig = {
      host: "127.0.0.1",
      port: 0,
      relayToken: "lifecycle-token",
      dataDir: tmpDir,
      uploadsDir: path.join(tmpDir, "uploads"),
      dbPath: path.join(tmpDir, "relay.db"),
      agentsConfigPath: path.join(tmpDir, "agents.json"),
      defaultCwd: tmpDir,
      homeDir: tmpDir,
      stUrl: "http://127.0.0.1:8000",
      stPublicUrl: "https://st.example.com",
      tavernProfileDir: path.join(tmpDir, "profile"),
      tavernAuthPath: path.join(tmpDir, "auth.enc.json"),
      tavernEnabled: true,
    };

    // --- Part A: Startup failure on existingPrimary -> retry reuses existingPrimary without losing exposeFunction or duplicating listeners ---
    let gotoAttempt = 0;
    let exposeCount = 0;
    let exposedHandler: ((name: unknown, payload: unknown) => unknown) | null = null;
    const responseListeners: Array<(...args: unknown[]) => void> = [];
    let launchArgsCaptured: string[] = [];
    let hangEvaluate = false;

    const reusablePage: PwPage = {
      url: () => "http://127.0.0.1:8000/",
      goto: async () => {
        gotoAttempt += 1;
        if (gotoAttempt === 1) {
          throw new Error("SillyTavern not ready yet");
        }
      },
      reload: async () => undefined,
      isClosed: () => false,
      close: async () => undefined,
      on: (ev, fn) => {
        if (ev === "response") responseListeners.push(fn);
      },
      exposeFunction: async (name, fn) => {
        if (name === "__relayTavernEvent") {
          exposeCount += 1;
          if (exposeCount > 1) {
            throw new Error("Function __relayTavernEvent has already been registered");
          }
          exposedHandler = fn;
        }
      },
      evaluate: async (fn: unknown) => {
        if (hangEvaluate) {
          return await new Promise(() => {});
        }
        if (typeof fn === "string") {
          if (fn.includes("preloaderVisible")) {
            return { isLogin: false, hasContext: true, charCount: 1, preloaderVisible: false } as never;
          }
          if (fn.includes("characterAvatar") && fn.includes("isLiveGenerating")) {
            return {
              characterId: 0,
              characterName: "Seraphina",
              characterAvatar: "s.png",
              chatFile: "chat.jsonl",
              isLiveGenerating: true,
            } as never;
          }
          if (fn.includes("domReasoning")) {
            return { isLiveGenerating: true, mesId: 1, text: "Hello retry!", reasoning: "" } as never;
          }
        }
        return undefined as never;
      },
    };

    const ctxA: PwBrowserContext = {
      pages: () => [reusablePage],
      newPage: async () => reusablePage,
      cookies: async () => [],
      on: () => undefined,
      close: async () => undefined,
    };

    const bridgeA = new TavernBridge(baseCfg, fakeDb, fakeSessionManager, {
      evalTimeoutMs: 120,
      linuxSandboxRestricted: false,
      playwrightLoader: async () => ({
        chromium: {
          launchPersistentContext: async (_dir, opts) => {
            launchArgsCaptured = (opts.args as string[]) ?? [];
            return ctxA;
          },
        },
      }),
    });

    try {
      // First attempt fails (e.g. ST starting up)
      const firstStatus = await bridgeA.getStatus();
      assert.equal(firstStatus.status.ready, false);
      assert.equal(launchArgsCaptured.includes("--no-sandbox"), false, "--no-sandbox must NOT be enabled by default");

      // Second attempt succeeds reusing the same existingPrimary page
      const secondStatus = await bridgeA.getStatus();
      assert.equal(secondStatus.status.ready, true);
      assert.equal(exposeCount, 1, "exposeFunction must only be bound once");
      assert.equal(responseListeners.length, 1, "response listeners must not duplicate across retries");

      // Firing original exposedHandler now routes live events to session2 (NOT dead session1)
      const fireExposed = exposedHandler as
        | ((name: unknown, payload: unknown) => unknown)
        | null;
      assert.ok(fireExposed, "exposeFunction callback should have been registered");
      fireExposed("STREAM_TOKEN_RECEIVED", { isLiveGenerating: true });
      await new Promise((r) => setTimeout(r, 90));
      assert.ok(
        emitted.some((e) => e.type === "tavern_stream_delta" && e.payload.text === "Hello retry!"),
        "events on retried existingPrimary must reach active session2"
      );

      // Hanging page.evaluate rejects with 504 timeout instead of deadlocking
      hangEvaluate = true;
      await assert.rejects(
        () => bridgeA.runSlash("/hang", 0),
        (err: unknown) => (err as { statusCode?: number }).statusCode === 504
      );
    } finally {
      await bridgeA.dispose();
    }

    // --- Part B: dispose() during slow launchPersistentContext closes orphan browser context immediately ---
    let resolveLaunch!: (ctx: PwBrowserContext) => void;
    let orphanContextClosed = false;
    const orphanCtx: PwBrowserContext = {
      pages: () => [],
      newPage: async () => reusablePage,
      cookies: async () => [],
      on: () => undefined,
      close: async () => {
        orphanContextClosed = true;
      },
    };

    const bridgeB = new TavernBridge(baseCfg, fakeDb, fakeSessionManager, {
      noSandbox: true,
      playwrightLoader: async () => ({
        chromium: {
          launchPersistentContext: async (_dir, opts) => {
            assert.ok(((opts.args as string[]) ?? []).includes("--no-sandbox"));
            return await new Promise<PwBrowserContext>((res) => {
              resolveLaunch = res;
            });
          },
        },
      }),
    });

    const initTask = bridgeB.selectCharacter({ characterId: 0 }).catch((err) => err);
    await new Promise((r) => setTimeout(r, 20));
    await bridgeB.dispose();
    resolveLaunch(orphanCtx);
    const initResult = await initTask;
    assert.ok(initResult instanceof Error);
    assert.equal(orphanContextClosed, true, "orphan Chromium context must be closed when dispose() wins race");
  });

  it("prevents cross-character eviction races, guards write-time characterId mismatch (409), and blocks sendMessage while generating (409)", async () => {
    tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "relay-tavern-iso-"));
    const chars = [
      { id: 0, name: "Char0", avatar: "c0.png", chat: "c0.jsonl" },
      { id: 1, name: "Char1", avatar: "c1.png", chat: "c1.jsonl" },
      { id: 2, name: "Char2", avatar: "c2.png", chat: "c2.jsonl" },
    ];

    interface Tab {
      characterId: number;
      isLiveGenerating: boolean;
      deletedOnChar: number[];
      driftToChar?: number;
      delayDeleteMs?: number;
    }
    const tabs: Tab[] = [];

    const makePage = (): PwPage => {
      const tab: Tab = { characterId: 0, isLiveGenerating: false, deletedOnChar: [] };
      tabs.push(tab);
      return {
        url: () => "http://127.0.0.1:8000/",
        goto: async () => undefined,
        reload: async () => undefined,
        isClosed: () => false,
        close: async () => undefined,
        on: () => undefined,
        exposeFunction: async () => undefined,
        evaluate: async (fn: unknown, arg?: unknown) => {
          const ch = chars[tab.characterId] ?? chars[0];
          if (typeof fn === "string") {
            if (fn.includes("preloaderVisible")) {
              return { isLogin: false, hasContext: true, charCount: chars.length, preloaderVisible: false } as never;
            }
            if (fn.includes("characterAvatar") && fn.includes("isLiveGenerating")) {
              if (tab.driftToChar !== undefined) {
                tab.characterId = tab.driftToChar;
                tab.driftToChar = undefined;
              }
              const cur = chars[tab.characterId] ?? chars[0];
              return {
                characterId: cur.id,
                characterName: cur.name,
                characterAvatar: cur.avatar,
                chatFile: cur.chat,
                isLiveGenerating: tab.isLiveGenerating,
              } as never;
            }
            if (fn.includes("lastChatRaw")) {
              return chars.map((c) => ({
                id: c.id,
                name: c.name,
                avatar: c.avatar,
                chat: c.chat,
                lastChatRaw: 1_700_000_000_000,
                tags: [],
                tagline: "",
              })) as never;
            }
            if (fn.includes("totalMessageCount")) {
              return {
                userName: "You",
                messages: [],
                variables: {},
                totalMessageCount: 0,
                hasMore: false,
                isLiveGenerating: tab.isLiveGenerating,
              } as never;
            }
            return undefined as never;
          }
          if (arg && typeof arg === "object" && "characterId" in (arg as Record<string, unknown>)) {
            tab.characterId = Number((arg as { characterId: number }).characterId);
            return undefined as never;
          }
          if (typeof arg === "number") {
            // deleteMessage
            if (tab.delayDeleteMs) {
              await new Promise((r) => setTimeout(r, tab.delayDeleteMs));
            }
            tab.deletedOnChar.push(tab.characterId);
            return undefined as never;
          }
          if (typeof arg === "string") {
            // sendMessage
            tab.isLiveGenerating = true;
            return undefined as never;
          }
          return undefined as never;
        },
      };
    };

    const fakeCtx: PwBrowserContext = {
      pages: () => [],
      newPage: async () => makePage(),
      cookies: async () => [],
      on: () => undefined,
      close: async () => undefined,
    };
    const fakeDb = { getSetting: () => null } as unknown as RelayDatabase;
    const fakeSessionManager = { emitExternal: () => {} } as unknown as SessionManager;
    const cfg: AppConfig = {
      host: "127.0.0.1",
      port: 0,
      relayToken: "iso-token",
      dataDir: tmpDir,
      uploadsDir: path.join(tmpDir, "uploads"),
      dbPath: path.join(tmpDir, "relay.db"),
      agentsConfigPath: path.join(tmpDir, "agents.json"),
      defaultCwd: tmpDir,
      homeDir: tmpDir,
      stUrl: "http://127.0.0.1:8000",
      stPublicUrl: "https://st.example.com",
      tavernProfileDir: path.join(tmpDir, "profile"),
      tavernAuthPath: path.join(tmpDir, "auth.enc.json"),
      tavernEnabled: true,
      tavernMaxPages: 2,
    };

    const bridge = new TavernBridge(cfg, fakeDb, fakeSessionManager, {
      maxPages: 2,
      playwrightLoader: async () => ({
        chromium: { launchPersistentContext: async () => fakeCtx },
      }),
    });

    try {
      await bridge.selectCharacter({ characterId: 0 });
      await bridge.selectCharacter({ characterId: 1 });
      await bridge.sendMessage("busy char 1", 1);

      // 1. sendMessage on an already-generating tab MUST be rejected with 409
      await assert.rejects(
        () => bridge.sendMessage("double send", 1),
        (err: unknown) => (err as { statusCode?: number }).statusCode === 409
      );

      // 1b. deleteMessage on an actively generating tab MUST also be rejected with 409
      await assert.rejects(
        () => bridge.deleteMessage(0, 1),
        (err: unknown) => (err as { statusCode?: number }).statusCode === 409
      );

      // 2. Concurrent deleteMessage on Char 0 + selectCharacter(Char 2) with maxPages=2:
      // Tab 0 is claimed for Char 0 inside poolQueue -> Char 2 MUST get 429 and CANNOT evict Tab 0 mid-delete!
      tabs[0]!.delayDeleteMs = 100;
      const deleteTask = bridge.deleteMessage(0, 0);
      await new Promise((r) => setTimeout(r, 15));
      await assert.rejects(
        () => bridge.selectCharacter({ characterId: 2 }),
        (err: unknown) => (err as { statusCode?: number }).statusCode === 429
      );
      await deleteTask;
      assert.deepEqual(tabs[0]!.deletedOnChar, [0], "deleteMessage must execute strictly on Char 0");

      // 3. Secondary character check inside enqueueOnSession catches external drift -> rejects with 409 BEFORE write!
      tabs[0]!.delayDeleteMs = 0;
      tabs[0]!.driftToChar = 2;
      await assert.rejects(
        () => bridge.deleteMessage(0, 0),
        (err: unknown) => (err as { statusCode?: number }).statusCode === 409
      );
      assert.deepEqual(tabs[0]!.deletedOnChar, [0], "drifted write must NOT delete on wrong character");
    } finally {
      await bridge.dispose();
    }
  });

  it("detects Linux AppArmor/userns/container sandbox restrictions, discovers cached Playwright Chromium fallbacks, cleans stale locks, and formats errors safely", () => {
    // 1. resolveNoSandboxMode respects explicit overrides and RELAY_TAVERN_NO_SANDBOX=0/1/auto
    assert.equal(resolveNoSandboxMode(undefined, undefined), "auto");
    assert.equal(resolveNoSandboxMode(undefined, "auto"), "auto");
    assert.equal(resolveNoSandboxMode(undefined, "1"), "force_on");
    assert.equal(resolveNoSandboxMode(undefined, "true"), "force_on");
    assert.equal(resolveNoSandboxMode(undefined, "0"), "force_off");
    assert.equal(resolveNoSandboxMode(undefined, "false"), "force_off");
    assert.equal(resolveNoSandboxMode(false, "1"), "force_off");
    assert.equal(resolveNoSandboxMode(true, "0"), "force_on");

    // 2. detectLinuxSandboxRestriction handles Ubuntu 24.04 AppArmor, unpriv userns=0, containers, root, and non-Linux
    assert.equal(detectLinuxSandboxRestriction({ platform: "darwin" }).restricted, false);
    assert.equal(detectLinuxSandboxRestriction({ platform: "win32" }).restricted, false);

    const ubuntu24 = detectLinuxSandboxRestriction({
      platform: "linux",
      getuid: () => 1000,
      existsSync: () => false,
      readFileSync: (p) =>
        p === "/proc/sys/kernel/apparmor_restrict_unprivileged_userns" ? "1\n" : "1\n",
    });
    assert.equal(ubuntu24.restricted, true);
    assert.ok(ubuntu24.reason?.includes("apparmor_restrict_unprivileged_userns=1"));

    const usernsDisabled = detectLinuxSandboxRestriction({
      platform: "linux",
      getuid: () => 1000,
      existsSync: () => false,
      readFileSync: (p) => (p === "/proc/sys/kernel/unprivileged_userns_clone" ? "0\n" : ""),
    });
    assert.equal(usernsDisabled.restricted, true);

    const container = detectLinuxSandboxRestriction({
      platform: "linux",
      getuid: () => 1000,
      existsSync: (p) => p === "/.dockerenv",
      readFileSync: () => "",
    });
    assert.equal(container.restricted, true);

    const rootLinux = detectLinuxSandboxRestriction({
      platform: "linux",
      getuid: () => 0,
      existsSync: () => false,
      readFileSync: () => "",
    });
    assert.equal(rootLinux.restricted, true);

    const unrestrictedLinux = detectLinuxSandboxRestriction({
      platform: "linux",
      getuid: () => 1000,
      existsSync: () => false,
      readFileSync: (p) =>
        p === "/proc/sys/kernel/apparmor_restrict_unprivileged_userns" ? "0\n" : "1\n",
    });
    assert.equal(unrestrictedLinux.restricted, false);

    // 3. findFallbackChromiumExecutables orders newest chromium_headless_shell before older/full revisions
    tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "relay-pw-cache-"));
    const makeFakeBin = (rel: string): string => {
      const full = path.join(tmpDir!, rel);
      fs.mkdirSync(path.dirname(full), { recursive: true });
      fs.writeFileSync(full, "#!/bin/sh\nexit 0\n", { mode: 0o755 });
      try {
        fs.chmodSync(full, 0o755);
      } catch {}
      return full;
    };
    const oldShell = makeFakeBin(
      path.join("chromium_headless_shell-1240", "chrome-headless-shell-linux-arm64", "chrome-headless-shell")
    );
    const newShell = makeFakeBin(
      path.join("chromium_headless_shell-1255", "chrome-headless-shell-linux-arm64", "chrome-headless-shell")
    );
    const fullChrome = makeFakeBin(path.join("chromium-1255", "chrome-linux-arm64", "chrome"));

    const found = findFallbackChromiumExecutables({
      platform: "linux",
      arch: "arm64",
      cacheDirs: [tmpDir],
      systemPaths: [],
    });
    assert.deepEqual(found, [newShell, oldShell, fullChrome]);

    // 4. cleanupStaleChromiumProfileLocks removes only confirmed dead-PID locks on the same host
    const removedDead: string[] = [];
    const cleanedDead = cleanupStaleChromiumProfileLocks("/tmp/profile", {
      platform: "linux",
      hostname: () => "oci-arm-4c24g",
      lstatSync: () => ({ isSymbolicLink: () => true }),
      readlinkSync: () => "oci-arm-4c24g-99999",
      kill: () => {
        const err = new Error("No such process") as NodeJS.ErrnoException;
        err.code = "ESRCH";
        throw err;
      },
      rmSync: (p) => removedDead.push(path.basename(p)),
    });
    assert.equal(cleanedDead, true);
    assert.deepEqual(removedDead, ["SingletonLock", "SingletonSocket", "SingletonCookie"]);

    const removedLive: string[] = [];
    const keptLive = cleanupStaleChromiumProfileLocks("/tmp/profile", {
      platform: "linux",
      hostname: () => "oci-arm-4c24g",
      lstatSync: () => ({ isSymbolicLink: () => true }),
      readlinkSync: () => "oci-arm-4c24g-12345",
      kill: () => {},
      rmSync: (p) => removedLive.push(path.basename(p)),
    });
    assert.equal(keptLive, false);
    assert.deepEqual(removedLive, []);

    // 5. Error classification & secret-safe formatting strip Playwright ASCII box art
    const missingErr = new Error(
      "browserType.launchPersistentContext: Executable doesn't exist at /home/ubuntu/.cache/ms-playwright/chromium_headless_shell-1259/chrome-headless-shell-linux-arm64/chrome-headless-shell\n╔════╗\n║ npx playwright install ║\n╚════╝"
    );
    assert.equal(isMissingBrowserExecutableError(missingErr), true);
    assert.equal(isChromiumSandboxLaunchError(missingErr), false);
    const fmtMissing = formatTavernLaunchError(missingErr);
    assert.ok(fmtMissing.includes("无头浏览器可执行文件缺失"));
    assert.equal(fmtMissing.includes("╔"), false);

    const sandboxErr = new Error("Failed to launch browser: No usable sandbox! Update your kernel or pass --no-sandbox");
    assert.equal(isChromiumSandboxLaunchError(sandboxErr), true);
    assert.ok(formatTavernLaunchError(sandboxErr).includes("Chromium 沙箱启动失败"));

    const secretErr = new Error("Unexpected failure token=super_secret_abc password=my_pass");
    const fmtSecret = formatTavernLaunchError(secretErr);
    assert.equal(fmtSecret.includes("super_secret_abc"), false);
    assert.equal(fmtSecret.includes("my_pass"), false);
    assert.ok(fmtSecret.includes("<REDACTED>"));
  });

  it("auto-recovers from missing Playwright Chromium revision, Linux AppArmor/sandbox crashes, and transient navigation probes while honoring RELAY_TAVERN_NO_SANDBOX=0", async () => {
    tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "relay-tavern-recovery-"));
    const fakeDb = { getSetting: () => null } as unknown as RelayDatabase;
    const fakeSessionManager = { emitExternal: () => {} } as unknown as SessionManager;
    const cfg: AppConfig = {
      host: "127.0.0.1",
      port: 0,
      relayToken: "recovery-token",
      dataDir: tmpDir,
      uploadsDir: path.join(tmpDir, "uploads"),
      dbPath: path.join(tmpDir, "relay.db"),
      agentsConfigPath: path.join(tmpDir, "agents.json"),
      defaultCwd: tmpDir,
      homeDir: tmpDir,
      stUrl: "http://127.0.0.1:8000",
      stPublicUrl: "https://st.example.com",
      tavernProfileDir: path.join(tmpDir, "profile"),
      tavernAuthPath: path.join(tmpDir, "auth.enc.json"),
      tavernEnabled: true,
    };

    const makeReadyContext = (navErrorsBeforeReady = 0): PwBrowserContext => {
      let probeCalls = 0;
      const page: PwPage = {
        url: () => "http://127.0.0.1:8000/",
        goto: async () => undefined,
        reload: async () => undefined,
        isClosed: () => false,
        close: async () => undefined,
        on: () => undefined,
        exposeFunction: async () => undefined,
        evaluate: async (fn: unknown) => {
          if (typeof fn === "string") {
            if (fn.includes("preloaderVisible")) {
              probeCalls += 1;
              if (probeCalls <= navErrorsBeforeReady) {
                throw new Error(
                  "page.evaluate: Execution context was destroyed, most likely because of a navigation."
                );
              }
              return { isLogin: false, hasContext: true, charCount: 1, preloaderVisible: false } as never;
            }
            if (fn.includes("characterAvatar") && fn.includes("isLiveGenerating")) {
              return {
                characterId: 0,
                characterName: "Seraphina",
                characterAvatar: "s.png",
                chatFile: "chat.jsonl",
                isLiveGenerating: false,
              } as never;
            }
          }
          return undefined as never;
        },
      };
      return {
        pages: () => [page],
        newPage: async () => page,
        cookies: async () => [],
        on: () => undefined,
        close: async () => undefined,
      };
    };

    // Case A: Exact 140 production scenario — Ubuntu 24.04 AppArmor (linuxSandboxRestricted=true) + Playwright rev 1259 missing -> falls back to cached rev 1255 with --no-sandbox AND survives transient navigation error!
    const attemptsA: Array<{ args: string[]; executablePath?: string }> = [];
    const fallbackBin = "/home/ubuntu/.cache/ms-playwright/chromium_headless_shell-1255/chrome-headless-shell-linux-arm64/chrome-headless-shell";
    const bridgeA = new TavernBridge(cfg, fakeDb, fakeSessionManager, {
      platform: "linux",
      linuxSandboxRestricted: true,
      fallbackExecutableFinder: () => [fallbackBin],
      playwrightLoader: async () => ({
        chromium: {
          launchPersistentContext: async (_dir, opts) => {
            const args = (opts.args as string[]) ?? [];
            const executablePath = opts.executablePath as string | undefined;
            attemptsA.push({ args, executablePath });
            if (!executablePath) {
              throw new Error(
                "browserType.launchPersistentContext: Executable doesn't exist at /home/ubuntu/.cache/ms-playwright/chromium_headless_shell-1259/chrome-headless-shell-linux-arm64/chrome-headless-shell"
              );
            }
            return makeReadyContext(2);
          },
        },
      }),
    });
    try {
      const st = await bridgeA.getStatus();
      assert.equal(st.status.ready, true);
      assert.equal(st.status.lastError, null);
      assert.equal(attemptsA.length, 2);
      assert.equal(attemptsA[0].executablePath, undefined);
      assert.ok(attemptsA[0].args.includes("--no-sandbox"));
      assert.equal(attemptsA[1].executablePath, fallbackBin);
      assert.ok(attemptsA[1].args.includes("--no-sandbox"));
    } finally {
      await bridgeA.dispose();
    }

    // Case B: Unrestricted Linux probe, first launch hits sandbox error -> retries ONCE with --no-sandbox
    const attemptsB: string[][] = [];
    const bridgeB = new TavernBridge(cfg, fakeDb, fakeSessionManager, {
      platform: "linux",
      linuxSandboxRestricted: false,
      playwrightLoader: async () => ({
        chromium: {
          launchPersistentContext: async (_dir, opts) => {
            const args = (opts.args as string[]) ?? [];
            attemptsB.push(args);
            if (!args.includes("--no-sandbox")) {
              throw new Error("FATAL:zygote_host_impl_linux.cc: No usable sandbox!");
            }
            return makeReadyContext(0);
          },
        },
      }),
    });
    try {
      const st = await bridgeB.getStatus();
      assert.equal(st.status.ready, true);
      assert.equal(attemptsB.length, 2);
      assert.equal(attemptsB[0].includes("--no-sandbox"), false);
      assert.equal(attemptsB[1].includes("--no-sandbox"), true);
    } finally {
      await bridgeB.dispose();
    }

    // Case C: Explicit noSandbox: false (RELAY_TAVERN_NO_SANDBOX=0) NEVER enables --no-sandbox even on restricted Linux & fails cleanly with HTTP 503 + formatted lastError
    const attemptsC: string[][] = [];
    const bridgeC = new TavernBridge(cfg, fakeDb, fakeSessionManager, {
      platform: "linux",
      linuxSandboxRestricted: true,
      noSandbox: false,
      playwrightLoader: async () => ({
        chromium: {
          launchPersistentContext: async (_dir, opts) => {
            const args = (opts.args as string[]) ?? [];
            attemptsC.push(args);
            throw new Error("FATAL:zygote_host_impl_linux.cc: No usable sandbox!");
          },
        },
      }),
    });
    try {
      const st = await bridgeC.getStatus();
      assert.equal(st.status.ready, false);
      assert.ok(st.status.lastError?.includes("Chromium 沙箱启动失败"));
      assert.equal(attemptsC.length, 1);
      assert.equal(attemptsC[0].includes("--no-sandbox"), false);

      await assert.rejects(
        () => bridgeC.selectCharacter({ characterId: 0 }),
        (err: unknown) => (err as { statusCode?: number }).statusCode === 503
      );
    } finally {
      await bridgeC.dispose();
    }
  });

  it("recovers cleanly from page renderer crash, closes old context before closed-context retry, and returns 503 on asset when disabled", async () => {
    tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "relay-tavern-crash-"));
    const fakeDb = { getSetting: () => null } as unknown as RelayDatabase;
    const fakeSessionManager = { emitExternal: () => {} } as unknown as SessionManager;
    const cfg: AppConfig = {
      host: "127.0.0.1",
      port: 0,
      relayToken: "crash-token",
      dataDir: tmpDir,
      uploadsDir: path.join(tmpDir, "uploads"),
      dbPath: path.join(tmpDir, "relay.db"),
      agentsConfigPath: path.join(tmpDir, "agents.json"),
      defaultCwd: tmpDir,
      homeDir: tmpDir,
      stUrl: "http://127.0.0.1:8000",
      stPublicUrl: "https://st.example.com",
      tavernProfileDir: path.join(tmpDir, "profile"),
      tavernAuthPath: path.join(tmpDir, "auth.enc.json"),
      tavernEnabled: true,
    };

    let pageCreations = 0;
    let crashedPageCloseCalls = 0;
    const crashHandlers: Array<() => void> = [];
    const createdPages: Array<{ closed: boolean; page: PwPage }> = [];

    const makePage = (): PwPage => {
      pageCreations += 1;
      const idx = pageCreations;
      const state = { closed: false };
      const p: PwPage = {
        url: () => "http://127.0.0.1:8000/",
        goto: async () => undefined,
        reload: async () => undefined,
        isClosed: () => state.closed,
        close: async () => {
          state.closed = true;
          if (idx === 1) crashedPageCloseCalls += 1;
        },
        on: (ev, fn) => {
          if (ev === "crash" && idx === 1) {
            crashHandlers.push(() => fn());
          }
        },
        exposeFunction: async () => undefined,
        evaluate: async (fn: unknown) => {
          if (typeof fn === "string") {
            if (fn.includes("preloaderVisible")) {
              return { isLogin: false, hasContext: true, charCount: 1, preloaderVisible: false } as never;
            }
            if (fn.includes("characterAvatar") && fn.includes("isLiveGenerating")) {
              return {
                characterId: 0,
                characterName: "Seraphina",
                characterAvatar: "s.png",
                chatFile: "chat.jsonl",
                isLiveGenerating: false,
              } as never;
            }
          }
          return undefined as never;
        },
      };
      createdPages.push({ closed: false, page: p });
      return p;
    };

    const ctx: PwBrowserContext = {
      pages: () => createdPages.map((x) => x.page).filter((p) => !p.isClosed()),
      newPage: async () => makePage(),
      cookies: async () => [],
      on: () => undefined,
      close: async () => undefined,
    };

    const bridge = new TavernBridge(cfg, fakeDb, fakeSessionManager, {
      playwrightLoader: async () => ({
        chromium: { launchPersistentContext: async () => ctx },
      }),
    });

    try {
      const s1 = await bridge.getStatus();
      assert.equal(s1.status.ready, true);
      assert.equal(pageCreations, 1);
      assert.equal(crashHandlers.length, 1, "crash handler must be attached");

      // Simulate renderer crash where page.isClosed() is still false prior to crash handler
      crashHandlers[0]!();
      assert.equal(crashedPageCloseCalls, 1, "crashed page must be closed");

      // Next getStatus must automatically recreate a fresh healthy page
      const s2 = await bridge.getStatus();
      assert.equal(s2.status.ready, true);
      assert.equal(pageCreations, 2, "must recreate page after renderer crash");
    } finally {
      await bridge.dispose();
    }

    // Also verify /api/tavern/asset returns 503 when tavernEnabled is false
    const disabledDir = fs.mkdtempSync(path.join(os.tmpdir(), "relay-tavern-off-"));
    try {
      const disabledCfg: AppConfig = {
        ...cfg,
        dataDir: disabledDir,
        uploadsDir: path.join(disabledDir, "uploads"),
        dbPath: path.join(disabledDir, "relay.db"),
        tavernEnabled: false,
      };
      fs.mkdirSync(disabledCfg.uploadsDir, { recursive: true });
      const offSrv = await createRelayServer(disabledCfg, [], {
        tavernBridge: createMockTavernBridge(),
      });
      try {
        const res = await offSrv.app.inject({
          method: "GET",
          url: `/api/tavern/asset?path=${encodeURIComponent("/img/test.png")}`,
          headers: { authorization: `Bearer ${disabledCfg.relayToken}` },
        });
        assert.equal(res.statusCode, 503);
      } finally {
        await offSrv.close();
      }
    } finally {
      fs.rmSync(disabledDir, { recursive: true, force: true });
    }
  });
});
