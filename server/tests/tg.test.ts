import assert from "node:assert/strict";
import crypto from "node:crypto";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { Readable } from "node:stream";
import test from "node:test";
import Fastify from "fastify";
import multipart from "@fastify/multipart";
import { tl, type TelegramClient } from "@mtcute/node";
import type { SessionManager } from "../src/acp/manager.js";
import { createRelayServer } from "../src/app.js";
import { verifyScopedToken } from "../src/auth.js";
import type { AppConfig } from "../src/config.js";
import { registerTgRoutes } from "../src/routes/tg.js";
import { TgBridge } from "../src/tg/bridge.js";
import {
  convertSmallWebmToMp4,
  disposeActiveFfmpegProcesses,
  getActiveFfmpegCount,
  spawnLiveFmp4Remux,
} from "../src/tg/remux.js";
import {
  parseHttpByteRange,
  SPARSE_BLOCK_SIZE,
  SparseVideoCache,
  type SparseFileDescriptor,
} from "../src/tg/sparse-cache.js";
import type { TgBinaryAsset, TgBridgeLike, TgStatus } from "../src/tg/types.js";

function makeTempDir(prefix: string): string {
  return fs.mkdtempSync(path.join(os.tmpdir(), prefix));
}

async function readAllStream(stream: Readable): Promise<Buffer> {
  const chunks: Buffer[] = [];
  for await (const chunk of stream) {
    chunks.push(Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk));
  }
  return Buffer.concat(chunks);
}

function makeBaseConfig(tmpDir: string, relayToken = "secret-relay-token"): AppConfig {
  const cfg: AppConfig = {
    host: "127.0.0.1",
    port: 0,
    relayToken,
    dataDir: tmpDir,
    uploadsDir: path.join(tmpDir, "uploads"),
    dbPath: path.join(tmpDir, "relay.db"),
    agentsConfigPath: path.join(tmpDir, "agents.json"),
    defaultCwd: tmpDir,
    homeDir: tmpDir,
    stUrl: "http://127.0.0.1:8000",
    stPublicUrl: "https://st.example.com",
    tavernProfileDir: path.join(tmpDir, "tp"),
    tavernAuthPath: path.join(tmpDir, "ta.json"),
    tavernEnabled: false,
    tgDir: path.join(tmpDir, "tg"),
    tgEnabled: true,
  };
  fs.mkdirSync(cfg.uploadsDir, { recursive: true });
  return cfg;
}

function createMockTgBridge(
  sparse: SparseVideoCache,
  fakeVideo: Buffer,
  overrides?: Partial<TgBridgeLike>
): TgBridgeLike {
  const mockStatus: TgStatus = {
    enabled: true,
    state: "ready",
    hasCredentials: true,
    apiId: 2040,
    qrUrl: null,
    qrExpiresAt: null,
    phoneHint: null,
    passwordHint: null,
    user: {
      id: 42,
      firstName: "Makima",
      lastName: null,
      username: "makima",
      phone: "8613800000000",
      isPremium: false,
      avatarUrl: "/api/tg/avatar/42",
    },
    downloadPoolSize: 8,
    cacheBytesUsed: 0,
    cacheQuotaBytes: 40 * 1024 * 1024 * 1024,
    activeStreams: 0,
    ffmpegAvailable: true,
    lastError: null,
  };

  return {
    getStatus: () => mockStatus,
    configureCredentials: async () => mockStatus,
    startQrLogin: async () => mockStatus,
    sendPhoneCode: async () => mockStatus,
    submitPhoneCode: async () => mockStatus,
    submitPassword: async () => mockStatus,
    logout: async () => ({ ...mockStatus, state: "logged_out" }),
    clearMediaCache: async () => ({ clearedBytes: 1024, status: mockStatus }),
    getDialogs: async () => ({ status: mockStatus, folders: [], dialogs: [] }),
    searchDialogs: async () => [],
    getForumTopics: async () => [],
    getHistory: async (chatId) => ({ chatId, dialog: null, messages: [], hasMore: false }),
    getDiscussion: async () => ({
      discussionChatId: -1001,
      rootMessageId: 1,
      rootMessage: null,
      comments: [],
      hasMore: false,
    }),
    sendMessage: async (chatId, input) => ({
      id: 99,
      chatId,
      topicId: input.topicId ?? null,
      groupedId: null,
      isOutgoing: true,
      isChannelPost: false,
      isService: false,
      serviceText: null,
      isPinned: false,
      isEdited: false,
      isContentProtected: false,
      date: Date.now(),
      views: null,
      forwards: null,
      senderId: 42,
      senderName: "Makima",
      senderRank: null,
      senderAvatarUrl: null,
      forwardFromName: null,
      text: input.text,
      entities: [],
      replyTo: null,
      media: null,
      inlineButtons: [],
      reactions: [],
      commentsCount: null,
      canGetComments: false,
    }),
    sendUploadedMedia: async (chatId, input) => ({
      id: 100,
      chatId,
      topicId: input.topicId ?? null,
      groupedId: null,
      isOutgoing: true,
      isChannelPost: false,
      isService: false,
      serviceText: null,
      isPinned: false,
      isEdited: false,
      isContentProtected: false,
      date: Date.now(),
      views: null,
      forwards: null,
      senderId: 42,
      senderName: "Makima",
      senderRank: null,
      senderAvatarUrl: null,
      forwardFromName: null,
      text: input.caption ?? "",
      entities: [],
      replyTo: null,
      media: null,
      inlineButtons: [],
      reactions: [],
      commentsCount: null,
      canGetComments: false,
    }),
    editMessage: async () => {
      throw new Error("not used");
    },
    deleteMessages: async () => {},
    forwardMessages: async () => [],
    clickInlineButton: async () => ({ message: "已翻页", isAlert: false, url: null }),
    toggleReaction: async () => null,
    markRead: async () => {},
    getAvatar: async () => ({
      bytes: Buffer.from("jpegdata"),
      mimeType: "image/jpeg",
    }),
    getSmallMedia: async () => null,
    getStreamDescriptor: async () => ({
      cacheKey: "doc_test",
      fileSize: fakeVideo.length,
      mimeType: "video/mp4",
      fileName: "demo.mp4",
      isHevc: false,
      needsRemux: false,
      duration: 120,
    }),
    prewarmVideo: async () => {},
    openRangeStream: async (_chatId, _msgId, rangeHeader, signal) => {
      const parsed = parseHttpByteRange(rangeHeader, fakeVideo.length);
      if (parsed.kind === "unsatisfiable") {
        const err = new Error("Unsatisfiable") as Error & {
          statusCode: number;
          totalSize: number;
        };
        err.statusCode = 416;
        err.totalSize = fakeVideo.length;
        throw err;
      }
      const desc: SparseFileDescriptor = {
        cacheKey: "doc_test",
        fileSize: fakeVideo.length,
        mimeType: "video/mp4",
        fileName: "demo.mp4",
        fetcher: async (_idx, offset, limit) =>
          fakeVideo.subarray(offset, Math.min(fakeVideo.length, offset + limit)),
      };
      return {
        start: parsed.start,
        end: parsed.end,
        totalSize: fakeVideo.length,
        isPartial: parsed.isPartial,
        mimeType: "video/mp4",
        fileName: "demo.mp4",
        stream: sparse.openRangeStream(desc, parsed.start, parsed.end, signal),
      };
    },
    openRemuxStream: async () => ({
      mimeType: "video/mp4",
      stream: Readable.from([Buffer.from("fmp4")]),
    }),
    close: async () => {
      await sparse.close();
    },
    ...overrides,
  };
}

test("Telegram Sparse Engine, FFmpeg Remux, Bridge & Routes", async (t) => {
  await t.test("parseHttpByteRange enforces strict decimal syntax, >2GB, suffix, non-bytes unit, and 416 cases", () => {
    const threeGb = 3 * 1024 * 1024 * 1024; // 3,221,225,472 bytes (> 2^31)

    assert.deepEqual(parseHttpByteRange("bytes=0-1", threeGb), {
      kind: "ok",
      start: 0,
      end: 1,
      isPartial: true,
    });

    assert.deepEqual(parseHttpByteRange("bytes=2500000000-", threeGb), {
      kind: "ok",
      start: 2_500_000_000,
      end: threeGb - 1,
      isPartial: true,
    });

    assert.deepEqual(parseHttpByteRange("bytes=-65536", threeGb), {
      kind: "ok",
      start: threeGb - 65536,
      end: threeGb - 1,
      isPartial: true,
    });

    assert.deepEqual(parseHttpByteRange(undefined, threeGb), {
      kind: "ok",
      start: 0,
      end: threeGb - 1,
      isPartial: false,
    });

    // Non-bytes unit must NOT be treated as partial 206
    assert.deepEqual(parseHttpByteRange("items=0-5", threeGb), {
      kind: "ok",
      start: 0,
      end: threeGb - 1,
      isPartial: false,
    });

    // Strict rejections (trailing junk, reversed, zero suffix, OOB, malformed)
    for (const bad of [
      `bytes=${threeGb}-${threeGb + 10}`,
      "bytes=0abc-10",
      "bytes=0-10xyz",
      "bytes=-10abc",
      "bytes=-0",
      "bytes=10-5",
      "bytes=1-2-3",
      "bytes=abc",
      "bytes=-",
      "bytes=",
    ]) {
      assert.deepEqual(
        parseHttpByteRange(bad, threeGb),
        { kind: "unsatisfiable" },
        `Expected unsatisfiable for ${bad}`
      );
    }
  });

  await t.test("SparseVideoCache prewarms head+tail moov blocks, deduplicates in-flight fetches, and persists sparse bitset", async () => {
    const tmpDir = makeTempDir("relay-tg-sparse-");
    try {
      const totalBlocks = 12;
      const fileSize = totalBlocks * SPARSE_BLOCK_SIZE - 12345;
      const fullSource = Buffer.allocUnsafe(fileSize);
      for (let i = 0; i < fileSize; i++) {
        fullSource[i] = (i * 31 + 7) & 0xff;
      }

      const fetchCounts = new Map<number, number>();
      const makeDesc = (): SparseFileDescriptor => ({
        cacheKey: "doc_99887766",
        fileSize,
        mimeType: "video/mp4",
        fileName: "movie_2gb.mp4",
        fetcher: async (blockIdx, offset, limit) => {
          fetchCounts.set(blockIdx, (fetchCounts.get(blockIdx) ?? 0) + 1);
          await new Promise((r) => setTimeout(r, 15));
          return fullSource.subarray(offset, Math.min(fileSize, offset + limit));
        },
      });

      const cache = new SparseVideoCache({
        cacheDir: tmpDir,
        readaheadBlocks: 4,
        streamWorkers: 4,
        hotRamBlocks: 16,
      });

      const desc = makeDesc();
      await cache.prewarmHeadAndTail(desc);

      for (const b of [0, 1, 2, 3, 9, 10, 11]) {
        assert.equal(fetchCounts.get(b), 1, `expected block ${b} prewarmed once`);
      }
      for (const b of [4, 5, 6, 7, 8]) {
        assert.equal(fetchCounts.get(b) ?? 0, 0, `expected middle block ${b} not fetched yet`);
      }

      const c1 = new AbortController();
      const p1 = cache.ensureBlock(desc, 5, c1.signal);
      const p2 = cache.ensureBlock(desc, 5);
      c1.abort();
      await assert.rejects(p1);
      const block5 = await p2;
      assert.equal(fetchCounts.get(5), 1);
      assert.deepEqual(
        block5,
        fullSource.subarray(5 * SPARSE_BLOCK_SIZE, 6 * SPARSE_BLOCK_SIZE)
      );

      const sliceStart = 500_000;
      const sliceEnd = 1_200_000;
      const stream = cache.openRangeStream(desc, sliceStart, sliceEnd);
      const streamed = await readAllStream(stream);
      assert.deepEqual(streamed, fullSource.subarray(sliceStart, sliceEnd + 1));

      await cache.close();

      const beforeReloadCount0 = fetchCounts.get(0);
      const reloaded = new SparseVideoCache({ cacheDir: tmpDir });
      const persistedStream = reloaded.openRangeStream(desc, 0, 4095);
      const headBytes = await readAllStream(persistedStream);
      assert.deepEqual(headBytes, fullSource.subarray(0, 4096));
      assert.equal(fetchCounts.get(0), beforeReloadCount0);
      await reloaded.close();
    } finally {
      fs.rmSync(tmpDir, { recursive: true, force: true });
    }
  });

  await t.test("SparseVideoCache stops prefetch retry storm on immediate failure and destroys stream cleanly", async () => {
    const tmpDir = makeTempDir("relay-tg-storm-");
    try {
      const cache = new SparseVideoCache({
        cacheDir: tmpDir,
        readaheadBlocks: 8,
        streamWorkers: 8,
      });

      let fetchCalls = 0;
      const desc: SparseFileDescriptor = {
        cacheKey: "doc_storm",
        fileSize: 8 * SPARSE_BLOCK_SIZE,
        mimeType: "video/mp4",
        fileName: "broken.mp4",
        fetcher: async () => {
          fetchCalls += 1;
          const err = new Error("Unauthorized") as Error & { statusCode: number };
          err.statusCode = 401;
          throw err;
        },
      };

      const stream = cache.openRangeStream(desc, 0, desc.fileSize - 1);
      await assert.rejects(() => readAllStream(stream), /Unauthorized/);
      // Wait briefly to confirm no background retry loop continues firing
      const callsAfterError = fetchCalls;
      await new Promise((r) => setTimeout(r, 80));
      assert.equal(fetchCalls, callsAfterError, "prefetch must not keep retrying after failure");
      // Strictly bounded: at most streamWorkers prefetch attempts + 1 pump attempt + prewarm head+tail
      assert.ok(fetchCalls <= 20, `expected bounded fetch calls, got ${fetchCalls}`);
      assert.equal(cache.activeStreams, 0);
      await cache.close();
    } finally {
      fs.rmSync(tmpDir, { recursive: true, force: true });
    }
  });

  await t.test("SparseVideoCache rejects short reads without setting bitset and recovers cleanly on valid retry", async () => {
    const tmpDir = makeTempDir("relay-tg-short-");
    try {
      const cache = new SparseVideoCache({ cacheDir: tmpDir });
      const fileSize = 2 * SPARSE_BLOCK_SIZE;
      const validBlock0 = Buffer.alloc(SPARSE_BLOCK_SIZE, 0xab);

      let attempt = 0;
      const desc: SparseFileDescriptor = {
        cacheKey: "doc_short",
        fileSize,
        mimeType: "video/mp4",
        fileName: "short.mp4",
        fetcher: async () => {
          attempt += 1;
          if (attempt === 1) {
            // Truncated block (short read)
            return Buffer.alloc(SPARSE_BLOCK_SIZE - 512, 0x11);
          }
          return validBlock0;
        },
      };

      await assert.rejects(() => cache.ensureBlock(desc, 0), /Short read/);
      assert.equal(cache.usedBytes, 0, "short read must NOT mark block as downloaded");

      // Second fetch succeeds and persists clean full block
      const okBuf = await cache.ensureBlock(desc, 0);
      assert.equal(okBuf.length, SPARSE_BLOCK_SIZE);
      assert.deepEqual(okBuf, validBlock0);
      assert.equal(cache.usedBytes, SPARSE_BLOCK_SIZE);
      await cache.close();
    } finally {
      fs.rmSync(tmpDir, { recursive: true, force: true });
    }
  });

  await t.test("SparseVideoCache reclaims orphan .part and corrupt .meta.json, enforces LRU quota, and handles clearAll during prewarm", async () => {
    const tmpDir = makeTempDir("relay-tg-orphan-");
    try {
      const videosDir = path.join(tmpDir, "videos");
      fs.mkdirSync(videosDir, { recursive: true });

      // Plant orphan .part, corrupt .meta.json + .part, and stale .tmp
      const orphanPart = path.join(videosDir, "orphan_video.part");
      const corruptMeta = path.join(videosDir, "corrupt_video.meta.json");
      const corruptPart = path.join(videosDir, "corrupt_video.part");
      const staleTmp = path.join(videosDir, "leftover.meta.json.123.tmp");
      fs.writeFileSync(orphanPart, Buffer.alloc(4096, 1));
      fs.writeFileSync(corruptMeta, "{broken json", "utf8");
      fs.writeFileSync(corruptPart, Buffer.alloc(4096, 2));
      fs.writeFileSync(staleTmp, "tmp", "utf8");

      const cache = new SparseVideoCache({
        cacheDir: tmpDir,
        maxBytes: SPARSE_BLOCK_SIZE, // tightly bounded to test LRU eviction
      });

      assert.equal(fs.existsSync(orphanPart), false, "orphan .part should be reclaimed");
      assert.equal(fs.existsSync(corruptMeta), false, "corrupt .meta.json should be reclaimed");
      assert.equal(fs.existsSync(corruptPart), false, "paired corrupt .part should be reclaimed");
      assert.equal(fs.existsSync(staleTmp), false, "stale .tmp should be reclaimed");

      // Fill entry A, then entry B -> exceeds maxBytes -> entry A evicted
      const makeEntry = (key: string, delayMs = 0): SparseFileDescriptor => ({
        cacheKey: key,
        fileSize: SPARSE_BLOCK_SIZE,
        mimeType: "video/mp4",
        fileName: `${key}.mp4`,
        fetcher: async (_idx, _off, limit, signal) => {
          if (delayMs > 0) {
            await new Promise<void>((resolve, reject) => {
              const t = setTimeout(resolve, delayMs);
              signal.addEventListener("abort", () => {
                clearTimeout(t);
                reject(new DOMException("Aborted", "AbortError"));
              });
            });
          }
          return Buffer.alloc(limit, 0x55);
        },
      });

      await cache.ensureBlock(makeEntry("doc_old"), 0);
      await new Promise((r) => setTimeout(r, 15));
      await cache.ensureBlock(makeEntry("doc_new"), 0);
      await new Promise((r) => setTimeout(r, 25));
      assert.equal(fs.existsSync(path.join(videosDir, "doc_old.part")), false, "LRU victim should be evicted");
      assert.equal(fs.existsSync(path.join(videosDir, "doc_new.part")), true, "newest entry should remain");

      // clearAll() racing with an active slow prewarm must abort safely without EBADF
      const prewarmPromise = cache.prewarmHeadAndTail(makeEntry("doc_slow_prewarm", 300));
      await new Promise((r) => setTimeout(r, 20));
      const cleared = await cache.clearAll();
      await prewarmPromise;
      assert.ok(cleared >= SPARSE_BLOCK_SIZE);
      assert.equal(cache.usedBytes, 0);

      await cache.close();
    } finally {
      fs.rmSync(tmpDir, { recursive: true, force: true });
    }
  });

  await t.test("remux.ts enforces pre-spawn abort, concurrency limit, signal-kill error propagation, startup timeout, and disposal", async () => {
    // 1. Pre-spawn aborted signal throws immediately without spawning
    const preAborted = new AbortController();
    preAborted.abort();
    assert.throws(
      () =>
        spawnLiveFmp4Remux({
          inputUrl: "http://127.0.0.1:9999/internal/tg/raw/1/1",
          internalToken: "tok",
          startSeconds: 0,
          signal: preAborted.signal,
          ffmpegBin: process.execPath,
          customArgs: ["-e", "setTimeout(() => {}, 5000)"],
        }),
      /Abort/i
    );
    assert.equal(getActiveFfmpegCount(), 0);

    // 2. Concurrency limit (maxConcurrent: 2) rejects 3rd with 429; disposal terminates children cleanly
    const c1 = new AbortController();
    const c2 = new AbortController();
    const s1 = spawnLiveFmp4Remux({
      inputUrl: "http://127.0.0.1:9999/x",
      internalToken: "tok",
      startSeconds: 0,
      signal: c1.signal,
      ffmpegBin: process.execPath,
      customArgs: ["-e", "process.stdout.write('ok1'); setInterval(() => {}, 1000);"],
      maxConcurrent: 2,
    });
    const s2 = spawnLiveFmp4Remux({
      inputUrl: "http://127.0.0.1:9999/x",
      internalToken: "tok",
      startSeconds: 0,
      signal: c2.signal,
      ffmpegBin: process.execPath,
      customArgs: ["-e", "process.stdout.write('ok2'); setInterval(() => {}, 1000);"],
      maxConcurrent: 2,
    });
    s1.on("error", () => {});
    s2.on("error", () => {});

    assert.throws(
      () =>
        spawnLiveFmp4Remux({
          inputUrl: "http://127.0.0.1:9999/x",
          internalToken: "tok",
          startSeconds: 0,
          ffmpegBin: process.execPath,
          customArgs: ["-e", "process.stdout.write('ok3')"],
          maxConcurrent: 2,
        }),
      (err: unknown) => (err as { statusCode?: number }).statusCode === 429
    );

    assert.equal(getActiveFfmpegCount(), 2);
    await disposeActiveFfmpegProcesses();
    await new Promise((r) => setTimeout(r, 40));
    assert.equal(getActiveFfmpegCount(), 0);

    // 3. Process killed externally (code === null, non-null signal) propagates error to stream
    const sigStream = spawnLiveFmp4Remux({
      inputUrl: "http://127.0.0.1:9999/x",
      internalToken: "tok",
      startSeconds: 0,
      ffmpegBin: process.execPath,
      customArgs: ["-e", "process.kill(process.pid, 'SIGTERM')"],
      maxConcurrent: 2,
    });
    await assert.rejects(() => readAllStream(sigStream), /ffmpeg remux exited/);

    // 4. Startup timeout destroys hung process that never emits bytes
    const timeoutStream = spawnLiveFmp4Remux({
      inputUrl: "http://127.0.0.1:9999/x",
      internalToken: "tok",
      startSeconds: 0,
      ffmpegBin: process.execPath,
      customArgs: ["-e", "setInterval(() => {}, 1000)"],
      startupTimeoutMs: 120,
      maxConcurrent: 2,
    });
    await assert.rejects(() => readAllStream(timeoutStream), /timed out waiting for first byte/);

    // 5. convertSmallWebmToMp4 respects timeout and cleans temp files
    const timedOutWebm = await convertSmallWebmToMp4(Buffer.from("webm-data"), {
      ffmpegBin: process.execPath,
      customArgs: () => ["-e", "setInterval(() => {}, 1000)"],
      timeoutMs: 120,
      maxConcurrent: 1,
    });
    assert.equal(timedOutWebm, null);

    // Healthy mock transcode writes outPath and succeeds under concurrency semaphore
    const [ok1, ok2] = await Promise.all([
      convertSmallWebmToMp4(Buffer.from("w1"), {
        ffmpegBin: process.execPath,
        customArgs: (_inPath, outPath) => [
          "-e",
          `require('node:fs').writeFileSync(${JSON.stringify(outPath)}, 'mp4-1')`,
        ],
        maxConcurrent: 1,
      }),
      convertSmallWebmToMp4(Buffer.from("w2"), {
        ffmpegBin: process.execPath,
        customArgs: (_inPath, outPath) => [
          "-e",
          `require('node:fs').writeFileSync(${JSON.stringify(outPath)}, 'mp4-2')`,
        ],
        maxConcurrent: 1,
      }),
    ]);
    assert.equal(ok1?.toString("utf8"), "mp4-1");
    assert.equal(ok2?.toString("utf8"), "mp4-2");
    await disposeActiveFfmpegProcesses();
  });

  await t.test("TgBridge enforces single-flight ensureClient, transient vs revoked restore, FILE_MIGRATE cap, streaming 30MB OOM limit, and scoped remux token", async () => {
    const tmpDir = makeTempDir("relay-tg-bridge-unit-");
    try {
      const cfg = makeBaseConfig(tmpDir);
      const internalSecret = "super-secret-internal-hmac-key";
      const emitted: Array<{ type: string; payload: Record<string, unknown> }> = [];
      const fakeManager = {
        emitExternal: (type: string, _sid: string, payload: Record<string, unknown>) => {
          emitted.push({ type, payload });
        },
      } as unknown as SessionManager;

      let clientCreateCount = 0;
      let getMeMode: "network_err" | "revoked" | "ok" = "network_err";
      let uploadGetFileCalls = 0;
      let dialogsIterCalls = 0;
      let activePeerLookups = 0;
      let maxConcurrentPeerLookups = 0;
      let capturedRemuxToken = "";
      let smallMediaDownloadCalls = 0;

      const makeFakeClient = (): TelegramClient => {
        clientCreateCount += 1;
        return {
          onError: { add: () => {} },
          onNewMessage: { add: () => {} },
          onEditMessage: { add: () => {} },
          onDeleteMessage: { add: () => {} },
          startUpdatesLoop: async () => {},
          destroy: async () => {},
          recreateDc: async () => {},
          getMe: async () => {
            if (getMeMode === "network_err") {
              throw new Error("ETIMEDOUT connect failed");
            }
            if (getMeMode === "revoked") {
              throw new Error("AUTH_KEY_UNREGISTERED");
            }
            return {
              id: 777,
              firstName: "TestUser",
              lastName: null,
              username: "tester",
              isPremium: false,
              raw: { phone: "123456" },
            };
          },
          getFolders: async () => ({ filters: [] }),
          iterDialogs: async function* () {
            dialogsIterCalls += 1;
            await new Promise((r) => setTimeout(r, 30));
          },
          getPeer: async (id: number) => {
            activePeerLookups += 1;
            maxConcurrentPeerLookups = Math.max(maxConcurrentPeerLookups, activePeerLookups);
            await new Promise((r) => setTimeout(r, 20));
            activePeerLookups -= 1;
            return {
              type: "user",
              id,
              firstName: `User${id}`,
              lastName: null,
              username: `u${id}`,
              isBot: false,
              isSelf: false,
              isVerified: false,
              photo: null,
            };
          },
          getMessages: async (_chatId: number, ids: number[]) => {
            const msgId = ids[0]!;
            if (msgId === 501) {
              // Document with fileSize: 0 (missing size!) whose stream exceeds smallMediaMaxBytes
              return [
                {
                  id: 501,
                  media: {
                    type: "document",
                    fileSize: 0,
                    fileName: "huge-unknown-size.bin",
                    mimeType: "application/octet-stream",
                    thumbnails: [],
                    raw: { _: "document", id: 501n, accessHash: 1n, fileReference: new Uint8Array(), dcId: 2, size: 0 },
                  },
                },
              ];
            }
            if (msgId === 502) {
              // Small document for concurrency dedupe test
              return [
                {
                  id: 502,
                  media: {
                    type: "document",
                    fileSize: 100,
                    fileName: "small.png",
                    mimeType: "image/png",
                    thumbnails: [],
                    raw: { _: "document", id: 502n, accessHash: 1n, fileReference: new Uint8Array(), dcId: 2, size: 100 },
                  },
                },
              ];
            }
            // Video message for remux & FILE_MIGRATE tests
            return [
              {
                id: msgId,
                media: {
                  type: "video",
                  codec: "hvc1",
                  duration: 60,
                  fileName: "clip.mkv",
                  mimeType: "video/x-matroska",
                  fileSize: SPARSE_BLOCK_SIZE,
                  thumbnails: [],
                  raw: {
                    _: "document",
                    id: BigInt(msgId),
                    accessHash: 1n,
                    fileReference: new Uint8Array([1, 2]),
                    dcId: 2,
                    size: SPARSE_BLOCK_SIZE,
                  },
                },
              },
            ];
          },
          downloadAsIterable: async function* (target: { fileName?: string }, opts?: { abortSignal?: AbortSignal }) {
            smallMediaDownloadCalls += 1;
            if (target?.fileName === "huge-unknown-size.bin") {
              for (let i = 0; i < 10; i++) {
                if (opts?.abortSignal?.aborted) return;
                yield Buffer.alloc(1024, 0xaa);
              }
              return;
            }
            await new Promise((r) => setTimeout(r, 25));
            yield Buffer.from("png-bytes");
          },
          call: async (req: { _: string }) => {
            if (req._ === "contacts.search") {
              return {
                users: Array.from({ length: 12 }, (_, i) => ({ _: "user", id: i + 1 })),
                chats: [],
              };
            }
            if (req._ === "upload.getFile") {
              uploadGetFileCalls += 1;
              const migErr = new tl.RpcError(303, "FILE_MIGRATE_4");
              throw migErr;
            }
            return {};
          },
        } as unknown as TelegramClient;
      };

      const bridge = new TgBridge(cfg, fakeManager, internalSecret, () => "http://127.0.0.1:4321", {
        clientFactory: () => makeFakeClient(),
        smallMediaMaxBytes: 4096, // 4KB cap for fast OOM test
        restoreRetryBaseMs: 60_000, // avoid firing timer during test
        remuxSpawner: (params) => {
          capturedRemuxToken = params.internalToken;
          return Readable.from([Buffer.from("mock-fmp4")]);
        },
      });

      try {
        // Create fake session file to trigger restoreExistingSession
        fs.writeFileSync(path.join(cfg.tgDir!, "session.sqlite"), "sqlite");

        // 1. Transient network error keeps state="error" (NOT logged_out!) and single-flights ensureClient
        getMeMode = "network_err";
        await Promise.all([bridge.restoreExistingSession(), bridge.restoreExistingSession()]);
        assert.equal(clientCreateCount, 1, "ensureClient must single-flight");
        assert.equal(bridge.getStatus().state, "error");

        // 2. AUTH_KEY_UNREGISTERED transitions cleanly to logged_out
        getMeMode = "revoked";
        await bridge.restoreExistingSession();
        assert.equal(bridge.getStatus().state, "logged_out");

        // 3. Successful restore -> ready
        getMeMode = "ok";
        await bridge.restoreExistingSession();
        assert.equal(bridge.getStatus().state, "ready");

        // 4. getDialogs concurrent dedupe
        await Promise.all([bridge.getDialogs({ refresh: true }), bridge.getDialogs({ refresh: true })]);
        assert.equal(dialogsIterCalls, 1, "getDialogs must deduplicate concurrent fetches");

        // 5. searchDialogs uses bounded concurrency (<= 5, > 1)
        const found = await bridge.searchDialogs("user");
        assert.equal(found.length, 12);
        assert.ok(maxConcurrentPeerLookups > 1 && maxConcurrentPeerLookups <= 5);

        // 6. getSmallMedia OOM guard when doc.fileSize === 0 rejects with 413
        await assert.rejects(
          () => bridge.getSmallMedia(-1001, 501),
          (err: unknown) => (err as { statusCode?: number }).statusCode === 413
        );

        // 7. getSmallMedia concurrent deduplication
        smallMediaDownloadCalls = 0;
        const [m1, m2] = await Promise.all([
          bridge.getSmallMedia(-1001, 502),
          bridge.getSmallMedia(-1001, 502),
        ]);
        assert.equal(smallMediaDownloadCalls, 1, "getSmallMedia must deduplicate concurrent downloads");
        assert.equal(m1?.bytes.toString("utf8"), "png-bytes");
        assert.equal(m2?.bytes.toString("utf8"), "png-bytes");

        // 8. openRemuxStream signs short-lived tg:raw:<chatId>:<msgId> scoped token (NOT raw internalSecret!)
        const remuxRes = await bridge.openRemuxStream(-100999, 88, 0);
        await readAllStream(remuxRes.stream);
        assert.notEqual(capturedRemuxToken, internalSecret);
        assert.equal(
          verifyScopedToken(internalSecret, capturedRemuxToken, "tg:raw:-100999:88"),
          true
        );
        assert.equal(
          verifyScopedToken(internalSecret, capturedRemuxToken, "tg:raw:-100999:89"),
          false
        );

        // 9. FILE_MIGRATE loop is strictly capped instead of infinite looping
        uploadGetFileCalls = 0;
        const rangeHandle = await bridge.openRangeStream(-100999, 77, "bytes=0-100");
        await assert.rejects(() => readAllStream(rangeHandle.stream), /FILE_MIGRATE/);
        assert.ok(uploadGetFileCalls <= 6, `expected bounded FILE_MIGRATE attempts, got ${uploadGetFileCalls}`);
      } finally {
        await bridge.close();
      }
    } finally {
      fs.rmSync(tmpDir, { recursive: true, force: true });
    }
  });

  await t.test("Telegram routes enforce media-ticket, scoped /internal/tg/raw, HEAD Range, 416/200 Range, security headers, remux 502, upload 413, prewarm limit, and strict IDs", async () => {
    const tmpDir = makeTempDir("relay-tg-routes-");
    const fakeVideo = crypto.randomBytes(900_000);
    const sparse = new SparseVideoCache({ cacheDir: tmpDir });

    let smallMediaOverride: TgBinaryAsset | null = {
      bytes: Buffer.from("<script>alert(1)</script>"),
      mimeType: "text/html",
      fileName: "evil.html",
    };
    let failRemuxBeforeFirstByte = false;
    let prewarmDelayMs = 0;

    const mockBridge = createMockTgBridge(sparse, fakeVideo, {
      getSmallMedia: async () => smallMediaOverride,
      prewarmVideo: async () => {
        if (prewarmDelayMs > 0) {
          await new Promise((r) => setTimeout(r, prewarmDelayMs));
        }
      },
      openRemuxStream: async () => {
        if (failRemuxBeforeFirstByte) {
          const failing = new Readable({
            read() {
              process.nextTick(() => this.destroy(new Error("ffmpeg crashed immediately")));
            },
          });
          return { mimeType: "video/mp4", stream: failing };
        }
        return {
          mimeType: "video/mp4",
          stream: Readable.from([Buffer.from("fmp4-bytes")]),
        };
      },
    });

    const cfg = makeBaseConfig(tmpDir);
    const srv = await createRelayServer(cfg, [], { tgBridge: mockBridge });
    try {
      const bearer = { authorization: "Bearer secret-relay-token" };

      // 1. Auth required
      assert.equal((await srv.app.inject({ method: "GET", url: "/api/tg/status" })).statusCode, 401);

      // 2. Strict numeric chatId / msgId validation (trailing junk -> 400)
      assert.equal(
        (await srv.app.inject({ method: "GET", url: "/api/tg/stream/-100123abc/77", headers: bearer })).statusCode,
        400
      );
      assert.equal(
        (await srv.app.inject({ method: "GET", url: "/api/tg/stream/-100123/77xyz", headers: bearer })).statusCode,
        400
      );
      assert.equal(
        (
          await srv.app.inject({
            method: "POST",
            url: "/api/tg/media-ticket",
            headers: bearer,
            payload: { chatId: "123abc", msgId: 77 },
          })
        ).statusCode,
        400
      );

      // 3. POST /api/tg/media-ticket issues 4h scoped ticket accepted by stream/media/remux for exact (chatId, msgId) only
      const ticketRes = await srv.app.inject({
        method: "POST",
        url: "/api/tg/media-ticket",
        headers: bearer,
        payload: { chatId: "-100123456", msgId: 77 },
      });
      assert.equal(ticketRes.statusCode, 200);
      const ticket = ticketRes.json() as {
        ok: boolean;
        sig: string;
        scope: string;
        expiresAt: number;
      };
      assert.equal(ticket.ok, true);
      assert.equal(ticket.scope, "tg:media:-100123456:77");
      assert.ok(ticket.sig.startsWith("v1."));
      assert.ok(ticket.expiresAt > Date.now() + 14_000 * 1000);

      // Valid ?sig= streams bytes with 206 + security headers
      const sigStreamRes = await srv.app.inject({
        method: "GET",
        url: `/api/tg/stream/-100123456/77?sig=${encodeURIComponent(ticket.sig)}`,
        headers: { range: "bytes=500000-550000" },
      });
      assert.equal(sigStreamRes.statusCode, 206);
      assert.equal(sigStreamRes.headers["content-range"], `bytes 500000-550000/${fakeVideo.length}`);
      assert.equal(sigStreamRes.headers["x-content-type-options"], "nosniff");
      assert.equal(sigStreamRes.headers["content-security-policy"], "default-src 'none'; sandbox");
      assert.deepEqual(sigStreamRes.rawPayload, fakeVideo.subarray(500000, 550001));

      // Same ?sig= is REJECTED for a different msgId or chatId
      const wrongMsgSig = await srv.app.inject({
        method: "GET",
        url: `/api/tg/stream/-100123456/78?sig=${encodeURIComponent(ticket.sig)}`,
      });
      assert.equal(wrongMsgSig.statusCode, 401);

      // 4. Non-bytes Range returns 200 OK (never 206); malformed bytes Range returns 416 with Content-Range
      const nonBytesRes = await srv.app.inject({
        method: "GET",
        url: `/api/tg/stream/-100123456/77?sig=${encodeURIComponent(ticket.sig)}`,
        headers: { range: "items=0-5" },
      });
      assert.equal(nonBytesRes.statusCode, 200);
      assert.equal(nonBytesRes.headers["content-range"], undefined);

      const invalidRangeRes = await srv.app.inject({
        method: "GET",
        url: `/api/tg/stream/-100123456/77?sig=${encodeURIComponent(ticket.sig)}`,
        headers: { range: "bytes=0abc-10" },
      });
      assert.equal(invalidRangeRes.statusCode, 416);
      assert.equal(invalidRangeRes.headers["content-range"], `bytes */${fakeVideo.length}`);

      // 5. HEAD /api/tg/stream honors Range header (206 & 416)
      const headPartial = await srv.app.inject({
        method: "HEAD",
        url: `/api/tg/stream/-100123456/77?sig=${encodeURIComponent(ticket.sig)}`,
        headers: { range: "bytes=0-1023" },
      });
      assert.equal(headPartial.statusCode, 206);
      assert.equal(headPartial.headers["content-length"], "1024");
      assert.equal(headPartial.headers["content-range"], `bytes 0-1023/${fakeVideo.length}`);

      const head416 = await srv.app.inject({
        method: "HEAD",
        url: `/api/tg/stream/-100123456/77?sig=${encodeURIComponent(ticket.sig)}`,
        headers: { range: "bytes=99999999-" },
      });
      assert.equal(head416.statusCode, 416);

      // 6. Dangerous HTML/SVG media forced to attachment + application/octet-stream + nosniff + sandbox CSP
      const htmlMedia = await srv.app.inject({
        method: "GET",
        url: `/api/tg/media/-100123456/77?sig=${encodeURIComponent(ticket.sig)}`,
      });
      assert.equal(htmlMedia.statusCode, 200);
      assert.equal(htmlMedia.headers["content-type"], "application/octet-stream");
      assert.ok(String(htmlMedia.headers["content-disposition"]).startsWith("attachment;"));
      assert.equal(htmlMedia.headers["x-content-type-options"], "nosniff");
      assert.equal(htmlMedia.headers["content-security-policy"], "default-src 'none'; sandbox");

      smallMediaOverride = {
        bytes: Buffer.from("<svg onload=alert(1)></svg>"),
        mimeType: "image/svg+xml",
        fileName: "icon.svg",
      };
      const svgMedia = await srv.app.inject({
        method: "GET",
        url: "/api/tg/media/-100123456/77",
        headers: bearer,
      });
      assert.equal(svgMedia.statusCode, 200);
      assert.equal(svgMedia.headers["content-type"], "application/octet-stream");
      assert.ok(String(svgMedia.headers["content-disposition"]).startsWith("attachment;"));

      // 7. /internal/tg/raw rejects legacy bare internalSecret by default AND rejects wrong-scope token, accepts exact tg:raw scoped token
      const bareInternal = await srv.app.inject({
        method: "GET",
        url: "/internal/tg/raw/-100123456/77",
        headers: { "x-relay-internal-token": srv.internalSecret },
      });
      assert.equal(bareInternal.statusCode, 403, "bare global internalSecret must be rejected by default");

      const wrongScopeInternal = await srv.app.inject({
        method: "GET",
        url: "/internal/tg/raw/-100123456/77",
        headers: {
          "x-relay-internal-token": srv.signScopedToken("tg:raw:-100123456:78", 600),
        },
      });
      assert.equal(wrongScopeInternal.statusCode, 403);

      const spoofedInternal = await srv.app.inject({
        method: "GET",
        url: "/internal/tg/raw/-100123456/77",
        headers: {
          "x-forwarded-for": "1.2.3.4",
          "x-relay-internal-token": srv.signScopedToken("tg:raw:-100123456:77", 600),
        },
      });
      assert.equal(spoofedInternal.statusCode, 403);

      const validInternal = await srv.app.inject({
        method: "GET",
        url: "/internal/tg/raw/-100123456/77",
        headers: {
          "x-relay-internal-token": srv.signScopedToken("tg:raw:-100123456:77", 600),
          range: "bytes=0-1023",
        },
      });
      assert.equal(validInternal.statusCode, 206);
      assert.deepEqual(validInternal.rawPayload, fakeVideo.subarray(0, 1024));

      // 8. /api/tg/remux waits for first byte: returns 200 + headers on healthy stream, 502 on pre-first-byte failure
      failRemuxBeforeFirstByte = false;
      const remuxOk = await srv.app.inject({
        method: "GET",
        url: `/api/tg/remux/-100123456/77?sig=${encodeURIComponent(ticket.sig)}`,
      });
      assert.equal(remuxOk.statusCode, 200);
      assert.equal(remuxOk.body, "fmp4-bytes");
      assert.equal(remuxOk.headers["x-content-type-options"], "nosniff");
      assert.equal(remuxOk.headers["content-security-policy"], "default-src 'none'; sandbox");

      failRemuxBeforeFirstByte = true;
      const remuxFail = await srv.app.inject({
        method: "GET",
        url: `/api/tg/remux/-100123456/77?sig=${encodeURIComponent(ticket.sig)}`,
      });
      assert.equal(remuxFail.statusCode, 502);

      // 9. POST /api/tg/prewarm deduplicates in-flight and returns 429 when concurrency cap exceeded
      prewarmDelayMs = 150;
      const [pw1, pw1Dup, pw2, pw3, pw4] = await Promise.all([
        srv.app.inject({ method: "POST", url: "/api/tg/prewarm/-1001/1", headers: bearer }),
        srv.app.inject({ method: "POST", url: "/api/tg/prewarm/-1001/1", headers: bearer }),
        srv.app.inject({ method: "POST", url: "/api/tg/prewarm/-1001/2", headers: bearer }),
        srv.app.inject({ method: "POST", url: "/api/tg/prewarm/-1001/3", headers: bearer }),
        srv.app.inject({ method: "POST", url: "/api/tg/prewarm/-1001/4", headers: bearer }),
      ]);
      assert.equal(pw1.statusCode, 200);
      assert.equal(pw1Dup.statusCode, 200);
      assert.equal((pw1Dup.json() as { deduplicated?: boolean }).deduplicated, true);
      assert.equal(pw2.statusCode, 200);
      assert.equal(pw3.statusCode, 200);
      assert.equal(pw4.statusCode, 429);
      await new Promise((r) => setTimeout(r, 180));
    } finally {
      await srv.close();
      fs.rmSync(tmpDir, { recursive: true, force: true });
    }
  });

  await t.test("POST /api/tg/chats/:chatId/upload rejects truncated uploads with 413 and always cleans up temp files", async () => {
    const tmpDir = makeTempDir("relay-tg-upload-");
    const sparse = new SparseVideoCache({ cacheDir: tmpDir });
    const uploadedPaths: string[] = [];
    const mockBridge = createMockTgBridge(sparse, Buffer.alloc(1024), {
      sendUploadedMedia: async (chatId, input) => {
        uploadedPaths.push(input.diskPath);
        assert.ok(fs.existsSync(input.diskPath), "temp file should exist during bridge send");
        return {
          id: 200,
          chatId,
          topicId: null,
          groupedId: null,
          isOutgoing: true,
          isChannelPost: false,
          isService: false,
          serviceText: null,
          isPinned: false,
          isEdited: false,
          isContentProtected: false,
          date: Date.now(),
          views: null,
          forwards: null,
          senderId: 42,
          senderName: "Makima",
          senderRank: null,
          senderAvatarUrl: null,
          forwardFromName: null,
          text: "",
          entities: [],
          replyTo: null,
          media: null,
          inlineButtons: [],
          reactions: [],
          commentsCount: null,
          canGetComments: false,
        };
      },
    });

    const app = Fastify();
    await app.register(multipart);
    registerTgRoutes(app, mockBridge, "test-secret", { maxUploadBytes: 512 });

    const buildMultipart = (filename: string, payload: Buffer) => {
      const boundary = "----RelayTestBoundary123";
      const body = Buffer.concat([
        Buffer.from(
          `--${boundary}\r\nContent-Disposition: form-data; name="file"; filename="${filename}"\r\nContent-Type: application/octet-stream\r\n\r\n`
        ),
        payload,
        Buffer.from(`\r\n--${boundary}--\r\n`),
      ]);
      return {
        headers: { "content-type": `multipart/form-data; boundary=${boundary}` },
        payload: body,
      };
    };

    try {
      // 1. Valid upload with huge filename succeeds and cleans up temp file afterwards
      const okForm = buildMultipart(`${"a".repeat(300)}.bin`, Buffer.alloc(128, 0x33));
      const okRes = await app.inject({
        method: "POST",
        url: "/api/tg/chats/-100555/upload",
        ...okForm,
      });
      assert.equal(okRes.statusCode, 200);
      assert.equal(uploadedPaths.length, 1);
      assert.equal(fs.existsSync(uploadedPaths[0]!), false, "temp upload file must be deleted after send");

      // 2. Oversized upload triggers truncation -> returns 413, does NOT call sendUploadedMedia, leaves no temp files
      const beforeTmpCount = fs
        .readdirSync(os.tmpdir())
        .filter((n) => n.startsWith("relay-tg-up-")).length;
      const bigForm = buildMultipart("too-large.bin", Buffer.alloc(2048, 0x77));
      const bigRes = await app.inject({
        method: "POST",
        url: "/api/tg/chats/-100555/upload",
        ...bigForm,
      });
      assert.equal(bigRes.statusCode, 413);
      assert.equal(uploadedPaths.length, 1, "truncated upload must NOT be sent to Telegram");
      const afterTmpCount = fs
        .readdirSync(os.tmpdir())
        .filter((n) => n.startsWith("relay-tg-up-")).length;
      assert.equal(afterTmpCount, beforeTmpCount, "truncated temp upload file must be cleaned up");
    } finally {
      await app.close();
      await sparse.close();
      fs.rmSync(tmpDir, { recursive: true, force: true });
    }
  });
});
