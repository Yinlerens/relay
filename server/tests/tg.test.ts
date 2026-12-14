import assert from "node:assert/strict";
import crypto from "node:crypto";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { Readable } from "node:stream";
import test from "node:test";
import { createRelayServer } from "../src/app.js";
import type { AppConfig } from "../src/config.js";
import {
  parseHttpByteRange,
  SPARSE_BLOCK_SIZE,
  SparseVideoCache,
  type SparseFileDescriptor,
} from "../src/tg/sparse-cache.js";
import type { TgBridgeLike, TgStatus } from "../src/tg/types.js";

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

test("Telegram Sparse Engine & Routes", async (t) => {
  await t.test("parseHttpByteRange handles standard, open-ended >2GB, suffix, and invalid ranges", () => {
    const threeGb = 3 * 1024 * 1024 * 1024; // 3,221,225,472 bytes (> 2^31)

    const probe = parseHttpByteRange("bytes=0-1", threeGb);
    assert.deepEqual(probe, { kind: "ok", start: 0, end: 1, isPartial: true });

    const openEnded = parseHttpByteRange("bytes=2500000000-", threeGb);
    assert.deepEqual(openEnded, {
      kind: "ok",
      start: 2_500_000_000,
      end: threeGb - 1,
      isPartial: true,
    });

    const suffix = parseHttpByteRange("bytes=-65536", threeGb);
    assert.deepEqual(suffix, {
      kind: "ok",
      start: threeGb - 65536,
      end: threeGb - 1,
      isPartial: true,
    });

    const full = parseHttpByteRange(undefined, threeGb);
    assert.deepEqual(full, {
      kind: "ok",
      start: 0,
      end: threeGb - 1,
      isPartial: false,
    });

    const oob = parseHttpByteRange(`bytes=${threeGb}-${threeGb + 10}`, threeGb);
    assert.deepEqual(oob, { kind: "unsatisfiable" });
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

  await t.test("Telegram routes enforce auth, support ?token= query streaming, HTTP 206 Range, and protect /internal/tg/raw", async () => {
    const tmpDir = makeTempDir("relay-tg-routes-");
    const fakeVideo = crypto.randomBytes(900_000);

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

    const sparse = new SparseVideoCache({ cacheDir: tmpDir });
    const mockBridge: TgBridgeLike = {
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
      sendUploadedMedia: async () => {
        throw new Error("not used");
      },
      editMessage: async () => {
        throw new Error("not used");
      },
      deleteMessages: async () => {},
      forwardMessages: async () => [],
      clickInlineButton: async () => ({ message: "已翻页", isAlert: false, url: null }),
      toggleReaction: async () => null,
      markRead: async () => {},
      getAvatar: async () => null,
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
    };

    const cfg: AppConfig = {
      host: "127.0.0.1",
      port: 0,
      relayToken: "secret-relay-token",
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

    const srv = await createRelayServer(cfg, [], { tgBridge: mockBridge });
    try {
      const unauth = await srv.app.inject({
        method: "GET",
        url: "/api/tg/status",
      });
      assert.equal(unauth.statusCode, 401);

      const rangeRes = await srv.app.inject({
        method: "GET",
        url: "/api/tg/stream/-100123456/77?token=secret-relay-token",
        headers: {
          range: "bytes=500000-550000",
        },
      });
      assert.equal(rangeRes.statusCode, 206);
      assert.equal(
        rangeRes.headers["content-range"],
        `bytes 500000-550000/${fakeVideo.length}`
      );
      assert.deepEqual(rangeRes.rawPayload, fakeVideo.subarray(500000, 550001));

      const spoofedInternal = await srv.app.inject({
        method: "GET",
        url: "/internal/tg/raw/-100123456/77",
        headers: {
          "x-forwarded-for": "1.2.3.4",
          "x-relay-internal-token": srv.internalMcpToken,
        },
      });
      assert.equal(spoofedInternal.statusCode, 403);

      const validInternal = await srv.app.inject({
        method: "GET",
        url: "/internal/tg/raw/-100123456/77",
        headers: {
          "x-relay-internal-token": srv.internalMcpToken,
          range: "bytes=0-1023",
        },
      });
      assert.equal(validInternal.statusCode, 206);
      assert.deepEqual(validInternal.rawPayload, fakeVideo.subarray(0, 1024));
    } finally {
      await srv.close();
      fs.rmSync(tmpDir, { recursive: true, force: true });
    }
  });
});
