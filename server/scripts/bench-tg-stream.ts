import crypto from "node:crypto";
import fs from "node:fs";
import http from "node:http";
import os from "node:os";
import path from "node:path";
import { spawnSync } from "node:child_process";
import { Readable } from "node:stream";
import type { SessionManager } from "../src/acp/manager.js";
import { createRelayServer } from "../src/app.js";
import type { AppConfig } from "../src/config.js";
import {
  disposeActiveFfmpegProcesses,
  resolveFfmpegPath,
  spawnLiveFmp4Remux,
} from "../src/tg/remux.js";
import {
  parseHttpByteRange,
  SPARSE_BLOCK_SIZE,
  SparseVideoCache,
  type SparseFileDescriptor,
} from "../src/tg/sparse-cache.js";
import type { TgBridgeLike, TgStatus } from "../src/tg/types.js";

// ============================================================================
// Deterministic PRNG & Stats Helpers
// ============================================================================

function createSeededRng(seed: number): () => number {
  let state = seed >>> 0;
  return () => {
    state = (state + 0x6d2b79f5) >>> 0;
    let t = Math.imul(state ^ (state >>> 15), 1 | state);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

function sampleDistinctInts(
  rng: () => number,
  minInclusive: number,
  maxInclusive: number,
  count: number,
  exclude = new Set<number>()
): number[] {
  const pool: number[] = [];
  for (let i = minInclusive; i <= maxInclusive; i++) {
    if (!exclude.has(i)) pool.push(i);
  }
  const out: number[] = [];
  while (out.length < count && pool.length > 0) {
    const idx = Math.floor(rng() * pool.length);
    out.push(pool.splice(idx, 1)[0]!);
  }
  return out;
}

interface SummaryStats {
  count: number;
  min: number;
  median: number;
  p95: number;
  max: number;
  mean: number;
  values: number[];
}

function summarize(values: number[]): SummaryStats {
  if (values.length === 0) {
    return { count: 0, min: 0, median: 0, p95: 0, max: 0, mean: 0, values: [] };
  }
  const sorted = [...values].sort((a, b) => a - b);
  const n = sorted.length;
  const mid = Math.floor(n / 2);
  const median = n % 2 === 1 ? sorted[mid]! : (sorted[mid - 1]! + sorted[mid]!) / 2;
  const p95Idx = Math.min(n - 1, Math.max(0, Math.ceil(0.95 * n) - 1));
  const mean = sorted.reduce((acc, v) => acc + v, 0) / n;
  return {
    count: n,
    min: round2(sorted[0]!),
    median: round2(median),
    p95: round2(sorted[p95Idx]!),
    max: round2(sorted[n - 1]!),
    mean: round2(mean),
    values: values.map(round2),
  };
}

function round2(n: number): number {
  return Math.round(n * 100) / 100;
}

function makeTempDir(prefix: string): string {
  return fs.mkdtempSync(path.join(os.tmpdir(), prefix));
}

function sleepAbortable(ms: number, signal?: AbortSignal): Promise<void> {
  if (signal?.aborted) {
    return Promise.reject(new DOMException("Aborted", "AbortError"));
  }
  if (ms <= 0) return Promise.resolve();
  return new Promise<void>((resolve, reject) => {
    const onAbort = () => {
      clearTimeout(timer);
      reject(new DOMException("Aborted", "AbortError"));
    };
    const timer = setTimeout(() => {
      signal?.removeEventListener("abort", onAbort);
      resolve();
    }, ms);
    signal?.addEventListener("abort", onAbort, { once: true });
  });
}

// ============================================================================
// Simulated MTProto 8-Connection Pool (RTT=35ms, 4 MB/s per connection)
// ============================================================================

interface FaultInjector {
  onBeforeAttempt?: (
    blockIndex: number,
    attemptForBlock: number,
    globalCallIndex: number,
    signal: AbortSignal
  ) => Promise<void> | void;
}

class SimulatedMtprotoPool {
  readonly maxConnections: number;
  readonly rttMs: number;
  readonly bandwidthBytesPerSec: number;

  private active = 0;
  private waitQueue: Array<{
    resolve: () => void;
    reject: (err: unknown) => void;
    signal: AbortSignal;
    onAbort: () => void;
  }> = [];
  private idleWaiters: Array<() => void> = [];

  totalFetchedBytes = 0;
  completedFetches = 0;
  abortedFetches = 0;
  failedFetches = 0;
  globalCalls = 0;
  peakConcurrency = 0;
  private blockAttempts = new Map<number, number>();
  private activePerPhase = new Map<string, number>();
  private peakPerPhase = new Map<string, number>();

  constructor(opts?: {
    maxConnections?: number;
    rttMs?: number;
    bandwidthBytesPerSec?: number;
  }) {
    this.maxConnections = opts?.maxConnections ?? 8;
    this.rttMs = opts?.rttMs ?? 35;
    this.bandwidthBytesPerSec = opts?.bandwidthBytesPerSec ?? 4 * 1024 * 1024;
  }

  resetStats(): void {
    this.totalFetchedBytes = 0;
    this.completedFetches = 0;
    this.abortedFetches = 0;
    this.failedFetches = 0;
    this.globalCalls = 0;
    this.peakConcurrency = 0;
    this.blockAttempts.clear();
    this.activePerPhase.clear();
    this.peakPerPhase.clear();
  }

  getPeakConcurrencyForPhase(phase: string): number {
    return this.peakPerPhase.get(phase) ?? 0;
  }

  private checkIdle(): void {
    if (this.active === 0 && this.waitQueue.length === 0) {
      const waiters = this.idleWaiters.splice(0);
      for (const w of waiters) w();
    }
  }

  async waitIdle(timeoutMs = 10_000): Promise<void> {
    if (this.active === 0 && this.waitQueue.length === 0) return;
    await new Promise<void>((resolve) => {
      const timer = setTimeout(resolve, timeoutMs);
      timer.unref?.();
      this.idleWaiters.push(() => {
        clearTimeout(timer);
        resolve();
      });
    });
  }

  private acquire(signal: AbortSignal): Promise<void> {
    if (signal.aborted) {
      return Promise.reject(new DOMException("Aborted", "AbortError"));
    }
    if (this.active < this.maxConnections) {
      this.active += 1;
      this.peakConcurrency = Math.max(this.peakConcurrency, this.active);
      return Promise.resolve();
    }
    return new Promise<void>((resolve, reject) => {
      const entry = {
        resolve: () => {
          signal.removeEventListener("abort", onAbort);
          this.active += 1;
          this.peakConcurrency = Math.max(this.peakConcurrency, this.active);
          resolve();
        },
        reject: (err: unknown) => {
          signal.removeEventListener("abort", onAbort);
          reject(err);
        },
        signal,
        onAbort: () => {},
      };
      const onAbort = () => {
        const idx = this.waitQueue.indexOf(entry);
        if (idx !== -1) this.waitQueue.splice(idx, 1);
        this.abortedFetches += 1;
        this.checkIdle();
        reject(new DOMException("Aborted", "AbortError"));
      };
      entry.onAbort = onAbort;
      signal.addEventListener("abort", onAbort, { once: true });
      this.waitQueue.push(entry);
    });
  }

  private release(): void {
    this.active = Math.max(0, this.active - 1);
    while (this.waitQueue.length > 0 && this.active < this.maxConnections) {
      const next = this.waitQueue.shift()!;
      if (next.signal.aborted) {
        next.reject(new DOMException("Aborted", "AbortError"));
        continue;
      }
      next.resolve();
      break;
    }
    this.checkIdle();
  }

  async fetchBlock(
    blockIndex: number,
    payloadLen: number,
    readPayload: () => Buffer,
    signal: AbortSignal,
    opts?: { phase?: string; faultInjector?: FaultInjector }
  ): Promise<Buffer> {
    await this.acquire(signal);
    const phase = opts?.phase ?? "default";
    const curPhase = (this.activePerPhase.get(phase) ?? 0) + 1;
    this.activePerPhase.set(phase, curPhase);
    this.peakPerPhase.set(phase, Math.max(this.peakPerPhase.get(phase) ?? 0, curPhase));

    this.globalCalls += 1;
    const callIdx = this.globalCalls;
    const attempt = (this.blockAttempts.get(blockIndex) ?? 0) + 1;
    this.blockAttempts.set(blockIndex, attempt);

    try {
      if (opts?.faultInjector?.onBeforeAttempt) {
        await opts.faultInjector.onBeforeAttempt(blockIndex, attempt, callIdx, signal);
      }

      // 1. RTT phase
      await sleepAbortable(this.rttMs, signal);

      // 2. Payload transfer phase (4 MB/s per connection)
      const transferMs = (payloadLen / this.bandwidthBytesPerSec) * 1000;
      const tTransferStart = performance.now();
      try {
        await sleepAbortable(transferMs, signal);
      } catch (err) {
        // Count partial bytes already sent over wire before client aborted
        const elapsed = Math.max(0, performance.now() - tTransferStart);
        const ratio = transferMs > 0 ? Math.min(1, elapsed / transferMs) : 0;
        this.totalFetchedBytes += Math.floor(payloadLen * ratio);
        this.abortedFetches += 1;
        throw err;
      }

      this.totalFetchedBytes += payloadLen;
      this.completedFetches += 1;
      return readPayload();
    } catch (err) {
      if ((err as { name?: string })?.name === "AbortError") {
        // already tracked if mid-transfer, or aborted during RTT
      } else {
        this.failedFetches += 1;
      }
      throw err;
    } finally {
      this.activePerPhase.set(phase, Math.max(0, (this.activePerPhase.get(phase) ?? 1) - 1));
      this.release();
    }
  }
}

// ============================================================================
// Virtual Media Helpers & HTTP Server Harness
// ============================================================================

const PATTERN_1MB = (() => {
  const buf = Buffer.allocUnsafe(1024 * 1024);
  for (let i = 0; i < buf.length; i++) {
    buf[i] = (i * 131 + 17) & 0xff;
  }
  return buf;
})();

function makeVirtualSlice(offset: number, length: number): Buffer {
  const out = Buffer.allocUnsafe(length);
  let remaining = length;
  let dstOff = 0;
  let srcOff = offset % PATTERN_1MB.length;
  while (remaining > 0) {
    const chunk = Math.min(remaining, PATTERN_1MB.length - srcOff);
    PATTERN_1MB.copy(out, dstOff, srcOff, srcOff + chunk);
    dstOff += chunk;
    remaining -= chunk;
    srcOff = 0;
  }
  return out;
}

function makeBenchConfig(tmpDir: string, relayToken = "bench-relay-token"): AppConfig {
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

interface MediaAssetDescriptor {
  cacheKey: string;
  fileSize: number;
  mimeType: string;
  fileName: string;
  needsRemux: boolean;
  duration: number;
  descriptor: SparseFileDescriptor;
}

function createBenchBridge(
  sparse: SparseVideoCache,
  assets: Map<number, MediaAssetDescriptor>,
  getRuntime: () => { baseUrl: string; signRawToken: (chatId: number, msgId: number) => string }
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
    user: null,
    downloadPoolSize: 8,
    cacheBytesUsed: 0,
    cacheQuotaBytes: 40 * 1024 * 1024 * 1024,
    activeStreams: 0,
    ffmpegAvailable: true,
    lastError: null,
  };

  const getAsset = (msgId: number): MediaAssetDescriptor => {
    const a = assets.get(msgId);
    if (!a) throw new Error(`Unknown bench msgId ${msgId}`);
    return a;
  };

  return {
    getStatus: () => mockStatus,
    configureCredentials: async () => mockStatus,
    startQrLogin: async () => mockStatus,
    sendPhoneCode: async () => mockStatus,
    submitPhoneCode: async () => mockStatus,
    submitPassword: async () => mockStatus,
    logout: async () => mockStatus,
    clearMediaCache: async () => ({ clearedBytes: 0, status: mockStatus }),
    getDialogs: async () => ({ status: mockStatus, folders: [], dialogs: [] }),
    searchDialogs: async () => [],
    getForumTopics: async () => [],
    getHistory: async (chatId) => ({ chatId, dialog: null, messages: [], hasMore: false }),
    getDiscussion: async () => ({
      discussionChatId: -1,
      rootMessageId: 1,
      rootMessage: null,
      comments: [],
      hasMore: false,
    }),
    sendMessage: async () => {
      throw new Error("not implemented");
    },
    sendUploadedMedia: async () => {
      throw new Error("not implemented");
    },
    editMessage: async () => {
      throw new Error("not implemented");
    },
    deleteMessages: async () => {},
    forwardMessages: async () => [],
    clickInlineButton: async () => ({ message: null, isAlert: false, url: null }),
    toggleReaction: async () => null,
    markRead: async () => {},
    getAvatar: async () => null,
    getSmallMedia: async () => null,
    getStreamDescriptor: async (_chatId, msgId) => {
      const a = getAsset(msgId);
      return {
        cacheKey: a.cacheKey,
        fileSize: a.fileSize,
        mimeType: a.mimeType,
        fileName: a.fileName,
        isHevc: false,
        needsRemux: a.needsRemux,
        duration: a.duration,
      };
    },
    prewarmVideo: async (_chatId, msgId) => {
      const a = getAsset(msgId);
      await sparse.prewarmHeadAndTail(a.descriptor);
    },
    openRangeStream: async (_chatId, msgId, rangeHeader, signal) => {
      const a = getAsset(msgId);
      const parsed = parseHttpByteRange(rangeHeader, a.fileSize);
      if (parsed.kind === "unsatisfiable") {
        const err = new Error("Range Not Satisfiable") as Error & {
          statusCode: number;
          totalSize: number;
        };
        err.statusCode = 416;
        err.totalSize = a.fileSize;
        throw err;
      }
      return {
        start: parsed.start,
        end: parsed.end,
        totalSize: a.fileSize,
        isPartial: parsed.isPartial,
        mimeType: a.mimeType,
        fileName: a.fileName,
        stream: sparse.openRangeStream(a.descriptor, parsed.start, parsed.end, signal),
      };
    },
    openRemuxStream: async (chatId, msgId, startSeconds, signal) => {
      const a = getAsset(msgId);
      void sparse.prewarmHeadAndTail(a.descriptor);
      const rt = getRuntime();
      const rawToken = rt.signRawToken(chatId, msgId);
      const stream = spawnLiveFmp4Remux({
        inputUrl: `${rt.baseUrl}/internal/tg/raw/${chatId}/${msgId}`,
        internalToken: rawToken,
        startSeconds: Math.max(0, startSeconds || 0),
        isHevc: false,
        signal,
      });
      return { mimeType: "video/mp4", stream };
    },
    close: async () => {
      await sparse.close();
    },
  };
}

// ============================================================================
// Raw HTTP Request Helpers (precise socket close & TTFF timing)
// ============================================================================

async function httpHead(urlStr: string): Promise<{ statusCode: number; headers: http.IncomingHttpHeaders }> {
  const url = new URL(urlStr);
  return await new Promise((resolve, reject) => {
    const req = http.request(
      {
        hostname: url.hostname,
        port: url.port,
        path: `${url.pathname}${url.search}`,
        method: "HEAD",
        agent: false,
      },
      (res) => {
        res.resume();
        res.once("end", () => resolve({ statusCode: res.statusCode ?? 0, headers: res.headers }));
      }
    );
    req.on("error", reject);
    req.end();
  });
}

async function httpGetUntilBytes(
  urlStr: string,
  opts: {
    range?: string;
    targetBytes?: number; // stop and close socket after receiving >= targetBytes (undefined = read full response)
    stopOnFirstChunk?: boolean;
  }
): Promise<{
  statusCode: number;
  headers: http.IncomingHttpHeaders;
  firstByteMs: number;
  totalMs: number;
  bytesRead: number;
  data: Buffer;
}> {
  const url = new URL(urlStr);
  const t0 = performance.now();
  return await new Promise((resolve, reject) => {
    const headers: Record<string, string> = {};
    if (opts.range) headers.Range = opts.range;

    let settled = false;
    let firstByteMs = -1;
    let bytesRead = 0;
    const chunks: Buffer[] = [];

    const req = http.request(
      {
        hostname: url.hostname,
        port: url.port,
        path: `${url.pathname}${url.search}`,
        method: "GET",
        headers,
        agent: false,
      },
      (res) => {
        const statusCode = res.statusCode ?? 0;
        const finish = (err?: Error) => {
          if (settled) return;
          settled = true;
          if (err) {
            reject(err);
          } else {
            resolve({
              statusCode,
              headers: res.headers,
              firstByteMs: firstByteMs < 0 ? performance.now() - t0 : firstByteMs,
              totalMs: performance.now() - t0,
              bytesRead,
              data: Buffer.concat(chunks),
            });
          }
        };

        if (statusCode >= 400) {
          res.on("data", (c: Buffer) => chunks.push(c));
          res.on("end", () => {
            finish(new Error(`HTTP ${statusCode}: ${Buffer.concat(chunks).toString("utf8").slice(0, 200)}`));
          });
          res.on("error", (e) => finish(e));
          return;
        }

        res.on("data", (chunk: Buffer) => {
          if (settled) return;
          if (chunk.length > 0 && firstByteMs < 0) {
            firstByteMs = performance.now() - t0;
          }
          chunks.push(chunk);
          bytesRead += chunk.length;

          const reachedFirst = Boolean(opts.stopOnFirstChunk && bytesRead > 0);
          const reachedTarget =
            typeof opts.targetBytes === "number" && bytesRead >= opts.targetBytes;
          if (reachedFirst || reachedTarget) {
            finish();
            res.destroy();
            req.destroy();
          }
        });

        res.on("end", () => {
          if (typeof opts.targetBytes === "number" && bytesRead < opts.targetBytes) {
            finish(new Error(`Premature EOF: received ${bytesRead}/${opts.targetBytes} bytes`));
            return;
          }
          finish();
        });

        res.on("aborted", () => {
          const err = new Error(`Stream aborted prematurely after ${bytesRead} bytes`) as Error & {
            bytesDelivered?: number;
          };
          err.bytesDelivered = bytesRead;
          finish(err);
        });

        res.on("error", (err) => {
          const wrapped = err as Error & { bytesDelivered?: number };
          wrapped.bytesDelivered = bytesRead;
          finish(wrapped);
        });
      }
    );

    req.on("error", (err) => {
      if (!settled) {
        settled = true;
        reject(err);
      }
    });

    req.end();
  });
}

// ============================================================================
// Fixture Generation (Real 10s MKV H.264 + AAC via ffmpeg)
// ============================================================================

function generateMkvFixture(ffmpegBin: string, outPath: string): Buffer {
  const res = spawnSync(
    ffmpegBin,
    [
      "-nostdin",
      "-hide_banner",
      "-loglevel",
      "error",
      "-y",
      "-f",
      "lavfi",
      "-i",
      "testsrc2=size=640x360:rate=30:duration=10",
      "-f",
      "lavfi",
      "-i",
      "sine=frequency=440:sample_rate=44100:duration=10",
      "-c:v",
      "libx264",
      "-preset",
      "ultrafast",
      "-pix_fmt",
      "yuv420p",
      "-b:v",
      "2400k",
      "-maxrate",
      "2400k",
      "-bufsize",
      "4800k",
      "-g",
      "30",
      "-c:a",
      "aac",
      "-b:a",
      "128k",
      outPath,
    ],
    { windowsHide: true, timeout: 30_000 }
  );
  if (res.status !== 0) {
    throw new Error(
      `Failed to generate MKV fixture via ffmpeg (status=${res.status}): ${res.stderr?.toString("utf8") ?? ""}`
    );
  }
  return fs.readFileSync(outPath);
}

// ============================================================================
// Benchmark Suite Execution
// ============================================================================

interface FaultRoundResult {
  round: number;
  survived: boolean;
  bytesDelivered: number;
  expectedBytes: number;
  durationMs: number;
  postRecoveryPeakConcurrency: number;
  error?: string;
}

interface BenchmarkReport {
  timestamp: string;
  nodeVersion: string;
  platform: string;
  ffmpegBin: string;
  mkvFixtureBytes: number;
  config: {
    rounds: number;
    seed: number;
    poolConnections: number;
    mtprotoRttMs: number;
    perConnectionMbps: number;
    sparseBlockSizeBytes: number;
  };
  metrics: {
    directTtffMs: SummaryStats;
    probeToSeekMs: SummaryStats;
    overfetchAmplificationRatio: SummaryStats;
    remuxTtffMs: SummaryStats;
    remuxSuccessCount: number;
    cachedReadThroughputMBps: SummaryStats;
    cachedBlockForwardMs: SummaryStats;
    transientFaultSurvivalRatePct: number;
    transientFaultSurvivedCount: number;
    transientFaultTotalRounds: number;
    transientPostRecoveryConcurrency: SummaryStats;
  };
  rawRounds: {
    directTtffMs: number[];
    probeToSeekMs: number[];
    overfetchRatio: number[];
    overfetchFetchedBytes: number[];
    remuxTtffMs: number[];
    cachedReadThroughputMBps: number[];
    cachedBlockForwardMs: number[];
    faultRounds: FaultRoundResult[];
  };
}

async function runSingleRoundServer(
  sparse: SparseVideoCache,
  assets: Map<number, MediaAssetDescriptor>,
  tmpDir: string
) {
  let srvRef!: Awaited<ReturnType<typeof createRelayServer>>;
  let baseUrl = "";
  const cfg = makeBenchConfig(tmpDir);
  const bridge = createBenchBridge(sparse, assets, () => ({
    baseUrl,
    signRawToken: (chatId, msgId) => srvRef.signScopedToken(`tg:raw:${chatId}:${msgId}`, 600),
  }));
  srvRef = await createRelayServer(cfg, [], { tgBridge: bridge });
  const listening = await srvRef.listen();
  baseUrl = listening.baseUrl;

  const issueTicket = async (chatId: number, msgId: number): Promise<string> => {
    const res = await srvRef.app.inject({
      method: "POST",
      url: "/api/tg/media-ticket",
      headers: { authorization: `Bearer ${cfg.relayToken}` },
      payload: { chatId, msgId },
    });
    const body = res.json() as { sig: string };
    return body.sig;
  };

  return { srv: srvRef, baseUrl, issueTicket };
}

async function main(): Promise<void> {
  const args = process.argv.slice(2);
  const jsonOnly = args.includes("--json");
  let rounds = 5;
  let seed = 0x52454c41;
  let outPath: string | null = null;

  for (let i = 0; i < args.length; i++) {
    if (args[i] === "--rounds" && args[i + 1]) {
      rounds = Math.max(1, Number(args[i + 1]) || 5);
      i++;
    } else if (args[i] === "--seed" && args[i + 1]) {
      seed = Number(args[i + 1]) || seed;
      i++;
    } else if (args[i] === "--out" && args[i + 1]) {
      outPath = args[i + 1]!;
      i++;
    }
  }

  const ffmpegBin = resolveFfmpegPath();
  if (!ffmpegBin) {
    throw new Error("ffmpeg binary not found in PATH; required for Remux TTFF benchmark");
  }

  const fixtureRoot = makeTempDir("relay-bench-fixture-");
  const mkvPath = path.join(fixtureRoot, "sample_10s.mkv");
  const mkvBuffer = generateMkvFixture(ffmpegBin, mkvPath);

  const rng = createSeededRng(seed);

  const directTtffSamples: number[] = [];
  const probeToSeekSamples: number[] = [];
  const overfetchRatioSamples: number[] = [];
  const overfetchFetchedSamples: number[] = [];
  const remuxTtffSamples: number[] = [];
  let remuxSuccessCount = 0;
  const cachedThroughputSamples: number[] = [];
  const cachedBlockForwardSamples: number[] = [];
  const faultRounds: FaultRoundResult[] = [];

  try {
    const virtualFileSize = 64 * 1024 * 1024; // 64 MB (128 blocks)
    const cachedFileSize = 16 * 1024 * 1024; // 16 MB (32 blocks)
    const faultFileSize = 12 * 1024 * 1024; // 12 MB (24 blocks)

    for (let r = 1; r <= rounds; r++) {
      // ----------------------------------------------------------------------
      // 1. Direct TTFF (ms): HEAD + bytes=0-1 + bytes=0- first 512 KB
      // ----------------------------------------------------------------------
      {
        const roundDir = makeTempDir("relay-bench-ttff-");
        const pool = new SimulatedMtprotoPool({ maxConnections: 8, rttMs: 35, bandwidthBytesPerSec: 4 * 1024 * 1024 });
        const sparse = new SparseVideoCache({ cacheDir: path.join(roundDir, "cache") });
        const assets = new Map<number, MediaAssetDescriptor>();
        assets.set(1, {
          cacheKey: `ttff_r${r}`,
          fileSize: virtualFileSize,
          mimeType: "video/mp4",
          fileName: "direct.mp4",
          needsRemux: false,
          duration: 120,
          descriptor: {
            cacheKey: `ttff_r${r}`,
            fileSize: virtualFileSize,
            mimeType: "video/mp4",
            fileName: "direct.mp4",
            fetcher: (idx, offset, limit, signal) => {
              const len = Math.min(limit, virtualFileSize - offset);
              return pool.fetchBlock(idx, len, () => makeVirtualSlice(offset, len), signal);
            },
          },
        });
        const { srv, baseUrl, issueTicket } = await runSingleRoundServer(sparse, assets, roundDir);
        try {
          const sig = await issueTicket(-1001, 1);
          const streamUrl = `${baseUrl}/api/tg/stream/-1001/1?sig=${encodeURIComponent(sig)}`;

          const t0 = performance.now();
          await httpHead(streamUrl);
          await httpGetUntilBytes(streamUrl, { range: "bytes=0-1", targetBytes: 2 });
          await httpGetUntilBytes(streamUrl, { range: "bytes=0-", targetBytes: SPARSE_BLOCK_SIZE });
          const ttffMs = performance.now() - t0;
          directTtffSamples.push(ttffMs);
        } finally {
          await pool.waitIdle();
          await srv.close();
          fs.rmSync(roundDir, { recursive: true, force: true });
        }
      }

      // ----------------------------------------------------------------------
      // 2. Probe-to-Seek Latency (ms) & Overfetch Amplification Ratio
      // ----------------------------------------------------------------------
      {
        const roundDir = makeTempDir("relay-bench-seek-");
        const pool = new SimulatedMtprotoPool({ maxConnections: 8, rttMs: 35, bandwidthBytesPerSec: 4 * 1024 * 1024 });
        const sparse = new SparseVideoCache({ cacheDir: path.join(roundDir, "cache") });
        const assets = new Map<number, MediaAssetDescriptor>();
        assets.set(1, {
          cacheKey: `seek_r${r}`,
          fileSize: virtualFileSize,
          mimeType: "video/mp4",
          fileName: "seek.mp4",
          needsRemux: false,
          duration: 120,
          descriptor: {
            cacheKey: `seek_r${r}`,
            fileSize: virtualFileSize,
            mimeType: "video/mp4",
            fileName: "seek.mp4",
            fetcher: (idx, offset, limit, signal) => {
              const len = Math.min(limit, virtualFileSize - offset);
              return pool.fetchBlock(idx, len, () => makeVirtualSlice(offset, len), signal);
            },
          },
        });
        const { srv, baseUrl, issueTicket } = await runSingleRoundServer(sparse, assets, roundDir);
        try {
          const sig = await issueTicket(-1001, 1);
          const streamUrl = `${baseUrl}/api/tg/stream/-1001/1?sig=${encodeURIComponent(sig)}`;

          pool.resetStats();
          const probeBytes = SPARSE_BLOCK_SIZE; // 512 KB
          const seekBytes = 2 * SPARSE_BLOCK_SIZE; // 1 MB at 50% offset
          const seekOffset = Math.floor(virtualFileSize / 2);

          // Probe: open bytes=0-, consume 512 KB, then close immediately (simulating resume seek)
          await httpGetUntilBytes(streamUrl, { range: "bytes=0-", targetBytes: probeBytes });

          // Immediately jump to 50% offset and consume 1 MB
          const tSeek = performance.now();
          await httpGetUntilBytes(streamUrl, {
            range: `bytes=${seekOffset}-`,
            targetBytes: seekBytes,
          });
          const seekLatencyMs = performance.now() - tSeek;

          // Wait for any un-aborted background prewarms/in-flight fetches to settle to measure total bytes pulled
          await pool.waitIdle();

          const consumedBytes = probeBytes + seekBytes;
          const overfetchRatio = pool.totalFetchedBytes / consumedBytes;
          probeToSeekSamples.push(seekLatencyMs);
          overfetchRatioSamples.push(overfetchRatio);
          overfetchFetchedSamples.push(pool.totalFetchedBytes);
        } finally {
          await pool.waitIdle();
          await srv.close();
          fs.rmSync(roundDir, { recursive: true, force: true });
        }
      }

      // ----------------------------------------------------------------------
      // 3. Real FFmpeg Remux TTFF (ms)
      // ----------------------------------------------------------------------
      {
        const roundDir = makeTempDir("relay-bench-remux-");
        const pool = new SimulatedMtprotoPool({ maxConnections: 8, rttMs: 35, bandwidthBytesPerSec: 4 * 1024 * 1024 });
        const sparse = new SparseVideoCache({ cacheDir: path.join(roundDir, "cache") });
        const assets = new Map<number, MediaAssetDescriptor>();
        assets.set(2, {
          cacheKey: `remux_r${r}`,
          fileSize: mkvBuffer.length,
          mimeType: "video/x-matroska",
          fileName: "sample_10s.mkv",
          needsRemux: true,
          duration: 10,
          descriptor: {
            cacheKey: `remux_r${r}`,
            fileSize: mkvBuffer.length,
            mimeType: "video/x-matroska",
            fileName: "sample_10s.mkv",
            fetcher: (idx, offset, limit, signal) => {
              const len = Math.min(limit, mkvBuffer.length - offset);
              return pool.fetchBlock(
                idx,
                len,
                () => mkvBuffer.subarray(offset, offset + len),
                signal
              );
            },
          },
        });
        const { srv, baseUrl, issueTicket } = await runSingleRoundServer(sparse, assets, roundDir);
        try {
          const sig = await issueTicket(-1001, 2);
          const remuxUrl = `${baseUrl}/api/tg/remux/-1001/2?sig=${encodeURIComponent(sig)}&start=0`;
          const res = await httpGetUntilBytes(remuxUrl, { stopOnFirstChunk: true });
          if (res.statusCode === 200 && res.bytesRead > 0) {
            remuxTtffSamples.push(res.firstByteMs);
            remuxSuccessCount += 1;
          }
        } catch {
          // Record failure cleanly without crashing benchmark
        } finally {
          await disposeActiveFfmpegProcesses();
          await pool.waitIdle();
          await srv.close();
          fs.rmSync(roundDir, { recursive: true, force: true });
        }
      }

      // ----------------------------------------------------------------------
      // 4. Cached Read Throughput (MB/s) & Block Forward Latency (16 MB disk-cached stream)
      // ----------------------------------------------------------------------
      {
        const roundDir = makeTempDir("relay-bench-cached-");
        const cacheDir = path.join(roundDir, "cache");
        const desc: SparseFileDescriptor = {
          cacheKey: `cached_r${r}`,
          fileSize: cachedFileSize,
          mimeType: "video/mp4",
          fileName: "cached_16mb.mp4",
          fetcher: async (_idx, offset, limit) => {
            const len = Math.min(limit, cachedFileSize - offset);
            return makeVirtualSlice(offset, len);
          },
        };

        // Pre-populate all 32 blocks on disk cleanly, then close to clear hotRam
        const preCache = new SparseVideoCache({ cacheDir });
        const totalBlocks = cachedFileSize / SPARSE_BLOCK_SIZE;
        for (let b = 0; b < totalBlocks; b++) {
          await preCache.ensureBlock(desc, b);
        }
        await preCache.close();

        // Reload cold-RAM, warm-disk cache and stream full 16 MB via HTTP
        const sparse = new SparseVideoCache({ cacheDir });
        const assets = new Map<number, MediaAssetDescriptor>();
        assets.set(3, {
          cacheKey: desc.cacheKey,
          fileSize: cachedFileSize,
          mimeType: "video/mp4",
          fileName: "cached_16mb.mp4",
          needsRemux: false,
          duration: 30,
          descriptor: {
            ...desc,
            fetcher: async () => {
              throw new Error("Unexpected network fetch on fully cached 16MB file");
            },
          },
        });
        const { srv, baseUrl, issueTicket } = await runSingleRoundServer(sparse, assets, roundDir);
        try {
          const sig = await issueTicket(-1001, 3);
          const streamUrl = `${baseUrl}/api/tg/stream/-1001/3?sig=${encodeURIComponent(sig)}`;
          const t0 = performance.now();
          const res = await httpGetUntilBytes(streamUrl, { range: "bytes=0-" });
          const elapsedMs = performance.now() - t0;
          if (res.bytesRead !== cachedFileSize) {
            throw new Error(`Expected ${cachedFileSize} bytes, got ${res.bytesRead}`);
          }
          const mbps = (cachedFileSize / (1024 * 1024)) / (elapsedMs / 1000);
          const perBlockMs = elapsedMs / totalBlocks;
          cachedThroughputSamples.push(mbps);
          cachedBlockForwardSamples.push(perBlockMs);
        } finally {
          await srv.close();
          fs.rmSync(roundDir, { recursive: true, force: true });
        }
      }

      // ----------------------------------------------------------------------
      // 5. Transient Fault Survival Rate (%) & Post-Recovery Concurrency Window
      // ----------------------------------------------------------------------
      {
        const roundDir = makeTempDir("relay-bench-fault-");
        const pool = new SimulatedMtprotoPool({ maxConnections: 8, rttMs: 35, bandwidthBytesPerSec: 4 * 1024 * 1024 });
        const sparse = new SparseVideoCache({ cacheDir: path.join(roundDir, "cache") });
        const totalBlocks = faultFileSize / SPARSE_BLOCK_SIZE; // 24 blocks

        // Sample 4 distinct fault blocks deterministically:
        // 1 early block in [0..1] (main-read/head path) + 3 blocks in [2..15] (prefetch & mid-stream path)
        const earlyFault = sampleDistinctInts(rng, 0, 1, 1);
        const midFaults = sampleDistinctInts(rng, 2, 15, 3, new Set(earlyFault));
        const faultBlockSet = new Set<number>([...earlyFault, ...midFaults]);
        const faultKinds = new Map<number, "ETIMEDOUT" | "ECONNRESET">();
        for (const b of faultBlockSet) {
          faultKinds.set(b, rng() < 0.5 ? "ETIMEDOUT" : "ECONNRESET");
        }

        const faultInjector: FaultInjector = {
          onBeforeAttempt: async (blockIndex, attemptForBlock, _globalCallIndex, signal) => {
            if (faultBlockSet.has(blockIndex) && attemptForBlock === 1) {
              await sleepAbortable(20, signal);
              const kind = faultKinds.get(blockIndex) ?? "ETIMEDOUT";
              const err = new Error(`${kind}: simulated transient network timeout on block ${blockIndex}`) as Error & {
                code: string;
                transient: boolean;
              };
              err.code = kind;
              err.transient = true;
              throw err;
            }
          },
        };

        const assets = new Map<number, MediaAssetDescriptor>();
        assets.set(4, {
          cacheKey: `fault_r${r}`,
          fileSize: faultFileSize,
          mimeType: "video/mp4",
          fileName: "fault_test.mp4",
          needsRemux: false,
          duration: 30,
          descriptor: {
            cacheKey: `fault_r${r}`,
            fileSize: faultFileSize,
            mimeType: "video/mp4",
            fileName: "fault_test.mp4",
            fetcher: (idx, offset, limit, signal) => {
              const len = Math.min(limit, faultFileSize - offset);
              // Exclude TAIL_PREWARM_BLOCKS (last 3 blocks) so concurrency strictly measures streaming window
              const phase =
                idx >= Math.floor(totalBlocks / 2) && idx < totalBlocks - 3
                  ? "second_half_stream"
                  : "other";
              return pool.fetchBlock(
                idx,
                len,
                () => makeVirtualSlice(offset, len),
                signal,
                { phase, faultInjector }
              );
            },
          },
        });

        const { srv, baseUrl, issueTicket } = await runSingleRoundServer(sparse, assets, roundDir);
        const t0 = performance.now();
        try {
          const sig = await issueTicket(-1001, 4);
          const streamUrl = `${baseUrl}/api/tg/stream/-1001/4?sig=${encodeURIComponent(sig)}`;
          const res = await httpGetUntilBytes(streamUrl, { range: "bytes=0-" });
          const elapsedMs = performance.now() - t0;
          const expectedHead = makeVirtualSlice(0, Math.min(1024, faultFileSize));
          const expectedTail = makeVirtualSlice(faultFileSize - 1024, 1024);
          const intact =
            res.bytesRead === faultFileSize &&
            res.data.subarray(0, 1024).equals(expectedHead) &&
            res.data.subarray(faultFileSize - 1024).equals(expectedTail);

          faultRounds.push({
            round: r,
            survived: intact,
            bytesDelivered: res.bytesRead,
            expectedBytes: faultFileSize,
            durationMs: round2(elapsedMs),
            postRecoveryPeakConcurrency: pool.getPeakConcurrencyForPhase("second_half_stream"),
          });
        } catch (err) {
          const delivered = (err as { bytesDelivered?: number } | null)?.bytesDelivered ?? 0;
          faultRounds.push({
            round: r,
            survived: false,
            bytesDelivered: delivered,
            expectedBytes: faultFileSize,
            durationMs: round2(performance.now() - t0),
            postRecoveryPeakConcurrency: pool.getPeakConcurrencyForPhase("second_half_stream"),
            error: err instanceof Error ? err.message : String(err),
          });
        } finally {
          await pool.waitIdle();
          await srv.close();
          fs.rmSync(roundDir, { recursive: true, force: true });
        }
      }
    }
  } finally {
    fs.rmSync(fixtureRoot, { recursive: true, force: true });
  }

  const survivedCount = faultRounds.filter((f) => f.survived).length;
  const survivalRatePct = round2((survivedCount / rounds) * 100);

  const report: BenchmarkReport = {
    timestamp: new Date().toISOString(),
    nodeVersion: process.version,
    platform: `${process.platform}-${process.arch}`,
    ffmpegBin,
    mkvFixtureBytes: mkvBuffer.length,
    config: {
      rounds,
      seed,
      poolConnections: 8,
      mtprotoRttMs: 35,
      perConnectionMbps: 4,
      sparseBlockSizeBytes: SPARSE_BLOCK_SIZE,
    },
    metrics: {
      directTtffMs: summarize(directTtffSamples),
      probeToSeekMs: summarize(probeToSeekSamples),
      overfetchAmplificationRatio: summarize(overfetchRatioSamples),
      remuxTtffMs: summarize(remuxTtffSamples),
      remuxSuccessCount,
      cachedReadThroughputMBps: summarize(cachedThroughputSamples),
      cachedBlockForwardMs: summarize(cachedBlockForwardSamples),
      transientFaultSurvivalRatePct: survivalRatePct,
      transientFaultSurvivedCount: survivedCount,
      transientFaultTotalRounds: rounds,
      transientPostRecoveryConcurrency: summarize(
        faultRounds.map((f) => f.postRecoveryPeakConcurrency)
      ),
    },
    rawRounds: {
      directTtffMs: directTtffSamples.map(round2),
      probeToSeekMs: probeToSeekSamples.map(round2),
      overfetchRatio: overfetchRatioSamples.map(round2),
      overfetchFetchedBytes: overfetchFetchedSamples,
      remuxTtffMs: remuxTtffSamples.map(round2),
      cachedReadThroughputMBps: cachedThroughputSamples.map(round2),
      cachedBlockForwardMs: cachedBlockForwardSamples.map(round2),
      faultRounds,
    },
  };

  if (outPath) {
    fs.mkdirSync(path.dirname(outPath), { recursive: true });
    fs.writeFileSync(outPath, JSON.stringify(report, null, 2), "utf8");
  }

  if (jsonOnly) {
    console.log(JSON.stringify(report, null, 2));
    return;
  }

  console.log("=== Relay TG Streaming Benchmark Report ===");
  console.log(
    `Timestamp: ${report.timestamp} | Node: ${report.nodeVersion} | Rounds: ${rounds} | Seed: 0x${seed.toString(16)}`
  );
  console.log(
    `Simulation: 8-conn MTProto pool, RTT=35ms, 4 MB/s/conn | MKV Fixture: ${(mkvBuffer.length / (1024 * 1024)).toFixed(2)} MB`
  );
  console.log("");
  console.log("[1. Latency Metrics]");
  console.log(
    `  Direct TTFF (HEAD + 0-1 + 512KB):       median=${report.metrics.directTtffMs.median} ms | p95=${report.metrics.directTtffMs.p95} ms`
  );
  console.log(
    `  Probe-to-Seek Latency (50% 1MB):        median=${report.metrics.probeToSeekMs.median} ms | p95=${report.metrics.probeToSeekMs.p95} ms`
  );
  console.log(
    `  Real FFmpeg Remux TTFF (10s MKV->fMP4): median=${report.metrics.remuxTtffMs.median} ms | p95=${report.metrics.remuxTtffMs.p95} ms (${remuxSuccessCount}/${rounds} ok)`
  );
  console.log("");
  console.log("[2. Network Efficiency Metrics]");
  console.log(
    `  Seek Overfetch Amplification Ratio:     median=${report.metrics.overfetchAmplificationRatio.median}x | p95=${report.metrics.overfetchAmplificationRatio.p95}x (fetched=[${overfetchFetchedSamples.map((b) => (b / (1024 * 1024)).toFixed(2) + "MB").join(", ")}])`
  );
  console.log(
    `  Cached Read Throughput (16MB disk):     median=${report.metrics.cachedReadThroughputMBps.median} MB/s | p95=${report.metrics.cachedReadThroughputMBps.p95} MB/s`
  );
  console.log(
    `  Cached Block Forward Latency (512KB):   median=${report.metrics.cachedBlockForwardMs.median} ms | p95=${report.metrics.cachedBlockForwardMs.p95} ms`
  );
  console.log("");
  console.log("[3. Link Quality & Resilience Metrics]");
  console.log(
    `  Transient Fault Survival Rate (4 faults): ${report.metrics.transientFaultSurvivalRatePct}% (${survivedCount}/${rounds})`
  );
  console.log(
    `  Post-Recovery Peak Concurrency (2nd half): median=${report.metrics.transientPostRecoveryConcurrency.median} | p95=${report.metrics.transientPostRecoveryConcurrency.p95}`
  );
  for (const fr of faultRounds) {
    console.log(
      `    round ${fr.round}: survived=${fr.survived} bytes=${fr.bytesDelivered}/${fr.expectedBytes} duration=${fr.durationMs}ms secondHalfPeakWorkers=${fr.postRecoveryPeakConcurrency}${fr.error ? ` err="${fr.error}"` : ""}`
    );
  }
}

main().catch((err) => {
  console.error(err);
  process.exitCode = 1;
});
