import { spawn, spawnSync, type ChildProcess } from "node:child_process";
import crypto from "node:crypto";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { PassThrough, type Readable } from "node:stream";

const DEFAULT_MAX_CONCURRENT_REMUX = 3;
const DEFAULT_MAX_CONCURRENT_WEBM = 2;
const DEFAULT_REMUX_STARTUP_TIMEOUT_MS = 20_000;
const DEFAULT_REMUX_MAX_LIFETIME_MS = 2 * 60 * 60 * 1000; // 2 hours
const DEFAULT_WEBM_TIMEOUT_MS = 15_000;
const DEFAULT_WEBM_QUEUE_WAIT_MS = 8_000;
const MAX_WEBM_QUEUE_DEPTH = 16;

let cachedFfmpegBin: string | null | undefined;
let activeRemuxCount = 0;
let activeWebmCount = 0;
const activeChildren = new Set<ChildProcess>();
const webmWaiters: Array<{
  resolve: () => void;
  reject: (err: Error) => void;
  timer: NodeJS.Timeout;
}> = [];

function readPositiveEnvInt(name: string, fallback: number): number {
  const raw = process.env[name]?.trim();
  if (!raw || !/^\d+$/.test(raw)) return fallback;
  const n = Number(raw);
  return Number.isSafeInteger(n) && n > 0 ? n : fallback;
}

function getDefaultMaxRemux(): number {
  return readPositiveEnvInt("RELAY_TG_MAX_REMUX", DEFAULT_MAX_CONCURRENT_REMUX);
}

function getDefaultMaxWebm(): number {
  return readPositiveEnvInt("RELAY_TG_MAX_WEBM_TRANSCODE", DEFAULT_MAX_CONCURRENT_WEBM);
}

function makeStatusError(statusCode: number, message: string): Error & { statusCode: number } {
  const err = new Error(message) as Error & { statusCode: number };
  err.statusCode = statusCode;
  return err;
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

export function resolveFfmpegPath(): string | null {
  if (cachedFfmpegBin !== undefined) {
    return cachedFfmpegBin;
  }
  const candidates = [
    process.env.FFMPEG_PATH?.trim(),
    "ffmpeg",
    "/usr/bin/ffmpeg",
    "/usr/local/bin/ffmpeg",
  ].filter((x): x is string => Boolean(x));

  for (const bin of candidates) {
    try {
      const res = spawnSync(bin, ["-version"], {
        stdio: "ignore",
        timeout: 3000,
        windowsHide: true,
      });
      if (res.status === 0) {
        cachedFfmpegBin = bin;
        return bin;
      }
    } catch {
      // try next
    }
  }
  cachedFfmpegBin = null;
  return null;
}

export function resetFfmpegDetectionCache(): void {
  cachedFfmpegBin = undefined;
}

export function getActiveFfmpegCount(): number {
  return activeChildren.size;
}

export async function disposeActiveFfmpegProcesses(): Promise<void> {
  // Reject queued WebM waiters immediately
  while (webmWaiters.length > 0) {
    const w = webmWaiters.shift()!;
    clearTimeout(w.timer);
    w.reject(new Error("FFmpeg pool disposed"));
  }

  const running = Array.from(activeChildren);
  if (running.length === 0) return;

  await Promise.all(
    running.map(
      (child) =>
        new Promise<void>((resolve) => {
          if (child.exitCode !== null || child.signalCode !== null) {
            activeChildren.delete(child);
            resolve();
            return;
          }
          const done = () => {
            clearTimeout(timer);
            activeChildren.delete(child);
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

const DEFAULT_REMUX_PROBE_SIZE_BYTES = 1_048_576; // 1 MB (reduces FFmpeg default 5 MB probe latency)
const DEFAULT_REMUX_ANALYZE_DURATION_US = 1_200_000; // 1.2s (reduces FFmpeg default 5s analyze latency)
const DEFAULT_REMUX_RECONNECT_DELAY_MAX_SEC = 2;

const ALLOWED_REMUX_DEMUXERS = new Set([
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

export interface LiveRemuxParams {
  inputUrl: string;
  /** Short-lived scoped HMAC token bound to `tg:raw:${chatId}:${msgId}` (never the raw global secret). */
  internalToken: string;
  startSeconds: number;
  /** Explicit validated FFmpeg input demuxer name (e.g. "matroska", "avi", "mpegts", "flv", "asf", "mov"). */
  inputFormat?: string;
  isHevc?: boolean;
  signal?: AbortSignal;
  /** Optional overrides for tests or custom tuning. */
  ffmpegBin?: string;
  customArgs?: string[];
  maxConcurrent?: number;
  startupTimeoutMs?: number;
  timeoutMs?: number;
  probeSizeBytes?: number;
  analyzeDurationUs?: number;
  reconnectDelayMaxSec?: number;
  flushPackets?: boolean;
}

/**
 * Zero-video-transcode live remuxer (MKV / WebM / AVI / TS -> fragmented MP4 for iOS AVPlayer).
 * Reads via localhost HTTP Range backed by SparseVideoCache so seeking `-ss` jumps directly
 * to the target byte range without downloading earlier parts of a 2GB+ file.
 */
export function spawnLiveFmp4Remux(params: LiveRemuxParams): Readable {
  // Check abort BEFORE consuming a concurrency slot or spawning a child process
  if (params.signal?.aborted) {
    throw new DOMException("Aborted", "AbortError");
  }

  if (!isLoopbackHttpUrl(params.inputUrl)) {
    throw makeStatusError(400, "Remux inputUrl must be a loopback http:// URL");
  }
  if (typeof params.internalToken !== "string" || /[\r\n\0]/.test(params.internalToken)) {
    throw makeStatusError(400, "Invalid internalToken for remux");
  }
  if (
    params.inputFormat !== undefined &&
    !ALLOWED_REMUX_DEMUXERS.has(params.inputFormat)
  ) {
    throw makeStatusError(415, `Disallowed remux input format: ${params.inputFormat}`);
  }

  const bin = params.ffmpegBin ?? resolveFfmpegPath();
  if (!bin) {
    throw makeStatusError(503, "服务端尚未安装 ffmpeg，暂时无法重封装该非 MP4 视频容器");
  }

  const maxConcurrent =
    typeof params.maxConcurrent === "number" && params.maxConcurrent > 0
      ? Math.trunc(params.maxConcurrent)
      : getDefaultMaxRemux();
  if (activeRemuxCount >= maxConcurrent) {
    throw makeStatusError(
      429,
      `视频实时重封装并发已达上限（${maxConcurrent} 路），请稍后重试`
    );
  }

  const args: string[] = params.customArgs
    ? [...params.customArgs]
    : (() => {
        const probeSizeBytes =
          typeof params.probeSizeBytes === "number" &&
          Number.isFinite(params.probeSizeBytes) &&
          params.probeSizeBytes > 0
            ? Math.trunc(params.probeSizeBytes)
            : DEFAULT_REMUX_PROBE_SIZE_BYTES;
        const analyzeDurationUs =
          typeof params.analyzeDurationUs === "number" &&
          Number.isFinite(params.analyzeDurationUs) &&
          params.analyzeDurationUs > 0
            ? Math.trunc(params.analyzeDurationUs)
            : DEFAULT_REMUX_ANALYZE_DURATION_US;
        const reconnectDelayMaxSec =
          typeof params.reconnectDelayMaxSec === "number" &&
          Number.isFinite(params.reconnectDelayMaxSec) &&
          params.reconnectDelayMaxSec >= 0
            ? Math.trunc(params.reconnectDelayMaxSec)
            : DEFAULT_REMUX_RECONNECT_DELAY_MAX_SEC;
        const flushPackets = params.flushPackets !== false;

        const list: string[] = [
          "-nostdin",
          "-hide_banner",
          "-loglevel",
          "error",
          "-protocol_whitelist",
          "http,tcp",
          "-fflags",
          "+genpts+discardcorrupt",
          "-probesize",
          String(probeSizeBytes),
          "-analyzeduration",
          String(analyzeDurationUs),
        ];

        if (params.inputFormat) {
          list.push("-f", params.inputFormat);
        }

        if (Number.isFinite(params.startSeconds) && params.startSeconds > 0.05) {
          list.push("-ss", params.startSeconds.toFixed(3));
        }

        list.push(
          "-headers",
          `x-relay-internal-token: ${params.internalToken}\r\n`,
          "-reconnect",
          "1",
          "-reconnect_streamed",
          "1",
          "-reconnect_delay_max",
          String(reconnectDelayMaxSec),
          "-i",
          params.inputUrl,
          "-map",
          "0:v:0",
          "-map",
          "0:a:0?",
          "-sn",
          "-dn",
          "-c:v",
          "copy"
        );

        if (params.isHevc) {
          list.push("-tag:v", "hvc1");
        }

        list.push(
          "-c:a",
          "aac",
          "-ac",
          "2",
          "-b:a",
          "192k",
          "-movflags",
          "+frag_keyframe+empty_moov+default_base_moof"
        );

        if (flushPackets) {
          list.push("-flush_packets", "1");
        }

        list.push("-f", "mp4", "pipe:1");
        return list;
      })();

  activeRemuxCount += 1;
  let slotReleased = false;
  const releaseSlot = () => {
    if (slotReleased) return;
    slotReleased = true;
    activeRemuxCount = Math.max(0, activeRemuxCount - 1);
  };

  let child: ChildProcess;
  try {
    child = spawn(bin, args, {
      stdio: ["ignore", "pipe", "pipe"],
      windowsHide: true,
    });
  } catch (err) {
    releaseSlot();
    throw err;
  }

  activeChildren.add(child);

  let stderrTail = "";
  child.stderr?.on("data", (chunk: Buffer) => {
    stderrTail = (stderrTail + chunk.toString("utf8")).slice(-800);
  });

  let intentionalKill = false;
  let sawFirstByte = false;
  let stdoutEnded = false;
  let childExited = false;
  let childExitCode: number | null = null;
  let childExitSignal: NodeJS.Signals | null = null;
  let startupTimer: NodeJS.Timeout | null = null;
  let lifetimeTimer: NodeJS.Timeout | null = null;

  const clearTimers = () => {
    if (startupTimer) {
      clearTimeout(startupTimer);
      startupTimer = null;
    }
    if (lifetimeTimer) {
      clearTimeout(lifetimeTimer);
      lifetimeTimer = null;
    }
  };

  const stdout = child.stdout!;
  const out = new PassThrough();

  const killChild = (isIntentional: boolean) => {
    if (isIntentional) {
      intentionalKill = true;
    }
    clearTimers();
    killChildForcefully(child);
  };

  const finishIfClean = () => {
    if (stdoutEnded && childExited && !out.destroyed && !out.writableEnded) {
      if (!intentionalKill && (childExitCode !== 0 || childExitSignal !== null)) {
        const detail = stderrTail.trim();
        out.destroy(
          new Error(
            `ffmpeg remux exited (code=${childExitCode ?? "null"}, signal=${childExitSignal ?? "none"})${detail ? `: ${detail}` : ""}`
          )
        );
      } else {
        out.end();
      }
    }
  };

  const onAbort = () => {
    killChild(true);
    out.destroy();
  };

  if (params.signal) {
    params.signal.addEventListener("abort", onAbort, { once: true });
  }

  const startupTimeoutMs =
    typeof params.startupTimeoutMs === "number" && params.startupTimeoutMs > 0
      ? params.startupTimeoutMs
      : DEFAULT_REMUX_STARTUP_TIMEOUT_MS;
  startupTimer = setTimeout(() => {
    startupTimer = null;
    if (!sawFirstByte) {
      killChild(false);
      out.destroy(new Error(`ffmpeg remux timed out waiting for first byte (${startupTimeoutMs}ms)`));
    }
  }, startupTimeoutMs);

  const lifetimeMs =
    typeof params.timeoutMs === "number" && params.timeoutMs > 0
      ? params.timeoutMs
      : DEFAULT_REMUX_MAX_LIFETIME_MS;
  lifetimeTimer = setTimeout(() => {
    lifetimeTimer = null;
    killChild(false);
    out.destroy(new Error(`ffmpeg remux exceeded maximum duration (${lifetimeMs}ms)`));
  }, lifetimeMs);
  lifetimeTimer.unref?.();

  stdout.on("data", (chunk: Buffer) => {
    if (!sawFirstByte && chunk.length > 0) {
      sawFirstByte = true;
      if (startupTimer) {
        clearTimeout(startupTimer);
        startupTimer = null;
      }
    }
  });

  stdout.on("end", () => {
    stdoutEnded = true;
    finishIfClean();
  });

  stdout.on("error", (err) => {
    if (!out.destroyed) {
      out.destroy(err);
    }
  });

  // Pipe without auto-ending `out` so a non-zero exit / signal kill ALWAYS propagates an error before EOF
  stdout.pipe(out, { end: false });

  out.on("close", () => {
    clearTimers();
    if (params.signal) {
      params.signal.removeEventListener("abort", onAbort);
    }
    if (!childExited) {
      killChild(true);
    } else {
      activeChildren.delete(child);
      releaseSlot();
    }
  });

  child.on("exit", (code, sig) => {
    childExited = true;
    childExitCode = code;
    childExitSignal = sig;
    clearTimers();
    if (params.signal) {
      params.signal.removeEventListener("abort", onAbort);
    }
    activeChildren.delete(child);
    releaseSlot();
    if (!intentionalKill && (code !== 0 || sig !== null)) {
      const detail = stderrTail.trim();
      out.destroy(
        new Error(
          `ffmpeg remux exited (code=${code ?? "null"}, signal=${sig ?? "none"})${detail ? `: ${detail}` : ""}`
        )
      );
      return;
    }
    finishIfClean();
  });

  child.on("error", (err) => {
    childExited = true;
    clearTimers();
    if (params.signal) {
      params.signal.removeEventListener("abort", onAbort);
    }
    activeChildren.delete(child);
    releaseSlot();
    out.destroy(err);
  });

  return out;
}

export interface ConvertWebmOptions {
  timeoutMs?: number;
  signal?: AbortSignal;
  ffmpegBin?: string;
  customArgs?: (inPath: string, outPath: string) => string[];
  maxConcurrent?: number;
  queueWaitMs?: number;
  tmpDir?: string;
}

async function acquireWebmSlot(
  maxConcurrent: number,
  queueWaitMs: number,
  signal?: AbortSignal
): Promise<boolean> {
  if (signal?.aborted) return false;
  if (activeWebmCount < maxConcurrent) {
    activeWebmCount += 1;
    return true;
  }
  if (webmWaiters.length >= MAX_WEBM_QUEUE_DEPTH) {
    return false;
  }

  return new Promise<boolean>((resolve) => {
    const entry = {
      resolve: () => {
        if (signal) signal.removeEventListener("abort", onAbort);
        activeWebmCount += 1;
        resolve(true);
      },
      reject: () => {
        if (signal) signal.removeEventListener("abort", onAbort);
        resolve(false);
      },
      timer: setTimeout(() => {
        const idx = webmWaiters.indexOf(entry);
        if (idx !== -1) webmWaiters.splice(idx, 1);
        if (signal) signal.removeEventListener("abort", onAbort);
        resolve(false);
      }, queueWaitMs),
    };
    entry.timer.unref?.();

    const onAbort = () => {
      clearTimeout(entry.timer);
      const idx = webmWaiters.indexOf(entry);
      if (idx !== -1) webmWaiters.splice(idx, 1);
      resolve(false);
    };
    if (signal) {
      signal.addEventListener("abort", onAbort, { once: true });
    }
    webmWaiters.push(entry);
  });
}

function releaseWebmSlot(): void {
  activeWebmCount = Math.max(0, activeWebmCount - 1);
  const next = webmWaiters.shift();
  if (next) {
    clearTimeout(next.timer);
    next.resolve();
  }
}

/**
 * Converts a small WebM video sticker / animation buffer to a faststart MP4 buffer for native iOS playback.
 * Bounded by concurrency semaphore, execution timeout, and abort signal.
 */
export async function convertSmallWebmToMp4(
  webmBytes: Buffer,
  options?: ConvertWebmOptions
): Promise<Buffer | null> {
  if (options?.signal?.aborted) return null;
  const bin = options?.ffmpegBin ?? resolveFfmpegPath();
  if (!bin) return null;

  const maxConcurrent =
    typeof options?.maxConcurrent === "number" && options.maxConcurrent > 0
      ? Math.trunc(options.maxConcurrent)
      : getDefaultMaxWebm();
  const queueWaitMs =
    typeof options?.queueWaitMs === "number" && options.queueWaitMs > 0
      ? options.queueWaitMs
      : DEFAULT_WEBM_QUEUE_WAIT_MS;
  const timeoutMs =
    typeof options?.timeoutMs === "number" && options.timeoutMs > 0
      ? options.timeoutMs
      : DEFAULT_WEBM_TIMEOUT_MS;

  const acquired = await acquireWebmSlot(maxConcurrent, queueWaitMs, options?.signal);
  if (!acquired) return null;

  const id = crypto.randomUUID();
  const baseTmpDir = options?.tmpDir || os.tmpdir();
  const inPath = path.join(baseTmpDir, `relay-tg-${id}.webm`);
  const outPath = path.join(baseTmpDir, `relay-tg-${id}.mp4`);
  try {
    if (options?.tmpDir) {
      await fs.promises.mkdir(baseTmpDir, { recursive: true, mode: 0o700 });
    }
    await fs.promises.writeFile(inPath, webmBytes, { mode: 0o600 });
    if (options?.signal?.aborted) return null;

    const args = options?.customArgs
      ? options.customArgs(inPath, outPath)
      : [
          "-nostdin",
          "-hide_banner",
          "-loglevel",
          "error",
          "-y",
          "-i",
          inPath,
          "-an",
          "-vf",
          "scale=trunc(iw/2)*2:trunc(ih/2)*2",
          "-c:v",
          "libx264",
          "-pix_fmt",
          "yuv420p",
          "-preset",
          "ultrafast",
          "-crf",
          "25",
          "-movflags",
          "+faststart",
          outPath,
        ];

    await new Promise<void>((resolve, reject) => {
      if (options?.signal?.aborted) {
        reject(new DOMException("Aborted", "AbortError"));
        return;
      }

      const child = spawn(bin, args, { stdio: "ignore", windowsHide: true });
      activeChildren.add(child);
      let settled = false;

      const finish = (err?: Error) => {
        if (settled) return;
        settled = true;
        clearTimeout(timer);
        if (options?.signal) {
          options.signal.removeEventListener("abort", onAbort);
        }
        activeChildren.delete(child);
        if (err) reject(err);
        else resolve();
      };

      const onAbort = () => {
        killChildForcefully(child);
        finish(new DOMException("Aborted", "AbortError"));
      };
      if (options?.signal) {
        options.signal.addEventListener("abort", onAbort, { once: true });
      }

      const timer = setTimeout(() => {
        killChildForcefully(child);
        finish(new Error(`ffmpeg webm transcode timed out (${timeoutMs}ms)`));
      }, timeoutMs);
      timer.unref?.();

      child.on("exit", (code, sig) => {
        if (code === 0 && sig === null) {
          finish();
        } else {
          finish(new Error(`ffmpeg webm exit (code=${code ?? "null"}, signal=${sig ?? "none"})`));
        }
      });
      child.on("error", (err) => finish(err));
    });

    return await fs.promises.readFile(outPath);
  } catch {
    return null;
  } finally {
    fs.rmSync(inPath, { force: true });
    fs.rmSync(outPath, { force: true });
    releaseWebmSlot();
  }
}
