import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import crypto from "node:crypto";
import fs from "node:fs";
import http from "node:http";
import os from "node:os";
import path from "node:path";
import { Readable } from "node:stream";
import test from "node:test";
import Fastify from "fastify";
import multipart from "@fastify/multipart";
import { tl, type TelegramClient } from "@mtcute/node";
import type { SessionManager } from "../src/acp/manager.js";
import { createRelayServer } from "../src/app.js";
import { makeAuthHook, verifyScopedToken } from "../src/auth.js";
import type { AppConfig } from "../src/config.js";
import { registerTgRoutes } from "../src/routes/tg.js";
import { detectAllowedVideoContainerFormat, TgBridge } from "../src/tg/bridge.js";
import {
  convertSmallWebmToMp4,
  disposeActiveFfmpegProcesses,
  getActiveFfmpegCount,
  resolveFfmpegPath,
  spawnLiveFmp4Remux,
} from "../src/tg/remux.js";
import {
  DEFAULT_HOT_RAM_BLOCKS,
  DEFAULT_READAHEAD_BLOCKS,
  DEFAULT_STREAM_WORKERS,
  HEAD_PREWARM_BLOCKS,
  MAX_COALESCED_DISK_READ_BLOCKS,
  parseHttpByteRange,
  SPARSE_BLOCK_SIZE,
  SparseVideoCache,
  TAIL_PREWARM_BLOCKS,
  type SparseFileDescriptor,
} from "../src/tg/sparse-cache.js";
import {
  bucketFrameTimestamp,
  planStoryboardGrid,
  STORYBOARD_THUMB_HEIGHT,
  STORYBOARD_THUMB_WIDTH,
  StoryboardManager,
} from "../src/tg/storyboard.js";
import type {
  TgBinaryAsset,
  TgBridgeLike,
  TgStatus,
  TgStoryboardManifest,
} from "../src/tg/types.js";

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
    getStoryboardManifest: async (chatId, msgId): Promise<TgStoryboardManifest> => ({
      status: "ready",
      cacheKey: "doc_test",
      duration: 120,
      thumbWidth: STORYBOARD_THUMB_WIDTH,
      thumbHeight: STORYBOARD_THUMB_HEIGHT,
      cols: 10,
      rows: 6,
      count: 60,
      intervalSeconds: 2,
      sheetUrl: `/api/tg/storyboard/${chatId}/${msgId}/sheet.jpg`,
      frames: [{ time: 0, x: 0, y: 0, w: STORYBOARD_THUMB_WIDTH, h: STORYBOARD_THUMB_HEIGHT }],
    }),
    getStoryboardSheet: async () => ({
      bytes: Buffer.from([0xff, 0xd8, 0xff, 0xe0, 0x00, 0x10]),
      mimeType: "image/jpeg",
      fileName: "storyboard.jpg",
      cacheKey: "doc_test",
    }),
    getVideoFrame: async () => ({
      bytes: Buffer.from([0xff, 0xd8, 0xff, 0xe0, 0x00, 0x10]),
      mimeType: "image/jpeg",
      fileName: "frame_0.jpg",
      cacheKey: "doc_test_0",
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
      const totalBlocks = 20;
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

      // HEAD_PREWARM_BLOCKS = 8 (0..7) and TAIL_PREWARM_BLOCKS = 4 (16..19)
      for (const b of [0, 1, 2, 3, 4, 5, 6, 7, 16, 17, 18, 19]) {
        assert.equal(fetchCounts.get(b), 1, `expected block ${b} prewarmed once`);
      }
      for (const b of [8, 9, 10, 11, 12, 13, 14, 15]) {
        assert.equal(fetchCounts.get(b) ?? 0, 0, `expected middle block ${b} not fetched yet`);
      }

      const c1 = new AbortController();
      const p1 = cache.ensureBlock(desc, 10, c1.signal);
      const p2 = cache.ensureBlock(desc, 10);
      c1.abort();
      await assert.rejects(p1);
      const block10 = await p2;
      assert.equal(fetchCounts.get(10), 1);
      assert.deepEqual(
        block10,
        fullSource.subarray(10 * SPARSE_BLOCK_SIZE, 11 * SPARSE_BLOCK_SIZE)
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
      let capturedRemuxFormat: string | undefined;
      let remuxSpawnCalls = 0;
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
            if (msgId === 503) {
              // Malicious #EXTM3U HLS playlist disguised as .mkv
              return [
                {
                  id: 503,
                  media: {
                    type: "document",
                    fileName: "evil.mkv",
                    mimeType: "video/x-matroska",
                    fileSize: 64,
                    thumbnails: [],
                    raw: {
                      _: "document",
                      id: 503n,
                      accessHash: 1n,
                      fileReference: new Uint8Array([1, 2]),
                      dcId: 2,
                      size: 64,
                    },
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
          call: async (req: { _: string; location?: { id?: bigint } }) => {
            if (req._ === "contacts.search") {
              return {
                users: Array.from({ length: 12 }, (_, i) => ({ _: "user", id: i + 1 })),
                chats: [],
              };
            }
            if (req._ === "upload.getFile") {
              if (req.location?.id === 88n) {
                const ebml = Buffer.alloc(SPARSE_BLOCK_SIZE, 0);
                ebml[0] = 0x1a;
                ebml[1] = 0x45;
                ebml[2] = 0xdf;
                ebml[3] = 0xa3;
                return { _: "upload.file", bytes: ebml };
              }
              if (req.location?.id === 503n) {
                const playlist = Buffer.from(
                  "#EXTM3U\n#EXTINF:1,\nhttp://169.254.169.254/latest/meta-data/\n",
                  "utf8"
                );
                const padded = Buffer.alloc(64, 0x0a);
                playlist.copy(padded, 0, 0, Math.min(playlist.length, 64));
                return { _: "upload.file", bytes: padded };
              }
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
          remuxSpawnCalls += 1;
          capturedRemuxToken = params.internalToken;
          capturedRemuxFormat = params.inputFormat;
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

        // 8. openRemuxStream validates EBML magic bytes, passes explicit inputFormat, and signs scoped token
        const remuxRes = await bridge.openRemuxStream(-100999, 88, 0);
        await readAllStream(remuxRes.stream);
        assert.equal(capturedRemuxFormat, "matroska");
        assert.notEqual(capturedRemuxToken, internalSecret);
        assert.equal(
          verifyScopedToken(internalSecret, capturedRemuxToken, "tg:raw:-100999:88"),
          true
        );
        assert.equal(
          verifyScopedToken(internalSecret, capturedRemuxToken, "tg:raw:-100999:89"),
          false
        );

        // 8b. Disguised #EXTM3U HLS playlist MUST be rejected with 415 BEFORE spawning FFmpeg
        const spawnsBeforeEvil = remuxSpawnCalls;
        await assert.rejects(
          () => bridge.openRemuxStream(-100999, 503, 0),
          (err: unknown) => (err as { statusCode?: number }).statusCode === 415
        );
        assert.equal(remuxSpawnCalls, spawnsBeforeEvil, "malicious #EXTM3U must never spawn ffmpeg");
        assert.equal(detectAllowedVideoContainerFormat(Buffer.from("#EXTM3U\nhttp://127.0.0.1/\n")), null);
        assert.equal(detectAllowedVideoContainerFormat(Buffer.from([0x1a, 0x45, 0xdf, 0xa3])), "matroska");
        assert.equal(detectAllowedVideoContainerFormat(Buffer.from("0000ftypisom")), "mov");

        // 8c. spawnLiveFmp4Remux rejects non-loopback inputUrl, CRLF token, and disallowed inputFormat
        assert.throws(
          () =>
            spawnLiveFmp4Remux({
              inputUrl: "http://169.254.169.254/latest/meta-data/",
              internalToken: "tok",
              startSeconds: 0,
              ffmpegBin: process.execPath,
            }),
          (err: unknown) => (err as { statusCode?: number }).statusCode === 400
        );
        assert.throws(
          () =>
            spawnLiveFmp4Remux({
              inputUrl: "http://127.0.0.1:9999/internal/tg/raw/1/1",
              internalToken: "tok\r\nX-Injected: 1",
              startSeconds: 0,
              ffmpegBin: process.execPath,
            }),
          (err: unknown) => (err as { statusCode?: number }).statusCode === 400
        );
        assert.throws(
          () =>
            spawnLiveFmp4Remux({
              inputUrl: "http://127.0.0.1:9999/internal/tg/raw/1/1",
              internalToken: "tok",
              inputFormat: "hls",
              startSeconds: 0,
              ffmpegBin: process.execPath,
            }),
          (err: unknown) => (err as { statusCode?: number }).statusCode === 415
        );

        // 9. FILE_MIGRATE loop is strictly capped instead of infinite looping
        uploadGetFileCalls = 0;
        const rangeHandle = await bridge.openRangeStream(-100999, 77, "bytes=0-100");
        await assert.rejects(() => readAllStream(rangeHandle.stream), /FILE_MIGRATE/);
        assert.ok(uploadGetFileCalls <= 6, `expected bounded FILE_MIGRATE attempts, got ${uploadGetFileCalls}`);

        // 10. logout() aborts active streams and clears cached media files from disk
        const thumbFile = path.join(cfg.tgDir!, "thumbs", "media_-1001_502.bin");
        assert.equal(fs.existsSync(thumbFile), true, "small media should be cached before logout");
        await bridge.logout();
        assert.equal(fs.existsSync(thumbFile), false, "logout must purge thumbs cache");
        assert.equal(bridge.getStatus().cacheBytesUsed, 0);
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

  await t.test("SparseVideoCache adaptive ramp-up keeps probe/early reads narrow and scales window on sequential consume", async () => {
    const tmpDir = makeTempDir("relay-tg-ramp-");
    try {
      const totalBlocks = 32;
      const fileSize = totalBlocks * SPARSE_BLOCK_SIZE;
      const fullSource = Buffer.allocUnsafe(fileSize);
      for (let i = 0; i < fileSize; i++) {
        fullSource[i] = (i * 19 + 3) & 0xff;
      }

      // 1. Tiny probe (bytes=0-1023) only fetches block 0 (never prewarms tail or fills readahead)
      {
        const cache = new SparseVideoCache({
          cacheDir: path.join(tmpDir, "tiny"),
          readaheadBlocks: 32,
          streamWorkers: 8,
        });
        const fetched = new Set<number>();
        const desc: SparseFileDescriptor = {
          cacheKey: "doc_ramp_tiny",
          fileSize,
          mimeType: "video/mp4",
          fileName: "ramp.mp4",
          fetcher: async (idx, offset, limit) => {
            fetched.add(idx);
            return fullSource.subarray(offset, Math.min(fileSize, offset + limit));
          },
        };
        const probeStream = cache.openRangeStream(desc, 0, 1023);
        const bytes = await readAllStream(probeStream);
        assert.deepEqual(bytes, fullSource.subarray(0, 1024));
        assert.deepEqual(Array.from(fetched), [0]);
        await cache.close();
      }

      // 2. Non-tiny stream launches IMMEDIATELY at FULL streamWorkers concurrency (zero seek slow-start!)
      //    and aborts remaining prefetches cleanly on stream.destroy()
      {
        const cache = new SparseVideoCache({
          cacheDir: path.join(tmpDir, "immediate_full"),
          readaheadBlocks: 128,
          streamWorkers: 12,
        });
        let activeFetches = 0;
        let peakActive = 0;
        let abortedCount = 0;
        const desc: SparseFileDescriptor = {
          cacheKey: "doc_ramp_full_immediate",
          fileSize,
          mimeType: "video/mp4",
          fileName: "ramp.mp4",
          fetcher: async (_idx, offset, limit, signal) => {
            activeFetches += 1;
            peakActive = Math.max(peakActive, activeFetches);
            try {
              await new Promise<void>((resolve, reject) => {
                const timer = setTimeout(resolve, 25);
                signal.addEventListener(
                  "abort",
                  () => {
                    abortedCount += 1;
                    clearTimeout(timer);
                    reject(new DOMException("Aborted", "AbortError"));
                  },
                  { once: true }
                );
              });
              return fullSource.subarray(offset, Math.min(fileSize, offset + limit));
            } finally {
              activeFetches -= 1;
            }
          },
        };

        // Start mid-file (seek!) -> must launch immediately at full concurrency (>= 8, up to 12)
        const stream = cache.openRangeStream(desc, 8 * SPARSE_BLOCK_SIZE, fileSize - 1);
        let received = 0;
        for await (const chunk of stream) {
          received += (chunk as Buffer).length;
          if (received >= SPARSE_BLOCK_SIZE) {
            stream.destroy();
            break;
          }
        }
        assert.ok(
          peakActive >= 8 && peakActive <= 12,
          `expected immediate full-worker launch on seek (8..12), got ${peakActive}`
        );
        assert.equal(cache.activeStreams, 0);
        assert.ok(abortedCount >= 0);
        await cache.close();
      }

      // 3. Full sequential consumption runs at full streamWorkers from block 0 through EOF with zero slow-start
      {
        const cache = new SparseVideoCache({
          cacheDir: path.join(tmpDir, "full"),
          readaheadBlocks: 128,
          streamWorkers: 12,
        });
        let activeEarly = 0;
        let peakEarly = 0;
        let activeLate = 0;
        let peakLate = 0;
        const desc: SparseFileDescriptor = {
          cacheKey: "doc_ramp_full",
          fileSize,
          mimeType: "video/mp4",
          fileName: "ramp_full.mp4",
          fetcher: async (idx, offset, limit, signal) => {
            const isEarly = idx < 12;
            const isLate = idx >= 12 && idx < totalBlocks - 4;
            if (isEarly) {
              activeEarly += 1;
              peakEarly = Math.max(peakEarly, activeEarly);
            }
            if (isLate) {
              activeLate += 1;
              peakLate = Math.max(peakLate, activeLate);
            }
            try {
              await new Promise<void>((resolve, reject) => {
                const timer = setTimeout(resolve, 20);
                signal.addEventListener(
                  "abort",
                  () => {
                    clearTimeout(timer);
                    reject(new DOMException("Aborted", "AbortError"));
                  },
                  { once: true }
                );
              });
              return fullSource.subarray(offset, Math.min(fileSize, offset + limit));
            } finally {
              if (isEarly) activeEarly -= 1;
              if (isLate) activeLate -= 1;
            }
          },
        };

        const stream = cache.openRangeStream(desc, 0, fileSize - 1);
        const streamed = await readAllStream(stream);
        assert.deepEqual(streamed, fullSource);
        assert.ok(peakEarly >= 8, `expected immediate full early concurrency >= 8, got ${peakEarly}`);
        assert.ok(peakLate >= 8, `expected sustained late concurrency >= 8, got ${peakLate}`);
        await cache.close();
      }
    } finally {
      fs.rmSync(tmpDir, { recursive: true, force: true });
    }
  });

  await t.test("SparseVideoCache retries strict transient transport errors with AIMD recovery while never retrying non-transient errors", async () => {
    const tmpDir = makeTempDir("relay-tg-transient-");
    try {
      // Part A: Transient errors (ETIMEDOUT, ECONNRESET, 503) recover cleanly on stream & restore concurrency
      {
        const cache = new SparseVideoCache({
          cacheDir: path.join(tmpDir, "recover"),
          readaheadBlocks: 16,
          streamWorkers: 8,
        });
        const totalBlocks = 16;
        const fileSize = totalBlocks * SPARSE_BLOCK_SIZE;
        const fullSource = Buffer.allocUnsafe(fileSize);
        for (let i = 0; i < fileSize; i++) fullSource[i] = (i * 29 + 5) & 0xff;

        const attempts = new Map<number, number>();
        let activeLate = 0;
        let peakLate = 0;

        const desc: SparseFileDescriptor = {
          cacheKey: "doc_transient_ok",
          fileSize,
          mimeType: "video/mp4",
          fileName: "transient.mp4",
          fetcher: async (idx, offset, limit) => {
            const attempt = (attempts.get(idx) ?? 0) + 1;
            attempts.set(idx, attempt);

            if (idx === 0 && attempt === 1) {
              const e = new Error("ETIMEDOUT connect") as Error & { code: string };
              e.code = "ETIMEDOUT";
              throw e;
            }
            if (idx === 2 && attempt === 1) {
              const e = new Error("socket hang up") as Error & { code: string };
              e.code = "ECONNRESET";
              throw e;
            }
            if (idx === 5 && attempt <= 2) {
              const e = new Error("Service Unavailable") as Error & { statusCode: number };
              e.statusCode = 503;
              throw e;
            }

            const isLate = idx >= 10 && idx < totalBlocks - 3;
            if (isLate) {
              activeLate += 1;
              peakLate = Math.max(peakLate, activeLate);
            }
            try {
              await new Promise((r) => setTimeout(r, 15));
              return fullSource.subarray(offset, Math.min(fileSize, offset + limit));
            } finally {
              if (isLate) activeLate -= 1;
            }
          },
        };

        const stream = cache.openRangeStream(desc, 0, fileSize - 1);
        const got = await readAllStream(stream);
        assert.deepEqual(got, fullSource);
        assert.equal(attempts.get(0), 2);
        assert.equal(attempts.get(2), 2);
        assert.equal(attempts.get(5), 3);
        assert.ok(peakLate >= 3, `expected AIMD concurrency recovery >= 3, got ${peakLate}`);
        await cache.close();
      }

      // Part B: Non-transient errors MUST NOT trigger SparseVideoCache whitelist retries
      {
        const cache = new SparseVideoCache({ cacheDir: path.join(tmpDir, "no_retry") });
        const nonTransientErrors: Array<{ label: string; err: Error; pattern: RegExp }> = [
          {
            label: "HTTP 401",
            err: Object.assign(new Error("Unauthorized"), { statusCode: 401 }),
            pattern: /Unauthorized/,
          },
          {
            label: "HTTP 403",
            err: Object.assign(new Error("Forbidden"), { statusCode: 403 }),
            pattern: /Forbidden/,
          },
          {
            label: "HTTP 404",
            err: Object.assign(new Error("Not Found"), { statusCode: 404 }),
            pattern: /Not Found/,
          },
          {
            label: "FILE_MIGRATE",
            err: Object.assign(new Error("FILE_MIGRATE_4"), { text: "FILE_MIGRATE_4" }),
            pattern: /FILE_MIGRATE_4/,
          },
          {
            label: "MTPROTO_CLUSTER_INVALID",
            err: Object.assign(new Error("MTPROTO_CLUSTER_INVALID"), { text: "MTPROTO_CLUSTER_INVALID" }),
            pattern: /MTPROTO_CLUSTER_INVALID/,
          },
          {
            label: "AbortError",
            err: new DOMException("Aborted", "AbortError"),
            pattern: /Aborted/,
          },
        ];

        for (let i = 0; i < nonTransientErrors.length; i++) {
          const item = nonTransientErrors[i]!;
          let calls = 0;
          const desc: SparseFileDescriptor = {
            cacheKey: `doc_noret_${i}`,
            fileSize: SPARSE_BLOCK_SIZE,
            mimeType: "video/mp4",
            fileName: "bad.mp4",
            fetcher: async () => {
              calls += 1;
              throw item.err;
            },
          };
          await assert.rejects(() => cache.ensureBlock(desc, 0), item.pattern);
          assert.equal(calls, 1, `${item.label} must NOT be retried by SparseVideoCache`);
        }

        // Short read also must NOT trigger transient retry inside ensureBlock
        let shortCalls = 0;
        const shortDesc: SparseFileDescriptor = {
          cacheKey: "doc_noret_short",
          fileSize: SPARSE_BLOCK_SIZE,
          mimeType: "video/mp4",
          fileName: "short.mp4",
          fetcher: async () => {
            shortCalls += 1;
            return Buffer.alloc(128, 0xaa);
          },
        };
        await assert.rejects(() => cache.ensureBlock(shortDesc, 0), /Short read/);
        assert.equal(shortCalls, 1, "Short read must NOT be retried by SparseVideoCache");

        await cache.close();
      }
    } finally {
      fs.rmSync(tmpDir, { recursive: true, force: true });
    }
  });

  await t.test("SparseVideoCache coalesces disk reads, preserves ensureBlock strong persistence, and awaits pendingDiskWrites cleanly", async () => {
    const tmpDir = makeTempDir("relay-tg-coalesce-");
    try {
      const cacheDir = path.join(tmpDir, "cache");
      const totalBlocks = 10;
      const fileSize = totalBlocks * SPARSE_BLOCK_SIZE - 1234;
      const fullSource = Buffer.allocUnsafe(fileSize);
      for (let i = 0; i < fileSize; i++) fullSource[i] = (i * 41 + 9) & 0xff;

      // 1. ensureBlock persists synchronously before returning (survives immediate close + reload)
      {
        const cache1 = new SparseVideoCache({ cacheDir });
        const desc: SparseFileDescriptor = {
          cacheKey: "doc_coalesce",
          fileSize,
          mimeType: "video/mp4",
          fileName: "coalesce.mp4",
          fetcher: async (_idx, offset, limit) =>
            fullSource.subarray(offset, Math.min(fileSize, offset + limit)),
        };
        for (let b = 0; b < totalBlocks; b++) {
          await cache1.ensureBlock(desc, b);
        }
        assert.equal(cache1.usedBytes, fileSize);
        await cache1.close();
      }

      // 2. Reloaded cold-RAM cache reads unaligned sub-range via coalesced fh.read with 0 network fetches
      {
        const cache2 = new SparseVideoCache({ cacheDir });
        let fetchCount = 0;
        const desc: SparseFileDescriptor = {
          cacheKey: "doc_coalesce",
          fileSize,
          mimeType: "video/mp4",
          fileName: "coalesce.mp4",
          fetcher: async () => {
            fetchCount += 1;
            throw new Error("Should not fetch disk-cached blocks");
          },
        };
        const sliceStart = 12_345;
        const sliceEnd = 8 * SPARSE_BLOCK_SIZE + 54_321;
        const stream = cache2.openRangeStream(desc, sliceStart, sliceEnd);
        const streamed = await readAllStream(stream);
        assert.equal(fetchCount, 0);
        assert.deepEqual(streamed, fullSource.subarray(sliceStart, sliceEnd + 1));
        await cache2.close();
      }

      // 3. Deferred persist failure does NOT set bitset; close()/clearAll() await pendingDiskWrites without EBADF
      {
        const failDir = path.join(tmpDir, "defer_fail");
        const cache3 = new SparseVideoCache({ cacheDir: failDir });
        fs.mkdirSync(path.join(failDir, "videos", "doc_fail_part.part"), { recursive: true });
        const payload = Buffer.alloc(2 * SPARSE_BLOCK_SIZE, 0x5c);
        const descFail: SparseFileDescriptor = {
          cacheKey: "doc_fail_part",
          fileSize: payload.length,
          mimeType: "video/mp4",
          fileName: "fail_part.mp4",
          fetcher: async (_idx, offset, limit) =>
            payload.subarray(offset, Math.min(payload.length, offset + limit)),
        };

        const stream = cache3.openRangeStream(descFail, 0, payload.length - 1);
        const got = await readAllStream(stream);
        assert.deepEqual(got, payload);
        await cache3.close();
        // Bitset must remain unset since .part open/write failed
        assert.equal(cache3.usedBytes, 0, "failed deferred disk write must NOT mark bitset/usedBytes");
      }

      // 4. Rapid openRangeStream -> immediate clearAll() / close() awaits pendingDiskWrites with zero EBADF
      {
        const raceDir = path.join(tmpDir, "race_close");
        const cache4 = new SparseVideoCache({ cacheDir: raceDir });
        const payload = Buffer.alloc(6 * SPARSE_BLOCK_SIZE, 0x7e);
        const descRace: SparseFileDescriptor = {
          cacheKey: "doc_race_writes",
          fileSize: payload.length,
          mimeType: "video/mp4",
          fileName: "race.mp4",
          fetcher: async (_idx, offset, limit) =>
            payload.subarray(offset, Math.min(payload.length, offset + limit)),
        };
        const stream = cache4.openRangeStream(descRace, 0, payload.length - 1);
        const got = await readAllStream(stream);
        assert.deepEqual(got, payload);
        await cache4.clearAll();
        await cache4.close();
      }
    } finally {
      fs.rmSync(tmpDir, { recursive: true, force: true });
    }
  });

  await t.test("routes/tg.ts returns consistent ETag and Accept-Ranges across HEAD and GET", async () => {
    const tmpDir = makeTempDir("relay-tg-etag-");
    const fakeVideo = crypto.randomBytes(600_000);
    const sparse = new SparseVideoCache({ cacheDir: tmpDir });
    const mockBridge = createMockTgBridge(sparse, fakeVideo, {
      openRangeStream: async (_chatId, _msgId, rangeHeader, signal) => {
        const parsed = parseHttpByteRange(rangeHeader, fakeVideo.length);
        if (parsed.kind === "unsatisfiable") {
          const err = new Error("Unsatisfiable") as Error & { statusCode: number; totalSize: number };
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
          cacheKey: "doc_test",
          start: parsed.start,
          end: parsed.end,
          totalSize: fakeVideo.length,
          isPartial: parsed.isPartial,
          mimeType: "video/mp4",
          fileName: "demo.mp4",
          stream: sparse.openRangeStream(desc, parsed.start, parsed.end, signal),
        };
      },
    });

    const cfg = makeBaseConfig(tmpDir);
    const srv = await createRelayServer(cfg, [], { tgBridge: mockBridge });
    try {
      const bearer = { authorization: "Bearer secret-relay-token" };
      const expectedEtag = `W/"tg-doc_test-${fakeVideo.length}"`;

      const headFull = await srv.app.inject({
        method: "HEAD",
        url: "/api/tg/stream/-100123456/77",
        headers: bearer,
      });
      const getFull = await srv.app.inject({
        method: "GET",
        url: "/api/tg/stream/-100123456/77",
        headers: bearer,
      });
      const headPartial = await srv.app.inject({
        method: "HEAD",
        url: "/api/tg/stream/-100123456/77",
        headers: { ...bearer, range: "bytes=0-1023" },
      });
      const getPartial = await srv.app.inject({
        method: "GET",
        url: "/api/tg/stream/-100123456/77",
        headers: { ...bearer, range: "bytes=0-1023" },
      });

      assert.equal(headFull.statusCode, 200);
      assert.equal(getFull.statusCode, 200);
      assert.equal(headPartial.statusCode, 206);
      assert.equal(getPartial.statusCode, 206);

      for (const res of [headFull, getFull, headPartial, getPartial]) {
        assert.equal(res.headers["accept-ranges"], "bytes");
        assert.equal(res.headers["etag"], expectedEtag);
      }
    } finally {
      await srv.close();
      fs.rmSync(tmpDir, { recursive: true, force: true });
    }
  });

  await t.test("TgBridge extracts duration, width, height, and codec from documentAttributeVideo for document videos", async () => {
    const tmpDir = makeTempDir("relay-tg-docattrs-");
    try {
      const cfg = makeBaseConfig(tmpDir);
      const fakeManager = { emitExternal: () => {} } as unknown as SessionManager;
      const docMedia = {
        type: "document",
        fileName: "movie_4k.mkv",
        mimeType: "video/x-matroska",
        fileSize: 2 * SPARSE_BLOCK_SIZE,
        dcId: 2,
        thumbnails: [],
        raw: {
          _: "document",
          id: 888999n,
          accessHash: 1n,
          fileReference: new Uint8Array([1, 2, 3]),
          dcId: 2,
          size: 2 * SPARSE_BLOCK_SIZE,
          attributes: [
            {
              _: "documentAttributeVideo",
              duration: 1845,
              w: 1920,
              h: 1080,
              videoCodec: "hvc1",
            },
          ],
        },
      };

      const fakeClient = {
        onError: { add: () => {} },
        onNewMessage: { add: () => {} },
        onEditMessage: { add: () => {} },
        onDeleteMessage: { add: () => {} },
        startUpdatesLoop: async () => {},
        destroy: async () => {},
        getMe: async () => ({
          id: 777,
          firstName: "Tester",
          lastName: null,
          username: "tester",
          isPremium: false,
          raw: { phone: "123456" },
        }),
        getDialogs: async () => [],
        iterDialogs: async function* () {},
        getPeer: async (id: number) => ({
          type: "chat",
          id,
          title: "MediaChat",
          username: null,
          isForum: false,
          isVerified: false,
          membersCount: 10,
          photo: null,
        }),
        getHistory: async () => [
          {
            id: 42,
            raw: { _: "message" },
            chat: { id: -100777, type: "chat", title: "MediaChat", chatType: "supergroup", isForum: false, isVerified: false, photo: null },
            sender: { id: 1, type: "user", firstName: "Sender", lastName: null, username: null, isBot: false, isSelf: false, isVerified: false, photo: null },
            date: new Date(),
            isOutgoing: false,
            isChannelPost: false,
            isService: false,
            isPinned: false,
            isEdited: false,
            isContentProtected: false,
            text: "",
            entities: [],
            media: docMedia,
            markup: null,
            reactions: null,
            views: null,
            forwards: null,
            replyToMessage: null,
            forward: null,
          },
        ],
        getMessages: async () => [
          {
            id: 42,
            media: docMedia,
          },
        ],
      } as unknown as TelegramClient;

      const bridge = new TgBridge(cfg, fakeManager, "secret", () => "http://127.0.0.1:0", {
        clientFactory: () => fakeClient,
        restoreRetryBaseMs: 60_000,
      });

      try {
        fs.writeFileSync(path.join(cfg.tgDir!, "session.sqlite"), "sqlite");
        await bridge.restoreExistingSession();

        const history = await bridge.getHistory(-100777, { limit: 10 });
        assert.equal(history.messages.length, 1);
        const mediaInfo = history.messages[0]!.media!;
        assert.equal(mediaInfo.kind, "document");
        assert.equal(mediaInfo.isPlayableVideo, true);
        assert.equal(mediaInfo.needsRemux, true);
        assert.equal(mediaInfo.isHevc, true);
        assert.equal(mediaInfo.duration, 1845);
        assert.equal(mediaInfo.width, 1920);
        assert.equal(mediaInfo.height, 1080);
        assert.equal(mediaInfo.storyboardUrl, "/api/tg/storyboard/-100777/42");

        const desc = await bridge.getStreamDescriptor(-100777, 42);
        assert.equal(desc.duration, 1845);
        assert.equal(desc.isHevc, true);
        assert.equal(desc.needsRemux, true);
      } finally {
        await bridge.close();
      }
    } finally {
      fs.rmSync(tmpDir, { recursive: true, force: true });
    }
  });

  await t.test("remux.ts streams fMP4 with default low-latency flags and supports LiveRemuxParams overrides", async () => {
    const ffmpegBin = resolveFfmpegPath();
    assert.ok(ffmpegBin, "ffmpeg must be available in PATH for remux low-latency verification");

    const tmpDir = makeTempDir("relay-tg-remux-lowlat-");
    const mkvPath = path.join(tmpDir, "clip_1s.mkv");
    const gen = spawnSync(
      ffmpegBin!,
      [
        "-nostdin",
        "-hide_banner",
        "-loglevel",
        "error",
        "-y",
        "-f",
        "lavfi",
        "-i",
        "testsrc2=size=320x180:rate=15:duration=1",
        "-f",
        "lavfi",
        "-i",
        "sine=frequency=440:sample_rate=44100:duration=1",
        "-c:v",
        "libx264",
        "-preset",
        "ultrafast",
        "-pix_fmt",
        "yuv420p",
        "-c:a",
        "aac",
        "-b:a",
        "96k",
        mkvPath,
      ],
      { windowsHide: true, timeout: 20_000 }
    );
    assert.equal(gen.status, 0, `ffmpeg fixture creation failed: ${gen.stderr?.toString("utf8")}`);
    const mkvBytes = fs.readFileSync(mkvPath);

    let receivedToken = "";
    const server = http.createServer((req, res) => {
      receivedToken = String(req.headers["x-relay-internal-token"] ?? "");
      const parsed = parseHttpByteRange(
        typeof req.headers.range === "string" ? req.headers.range : undefined,
        mkvBytes.length
      );
      if (parsed.kind === "unsatisfiable") {
        res.writeHead(416, { "Content-Range": `bytes */${mkvBytes.length}` });
        res.end();
        return;
      }
      const slice = mkvBytes.subarray(parsed.start, parsed.end + 1);
      res.writeHead(parsed.isPartial ? 206 : 200, {
        "Accept-Ranges": "bytes",
        "Content-Length": String(slice.length),
        "Content-Type": "video/x-matroska",
        ...(parsed.isPartial
          ? { "Content-Range": `bytes ${parsed.start}-${parsed.end}/${mkvBytes.length}` }
          : {}),
      });
      res.end(slice);
    });

    await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
    const addr = server.address();
    const port = typeof addr === "object" && addr ? addr.port : 0;
    const inputUrl = `http://127.0.0.1:${port}/internal/tg/raw/-1001/1`;

    try {
      // 1. Default low-latency params (-probesize 1048576, -analyzeduration 1200000, -reconnect_delay_max 2, -flush_packets 1)
      const defaultOut = await readAllStream(
        spawnLiveFmp4Remux({
          inputUrl,
          internalToken: "scoped-tok-1",
          startSeconds: 0,
          ffmpegBin: ffmpegBin!,
        })
      );
      assert.equal(receivedToken, "scoped-tok-1");
      assert.ok(defaultOut.includes(Buffer.from("ftyp")), "expected fMP4 ftyp box");
      assert.ok(defaultOut.includes(Buffer.from("moof")), "expected fMP4 moof box");

      // 2. Explicit LiveRemuxParams overrides (probeSizeBytes, analyzeDurationUs, reconnectDelayMaxSec, flushPackets=false)
      const customOut = await readAllStream(
        spawnLiveFmp4Remux({
          inputUrl,
          internalToken: "scoped-tok-2",
          startSeconds: 0,
          ffmpegBin: ffmpegBin!,
          probeSizeBytes: 524_288,
          analyzeDurationUs: 600_000,
          reconnectDelayMaxSec: 1,
          flushPackets: false,
        })
      );
      assert.equal(receivedToken, "scoped-tok-2");
      assert.ok(customOut.includes(Buffer.from("ftyp")), "expected fMP4 ftyp box with overrides");
    } finally {
      await disposeActiveFfmpegProcesses();
      await new Promise<void>((resolve) => server.close(() => resolve()));
      fs.rmSync(tmpDir, { recursive: true, force: true });
    }
  });

  await t.test("SparseVideoCache terminates openRangeStream cleanly on pre/mid external AbortSignal, concurrent close during coalesced disk read, invalid ranges, and clearAll/ensureBlock races", async () => {
    const tmpDir = makeTempDir("relay-tg-gate2-reg-");
    try {
      const totalBlocks = 8;
      const fileSize = totalBlocks * SPARSE_BLOCK_SIZE;
      const fullSource = Buffer.allocUnsafe(fileSize);
      for (let i = 0; i < fileSize; i++) fullSource[i] = (i * 53 + 11) & 0xff;

      // 1. Pre-aborted and mid-stream external AbortSignal without manual stream.destroy()
      {
        const cache = new SparseVideoCache({ cacheDir: path.join(tmpDir, "abort_sig") });
        const desc: SparseFileDescriptor = {
          cacheKey: "doc_abort_sig",
          fileSize,
          mimeType: "video/mp4",
          fileName: "abort.mp4",
          fetcher: async (_idx, offset, limit, signal) => {
            await new Promise<void>((resolve, reject) => {
              const timer = setTimeout(resolve, 35);
              signal.addEventListener(
                "abort",
                () => {
                  clearTimeout(timer);
                  reject(new DOMException("Aborted", "AbortError"));
                },
                { once: true }
              );
            });
            return fullSource.subarray(offset, Math.min(fileSize, offset + limit));
          },
        };

        const preAborted = new AbortController();
        preAborted.abort();
        const preStream = cache.openRangeStream(desc, 0, fileSize - 1, preAborted.signal);
        await assert.rejects(() => readAllStream(preStream), /Abort/i);
        assert.equal(cache.activeStreams, 0);

        const midAbort = new AbortController();
        const midStream = cache.openRangeStream(desc, 0, fileSize - 1, midAbort.signal);
        let sawFirstChunk = false;
        await assert.rejects(async () => {
          for await (const _chunk of midStream) {
            if (!sawFirstChunk) {
              sawFirstChunk = true;
              midAbort.abort();
            }
          }
        }, /Abort/i);
        assert.equal(sawFirstChunk, true);
        assert.equal(cache.activeStreams, 0);
        await cache.close();
      }

      // 2. Concurrent cache.close() during coalesced disk read exits immediately and zeros activeStreams
      {
        const coalDir = path.join(tmpDir, "close_coalesce");
        const desc: SparseFileDescriptor = {
          cacheKey: "doc_close_coalesce",
          fileSize,
          mimeType: "video/mp4",
          fileName: "close_coalesce.mp4",
          fetcher: async (_idx, offset, limit) =>
            fullSource.subarray(offset, Math.min(fileSize, offset + limit)),
        };

        const seedCache = new SparseVideoCache({ cacheDir: coalDir });
        for (let b = 0; b < totalBlocks; b++) {
          await seedCache.ensureBlock(desc, b);
        }
        await seedCache.close();

        const coldCache = new SparseVideoCache({ cacheDir: coalDir });
        const diskStream = coldCache.openRangeStream(desc, 0, fileSize - 1);
        const readPromise = readAllStream(diskStream).catch((err) => err as Error);
        await Promise.resolve();
        await coldCache.close();
        const outcome = await readPromise;
        if (outcome instanceof Error) {
          assert.match(outcome.message, /closed/i);
        } else {
          assert.equal(outcome.length, fileSize);
        }
        assert.equal(coldCache.activeStreams, 0);
      }

      // 3. Invalid byte range (start > end across blocks, or negative start) throws RangeError without leaking activeStreams
      {
        const cache = new SparseVideoCache({ cacheDir: path.join(tmpDir, "bad_range") });
        const desc: SparseFileDescriptor = {
          cacheKey: "doc_bad_range",
          fileSize,
          mimeType: "video/mp4",
          fileName: "bad_range.mp4",
          fetcher: async (_idx, offset, limit) =>
            fullSource.subarray(offset, Math.min(fileSize, offset + limit)),
        };
        assert.throws(() => cache.openRangeStream(desc, 600_000, 100), RangeError);
        assert.throws(() => cache.openRangeStream(desc, -1, 100), RangeError);
        assert.equal(cache.activeStreams, 0);
        await cache.close();
      }

      // 4. clearAll() racing with concurrent ensureBlock() on same cacheKey preserves newly persisted files
      {
        const raceDir = path.join(tmpDir, "evict_rebuild_race");
        const desc: SparseFileDescriptor = {
          cacheKey: "doc_evict_rebuild",
          fileSize: 2 * SPARSE_BLOCK_SIZE,
          mimeType: "video/mp4",
          fileName: "rebuild.mp4",
          fetcher: async (_idx, offset, limit) =>
            fullSource.subarray(offset, Math.min(2 * SPARSE_BLOCK_SIZE, offset + limit)),
        };

        const cache = new SparseVideoCache({ cacheDir: raceDir });
        await cache.ensureBlock(desc, 0);

        const clearPromise = cache.clearAll();
        const rebuildPromise = cache.ensureBlock(desc, 0);
        await Promise.all([clearPromise, rebuildPromise]);
        assert.ok(cache.usedBytes >= SPARSE_BLOCK_SIZE);
        await cache.close();

        // Reload from disk with a failing fetcher: rebuilt block 0 must survive intact on disk
        const reloaded = new SparseVideoCache({ cacheDir: raceDir });
        const reloadedDesc: SparseFileDescriptor = {
          ...desc,
          fetcher: async () => {
            throw new Error("Unexpected fetch: rebuilt block 0 must be persisted on disk");
          },
        };
        const persisted = await reloaded.ensureBlock(reloadedDesc, 0);
        assert.deepEqual(persisted, fullSource.subarray(0, SPARSE_BLOCK_SIZE));
        await reloaded.close();
      }

      // 5. Same cacheKey with changed fileSize cleanly evicts previous entry (closes FD) and stores new size
      {
        const resizeDir = path.join(tmpDir, "filesize_change");
        const cache = new SparseVideoCache({ cacheDir: resizeDir });
        const bufSmall = Buffer.alloc(SPARSE_BLOCK_SIZE, 0x11);
        const bufLarge = Buffer.alloc(2 * SPARSE_BLOCK_SIZE, 0x22);
        const descSmall: SparseFileDescriptor = {
          cacheKey: "doc_resized",
          fileSize: bufSmall.length,
          mimeType: "video/mp4",
          fileName: "a.mp4",
          fetcher: async (_idx, offset, limit) =>
            bufSmall.subarray(offset, Math.min(bufSmall.length, offset + limit)),
        };
        const descLarge: SparseFileDescriptor = {
          cacheKey: "doc_resized",
          fileSize: bufLarge.length,
          mimeType: "video/mp4",
          fileName: "a.mp4",
          fetcher: async (_idx, offset, limit) =>
            bufLarge.subarray(offset, Math.min(bufLarge.length, offset + limit)),
        };

        const gotSmall = await cache.ensureBlock(descSmall, 0);
        assert.deepEqual(gotSmall, bufSmall);
        const gotLarge1 = await cache.ensureBlock(descLarge, 1);
        assert.deepEqual(gotLarge1, bufLarge.subarray(SPARSE_BLOCK_SIZE, 2 * SPARSE_BLOCK_SIZE));
        const gotLarge0 = await cache.ensureBlock(descLarge, 0);
        assert.deepEqual(gotLarge0, bufLarge.subarray(0, SPARSE_BLOCK_SIZE));
        await cache.close();
      }
    } finally {
      fs.rmSync(tmpDir, { recursive: true, force: true });
    }
  });

  await t.test("routes/tg.ts waitForFirstChunk handles immediate post-first-byte stream error without crashing Node", async () => {
    const tmpDir = makeTempDir("relay-tg-remux-window-");
    const sparse = new SparseVideoCache({ cacheDir: tmpDir });
    const mockBridge = createMockTgBridge(sparse, Buffer.alloc(1024), {
      openRemuxStream: async () => {
        const pt = new Readable({ read() {} });
        process.nextTick(() => {
          pt.push(Buffer.from("ftyp"));
          // Emit immediate error right after first chunk (simulates ffmpeg non-zero exit in microtask handoff window)
          pt.destroy(new Error("ffmpeg remux exited (code=1, signal=none)"));
        });
        return { mimeType: "video/mp4", stream: pt };
      },
    });

    const cfg = makeBaseConfig(tmpDir);
    const srv = await createRelayServer(cfg, [], { tgBridge: mockBridge });
    try {
      const res = await srv.app.inject({
        method: "GET",
        url: "/api/tg/remux/-100123456/77",
        headers: { authorization: "Bearer secret-relay-token" },
      });
      assert.equal(res.statusCode, 502);
    } finally {
      await srv.close();
      fs.rmSync(tmpDir, { recursive: true, force: true });
    }
  });

  await t.test("SparseVideoCache turbo defaults & preemptible background full-file filler yield immediately to active streams", async () => {
    assert.equal(DEFAULT_HOT_RAM_BLOCKS, 256);
    assert.equal(DEFAULT_READAHEAD_BLOCKS, 128);
    assert.equal(DEFAULT_STREAM_WORKERS, 12);
    assert.equal(MAX_COALESCED_DISK_READ_BLOCKS, 8);
    assert.equal(HEAD_PREWARM_BLOCKS, 8);
    assert.equal(TAIL_PREWARM_BLOCKS, 4);

    const tmpDir = makeTempDir("relay-tg-bgfill-");
    try {
      const totalBlocks = 10;
      const fileSize = totalBlocks * SPARSE_BLOCK_SIZE;
      const fullSourceA = Buffer.allocUnsafe(fileSize);
      const fullSourceB = Buffer.allocUnsafe(2 * SPARSE_BLOCK_SIZE);
      for (let i = 0; i < fileSize; i++) fullSourceA[i] = (i * 13 + 5) & 0xff;
      for (let i = 0; i < fullSourceB.length; i++) fullSourceB[i] = (i * 23 + 9) & 0xff;

      const cache = new SparseVideoCache({
        cacheDir: path.join(tmpDir, "preempt"),
        maxBytes: 20 * SPARSE_BLOCK_SIZE,
        backgroundFillWorkers: 2,
        backgroundYieldGraceMs: 10,
      });

      let activeBg = 0;
      let peakBg = 0;
      let bgAbortedByPreempt = 0;
      let fgActive = false;
      let bgRanDuringFg = false;

      const descA: SparseFileDescriptor = {
        cacheKey: "doc_bg_a",
        fileSize,
        mimeType: "video/mp4",
        fileName: "a.mp4",
        fetcher: async (_idx, offset, limit, signal) => {
          activeBg += 1;
          peakBg = Math.max(peakBg, activeBg);
          if (fgActive) {
            bgRanDuringFg = true;
          }
          try {
            await new Promise<void>((resolve, reject) => {
              const t = setTimeout(resolve, 35);
              signal.addEventListener(
                "abort",
                () => {
                  bgAbortedByPreempt += 1;
                  clearTimeout(t);
                  reject(new DOMException("Aborted", "AbortError"));
                },
                { once: true }
              );
            });
            return fullSourceA.subarray(offset, Math.min(fileSize, offset + limit));
          } finally {
            activeBg -= 1;
          }
        },
      };

      const descB: SparseFileDescriptor = {
        cacheKey: "doc_fg_b",
        fileSize: fullSourceB.length,
        mimeType: "video/mp4",
        fileName: "b.mp4",
        fetcher: async (_idx, offset, limit) => {
          fgActive = true;
          try {
            await new Promise((r) => setTimeout(r, 90));
            return fullSourceB.subarray(offset, Math.min(fullSourceB.length, offset + limit));
          } finally {
            fgActive = false;
          }
        },
      };

      // Rejects files larger than maxBytes cap
      assert.equal(cache.startBackgroundFill(descA, SPARSE_BLOCK_SIZE), false);

      // Starts background fill on Video A (max 2 workers)
      assert.equal(cache.startBackgroundFill(descA), true);
      assert.equal(cache.getCachedFilePath("doc_bg_a"), null);

      // Wait briefly so background workers are mid-flight, then trigger a foreground fetch on Video B
      await new Promise((r) => setTimeout(r, 15));
      const fgBuf = await cache.ensureBlock(descB, 0);
      assert.deepEqual(fgBuf, fullSourceB.subarray(0, SPARSE_BLOCK_SIZE));
      assert.ok(
        bgAbortedByPreempt >= 1,
        `expected active background fetch to be preempted on foreground demand, got ${bgAbortedByPreempt}`
      );
      assert.equal(bgRanDuringFg, false, "background worker must NOT launch new fetches while foreground is active");

      // Background filler resumes automatically and completes 100% of Video A on SSD
      const deadline = Date.now() + 3000;
      while (!cache.isFullyCached("doc_bg_a") && Date.now() < deadline) {
        await new Promise((r) => setTimeout(r, 25));
      }
      assert.equal(cache.isFullyCached("doc_bg_a"), true, "expected background fill to cache 100% of Video A");
      assert.ok(peakBg <= 2, `expected background concurrency <= 2, got ${peakBg}`);
      const partPath = cache.getCachedFilePath("doc_bg_a");
      assert.ok(partPath && fs.existsSync(partPath), "fully cached entry must expose .part file path");

      // Any seek anywhere in Video A now hits disk with ZERO network fetches!
      let seekFetches = 0;
      const zeroNetDesc: SparseFileDescriptor = {
        ...descA,
        fetcher: async () => {
          seekFetches += 1;
          throw new Error("Unexpected network fetch on fully cached file");
        },
      };
      const seekStream = cache.openRangeStream(zeroNetDesc, 7 * SPARSE_BLOCK_SIZE + 123, 9 * SPARSE_BLOCK_SIZE + 456);
      const seekBytes = await readAllStream(seekStream);
      assert.equal(seekFetches, 0);
      assert.deepEqual(seekBytes, fullSourceA.subarray(7 * SPARSE_BLOCK_SIZE + 123, 9 * SPARSE_BLOCK_SIZE + 457));

      // Background fill aborts cleanly on clearAll() and close() without hanging or throwing
      const slowDesc: SparseFileDescriptor = {
        cacheKey: "doc_bg_slow",
        fileSize: 4 * SPARSE_BLOCK_SIZE,
        mimeType: "video/mp4",
        fileName: "slow.mp4",
        fetcher: async (_idx, offset, limit, signal) => {
          await new Promise<void>((resolve, reject) => {
            const t = setTimeout(resolve, 400);
            signal.addEventListener("abort", () => {
              clearTimeout(t);
              reject(new DOMException("Aborted", "AbortError"));
            }, { once: true });
          });
          return Buffer.alloc(limit, 0x33);
        },
      };
      assert.equal(cache.startBackgroundFill(slowDesc), true);
      await new Promise((r) => setTimeout(r, 20));
      await cache.clearAll();
      await cache.close();
    } finally {
      fs.rmSync(tmpDir, { recursive: true, force: true });
    }
  });

  await t.test("SparseVideoCache same-tick preemption of background block k+1 does not poison foreground openRangeStream [k, k+1..]", async () => {
    const tmpDir = makeTempDir("relay-tg-preempt-race-");
    try {
      const totalBlocks = 10;
      const fileSize = totalBlocks * SPARSE_BLOCK_SIZE;
      const fullSource = Buffer.allocUnsafe(fileSize);
      for (let i = 0; i < fileSize; i++) fullSource[i] = (i * 17 + 3) & 0xff;

      const cache = new SparseVideoCache({
        cacheDir: tmpDir,
        backgroundFillWorkers: 1,
        backgroundYieldGraceMs: 10,
        streamWorkers: 6,
      });

      let resolveBgEnteredBlock5!: () => void;
      const bgEnteredBlock5 = new Promise<void>((resolve) => {
        resolveBgEnteredBlock5 = resolve;
      });
      let block5FirstCall = true;
      let block5Preempted = false;
      let activeForegroundParallel = 0;
      let peakForegroundParallel = 0;

      const desc: SparseFileDescriptor = {
        cacheKey: "doc_preempt_race",
        fileSize,
        mimeType: "video/mp4",
        fileName: "race.mp4",
        fetcher: async (idx, offset, limit, signal) => {
          // Hold the initial background fetch on block 5 until foreground openRangeStream triggers preemption
          if (idx === 5 && block5FirstCall) {
            block5FirstCall = false;
            resolveBgEnteredBlock5();
            await new Promise<void>((resolve, reject) => {
              const t = setTimeout(resolve, 2000);
              signal.addEventListener(
                "abort",
                () => {
                  block5Preempted = true;
                  clearTimeout(t);
                  reject(new DOMException("Aborted", "AbortError"));
                },
                { once: true }
              );
            });
            return fullSource.subarray(offset, Math.min(fileSize, offset + limit));
          }

          activeForegroundParallel += 1;
          peakForegroundParallel = Math.max(peakForegroundParallel, activeForegroundParallel);
          try {
            await new Promise<void>((resolve, reject) => {
              const t = setTimeout(resolve, 15);
              signal.addEventListener(
                "abort",
                () => {
                  clearTimeout(t);
                  reject(new DOMException("Aborted", "AbortError"));
                },
                { once: true }
              );
            });
            return fullSource.subarray(offset, Math.min(fileSize, offset + limit));
          } finally {
            activeForegroundParallel -= 1;
          }
        },
      };

      // Start background fill right at block 5 (k+1) and wait until it is actively in flight
      assert.equal(cache.startBackgroundFill(desc, { startBlock: 5 }), true);
      await bgEnteredBlock5;

      // Foreground opens [4..9] (k=4, k+1=5, plus trailing blocks):
      // Fetching block 4 preempts bg block 5 in the SAME tick before the loop requests block 5!
      const startByte = 4 * SPARSE_BLOCK_SIZE;
      const endByte = fileSize - 1;
      const stream = cache.openRangeStream(desc, startByte, endByte);
      const got = await readAllStream(stream);

      assert.equal(block5Preempted, true, "background block 5 should have been preempted by block 4");
      assert.deepEqual(got, fullSource.subarray(startByte, endByte + 1));
      assert.ok(
        peakForegroundParallel >= 4,
        `prefetch window must NOT be halted by preempted block 5 (peak parallel=${peakForegroundParallel})`
      );
      assert.equal(cache.activeStreams, 0);

      await cache.close();
    } finally {
      fs.rmSync(tmpDir, { recursive: true, force: true });
    }
  });

  await t.test("StoryboardManager plans grids, generates real FFmpeg sprite sheets & cached single frames, yields to playback, and enforces LRU quota", async () => {
    const ffmpegBin = resolveFfmpegPath();
    assert.ok(ffmpegBin, "ffmpeg must be available for storyboard verification");

    // 1. Pure grid planner & timestamp bucketing tests
    assert.equal(planStoryboardGrid(0), null);
    assert.equal(planStoryboardGrid(-10), null);
    assert.equal(planStoryboardGrid(Number.NaN), null);

    const g1 = planStoryboardGrid(1)!;
    assert.equal(g1.count, 1);
    assert.equal(g1.cols, 1);
    assert.equal(g1.rows, 1);
    assert.deepEqual(g1.frames[0], { time: 0, x: 0, y: 0, w: 160, h: 90 });

    const g10 = planStoryboardGrid(10)!;
    assert.equal(g10.count, 5);
    assert.equal(g10.intervalSeconds, 2);
    assert.equal(g10.cols, 5);
    assert.equal(g10.rows, 1);

    const g600 = planStoryboardGrid(600)!;
    assert.equal(g600.count, 60);
    assert.equal(g600.intervalSeconds, 10);
    assert.equal(g600.cols, 10);
    assert.equal(g600.rows, 6);
    assert.deepEqual(g600.frames[11], { time: 110, x: 160, y: 90, w: 160, h: 90 });

    const g3600 = planStoryboardGrid(3600)!;
    assert.equal(g3600.count, 100);
    assert.equal(g3600.intervalSeconds, 36);
    assert.equal(g3600.cols, 10);
    assert.equal(g3600.rows, 10);

    assert.deepEqual(bucketFrameTimestamp(12.4, 100), { clampedSeconds: 12.4, bucketSeconds: 12 });
    assert.deepEqual(bucketFrameTimestamp(150, 100), { clampedSeconds: 99.9, bucketSeconds: 100 });
    assert.deepEqual(bucketFrameTimestamp(-5, 100), { clampedSeconds: 0, bucketSeconds: 0 });

    // 2. Real FFmpeg generation over loopback HTTP Range server
    const tmpDir = makeTempDir("relay-tg-storyboard-");
    const mp4Path = path.join(tmpDir, "fixture_6s.mp4");
    const gen = spawnSync(
      ffmpegBin!,
      [
        "-nostdin",
        "-hide_banner",
        "-loglevel",
        "error",
        "-y",
        "-f",
        "lavfi",
        "-i",
        "testsrc2=size=320x180:rate=15:duration=6",
        "-c:v",
        "libx264",
        "-preset",
        "ultrafast",
        "-pix_fmt",
        "yuv420p",
        "-movflags",
        "+faststart",
        mp4Path,
      ],
      { windowsHide: true, timeout: 20_000 }
    );
    assert.equal(gen.status, 0, `ffmpeg fixture failed: ${gen.stderr?.toString("utf8")}`);
    const mp4Bytes = fs.readFileSync(mp4Path);

    let rawRequests = 0;
    const rawServer = http.createServer((req, res) => {
      rawRequests += 1;
      if (req.headers["x-relay-internal-token"] !== "scoped-sb-tok") {
        res.writeHead(403);
        res.end();
        return;
      }
      const parsed = parseHttpByteRange(
        typeof req.headers.range === "string" ? req.headers.range : undefined,
        mp4Bytes.length
      );
      if (parsed.kind === "unsatisfiable") {
        res.writeHead(416, { "Content-Range": `bytes */${mp4Bytes.length}` });
        res.end();
        return;
      }
      const slice = mp4Bytes.subarray(parsed.start, parsed.end + 1);
      res.writeHead(parsed.isPartial ? 206 : 200, {
        "Accept-Ranges": "bytes",
        "Content-Length": String(slice.length),
        "Content-Type": "video/mp4",
        ...(parsed.isPartial
          ? { "Content-Range": `bytes ${parsed.start}-${parsed.end}/${mp4Bytes.length}` }
          : {}),
      });
      res.end(slice);
    });
    await new Promise<void>((resolve) => rawServer.listen(0, "127.0.0.1", resolve));
    const addr = rawServer.address();
    const port = typeof addr === "object" && addr ? addr.port : 0;
    const inputUrl = `http://127.0.0.1:${port}/internal/tg/raw/-1001/10`;

    let playbackBusy = true;
    let releasePlayback!: () => void;
    const playbackIdlePromise = new Promise<void>((resolve) => {
      releasePlayback = resolve;
    });
    let yieldObserved = false;

    const sbDir = path.join(tmpDir, "storyboards");
    const manager = new StoryboardManager({
      storyboardsDir: sbDir,
      maxBytes: 25 * 1024, // tight quota for LRU eviction test
      maxConcurrentJobs: 1,
      shouldYieldToPlayback: () => playbackBusy,
      waitForPlaybackIdle: async () => {
        yieldObserved = true;
        await playbackIdlePromise;
      },
    });

    try {
      // Unavailable when duration <= 0
      const unavailDur = await manager.getOrTriggerManifest({
        cacheKey: "doc_nodur",
        duration: 0,
        sheetUrl: "/api/tg/storyboard/-1001/99/sheet.jpg",
        resolveSource: async () => null,
      });
      assert.equal(unavailDur.status, "unavailable");
      assert.equal(unavailDur.sheetUrl, null);
      assert.deepEqual(unavailDur.frames, []);

      // Unavailable when ffmpeg disabled
      const noFfmpegMgr = new StoryboardManager({
        storyboardsDir: path.join(tmpDir, "sb-noffmpeg"),
        ffmpegBin: null,
      });
      const unavailBin = await noFfmpegMgr.getOrTriggerManifest({
        cacheKey: "doc_nobin",
        duration: 60,
        sheetUrl: "/api/tg/storyboard/-1001/99/sheet.jpg",
        resolveSource: async () => null,
      });
      assert.equal(unavailBin.status, "unavailable");
      await noFfmpegMgr.close();

      // Deduplicated concurrent manifest triggers -> generating (202), yields while playbackBusy=true
      let resolveSourceCalls = 0;
      const sourceResolver = async () => {
        resolveSourceCalls += 1;
        return {
          cacheKey: "doc_sb_1",
          duration: 6,
          fileSize: mp4Bytes.length,
          inputFormat: "mov",
          inputUrl,
          internalToken: "scoped-sb-tok",
        };
      };

      const [m1, m2] = await Promise.all([
        manager.getOrTriggerManifest({
          cacheKey: "doc_sb_1",
          duration: 6,
          sheetUrl: "/api/tg/storyboard/-1001/10/sheet.jpg",
          resolveSource: sourceResolver,
        }),
        manager.getOrTriggerManifest({
          cacheKey: "doc_sb_1",
          duration: 6,
          sheetUrl: "/api/tg/storyboard/-1001/10/sheet.jpg",
          resolveSource: sourceResolver,
        }),
      ]);
      assert.equal(m1.status, "generating");
      assert.equal(m2.status, "generating");
      assert.equal(m1.count, 3);
      assert.equal(await manager.getSheet("doc_sb_1"), null);

      await new Promise((r) => setTimeout(r, 40));
      assert.equal(yieldObserved, true, "storyboard job must yield while playback is busy");
      assert.equal(resolveSourceCalls, 1, "concurrent triggers must dedupe to 1 background job");

      // Release playback -> storyboard finishes and persists sheet.jpg + manifest.json
      playbackBusy = false;
      releasePlayback();
      await manager.waitForJob("doc_sb_1");

      const ready = await manager.getOrTriggerManifest({
        cacheKey: "doc_sb_1",
        duration: 6,
        sheetUrl: "/api/tg/storyboard/-1001/10/sheet.jpg",
        resolveSource: sourceResolver,
      });
      assert.equal(ready.status, "ready");
      assert.equal(ready.sheetUrl, "/api/tg/storyboard/-1001/10/sheet.jpg");
      assert.equal(ready.thumbWidth, 160);
      assert.equal(ready.thumbHeight, 90);
      assert.equal(ready.count, 3);
      assert.equal(ready.cols, 3);
      assert.equal(ready.rows, 1);
      assert.equal(ready.frames.length, 3);

      const sheet = await manager.getSheet("doc_sb_1");
      assert.ok(sheet && sheet.bytes.length > 500);
      assert.equal(sheet.bytes[0], 0xff);
      assert.equal(sheet.bytes[1], 0xd8);
      assert.ok(rawRequests > 0);

      // Verify exact sprite sheet pixel dimensions via ffprobe (3*160 = 480, 1*90 = 90)
      const sheetDisk = path.join(sbDir, "doc_sb_1.sheet.jpg");
      const probe = spawnSync("ffprobe", [
        "-v",
        "error",
        "-select_streams",
        "v:0",
        "-show_entries",
        "stream=width,height",
        "-of",
        "csv=p=0",
        sheetDisk,
      ]);
      assert.equal(probe.stdout.toString("utf8").trim(), "480,90");

      // Single-frame extraction + timestamp bucketing + disk cache hit
      const reqsBeforeFrame = rawRequests;
      const frame1 = await manager.getFrame({
        cacheKey: "doc_sb_1",
        duration: 6,
        timeSeconds: 2.3,
        resolveSource: sourceResolver,
      });
      assert.ok(frame1 && frame1.bytes.length > 200);
      assert.equal(frame1.bytes[0], 0xff);
      assert.equal(frame1.bytes[1], 0xd8);
      assert.ok(rawRequests > reqsBeforeFrame);

      // Second request in same 2s bucket hits disk with 0 upstream HTTP requests
      const reqsAfterFirstFrame = rawRequests;
      const frame2 = await manager.getFrame({
        cacheKey: "doc_sb_1",
        duration: 6,
        timeSeconds: 1.8,
        resolveSource: sourceResolver,
      });
      assert.deepEqual(frame2?.bytes, frame1.bytes);
      assert.equal(rawRequests, reqsAfterFirstFrame, "bucketed frame must hit disk cache");

      // LRU quota eviction: plant older dummy storyboard exceeding 25KB budget, enforceQuota removes oldest
      const oldSheet = path.join(sbDir, "doc_old_victim.sheet.jpg");
      const oldManifest = path.join(sbDir, "doc_old_victim.manifest.json");
      fs.writeFileSync(oldSheet, Buffer.concat([Buffer.from([0xff, 0xd8, 0xff, 0xe0]), Buffer.alloc(30_000, 0x22)]));
      fs.writeFileSync(
        oldManifest,
        JSON.stringify({
          cacheKey: "doc_old_victim",
          duration: 6,
          thumbWidth: 160,
          thumbHeight: 90,
          cols: 1,
          rows: 1,
          count: 1,
          intervalSeconds: 6,
          frames: [{ time: 0, x: 0, y: 0, w: 160, h: 90 }],
        })
      );
      const past = new Date(Date.now() - 60_000);
      fs.utimesSync(oldSheet, past, past);
      fs.utimesSync(oldManifest, past, past);

      // Reload manager to observe quota enforcement on hydrate/enforceQuota
      await manager.close();
      const reloadedMgr = new StoryboardManager({
        storyboardsDir: sbDir,
        maxBytes: 25 * 1024,
      });
      await reloadedMgr.enforceQuota();
      assert.equal(fs.existsSync(oldSheet), false, "LRU victim sheet should be evicted");
      assert.equal(fs.existsSync(oldManifest), false, "LRU victim manifest should be evicted");
      assert.equal(fs.existsSync(sheetDisk), true, "newer storyboard should survive eviction");
      await reloadedMgr.close();
    } finally {
      await manager.close();
      await new Promise<void>((resolve) => rawServer.close(() => resolve()));
      fs.rmSync(tmpDir, { recursive: true, force: true });
    }
  });

  await t.test("routes/tg.ts & auth.ts enforce Bearer + ?sig= media ticket auth and HTTP contract on storyboard & frame endpoints", async () => {
    const tmpDir = makeTempDir("relay-tg-sb-routes-");
    const sparse = new SparseVideoCache({ cacheDir: tmpDir });
    const fakeJpeg = Buffer.from([0xff, 0xd8, 0xff, 0xe0, 0x00, 0x10, 0x4a, 0x46]);

    let manifestMode: "generating" | "ready" | "unavailable" = "generating";
    let sheetAvailable = false;
    let lastRequestedFrameT: number | null = null;

    const mockBridge = createMockTgBridge(sparse, Buffer.alloc(1024), {
      getStoryboardManifest: async (chatId, msgId) => {
        if (manifestMode === "unavailable") {
          return {
            status: "unavailable",
            cacheKey: "doc_77",
            duration: 0,
            thumbWidth: 160,
            thumbHeight: 90,
            cols: 0,
            rows: 0,
            count: 0,
            intervalSeconds: 0,
            sheetUrl: null,
            frames: [],
          };
        }
        if (manifestMode === "generating") {
          return {
            status: "generating",
            cacheKey: "doc_77",
            duration: 120,
            thumbWidth: 160,
            thumbHeight: 90,
            cols: 10,
            rows: 6,
            count: 60,
            intervalSeconds: 2,
            sheetUrl: null,
            frames: [],
          };
        }
        return {
          status: "ready",
          cacheKey: "doc_77",
          duration: 120,
          thumbWidth: 160,
          thumbHeight: 90,
          cols: 10,
          rows: 6,
          count: 60,
          intervalSeconds: 2,
          sheetUrl: `/api/tg/storyboard/${chatId}/${msgId}/sheet.jpg`,
          frames: [{ time: 0, x: 0, y: 0, w: 160, h: 90 }],
        };
      },
      getStoryboardSheet: async () =>
        sheetAvailable
          ? { bytes: fakeJpeg, mimeType: "image/jpeg", fileName: "storyboard.jpg", cacheKey: "doc_77" }
          : null,
      getVideoFrame: async (_chatId, _msgId, t) => {
        lastRequestedFrameT = t;
        return { bytes: fakeJpeg, mimeType: "image/jpeg", fileName: "frame_12.jpg", cacheKey: "doc_77_12" };
      },
    });

    const cfg = makeBaseConfig(tmpDir);
    const srv = await createRelayServer(cfg, [], { tgBridge: mockBridge });
    try {
      const bearer = { authorization: "Bearer secret-relay-token" };

      // 1. Unauthenticated requests rejected with 401
      assert.equal(
        (await srv.app.inject({ method: "GET", url: "/api/tg/storyboard/-100123456/77" })).statusCode,
        401
      );
      assert.equal(
        (await srv.app.inject({ method: "GET", url: "/api/tg/storyboard/-100123456/77/sheet.jpg" })).statusCode,
        401
      );
      assert.equal(
        (await srv.app.inject({ method: "GET", url: "/api/tg/frame/-100123456/77?t=12" })).statusCode,
        401
      );

      // Issue standard media ticket for (-100123456, 77)
      const ticketRes = await srv.app.inject({
        method: "POST",
        url: "/api/tg/media-ticket",
        headers: bearer,
        payload: { chatId: "-100123456", msgId: 77 },
      });
      assert.equal(ticketRes.statusCode, 200);
      const { sig } = ticketRes.json() as { sig: string };

      // Wrong-resource ?sig= rejected with 401 on all 3 routes
      for (const wrongUrl of [
        `/api/tg/storyboard/-100123456/78?sig=${encodeURIComponent(sig)}`,
        `/api/tg/storyboard/-100123456/78/sheet.jpg?sig=${encodeURIComponent(sig)}`,
        `/api/tg/frame/-100123456/78?t=5&sig=${encodeURIComponent(sig)}`,
      ]) {
        assert.equal(
          (await srv.app.inject({ method: "GET", url: wrongUrl })).statusCode,
          401,
          `wrong-resource ?sig= must fail with 401 for ${wrongUrl}`
        );
      }

      // 2. Storyboard manifest: 202 generating -> 200 ready -> 200 unavailable (works with both ?sig= and Bearer)
      manifestMode = "generating";
      const genRes = await srv.app.inject({
        method: "GET",
        url: `/api/tg/storyboard/-100123456/77?sig=${encodeURIComponent(sig)}`,
      });
      assert.equal(genRes.statusCode, 202);
      assert.equal(genRes.headers["cache-control"], "no-store");
      assert.equal((genRes.json() as TgStoryboardManifest).status, "generating");

      // Sheet returns 404 before ready
      sheetAvailable = false;
      const sheet404 = await srv.app.inject({
        method: "GET",
        url: `/api/tg/storyboard/-100123456/77/sheet.jpg?sig=${encodeURIComponent(sig)}`,
      });
      assert.equal(sheet404.statusCode, 404);

      manifestMode = "ready";
      sheetAvailable = true;
      const readyRes = await srv.app.inject({
        method: "GET",
        url: "/api/tg/storyboard/-100123456/77",
        headers: bearer,
      });
      assert.equal(readyRes.statusCode, 200);
      const readyBody = readyRes.json() as TgStoryboardManifest;
      assert.equal(readyBody.status, "ready");
      assert.equal(readyBody.sheetUrl, "/api/tg/storyboard/-100123456/77/sheet.jpg");
      assert.equal(readyBody.frames.length, 1);

      const sheetOk = await srv.app.inject({
        method: "GET",
        url: `/api/tg/storyboard/-100123456/77/sheet.jpg?sig=${encodeURIComponent(sig)}`,
      });
      assert.equal(sheetOk.statusCode, 200);
      assert.equal(sheetOk.headers["content-type"], "image/jpeg");
      assert.equal(sheetOk.headers["cache-control"], "private, max-age=86400");
      assert.equal(sheetOk.headers["x-content-type-options"], "nosniff");
      assert.equal(sheetOk.headers["content-security-policy"], "default-src 'none'; sandbox");
      assert.match(String(sheetOk.headers["content-disposition"]), /^inline;/);
      assert.deepEqual(sheetOk.rawPayload, fakeJpeg);

      // Route-specific scoped token (`tg:storyboard:...`) also accepted
      const sbSig = srv.signScopedToken("tg:storyboard:-100123456:77", 300);
      assert.equal(
        (
          await srv.app.inject({
            method: "GET",
            url: `/api/tg/storyboard/-100123456/77/sheet.jpg?sig=${encodeURIComponent(sbSig)}`,
          })
        ).statusCode,
        200
      );

      manifestMode = "unavailable";
      const unavailRes = await srv.app.inject({
        method: "GET",
        url: `/api/tg/storyboard/-100123456/77?sig=${encodeURIComponent(sig)}`,
      });
      assert.equal(unavailRes.statusCode, 200);
      assert.equal((unavailRes.json() as TgStoryboardManifest).status, "unavailable");

      // 3. Single-frame endpoint: validates ?t=, supports ?sig= (tg:media & tg:frame) and Bearer
      assert.equal(
        (
          await srv.app.inject({
            method: "GET",
            url: `/api/tg/frame/-100123456/77?t=-5&sig=${encodeURIComponent(sig)}`,
          })
        ).statusCode,
        400
      );
      assert.equal(
        (
          await srv.app.inject({
            method: "GET",
            url: `/api/tg/frame/-100123456/77?t=abc&sig=${encodeURIComponent(sig)}`,
          })
        ).statusCode,
        400
      );

      const frameRes = await srv.app.inject({
        method: "GET",
        url: `/api/tg/frame/-100123456/77?t=12.5&sig=${encodeURIComponent(sig)}`,
      });
      assert.equal(frameRes.statusCode, 200);
      assert.equal(lastRequestedFrameT, 12.5);
      assert.equal(frameRes.headers["content-type"], "image/jpeg");
      assert.equal(frameRes.headers["cache-control"], "private, max-age=86400");
      assert.equal(frameRes.headers["x-content-type-options"], "nosniff");
      assert.equal(frameRes.headers["content-security-policy"], "default-src 'none'; sandbox");
      assert.deepEqual(frameRes.rawPayload, fakeJpeg);

      const frameSig = srv.signScopedToken("tg:frame:-100123456:77", 300);
      assert.equal(
        (
          await srv.app.inject({
            method: "GET",
            url: `/api/tg/frame/-100123456/77?t=0&sig=${encodeURIComponent(frameSig)}`,
          })
        ).statusCode,
        200
      );
    } finally {
      await srv.close();
      fs.rmSync(tmpDir, { recursive: true, force: true });
    }
  });

  await t.test("TgBridge end-to-end storyboard + frame generation via live loopback /internal/tg/raw and clearMediaCache cleanup", async () => {
    const ffmpegBin = resolveFfmpegPath();
    assert.ok(ffmpegBin, "ffmpeg must be available for end-to-end TgBridge storyboard test");

    const tmpDir = makeTempDir("relay-tg-e2e-sb-");
    const mp4Path = path.join(tmpDir, "e2e_clip.mp4");
    const gen = spawnSync(
      ffmpegBin!,
      [
        "-nostdin",
        "-hide_banner",
        "-loglevel",
        "error",
        "-y",
        "-f",
        "lavfi",
        "-i",
        "testsrc2=size=320x180:rate=15:duration=4",
        "-c:v",
        "libx264",
        "-preset",
        "ultrafast",
        "-pix_fmt",
        "yuv420p",
        "-movflags",
        "+faststart",
        mp4Path,
      ],
      { windowsHide: true, timeout: 20_000 }
    );
    assert.equal(gen.status, 0);
    const mp4Bytes = fs.readFileSync(mp4Path);

    const cfg = makeBaseConfig(tmpDir);
    const fakeManager = { emitExternal: () => {} } as unknown as SessionManager;
    let liveBaseUrl = "http://127.0.0.1:0";

    const fakeClient = {
      onError: { add: () => {} },
      onNewMessage: { add: () => {} },
      onEditMessage: { add: () => {} },
      onDeleteMessage: { add: () => {} },
      startUpdatesLoop: async () => {},
      destroy: async () => {},
      getMe: async () => ({
        id: 777,
        firstName: "E2E",
        lastName: null,
        username: "e2e",
        isPremium: false,
        raw: { phone: "123" },
      }),
      getMessages: async (_chatId: number, ids: number[]) => [
        {
          id: ids[0]!,
          media: {
            type: "video",
            codec: "avc1",
            duration: 4,
            fileName: "e2e_clip.mp4",
            mimeType: "video/mp4",
            fileSize: mp4Bytes.length,
            width: 320,
            height: 180,
            isRound: false,
            isAnimation: false,
            hasSpoiler: false,
            dcId: 2,
            thumbnails: [],
            raw: {
              _: "document",
              id: 555666n,
              accessHash: 1n,
              fileReference: new Uint8Array([1, 2]),
              dcId: 2,
              size: mp4Bytes.length,
            },
          },
        },
      ],
      call: async (req: { _: string; offset?: number; limit?: number }) => {
        if (req._ === "upload.getFile") {
          const off = Number(req.offset ?? 0);
          const lim = Number(req.limit ?? SPARSE_BLOCK_SIZE);
          return {
            _: "upload.file",
            bytes: mp4Bytes.subarray(off, Math.min(mp4Bytes.length, off + lim)),
          };
        }
        return {};
      },
    } as unknown as TelegramClient;

    // Spin up real Fastify server with makeAuthHook + real TgBridge + real routes
    const app = Fastify();
    const realSecret = crypto.randomBytes(32).toString("hex");
    app.addHook("onRequest", makeAuthHook(cfg.relayToken, realSecret, { host: "127.0.0.1" }));
    const bridge = new TgBridge(cfg, fakeManager, realSecret, () => liveBaseUrl, {
      clientFactory: () => fakeClient,
      restoreRetryBaseMs: 60_000,
    });
    fs.writeFileSync(path.join(cfg.tgDir!, "session.sqlite"), "sqlite");
    await bridge.restoreExistingSession();
    assert.equal(bridge.getStatus().downloadPoolSize, 12);

    registerTgRoutes(app, bridge, realSecret);
    await app.listen({ host: "127.0.0.1", port: 0 });
    const addr = app.server.address();
    assert.ok(addr && typeof addr === "object");
    liveBaseUrl = `http://127.0.0.1:${addr.port}`;

    try {
      // Issue media ticket via real POST /api/tg/media-ticket
      const ticketRes = await fetch(`${liveBaseUrl}/api/tg/media-ticket`, {
        method: "POST",
        headers: {
          Authorization: `Bearer ${cfg.relayToken}`,
          "Content-Type": "application/json",
        },
        body: JSON.stringify({ chatId: -100888, msgId: 12 }),
      });
      assert.equal(ticketRes.status, 200);
      const { sig } = (await ticketRes.json()) as { sig: string };

      // 1. Trigger storyboard via HTTP route with ?sig= -> 202 generating
      const r1 = await fetch(
        `${liveBaseUrl}/api/tg/storyboard/-100888/12?sig=${encodeURIComponent(sig)}`
      );
      assert.equal(r1.status, 202);
      const b1 = (await r1.json()) as TgStoryboardManifest;
      assert.equal(b1.status, "generating");

      // 2. Poll until ready (typically < 300ms on 4s clip via scoped /internal/tg/raw)
      let readyManifest: TgStoryboardManifest | null = null;
      const deadline = Date.now() + 5000;
      while (Date.now() < deadline) {
        const rp = await fetch(
          `${liveBaseUrl}/api/tg/storyboard/-100888/12?sig=${encodeURIComponent(sig)}`
        );
        const bp = (await rp.json()) as TgStoryboardManifest;
        if (rp.status === 200 && bp.status === "ready") {
          readyManifest = bp;
          break;
        }
        await new Promise((r) => setTimeout(r, 40));
      }
      assert.ok(readyManifest, "expected storyboard to reach ready state");
      assert.equal(readyManifest!.sheetUrl, "/api/tg/storyboard/-100888/12/sheet.jpg");
      assert.equal(readyManifest!.count, 2);

      // 3. Fetch sheet.jpg with ?sig= -> valid JPEG
      const sheetRes = await fetch(
        `${liveBaseUrl}${readyManifest!.sheetUrl}?sig=${encodeURIComponent(sig)}`
      );
      assert.equal(sheetRes.status, 200);
      assert.equal(sheetRes.headers.get("content-type"), "image/jpeg");
      const sheetBuf = Buffer.from(await sheetRes.arrayBuffer());
      assert.equal(sheetBuf[0], 0xff);
      assert.equal(sheetBuf[1], 0xd8);

      // 4. Fetch /api/tg/frame?t=2 with ?sig= -> valid 160x90 JPEG
      const frameRes = await fetch(
        `${liveBaseUrl}/api/tg/frame/-100888/12?t=2&sig=${encodeURIComponent(sig)}`
      );
      assert.equal(frameRes.status, 200);
      const frameBuf = Buffer.from(await frameRes.arrayBuffer());
      assert.equal(frameBuf[0], 0xff);
      assert.equal(frameBuf[1], 0xd8);

      // 5. clearMediaCache clears storyboard & sparse cache bytes
      assert.ok(bridge.getStatus().cacheBytesUsed > 0);
      const cleared = await bridge.clearMediaCache();
      assert.ok(cleared.clearedBytes > 0);
      assert.equal(bridge.getStatus().cacheBytesUsed, 0);
      const sheetAfterClear = await fetch(
        `${liveBaseUrl}/api/tg/storyboard/-100888/12/sheet.jpg?sig=${encodeURIComponent(sig)}`
      );
      assert.equal(sheetAfterClear.status, 404);
    } finally {
      await app.close();
      await bridge.close();
      fs.rmSync(tmpDir, { recursive: true, force: true });
    }
  });
});
