import fs from "node:fs";
import path from "node:path";
import { Readable } from "node:stream";

export const SPARSE_BLOCK_SIZE = 512 * 1024; // 512 KB (divides 1 MB, 4096-aligned for MTProto)
const DEFAULT_READAHEAD_BLOCKS = 64; // 64 * 512 KB = 32 MB sliding window ahead of playhead
const DEFAULT_STREAM_WORKERS = 8; // 8 concurrent block workers per active stream
const DEFAULT_HOT_RAM_BLOCKS = 96; // 96 * 512 KB = 48 MB hot in-memory ring cache
const HEAD_PREWARM_BLOCKS = 4; // First 2 MB (ftyp + faststart moov + initial keyframes)
const TAIL_PREWARM_BLOCKS = 3; // Last 1.5 MB (EOF moov atom for unoptimized/document MP4s)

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

export function parseHttpByteRange(
  rangeHeader: string | undefined,
  totalSize: number
): ParsedByteRange {
  if (totalSize <= 0) {
    return { kind: "unsatisfiable" };
  }
  if (!rangeHeader || !rangeHeader.trim().toLowerCase().startsWith("bytes=")) {
    return { kind: "ok", start: 0, end: totalSize - 1, isPartial: false };
  }
  const spec = rangeHeader.trim().slice(6).split(",")[0]?.trim() || "";
  const dashIdx = spec.indexOf("-");
  if (dashIdx < 0) {
    return { kind: "unsatisfiable" };
  }
  const startRaw = spec.slice(0, dashIdx).trim();
  const endRaw = spec.slice(dashIdx + 1).trim();

  if (!startRaw && !endRaw) {
    return { kind: "unsatisfiable" };
  }

  if (!startRaw) {
    // Suffix range: bytes=-65536
    const suffixLen = Number.parseInt(endRaw, 10);
    if (!Number.isFinite(suffixLen) || suffixLen <= 0) {
      return { kind: "unsatisfiable" };
    }
    const start = Math.max(0, totalSize - suffixLen);
    return { kind: "ok", start, end: totalSize - 1, isPartial: true };
  }

  const start = Number.parseInt(startRaw, 10);
  if (!Number.isFinite(start) || start < 0 || start >= totalSize) {
    return { kind: "unsatisfiable" };
  }

  if (!endRaw) {
    return { kind: "ok", start, end: totalSize - 1, isPartial: true };
  }

  const parsedEnd = Number.parseInt(endRaw, 10);
  if (!Number.isFinite(parsedEnd) || parsedEnd < start) {
    return { kind: "unsatisfiable" };
  }
  return {
    kind: "ok",
    start,
    end: Math.min(parsedEnd, totalSize - 1),
    isPartial: true,
  };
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
    for (const name of files) {
      if (!name.endsWith(".meta.json")) continue;
      const metaPath = path.join(this.videosDir, name);
      const base = name.slice(0, -".meta.json".length);
      const partPath = path.join(this.videosDir, `${base}.part`);
      try {
        if (!fs.existsSync(partPath)) {
          fs.unlinkSync(metaPath);
          continue;
        }
        const parsed = JSON.parse(fs.readFileSync(metaPath, "utf8")) as PersistedSparseMeta;
        if (
          !parsed ||
          typeof parsed.cacheKey !== "string" ||
          typeof parsed.fileSize !== "number" ||
          parsed.fileSize <= 0
        ) {
          continue;
        }
        const totalBlocks = Math.ceil(parsed.fileSize / SPARSE_BLOCK_SIZE);
        const expectedLen = Math.ceil(totalBlocks / 8);
        const rawBits = Buffer.from(parsed.bitsetBase64 || "", "base64");
        if (rawBits.length !== expectedLen) {
          continue;
        }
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
      } catch {
        // Ignore corrupted metadata entry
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
    if (entry.handle) return entry.handle;
    if (entry.handlePromise) return entry.handlePromise;
    entry.handlePromise = (async () => {
      const exists = fs.existsSync(entry.partPath);
      const fh = await fs.promises.open(entry.partPath, exists ? "r+" : "w+");
      const stat = await fh.stat();
      if (stat.size !== entry.fileSize) {
        await fh.truncate(entry.fileSize);
      }
      entry.handle = fh;
      return fh;
    })();
    try {
      return await entry.handlePromise;
    } catch (err) {
      entry.handlePromise = null;
      throw err;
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
      fs.writeFileSync(entry.metaPath, JSON.stringify(payload), "utf8");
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
    if (entry.handle) {
      try {
        await entry.handle.close();
      } catch {
        // ignore
      }
      entry.handle = null;
      entry.handlePromise = null;
    }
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
      const { bytesRead } = await fh.read(buf, 0, expectedLen, offset);
      const slice = bytesRead === expectedLen ? buf : buf.subarray(0, bytesRead);
      if (slice.length === expectedLen) {
        this.putHotRam(entry.cacheKey, blockIndex, slice);
        return slice;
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
        const buf = Buffer.isBuffer(raw)
          ? raw.subarray(0, expectedLen)
          : Buffer.from(raw.buffer, raw.byteOffset, Math.min(raw.byteLength, expectedLen));

        if (!entry.evicted && !this.closed) {
          const fh = await this.ensureHandle(entry);
          await fh.write(buf, 0, buf.length, offset);
          if (setBit(entry.bitset, blockIndex)) {
            entry.downloadedBlocks++;
            this.scheduleMetaPersist(entry);
          }
          this.putHotRam(entry.cacheKey, blockIndex, buf);
          void this.maybeEvictIfOverQuota(entry.cacheKey);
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
      if (streamController.signal.aborted || finished) return;
      const windowEnd = Math.min(lastBlock, currentReadBlock + this.readaheadBlocks - 1);
      for (
        let b = currentReadBlock;
        b <= windowEnd && activePrefetches.size < this.streamWorkers;
        b++
      ) {
        if (activePrefetches.has(b)) continue;
        if (hasBit(entry.bitset, b) || this.hotRam.has(`${entry.cacheKey}:${b}`)) {
          continue;
        }
        activePrefetches.add(b);
        this.ensureBlock(desc, b, streamController.signal)
          .catch(() => {
            // Consumer pump handles errors when reaching currentReadBlock
          })
          .finally(() => {
            activePrefetches.delete(b);
            refillSlidingWindow();
          });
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
    const before = this.usedBytes;
    const all = Array.from(this.entries.values());
    for (const entry of all) {
      if (entry.activeReaders === 0) {
        await this.evictEntry(entry);
      }
    }
    this.hotRam.clear();
    return before;
  }

  async close(): Promise<void> {
    this.closed = true;
    for (const entry of this.entries.values()) {
      if (entry.metaSaveTimer) {
        clearTimeout(entry.metaSaveTimer);
        entry.metaSaveTimer = null;
      }
      this.flushMetaSync(entry);
      if (entry.handle) {
        try {
          await entry.handle.close();
        } catch {
          // ignore
        }
        entry.handle = null;
        entry.handlePromise = null;
      }
    }
  }
}
