import { execFile } from "node:child_process";
import crypto from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import { Readable } from "node:stream";

function tryEnableWindowsSparse(filePath: string): Promise<boolean> {
  if (process.platform !== "win32") {
    return Promise.resolve(true);
  }
  return new Promise<boolean>((resolve) => {
    execFile(
      "fsutil",
      ["sparse", "setflag", filePath],
      { windowsHide: true, timeout: 2000 },
      (err) => {
        resolve(!err);
      }
    );
  });
}

export const SPARSE_BLOCK_SIZE = 512 * 1024; // 512 KB (divides 1 MB, 4096-aligned for MTProto)
export const DEFAULT_READAHEAD_BLOCKS = 128; // 128 * 512 KB = 64 MB sliding window ahead of playhead
export const DEFAULT_STREAM_WORKERS = 12; // 12 concurrent block workers per active stream
export const DEFAULT_HOT_RAM_BLOCKS = 256; // 256 * 512 KB = 128 MB hot in-memory ring cache
export const HEAD_PREWARM_BLOCKS = 8; // First 4 MB (ftyp + faststart moov + initial keyframes)
export const TAIL_PREWARM_BLOCKS = 4; // Last 2 MB (EOF moov atom for unoptimized/document MP4s)
const INITIAL_STREAM_READAHEAD_BLOCKS = 32; // 32 * 512 KB = 16 MB immediate readahead on seek/start
const DEFAULT_BACKGROUND_FILL_MAX_FILE_BYTES = 2 * 1024 * 1024 * 1024; // 2 GB max for eager full-file fill
const DEFAULT_BACKGROUND_FILL_WORKERS = 3; // 3 low-priority idle workers for background fill
const DEFAULT_BACKGROUND_YIELD_GRACE_MS = 40;
const MAX_BG_FILL_CONSECUTIVE_TRANSIENT_FAILURES = 6;
const MAX_TRANSIENT_BLOCK_RETRIES = 2;
const TRANSIENT_RETRY_BASE_MS = [40, 120] as const;
const MAX_CIRCUIT_BREAKER_PREFETCH_FAILURES = 8;
export const MAX_COALESCED_DISK_READ_BLOCKS = 8; // 8 * 512 KB = 4 MB per coalesced fh.read

class BackgroundPreemptedError extends Error {
  constructor() {
    super("Background fetch preempted by foreground stream");
    this.name = "BackgroundPreemptedError";
  }
}

const TRANSIENT_ERROR_CODES = new Set([
  "ETIMEDOUT",
  "ECONNRESET",
  "ECONNREFUSED",
  "EAI_AGAIN",
  "UND_ERR_CONNECT_TIMEOUT",
]);

const TRANSIENT_HTTP_STATUSES = new Set([502, 503, 504]);
const NON_RETRYABLE_HTTP_STATUSES = new Set([400, 401, 403, 404, 413, 416]);

function isTransientTransportError(err: unknown): boolean {
  if (!err || typeof err !== "object") return false;
  const anyErr = err as {
    name?: unknown;
    code?: unknown;
    statusCode?: unknown;
    transient?: unknown;
    message?: unknown;
    text?: unknown;
    cause?: unknown;
  };

  if (anyErr.name === "AbortError") return false;

  const msg = typeof anyErr.message === "string" ? anyErr.message : "";
  const rpcText = typeof anyErr.text === "string" ? anyErr.text : "";

  if (msg.startsWith("Short read") || msg.includes("Short read for block")) {
    return false;
  }

  const combined = `${rpcText} ${msg}`;
  if (
    combined.includes("FILE_MIGRATE") ||
    combined.includes("MTPROTO_CLUSTER_INVALID") ||
    combined.includes("FILE_REFERENCE_") ||
    combined.includes("FILEREF_UPGRADE_NEEDED")
  ) {
    return false;
  }

  if (typeof anyErr.statusCode === "number") {
    if (NON_RETRYABLE_HTTP_STATUSES.has(anyErr.statusCode)) {
      return false;
    }
    if (TRANSIENT_HTTP_STATUSES.has(anyErr.statusCode)) {
      return true;
    }
    if (anyErr.statusCode >= 400 && anyErr.statusCode < 500) {
      return false;
    }
  }

  if (anyErr.transient === true) {
    return true;
  }

  if (typeof anyErr.code === "string" && TRANSIENT_ERROR_CODES.has(anyErr.code)) {
    return true;
  }

  if (anyErr.cause && typeof anyErr.cause === "object") {
    const causeCode = (anyErr.cause as { code?: unknown }).code;
    if (typeof causeCode === "string" && TRANSIENT_ERROR_CODES.has(causeCode)) {
      return true;
    }
  }

  if (/\b(?:ETIMEDOUT|ECONNRESET|ECONNREFUSED|EAI_AGAIN|UND_ERR_CONNECT_TIMEOUT)\b/.test(msg)) {
    return true;
  }

  return false;
}

function sleepAbortable(ms: number, signal: AbortSignal): Promise<void> {
  if (signal.aborted) {
    return Promise.reject(new DOMException("Aborted", "AbortError"));
  }
  if (ms <= 0) return Promise.resolve();
  return new Promise<void>((resolve, reject) => {
    const onAbort = () => {
      clearTimeout(timer);
      reject(new DOMException("Aborted", "AbortError"));
    };
    const timer = setTimeout(() => {
      signal.removeEventListener("abort", onAbort);
      resolve();
    }, ms);
    signal.addEventListener("abort", onAbort, { once: true });
  });
}

export type SparseChunkFetcher = (
  blockIndex: number,
  offset: number,
  limit: number,
  signal: AbortSignal
) => Promise<Uint8Array>;

export interface SparseFileDescriptor {
  cacheKey: string;
  fileSize: number;
  mimeType: string;
  fileName: string;
  fetcher: SparseChunkFetcher;
}

interface PersistedSparseMeta {
  cacheKey: string;
  fileSize: number;
  mimeType: string;
  fileName: string;
  totalBlocks: number;
  downloadedBlocks: number;
  lastAccessedAt: number;
  bitsetBase64: string;
}

interface InFlightBlock {
  promise: Promise<Buffer>;
  persistPromise: Promise<void> | null;
  controller: AbortController;
  waiters: number;
  foregroundWaiters: number;
  isBackgroundOnly: boolean;
  preempted: boolean;
  keepInHotRam: boolean;
}

interface BackgroundFillState {
  controller: AbortController;
  promise: Promise<void>;
}

interface SparseEntry {
  cacheKey: string;
  partPath: string;
  metaPath: string;
  fileSize: number;
  mimeType: string;
  fileName: string;
  totalBlocks: number;
  downloadedBlocks: number;
  lastAccessedAt: number;
  bitset: Uint8Array;
  handlePromise: Promise<fs.promises.FileHandle> | null;
  handle: fs.promises.FileHandle | null;
  inFlight: Map<number, InFlightBlock>;
  settlingFlights: Set<InFlightBlock>;
  pendingDiskWrites: Set<Promise<void>>;
  bgFill: BackgroundFillState | null;
  activeReaders: number;
  metaDirty: boolean;
  metaSaveTimer: NodeJS.Timeout | null;
  evicted: boolean;
  isSparse: boolean;
  nonSparseHighWaterBytes: number;
}

export type ParsedByteRange =
  | { kind: "ok"; start: number; end: number; isPartial: boolean }
  | { kind: "unsatisfiable" };

/**
 * Strictly parses an HTTP `Range` header against `totalSize`.
 * - Missing or non-`bytes=` unit headers return full content (`isPartial: false`).
 * - `bytes=` ranges require strict decimal digits (rejecting trailing junk like `bytes=0abc-10`)
 *   and return `{ kind: "unsatisfiable" }` when malformed or out of bounds.
 */
export function parseHttpByteRange(
  rangeHeader: string | undefined,
  totalSize: number
): ParsedByteRange {
  if (!Number.isSafeInteger(totalSize) || totalSize <= 0) {
    return { kind: "unsatisfiable" };
  }
  if (!rangeHeader || !rangeHeader.trim()) {
    return { kind: "ok", start: 0, end: totalSize - 1, isPartial: false };
  }

  const trimmed = rangeHeader.trim();
  if (!/^bytes=/i.test(trimmed)) {
    return { kind: "ok", start: 0, end: totalSize - 1, isPartial: false };
  }

  const afterUnit = trimmed.slice(6).trim();
  if (!afterUnit) {
    return { kind: "unsatisfiable" };
  }
  const spec = afterUnit.split(",")[0]?.trim() ?? "";
  if (!spec) {
    return { kind: "unsatisfiable" };
  }

  // Suffix range: bytes=-65536
  const suffixMatch = /^-(\d+)$/.exec(spec);
  if (suffixMatch) {
    const suffixLen = Number(suffixMatch[1]);
    if (!Number.isSafeInteger(suffixLen) || suffixLen <= 0) {
      return { kind: "unsatisfiable" };
    }
    const start = Math.max(0, totalSize - suffixLen);
    return { kind: "ok", start, end: totalSize - 1, isPartial: true };
  }

  // Open-ended range: bytes=2500000000-
  const openMatch = /^(\d+)-$/.exec(spec);
  if (openMatch) {
    const start = Number(openMatch[1]);
    if (!Number.isSafeInteger(start) || start < 0 || start >= totalSize) {
      return { kind: "unsatisfiable" };
    }
    return { kind: "ok", start, end: totalSize - 1, isPartial: true };
  }

  // Closed range: bytes=0-1023
  const closedMatch = /^(\d+)-(\d+)$/.exec(spec);
  if (closedMatch) {
    const start = Number(closedMatch[1]);
    const parsedEnd = Number(closedMatch[2]);
    if (
      !Number.isSafeInteger(start) ||
      !Number.isSafeInteger(parsedEnd) ||
      start < 0 ||
      start >= totalSize ||
      parsedEnd < start
    ) {
      return { kind: "unsatisfiable" };
    }
    return {
      kind: "ok",
      start,
      end: Math.min(parsedEnd, totalSize - 1),
      isPartial: true,
    };
  }

  return { kind: "unsatisfiable" };
}

function sanitizeCacheKey(raw: string): string {
  return raw.replace(/[^a-zA-Z0-9._-]/g, "_").slice(0, 140) || "default";
}

function hasBit(bitset: Uint8Array, index: number): boolean {
  const byteIdx = index >>> 3;
  const mask = 1 << (index & 7);
  return ((bitset[byteIdx] ?? 0) & mask) !== 0;
}

function setBit(bitset: Uint8Array, index: number): boolean {
  const byteIdx = index >>> 3;
  const mask = 1 << (index & 7);
  if (((bitset[byteIdx] ?? 0) & mask) !== 0) {
    return false;
  }
  bitset[byteIdx] = (bitset[byteIdx] ?? 0) | mask;
  return true;
}

function writeFileAtomicSync(filePath: string, content: string): void {
  const tmpPath = `${filePath}.${process.pid}.${crypto.randomBytes(4).toString("hex")}.tmp`;
  try {
    fs.writeFileSync(tmpPath, content, "utf8");
    fs.renameSync(tmpPath, filePath);
  } catch (err) {
    try {
      fs.rmSync(tmpPath, { force: true });
    } catch {
      // ignore
    }
    throw err;
  }
}

export interface BackgroundFillOptions {
  maxBytes?: number;
  startBlock?: number;
}

export interface SparseVideoCacheOptions {
  cacheDir: string;
  maxBytes?: number;
  readaheadBlocks?: number;
  streamWorkers?: number;
  hotRamBlocks?: number;
  backgroundFillMaxFileBytes?: number;
  backgroundFillWorkers?: number;
  backgroundYieldGraceMs?: number;
  autoBackgroundFill?: boolean;
}

export class SparseVideoCache {
  private readonly videosDir: string;
  private readonly maxBytes: number;
  private readonly readaheadBlocks: number;
  private readonly streamWorkers: number;
  private readonly hotRamBlocks: number;
  private readonly backgroundFillMaxFileBytes: number;
  private readonly backgroundFillWorkers: number;
  private readonly backgroundYieldGraceMs: number;
  private readonly autoBackgroundFill: boolean;

  private readonly entries = new Map<string, SparseEntry>();
  private readonly hotRam = new Map<string, Buffer>();
  private readonly pendingEvictions = new Map<string, Promise<void>>();
  private readonly activeStreamAborters = new Set<() => void>();
  private readonly foregroundIdleWaiters = new Set<() => void>();
  private foregroundFetchesInFlight = 0;
  private foregroundIdleTimer: NodeJS.Timeout | null = null;
  private activeBgFillKey: string | null = null;
  private evictionInFlight: Promise<void> | null = null;
  private evictionRecheckProtectKey: string | null = null;
  private activeStreamsCount = 0;
  private closed = false;

  constructor(options: SparseVideoCacheOptions) {
    this.videosDir = path.join(options.cacheDir, "videos");
    fs.mkdirSync(this.videosDir, { recursive: true });
    this.maxBytes = options.maxBytes ?? 40 * 1024 * 1024 * 1024;
    this.readaheadBlocks = options.readaheadBlocks ?? DEFAULT_READAHEAD_BLOCKS;
    this.streamWorkers = options.streamWorkers ?? DEFAULT_STREAM_WORKERS;
    this.hotRamBlocks = options.hotRamBlocks ?? DEFAULT_HOT_RAM_BLOCKS;
    this.backgroundFillMaxFileBytes =
      options.backgroundFillMaxFileBytes ?? DEFAULT_BACKGROUND_FILL_MAX_FILE_BYTES;
    this.backgroundFillWorkers = Math.max(
      1,
      Math.trunc(options.backgroundFillWorkers ?? DEFAULT_BACKGROUND_FILL_WORKERS)
    );
    this.backgroundYieldGraceMs =
      typeof options.backgroundYieldGraceMs === "number" && options.backgroundYieldGraceMs >= 0
        ? options.backgroundYieldGraceMs
        : DEFAULT_BACKGROUND_YIELD_GRACE_MS;
    this.autoBackgroundFill = Boolean(options.autoBackgroundFill);
    this.hydrateFromDisk();
  }

  get activeStreams(): number {
    return this.activeStreamsCount;
  }

  get quotaBytes(): number {
    return this.maxBytes;
  }

  isForegroundBusy(): boolean {
    return this.foregroundFetchesInFlight > 0;
  }

  isFullyCached(cacheKey: string): boolean {
    const entry = this.entries.get(cacheKey);
    if (!entry || entry.evicted) return false;
    return entry.downloadedBlocks >= entry.totalBlocks;
  }

  getCachedFilePath(cacheKey: string): string | null {
    const entry = this.entries.get(cacheKey);
    if (
      !entry ||
      entry.evicted ||
      entry.downloadedBlocks < entry.totalBlocks ||
      entry.pendingDiskWrites.size > 0
    ) {
      return null;
    }
    return fs.existsSync(entry.partPath) ? entry.partPath : null;
  }

  getEntryStats(cacheKey: string): {
    downloadedBlocks: number;
    totalBlocks: number;
    isComplete: boolean;
    isBackgroundFilling: boolean;
  } | null {
    const entry = this.entries.get(cacheKey);
    if (!entry || entry.evicted) return null;
    return {
      downloadedBlocks: entry.downloadedBlocks,
      totalBlocks: entry.totalBlocks,
      isComplete: entry.downloadedBlocks >= entry.totalBlocks,
      isBackgroundFilling: entry.bgFill !== null,
    };
  }

  private incrementForegroundDemand(): void {
    this.foregroundFetchesInFlight += 1;
    if (this.foregroundIdleTimer) {
      clearTimeout(this.foregroundIdleTimer);
      this.foregroundIdleTimer = null;
    }
    this.preemptBackgroundOnlyFlights();
  }

  private decrementForegroundDemand(): void {
    this.foregroundFetchesInFlight = Math.max(0, this.foregroundFetchesInFlight - 1);
    if (this.foregroundFetchesInFlight === 0 && this.foregroundIdleWaiters.size > 0) {
      if (this.backgroundYieldGraceMs <= 0 || this.closed) {
        this.notifyForegroundIdle();
      } else if (!this.foregroundIdleTimer) {
        this.foregroundIdleTimer = setTimeout(() => {
          this.foregroundIdleTimer = null;
          if (this.foregroundFetchesInFlight === 0 || this.closed) {
            this.notifyForegroundIdle();
          }
        }, this.backgroundYieldGraceMs);
        this.foregroundIdleTimer.unref?.();
      }
    }
  }

  private notifyForegroundIdle(): void {
    if (this.foregroundIdleWaiters.size === 0) return;
    const waiters = Array.from(this.foregroundIdleWaiters);
    this.foregroundIdleWaiters.clear();
    for (const wake of waiters) {
      try {
        wake();
      } catch {
        // ignore
      }
    }
  }

  private preemptBackgroundOnlyFlights(): void {
    for (const entry of this.entries.values()) {
      for (const [blockIdx, flight] of Array.from(entry.inFlight.entries())) {
        if (flight.isBackgroundOnly && flight.foregroundWaiters === 0) {
          flight.preempted = true;
          entry.inFlight.delete(blockIdx);
          flight.controller.abort();
        }
      }
    }
  }

  waitForForegroundIdle(signal?: AbortSignal): Promise<void> {
    if (signal?.aborted) {
      return Promise.reject(new DOMException("Aborted", "AbortError"));
    }
    if (this.closed || (this.foregroundFetchesInFlight === 0 && !this.foregroundIdleTimer)) {
      return Promise.resolve();
    }
    return new Promise<void>((resolve, reject) => {
      let settled = false;
      const wake = () => {
        if (settled) return;
        settled = true;
        if (signal) signal.removeEventListener("abort", onAbort);
        resolve();
      };
      const onAbort = () => {
        if (settled) return;
        settled = true;
        this.foregroundIdleWaiters.delete(wake);
        reject(new DOMException("Aborted", "AbortError"));
      };
      this.foregroundIdleWaiters.add(wake);
      if (signal) {
        signal.addEventListener("abort", onAbort, { once: true });
      }
      if (this.closed || (this.foregroundFetchesInFlight === 0 && !this.foregroundIdleTimer)) {
        this.foregroundIdleWaiters.delete(wake);
        wake();
      }
    });
  }

  private hasForegroundInFlight(entry: SparseEntry): boolean {
    for (const flight of entry.inFlight.values()) {
      if (!flight.isBackgroundOnly || flight.foregroundWaiters > 0) {
        return true;
      }
    }
    return false;
  }

  get usedBytes(): number {
    let total = 0;
    for (const entry of this.entries.values()) {
      if (entry.evicted) continue;
      const approx = entry.downloadedBlocks * SPARSE_BLOCK_SIZE;
      const effective = entry.isSparse
        ? approx
        : Math.max(approx, entry.nonSparseHighWaterBytes);
      total += Math.min(entry.fileSize, effective);
    }
    return total;
  }

  private hydrateFromDisk(): void {
    let files: string[] = [];
    try {
      files = fs.readdirSync(this.videosDir);
    } catch {
      return;
    }

    const validPartFiles = new Set<string>();

    // 1. Clean up stale temp files and hydrate valid .meta.json entries
    for (const name of files) {
      if (name.endsWith(".tmp")) {
        fs.rmSync(path.join(this.videosDir, name), { force: true });
        continue;
      }
      if (!name.endsWith(".meta.json")) continue;

      const metaPath = path.join(this.videosDir, name);
      const base = name.slice(0, -".meta.json".length);
      const partName = `${base}.part`;
      const partPath = path.join(this.videosDir, partName);

      let valid = false;
      try {
        if (fs.existsSync(partPath)) {
          const parsed = JSON.parse(fs.readFileSync(metaPath, "utf8")) as PersistedSparseMeta;
          if (
            parsed &&
            typeof parsed.cacheKey === "string" &&
            parsed.cacheKey.trim().length > 0 &&
            typeof parsed.fileSize === "number" &&
            Number.isSafeInteger(parsed.fileSize) &&
            parsed.fileSize > 0
          ) {
            const totalBlocks = Math.ceil(parsed.fileSize / SPARSE_BLOCK_SIZE);
            const expectedLen = Math.ceil(totalBlocks / 8);
            const rawBits = Buffer.from(parsed.bitsetBase64 || "", "base64");
            if (rawBits.length === expectedLen) {
              const bitset = new Uint8Array(expectedLen);
              bitset.set(rawBits);
              let downloadedBlocks = 0;
              for (let i = 0; i < totalBlocks; i++) {
                if (hasBit(bitset, i)) downloadedBlocks++;
              }
              this.entries.set(parsed.cacheKey, {
                cacheKey: parsed.cacheKey,
                partPath,
                metaPath,
                fileSize: parsed.fileSize,
                mimeType: parsed.mimeType || "video/mp4",
                fileName: parsed.fileName || `${base}.mp4`,
                totalBlocks,
                downloadedBlocks,
                lastAccessedAt: parsed.lastAccessedAt || Date.now(),
                bitset,
                handlePromise: null,
                handle: null,
                inFlight: new Map(),
                settlingFlights: new Set(),
                pendingDiskWrites: new Set(),
                bgFill: null,
                activeReaders: 0,
                metaDirty: false,
                metaSaveTimer: null,
                evicted: false,
                isSparse: true,
                nonSparseHighWaterBytes: 0,
              });
              validPartFiles.add(partName);
              valid = true;
            }
          }
        }
      } catch {
        // Corrupt metadata -> purge below
      }

      if (!valid) {
        fs.rmSync(metaPath, { force: true });
        fs.rmSync(partPath, { force: true });
      }
    }

    // 2. Reclaim any orphan .part files lacking a valid .meta.json so they never escape quota
    for (const name of files) {
      if (!name.endsWith(".part")) continue;
      if (!validPartFiles.has(name)) {
        fs.rmSync(path.join(this.videosDir, name), { force: true });
      }
    }

    // 3. Enforce quota on hydrated entries immediately
    if (this.usedBytes > this.maxBytes) {
      const oldest = Array.from(this.entries.values()).sort(
        (a, b) => a.lastAccessedAt - b.lastAccessedAt
      );
      for (const victim of oldest) {
        if (this.usedBytes <= this.maxBytes * 0.9) break;
        victim.evicted = true;
        this.entries.delete(victim.cacheKey);
        fs.rmSync(victim.partPath, { force: true });
        fs.rmSync(victim.metaPath, { force: true });
      }
    }
  }

  private getOrCreateEntry(desc: SparseFileDescriptor): SparseEntry {
    const existing = this.entries.get(desc.cacheKey);
    if (existing && !existing.evicted) {
      if (existing.fileSize === desc.fileSize) {
        existing.lastAccessedAt = Date.now();
        return existing;
      }
      // Evict mismatched-size entry cleanly so its FD, timers, inFlight, and hotRam never leak
      void this.evictEntry(existing);
    }
    const safeBase = sanitizeCacheKey(desc.cacheKey);
    const partPath = path.join(this.videosDir, `${safeBase}.part`);
    const metaPath = path.join(this.videosDir, `${safeBase}.meta.json`);
    const totalBlocks = Math.max(1, Math.ceil(desc.fileSize / SPARSE_BLOCK_SIZE));
    const bitset = new Uint8Array(Math.ceil(totalBlocks / 8));
    const entry: SparseEntry = {
      cacheKey: desc.cacheKey,
      partPath,
      metaPath,
      fileSize: desc.fileSize,
      mimeType: desc.mimeType,
      fileName: desc.fileName,
      totalBlocks,
      downloadedBlocks: 0,
      lastAccessedAt: Date.now(),
      bitset,
      handlePromise: null,
      handle: null,
      inFlight: new Map(),
      settlingFlights: new Set(),
      pendingDiskWrites: new Set(),
      bgFill: null,
      activeReaders: 0,
      metaDirty: true,
      metaSaveTimer: null,
      evicted: false,
      isSparse: true,
      nonSparseHighWaterBytes: 0,
    };
    this.entries.set(desc.cacheKey, entry);
    return entry;
  }

  private async ensureHandle(entry: SparseEntry): Promise<fs.promises.FileHandle> {
    if (entry.evicted || this.closed) {
      throw new Error("Sparse cache entry is closed or evicted");
    }
    const pendingEviction = this.pendingEvictions.get(entry.cacheKey);
    if (pendingEviction) {
      await pendingEviction.catch(() => {});
      if (entry.evicted || this.closed) {
        throw new Error("Sparse cache entry is closed or evicted");
      }
    }
    if (entry.handle) return entry.handle;
    if (entry.handlePromise) return entry.handlePromise;

    let openPromise!: Promise<fs.promises.FileHandle>;
    openPromise = (async () => {
      const exists = fs.existsSync(entry.partPath);
      const fh = await fs.promises.open(entry.partPath, exists ? "r+" : "w+");
      try {
        const stat = await fh.stat();
        if (process.platform === "win32") {
          // On Windows NTFS, mark file as sparse and NEVER upfront-truncate to multi-GB fileSize
          // (avoids physical full-file zero-fill bypassing maxBytes quota on NTFS/exFAT/FAT32).
          const sparseOk = await tryEnableWindowsSparse(entry.partPath);
          entry.isSparse = sparseOk;
          if (!sparseOk) {
            entry.nonSparseHighWaterBytes = Math.max(entry.nonSparseHighWaterBytes, stat.size);
          }
        } else if (stat.size !== entry.fileSize) {
          await fh.truncate(entry.fileSize);
        }
      } catch (err) {
        await fh.close().catch(() => {});
        throw err;
      }
      if (entry.evicted || this.closed || entry.handlePromise !== openPromise) {
        await fh.close().catch(() => {});
        throw new Error("Sparse cache entry closed while opening file handle");
      }
      entry.handle = fh;
      return fh;
    })();

    entry.handlePromise = openPromise;
    try {
      return await openPromise;
    } catch (err) {
      if (entry.handlePromise === openPromise) {
        entry.handlePromise = null;
      }
      throw err;
    }
  }

  private async closeEntryHandle(entry: SparseEntry): Promise<void> {
    const pending = entry.handlePromise;
    entry.handlePromise = null;
    if (pending) {
      try {
        const fh = await pending;
        if (entry.handle === fh) {
          entry.handle = null;
        }
        await fh.close().catch(() => {});
      } catch {
        // open failed or already closed
      }
    }
    if (entry.handle) {
      const fh = entry.handle;
      entry.handle = null;
      await fh.close().catch(() => {});
    }
  }

  private blockLength(entry: SparseEntry, blockIndex: number): number {
    const offset = blockIndex * SPARSE_BLOCK_SIZE;
    const remaining = entry.fileSize - offset;
    return Math.max(0, Math.min(SPARSE_BLOCK_SIZE, remaining));
  }

  private putHotRam(cacheKey: string, blockIndex: number, buf: Buffer): void {
    const key = `${cacheKey}:${blockIndex}`;
    if (this.hotRam.has(key)) {
      this.hotRam.delete(key);
    }
    this.hotRam.set(key, buf);
    while (this.hotRam.size > this.hotRamBlocks) {
      const oldest = this.hotRam.keys().next().value;
      if (oldest === undefined) break;
      this.hotRam.delete(oldest);
    }
  }

  private getHotRam(cacheKey: string, blockIndex: number): Buffer | undefined {
    const key = `${cacheKey}:${blockIndex}`;
    const found = this.hotRam.get(key);
    if (found) {
      this.hotRam.delete(key);
      this.hotRam.set(key, found);
    }
    return found;
  }

  private scheduleMetaPersist(entry: SparseEntry): void {
    entry.metaDirty = true;
    if (entry.metaSaveTimer || this.closed || entry.evicted) return;
    entry.metaSaveTimer = setTimeout(() => {
      entry.metaSaveTimer = null;
      this.flushMetaSync(entry);
    }, 1200);
    entry.metaSaveTimer.unref?.();
  }

  private flushMetaSync(entry: SparseEntry): void {
    if (!entry.metaDirty || entry.evicted || this.pendingEvictions.has(entry.cacheKey)) return;
    entry.metaDirty = false;
    const payload: PersistedSparseMeta = {
      cacheKey: entry.cacheKey,
      fileSize: entry.fileSize,
      mimeType: entry.mimeType,
      fileName: entry.fileName,
      totalBlocks: entry.totalBlocks,
      downloadedBlocks: entry.downloadedBlocks,
      lastAccessedAt: entry.lastAccessedAt,
      bitsetBase64: Buffer.from(entry.bitset).toString("base64"),
    };
    try {
      writeFileAtomicSync(entry.metaPath, JSON.stringify(payload));
    } catch {
      // Ignore transient disk write failure
    }
  }

  private async maybeEvictIfOverQuota(protectKey: string): Promise<void> {
    if (this.usedBytes <= this.maxBytes) return;
    if (this.evictionInFlight) {
      this.evictionRecheckProtectKey = protectKey;
      return this.evictionInFlight;
    }

    const run = (async () => {
      let currentProtectKey: string | null = protectKey;
      while (currentProtectKey !== null && !this.closed) {
        this.evictionRecheckProtectKey = null;
        if (this.usedBytes > this.maxBytes) {
          const candidates = Array.from(this.entries.values())
            .filter(
              (e) =>
                !e.evicted &&
                e.cacheKey !== currentProtectKey &&
                e.activeReaders === 0 &&
                !this.hasForegroundInFlight(e)
            )
            .sort((a, b) => a.lastAccessedAt - b.lastAccessedAt);

          for (const victim of candidates) {
            if (this.closed || this.usedBytes <= this.maxBytes * 0.9) break;
            if (
              victim.evicted ||
              victim.activeReaders > 0 ||
              this.hasForegroundInFlight(victim)
            ) {
              continue;
            }
            await this.evictEntry(victim);
          }
        }
        currentProtectKey =
          this.evictionRecheckProtectKey !== null && this.usedBytes > this.maxBytes
            ? this.evictionRecheckProtectKey
            : null;
      }
    })().finally(() => {
      if (this.evictionInFlight === run) {
        this.evictionInFlight = null;
      }
    });

    this.evictionInFlight = run;
    return run;
  }

  private async evictEntry(entry: SparseEntry): Promise<void> {
    entry.evicted = true;
    if (this.entries.get(entry.cacheKey) === entry) {
      this.entries.delete(entry.cacheKey);
    }
    if (entry.metaSaveTimer) {
      clearTimeout(entry.metaSaveTimer);
      entry.metaSaveTimer = null;
    }
    if (entry.bgFill) {
      entry.bgFill.controller.abort();
    }
    if (this.activeBgFillKey === entry.cacheKey) {
      this.activeBgFillKey = null;
    }
    for (const key of Array.from(this.hotRam.keys())) {
      if (key.startsWith(`${entry.cacheKey}:`)) {
        this.hotRam.delete(key);
      }
    }

    const prevEviction = this.pendingEvictions.get(entry.cacheKey);
    const runEviction = async () => {
      if (prevEviction) {
        await prevEviction.catch(() => {});
      }

      if (entry.bgFill) {
        entry.bgFill.controller.abort();
        await entry.bgFill.promise.catch(() => {});
      }

      // Abort and await all active and settling in-flight block fetches and pending disk writes
      // before closing the handle / removing files.
      const flights = new Set<InFlightBlock>([
        ...entry.inFlight.values(),
        ...entry.settlingFlights,
      ]);
      for (const flight of flights) {
        flight.controller.abort();
      }
      if (flights.size > 0) {
        await Promise.allSettled(Array.from(flights).map((f) => f.promise));
      }
      if (entry.pendingDiskWrites.size > 0) {
        await Promise.allSettled(Array.from(entry.pendingDiskWrites));
      }

      await this.closeEntryHandle(entry);

      const replacement = this.entries.get(entry.cacheKey);
      if (
        !replacement ||
        (!replacement.handle &&
          !replacement.handlePromise &&
          replacement.downloadedBlocks === 0)
      ) {
        try {
          fs.rmSync(entry.partPath, { force: true });
        } catch {
          // ignore
        }
        try {
          fs.rmSync(entry.metaPath, { force: true });
        } catch {
          // ignore
        }
      }
    };

    const evictionPromise = runEviction().finally(() => {
      if (this.pendingEvictions.get(entry.cacheKey) === evictionPromise) {
        this.pendingEvictions.delete(entry.cacheKey);
      }
    });
    this.pendingEvictions.set(entry.cacheKey, evictionPromise);
    await evictionPromise;
  }

  async ensureBlock(
    desc: SparseFileDescriptor,
    blockIndex: number,
    callerSignal?: AbortSignal
  ): Promise<Buffer> {
    return this.ensureBlockInternal(desc, blockIndex, callerSignal, {
      deferPersist: false,
      priority: "foreground",
    });
  }

  private async ensureBlockInternal(
    desc: SparseFileDescriptor,
    blockIndex: number,
    callerSignal?: AbortSignal,
    opts?: {
      deferPersist?: boolean;
      onTransientRetry?: () => void;
      priority?: "foreground" | "background";
      skipHotRam?: boolean;
    }
  ): Promise<Buffer> {
    if (this.closed) {
      throw new Error("SparseVideoCache is closed");
    }
    if (callerSignal?.aborted) {
      throw new DOMException("Aborted", "AbortError");
    }
    const pendingEviction = this.pendingEvictions.get(desc.cacheKey);
    if (pendingEviction) {
      await pendingEviction.catch(() => {});
      if (this.closed) {
        throw new Error("SparseVideoCache is closed");
      }
      if (callerSignal?.aborted) {
        throw new DOMException("Aborted", "AbortError");
      }
    }
    const entry = this.getOrCreateEntry(desc);
    const isBackground = opts?.priority === "background";
    const skipHotRam = Boolean(opts?.skipHotRam);
    if (!isBackground) {
      entry.lastAccessedAt = Date.now();
    }
    if (blockIndex < 0 || blockIndex >= entry.totalBlocks) {
      throw new RangeError(`Invalid block index ${blockIndex}/${entry.totalBlocks}`);
    }

    const expectedLen = this.blockLength(entry, blockIndex);
    const deferPersist = Boolean(opts?.deferPersist);

    const ramHit = isBackground
      ? this.hotRam.get(`${entry.cacheKey}:${blockIndex}`)
      : this.getHotRam(entry.cacheKey, blockIndex);
    if (ramHit && ramHit.length === expectedLen) {
      if (!deferPersist && !hasBit(entry.bitset, blockIndex) && entry.pendingDiskWrites.size > 0) {
        await Promise.allSettled(Array.from(entry.pendingDiskWrites));
      } else {
        return ramHit;
      }
      if (hasBit(entry.bitset, blockIndex)) {
        return ramHit;
      }
    }

    if (hasBit(entry.bitset, blockIndex)) {
      if (isBackground && skipHotRam) {
        return Buffer.alloc(0);
      }
      const fh = await this.ensureHandle(entry);
      const buf = Buffer.allocUnsafe(expectedLen);
      const offset = blockIndex * SPARSE_BLOCK_SIZE;
      let totalRead = 0;
      while (totalRead < expectedLen) {
        const { bytesRead } = await fh.read(buf, totalRead, expectedLen - totalRead, offset + totalRead);
        if (bytesRead <= 0) break;
        totalRead += bytesRead;
      }
      if (totalRead === expectedLen) {
        if (!skipHotRam) {
          this.putHotRam(entry.cacheKey, blockIndex, buf);
        }
        return buf;
      }
    }

    let flight = entry.inFlight.get(blockIndex);
    if (flight && (flight.preempted || flight.controller.signal.aborted)) {
      entry.inFlight.delete(blockIndex);
      flight = undefined;
    }
    if (!flight) {
      if (isBackground && (this.foregroundFetchesInFlight > 0 || this.foregroundIdleTimer !== null)) {
        throw new BackgroundPreemptedError();
      }
      const controller = new AbortController();
      const offset = blockIndex * SPARSE_BLOCK_SIZE;
      // MTProto upload.getFile requires limit to divide 1MB (e.g. 512KB); the server naturally truncates EOF block.
      const requestLimit = SPARSE_BLOCK_SIZE;
      const flightObj: InFlightBlock = {
        promise: null as unknown as Promise<Buffer>,
        persistPromise: null,
        controller,
        waiters: 0,
        foregroundWaiters: 0,
        isBackgroundOnly: isBackground,
        preempted: false,
        keepInHotRam: !skipHotRam,
      };

      const promise = (async () => {
        let rawBuf!: Buffer;
        for (let attempt = 0; attempt <= MAX_TRANSIENT_BLOCK_RETRIES; attempt++) {
          try {
            const raw = await desc.fetcher(blockIndex, offset, requestLimit, controller.signal);
            rawBuf = Buffer.isBuffer(raw)
              ? raw
              : Buffer.from(raw.buffer, raw.byteOffset, raw.byteLength);
            break;
          } catch (err: unknown) {
            if (flightObj.preempted || controller.signal.aborted || entry.evicted || this.closed) {
              throw err;
            }
            if (
              attempt < MAX_TRANSIENT_BLOCK_RETRIES &&
              isTransientTransportError(err)
            ) {
              opts?.onTransientRetry?.();
              const baseDelay = TRANSIENT_RETRY_BASE_MS[attempt] ?? 120;
              const jitterFactor = 0.85 + Math.random() * 0.3;
              await sleepAbortable(Math.round(baseDelay * jitterFactor), controller.signal);
              continue;
            }
            throw err;
          }
        }

        if (rawBuf.length < expectedLen) {
          throw new Error(
            `Short read for block ${blockIndex}: got ${rawBuf.length} bytes, expected ${expectedLen}`
          );
        }
        const buf =
          rawBuf.length === expectedLen ? rawBuf : Buffer.from(rawBuf.subarray(0, expectedLen));

        if (!entry.evicted && !this.closed && flightObj.keepInHotRam) {
          this.putHotRam(entry.cacheKey, blockIndex, buf);
        }

        const persistToDisk = async () => {
          if (entry.evicted || this.closed) return;
          const fh = await this.ensureHandle(entry);
          let totalWritten = 0;
          while (totalWritten < buf.length) {
            if (entry.evicted || this.closed) {
              return;
            }
            const writeRes = await fh.write(
              buf,
              totalWritten,
              buf.length - totalWritten,
              offset + totalWritten
            );
            if (!writeRes || writeRes.bytesWritten <= 0) {
              throw new Error(
                `Short write for block ${blockIndex}: wrote ${totalWritten}/${buf.length} bytes`
              );
            }
            totalWritten += writeRes.bytesWritten;
          }

          if (!entry.evicted && !this.closed) {
            if (!entry.isSparse) {
              entry.nonSparseHighWaterBytes = Math.max(
                entry.nonSparseHighWaterBytes,
                offset + buf.length
              );
            }
            if (setBit(entry.bitset, blockIndex)) {
              entry.downloadedBlocks++;
              this.scheduleMetaPersist(entry);
            }
            if (flightObj.keepInHotRam) {
              this.putHotRam(entry.cacheKey, blockIndex, buf);
            }
            void this.maybeEvictIfOverQuota(entry.cacheKey);
          }
        };

        if (deferPersist) {
          const persistPromise = persistToDisk().catch(() => {
            // Disk write failed: keep bitset unset so future disk reads re-fetch safely
          });
          flightObj.persistPromise = persistPromise;
          entry.pendingDiskWrites.add(persistPromise);
          void persistPromise.finally(() => {
            entry.pendingDiskWrites.delete(persistPromise);
          });
        } else {
          await persistToDisk();
        }
        return buf;
      })();

      flightObj.promise = promise;
      flight = flightObj;
      entry.inFlight.set(blockIndex, flight);
      entry.settlingFlights.add(flightObj);
      promise
        .finally(() => {
          entry.settlingFlights.delete(flightObj);
          if (entry.inFlight.get(blockIndex) === flight) {
            entry.inFlight.delete(blockIndex);
          }
        })
        .catch(() => {
          // Handled by awaiting callers
        });
    }

    flight.waiters++;
    if (!isBackground) {
      // Upgrade flight BEFORE incrementing foreground demand so preemption never aborts this flight
      flight.isBackgroundOnly = false;
      flight.keepInHotRam = true;
      flight.foregroundWaiters += 1;
      this.incrementForegroundDemand();
    }

    let released = false;
    const releaseWaiter = () => {
      if (released) return;
      released = true;
      flight!.waiters = Math.max(0, flight!.waiters - 1);
      if (!isBackground) {
        flight!.foregroundWaiters = Math.max(0, flight!.foregroundWaiters - 1);
        if (flight!.foregroundWaiters === 0) {
          flight!.isBackgroundOnly = true;
        }
        this.decrementForegroundDemand();
      }
    };

    let buf: Buffer;
    if (!callerSignal) {
      try {
        buf = await flight.promise;
      } catch (err) {
        if (isBackground && flight.preempted) {
          throw new BackgroundPreemptedError();
        }
        throw err;
      } finally {
        releaseWaiter();
      }
    } else {
      buf = await new Promise<Buffer>((resolve, reject) => {
        let settled = false;
        const onAbort = () => {
          if (settled) return;
          settled = true;
          releaseWaiter();
          if (flight!.waiters === 0) {
            if (entry.inFlight.get(blockIndex) === flight) {
              entry.inFlight.delete(blockIndex);
            }
            flight!.controller.abort();
          }
          reject(new DOMException("Aborted", "AbortError"));
        };
        callerSignal.addEventListener("abort", onAbort, { once: true });
        flight!.promise.then(
          (resolvedBuf) => {
            if (settled) return;
            settled = true;
            callerSignal.removeEventListener("abort", onAbort);
            releaseWaiter();
            resolve(resolvedBuf);
          },
          (err) => {
            if (settled) return;
            settled = true;
            callerSignal.removeEventListener("abort", onAbort);
            releaseWaiter();
            if (isBackground && flight!.preempted && !callerSignal.aborted) {
              reject(new BackgroundPreemptedError());
              return;
            }
            reject(err);
          }
        );
      });
    }

    if (!deferPersist && flight.persistPromise) {
      await flight.persistPromise;
    }
    return buf;
  }

  /**
   * Dual-end prewarm: fetches first 4 MB (blocks 0..7) AND last 2 MB (blocks N-4..N-1)
   * concurrently so both faststart MP4s and EOF-moov 2GB+ document MP4s start in < 0.2s.
   */
  async prewarmHeadAndTail(desc: SparseFileDescriptor): Promise<void> {
    if (this.closed) return;
    const pendingEviction = this.pendingEvictions.get(desc.cacheKey);
    if (pendingEviction) {
      await pendingEviction.catch(() => {});
      if (this.closed) return;
    }
    const entry = this.getOrCreateEntry(desc);
    const targets = new Set<number>();
    for (let i = 0; i < Math.min(HEAD_PREWARM_BLOCKS, entry.totalBlocks); i++) {
      if (!hasBit(entry.bitset, i)) targets.add(i);
    }
    const tailStart = Math.max(0, entry.totalBlocks - TAIL_PREWARM_BLOCKS);
    for (let i = tailStart; i < entry.totalBlocks; i++) {
      if (!hasBit(entry.bitset, i)) targets.add(i);
    }
    if (targets.size === 0) return;

    await Promise.allSettled(
      Array.from(targets).map((idx) => this.ensureBlock(desc, idx))
    );
  }

  /**
   * Stops background full-file filling for a specific cacheKey (or all entries if omitted).
   */
  stopBackgroundFill(cacheKey?: string): void {
    if (cacheKey !== undefined) {
      const entry = this.entries.get(cacheKey);
      if (entry?.bgFill) {
        entry.bgFill.controller.abort();
      }
      if (this.activeBgFillKey === cacheKey) {
        this.activeBgFillKey = null;
      }
      return;
    }
    for (const entry of this.entries.values()) {
      if (entry.bgFill) {
        entry.bgFill.controller.abort();
      }
    }
    this.activeBgFillKey = null;
  }

  /**
   * Bounded, preemptible background eager full-file filler (Space-for-Time).
   * Fills missing blocks into the SSD sparse `.part` file using a small idle worker pool
   * (`backgroundFillWorkers`, default 3) and immediately pauses/yields whenever any active
   * foreground playhead/seek fetch is in flight anywhere in the cache.
   */
  startBackgroundFill(
    desc: SparseFileDescriptor,
    maxBytesOrOpts?: number | BackgroundFillOptions
  ): boolean {
    if (this.closed) return false;
    const requestedMax =
      typeof maxBytesOrOpts === "number" ? maxBytesOrOpts : maxBytesOrOpts?.maxBytes;
    const startBlockRaw =
      typeof maxBytesOrOpts === "object" && maxBytesOrOpts !== null
        ? maxBytesOrOpts.startBlock
        : undefined;
    const configuredMax =
      typeof requestedMax === "number" && Number.isFinite(requestedMax) && requestedMax > 0
        ? requestedMax
        : this.backgroundFillMaxFileBytes;
    const effectiveMaxBytes = Math.min(configuredMax, this.maxBytes);
    if (!Number.isSafeInteger(desc.fileSize) || desc.fileSize <= 0 || desc.fileSize > effectiveMaxBytes) {
      return false;
    }
    if (this.pendingEvictions.has(desc.cacheKey)) {
      return false;
    }

    const entry = this.getOrCreateEntry(desc);
    if (entry.evicted || entry.downloadedBlocks >= entry.totalBlocks) {
      return false;
    }
    if (entry.bgFill) {
      return true;
    }

    // Latest active video wins the background fill slot so idle bandwidth stays focused and bounded
    if (this.activeBgFillKey && this.activeBgFillKey !== entry.cacheKey) {
      this.stopBackgroundFill(this.activeBgFillKey);
    }

    const startBlock =
      typeof startBlockRaw === "number" && Number.isInteger(startBlockRaw)
        ? Math.max(0, Math.min(entry.totalBlocks - 1, startBlockRaw))
        : 0;

    const bgController = new AbortController();
    const signal = bgController.signal;

    // Build ordered scan list starting from startBlock -> EOF, wrapping around 0 -> startBlock - 1
    const orderedBlocks: number[] = [];
    for (let b = startBlock; b < entry.totalBlocks; b++) {
      if (!hasBit(entry.bitset, b)) orderedBlocks.push(b);
    }
    for (let b = 0; b < startBlock; b++) {
      if (!hasBit(entry.bitset, b)) orderedBlocks.push(b);
    }

    if (orderedBlocks.length === 0) {
      return false;
    }

    let cursor = 0;
    const retryQueue: number[] = [];
    let consecutiveTransientFailures = 0;

    const nextBlock = (): number | undefined => {
      while (retryQueue.length > 0) {
        const b = retryQueue.shift()!;
        if (!hasBit(entry.bitset, b)) return b;
      }
      while (cursor < orderedBlocks.length) {
        const b = orderedBlocks[cursor++]!;
        if (!hasBit(entry.bitset, b)) return b;
      }
      return undefined;
    };

    const workerCount = Math.min(this.backgroundFillWorkers, orderedBlocks.length);
    const fillState: BackgroundFillState = {
      controller: bgController,
      promise: null as unknown as Promise<void>,
    };

    const runWorker = async () => {
      while (!signal.aborted && !entry.evicted && !this.closed) {
        if (this.foregroundFetchesInFlight > 0 || this.foregroundIdleTimer !== null) {
          try {
            await this.waitForForegroundIdle(signal);
          } catch {
            break;
          }
          continue;
        }

        const blockIdx = nextBlock();
        if (blockIdx === undefined) {
          break;
        }
        if (hasBit(entry.bitset, blockIdx)) {
          continue;
        }

        const neededBytes = this.blockLength(entry, blockIdx);
        if (this.usedBytes + neededBytes > this.maxBytes) {
          await this.maybeEvictIfOverQuota(entry.cacheKey);
          if (signal.aborted || entry.evicted || this.closed) break;
          if (this.usedBytes + neededBytes > this.maxBytes) {
            bgController.abort();
            break;
          }
        }

        try {
          await this.ensureBlockInternal(desc, blockIdx, signal, {
            priority: "background",
            deferPersist: false,
            skipHotRam: true,
          });
          consecutiveTransientFailures = 0;
        } catch (err: unknown) {
          if (signal.aborted || entry.evicted || this.closed) {
            break;
          }
          if (err instanceof BackgroundPreemptedError) {
            // Yielded cleanly to active foreground playhead/seek: re-queue at front and wait for idle
            retryQueue.unshift(blockIdx);
            try {
              await this.waitForForegroundIdle(signal);
            } catch {
              break;
            }
            continue;
          }
          if (isTransientTransportError(err)) {
            consecutiveTransientFailures += 1;
            if (consecutiveTransientFailures >= MAX_BG_FILL_CONSECUTIVE_TRANSIENT_FAILURES) {
              bgController.abort();
              break;
            }
            retryQueue.unshift(blockIdx);
            try {
              await sleepAbortable(
                Math.min(500, 100 * consecutiveTransientFailures),
                signal
              );
            } catch {
              break;
            }
            continue;
          }
          // Non-transient error (401/403/404, Short read, etc.): stop filling cleanly
          bgController.abort();
          break;
        }
      }
    };

    const promise = Promise.all(Array.from({ length: workerCount }, () => runWorker()))
      .then(() => {
        if (!entry.evicted && !this.closed) {
          this.flushMetaSync(entry);
        }
      })
      .catch(() => {
        // Never allow background fill to emit unhandled rejections
      })
      .finally(() => {
        if (entry.bgFill === fillState) {
          entry.bgFill = null;
        }
        if (this.activeBgFillKey === entry.cacheKey && entry.bgFill === null) {
          this.activeBgFillKey = null;
        }
      });

    fillState.promise = promise;
    entry.bgFill = fillState;
    this.activeBgFillKey = entry.cacheKey;
    return true;
  }

  /**
   * Opens a backpressure-aware Node Readable stream for byte range `[start, end]`.
   * Launches immediately at full `streamWorkers` concurrency (zero seek slow-start) with a
   * large sliding read-ahead window (32 -> 128 blocks), AIMD congestion backoff ONLY on real
   * transient transport errors, deferred disk persistence, 4 MB coalesced disk reads, and
   * preemptive abort on close.
   */
  openRangeStream(
    desc: SparseFileDescriptor,
    start: number,
    end: number,
    externalSignal?: AbortSignal
  ): Readable {
    if (
      !Number.isSafeInteger(start) ||
      !Number.isSafeInteger(end) ||
      start < 0 ||
      start > end
    ) {
      throw new RangeError(`Invalid byte range [${start}, ${end}]`);
    }

    if (externalSignal?.aborted) {
      const abortedStream = new Readable({
        read() {},
      });
      abortedStream.destroy(new DOMException("Aborted", "AbortError"));
      return abortedStream;
    }

    const entry = this.getOrCreateEntry(desc);
    const firstBlock = Math.floor(start / SPARSE_BLOCK_SIZE);
    const lastBlock = Math.floor(end / SPARSE_BLOCK_SIZE);
    const requestedBytes = Math.max(0, end - start + 1);
    const requestedBlocks = Math.max(1, lastBlock - firstBlock + 1);
    const isTinyRange = requestedBytes <= SPARSE_BLOCK_SIZE;

    const streamController = new AbortController();

    entry.activeReaders++;
    this.activeStreamsCount++;
    let cleanedUp = false;

    const activePrefetches = new Set<number>();
    const failedPrefetchBlocks = new Set<number>();
    let consecutiveTransientFailures = 0;
    let prefetchHalted = false;
    let currentReadBlock = firstBlock;
    let consumedBlocks = 0;
    let pumping = false;
    let finished = false;
    let tailPrewarmTriggered = false;
    let backoffTimer: NodeJS.Timeout | null = null;
    let backoffUntilMs = 0;

    // Zero slow-start: non-tiny ranges launch immediately at FULL worker concurrency
    // and large immediate readahead (32 blocks = 16 MB -> ramping quickly to 128 blocks = 64 MB).
    let effectiveReadahead = isTinyRange
      ? Math.min(this.readaheadBlocks, requestedBlocks)
      : Math.min(this.readaheadBlocks, Math.min(requestedBlocks, INITIAL_STREAM_READAHEAD_BLOCKS));
    const targetMaxWorkers = isTinyRange
      ? Math.min(this.streamWorkers, requestedBlocks)
      : this.streamWorkers;
    let effectiveWorkers = targetMaxWorkers;
    let inAimdBackoff = false;

    const onTransientSignal = () => {
      if (isTinyRange) return;
      inAimdBackoff = true;
      effectiveWorkers = Math.max(2, Math.floor(effectiveWorkers / 2));
    };

    const recordSuccessForAimd = (blocks = 1) => {
      consecutiveTransientFailures = 0;
      if (!inAimdBackoff) return;
      effectiveWorkers = Math.min(targetMaxWorkers, effectiveWorkers + blocks);
      if (effectiveWorkers >= targetMaxWorkers) {
        inAimdBackoff = false;
      }
    };

    const updateReadaheadOnConsume = (blocksCount: number) => {
      consumedBlocks += blocksCount;
      if (!isTinyRange) {
        if (consumedBlocks >= 8) {
          effectiveReadahead = Math.min(this.readaheadBlocks, requestedBlocks);
        } else if (consumedBlocks >= 4) {
          effectiveReadahead = Math.min(this.readaheadBlocks, Math.min(requestedBlocks, 64));
        }

        if (!inAimdBackoff) {
          effectiveWorkers = targetMaxWorkers;
        }
      }

      if (
        !tailPrewarmTriggered &&
        !isTinyRange &&
        consumedBlocks >= 1 &&
        start < HEAD_PREWARM_BLOCKS * SPARSE_BLOCK_SIZE &&
        entry.totalBlocks > HEAD_PREWARM_BLOCKS &&
        !hasBit(entry.bitset, entry.totalBlocks - 1)
      ) {
        tailPrewarmTriggered = true;
        void this.prewarmHeadAndTail(desc);
      }
    };

    if (this.autoBackgroundFill && !isTinyRange) {
      this.startBackgroundFill(desc, { startBlock: firstBlock });
    }

    let stream!: Readable;
    const onExternalAbort = () => {
      if (finished) return;
      finished = true;
      cleanup();
      if (stream && !stream.destroyed) {
        stream.destroy(new DOMException("Aborted", "AbortError"));
      }
    };

    const cleanup = () => {
      if (cleanedUp) return;
      cleanedUp = true;
      this.activeStreamAborters.delete(onExternalAbort);
      if (backoffTimer) {
        clearTimeout(backoffTimer);
        backoffTimer = null;
      }
      streamController.abort();
      if (externalSignal) {
        externalSignal.removeEventListener("abort", onExternalAbort);
      }
      entry.activeReaders = Math.max(0, entry.activeReaders - 1);
      this.activeStreamsCount = Math.max(0, this.activeStreamsCount - 1);
      this.flushMetaSync(entry);
    };

    this.activeStreamAborters.add(onExternalAbort);

    const refillSlidingWindow = () => {
      if (
        streamController.signal.aborted ||
        finished ||
        prefetchHalted ||
        entry.evicted ||
        this.closed
      ) {
        return;
      }
      if (Date.now() < backoffUntilMs) {
        return;
      }

      const windowEnd = Math.min(lastBlock, currentReadBlock + effectiveReadahead - 1);
      for (
        let b = currentReadBlock;
        b <= windowEnd && activePrefetches.size < effectiveWorkers;
        b++
      ) {
        if (activePrefetches.has(b) || failedPrefetchBlocks.has(b)) continue;
        if (hasBit(entry.bitset, b) || this.hotRam.has(`${entry.cacheKey}:${b}`)) {
          continue;
        }
        activePrefetches.add(b);
        this.ensureBlockInternal(desc, b, streamController.signal, {
          deferPersist: true,
          onTransientRetry: onTransientSignal,
          priority: "foreground",
        }).then(
          () => {
            activePrefetches.delete(b);
            recordSuccessForAimd(1);
            if (!streamController.signal.aborted && !finished && !prefetchHalted) {
              queueMicrotask(refillSlidingWindow);
            }
          },
          (err: unknown) => {
            activePrefetches.delete(b);
            if (streamController.signal.aborted || finished || entry.evicted || this.closed) {
              return;
            }
            if (isTransientTransportError(err)) {
              consecutiveTransientFailures += 1;
              if (consecutiveTransientFailures >= MAX_CIRCUIT_BREAKER_PREFETCH_FAILURES) {
                failedPrefetchBlocks.add(b);
                prefetchHalted = true;
                return;
              }
              onTransientSignal();
              const delayMs = Math.min(400, 80 * consecutiveTransientFailures);
              backoffUntilMs = Date.now() + delayMs;
              if (!backoffTimer) {
                backoffTimer = setTimeout(() => {
                  backoffTimer = null;
                  if (!streamController.signal.aborted && !finished && !prefetchHalted) {
                    refillSlidingWindow();
                  }
                }, delayMs);
              }
              return;
            }
            // Non-recoverable or non-transient error (e.g. 401/403/404, Short read, FILE_MIGRATE): halt immediately
            failedPrefetchBlocks.add(b);
            prefetchHalted = true;
          }
        );
      }
    };

    stream = new Readable({
      highWaterMark: 4 * 1024 * 1024,
      read() {
        refillSlidingWindow();
        void pump();
      },
      destroy(err, cb) {
        finished = true;
        cleanup();
        cb(err);
      },
    });

    if (externalSignal) {
      externalSignal.addEventListener("abort", onExternalAbort, { once: true });
    }

    const terminateIfInterrupted = () => {
      if (finished) return;
      finished = true;
      const err = this.closed
        ? new Error("SparseVideoCache is closed")
        : entry.evicted
          ? new Error("Sparse cache entry evicted")
          : new DOMException("Aborted", "AbortError");
      cleanup();
      if (!stream.destroyed) {
        stream.destroy(err);
      }
    };

    const pump = async () => {
      if (pumping || finished) return;
      if (streamController.signal.aborted || entry.evicted || this.closed) {
        terminateIfInterrupted();
        return;
      }
      pumping = true;
      let pausedByBackpressure = false;
      try {
        while (
          currentReadBlock <= lastBlock &&
          !finished &&
          !streamController.signal.aborted &&
          !entry.evicted &&
          !this.closed
        ) {
          refillSlidingWindow();
          const blockIdx = currentReadBlock;
          const expectedLen = this.blockLength(entry, blockIdx);
          const ramHit = this.getHotRam(entry.cacheKey, blockIdx);

          if (ramHit && ramHit.length === expectedLen) {
            const blockByteStart = blockIdx * SPARSE_BLOCK_SIZE;
            const sliceStart = blockIdx === firstBlock ? start - blockByteStart : 0;
            const sliceEnd =
              blockIdx === lastBlock
                ? Math.min(ramHit.length, end - blockByteStart + 1)
                : ramHit.length;
            const chunk =
              sliceStart === 0 && sliceEnd === ramHit.length
                ? ramHit
                : ramHit.subarray(sliceStart, sliceEnd);

            currentReadBlock++;
            recordSuccessForAimd(1);
            updateReadaheadOnConsume(1);

            const canContinue = stream.push(chunk);
            if (currentReadBlock > lastBlock) {
              finished = true;
              stream.push(null);
              cleanup();
              break;
            }
            if (!canContinue) {
              pausedByBackpressure = true;
              break;
            }
            refillSlidingWindow();
            continue;
          }

          // Coalesce up to 8 consecutive disk-hit blocks (4 MB) into a single fh.read syscall
          if (hasBit(entry.bitset, blockIdx)) {
            const maxCoalesce = Math.min(
              MAX_COALESCED_DISK_READ_BLOCKS,
              lastBlock - blockIdx + 1
            );
            let coalesceCount = 0;
            let totalCoalesceBytes = 0;
            for (let k = 0; k < maxCoalesce; k++) {
              const b = blockIdx + k;
              if (!hasBit(entry.bitset, b) || this.hotRam.has(`${entry.cacheKey}:${b}`)) {
                break;
              }
              coalesceCount++;
              totalCoalesceBytes += this.blockLength(entry, b);
            }

            if (coalesceCount >= 1 && totalCoalesceBytes > 0) {
              let coalescedOk = false;
              try {
                const fh = await this.ensureHandle(entry);
                if (streamController.signal.aborted || entry.evicted || this.closed) break;
                const coalescedBuf = Buffer.allocUnsafe(totalCoalesceBytes);
                const rangeStartOffset = blockIdx * SPARSE_BLOCK_SIZE;
                let totalRead = 0;
                while (totalRead < totalCoalesceBytes) {
                  if (streamController.signal.aborted || entry.evicted || this.closed) break;
                  const { bytesRead } = await fh.read(
                    coalescedBuf,
                    totalRead,
                    totalCoalesceBytes - totalRead,
                    rangeStartOffset + totalRead
                  );
                  if (bytesRead <= 0) break;
                  totalRead += bytesRead;
                }
                if (streamController.signal.aborted || entry.evicted || this.closed) break;

                if (totalRead === totalCoalesceBytes) {
                  coalescedOk = true;
                  let viewOff = 0;
                  for (let k = 0; k < coalesceCount; k++) {
                    const b = blockIdx + k;
                    const bLen = this.blockLength(entry, b);
                    this.putHotRam(
                      entry.cacheKey,
                      b,
                      Buffer.from(coalescedBuf.subarray(viewOff, viewOff + bLen))
                    );
                    viewOff += bLen;
                  }

                  const sliceStart = blockIdx === firstBlock ? start - rangeStartOffset : 0;
                  const endBlockIdx = blockIdx + coalesceCount - 1;
                  const sliceEnd =
                    endBlockIdx === lastBlock
                      ? Math.min(totalCoalesceBytes, end - rangeStartOffset + 1)
                      : totalCoalesceBytes;
                  const chunk =
                    sliceStart === 0 && sliceEnd === totalCoalesceBytes
                      ? coalescedBuf
                      : coalescedBuf.subarray(sliceStart, sliceEnd);

                  currentReadBlock += coalesceCount;
                  recordSuccessForAimd(coalesceCount);
                  updateReadaheadOnConsume(coalesceCount);

                  const canContinue = stream.push(chunk);
                  if (currentReadBlock > lastBlock) {
                    finished = true;
                    stream.push(null);
                    cleanup();
                    break;
                  }
                  if (!canContinue) {
                    pausedByBackpressure = true;
                    break;
                  }
                  refillSlidingWindow();
                }
              } catch {
                if (streamController.signal.aborted || entry.evicted || this.closed) break;
              }
              if (coalescedOk) {
                continue;
              }
            }
          }

          const blockBuf = await this.ensureBlockInternal(desc, blockIdx, streamController.signal, {
            deferPersist: true,
            onTransientRetry: onTransientSignal,
            priority: "foreground",
          });
          if (streamController.signal.aborted || entry.evicted || this.closed) break;

          const blockByteStart = blockIdx * SPARSE_BLOCK_SIZE;
          const sliceStart = blockIdx === firstBlock ? start - blockByteStart : 0;
          const sliceEnd =
            blockIdx === lastBlock
              ? Math.min(blockBuf.length, end - blockByteStart + 1)
              : blockBuf.length;

          const chunk =
            sliceStart === 0 && sliceEnd === blockBuf.length
              ? blockBuf
              : blockBuf.subarray(sliceStart, sliceEnd);

          currentReadBlock++;
          recordSuccessForAimd(1);
          updateReadaheadOnConsume(1);

          const canContinue = stream.push(chunk);
          if (currentReadBlock > lastBlock) {
            finished = true;
            stream.push(null);
            cleanup();
            break;
          }
          if (!canContinue) {
            pausedByBackpressure = true;
            break;
          }
          refillSlidingWindow();
        }

        if (!finished && !pausedByBackpressure && currentReadBlock <= lastBlock) {
          terminateIfInterrupted();
        }
      } catch (err) {
        if (!finished) {
          finished = true;
          cleanup();
          if (!stream.destroyed) {
            stream.destroy(err instanceof Error ? err : new Error(String(err)));
          }
        }
      } finally {
        pumping = false;
      }
    };

    stream.on("close", cleanup);
    return stream;
  }

  abortAllActiveStreams(): void {
    this.stopBackgroundFill();
    for (const abortFn of Array.from(this.activeStreamAborters)) {
      try {
        abortFn();
      } catch {
        // ignore
      }
    }
  }

  async clearAll(): Promise<number> {
    this.stopBackgroundFill();
    let clearedBytes = 0;
    const all = Array.from(this.entries.values());
    for (const entry of all) {
      if (entry.activeReaders === 0) {
        const entryBytes = Math.min(
          entry.fileSize,
          entry.downloadedBlocks * SPARSE_BLOCK_SIZE
        );
        clearedBytes += entryBytes;
        await this.evictEntry(entry);
      }
    }
    if (this.entries.size === 0) {
      this.hotRam.clear();
    }
    return clearedBytes;
  }

  async close(): Promise<void> {
    this.closed = true;
    this.stopBackgroundFill();
    if (this.foregroundIdleTimer) {
      clearTimeout(this.foregroundIdleTimer);
      this.foregroundIdleTimer = null;
    }
    this.notifyForegroundIdle();
    const all = Array.from(this.entries.values());
    for (const entry of all) {
      if (entry.metaSaveTimer) {
        clearTimeout(entry.metaSaveTimer);
        entry.metaSaveTimer = null;
      }
      if (entry.bgFill) {
        entry.bgFill.controller.abort();
        await entry.bgFill.promise.catch(() => {});
      }
      const flights = new Set<InFlightBlock>([
        ...entry.inFlight.values(),
        ...entry.settlingFlights,
      ]);
      for (const flight of flights) {
        flight.controller.abort();
      }
      if (flights.size > 0) {
        await Promise.allSettled(Array.from(flights).map((f) => f.promise));
      }
      if (entry.pendingDiskWrites.size > 0) {
        await Promise.allSettled(Array.from(entry.pendingDiskWrites));
      }
      this.flushMetaSync(entry);
      await this.closeEntryHandle(entry);
    }
    if (this.pendingEvictions.size > 0) {
      await Promise.allSettled(Array.from(this.pendingEvictions.values()));
    }
  }
}
