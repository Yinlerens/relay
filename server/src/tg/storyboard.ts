import { spawn, type ChildProcess } from "node:child_process";
import crypto from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import { resolveFfmpegPath } from "./remux.js";
import type {
  TgBinaryAsset,
  TgStoryboardFrame,
  TgStoryboardManifest,
} from "./types.js";

export const STORYBOARD_THUMB_WIDTH = 160;
export const STORYBOARD_THUMB_HEIGHT = 90;
export const STORYBOARD_DEFAULT_COLS = 10;
export const DEFAULT_STORYBOARD_MAX_BYTES = 2 * 1024 * 1024 * 1024; // 2 GB

const DEFAULT_MAX_CONCURRENT_JOBS = 2;
const DEFAULT_MAX_CONCURRENT_FRAMES = 3;
const DEFAULT_FRAME_EXTRACT_CONCURRENCY_PER_JOB = 2;
const DEFAULT_FRAME_TIMEOUT_MS = 12_000;
const DEFAULT_JOB_TIMEOUT_MS = 180_000;
const DEFAULT_FAILURE_COOLDOWN_MS = 30_000;
const DEFAULT_FRAME_QUEUE_WAIT_MS = 8_000;
const MAX_JOB_QUEUE_DEPTH = 16;
const MAX_FRAME_QUEUE_DEPTH = 24;
const MAX_SINGLE_FRAME_BYTES = 2 * 1024 * 1024;
const STORYBOARD_PROBE_SIZE_BYTES = 524_288;
const STORYBOARD_ANALYZE_DURATION_US = 800_000;

const ALLOWED_STORYBOARD_DEMUXERS = new Set([
  "matroska",
  "avi",
  "mpegts",
  "flv",
  "asf",
  "mov",
]);

function isLoopbackHttpUrl(rawUrl: string): boolean {
  let parsed: URL;
  try {
    parsed = new URL(rawUrl);
  } catch {
    return false;
  }
  if (parsed.protocol !== "http:") return false;
  if (parsed.username || parsed.password) return false;
  const host = parsed.hostname.toLowerCase().replace(/^\[|\]$/g, "");
  if (host === "localhost" || host === "::1" || host === "0:0:0:0:0:0:0:1") {
    return true;
  }
  return /^127(?:\.(?:25[0-5]|2[0-4]\d|1?\d?\d)){3}$/.test(host);
}

function sanitizeKey(raw: string): string {
  return raw.replace(/[^a-zA-Z0-9._-]/g, "_").slice(0, 140) || "default";
}

function isJpegBuffer(buf: Buffer): boolean {
  return buf.length >= 4 && buf[0] === 0xff && buf[1] === 0xd8;
}

function killChildForcefully(child: ChildProcess): void {
  try {
    child.kill("SIGKILL");
  } catch {
    try {
      child.kill();
    } catch {
      // ignore
    }
  }
}

async function writeFileAtomicAsync(
  filePath: string,
  content: Buffer | string,
  encoding?: BufferEncoding
): Promise<void> {
  const tmpPath = `${filePath}.${process.pid}.${crypto.randomBytes(4).toString("hex")}.tmp`;
  try {
    if (typeof content === "string") {
      await fs.promises.writeFile(tmpPath, content, encoding ?? "utf8");
    } else {
      await fs.promises.writeFile(tmpPath, content);
    }
    await fs.promises.rename(tmpPath, filePath);
  } catch (err) {
    await fs.promises.rm(tmpPath, { force: true }).catch(() => {});
    throw err;
  }
}

export interface StoryboardGridPlan {
  duration: number;
  thumbWidth: number;
  thumbHeight: number;
  cols: number;
  rows: number;
  count: number;
  intervalSeconds: number;
  frames: TgStoryboardFrame[];
}

export function planStoryboardGrid(
  duration: number,
  opts?: {
    thumbWidth?: number;
    thumbHeight?: number;
    maxCols?: number;
  }
): StoryboardGridPlan | null {
  if (!Number.isFinite(duration) || duration <= 0) {
    return null;
  }
  const thumbWidth = opts?.thumbWidth ?? STORYBOARD_THUMB_WIDTH;
  const thumbHeight = opts?.thumbHeight ?? STORYBOARD_THUMB_HEIGHT;
  const maxCols = Math.max(1, opts?.maxCols ?? STORYBOARD_DEFAULT_COLS);

  const maxFrames = duration > 1800 ? 100 : 60;
  let count: number;
  let intervalSeconds: number;

  if (duration < 2) {
    count = 1;
    intervalSeconds = Number(duration.toFixed(3));
  } else if (duration / maxFrames >= 2) {
    count = maxFrames;
    intervalSeconds = Number((duration / count).toFixed(3));
  } else {
    intervalSeconds = 2;
    count = Math.min(maxFrames, Math.max(1, Math.ceil(duration / 2)));
  }

  const cols = Math.min(maxCols, count);
  const rows = Math.ceil(count / cols);
  const maxTime = Math.max(0, duration - 0.1);

  const frames: TgStoryboardFrame[] = [];
  for (let i = 0; i < count; i++) {
    const t = count === 1 ? 0 : Number(Math.min(maxTime, i * intervalSeconds).toFixed(3));
    const col = i % cols;
    const row = Math.floor(i / cols);
    frames.push({
      time: t,
      x: col * thumbWidth,
      y: row * thumbHeight,
      w: thumbWidth,
      h: thumbHeight,
    });
  }

  return {
    duration: Number(duration.toFixed(3)),
    thumbWidth,
    thumbHeight,
    cols,
    rows,
    count,
    intervalSeconds,
    frames,
  };
}

export function bucketFrameTimestamp(timeSeconds: number, duration: number | null): {
  clampedSeconds: number;
  bucketSeconds: number;
} {
  const safeInput = Number.isFinite(timeSeconds) && timeSeconds > 0 ? timeSeconds : 0;
  const clampedSeconds =
    duration !== null && Number.isFinite(duration) && duration > 0
      ? Math.min(safeInput, Math.max(0, duration - 0.1))
      : safeInput;
  const bucketSeconds = Math.max(0, Math.round(clampedSeconds));
  return { clampedSeconds, bucketSeconds };
}

interface PersistedStoryboardManifest {
  cacheKey: string;
  duration: number;
  thumbWidth: number;
  thumbHeight: number;
  cols: number;
  rows: number;
  count: number;
  intervalSeconds: number;
  frames: TgStoryboardFrame[];
}

export interface StoryboardVideoSource {
  cacheKey: string;
  duration: number | null;
  fileSize: number;
  /** Validated FFmpeg demuxer name (mov, matroska, avi, mpegts, flv, asf). */
  inputFormat: string;
  /** Optional local fully-cached `.part` path for zero-HTTP local seeking. */
  localFilePath?: string | null;
  /** Loopback raw HTTP Range URL fallback when sparse/remote. */
  inputUrl: string;
  /** Short-lived scoped HMAC token bound to `tg:raw:${chatId}:${msgId}`. */
  internalToken: string;
}

export interface StoryboardManagerOptions {
  storyboardsDir: string;
  maxBytes?: number;
  maxConcurrentJobs?: number;
  maxConcurrentFrames?: number;
  frameExtractConcurrencyPerJob?: number;
  frameTimeoutMs?: number;
  jobTimeoutMs?: number;
  failureCooldownMs?: number;
  frameQueueWaitMs?: number;
  ffmpegBin?: string | null;
  shouldYieldToPlayback?: () => boolean;
  waitForPlaybackIdle?: (signal?: AbortSignal) => Promise<void>;
}

interface InFlightFrame {
  promise: Promise<TgBinaryAsset | null>;
  controller: AbortController;
  waiters: number;
}

interface QueuedJob {
  cacheKey: string;
  duration: number;
  resolveSource: () => Promise<StoryboardVideoSource | null>;
  controller: AbortController;
  resolveDone: () => void;
}

export class StoryboardManager {
  private readonly storyboardsDir: string;
  private readonly framesDir: string;
  private readonly maxBytes: number;
  private readonly maxConcurrentJobs: number;
  private readonly maxConcurrentFrames: number;
  private readonly frameExtractConcurrencyPerJob: number;
  private readonly frameTimeoutMs: number;
  private readonly jobTimeoutMs: number;
  private readonly failureCooldownMs: number;
  private readonly frameQueueWaitMs: number;
  private readonly ffmpegBinOverride?: string | null;
  private readonly shouldYieldToPlayback?: () => boolean;
  private readonly waitForPlaybackIdle?: (signal?: AbortSignal) => Promise<void>;

  private readonly inFlightJobs = new Map<string, { promise: Promise<void>; controller: AbortController }>();
  private readonly jobQueue: QueuedJob[] = [];
  private activeJobCount = 0;

  private readonly inFlightFrames = new Map<string, InFlightFrame>();
  private activeFrameCount = 0;
  private readonly frameWaiters: Array<{
    resolve: () => void;
    reject: () => void;
    timer: NodeJS.Timeout;
  }> = [];

  private readonly failedAt = new Map<string, number>();
  private readonly activeChildren = new Set<ChildProcess>();
  private cachedBytes = 0;
  private cleanupPromise: Promise<void> | null = null;
  private closed = false;

  constructor(options: StoryboardManagerOptions) {
    this.storyboardsDir = options.storyboardsDir;
    this.framesDir = path.join(this.storyboardsDir, "frames");
    this.maxBytes = options.maxBytes ?? DEFAULT_STORYBOARD_MAX_BYTES;
    this.maxConcurrentJobs = Math.max(1, Math.trunc(options.maxConcurrentJobs ?? DEFAULT_MAX_CONCURRENT_JOBS));
    this.maxConcurrentFrames = Math.max(1, Math.trunc(options.maxConcurrentFrames ?? DEFAULT_MAX_CONCURRENT_FRAMES));
    this.frameExtractConcurrencyPerJob = Math.max(
      1,
      Math.trunc(options.frameExtractConcurrencyPerJob ?? DEFAULT_FRAME_EXTRACT_CONCURRENCY_PER_JOB)
    );
    this.frameTimeoutMs = options.frameTimeoutMs ?? DEFAULT_FRAME_TIMEOUT_MS;
    this.jobTimeoutMs = options.jobTimeoutMs ?? DEFAULT_JOB_TIMEOUT_MS;
    this.failureCooldownMs = options.failureCooldownMs ?? DEFAULT_FAILURE_COOLDOWN_MS;
    this.frameQueueWaitMs = options.frameQueueWaitMs ?? DEFAULT_FRAME_QUEUE_WAIT_MS;
    this.ffmpegBinOverride = options.ffmpegBin;
    this.shouldYieldToPlayback = options.shouldYieldToPlayback;
    this.waitForPlaybackIdle = options.waitForPlaybackIdle;

    fs.mkdirSync(this.storyboardsDir, { recursive: true, mode: 0o700 });
    fs.mkdirSync(this.framesDir, { recursive: true, mode: 0o700 });
    for (const dir of [this.storyboardsDir, this.framesDir]) {
      try {
        fs.chmodSync(dir, 0o700);
      } catch {
        // ignore on non-POSIX filesystems
      }
    }
    this.cachedBytes = this.hydrateAndMeasureSync();
    if (this.cachedBytes > this.maxBytes) {
      void this.enforceQuota();
    }
  }

  get usedBytes(): number {
    return this.cachedBytes;
  }

  get quotaBytes(): number {
    return this.maxBytes;
  }

  get activeJobs(): number {
    return this.activeJobCount;
  }

  private getFfmpegBin(): string | null {
    if (this.ffmpegBinOverride !== undefined) {
      return this.ffmpegBinOverride;
    }
    return resolveFfmpegPath();
  }

  private manifestPathFor(cacheKey: string): string {
    return path.join(this.storyboardsDir, `${sanitizeKey(cacheKey)}.manifest.json`);
  }

  private sheetPathFor(cacheKey: string): string {
    return path.join(this.storyboardsDir, `${sanitizeKey(cacheKey)}.sheet.jpg`);
  }

  private framePathFor(cacheKey: string, bucketSeconds: number): string {
    return path.join(this.framesDir, `${sanitizeKey(cacheKey)}_${bucketSeconds}.jpg`);
  }

  private hydrateAndMeasureSync(): number {
    let total = 0;
    try {
      const entries = fs.readdirSync(this.storyboardsDir, { withFileTypes: true });
      const validSheets = new Set<string>();
      for (const ent of entries) {
        const full = path.join(this.storyboardsDir, ent.name);
        if (ent.isDirectory()) {
          if (ent.name === "frames") continue;
          if (ent.name.startsWith("tmp-")) {
            fs.rmSync(full, { recursive: true, force: true });
          }
          continue;
        }
        if (ent.name.endsWith(".tmp")) {
          fs.rmSync(full, { force: true });
          continue;
        }
        if (ent.name.endsWith(".manifest.json")) {
          const base = ent.name.slice(0, -".manifest.json".length);
          const sheetName = `${base}.sheet.jpg`;
          const sheetPath = path.join(this.storyboardsDir, sheetName);
          let ok = false;
          try {
            if (fs.existsSync(sheetPath)) {
              const parsed = JSON.parse(fs.readFileSync(full, "utf8")) as PersistedStoryboardManifest;
              if (
                parsed &&
                typeof parsed.cacheKey === "string" &&
                Array.isArray(parsed.frames) &&
                parsed.frames.length > 0
              ) {
                const mSt = fs.statSync(full);
                const sSt = fs.statSync(sheetPath);
                if (sSt.size > 0) {
                  total += mSt.size + sSt.size;
                  validSheets.add(sheetName);
                  ok = true;
                }
              }
            }
          } catch {
            // corrupt entry -> purge below
          }
          if (!ok) {
            fs.rmSync(full, { force: true });
            fs.rmSync(sheetPath, { force: true });
          }
        }
      }
      for (const ent of entries) {
        if (!ent.isFile() || !ent.name.endsWith(".sheet.jpg")) continue;
        if (!validSheets.has(ent.name)) {
          fs.rmSync(path.join(this.storyboardsDir, ent.name), { force: true });
        }
      }
    } catch {
      // ignore
    }

    try {
      for (const name of fs.readdirSync(this.framesDir)) {
        const full = path.join(this.framesDir, name);
        if (name.endsWith(".tmp")) {
          fs.rmSync(full, { force: true });
          continue;
        }
        try {
          const st = fs.statSync(full);
          if (st.isFile()) total += st.size;
        } catch {
          // ignore
        }
      }
    } catch {
      // ignore
    }

    return total;
  }

  private touchAsync(filePath: string): void {
    const now = new Date();
    void fs.promises.utimes(filePath, now, now).catch(() => {});
  }

  async enforceQuota(): Promise<void> {
    if (this.cleanupPromise) {
      return this.cleanupPromise;
    }
    if (this.cachedBytes <= this.maxBytes) {
      return;
    }
    const run = (async () => {
      try {
        const protectedBases = new Set(
          Array.from(this.inFlightJobs.keys()).map((k) => sanitizeKey(k))
        );

        interface EvictableItem {
          paths: string[];
          size: number;
          mtimeMs: number;
          protected: boolean;
        }

        const items: EvictableItem[] = [];
        let total = 0;

        // 1. Storyboard pairs (.manifest.json + .sheet.jpg)
        const topEntries = await fs.promises.readdir(this.storyboardsDir, { withFileTypes: true });
        const seenBases = new Set<string>();
        for (const ent of topEntries) {
          if (!ent.isFile() || !ent.name.endsWith(".manifest.json")) continue;
          const base = ent.name.slice(0, -".manifest.json".length);
          seenBases.add(base);
          const manifestPath = path.join(this.storyboardsDir, ent.name);
          const sheetPath = path.join(this.storyboardsDir, `${base}.sheet.jpg`);
          try {
            const mSt = await fs.promises.stat(manifestPath);
            let size = mSt.size;
            let mtimeMs = mSt.mtimeMs;
            const paths = [manifestPath];
            try {
              const sSt = await fs.promises.stat(sheetPath);
              size += sSt.size;
              mtimeMs = Math.max(mtimeMs, sSt.mtimeMs);
              paths.push(sheetPath);
            } catch {
              // sheet missing
            }
            total += size;
            items.push({
              paths,
              size,
              mtimeMs,
              protected: protectedBases.has(base),
            });
          } catch {
            // ignore
          }
        }

        // Remove any orphan .sheet.jpg
        for (const ent of topEntries) {
          if (!ent.isFile() || !ent.name.endsWith(".sheet.jpg")) continue;
          const base = ent.name.slice(0, -".sheet.jpg".length);
          if (!seenBases.has(base) && !protectedBases.has(base)) {
            await fs.promises.rm(path.join(this.storyboardsDir, ent.name), { force: true }).catch(() => {});
          }
        }

        // 2. Single frame JPEGs
        const frameNames = await fs.promises.readdir(this.framesDir).catch(() => [] as string[]);
        for (const name of frameNames) {
          const full = path.join(this.framesDir, name);
          if (name.endsWith(".tmp")) {
            await fs.promises.rm(full, { force: true }).catch(() => {});
            continue;
          }
          try {
            const st = await fs.promises.stat(full);
            if (st.isFile()) {
              total += st.size;
              items.push({
                paths: [full],
                size: st.size,
                mtimeMs: st.mtimeMs,
                protected: false,
              });
            }
          } catch {
            // ignore
          }
        }

        if (total > this.maxBytes) {
          const targetBytes = Math.floor(this.maxBytes * 0.85);
          items.sort((a, b) => a.mtimeMs - b.mtimeMs);
          for (const item of items) {
            if (total <= targetBytes) break;
            if (item.protected) continue;
            for (const p of item.paths) {
              await fs.promises.rm(p, { force: true }).catch(() => {});
            }
            total = Math.max(0, total - item.size);
          }
        }

        this.cachedBytes = total;
      } catch {
        // ignore cleanup failure
      }
    })().finally(() => {
      if (this.cleanupPromise === run) {
        this.cleanupPromise = null;
      }
    });
    this.cleanupPromise = run;
    return run;
  }

  private unavailableManifest(cacheKey: string, duration: number | null): TgStoryboardManifest {
    return {
      status: "unavailable",
      cacheKey,
      duration: duration !== null && Number.isFinite(duration) && duration > 0 ? Number(duration.toFixed(3)) : 0,
      thumbWidth: STORYBOARD_THUMB_WIDTH,
      thumbHeight: STORYBOARD_THUMB_HEIGHT,
      cols: 0,
      rows: 0,
      count: 0,
      intervalSeconds: 0,
      sheetUrl: null,
      frames: [],
    };
  }

  private async readCachedManifest(
    cacheKey: string,
    sheetUrl: string
  ): Promise<TgStoryboardManifest | null> {
    const manifestPath = this.manifestPathFor(cacheKey);
    const sheetPath = this.sheetPathFor(cacheKey);
    try {
      const [raw, sheetStat] = await Promise.all([
        fs.promises.readFile(manifestPath, "utf8"),
        fs.promises.stat(sheetPath),
      ]);
      if (!sheetStat.isFile() || sheetStat.size === 0) return null;
      const parsed = JSON.parse(raw) as PersistedStoryboardManifest;
      if (
        !parsed ||
        typeof parsed.cacheKey !== "string" ||
        !Array.isArray(parsed.frames) ||
        parsed.frames.length === 0
      ) {
        return null;
      }
      this.touchAsync(manifestPath);
      this.touchAsync(sheetPath);
      return {
        status: "ready",
        cacheKey: parsed.cacheKey,
        duration: parsed.duration,
        thumbWidth: parsed.thumbWidth,
        thumbHeight: parsed.thumbHeight,
        cols: parsed.cols,
        rows: parsed.rows,
        count: parsed.count,
        intervalSeconds: parsed.intervalSeconds,
        sheetUrl,
        frames: parsed.frames,
      };
    } catch {
      return null;
    }
  }

  /**
   * Returns the storyboard manifest for `(cacheKey, duration)`.
   * - If ready on disk: returns `status: "ready"` (HTTP 200).
   * - If ffmpeg unavailable, duration <= 0, or recently failed: returns `status: "unavailable"` (HTTP 200).
   * - Otherwise triggers/dedupes asynchronous generation and returns `status: "generating"` (HTTP 202).
   */
  async getOrTriggerManifest(params: {
    cacheKey: string;
    duration: number | null;
    sheetUrl: string;
    resolveSource: () => Promise<StoryboardVideoSource | null>;
  }): Promise<TgStoryboardManifest> {
    const { cacheKey, duration, sheetUrl, resolveSource } = params;
    const ffmpegBin = this.getFfmpegBin();
    if (!ffmpegBin || duration === null || !Number.isFinite(duration) || duration <= 0) {
      return this.unavailableManifest(cacheKey, duration);
    }

    const cached = await this.readCachedManifest(cacheKey, sheetUrl);
    if (cached) {
      return cached;
    }

    const lastFailure = this.failedAt.get(cacheKey);
    if (lastFailure !== undefined && Date.now() - lastFailure < this.failureCooldownMs) {
      return this.unavailableManifest(cacheKey, duration);
    }

    const plan = planStoryboardGrid(duration);
    if (!plan) {
      return this.unavailableManifest(cacheKey, duration);
    }

    if (!this.closed && !this.inFlightJobs.has(cacheKey)) {
      if (this.jobQueue.length >= MAX_JOB_QUEUE_DEPTH && this.activeJobCount >= this.maxConcurrentJobs) {
        return this.unavailableManifest(cacheKey, duration);
      }
      this.enqueueStoryboardJob(cacheKey, duration, resolveSource);
    }

    return {
      status: "generating",
      cacheKey,
      duration: plan.duration,
      thumbWidth: plan.thumbWidth,
      thumbHeight: plan.thumbHeight,
      cols: plan.cols,
      rows: plan.rows,
      count: plan.count,
      intervalSeconds: plan.intervalSeconds,
      sheetUrl: null,
      frames: [],
    };
  }

  /**
   * Waits for an in-flight storyboard generation job for `cacheKey` (useful for tests/diagnostics).
   */
  async waitForJob(cacheKey: string): Promise<void> {
    const job = this.inFlightJobs.get(cacheKey);
    if (job) {
      await job.promise;
    }
  }

  private enqueueStoryboardJob(
    cacheKey: string,
    duration: number,
    resolveSource: () => Promise<StoryboardVideoSource | null>
  ): void {
    const controller = new AbortController();
    let resolveDone!: () => void;
    const promise = new Promise<void>((resolve) => {
      resolveDone = resolve;
    }).finally(() => {
      const current = this.inFlightJobs.get(cacheKey);
      if (current?.controller === controller) {
        this.inFlightJobs.delete(cacheKey);
      }
    });

    this.inFlightJobs.set(cacheKey, { promise, controller });

    const job: QueuedJob = {
      cacheKey,
      duration,
      resolveSource,
      controller,
      resolveDone,
    };

    if (this.activeJobCount < this.maxConcurrentJobs) {
      this.startJob(job);
    } else {
      this.jobQueue.push(job);
    }
  }

  private startJob(job: QueuedJob): void {
    this.activeJobCount += 1;
    void this.runStoryboardJob(job)
      .catch(() => {
        // Handled internally via failedAt
      })
      .finally(() => {
        this.activeJobCount = Math.max(0, this.activeJobCount - 1);
        job.resolveDone();
        this.pumpJobQueue();
      });
  }

  private pumpJobQueue(): void {
    while (!this.closed && this.activeJobCount < this.maxConcurrentJobs && this.jobQueue.length > 0) {
      const next = this.jobQueue.shift()!;
      if (next.controller.signal.aborted) {
        next.resolveDone();
        continue;
      }
      this.startJob(next);
    }
  }

  private async runStoryboardJob(job: QueuedJob): Promise<void> {
    if (this.closed || job.controller.signal.aborted) return;
    const ffmpegBin = this.getFfmpegBin();
    if (!ffmpegBin) return;

    const plan = planStoryboardGrid(job.duration);
    if (!plan) return;

    const timeoutTimer = setTimeout(() => {
      job.controller.abort();
    }, this.jobTimeoutMs);
    timeoutTimer.unref?.();

    const safeKey = sanitizeKey(job.cacheKey);
    const jobTmpDir = path.join(
      this.storyboardsDir,
      `tmp-${safeKey}-${crypto.randomBytes(6).toString("hex")}`
    );

    try {
      const source = await job.resolveSource();
      if (!source || this.closed || job.controller.signal.aborted) {
        if (!source && !this.closed && !job.controller.signal.aborted) {
          this.failedAt.set(job.cacheKey, Date.now());
        }
        return;
      }

      if (!ALLOWED_STORYBOARD_DEMUXERS.has(source.inputFormat)) {
        this.failedAt.set(job.cacheKey, Date.now());
        return;
      }
      if (!isLoopbackHttpUrl(source.inputUrl) || /[\r\n\0]/.test(source.internalToken)) {
        this.failedAt.set(job.cacheKey, Date.now());
        return;
      }

      await fs.promises.mkdir(jobTmpDir, { recursive: true, mode: 0o700 });

      const extracted = new Array<{ time: number; filePath: string } | null>(plan.frames.length).fill(null);
      let nextIdx = 0;
      const workerCount = Math.min(this.frameExtractConcurrencyPerJob, plan.frames.length);

      await Promise.all(
        Array.from({ length: workerCount }, async () => {
          while (!this.closed && !job.controller.signal.aborted) {
            const idx = nextIdx++;
            if (idx >= plan.frames.length) break;

            // Yield cleanly to active video playback/seeks so storyboard never starves playback
            if (this.shouldYieldToPlayback?.() && this.waitForPlaybackIdle) {
              try {
                await this.waitForPlaybackIdle(job.controller.signal);
              } catch {
                break;
              }
            }
            if (this.closed || job.controller.signal.aborted) break;

            const plannedFrame = plan.frames[idx]!;
            const frameBytes = await this.extractSingleFrameBuffer(
              ffmpegBin,
              source,
              plannedFrame.time,
              job.controller.signal,
              { preferFastKeyframe: plan.duration > 30 }
            );
            if (frameBytes && isJpegBuffer(frameBytes)) {
              const outFile = path.join(jobTmpDir, `raw_${String(idx).padStart(4, "0")}.jpg`);
              await fs.promises.writeFile(outFile, frameBytes);
              extracted[idx] = { time: plannedFrame.time, filePath: outFile };
            }
          }
        })
      );

      if (this.closed || job.controller.signal.aborted) return;

      const validFrames = extracted.filter(
        (x): x is { time: number; filePath: string } => x !== null
      );
      if (validFrames.length === 0) {
        this.failedAt.set(job.cacheKey, Date.now());
        return;
      }

      const actualCount = validFrames.length;
      const cols = Math.min(STORYBOARD_DEFAULT_COLS, actualCount);
      const rows = Math.ceil(actualCount / cols);
      const manifestFrames: TgStoryboardFrame[] = [];

      let sheetBytes: Buffer;
      if (actualCount === 1) {
        sheetBytes = await fs.promises.readFile(validFrames[0]!.filePath);
        manifestFrames.push({
          time: validFrames[0]!.time,
          x: 0,
          y: 0,
          w: plan.thumbWidth,
          h: plan.thumbHeight,
        });
      } else {
        for (let i = 0; i < actualCount; i++) {
          const seqPath = path.join(jobTmpDir, `seq_${String(i + 1).padStart(4, "0")}.jpg`);
          await fs.promises.rename(validFrames[i]!.filePath, seqPath);
          const col = i % cols;
          const row = Math.floor(i / cols);
          manifestFrames.push({
            time: validFrames[i]!.time,
            x: col * plan.thumbWidth,
            y: row * plan.thumbHeight,
            w: plan.thumbWidth,
            h: plan.thumbHeight,
          });
        }

        const tmpSheetPath = path.join(jobTmpDir, "sheet.jpg");
        const tileOk = await this.runFfmpegToExit(
          ffmpegBin,
          [
            "-nostdin",
            "-hide_banner",
            "-loglevel",
            "error",
            "-y",
            "-protocol_whitelist",
            "file",
            "-framerate",
            "1",
            "-i",
            path.join(jobTmpDir, "seq_%04d.jpg"),
            "-vf",
            `tile=${cols}x${rows}`,
            "-frames:v",
            "1",
            "-q:v",
            "5",
            tmpSheetPath,
          ],
          this.frameTimeoutMs * 2,
          job.controller.signal
        );
        if (!tileOk || this.closed || job.controller.signal.aborted) {
          if (!this.closed && !job.controller.signal.aborted) {
            this.failedAt.set(job.cacheKey, Date.now());
          }
          return;
        }
        sheetBytes = await fs.promises.readFile(tmpSheetPath);
      }

      if (!isJpegBuffer(sheetBytes)) {
        this.failedAt.set(job.cacheKey, Date.now());
        return;
      }

      const persistedManifest: PersistedStoryboardManifest = {
        cacheKey: job.cacheKey,
        duration: plan.duration,
        thumbWidth: plan.thumbWidth,
        thumbHeight: plan.thumbHeight,
        cols,
        rows,
        count: actualCount,
        intervalSeconds: plan.intervalSeconds,
        frames: manifestFrames,
      };
      const manifestJson = JSON.stringify(persistedManifest);

      const finalSheetPath = this.sheetPathFor(job.cacheKey);
      const finalManifestPath = this.manifestPathFor(job.cacheKey);

      // Persist sheet FIRST, then manifest SECOND so readers never see a manifest without sheet.jpg
      await writeFileAtomicAsync(finalSheetPath, sheetBytes);
      await writeFileAtomicAsync(finalManifestPath, manifestJson, "utf8");

      this.failedAt.delete(job.cacheKey);
      this.cachedBytes += sheetBytes.length + Buffer.byteLength(manifestJson, "utf8");
      void this.enforceQuota();
    } catch {
      if (!this.closed && !job.controller.signal.aborted) {
        this.failedAt.set(job.cacheKey, Date.now());
      }
    } finally {
      clearTimeout(timeoutTimer);
      await fs.promises.rm(jobTmpDir, { recursive: true, force: true }).catch(() => {});
    }
  }

  /**
   * Serves the cached JPEG sprite sheet for `cacheKey`, or `null` if not yet generated.
   */
  async getSheet(cacheKey: string): Promise<TgBinaryAsset | null> {
    const sheetPath = this.sheetPathFor(cacheKey);
    try {
      const bytes = await fs.promises.readFile(sheetPath);
      if (bytes.length === 0 || !isJpegBuffer(bytes)) return null;
      this.touchAsync(sheetPath);
      this.touchAsync(this.manifestPathFor(cacheKey));
      return {
        bytes,
        mimeType: "image/jpeg",
        fileName: "storyboard.jpg",
        cacheKey,
      };
    } catch {
      return null;
    }
  }

  private async acquireFrameSlot(signal?: AbortSignal): Promise<boolean> {
    if (this.closed || signal?.aborted) return false;
    if (this.activeFrameCount < this.maxConcurrentFrames) {
      this.activeFrameCount += 1;
      return true;
    }
    if (this.frameWaiters.length >= MAX_FRAME_QUEUE_DEPTH) {
      return false;
    }

    return new Promise<boolean>((resolve) => {
      const waiter = {
        resolve: () => {
          if (signal) signal.removeEventListener("abort", onAbort);
          this.activeFrameCount += 1;
          resolve(true);
        },
        reject: () => {
          if (signal) signal.removeEventListener("abort", onAbort);
          resolve(false);
        },
        timer: setTimeout(() => {
          const idx = this.frameWaiters.indexOf(waiter);
          if (idx !== -1) this.frameWaiters.splice(idx, 1);
          if (signal) signal.removeEventListener("abort", onAbort);
          resolve(false);
        }, this.frameQueueWaitMs),
      };
      waiter.timer.unref?.();

      const onAbort = () => {
        clearTimeout(waiter.timer);
        const idx = this.frameWaiters.indexOf(waiter);
        if (idx !== -1) this.frameWaiters.splice(idx, 1);
        resolve(false);
      };
      if (signal) {
        signal.addEventListener("abort", onAbort, { once: true });
      }
      this.frameWaiters.push(waiter);
    });
  }

  private releaseFrameSlot(): void {
    this.activeFrameCount = Math.max(0, this.activeFrameCount - 1);
    const next = this.frameWaiters.shift();
    if (next) {
      clearTimeout(next.timer);
      if (this.closed) {
        next.reject();
      } else {
        next.resolve();
      }
    }
  }

  /**
   * Extracts (or serves from disk cache) a single 160x90 JPEG frame at `timeSeconds`.
   * Bucketed to integer seconds, disk-cached under `<storyboardsDir>/frames/`,
   * deduplicated across concurrent callers, and abortable on rapid slider scrubs.
   */
  async getFrame(params: {
    cacheKey: string;
    duration: number | null;
    timeSeconds: number;
    resolveSource: () => Promise<StoryboardVideoSource | null>;
    signal?: AbortSignal;
  }): Promise<TgBinaryAsset | null> {
    if (this.closed || params.signal?.aborted) return null;
    const ffmpegBin = this.getFfmpegBin();
    if (!ffmpegBin) return null;

    const { clampedSeconds, bucketSeconds } = bucketFrameTimestamp(
      params.timeSeconds,
      params.duration
    );
    const cacheFile = this.framePathFor(params.cacheKey, bucketSeconds);

    // 1. Instant disk cache hit
    try {
      const cached = await fs.promises.readFile(cacheFile);
      if (cached.length > 0 && isJpegBuffer(cached)) {
        this.touchAsync(cacheFile);
        return {
          bytes: cached,
          mimeType: "image/jpeg",
          fileName: `frame_${bucketSeconds}.jpg`,
          cacheKey: `${params.cacheKey}_${bucketSeconds}`,
        };
      }
    } catch {
      // cache miss
    }

    const dedupeKey = `${params.cacheKey}:${bucketSeconds}`;
    let flight = this.inFlightFrames.get(dedupeKey);
    if (!flight) {
      const controller = new AbortController();
      const flightObj: InFlightFrame = {
        promise: null as unknown as Promise<TgBinaryAsset | null>,
        controller,
        waiters: 0,
      };
      flightObj.promise = (async (): Promise<TgBinaryAsset | null> => {
        const acquired = await this.acquireFrameSlot(controller.signal);
        if (!acquired || this.closed || controller.signal.aborted) return null;
        try {
          const source = await params.resolveSource();
          if (!source || this.closed || controller.signal.aborted) return null;
          if (!ALLOWED_STORYBOARD_DEMUXERS.has(source.inputFormat)) return null;
          if (!isLoopbackHttpUrl(source.inputUrl) || /[\r\n\0]/.test(source.internalToken)) {
            return null;
          }

          let jpeg = await this.extractSingleFrameBuffer(
            ffmpegBin,
            source,
            clampedSeconds,
            controller.signal,
            { preferFastKeyframe: (params.duration ?? 0) > 30 }
          );
          // Near-EOF fallback: if clamped timestamp produced empty output, try 1s earlier or 0
          if ((!jpeg || !isJpegBuffer(jpeg)) && clampedSeconds > 0 && !controller.signal.aborted) {
            const fallbackTime = Math.max(0, clampedSeconds - 1);
            jpeg = await this.extractSingleFrameBuffer(
              ffmpegBin,
              source,
              fallbackTime,
              controller.signal,
              { preferFastKeyframe: false }
            );
          }

          if (!jpeg || !isJpegBuffer(jpeg)) {
            return null;
          }

          await writeFileAtomicAsync(cacheFile, jpeg).catch(() => {});
          this.cachedBytes += jpeg.length;
          void this.enforceQuota();

          return {
            bytes: jpeg,
            mimeType: "image/jpeg",
            fileName: `frame_${bucketSeconds}.jpg`,
            cacheKey: `${params.cacheKey}_${bucketSeconds}`,
          };
        } finally {
          this.releaseFrameSlot();
        }
      })().finally(() => {
        if (this.inFlightFrames.get(dedupeKey) === flightObj) {
          this.inFlightFrames.delete(dedupeKey);
        }
      });

      flight = flightObj;
      this.inFlightFrames.set(dedupeKey, flight);
    }

    flight.waiters += 1;
    if (!params.signal) {
      try {
        return await flight.promise;
      } finally {
        flight.waiters = Math.max(0, flight.waiters - 1);
      }
    }

    return await new Promise<TgBinaryAsset | null>((resolve) => {
      let settled = false;
      const onAbort = () => {
        if (settled) return;
        settled = true;
        flight!.waiters = Math.max(0, flight!.waiters - 1);
        if (flight!.waiters === 0) {
          flight!.controller.abort();
        }
        resolve(null);
      };
      params.signal!.addEventListener("abort", onAbort, { once: true });
      flight!.promise.then(
        (res) => {
          if (settled) return;
          settled = true;
          params.signal!.removeEventListener("abort", onAbort);
          flight!.waiters = Math.max(0, flight!.waiters - 1);
          resolve(res);
        },
        () => {
          if (settled) return;
          settled = true;
          params.signal!.removeEventListener("abort", onAbort);
          flight!.waiters = Math.max(0, flight!.waiters - 1);
          resolve(null);
        }
      );
    });
  }

  private async extractSingleFrameBuffer(
    ffmpegBin: string,
    source: StoryboardVideoSource,
    timeSeconds: number,
    signal: AbortSignal,
    opts?: { preferFastKeyframe?: boolean }
  ): Promise<Buffer | null> {
    if (this.closed || signal.aborted) return null;

    const useLocal = Boolean(
      source.localFilePath &&
        path.isAbsolute(source.localFilePath) &&
        fs.existsSync(source.localFilePath)
    );

    const buildArgs = (localMode: boolean): string[] => {
      const args: string[] = [
        "-nostdin",
        "-hide_banner",
        "-loglevel",
        "error",
        "-protocol_whitelist",
        localMode ? "file" : "http,tcp",
        "-probesize",
        String(STORYBOARD_PROBE_SIZE_BYTES),
        "-analyzeduration",
        String(STORYBOARD_ANALYZE_DURATION_US),
      ];

      if (opts?.preferFastKeyframe) {
        args.push("-noaccurate_seek");
      }

      if (Number.isFinite(timeSeconds) && timeSeconds > 0.01) {
        args.push("-ss", timeSeconds.toFixed(3));
      }

      args.push("-f", source.inputFormat);

      if (!localMode) {
        args.push("-headers", `x-relay-internal-token: ${source.internalToken}\r\n`);
      }

      args.push(
        "-i",
        localMode ? source.localFilePath! : source.inputUrl,
        "-an",
        "-sn",
        "-dn",
        "-frames:v",
        "1",
        "-vf",
        `scale=${STORYBOARD_THUMB_WIDTH}:${STORYBOARD_THUMB_HEIGHT}:force_original_aspect_ratio=decrease,pad=${STORYBOARD_THUMB_WIDTH}:${STORYBOARD_THUMB_HEIGHT}:(ow-iw)/2:(oh-ih)/2:color=black,setsar=1`,
        "-q:v",
        "5",
        "-f",
        "image2pipe",
        "-vcodec",
        "mjpeg",
        "pipe:1"
      );
      return args;
    };

    if (useLocal) {
      const localBuf = await this.runFfmpegToBuffer(
        ffmpegBin,
        buildArgs(true),
        this.frameTimeoutMs,
        signal
      );
      if (localBuf && isJpegBuffer(localBuf)) {
        return localBuf;
      }
      if (signal.aborted || this.closed) return null;
    }

    return await this.runFfmpegToBuffer(
      ffmpegBin,
      buildArgs(false),
      this.frameTimeoutMs,
      signal
    );
  }

  private runFfmpegToBuffer(
    bin: string,
    args: string[],
    timeoutMs: number,
    signal: AbortSignal
  ): Promise<Buffer | null> {
    if (this.closed || signal.aborted) {
      return Promise.resolve(null);
    }

    return new Promise<Buffer | null>((resolve) => {
      let child: ChildProcess;
      try {
        child = spawn(bin, args, {
          stdio: ["ignore", "pipe", "ignore"],
          windowsHide: true,
        });
      } catch {
        resolve(null);
        return;
      }

      this.activeChildren.add(child);
      const chunks: Buffer[] = [];
      let totalBytes = 0;
      let settled = false;

      const finish = (buf: Buffer | null) => {
        if (settled) return;
        settled = true;
        clearTimeout(timer);
        signal.removeEventListener("abort", onAbort);
        this.activeChildren.delete(child);
        resolve(buf);
      };

      const onAbort = () => {
        killChildForcefully(child);
        finish(null);
      };
      signal.addEventListener("abort", onAbort, { once: true });

      const timer = setTimeout(() => {
        killChildForcefully(child);
        finish(null);
      }, timeoutMs);
      timer.unref?.();

      child.stdout?.on("data", (chunk: Buffer) => {
        totalBytes += chunk.length;
        if (totalBytes > MAX_SINGLE_FRAME_BYTES) {
          killChildForcefully(child);
          finish(null);
          return;
        }
        chunks.push(chunk);
      });

      child.on("exit", (code, sig) => {
        if (code === 0 && sig === null && totalBytes > 0) {
          finish(Buffer.concat(chunks, totalBytes));
        } else {
          finish(null);
        }
      });

      child.on("error", () => finish(null));
    });
  }

  private runFfmpegToExit(
    bin: string,
    args: string[],
    timeoutMs: number,
    signal: AbortSignal
  ): Promise<boolean> {
    if (this.closed || signal.aborted) {
      return Promise.resolve(false);
    }

    return new Promise<boolean>((resolve) => {
      let child: ChildProcess;
      try {
        child = spawn(bin, args, {
          stdio: ["ignore", "ignore", "ignore"],
          windowsHide: true,
        });
      } catch {
        resolve(false);
        return;
      }

      this.activeChildren.add(child);
      let settled = false;

      const finish = (ok: boolean) => {
        if (settled) return;
        settled = true;
        clearTimeout(timer);
        signal.removeEventListener("abort", onAbort);
        this.activeChildren.delete(child);
        resolve(ok);
      };

      const onAbort = () => {
        killChildForcefully(child);
        finish(false);
      };
      signal.addEventListener("abort", onAbort, { once: true });

      const timer = setTimeout(() => {
        killChildForcefully(child);
        finish(false);
      }, timeoutMs);
      timer.unref?.();

      child.on("exit", (code, sig) => finish(code === 0 && sig === null));
      child.on("error", () => finish(false));
    });
  }

  private async killActiveChildren(): Promise<void> {
    const running = Array.from(this.activeChildren);
    if (running.length === 0) return;
    await Promise.all(
      running.map(
        (child) =>
          new Promise<void>((resolve) => {
            if (child.exitCode !== null || child.signalCode !== null) {
              this.activeChildren.delete(child);
              resolve();
              return;
            }
            const done = () => {
              clearTimeout(timer);
              this.activeChildren.delete(child);
              resolve();
            };
            const timer = setTimeout(done, 1500);
            timer.unref?.();
            child.once("exit", done);
            killChildForcefully(child);
          })
      )
    );
  }

  async clearAll(): Promise<number> {
    // Abort all queued & running jobs and single-frame extractions first
    while (this.jobQueue.length > 0) {
      const q = this.jobQueue.shift()!;
      q.controller.abort();
      q.resolveDone();
    }
    const jobs = Array.from(this.inFlightJobs.values());
    for (const j of jobs) {
      j.controller.abort();
    }
    const frames = Array.from(this.inFlightFrames.values());
    for (const f of frames) {
      f.controller.abort();
    }
    await this.killActiveChildren();
    if (jobs.length > 0) {
      await Promise.allSettled(jobs.map((j) => j.promise));
    }
    if (frames.length > 0) {
      await Promise.allSettled(frames.map((f) => f.promise));
    }
    if (this.cleanupPromise) {
      await this.cleanupPromise.catch(() => {});
    }

    const cleared = this.cachedBytes;
    this.failedAt.clear();

    try {
      for (const ent of fs.readdirSync(this.storyboardsDir, { withFileTypes: true })) {
        if (ent.name === "frames") continue;
        fs.rmSync(path.join(this.storyboardsDir, ent.name), { recursive: true, force: true });
      }
    } catch {
      // ignore
    }
    try {
      for (const name of fs.readdirSync(this.framesDir)) {
        fs.rmSync(path.join(this.framesDir, name), { force: true });
      }
    } catch {
      // ignore
    }
    this.cachedBytes = 0;
    return cleared;
  }

  async close(): Promise<void> {
    this.closed = true;
    while (this.frameWaiters.length > 0) {
      const w = this.frameWaiters.shift()!;
      clearTimeout(w.timer);
      w.reject();
    }
    while (this.jobQueue.length > 0) {
      const q = this.jobQueue.shift()!;
      q.controller.abort();
      q.resolveDone();
    }
    const jobs = Array.from(this.inFlightJobs.values());
    for (const j of jobs) {
      j.controller.abort();
    }
    const frames = Array.from(this.inFlightFrames.values());
    for (const f of frames) {
      f.controller.abort();
    }
    await this.killActiveChildren();
    if (jobs.length > 0) {
      await Promise.allSettled(jobs.map((j) => j.promise));
    }
    if (frames.length > 0) {
      await Promise.allSettled(frames.map((f) => f.promise));
    }
    if (this.cleanupPromise) {
      await this.cleanupPromise.catch(() => {});
    }
  }
}
