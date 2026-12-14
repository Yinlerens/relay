import { spawn, spawnSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import crypto from "node:crypto";
import { Readable } from "node:stream";

let cachedFfmpegBin: string | null | undefined;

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

export interface LiveRemuxParams {
  inputUrl: string;
  internalToken: string;
  startSeconds: number;
  isHevc?: boolean;
  signal?: AbortSignal;
}

/**
 * Zero-video-transcode live remuxer (MKV / WebM / AVI / TS -> fragmented MP4 for iOS AVPlayer).
 * Reads via localhost HTTP Range backed by SparseVideoCache so seeking `-ss` jumps directly
 * to the target byte range without downloading earlier parts of a 2GB+ file.
 */
export function spawnLiveFmp4Remux(params: LiveRemuxParams): Readable {
  const bin = resolveFfmpegPath();
  if (!bin) {
    const err = new Error("服务端尚未安装 ffmpeg，暂时无法重封装该非 MP4 视频容器") as Error & {
      statusCode?: number;
    };
    err.statusCode = 503;
    throw err;
  }

  const args: string[] = [
    "-nostdin",
    "-hide_banner",
    "-loglevel",
    "error",
    "-fflags",
    "+genpts+discardcorrupt",
  ];

  if (Number.isFinite(params.startSeconds) && params.startSeconds > 0.05) {
    args.push("-ss", params.startSeconds.toFixed(3));
  }

  args.push(
    "-headers",
    `x-relay-internal-token: ${params.internalToken}\r\n`,
    "-reconnect",
    "1",
    "-reconnect_streamed",
    "1",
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
    args.push("-tag:v", "hvc1");
  }

  args.push(
    "-c:a",
    "aac",
    "-ac",
    "2",
    "-b:a",
    "192k",
    "-movflags",
    "+frag_keyframe+empty_moov+default_base_moof",
    "-f",
    "mp4",
    "pipe:1"
  );

  const child = spawn(bin, args, {
    stdio: ["ignore", "pipe", "pipe"],
  });

  let stderrTail = "";
  child.stderr?.on("data", (chunk: Buffer) => {
    stderrTail = (stderrTail + chunk.toString("utf8")).slice(-800);
  });

  let killed = false;
  const killChild = () => {
    if (killed) return;
    killed = true;
    try {
      child.kill("SIGKILL");
    } catch {
      // ignore
    }
  };

  if (params.signal) {
    if (params.signal.aborted) {
      killChild();
    } else {
      params.signal.addEventListener("abort", killChild, { once: true });
    }
  }

  const out = child.stdout!;
  out.on("close", () => {
    if (params.signal) {
      params.signal.removeEventListener("abort", killChild);
    }
    killChild();
  });

  child.on("exit", (code) => {
    if (code && code !== 0 && !killed) {
      out.destroy(new Error(`ffmpeg remux exited (${code}): ${stderrTail.trim()}`));
    }
  });

  child.on("error", (err) => {
    out.destroy(err);
  });

  return out;
}

/**
 * Converts a small WebM video sticker / animation buffer to a faststart MP4 buffer for native iOS playback.
 */
export async function convertSmallWebmToMp4(webmBytes: Buffer): Promise<Buffer | null> {
  const bin = resolveFfmpegPath();
  if (!bin) return null;

  const id = crypto.randomUUID();
  const inPath = path.join(os.tmpdir(), `relay-tg-${id}.webm`);
  const outPath = path.join(os.tmpdir(), `relay-tg-${id}.mp4`);
  try {
    await fs.promises.writeFile(inPath, webmBytes);
    await new Promise<void>((resolve, reject) => {
      const child = spawn(
        bin,
        [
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
        ],
        { stdio: "ignore" }
      );
      child.on("exit", (code) =>
        code === 0 ? resolve() : reject(new Error(`ffmpeg exit ${code}`))
      );
      child.on("error", reject);
    });
    return await fs.promises.readFile(outPath);
  } catch {
    return null;
  } finally {
    fs.rmSync(inPath, { force: true });
    fs.rmSync(outPath, { force: true });
  }
}
