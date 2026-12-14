import crypto from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import { Readable } from "node:stream";

export const SPARSE_BLOCK_SIZE = 512 * 1024; // 512 KB (divides 1 MB, 4096-aligned for MTProto)
const DEFAULT_READAHEAD_BLOCKS = 64; // 64 * 512 KB = 32 MB sliding window ahead of playhead
const DEFAULT_STREAM_WORKERS = 8; // 8 concurrent block workers per active stream
const DEFAULT_HOT_RAM_BLOCKS = 96; // 96 * 512 KB = 48 MB hot in-memory ring cache
const HEAD_PREWARM_BLOCKS = 4; // First 2 MB (ftyp + faststart moov + initial keyframes)
const TAIL_PREWARM_BLOCKS = 3; // Last 1.5 MB (EOF moov atom for unoptimized/document MP4s)
const MAX_CONSECUTIVE_PREFETCH_FAILURES = 3;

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
  controller: AbortController;
  waiters: number;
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
  activeReaders: number;
  metaDirty: boolean;
  metaSaveTimer: NodeJS.Timeout | null;
  evicted: boolean;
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

export interface SparseVideoCacheOptions {
  cacheDir: string;
  maxBytes?: number;
  readaheadBlocks?: number;
  streamWorkers?: number;
  hotRamBlocks?: number;
}

export class SparseVideoCache {
  private readonly videosDir: string;
  private readonly maxBytes: number;
  private readonly readaheadBlocks: number;
  private readonly streamWorkers: number;
  private readonly hotRamBlocks: number;

  private readonly entries = new Map<string, SparseEntry>();
  private readonly hotRam = new Map<string, Buffer>();
  private activeStreamsCount = 0;
  private closed = false;

  constructor(options: SparseVideoCacheOptions) {
    this.videosDir = path.join(options.cacheDir, "videos");
    fs.mkdirSync(this.videosDir, { recursive: true });
    this.maxBytes = options.maxBytes ?? 40 * 1024 * 1024 * 1024;
    this.readaheadBlocks = options.readaheadBlocks ?? DEFAULT_READAHEAD_BLOCKS;
    this.streamWorkers = options.streamWorkers ?? DEFAULT_STREAM_WORKERS;
    this.hotRamBlocks = options.hotRamBlocks ?? DEFAULT_HOT_RAM_BLOCKS;
    this.hydrateFromDisk();
  }

  get activeStreams(): number {
    return this.activeStreamsCount;
  }

  get quotaBytes(): number {
    return this.maxBytes;
  }

  get usedBytes(): number {
    let total = 0;
    for (const entry of this.entries.values()) {
      if (entry.evicted) continue;
      const approx = entry.downloadedBlocks * SPARSE_BLOCK_SIZE;
      total += Math.min(entry.fileSize, approx);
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
                activeReaders: 0,
                metaDirty: false,
                metaSaveTimer: null,
                evicted: false,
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
    if (existing && !existing.evicted && existing.fileSize === desc.fileSize) {
      existing.lastAccessedAt = Date.now();
      return existing;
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
      activeReaders: 0,
      metaDirty: true,
      metaSaveTimer: null,
      evicted: false,
    };
    this.entries.set(desc.cacheKey, entry);
    return entry;
  }

  private async ensureHandle(entry: SparseEntry): Promise<fs.promises.FileHandle> {
    if (entry.evicted || this.closed) {
      throw new Error("Sparse cache entry is closed or evicted");
    }
    if (entry.handle) return entry.handle;
    if (entry.handlePromise) return entry.handlePromise;

    let openPromise!: Promise<fs.promises.FileHandle>;
    openPromise = (async () => {
      const exists = fs.existsSync(entry.partPath);
      const fh = await fs.promises.open(entry.partPath, exists ? "r+" : "w+");
      try {
        const stat = await fh.stat();
        if (stat.size !== entry.fileSize) {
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
    if (!entry.metaDirty || entry.evicted) return;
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
    const candidates = Array.from(this.entries.values())
      .filter(
        (e) =>
          !e.evicted &&
          e.cacheKey !== protectKey &&
          e.activeReaders === 0 &&
          e.inFlight.size === 0
      )
      .sort((a, b) => a.lastAccessedAt - b.lastAccessedAt);

    for (const victim of candidates) {
      if (this.usedBytes <= this.maxBytes * 0.9) break;
      await this.evictEntry(victim);
    }
  }

  private async evictEntry(entry: SparseEntry): Promise<void> {
    entry.evicted = true;
    this.entries.delete(entry.cacheKey);
    if (entry.metaSaveTimer) {
      clearTimeout(entry.metaSaveTimer);
      entry.metaSaveTimer = null;
    }
    for (const key of Array.from(this.hotRam.keys())) {
      if (key.startsWith(`${entry.cacheKey}:`)) {
        this.hotRam.delete(key);
      }
    }

    // Abort and await all in-flight block fetches before closing the handle / removing files
    const flights = Array.from(entry.inFlight.values());
    for (const flight of flights) {
      flight.controller.abort();
    }
    if (flights.length > 0) {
      await Promise.allSettled(flights.map((f) => f.promise));
    }

    await this.closeEntryHandle(entry);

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

  async ensureBlock(
    desc: SparseFileDescriptor,
    blockIndex: number,
    callerSignal?: AbortSignal
  ): Promise<Buffer> {
    if (this.closed) {
      throw new Error("SparseVideoCache is closed");
    }
    const entry = this.getOrCreateEntry(desc);
    entry.lastAccessedAt = Date.now();
    if (blockIndex < 0 || blockIndex >= entry.totalBlocks) {
      throw new RangeError(`Invalid block index ${blockIndex}/${entry.totalBlocks}`);
    }
    if (callerSignal?.aborted) {
      throw new DOMException("Aborted", "AbortError");
    }

    const expectedLen = this.blockLength(entry, blockIndex);

    const ramHit = this.getHotRam(entry.cacheKey, blockIndex);
    if (ramHit && ramHit.length === expectedLen) {
      return ramHit;
    }

    if (hasBit(entry.bitset, blockIndex)) {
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
        this.putHotRam(entry.cacheKey, blockIndex, buf);
        return buf;
      }
    }

    let flight = entry.inFlight.get(blockIndex);
    if (!flight) {
      const controller = new AbortController();
      const offset = blockIndex * SPARSE_BLOCK_SIZE;
      // MTProto upload.getFile requires limit to divide 1MB (e.g. 512KB); the server naturally truncates EOF block.
      const requestLimit = SPARSE_BLOCK_SIZE;
      const promise = (async () => {
        const raw = await desc.fetcher(blockIndex, offset, requestLimit, controller.signal);
        const rawBuf = Buffer.isBuffer(raw)
          ? raw
          : Buffer.from(raw.buffer, raw.byteOffset, raw.byteLength);

        if (rawBuf.length < expectedLen) {
          throw new Error(
            `Short read for block ${blockIndex}: got ${rawBuf.length} bytes, expected ${expectedLen}`
          );
        }
        const buf = rawBuf.length === expectedLen ? rawBuf : rawBuf.subarray(0, expectedLen);

        if (!entry.evicted && !this.closed) {
          const fh = await this.ensureHandle(entry);
          let totalWritten = 0;
          while (totalWritten < buf.length) {
            if (entry.evicted || this.closed) {
              return buf;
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
            if (setBit(entry.bitset, blockIndex)) {
              entry.downloadedBlocks++;
              this.scheduleMetaPersist(entry);
            }
            this.putHotRam(entry.cacheKey, blockIndex, buf);
            void this.maybeEvictIfOverQuota(entry.cacheKey);
          }
        }
        return buf;
      })();

      flight = { promise, controller, waiters: 0 };
      entry.inFlight.set(blockIndex, flight);
      promise
        .finally(() => {
          if (entry.inFlight.get(blockIndex) === flight) {
            entry.inFlight.delete(blockIndex);
          }
        })
        .catch(() => {
          // Handled by awaiting callers
        });
    }

    flight.waiters++;
    if (!callerSignal) {
      try {
        return await flight.promise;
      } finally {
        flight.waiters = Math.max(0, flight.waiters - 1);
      }
    }

    return await new Promise<Buffer>((resolve, reject) => {
      let settled = false;
      const onAbort = () => {
        if (settled) return;
        settled = true;
        flight!.waiters = Math.max(0, flight!.waiters - 1);
        if (flight!.waiters === 0) {
          flight!.controller.abort();
        }
        reject(new DOMException("Aborted", "AbortError"));
      };
      callerSignal.addEventListener("abort", onAbort, { once: true });
      flight!.promise.then(
        (buf) => {
          if (settled) return;
          settled = true;
          callerSignal.removeEventListener("abort", onAbort);
          flight!.waiters = Math.max(0, flight!.waiters - 1);
          resolve(buf);
        },
        (err) => {
          if (settled) return;
          settled = true;
          callerSignal.removeEventListener("abort", onAbort);
          flight!.waiters = Math.max(0, flight!.waiters - 1);
          reject(err);
        }
      );
    });
  }

  /**
   * Dual-end prewarm: fetches first 2 MB (blocks 0..3) AND last 1.5 MB (blocks N-3..N-1)
   * concurrently so both faststart MP4s and EOF-moov 2GB+ document MP4s start in < 0.4s.
   */
  async prewarmHeadAndTail(desc: SparseFileDescriptor): Promise<void> {
    if (this.closed) return;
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
   * Opens a backpressure-aware Node Readable stream for byte range `[start, end]`
   * backed by an 8-worker +32MB sliding read-ahead window and preemptive abort on close.
   */
  openRangeStream(
    desc: SparseFileDescriptor,
    start: number,
    end: number,
    externalSignal?: AbortSignal
  ): Readable {
    const entry = this.getOrCreateEntry(desc);
    const firstBlock = Math.floor(start / SPARSE_BLOCK_SIZE);
    const lastBlock = Math.floor(end / SPARSE_BLOCK_SIZE);

    // If probing the start of a fresh file (e.g. AVPlayer bytes=0-1 or initial stream),
    // fire head+tail moov dual-prefetch asynchronously in parallel!
    if (
      start < HEAD_PREWARM_BLOCKS * SPARSE_BLOCK_SIZE &&
      entry.totalBlocks > HEAD_PREWARM_BLOCKS &&
      !hasBit(entry.bitset, entry.totalBlocks - 1)
    ) {
      void this.prewarmHeadAndTail(desc);
    }

    const streamController = new AbortController();
    const onExternalAbort = () => streamController.abort();
    if (externalSignal) {
      if (externalSignal.aborted) {
        streamController.abort();
      } else {
        externalSignal.addEventListener("abort", onExternalAbort, { once: true });
      }
    }

    entry.activeReaders++;
    this.activeStreamsCount++;
    let cleanedUp = false;

    const activePrefetches = new Set<number>();
    const failedPrefetchBlocks = new Set<number>();
    let consecutivePrefetchFailures = 0;
    let prefetchHalted = false;
    let currentReadBlock = firstBlock;
    let pumping = false;
    let finished = false;

    const cleanup = () => {
      if (cleanedUp) return;
      cleanedUp = true;
      streamController.abort();
      if (externalSignal) {
        externalSignal.removeEventListener("abort", onExternalAbort);
      }
      entry.activeReaders = Math.max(0, entry.activeReaders - 1);
      this.activeStreamsCount = Math.max(0, this.activeStreamsCount - 1);
      this.flushMetaSync(entry);
    };

    const refillSlidingWindow = () => {
      if (streamController.signal.aborted || finished || prefetchHalted || entry.evicted || this.closed) {
        return;
      }
      const windowEnd = Math.min(lastBlock, currentReadBlock + this.readaheadBlocks - 1);
      for (
        let b = currentReadBlock;
        b <= windowEnd && activePrefetches.size < this.streamWorkers;
        b++
      ) {
        if (activePrefetches.has(b) || failedPrefetchBlocks.has(b)) continue;
        if (hasBit(entry.bitset, b) || this.hotRam.has(`${entry.cacheKey}:${b}`)) {
          continue;
        }
        activePrefetches.add(b);
        this.ensureBlock(desc, b, streamController.signal).then(
          () => {
            activePrefetches.delete(b);
            consecutivePrefetchFailures = 0;
            if (!streamController.signal.aborted && !finished && !prefetchHalted) {
              queueMicrotask(refillSlidingWindow);
            }
          },
          (err: unknown) => {
            activePrefetches.delete(b);
            failedPrefetchBlocks.add(b);
            consecutivePrefetchFailures += 1;
            const statusCode = (err as { statusCode?: number } | null)?.statusCode;
            if (
              statusCode === 401 ||
              statusCode === 403 ||
              statusCode === 404 ||
              consecutivePrefetchFailures >= MAX_CONSECUTIVE_PREFETCH_FAILURES
            ) {
              prefetchHalted = true;
            }
            // Do NOT recursively re-prefetch failed blocks; pump() handles currentReadBlock explicitly.
          }
        );
      }
    };

    const stream = new Readable({
      highWaterMark: 2 * 1024 * 1024,
      read() {
        refillSlidingWindow();
        void pump();
      },
      destroy(err, cb) {
        cleanup();
        cb(err);
      },
    });

    const pump = async () => {
      if (pumping || finished || streamController.signal.aborted) return;
      pumping = true;
      try {
        while (currentReadBlock <= lastBlock && !streamController.signal.aborted) {
          refillSlidingWindow();
          const blockIdx = currentReadBlock;
          const blockBuf = await this.ensureBlock(desc, blockIdx, streamController.signal);
          if (streamController.signal.aborted) break;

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
          refillSlidingWindow();

          const canContinue = stream.push(chunk);
          if (currentReadBlock > lastBlock) {
            finished = true;
            stream.push(null);
            cleanup();
            break;
          }
          if (!canContinue) {
            break;
          }
        }
      } catch (err) {
        if (!streamController.signal.aborted) {
          finished = true;
          cleanup();
          stream.destroy(err instanceof Error ? err : new Error(String(err)));
        }
      } finally {
        pumping = false;
      }
    };

    stream.on("close", cleanup);
    return stream;
  }

  async clearAll(): Promise<number> {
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
    const all = Array.from(this.entries.values());
    for (const entry of all) {
      if (entry.metaSaveTimer) {
        clearTimeout(entry.metaSaveTimer);
        entry.metaSaveTimer = null;
      }
      const flights = Array.from(entry.inFlight.values());
      for (const flight of flights) {
        flight.controller.abort();
      }
      if (flights.length > 0) {
        await Promise.allSettled(flights.map((f) => f.promise));
      }
      this.flushMetaSync(entry);
      await this.closeEntryHandle(entry);
    }
  }
}
