import crypto from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import type { Readable } from "node:stream";
import {
  Dialog,
  InputMedia,
  TelegramClient,
  Thumbnail,
  tl,
} from "@mtcute/node";
import type {
  ForumTopic,
  Message,
  MessageMedia,
  Peer,
  RawDocument,
  User,
} from "@mtcute/node";
import type { SessionManager } from "../acp/manager.js";
import { signScopedToken } from "../auth.js";
import type { AppConfig } from "../config.js";
import {
  convertSmallWebmToMp4,
  disposeActiveFfmpegProcesses,
  resolveFfmpegPath,
  spawnLiveFmp4Remux,
} from "./remux.js";
import {
  parseHttpByteRange,
  SPARSE_BLOCK_SIZE,
  SparseVideoCache,
  type SparseFileDescriptor,
} from "./sparse-cache.js";
import {
  StoryboardManager,
  type StoryboardManagerOptions,
  type StoryboardVideoSource,
} from "./storyboard.js";
import type {
  TgAuthState,
  TgBinaryAsset,
  TgBridgeLike,
  TgDialogSummary,
  TgDialogsResponse,
  TgDiscussionResponse,
  TgFolder,
  TgForumTopic,
  TgHistoryResponse,
  TgInlineButton,
  TgMediaInfo,
  TgMessageSummary,
  TgPeerKind,
  TgRangeStreamHandle,
  TgReactionCount,
  TgReplyHeader,
  TgSharedMediaFilter,
  TgStatus,
  TgStoryboardManifest,
  TgStreamDescriptor,
  TgTextEntity,
  TgUserSummary,
} from "./types.js";

// Official open-source Telegram Desktop public API credentials as fallback if user leaves custom fields blank.
const DEFAULT_PUBLIC_API_ID = 2040;
const DEFAULT_PUBLIC_API_HASH = "b18441a1ff607e10a989891a5462e627";

const DEFAULT_SMALL_MEDIA_MAX_BYTES = 30 * 1024 * 1024; // 30 MB hard limit even when fileSize is missing/0
const DEFAULT_THUMBS_MAX_BYTES = 256 * 1024 * 1024; // 256 MB LRU quota for thumbs/avatars/small media
const DEFAULT_TARGET_CACHE_MAX_ENTRIES = 500;
const DEFAULT_TARGET_CACHE_TTL_MS = 30 * 60_000;
const TG_RAW_SCOPED_TOKEN_TTL_SEC = 7200; // 2h short-lived per-video token aligned with remux max lifetime
const MAX_FILE_MIGRATIONS = 3;
const MAX_CLUSTER_RECREATES = 2;
const MAX_SPARSE_FETCH_ATTEMPTS = 8;
const MAX_RESTORE_RETRY_ATTEMPTS = 5;
const SEARCH_PEER_CONCURRENCY = 5;

const VIDEO_EXT_SET = new Set([
  ".mp4",
  ".m4v",
  ".mov",
  ".mkv",
  ".webm",
  ".avi",
  ".ts",
  ".m2ts",
  ".flv",
  ".wmv",
]);

const REMUX_EXT_SET = new Set([
  ".mkv",
  ".webm",
  ".avi",
  ".ts",
  ".m2ts",
  ".flv",
  ".wmv",
]);

const REMUX_MIME_SET = new Set([
  "video/x-matroska",
  "video/webm",
  "video/mp2t",
  "video/x-msvideo",
  "video/avi",
  "video/x-flv",
  "video/x-ms-wmv",
]);

export interface StoredTgCredentials {
  apiId: number;
  apiHash: string;
}

export interface TgBridgeOptions {
  clientFactory?: (
    creds: StoredTgCredentials,
    sessionPath: string,
    poolSize: number
  ) => TelegramClient;
  thumbsMaxBytes?: number;
  targetCacheMaxEntries?: number;
  targetCacheTtlMs?: number;
  smallMediaMaxBytes?: number;
  restoreRetryBaseMs?: number;
  remuxSpawner?: typeof spawnLiveFmp4Remux;
  storyboardManagerOptions?: Partial<Omit<StoryboardManagerOptions, "storyboardsDir">>;
}

interface ResolvedMediaTarget {
  cacheKey: string;
  dcId: number;
  fileSize: number;
  mimeType: string;
  fileName: string;
  isHevc: boolean;
  needsRemux: boolean;
  duration: number | null;
  location: tl.TypeInputFileLocation;
}

interface CachedTargetEntry {
  target: ResolvedMediaTarget;
  cachedAt: number;
}

function httpError(statusCode: number, message: string): Error & { statusCode: number } {
  const err = new Error(message) as Error & { statusCode: number };
  err.statusCode = statusCode;
  return err;
}

const AUTH_REVOKED_PATTERNS = [
  "AUTH_KEY_UNREGISTERED",
  "AUTH_KEY_INVALID",
  "AUTH_KEY_DUPLICATED",
  "AUTH_KEY_PERM_EMPTY",
  "SESSION_REVOKED",
  "SESSION_EXPIRED",
  "USER_DEACTIVATED",
  "USER_DEACTIVATED_BAN",
  "ACTIVE_USER_REQUIRED",
];

export function isTgAuthRevokedError(err: unknown): boolean {
  if (!err) return false;
  if (tl.RpcError.is(err)) {
    if (err.code === 401) return true;
    return AUTH_REVOKED_PATTERNS.some((code) => err.text === code || err.text.includes(code));
  }
  const msg = err instanceof Error ? err.message : String(err);
  return AUTH_REVOKED_PATTERNS.some((code) => msg.includes(code));
}

function writeFileAtomicSync(filePath: string, content: string, mode = 0o600): void {
  fs.mkdirSync(path.dirname(filePath), { recursive: true });
  const tmpPath = `${filePath}.${process.pid}.${crypto.randomBytes(4).toString("hex")}.tmp`;
  try {
    fs.writeFileSync(tmpPath, content, { encoding: "utf8", mode });
    try {
      fs.chmodSync(tmpPath, mode);
    } catch {
      // ignore on platforms without POSIX chmod
    }
    fs.renameSync(tmpPath, filePath);
    try {
      fs.chmodSync(filePath, mode);
    } catch {
      // ignore
    }
  } catch (err) {
    try {
      fs.rmSync(tmpPath, { force: true });
    } catch {
      // ignore
    }
    throw err;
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

async function mapWithConcurrency<T, R>(
  items: readonly T[],
  concurrency: number,
  worker: (item: T) => Promise<R>
): Promise<R[]> {
  if (items.length === 0) return [];
  const results = new Array<R>(items.length);
  let nextIdx = 0;
  const workerCount = Math.min(Math.max(1, concurrency), items.length);
  await Promise.all(
    Array.from({ length: workerCount }, async () => {
      while (true) {
        const idx = nextIdx++;
        if (idx >= items.length) break;
        results[idx] = await worker(items[idx]!);
      }
    })
  );
  return results;
}

function extractTitleText(title: string | tl.RawTextWithEntities | undefined | null): string {
  if (!title) return "";
  if (typeof title === "string") return title;
  if (typeof title === "object" && "text" in title && typeof title.text === "string") {
    return title.text;
  }
  return String(title);
}

function detectPeerKind(peer: Peer): TgPeerKind {
  if (peer.type === "user") {
    return peer.isBot ? "bot" : "user";
  }
  if (peer.chatType === "channel") return "channel";
  if (peer.chatType === "supergroup" || peer.chatType === "gigagroup" || peer.chatType === "monoforum") {
    return "supergroup";
  }
  return "group";
}

function peerDisplayName(peer: Peer): string {
  if (peer.type === "user") {
    if (peer.isSelf) return "收藏夹 (Saved Messages)";
    const full = [peer.firstName, peer.lastName].filter(Boolean).join(" ").trim();
    return full || peer.username || `User ${peer.id}`;
  }
  return peer.title || peer.username || `Chat ${peer.id}`;
}

function classifyPlayableVideo(
  mimeType: string | null,
  fileName: string | null,
  codec: string | null,
  isNativeVideoType: boolean
): { isPlayableVideo: boolean; needsRemux: boolean; isHevc: boolean } {
  const cleanMime = (mimeType || "").toLowerCase().trim();
  const ext = fileName ? path.extname(fileName).toLowerCase() : "";
  const isVideoMime = cleanMime.startsWith("video/");
  const isVideoExt = VIDEO_EXT_SET.has(ext);
  const isPlayableVideo = isNativeVideoType || isVideoMime || isVideoExt;

  const needsRemux =
    isPlayableVideo &&
    (REMUX_EXT_SET.has(ext) ||
      REMUX_MIME_SET.has(cleanMime) ||
      (cleanMime !== "" &&
        !cleanMime.includes("mp4") &&
        !cleanMime.includes("quicktime") &&
        !cleanMime.includes("m4v") &&
        ext !== ".mp4" &&
        ext !== ".mov" &&
        ext !== ".m4v"));

  const lowerCodec = (codec || "").toLowerCase();
  const lowerName = (fileName || "").toLowerCase();
  const isHevc =
    lowerCodec.includes("hev") ||
    lowerCodec.includes("hvc") ||
    lowerCodec.includes("265") ||
    /\b(hevc|x265|h\.?265)\b/i.test(lowerName);

  return { isPlayableVideo, needsRemux, isHevc };
}

function extractDocumentVideoAttributes(rawDoc: tl.RawDocument | undefined): {
  duration: number | null;
  width: number | null;
  height: number | null;
  codec: string | null;
} {
  const attrs = rawDoc && Array.isArray(rawDoc.attributes) ? rawDoc.attributes : [];
  const videoAttr = attrs.find(
    (a): a is tl.RawDocumentAttributeVideo => a._ === "documentAttributeVideo"
  );
  if (!videoAttr) {
    return { duration: null, width: null, height: null, codec: null };
  }
  return {
    duration:
      typeof videoAttr.duration === "number" &&
      Number.isFinite(videoAttr.duration) &&
      videoAttr.duration > 0
        ? videoAttr.duration
        : null,
    width:
      typeof videoAttr.w === "number" && Number.isFinite(videoAttr.w) && videoAttr.w > 0
        ? videoAttr.w
        : null,
    height:
      typeof videoAttr.h === "number" && Number.isFinite(videoAttr.h) && videoAttr.h > 0
        ? videoAttr.h
        : null,
    codec:
      typeof videoAttr.videoCodec === "string" && videoAttr.videoCodec.trim()
        ? videoAttr.videoCodec.trim()
        : null,
  };
}

function mapSharedFilter(filter: TgSharedMediaFilter | undefined): tl.TypeMessagesFilter {
  switch (filter) {
    case "videos":
      return { _: "inputMessagesFilterVideo" };
    case "photos":
      return { _: "inputMessagesFilterPhotos" };
    case "files":
      return { _: "inputMessagesFilterDocument" };
    case "urls":
      return { _: "inputMessagesFilterUrl" };
    case "music":
      return { _: "inputMessagesFilterMusic" };
    case "voice":
      return { _: "inputMessagesFilterVoice" };
    default:
      return { _: "inputMessagesFilterEmpty" };
  }
}

const ASF_HEADER_MAGIC = Buffer.from([
  0x30, 0x26, 0xb2, 0x75, 0x8e, 0x66, 0xcf, 0x11,
  0xa6, 0xd9, 0x00, 0xaa, 0x00, 0x62, 0xce, 0x6c,
]);

const MP4_BOX_TYPES = new Set(["ftyp", "moov", "mdat", "free", "skip", "wide", "pnot"]);

/**
 * Inspects the initial bytes of a Telegram document and returns the matching
 * safe FFmpeg demuxer name, or `null` for text playlists (e.g. `#EXTM3U`, `ffconcat`,
 * DASH XML) and unrecognized/non-video containers.
 */
export function detectAllowedVideoContainerFormat(head: Buffer): string | null {
  if (!head || head.length < 4) return null;

  // Explicitly reject text/playlist formats (with optional UTF-8 BOM / leading whitespace)
  let textStart = 0;
  if (head.length >= 3 && head[0] === 0xef && head[1] === 0xbb && head[2] === 0xbf) {
    textStart = 3;
  }
  while (
    textStart < head.length &&
    textStart < 64 &&
    (head[textStart] === 0x20 ||
      head[textStart] === 0x09 ||
      head[textStart] === 0x0a ||
      head[textStart] === 0x0d)
  ) {
    textStart++;
  }
  const asciiPrefix = head
    .subarray(textStart, Math.min(head.length, textStart + 32))
    .toString("ascii")
    .toLowerCase();
  if (
    asciiPrefix.startsWith("#extm3u") ||
    asciiPrefix.startsWith("#ext") ||
    asciiPrefix.startsWith("ffconcat") ||
    asciiPrefix.startsWith("<?xml") ||
    asciiPrefix.startsWith("<mpd") ||
    asciiPrefix.startsWith("<html") ||
    asciiPrefix.startsWith("<!doctype")
  ) {
    return null;
  }

  // Matroska / WebM (EBML header: 1A 45 DF A3)
  if (head[0] === 0x1a && head[1] === 0x45 && head[2] === 0xdf && head[3] === 0xa3) {
    return "matroska";
  }

  // MP4 / MOV / M4V (ISO BMFF box type at offset 4..8)
  if (head.length >= 8) {
    const boxType = head.subarray(4, 8).toString("ascii");
    if (MP4_BOX_TYPES.has(boxType)) {
      return "mov";
    }
  }

  // AVI (RIFF....AVI )
  if (
    head.length >= 12 &&
    head.subarray(0, 4).toString("ascii") === "RIFF" &&
    head.subarray(8, 12).toString("ascii") === "AVI "
  ) {
    return "avi";
  }

  // FLV (FLV\x01)
  if (
    head[0] === 0x46 &&
    head[1] === 0x4c &&
    head[2] === 0x56 &&
    head[3] === 0x01
  ) {
    return "flv";
  }

  // ASF / WMV (16-byte GUID)
  if (head.length >= 16 && head.subarray(0, 16).equals(ASF_HEADER_MAGIC)) {
    return "asf";
  }

  // MPEG-TS (188-byte sync packets starting with 0x47)
  if (head[0] === 0x47 && (head.length < 189 || head[188] === 0x47)) {
    return "mpegts";
  }

  // Blu-ray M2TS (192-byte packets: 4-byte timestamp + 0x47 sync byte)
  if (head.length >= 197 && head[4] === 0x47 && head[196] === 0x47) {
    return "mpegts";
  }

  return null;
}

export class TgBridge implements TgBridgeLike {
  private readonly tgDir: string;
  private readonly thumbsDir: string;
  private readonly storyboardsDir: string;
  private readonly tmpDir: string;
  private readonly credsPath: string;
  private readonly sessionPath: string;
  private readonly enabled: boolean;
  private readonly downloadPoolSize: number;
  private readonly backgroundFillEnabled: boolean;
  private readonly backgroundFillMaxBytes: number;
  private readonly sparseCache: SparseVideoCache;
  private readonly storyboardManager: StoryboardManager;
  private readonly thumbsMaxBytes: number;
  private readonly targetCacheMaxEntries: number;
  private readonly targetCacheTtlMs: number;
  private readonly smallMediaMaxBytes: number;
  private readonly restoreRetryBaseMs: number;
  private readonly clientFactory?: TgBridgeOptions["clientFactory"];
  private readonly remuxSpawner: typeof spawnLiveFmp4Remux;

  private client: TelegramClient | null = null;
  private ensureClientPromise: Promise<TelegramClient> | null = null;
  private restoreInFlight: Promise<void> | null = null;
  private restoreRetryTimer: NodeJS.Timeout | null = null;
  private restoreRetryAttempt = 0;
  private closed = false;

  private creds: StoredTgCredentials | null = null;
  private state: TgAuthState = "unconfigured";
  private me: TgUserSummary | null = null;
  private lastError: string | null = null;

  private qrUrl: string | null = null;
  private qrExpiresAt: number | null = null;
  private qrAbort: AbortController | null = null;
  private qrAuthPromise: Promise<void> | null = null;

  private pendingPhone: string | null = null;
  private pendingPhoneCodeHash: string | null = null;
  private passwordHint: string | null = null;
  private qrPasswordWaiter: {
    resolve: (pw: string) => void;
    reject: (err: Error) => void;
  } | null = null;

  private cachedFolders: tl.RawDialogFilter[] = [];
  private cachedDialogs: Dialog[] = [];
  private lastDialogsFetchedAt = 0;
  private dialogsFetchInFlight: Promise<void> | null = null;
  private readonly targetCache = new Map<string, CachedTargetEntry>();
  private readonly refreshInFlight = new Map<string, Promise<ResolvedMediaTarget>>();
  private readonly smallMediaInFlight = new Map<string, Promise<TgBinaryAsset | null>>();
  private readonly avatarInFlight = new Map<number, Promise<TgBinaryAsset | null>>();
  private thumbsCacheBytes = 0;
  private thumbsCleanupInFlight = false;

  constructor(
    private readonly config: AppConfig,
    private readonly manager: SessionManager,
    private readonly internalMcpToken: string,
    private readonly getBaseUrl: () => string,
    options?: TgBridgeOptions
  ) {
    this.tgDir = config.tgDir || path.join(config.dataDir, "tg");
    this.thumbsDir = path.join(this.tgDir, "thumbs");
    this.storyboardsDir = path.join(this.tgDir, "storyboards");
    this.tmpDir = path.join(this.tgDir, "tmp");
    this.credsPath = path.join(this.tgDir, "credentials.json");
    this.sessionPath = path.join(this.tgDir, "session.sqlite");
    this.enabled = config.tgEnabled !== false;
    this.downloadPoolSize = config.tgDownloadPoolSize ?? 12;
    this.backgroundFillEnabled = config.tgBackgroundFillEnabled !== false;
    this.backgroundFillMaxBytes =
      config.tgBackgroundFillMaxBytes ?? 2 * 1024 * 1024 * 1024;
    this.thumbsMaxBytes = options?.thumbsMaxBytes ?? DEFAULT_THUMBS_MAX_BYTES;
    this.targetCacheMaxEntries = options?.targetCacheMaxEntries ?? DEFAULT_TARGET_CACHE_MAX_ENTRIES;
    this.targetCacheTtlMs = options?.targetCacheTtlMs ?? DEFAULT_TARGET_CACHE_TTL_MS;
    this.smallMediaMaxBytes = options?.smallMediaMaxBytes ?? DEFAULT_SMALL_MEDIA_MAX_BYTES;
    this.restoreRetryBaseMs = options?.restoreRetryBaseMs ?? 3_000;
    this.clientFactory = options?.clientFactory;
    this.remuxSpawner = options?.remuxSpawner ?? spawnLiveFmp4Remux;

    fs.mkdirSync(this.tgDir, { recursive: true, mode: 0o700 });
    fs.mkdirSync(this.thumbsDir, { recursive: true, mode: 0o700 });
    fs.mkdirSync(this.storyboardsDir, { recursive: true, mode: 0o700 });
    fs.mkdirSync(this.tmpDir, { recursive: true, mode: 0o700 });
    for (const dir of [this.tgDir, this.thumbsDir, this.storyboardsDir, this.tmpDir]) {
      try {
        fs.chmodSync(dir, 0o700);
      } catch {
        // ignore on platforms without POSIX chmod (e.g. Windows)
      }
    }
    try {
      for (const stale of fs.readdirSync(this.tmpDir)) {
        fs.rmSync(path.join(this.tmpDir, stale), { force: true });
      }
    } catch {
      // ignore
    }

    this.sparseCache = new SparseVideoCache({
      cacheDir: this.tgDir,
      maxBytes: config.tgCacheMaxBytes ?? 40 * 1024 * 1024 * 1024,
      streamWorkers: this.downloadPoolSize,
      backgroundFillMaxFileBytes: this.backgroundFillMaxBytes,
    });
    this.storyboardManager = new StoryboardManager({
      storyboardsDir: this.storyboardsDir,
      maxBytes: config.tgStoryboardCacheMaxBytes,
      shouldYieldToPlayback: () => this.sparseCache.isForegroundBusy(),
      waitForPlaybackIdle: (sig) => this.sparseCache.waitForForegroundIdle(sig),
      ...(options?.storyboardManagerOptions ?? {}),
    });
    this.thumbsCacheBytes = this.measureThumbsDirSync();

    this.creds = this.loadStoredCredentials();
    this.state = this.enabled
      ? this.creds
        ? "logged_out"
        : "unconfigured"
      : "unconfigured";
  }

  private measureThumbsDirSync(): number {
    let total = 0;
    try {
      for (const name of fs.readdirSync(this.thumbsDir)) {
        const full = path.join(this.thumbsDir, name);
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

  private async enforceThumbsQuota(): Promise<void> {
    if (this.thumbsCleanupInFlight || this.thumbsCacheBytes <= this.thumbsMaxBytes) {
      return;
    }
    this.thumbsCleanupInFlight = true;
    try {
      const names = await fs.promises.readdir(this.thumbsDir);
      const files: Array<{ name: string; fullPath: string; size: number; mtimeMs: number }> = [];
      let total = 0;
      for (const name of names) {
        const fullPath = path.join(this.thumbsDir, name);
        if (name.endsWith(".tmp")) {
          await fs.promises.rm(fullPath, { force: true }).catch(() => {});
          continue;
        }
        try {
          const st = await fs.promises.stat(fullPath);
          if (st.isFile()) {
            total += st.size;
            files.push({ name, fullPath, size: st.size, mtimeMs: st.mtimeMs });
          }
        } catch {
          // ignore
        }
      }

      if (total > this.thumbsMaxBytes) {
        const targetBytes = Math.floor(this.thumbsMaxBytes * 0.85);
        files.sort((a, b) => a.mtimeMs - b.mtimeMs);
        const removed = new Set<string>();
        for (const f of files) {
          if (total <= targetBytes) break;
          if (removed.has(f.name)) continue;
          await fs.promises.rm(f.fullPath, { force: true }).catch(() => {});
          removed.add(f.name);
          total = Math.max(0, total - f.size);

          // Also remove paired .bin / .mime file to avoid dangling cache entries
          if (f.name.endsWith(".bin")) {
            const pairName = `${f.name.slice(0, -4)}.mime`;
            const pair = files.find((x) => x.name === pairName);
            if (pair && !removed.has(pair.name)) {
              await fs.promises.rm(pair.fullPath, { force: true }).catch(() => {});
              removed.add(pair.name);
              total = Math.max(0, total - pair.size);
            }
          } else if (f.name.endsWith(".mime")) {
            const pairName = `${f.name.slice(0, -5)}.bin`;
            const pair = files.find((x) => x.name === pairName);
            if (pair && !removed.has(pair.name)) {
              await fs.promises.rm(pair.fullPath, { force: true }).catch(() => {});
              removed.add(pair.name);
              total = Math.max(0, total - pair.size);
            }
          }
        }
      }
      this.thumbsCacheBytes = total;
    } catch {
      // ignore
    } finally {
      this.thumbsCleanupInFlight = false;
    }
  }

  private clearRestoreRetryTimer(): void {
    if (this.restoreRetryTimer) {
      clearTimeout(this.restoreRetryTimer);
      this.restoreRetryTimer = null;
    }
  }

  private chmodSessionFiles(): void {
    for (const suffix of ["", "-wal", "-shm"]) {
      const p = `${this.sessionPath}${suffix}`;
      try {
        if (fs.existsSync(p)) {
          fs.chmodSync(p, 0o600);
        }
      } catch {
        // ignore on platforms without POSIX chmod
      }
    }
  }

  private getCachedTarget(mapKey: string): ResolvedMediaTarget | undefined {
    const entry = this.targetCache.get(mapKey);
    if (!entry) return undefined;
    if (Date.now() - entry.cachedAt > this.targetCacheTtlMs) {
      this.targetCache.delete(mapKey);
      return undefined;
    }
    // Refresh LRU position
    this.targetCache.delete(mapKey);
    this.targetCache.set(mapKey, entry);
    return entry.target;
  }

  private setCachedTarget(mapKey: string, target: ResolvedMediaTarget): void {
    if (this.targetCache.has(mapKey)) {
      this.targetCache.delete(mapKey);
    }
    this.targetCache.set(mapKey, { target, cachedAt: Date.now() });
    while (this.targetCache.size > this.targetCacheMaxEntries) {
      const oldestKey = this.targetCache.keys().next().value;
      if (oldestKey === undefined) break;
      this.targetCache.delete(oldestKey);
    }
  }

  private loadStoredCredentials(): StoredTgCredentials | null {
    const envId = Number.parseInt(process.env.TG_API_ID || "", 10);
    const envHash = (process.env.TG_API_HASH || "").trim();
    if (Number.isFinite(envId) && envId > 0 && envHash.length >= 16) {
      return { apiId: envId, apiHash: envHash };
    }
    try {
      if (fs.existsSync(this.credsPath)) {
        const parsed = JSON.parse(fs.readFileSync(this.credsPath, "utf8")) as StoredTgCredentials;
        if (
          parsed &&
          typeof parsed.apiId === "number" &&
          parsed.apiId > 0 &&
          typeof parsed.apiHash === "string" &&
          parsed.apiHash.trim().length >= 16
        ) {
          return { apiId: parsed.apiId, apiHash: parsed.apiHash.trim() };
        }
      }
    } catch {
      // ignore corrupted credentials file
    }
    return null;
  }

  private saveCredentials(creds: StoredTgCredentials): void {
    this.creds = creds;
    writeFileAtomicSync(this.credsPath, JSON.stringify(creds, null, 2), 0o600);
  }

  warmup(): void {
    if (!this.enabled || this.closed) return;
    if (!this.creds && !fs.existsSync(this.sessionPath)) return;
    void this.restoreExistingSession().catch((err) => {
      this.lastError = err instanceof Error ? err.message : String(err);
    });
  }

  async restoreExistingSession(): Promise<void> {
    if (this.closed || this.state === "ready") return;
    if (!fs.existsSync(this.sessionPath)) {
      return;
    }
    if (this.restoreInFlight) {
      return this.restoreInFlight;
    }

    this.restoreInFlight = (async () => {
      this.clearRestoreRetryTimer();
      if (!this.creds) {
        this.saveCredentials({
          apiId: DEFAULT_PUBLIC_API_ID,
          apiHash: DEFAULT_PUBLIC_API_HASH,
        });
      }
      this.state = "connecting";
      this.emitStatus();
      const client = await this.ensureClient();
      try {
        const me = await client.getMe();
        this.restoreRetryAttempt = 0;
        await this.onAuthorized(me);
      } catch (err) {
        if (this.closed) return;
        const msg = err instanceof Error ? err.message : String(err);
        this.lastError = msg;
        if (isTgAuthRevokedError(err)) {
          this.restoreRetryAttempt = 0;
          this.me = null;
          this.state = "logged_out";
          this.emitStatus();
        } else {
          // Transient network/connection error: preserve session file and retry with exponential backoff
          this.state = "error";
          this.emitStatus();
          if (this.restoreRetryAttempt < MAX_RESTORE_RETRY_ATTEMPTS) {
            const delayMs = Math.min(
              60_000,
              this.restoreRetryBaseMs * 2 ** this.restoreRetryAttempt
            );
            this.restoreRetryAttempt += 1;
            this.restoreRetryTimer = setTimeout(() => {
              this.restoreRetryTimer = null;
              if (!this.closed && this.state === "error") {
                void this.restoreExistingSession().catch(() => {});
              }
            }, delayMs);
            this.restoreRetryTimer.unref?.();
          }
        }
      }
    })().finally(() => {
      this.restoreInFlight = null;
    });

    return this.restoreInFlight;
  }

  private async ensureClient(forceRecreate = false): Promise<TelegramClient> {
    if (!this.enabled) {
      throw httpError(503, "Telegram 模块未启用");
    }
    if (this.closed) {
      throw httpError(503, "Telegram 模块已关闭");
    }
    if (!this.creds) {
      this.saveCredentials({
        apiId: DEFAULT_PUBLIC_API_ID,
        apiHash: DEFAULT_PUBLIC_API_HASH,
      });
    }
    if (this.client && !forceRecreate) {
      return this.client;
    }
    if (!forceRecreate && this.ensureClientPromise) {
      return this.ensureClientPromise;
    }
    if (forceRecreate && this.ensureClientPromise) {
      await this.ensureClientPromise.catch(() => {});
    }

    const createTask = (async (): Promise<TelegramClient> => {
      if (this.client && !forceRecreate) {
        return this.client;
      }
      if (this.client) {
        const old = this.client;
        this.client = null;
        try {
          await old.destroy();
        } catch {
          // ignore
        }
      }

      const poolSize = this.downloadPoolSize;
      const client = this.clientFactory
        ? this.clientFactory(this.creds!, this.sessionPath, poolSize)
        : new TelegramClient({
            apiId: this.creds!.apiId,
            apiHash: this.creds!.apiHash,
            storage: this.sessionPath,
            initConnectionOptions: {
              deviceModel: "Relay Cloud Hub",
              systemVersion: "Linux ARM64",
              appVersion: "1.0.29",
              langCode: "zh-hans",
              systemLangCode: "zh-hans",
            },
            network: {
              connectionCount: (kind) => {
                if (kind === "main") return 0;
                if (kind === "download") return poolSize;
                if (kind === "downloadSmall") return 4;
                if (kind === "upload") return 4;
                return 2;
              },
              inactivityTimeout: 15 * 60_000,
            },
          });

      if (this.closed) {
        try {
          await client.destroy();
        } catch {
          // ignore
        }
        throw httpError(503, "Telegram 模块已关闭");
      }

      this.bindRealtimeUpdates(client);
      this.client = client;
      this.chmodSessionFiles();
      return client;
    })();

    this.ensureClientPromise = createTask;
    try {
      return await createTask;
    } finally {
      if (this.ensureClientPromise === createTask) {
        this.ensureClientPromise = null;
      }
    }
  }

  private bindRealtimeUpdates(client: TelegramClient): void {
    client.onError.add((err) => {
      if (this.closed) return;
      this.lastError = err.message;
      if (isTgAuthRevokedError(err)) {
        this.clearRestoreRetryTimer();
        this.me = null;
        this.cachedDialogs = [];
        this.cachedFolders = [];
        this.targetCache.clear();
        this.state = "logged_out";
        this.emitStatus();
      } else if (this.state !== "ready") {
        this.emitStatus();
      }
    });

    client.onNewMessage.add((msg) => {
      if (this.state !== "ready") return;
      const summary = this.serializeMessage(msg, new Map());
      this.lastDialogsFetchedAt = 0; // mark dialog order dirty for next full fetch
      this.manager.emitExternal("tg_new_message", "", {
        chatId: summary.chatId,
        message: summary,
      });
    });

    client.onEditMessage.add((msg) => {
      if (this.state !== "ready") return;
      const summary = this.serializeMessage(msg, new Map());
      this.targetCache.delete(`${summary.chatId}:${summary.id}`);
      this.manager.emitExternal("tg_edit_message", "", {
        chatId: summary.chatId,
        message: summary,
      });
    });

    client.onDeleteMessage.add((upd) => {
      if (this.state !== "ready") return;
      this.manager.emitExternal("tg_delete_messages", "", {
        chatId: upd.channelId ? -1000000000000 - upd.channelId : null,
        messageIds: upd.messageIds,
      });
    });
  }

  private async onAuthorized(user: User): Promise<void> {
    this.clearRestoreRetryTimer();
    this.restoreRetryAttempt = 0;
    this.me = {
      id: user.id,
      firstName: user.firstName || "Telegram User",
      lastName: user.lastName || null,
      username: user.username || null,
      phone: user.raw.phone || null,
      isPremium: Boolean(user.isPremium),
      avatarUrl: `/api/tg/avatar/${user.id}`,
    };
    this.qrUrl = null;
    this.qrExpiresAt = null;
    this.pendingPhone = null;
    this.pendingPhoneCodeHash = null;
    this.passwordHint = null;
    this.lastError = null;
    this.state = "ready";
    try {
      await this.client?.startUpdatesLoop();
    } catch {
      // updates loop may already be running
    }
    this.chmodSessionFiles();
    this.emitStatus();
  }

  private requireReadyClient(): TelegramClient {
    if (!this.client || this.state !== "ready") {
      throw httpError(401, "Telegram 尚未登录，请先在 TG 页完成登录授权");
    }
    return this.client;
  }

  private emitStatus(): void {
    this.manager.emitExternal("tg_status", "", {
      status: this.getStatus(),
    });
  }

  getStatus(): TgStatus {
    return {
      enabled: this.enabled,
      state: this.state,
      hasCredentials: Boolean(this.creds),
      apiId: this.creds?.apiId ?? null,
      qrUrl: this.qrUrl,
      qrExpiresAt: this.qrExpiresAt,
      phoneHint: this.pendingPhone,
      passwordHint: this.passwordHint,
      user: this.me,
      downloadPoolSize: this.downloadPoolSize,
      cacheBytesUsed:
        this.sparseCache.usedBytes + this.thumbsCacheBytes + this.storyboardManager.usedBytes,
      cacheQuotaBytes: this.sparseCache.quotaBytes,
      activeStreams: this.sparseCache.activeStreams,
      ffmpegAvailable: Boolean(resolveFfmpegPath()),
      lastError: this.lastError,
    };
  }

  async configureCredentials(apiId?: number, apiHash?: string): Promise<TgStatus> {
    const resolvedId =
      typeof apiId === "number" && Number.isFinite(apiId) && apiId > 0
        ? Math.trunc(apiId)
        : DEFAULT_PUBLIC_API_ID;
    const resolvedHash =
      typeof apiHash === "string" && apiHash.trim().length >= 16
        ? apiHash.trim()
        : DEFAULT_PUBLIC_API_HASH;

    const changed =
      !this.creds ||
      this.creds.apiId !== resolvedId ||
      this.creds.apiHash !== resolvedHash;

    this.saveCredentials({ apiId: resolvedId, apiHash: resolvedHash });
    if (changed && this.state !== "ready") {
      await this.ensureClient(true);
      this.state = "logged_out";
      this.lastError = null;
    }
    this.emitStatus();
    return this.getStatus();
  }

  async startQrLogin(): Promise<TgStatus> {
    if (this.state === "ready") return this.getStatus();
    this.clearRestoreRetryTimer();
    this.cancelPendingQr();

    const client = await this.ensureClient();
    const abort = new AbortController();
    this.qrAbort = abort;
    this.lastError = null;
    this.state = "qr_waiting";

    const firstUrlReady = new Promise<void>((resolve) => {
      const timer = setTimeout(resolve, 4000);
      timer.unref?.();
      const authTask = client
        .signInQr({
          abortSignal: abort.signal,
          onUrlUpdated: (url, expires) => {
            this.qrUrl = url;
            this.qrExpiresAt = expires.getTime();
            if (this.state !== "password_required") {
              this.state = "qr_waiting";
            }
            this.emitStatus();
            clearTimeout(timer);
            resolve();
          },
          onQrScanned: () => {
            this.state = "qr_scanned";
            this.emitStatus();
          },
          password: async () => {
            try {
              this.passwordHint = await client.getPasswordHint();
            } catch {
              this.passwordHint = null;
            }
            this.state = "password_required";
            this.qrUrl = null;
            this.emitStatus();
            return await new Promise<string>((resPw, rejPw) => {
              this.qrPasswordWaiter = { resolve: resPw, reject: rejPw };
            });
          },
        })
        .then(async (user) => {
          await this.onAuthorized(user);
        })
        .catch((err: unknown) => {
          if (abort.signal.aborted) return;
          this.lastError = err instanceof Error ? err.message : String(err);
          this.state = "error";
          this.emitStatus();
          clearTimeout(timer);
          resolve();
        })
        .finally(() => {
          if (this.qrAuthPromise === authTask) {
            this.qrAuthPromise = null;
          }
        });
      this.qrAuthPromise = authTask;
    });

    await firstUrlReady;
    return this.getStatus();
  }

  private cancelPendingQr(): void {
    if (this.qrAbort) {
      this.qrAbort.abort();
      this.qrAbort = null;
    }
    if (this.qrPasswordWaiter) {
      this.qrPasswordWaiter.reject(new Error("Cancelled"));
      this.qrPasswordWaiter = null;
    }
    this.qrAuthPromise = null;
    this.qrUrl = null;
    this.qrExpiresAt = null;
  }

  async sendPhoneCode(phone: string): Promise<TgStatus> {
    const cleanPhone = phone.trim();
    if (!cleanPhone) {
      throw httpError(400, "请输入带国际区号的手机号（例如 +86... 或 +1...）");
    }
    this.clearRestoreRetryTimer();
    this.cancelPendingQr();
    const client = await this.ensureClient();
    this.lastError = null;

    try {
      const res = await client.sendCode({ phone: cleanPhone });
      if ("type" in res && res.type === "user") {
        await this.onAuthorized(res);
        return this.getStatus();
      }
      const sent = res as { phoneCodeHash: string };
      this.pendingPhone = cleanPhone;
      this.pendingPhoneCodeHash = sent.phoneCodeHash;
      this.state = "code_sent";
      this.emitStatus();
      return this.getStatus();
    } catch (err) {
      this.lastError = err instanceof Error ? err.message : String(err);
      this.emitStatus();
      throw httpError(400, `发送验证码失败：${this.lastError}`);
    }
  }

  async submitPhoneCode(code: string): Promise<TgStatus> {
    const cleanCode = code.trim().replace(/\s+/g, "");
    if (!cleanCode) {
      throw httpError(400, "请输入收到的 Telegram 验证码");
    }
    if (!this.pendingPhone || !this.pendingPhoneCodeHash) {
      throw httpError(400, "请先发送手机号验证码");
    }
    const client = await this.ensureClient();
    this.lastError = null;

    try {
      const user = await client.signIn({
        phone: this.pendingPhone,
        phoneCodeHash: this.pendingPhoneCodeHash,
        phoneCode: cleanCode,
      });
      await this.onAuthorized(user);
      return this.getStatus();
    } catch (err: unknown) {
      const msg = err instanceof Error ? err.message : String(err);
      if (
        (tl.RpcError.is(err) && err.is("SESSION_PASSWORD_NEEDED")) ||
        msg.includes("SESSION_PASSWORD_NEEDED") ||
        (typeof err === "object" &&
          err !== null &&
          err.constructor?.name === "SessionPasswordNeededError")
      ) {
        try {
          this.passwordHint = await client.getPasswordHint();
        } catch {
          this.passwordHint = null;
        }
        this.state = "password_required";
        this.emitStatus();
        return this.getStatus();
      }
      this.lastError = msg;
      this.emitStatus();
      throw httpError(400, `验证码登录失败：${msg}`);
    }
  }

  async submitPassword(password: string): Promise<TgStatus> {
    if (!password) {
      throw httpError(400, "请输入两步验证（2FA）云密码");
    }
    const client = await this.ensureClient();
    this.lastError = null;

    if (this.qrPasswordWaiter) {
      const waiter = this.qrPasswordWaiter;
      const pendingAuth = this.qrAuthPromise;
      this.qrPasswordWaiter = null;
      waiter.resolve(password);
      if (pendingAuth) {
        let timer: NodeJS.Timeout | null = null;
        try {
          await Promise.race([
            pendingAuth,
            new Promise<void>((resolve) => {
              timer = setTimeout(resolve, 15_000);
              timer.unref?.();
            }),
          ]);
        } finally {
          if (timer) clearTimeout(timer);
        }
      }
      if (this.lastError) {
        throw httpError(400, `两步验证失败：${this.lastError}`);
      }
      return this.getStatus();
    }

    try {
      const user = await client.checkPassword(password);
      await this.onAuthorized(user);
      return this.getStatus();
    } catch (err) {
      this.lastError = err instanceof Error ? err.message : String(err);
      this.emitStatus();
      throw httpError(400, `两步验证密码错误：${this.lastError}`);
    }
  }

  async logout(): Promise<TgStatus> {
    this.clearRestoreRetryTimer();
    this.cancelPendingQr();

    // Terminate active video streams & live ffmpeg remuxes before clearing cached media
    this.sparseCache.abortAllActiveStreams();
    await disposeActiveFfmpegProcesses();

    if (this.client) {
      const old = this.client;
      this.client = null;
      try {
        if (this.state === "ready") {
          await old.logOut();
        }
      } catch {
        // ignore remote logout error
      }
      try {
        await old.destroy();
      } catch {
        // ignore
      }
    }
    this.me = null;
    this.cachedDialogs = [];
    this.cachedFolders = [];
    this.targetCache.clear();
    for (const suffix of ["", "-shm", "-wal"]) {
      fs.rmSync(`${this.sessionPath}${suffix}`, { force: true });
    }
    await this.sparseCache.clearAll().catch(() => {});
    await this.storyboardManager.clearAll().catch(() => {});
    try {
      for (const f of fs.readdirSync(this.thumbsDir)) {
        fs.rmSync(path.join(this.thumbsDir, f), { force: true });
      }
    } catch {
      // ignore
    }
    this.thumbsCacheBytes = 0;
    this.state = this.creds ? "logged_out" : "unconfigured";
    this.lastError = null;
    this.emitStatus();
    return this.getStatus();
  }

  async clearMediaCache(): Promise<{ clearedBytes: number; status: TgStatus }> {
    const sparseCleared = await this.sparseCache.clearAll();
    const storyboardCleared = await this.storyboardManager.clearAll();
    const thumbsCleared = this.thumbsCacheBytes;
    try {
      for (const f of fs.readdirSync(this.thumbsDir)) {
        fs.rmSync(path.join(this.thumbsDir, f), { force: true });
      }
    } catch {
      // ignore
    }
    this.thumbsCacheBytes = 0;
    this.emitStatus();
    return {
      clearedBytes: sparseCleared + storyboardCleared + thumbsCleared,
      status: this.getStatus(),
    };
  }

  // MARK: - Dialogs & Folders

  async getDialogs(opts?: { archived?: boolean; refresh?: boolean }): Promise<TgDialogsResponse> {
    if (this.state !== "ready") {
      return {
        status: this.getStatus(),
        folders: [],
        dialogs: [],
      };
    }
    const client = this.requireReadyClient();
    const now = Date.now();
    const needsRefresh =
      opts?.refresh || this.cachedDialogs.length === 0 || now - this.lastDialogsFetchedAt > 12_000;

    if (needsRefresh) {
      if (!this.dialogsFetchInFlight) {
        const task = (async () => {
          const [foldersRes, dialogsList] = await Promise.all([
            client.getFolders().catch(() => ({ filters: [] as tl.TypeDialogFilter[] })),
            (async () => {
              const out: Dialog[] = [];
              for await (const d of client.iterDialogs({
                limit: 180,
                archived: "keep",
                pinned: "include",
              })) {
                out.push(d);
              }
              return out;
            })(),
          ]);

          this.cachedFolders = foldersRes.filters.filter(
            (f): f is tl.RawDialogFilter => f._ === "dialogFilter"
          );
          this.cachedDialogs = dialogsList;
          this.lastDialogsFetchedAt = Date.now();
        })().finally(() => {
          if (this.dialogsFetchInFlight === task) {
            this.dialogsFetchInFlight = null;
          }
        });
        this.dialogsFetchInFlight = task;
      }
      await this.dialogsFetchInFlight;
    }

    const folderPredicates = this.cachedFolders.map((f) => ({
      folder: f,
      match: Dialog.filterFolder(f, false),
    }));

    const folderUnread = new Map<number, number>();
    const showArchived = Boolean(opts?.archived);
    const summaries: TgDialogSummary[] = [];

    for (const d of this.cachedDialogs) {
      const matchedFolders: number[] = [];
      for (const fp of folderPredicates) {
        try {
          if (fp.match(d)) {
            matchedFolders.push(fp.folder.id);
            if (d.unreadCount > 0) {
              folderUnread.set(fp.folder.id, (folderUnread.get(fp.folder.id) ?? 0) + 1);
            }
          }
        } catch {
          // ignore filter mismatch
        }
      }

      if (!showArchived && d.isArchived && matchedFolders.length === 0) {
        continue;
      }
      summaries.push(this.serializeDialog(d, matchedFolders));
    }

    const folders: TgFolder[] = this.cachedFolders.map((f) => ({
      id: f.id,
      title: extractTitleText(f.title) || `分组 ${f.id}`,
      emoticon: f.emoticon || null,
      unreadCount: folderUnread.get(f.id) ?? 0,
    }));

    return {
      status: this.getStatus(),
      folders,
      dialogs: summaries,
    };
  }

  async searchDialogs(query: string): Promise<TgDialogSummary[]> {
    const client = this.requireReadyClient();
    const q = query.trim();
    if (!q) return [];

    const qLower = q.toLowerCase();
    const results = new Map<number, TgDialogSummary>();

    for (const d of this.cachedDialogs) {
      const s = this.serializeDialog(d, []);
      if (
        s.title.toLowerCase().includes(qLower) ||
        (s.username && s.username.toLowerCase().includes(qLower))
      ) {
        results.set(s.chatId, s);
      }
    }

    try {
      const globalRes = await client.call({
        _: "contacts.search",
        q,
        limit: 20,
      });
      const peerIds = new Set<number>();
      for (const u of globalRes.users) {
        if (u._ === "user" && !results.has(u.id)) {
          peerIds.add(u.id);
        }
      }
      for (const c of globalRes.chats) {
        if (c._ === "channel" || c._ === "chat") {
          const markedId = c._ === "channel" ? -1000000000000 - c.id : -c.id;
          if (!results.has(markedId)) {
            peerIds.add(markedId);
          }
        }
      }
      const fetchedPeers = await mapWithConcurrency(
        Array.from(peerIds),
        SEARCH_PEER_CONCURRENCY,
        (peerId) => client.getPeer(peerId).catch(() => null)
      );
      for (const p of fetchedPeers) {
        if (!p || results.has(p.id)) continue;
        results.set(p.id, this.serializePeerAsDialog(p));
      }
    } catch {
      // ignore global search errors
    }

    return Array.from(results.values());
  }

  async getForumTopics(chatId: number): Promise<TgForumTopic[]> {
    const client = this.requireReadyClient();
    const page = await client.getForumTopics(chatId, { limit: 100 });
    return page.map((t: ForumTopic) => ({
      id: t.id,
      chatId,
      title: t.title,
      iconColor: t.iconColor ?? 0,
      iconEmoji: null,
      unreadCount: t.unreadCount,
      isPinned: t.isPinned,
      isClosed: t.isClosed,
      isGeneral: t.id === 1,
      lastMessage: t.lastMessage ? this.serializeMessage(t.lastMessage, new Map()) : null,
    }));
  }

  // MARK: - Chat History, Threads, Shared Media & Channel Comments

  async getHistory(
    chatId: number,
    opts?: {
      offsetId?: number;
      limit?: number;
      topicId?: number;
      query?: string;
      filter?: TgSharedMediaFilter;
    }
  ): Promise<TgHistoryResponse> {
    const client = this.requireReadyClient();
    const limit = Math.min(80, Math.max(1, opts?.limit ?? 40));
    const offsetId = opts?.offsetId && opts.offsetId > 0 ? opts.offsetId : 0;
    const hasSearchOrThread =
      Boolean(opts?.topicId) || Boolean(opts?.filter) || Boolean(opts?.query?.trim());

    let rawMessages: Message[];
    if (hasSearchOrThread) {
      const res = await client.searchMessages({
        chatId,
        query: opts?.query?.trim() || "",
        offset: offsetId || undefined,
        threadId: opts?.topicId,
        filter: mapSharedFilter(opts?.filter),
        limit,
      });
      rawMessages = Array.from(res);
    } else {
      const res = await client.getHistory(chatId, {
        limit,
        offset: offsetId ? { id: offsetId, date: 0 } : undefined,
      });
      rawMessages = Array.from(res);
    }

    const replyLookup = await this.hydrateReplyTargets(client, chatId, rawMessages);
    // Chronological ascending order (oldest -> newest) for natural chat bubble rendering
    const ordered = [...rawMessages].sort((a, b) => a.id - b.id);
    const messages = ordered.map((m) => this.serializeMessage(m, replyLookup));

    const cachedDialog = this.cachedDialogs.find((d) => d.peer.id === chatId);
    let dialogSummary: TgDialogSummary | null = cachedDialog
      ? this.serializeDialog(cachedDialog, [])
      : null;
    if (!dialogSummary) {
      const peer = await client.getPeer(chatId).catch(() => null);
      if (peer) dialogSummary = this.serializePeerAsDialog(peer);
    }

    return {
      chatId,
      dialog: dialogSummary,
      messages,
      hasMore: rawMessages.length >= limit,
    };
  }

  async getDiscussion(
    chatId: number,
    msgId: number,
    opts?: { offsetId?: number; limit?: number }
  ): Promise<TgDiscussionResponse> {
    const client = this.requireReadyClient();
    const root = await client.getDiscussionMessage({ chatId, message: msgId });
    if (!root) {
      throw httpError(404, "该频道消息未开启评论区");
    }
    const discChatId = root.chat.id;
    const limit = Math.min(80, Math.max(1, opts?.limit ?? 40));
    const res = await client.searchMessages({
      chatId: discChatId,
      threadId: root.id,
      offset: opts?.offsetId && opts.offsetId > 0 ? opts.offsetId : undefined,
      limit,
    });
    const rawComments = Array.from(res);
    const replyLookup = await this.hydrateReplyTargets(client, discChatId, [root, ...rawComments]);
    const comments = [...rawComments]
      .sort((a, b) => a.id - b.id)
      .map((m) => this.serializeMessage(m, replyLookup));

    return {
      discussionChatId: discChatId,
      rootMessageId: root.id,
      rootMessage: this.serializeMessage(root, replyLookup),
      comments,
      hasMore: rawComments.length >= limit,
    };
  }

  private async hydrateReplyTargets(
    client: TelegramClient,
    chatId: number,
    messages: Message[]
  ): Promise<Map<number, Message>> {
    const map = new Map<number, Message>();
    for (const m of messages) {
      map.set(m.id, m);
    }
    const missingIds = new Set<number>();
    for (const m of messages) {
      const repId = m.replyToMessage?.id;
      if (repId && !map.has(repId)) {
        missingIds.add(repId);
      }
    }
    if (missingIds.size > 0) {
      try {
        const fetched = await client.getMessages(
          chatId,
          Array.from(missingIds).slice(0, 35)
        );
        for (const item of fetched) {
          if (item) map.set(item.id, item);
        }
      } catch {
        // ignore missing reply fetch error
      }
    }
    return map;
  }

  // MARK: - Actions (Send, Upload, Edit, Delete, Forward, Bot Callback, Reactions, Read)

  async sendMessage(
    chatId: number,
    input: { text: string; replyToMsgId?: number; topicId?: number }
  ): Promise<TgMessageSummary> {
    const client = this.requireReadyClient();
    const text = input.text.trim();
    if (!text) {
      throw httpError(400, "消息内容不能为空");
    }
    const replyTo = input.replyToMsgId || input.topicId;
    const sent = await client.sendText(chatId, text, {
      ...(replyTo ? { replyTo } : {}),
    });
    const replyLookup = await this.hydrateReplyTargets(client, chatId, [sent]);
    return this.serializeMessage(sent, replyLookup);
  }

  async sendUploadedMedia(
    chatId: number,
    input: {
      diskPath: string;
      fileName: string;
      mimeType: string;
      caption?: string;
      replyToMsgId?: number;
      topicId?: number;
      asDocument?: boolean;
    }
  ): Promise<TgMessageSummary> {
    const client = this.requireReadyClient();
    const replyTo = input.replyToMsgId || input.topicId;
    const fileInput = `file:${input.diskPath}`;
    const mime = (input.mimeType || "application/octet-stream").toLowerCase();

    const media = input.asDocument
      ? InputMedia.document(fileInput, {
          fileName: input.fileName,
          caption: input.caption,
        })
      : mime.startsWith("image/") && !mime.includes("gif") && !mime.includes("webp")
        ? InputMedia.photo(fileInput, {
            caption: input.caption,
          })
        : mime.startsWith("video/")
          ? InputMedia.video(fileInput, {
              fileName: input.fileName,
              caption: input.caption,
              supportsStreaming: true,
            })
          : InputMedia.document(fileInput, {
              fileName: input.fileName,
              caption: input.caption,
            });

    const sent = await client.sendMedia(chatId, media, {
      ...(replyTo ? { replyTo } : {}),
    });
    const replyLookup = await this.hydrateReplyTargets(client, chatId, [sent]);
    return this.serializeMessage(sent, replyLookup);
  }

  async editMessage(chatId: number, msgId: number, text: string): Promise<TgMessageSummary> {
    const client = this.requireReadyClient();
    const edited = await client.editMessage({
      chatId,
      message: msgId,
      text,
    });
    const replyLookup = await this.hydrateReplyTargets(client, chatId, [edited]);
    return this.serializeMessage(edited, replyLookup);
  }

  async deleteMessages(chatId: number, msgIds: number[], revoke = true): Promise<void> {
    const client = this.requireReadyClient();
    if (!msgIds.length) return;
    await client.deleteMessagesById(chatId, msgIds, { revoke });
  }

  async forwardMessages(
    fromChatId: number,
    toChatId: number,
    msgIds: number[],
    topicId?: number
  ): Promise<TgMessageSummary[]> {
    const client = this.requireReadyClient();
    const forwarded = await client.forwardMessagesById({
      fromChatId,
      toChatId,
      messages: msgIds,
      ...(topicId ? { replyTo: topicId } : {}),
    });
    return forwarded.map((m) => this.serializeMessage(m, new Map()));
  }

  async clickInlineButton(
    chatId: number,
    msgId: number,
    callbackDataBase64: string
  ): Promise<{ message: string | null; isAlert: boolean; url: string | null }> {
    const client = this.requireReadyClient();
    const data = Buffer.from(callbackDataBase64, "base64");
    const ans = await client.getCallbackAnswer({
      chatId,
      message: msgId,
      data,
      timeout: 12_000,
    });
    return {
      message: ans.message ?? null,
      isAlert: Boolean(ans.alert),
      url: ans.url ?? null,
    };
  }

  async toggleReaction(
    chatId: number,
    msgId: number,
    emoji: string,
    chosen: boolean
  ): Promise<TgMessageSummary | null> {
    const client = this.requireReadyClient();
    const updated = await client.sendReaction({
      chatId,
      message: msgId,
      emoji: chosen ? null : emoji,
      shouldDispatch: true,
    });
    if (!updated) return null;
    const replyLookup = await this.hydrateReplyTargets(client, chatId, [updated]);
    return this.serializeMessage(updated, replyLookup);
  }

  async markRead(chatId: number, maxId?: number): Promise<void> {
    const client = this.requireReadyClient();
    await client.readHistory(chatId, {
      ...(maxId ? { maxId } : {}),
    });
  }

  // MARK: - Avatars & Small Media Disk-Cached Proxy

  private async downloadBoundedBuffer(
    client: TelegramClient,
    target: Parameters<TelegramClient["downloadAsBuffer"]>[0],
    maxBytes: number
  ): Promise<Buffer> {
    if (typeof client.downloadAsIterable === "function") {
      const ac = new AbortController();
      const chunks: Buffer[] = [];
      let total = 0;
      for await (const chunk of client.downloadAsIterable(target, { abortSignal: ac.signal })) {
        const buf = Buffer.isBuffer(chunk)
          ? chunk
          : Buffer.from(chunk.buffer, chunk.byteOffset, chunk.byteLength);
        total += buf.length;
        if (total > maxBytes) {
          ac.abort();
          throw httpError(413, "文件体积较大，请通过流式接口读取");
        }
        chunks.push(buf);
      }
      return Buffer.concat(chunks, total);
    }

    const buf = Buffer.from(await client.downloadAsBuffer(target));
    if (buf.length > maxBytes) {
      throw httpError(413, "文件体积较大，请通过流式接口读取");
    }
    return buf;
  }

  async getAvatar(peerId: number): Promise<TgBinaryAsset | null> {
    const existing = this.avatarInFlight.get(peerId);
    if (existing) return existing;

    const task = (async (): Promise<TgBinaryAsset | null> => {
      const client = this.requireReadyClient();
      const peer = await client.getPeer(peerId).catch(() => null);
      if (!peer || !peer.photo) return null;

      const cacheFile = path.join(
        this.thumbsDir,
        `avatar_${peerId}_${String(peer.photo.small.uniqueFileId).replace(/[^a-zA-Z0-9_-]/g, "").slice(-32)}.jpg`
      );
      if (fs.existsSync(cacheFile)) {
        try {
          const cached = await fs.promises.readFile(cacheFile);
          if (cached.length > 0) {
            return { bytes: cached, mimeType: "image/jpeg" };
          }
        } catch {
          // fall through to re-download
        }
      }

      try {
        const buf = await this.downloadBoundedBuffer(client, peer.photo.small, 8 * 1024 * 1024);
        if (buf.length > 0) {
          await writeFileAtomicAsync(cacheFile, buf);
          this.thumbsCacheBytes += buf.length;
          void this.enforceThumbsQuota();
          return { bytes: buf, mimeType: "image/jpeg" };
        }
      } catch {
        // ignore missing avatar
      }
      return null;
    })().finally(() => {
      if (this.avatarInFlight.get(peerId) === task) {
        this.avatarInFlight.delete(peerId);
      }
    });

    this.avatarInFlight.set(peerId, task);
    return task;
  }

  async getSmallMedia(
    chatId: number,
    msgId: number,
    opts?: { thumb?: boolean }
  ): Promise<TgBinaryAsset | null> {
    const wantThumb = Boolean(opts?.thumb);
    const cacheKey = `${wantThumb ? "thumb" : "media"}_${chatId}_${msgId}`;
    const inflight = this.smallMediaInFlight.get(cacheKey);
    if (inflight) return inflight;

    const task = (async (): Promise<TgBinaryAsset | null> => {
      const client = this.requireReadyClient();
      const [msg] = await client.getMessages(chatId, [msgId]);
      if (!msg || !msg.media) return null;
      const media = msg.media;

      const cachedBinPath = path.join(this.thumbsDir, `${cacheKey}.bin`);
      const cachedTypePath = path.join(this.thumbsDir, `${cacheKey}.mime`);

      if (fs.existsSync(cachedBinPath) && fs.existsSync(cachedTypePath)) {
        try {
          const [bytes, mimeType] = await Promise.all([
            fs.promises.readFile(cachedBinPath),
            fs.promises.readFile(cachedTypePath, "utf8"),
          ]);
          if (bytes.length > 0) {
            return {
              bytes,
              mimeType: mimeType.trim() || "image/jpeg",
              fileName:
                "fileName" in media && typeof media.fileName === "string"
                  ? media.fileName
                  : undefined,
            };
          }
        } catch {
          // treat corrupt cache entry as miss
        }
      }

      if (media.type === "photo") {
        const target = wantThumb
          ? media.getThumbnail(Thumbnail.THUMB_320x320_BOX) ??
            media.getThumbnail(Thumbnail.THUMB_800x800_BOX) ??
            media
          : media;
        const bytes = await this.downloadBoundedBuffer(client, target, this.smallMediaMaxBytes);
        await this.saveSmallCache(cachedBinPath, cachedTypePath, bytes, "image/jpeg");
        return { bytes, mimeType: "image/jpeg" };
      }

      if ("thumbnails" in media && Array.isArray(media.thumbnails)) {
        if (wantThumb) {
          const staticThumb =
            media.thumbnails.find(
              (t) =>
                !t.isVideo &&
                t.type !== Thumbnail.THUMB_OUTLINE &&
                t.type !== Thumbnail.THUMB_STRIP
            ) ??
            media.thumbnails.find((t) => !t.isVideo && t.type === Thumbnail.THUMB_STRIP) ??
            null;
          if (!staticThumb) return null;
          const bytes = await this.downloadBoundedBuffer(
            client,
            staticThumb,
            this.smallMediaMaxBytes
          );
          const mime = staticThumb.type === Thumbnail.THUMB_OUTLINE ? "image/svg+xml" : "image/jpeg";
          await this.saveSmallCache(cachedBinPath, cachedTypePath, bytes, mime);
          return { bytes, mimeType: mime };
        }

        // Full small media (sticker, voice, small document/photo)
        const doc = media as RawDocument;
        if (doc.fileSize && doc.fileSize > this.smallMediaMaxBytes) {
          // Large files must use the streaming / range endpoint
          throw httpError(413, "文件体积较大，请通过流式接口读取");
        }
        // Always stream-enforce byte cap even when doc.fileSize is missing or <= 0
        const rawBytes = await this.downloadBoundedBuffer(client, doc, this.smallMediaMaxBytes);
        let outBytes: Buffer = rawBytes;
        let outMime = doc.mimeType || "application/octet-stream";

        // Convert WebM video stickers seamlessly to MP4 so native iOS renders them without external codecs
        if (outMime === "video/webm" && rawBytes.length <= 2 * 1024 * 1024) {
          const converted = await convertSmallWebmToMp4(rawBytes, { tmpDir: this.tmpDir });
          if (converted && converted.length > 0) {
            outBytes = Buffer.from(converted);
            outMime = "video/mp4";
          }
        }

        await this.saveSmallCache(cachedBinPath, cachedTypePath, outBytes, outMime);
        return {
          bytes: outBytes,
          mimeType: outMime,
          fileName: doc.fileName || undefined,
        };
      }

      return null;
    })().finally(() => {
      if (this.smallMediaInFlight.get(cacheKey) === task) {
        this.smallMediaInFlight.delete(cacheKey);
      }
    });

    this.smallMediaInFlight.set(cacheKey, task);
    return task;
  }

  private async saveSmallCache(
    binPath: string,
    mimePath: string,
    bytes: Buffer,
    mime: string
  ): Promise<void> {
    if (bytes.length === 0 || bytes.length > 8 * 1024 * 1024) return;
    try {
      // Write bin atomically FIRST, then mime atomically SECOND so readers never observe half-written files
      await writeFileAtomicAsync(binPath, bytes);
      await writeFileAtomicAsync(mimePath, mime, "utf8");
      this.thumbsCacheBytes += bytes.length + Buffer.byteLength(mime, "utf8");
      void this.enforceThumbsQuota();
    } catch {
      // ignore cache write failure
    }
  }

  // MARK: - 500MB~2GB+ Multi-Connection Sparse Video Streaming & Zero-Copy Remuxing

  private async resolveVideoTarget(
    chatId: number,
    msgId: number,
    forceRefresh = false
  ): Promise<ResolvedMediaTarget> {
    const mapKey = `${chatId}:${msgId}`;
    if (!forceRefresh) {
      const hit = this.getCachedTarget(mapKey);
      if (hit) return hit;
    }

    const inflight = this.refreshInFlight.get(mapKey);
    if (inflight) return await inflight;

    const task = (async (): Promise<ResolvedMediaTarget> => {
      const client = this.requireReadyClient();
      const [msg] = await client.getMessages(chatId, [msgId]);
      if (!msg || !msg.media) {
        throw httpError(404, "未找到对应的 Telegram 视频或文件消息");
      }
      const media = msg.media;
      if (!("raw" in media) || media.raw._ !== "document") {
        throw httpError(400, "该消息不包含可流式读取的媒体文档");
      }

      const rawDoc = media.raw;
      const docWrap = media as RawDocument;
      const docVideoAttrs = extractDocumentVideoAttributes(rawDoc);
      const codec = (media.type === "video" ? media.codec : null) ?? docVideoAttrs.codec;
      const duration =
        (media.type === "video" ? media.duration ?? null : null) ?? docVideoAttrs.duration;
      const fileName =
        docWrap.fileName ||
        `tg_${Math.abs(chatId)}_${msgId}${media.type === "video" ? ".mp4" : ".bin"}`;
      const mimeType = docWrap.mimeType || "video/mp4";
      const fileSize = Number(rawDoc.size);
      if (!Number.isFinite(fileSize) || fileSize <= 0) {
        throw httpError(400, "无法获取视频文件大小");
      }

      const cls = classifyPlayableVideo(
        mimeType,
        fileName,
        codec,
        media.type === "video"
      );

      const location: tl.RawInputDocumentFileLocation = {
        _: "inputDocumentFileLocation",
        id: rawDoc.id,
        accessHash: rawDoc.accessHash,
        fileReference: rawDoc.fileReference,
        thumbSize: "",
      };

      const target: ResolvedMediaTarget = {
        cacheKey: `doc_${rawDoc.id.toString()}`,
        dcId: rawDoc.dcId,
        fileSize,
        mimeType: cls.isPlayableVideo && !cls.needsRemux ? "video/mp4" : mimeType,
        fileName,
        isHevc: cls.isHevc,
        needsRemux: cls.needsRemux,
        duration,
        location,
      };
      this.setCachedTarget(mapKey, target);
      return target;
    })();

    this.refreshInFlight.set(mapKey, task);
    try {
      return await task;
    } finally {
      this.refreshInFlight.delete(mapKey);
    }
  }

  private buildSparseDescriptor(
    chatId: number,
    msgId: number,
    initialTarget: ResolvedMediaTarget
  ): SparseFileDescriptor {
    let currentTarget = initialTarget;
    return {
      cacheKey: currentTarget.cacheKey,
      fileSize: currentTarget.fileSize,
      mimeType: currentTarget.mimeType,
      fileName: currentTarget.fileName,
      fetcher: async (_blockIndex, offset, limit, signal) => {
        const client = this.requireReadyClient();
        let refreshedOnce = false;
        let migrations = 0;
        let clusterRecreates = 0;

        for (let attempt = 0; attempt < MAX_SPARSE_FETCH_ATTEMPTS; attempt++) {
          try {
            const res = await client.call(
              {
                _: "upload.getFile",
                location: currentTarget.location,
                offset,
                limit,
              },
              {
                dcId: currentTarget.dcId,
                kind: "download",
                maxRetryCount: 4,
                floodSleepThreshold: 15_000,
                abortSignal: signal,
              }
            );
            if (res._ === "upload.file") {
              return res.bytes;
            }
            throw new Error(`Unexpected upload.getFile constructor: ${res._}`);
          } catch (err: unknown) {
            if (signal.aborted) throw err;
            if (tl.RpcError.is(err)) {
              if (err.is("FILE_MIGRATE_%d")) {
                migrations += 1;
                if (migrations > MAX_FILE_MIGRATIONS) {
                  throw new Error(`Exceeded FILE_MIGRATE retry limit (${MAX_FILE_MIGRATIONS})`);
                }
                currentTarget = { ...currentTarget, dcId: err.newDc };
                this.setCachedTarget(`${chatId}:${msgId}`, currentTarget);
                continue;
              }
              if (
                !refreshedOnce &&
                (err.text.startsWith("FILE_REFERENCE_") ||
                  err.is("FILEREF_UPGRADE_NEEDED"))
              ) {
                refreshedOnce = true;
                currentTarget = await this.resolveVideoTarget(chatId, msgId, true);
                continue;
              }
              if (err.is("MTPROTO_CLUSTER_INVALID")) {
                clusterRecreates += 1;
                if (clusterRecreates > MAX_CLUSTER_RECREATES) {
                  throw new Error(
                    `Exceeded MTPROTO_CLUSTER_INVALID retry limit (${MAX_CLUSTER_RECREATES})`
                  );
                }
                await client.recreateDc(currentTarget.dcId);
                continue;
              }
            }
            throw err;
          }
        }
        throw new Error(`Exceeded upload.getFile retry attempts (${MAX_SPARSE_FETCH_ATTEMPTS})`);
      },
    };
  }

  async getStreamDescriptor(chatId: number, msgId: number): Promise<TgStreamDescriptor> {
    const target = await this.resolveVideoTarget(chatId, msgId);
    return {
      cacheKey: target.cacheKey,
      fileSize: target.fileSize,
      mimeType: target.mimeType,
      fileName: target.fileName,
      isHevc: target.isHevc,
      needsRemux: target.needsRemux,
      duration: target.duration,
    };
  }

  async prewarmVideo(chatId: number, msgId: number): Promise<void> {
    const target = await this.resolveVideoTarget(chatId, msgId);
    const desc = this.buildSparseDescriptor(chatId, msgId, target);
    await this.sparseCache.prewarmHeadAndTail(desc);
    if (this.backgroundFillEnabled) {
      this.sparseCache.startBackgroundFill(desc, this.backgroundFillMaxBytes);
    }
  }

  async openRangeStream(
    chatId: number,
    msgId: number,
    rangeHeader: string | undefined,
    signal?: AbortSignal
  ): Promise<TgRangeStreamHandle> {
    const target = await this.resolveVideoTarget(chatId, msgId);
    const parsed = parseHttpByteRange(rangeHeader, target.fileSize);
    if (parsed.kind === "unsatisfiable") {
      const err = httpError(416, "Requested Range Not Satisfiable") as Error & {
        statusCode: number;
        totalSize?: number;
      };
      err.totalSize = target.fileSize;
      throw err;
    }

    const desc = this.buildSparseDescriptor(chatId, msgId, target);
    const stream = this.sparseCache.openRangeStream(
      desc,
      parsed.start,
      parsed.end,
      signal
    );

    if (
      this.backgroundFillEnabled &&
      parsed.end - parsed.start + 1 > SPARSE_BLOCK_SIZE
    ) {
      this.sparseCache.startBackgroundFill(desc, {
        maxBytes: this.backgroundFillMaxBytes,
        startBlock: Math.floor(parsed.start / SPARSE_BLOCK_SIZE),
      });
    }

    return {
      cacheKey: target.cacheKey,
      start: parsed.start,
      end: parsed.end,
      totalSize: target.fileSize,
      isPartial: parsed.isPartial,
      mimeType: target.mimeType,
      fileName: target.fileName,
      stream,
    };
  }

  async openRemuxStream(
    chatId: number,
    msgId: number,
    startSeconds: number,
    signal?: AbortSignal
  ): Promise<{ mimeType: string; stream: Readable }> {
    const target = await this.resolveVideoTarget(chatId, msgId);
    const desc = this.buildSparseDescriptor(chatId, msgId, target);

    // Fetch block 0 first and strictly validate binary video container magic bytes
    // before spawning FFmpeg (blocks #EXTM3U / HLS / concat / XML playlist SSRF payloads).
    const headBlock = await this.sparseCache.ensureBlock(desc, 0, signal);
    const inputFormat = detectAllowedVideoContainerFormat(headBlock);
    if (!inputFormat) {
      throw httpError(415, "不支持的视频容器格式（拒绝非二进制视频或播放列表文件）");
    }

    // Prewarm remaining head+tail blocks (MKV EBML header + Cues seek index) in background
    void this.sparseCache.prewarmHeadAndTail(desc);
    if (this.backgroundFillEnabled) {
      this.sparseCache.startBackgroundFill(desc, this.backgroundFillMaxBytes);
    }

    // Issue a per-video scoped HMAC token (2h TTL aligned with remux max lifetime)
    const scopedRawToken = signScopedToken(
      this.internalMcpToken,
      `tg:raw:${chatId}:${msgId}`,
      TG_RAW_SCOPED_TOKEN_TTL_SEC
    );
    const internalRawUrl = `${this.getBaseUrl()}/internal/tg/raw/${chatId}/${msgId}`;
    const stream = this.remuxSpawner({
      inputUrl: internalRawUrl,
      internalToken: scopedRawToken,
      startSeconds: Math.max(0, startSeconds || 0),
      inputFormat,
      isHevc: target.isHevc,
      signal,
    });

    return {
      mimeType: "video/mp4",
      stream,
    };
  }

  // MARK: - Storyboard Sprite Sheets & Fast Single-Frame Previews

  private async resolveStoryboardSource(
    chatId: number,
    msgId: number,
    target: ResolvedMediaTarget,
    signal?: AbortSignal
  ): Promise<StoryboardVideoSource | null> {
    const desc = this.buildSparseDescriptor(chatId, msgId, target);
    const headBlock = await this.sparseCache.ensureBlock(desc, 0, signal);
    const inputFormat = detectAllowedVideoContainerFormat(headBlock);
    if (!inputFormat) {
      return null;
    }

    // Ensure head+tail (moov / MKV Cues) are prewarmed so keyframe seeks hit RAM/SSD directly
    void this.sparseCache.prewarmHeadAndTail(desc);

    const localFilePath = this.sparseCache.getCachedFilePath(target.cacheKey);
    const scopedRawToken = signScopedToken(
      this.internalMcpToken,
      `tg:raw:${chatId}:${msgId}`,
      TG_RAW_SCOPED_TOKEN_TTL_SEC
    );
    const internalRawUrl = `${this.getBaseUrl()}/internal/tg/raw/${chatId}/${msgId}`;

    return {
      cacheKey: target.cacheKey,
      duration: target.duration,
      fileSize: target.fileSize,
      inputFormat,
      localFilePath,
      inputUrl: internalRawUrl,
      internalToken: scopedRawToken,
    };
  }

  async getStoryboardManifest(chatId: number, msgId: number): Promise<TgStoryboardManifest> {
    const target = await this.resolveVideoTarget(chatId, msgId);
    const sheetUrl = `/api/tg/storyboard/${chatId}/${msgId}/sheet.jpg`;
    return this.storyboardManager.getOrTriggerManifest({
      cacheKey: target.cacheKey,
      duration: target.duration,
      sheetUrl,
      resolveSource: () => this.resolveStoryboardSource(chatId, msgId, target),
    });
  }

  async getStoryboardSheet(chatId: number, msgId: number): Promise<TgBinaryAsset | null> {
    const target = await this.resolveVideoTarget(chatId, msgId);
    return this.storyboardManager.getSheet(target.cacheKey);
  }

  async getVideoFrame(
    chatId: number,
    msgId: number,
    timeSeconds: number,
    signal?: AbortSignal
  ): Promise<TgBinaryAsset | null> {
    const target = await this.resolveVideoTarget(chatId, msgId);
    return this.storyboardManager.getFrame({
      cacheKey: target.cacheKey,
      duration: target.duration,
      timeSeconds,
      resolveSource: () => this.resolveStoryboardSource(chatId, msgId, target, signal),
      signal,
    });
  }

  // MARK: - Serialization Helpers

  private serializePeerAsDialog(peer: Peer): TgDialogSummary {
    return {
      chatId: peer.id,
      peerType: detectPeerKind(peer),
      title: peerDisplayName(peer),
      username: peer.username || null,
      avatarUrl: peer.photo ? `/api/tg/avatar/${peer.id}` : null,
      isSelf: peer.type === "user" && peer.isSelf,
      isPinned: false,
      isMuted: false,
      isArchived: false,
      isForum: peer.type === "chat" && peer.isForum,
      isVerified: peer.isVerified,
      memberCount: peer.type === "chat" ? peer.membersCount : null,
      unreadCount: 0,
      unreadMentionsCount: 0,
      lastReadIngoingId: 0,
      lastReadOutgoingId: 0,
      draftText: null,
      folderIds: [],
      lastMessage: null,
      updatedAt: Date.now(),
    };
  }

  private serializeDialog(d: Dialog, folderIds: number[]): TgDialogSummary {
    const peer = d.peer;
    const lastMsg = d.lastMessage ? this.serializeMessage(d.lastMessage, new Map()) : null;
    return {
      chatId: peer.id,
      peerType: detectPeerKind(peer),
      title: peerDisplayName(peer),
      username: peer.username || null,
      avatarUrl: peer.photo ? `/api/tg/avatar/${peer.id}` : null,
      isSelf: peer.type === "user" && peer.isSelf,
      isPinned: d.isPinned,
      isMuted: Boolean(d.isMuted),
      isArchived: d.isArchived,
      isForum: peer.type === "chat" && peer.isForum,
      isVerified: peer.isVerified,
      memberCount: peer.type === "chat" ? peer.membersCount : null,
      unreadCount: d.unreadCount,
      unreadMentionsCount: d.unreadMentionsCount,
      lastReadIngoingId: d.lastReadIngoing,
      lastReadOutgoingId: d.lastReadOutgoing,
      draftText: d.draftMessage?.text || null,
      folderIds,
      lastMessage: lastMsg,
      updatedAt: lastMsg ? lastMsg.date : Date.now(),
    };
  }

  private serializeMessage(
    m: Message,
    replyLookup: Map<number, Message>
  ): TgMessageSummary {
    const chatId = m.chat.id;
    const sender = m.sender;
    const senderName = peerDisplayName(sender);
    const senderAvatarUrl = sender.photo ? `/api/tg/avatar/${sender.id}` : null;

    let forwardFromName: string | null = null;
    if (m.forward) {
      const fSender = m.forward.sender;
      forwardFromName =
        fSender.type === "anonymous" ? fSender.displayName : peerDisplayName(fSender);
    }

    let replyTo: TgReplyHeader | null = null;
    let topicId: number | null = null;
    if (m.replyToMessage) {
      const rep = m.replyToMessage;
      if (rep.isForumTopic) {
        topicId = rep.threadId ?? rep.id ?? null;
      }
      if (rep.id && (!rep.isForumTopic || rep.id !== topicId)) {
        const targetMsg = replyLookup.get(rep.id);
        let repSenderName: string | null = null;
        if (targetMsg) {
          repSenderName = peerDisplayName(targetMsg.sender);
        } else if (rep.sender) {
          repSenderName =
            rep.sender.type === "anonymous"
              ? rep.sender.displayName
              : peerDisplayName(rep.sender);
        }
        const previewText =
          targetMsg?.text ||
          (targetMsg?.media ? this.describeMediaShort(targetMsg.media) : null) ||
          rep.quoteText ||
          null;
        replyTo = {
          replyToMsgId: rep.id,
          replyToTopId: rep.threadId,
          senderName: repSenderName,
          previewText: previewText ? previewText.slice(0, 120) : null,
          quoteText: rep.isQuote && rep.quoteText ? rep.quoteText.slice(0, 160) : null,
          hasMedia: Boolean(targetMsg?.media ?? rep.media),
        };
      }
    }

    const entities: TgTextEntity[] = [];
    for (const ent of m.entities) {
      const mapped = this.serializeEntity(ent.raw);
      if (mapped) entities.push(mapped);
    }

    const inlineButtons: TgInlineButton[][] = [];
    if (m.raw._ === "message" && m.raw.replyMarkup?._ === "replyInlineMarkup") {
      for (const row of m.raw.replyMarkup.rows) {
        const outRow: TgInlineButton[] = [];
        for (const btn of row.buttons) {
          const bt = btn.type;
          if (bt._ === "inlineButtonTypeCallback") {
            outRow.push({
              text: btn.text,
              kind: "callback",
              callbackDataBase64: Buffer.from(bt.data).toString("base64"),
            });
          } else if (bt._ === "inlineButtonTypeUrl" || bt._ === "inlineButtonTypeUrlAuth") {
            outRow.push({
              text: btn.text,
              kind: "url",
              url: bt.url,
            });
          } else if (bt._ === "inlineButtonTypeWebView") {
            outRow.push({
              text: btn.text,
              kind: "webview",
              url: bt.url,
            });
          } else if (bt._ === "inlineButtonTypeSwitchInline") {
            outRow.push({
              text: btn.text,
              kind: "switch_inline",
            });
          } else {
            outRow.push({
              text: btn.text,
              kind: "other",
            });
          }
        }
        if (outRow.length > 0) inlineButtons.push(outRow);
      }
    }

    const reactions: TgReactionCount[] = [];
    if (m.reactions) {
      for (const rc of m.reactions.reactions) {
        if (typeof rc.emoji === "string" && rc.emoji.length > 0) {
          reactions.push({
            emoji: rc.emoji,
            count: rc.count,
            chosen: rc.order !== null,
          });
        }
      }
    }

    const repliesInfo = m.replies;
    const canGetComments = Boolean(m.isChannelPost && repliesInfo && repliesInfo.hasComments);
    const commentsCount = canGetComments && repliesInfo ? repliesInfo.count : null;

    let serviceText: string | null = null;
    if (m.isService) {
      serviceText = this.describeServiceAction(m, senderName);
    }

    return {
      id: m.id,
      chatId,
      topicId,
      groupedId: m.groupedId ? m.groupedId.toString() : null,
      isOutgoing: m.isOutgoing,
      isChannelPost: m.isChannelPost,
      isService: m.isService,
      serviceText,
      isPinned: m.isPinned,
      isEdited: Boolean(m.editDate && !m.hideEditMark),
      isContentProtected: m.isContentProtected,
      date: m.date.getTime(),
      views: m.views,
      forwards: m.forwards,
      senderId: sender.id,
      senderName,
      senderRank: m.fromRank,
      senderAvatarUrl,
      forwardFromName,
      text: m.text || "",
      entities,
      replyTo,
      media: m.media ? this.serializeMedia(chatId, m.id, m.media) : null,
      inlineButtons,
      reactions,
      commentsCount,
      canGetComments,
    };
  }

  private describeMediaShort(media: MessageMedia): string {
    if (!media) return "";
    switch (media.type) {
      case "photo":
        return "[图片]";
      case "video":
        return media.isAnimation ? "[GIF]" : "[视频]";
      case "sticker":
        return `${media.emoji || ""} [贴纸]`.trim();
      case "voice":
        return "[语音]";
      case "audio":
        return `[音频] ${media.title || media.fileName || ""}`.trim();
      case "document": {
        const cls = classifyPlayableVideo(media.mimeType, media.fileName, null, false);
        return cls.isPlayableVideo
          ? `[视频文件] ${media.fileName || ""}`.trim()
          : `[文件] ${media.fileName || ""}`.trim();
      }
      case "poll":
        return `[投票] ${extractTitleText(media.question)}`;
      default:
        return "[媒体]";
    }
  }

  private describeServiceAction(m: Message, senderName: string): string {
    const raw = m.raw;
    if (raw._ !== "messageService") return `${senderName} 执行了操作`;
    switch (raw.action._) {
      case "messageActionPinMessage":
        return `${senderName} 置顶了一条消息`;
      case "messageActionChatAddUser":
        return `${senderName} 加入了群聊`;
      case "messageActionChatJoinedByLink":
        return `${senderName} 通过邀请链接加入`;
      case "messageActionChatDeleteUser":
        return `${senderName} 离开了群聊`;
      case "messageActionChatEditTitle":
        return `${senderName} 将名称修改为「${raw.action.title}」`;
      case "messageActionTopicCreate":
        return `${senderName} 创建了话题「${raw.action.title}」`;
      default:
        return `${senderName} · 系统消息`;
    }
  }

  private serializeEntity(raw: tl.TypeMessageEntity): TgTextEntity | null {
    switch (raw._) {
      case "messageEntityBold":
        return { offset: raw.offset, length: raw.length, kind: "bold" };
      case "messageEntityItalic":
        return { offset: raw.offset, length: raw.length, kind: "italic" };
      case "messageEntityCode":
        return { offset: raw.offset, length: raw.length, kind: "code" };
      case "messageEntityPre":
        return {
          offset: raw.offset,
          length: raw.length,
          kind: "pre",
          language: raw.language || undefined,
        };
      case "messageEntityUnderline":
        return { offset: raw.offset, length: raw.length, kind: "underline" };
      case "messageEntityStrike":
        return { offset: raw.offset, length: raw.length, kind: "strikethrough" };
      case "messageEntitySpoiler":
        return { offset: raw.offset, length: raw.length, kind: "spoiler" };
      case "messageEntityUrl":
        return { offset: raw.offset, length: raw.length, kind: "url" };
      case "messageEntityTextUrl":
        return {
          offset: raw.offset,
          length: raw.length,
          kind: "text_url",
          url: raw.url,
        };
      case "messageEntityMention":
        return { offset: raw.offset, length: raw.length, kind: "mention" };
      case "messageEntityHashtag":
        return { offset: raw.offset, length: raw.length, kind: "hashtag" };
      case "messageEntityBotCommand":
        return { offset: raw.offset, length: raw.length, kind: "bot_command" };
      case "messageEntityBlockquote":
        return { offset: raw.offset, length: raw.length, kind: "blockquote" };
      default:
        return null;
    }
  }

  private serializeMedia(chatId: number, msgId: number, media: NonNullable<MessageMedia>): TgMediaInfo {
    const thumbPath = `/api/tg/media/${chatId}/${msgId}?thumb=1`;
    const fullMediaPath = `/api/tg/media/${chatId}/${msgId}`;
    const streamPath = `/api/tg/stream/${chatId}/${msgId}`;
    const remuxPath = `/api/tg/remux/${chatId}/${msgId}`;
    const storyboardPath = `/api/tg/storyboard/${chatId}/${msgId}`;

    if (media.type === "photo") {
      return {
        kind: "photo",
        isPlayableVideo: false,
        needsRemux: false,
        isHevc: false,
        isRoundVideo: false,
        hasSpoiler: media.hasSpoiler,
        fileName: null,
        mimeType: "image/jpeg",
        fileSize: media.fileSize ?? null,
        width: media.width,
        height: media.height,
        duration: null,
        dcId: media.dcId ?? null,
        stickerEmoji: null,
        isAnimatedSticker: false,
        thumbUrl: thumbPath,
        mediaUrl: fullMediaPath,
        streamUrl: null,
        remuxUrl: null,
        storyboardUrl: null,
        webpage: null,
        poll: null,
      };
    }

    if (media.type === "video") {
      const cls = classifyPlayableVideo(media.mimeType, media.fileName, media.codec, true);
      return {
        kind: media.isAnimation ? "animation" : "video",
        isPlayableVideo: true,
        needsRemux: cls.needsRemux,
        isHevc: cls.isHevc,
        isRoundVideo: media.isRound,
        hasSpoiler: media.hasSpoiler,
        fileName: media.fileName,
        mimeType: media.mimeType,
        fileSize: media.fileSize ?? null,
        width: media.width || null,
        height: media.height || null,
        duration: media.duration ?? null,
        dcId: media.dcId ?? null,
        stickerEmoji: null,
        isAnimatedSticker: false,
        thumbUrl: media.thumbnails.length > 0 ? thumbPath : null,
        mediaUrl: media.fileSize && media.fileSize <= 15 * 1024 * 1024 ? fullMediaPath : null,
        streamUrl: streamPath,
        remuxUrl: remuxPath,
        storyboardUrl: storyboardPath,
        webpage: null,
        poll: null,
      };
    }

    if (media.type === "document") {
      const rawDoc = (media as unknown as { raw?: tl.RawDocument }).raw;
      const docVideoAttrs = extractDocumentVideoAttributes(rawDoc);
      const cls = classifyPlayableVideo(
        media.mimeType,
        media.fileName,
        docVideoAttrs.codec,
        false
      );
      return {
        kind: "document",
        isPlayableVideo: cls.isPlayableVideo,
        needsRemux: cls.needsRemux,
        isHevc: cls.isHevc,
        isRoundVideo: false,
        hasSpoiler: false,
        fileName: media.fileName,
        mimeType: media.mimeType,
        fileSize: media.fileSize ?? null,
        width: docVideoAttrs.width,
        height: docVideoAttrs.height,
        duration: docVideoAttrs.duration,
        dcId: media.dcId ?? null,
        stickerEmoji: null,
        isAnimatedSticker: false,
        thumbUrl: media.thumbnails.length > 0 ? thumbPath : null,
        mediaUrl: media.fileSize && media.fileSize <= 25 * 1024 * 1024 ? fullMediaPath : null,
        streamUrl: streamPath,
        remuxUrl: cls.isPlayableVideo ? remuxPath : null,
        storyboardUrl: cls.isPlayableVideo ? storyboardPath : null,
        webpage: null,
        poll: null,
      };
    }

    if (media.type === "sticker") {
      const isVideoSticker = media.mimeType === "video/webm";
      const isTgs = media.mimeType === "application/x-tgsticker";
      return {
        kind: "sticker",
        isPlayableVideo: false,
        needsRemux: false,
        isHevc: false,
        isRoundVideo: false,
        hasSpoiler: false,
        fileName: media.fileName,
        mimeType: media.mimeType,
        fileSize: media.fileSize ?? null,
        width: media.width || 512,
        height: media.height || 512,
        duration: null,
        dcId: media.dcId ?? null,
        stickerEmoji: media.emoji || null,
        isAnimatedSticker: isVideoSticker || isTgs,
        thumbUrl: media.thumbnails.length > 0 ? thumbPath : null,
        mediaUrl: isTgs ? (media.thumbnails.length > 0 ? thumbPath : null) : fullMediaPath,
        streamUrl: null,
        remuxUrl: null,
        storyboardUrl: null,
        webpage: null,
        poll: null,
      };
    }

    if (media.type === "voice" || media.type === "audio") {
      return {
        kind: media.type,
        isPlayableVideo: false,
        needsRemux: false,
        isHevc: false,
        isRoundVideo: false,
        hasSpoiler: false,
        fileName:
          media.type === "audio"
            ? media.title || media.fileName || "audio.mp3"
            : media.fileName || "voice.ogg",
        mimeType: media.mimeType,
        fileSize: media.fileSize ?? null,
        width: null,
        height: null,
        duration: media.duration ?? null,
        dcId: media.dcId ?? null,
        stickerEmoji: null,
        isAnimatedSticker: false,
        thumbUrl: media.thumbnails.length > 0 ? thumbPath : null,
        mediaUrl: media.fileSize && media.fileSize <= 25 * 1024 * 1024 ? fullMediaPath : null,
        streamUrl: streamPath,
        remuxUrl: null,
        storyboardUrl: null,
        webpage: null,
        poll: null,
      };
    }

    if (media.type === "webpage") {
      const wp = media. raw.webpage;
      if (wp._ === "webPage") {
        return {
          kind: "webpage",
          isPlayableVideo: false,
          needsRemux: false,
          isHevc: false,
          isRoundVideo: false,
          hasSpoiler: false,
          fileName: null,
          mimeType: null,
          fileSize: null,
          width: null,
          height: null,
          duration: null,
          dcId: null,
          stickerEmoji: null,
          isAnimatedSticker: false,
          thumbUrl: null,
          mediaUrl: null,
          streamUrl: null,
          remuxUrl: null,
          storyboardUrl: null,
          webpage: {
            url: wp.url,
            displayUrl: wp.displayUrl || null,
            siteName: wp.siteName || null,
            title: wp.title || null,
            description: wp.description || null,
          },
          poll: null,
        };
      }
    }

    if (media.type === "poll") {
      return {
        kind: "poll",
        isPlayableVideo: false,
        needsRemux: false,
        isHevc: false,
        isRoundVideo: false,
        hasSpoiler: false,
        fileName: null,
        mimeType: null,
        fileSize: null,
        width: null,
        height: null,
        duration: null,
        dcId: null,
        stickerEmoji: null,
        isAnimatedSticker: false,
        thumbUrl: null,
        mediaUrl: null,
        streamUrl: null,
        remuxUrl: null,
        storyboardUrl: null,
        webpage: null,
        poll: {
          question: extractTitleText(media.question),
          totalVoters: media.results?.totalVoters ?? 0,
          isClosed: media.isClosed,
          isQuiz: media.isQuiz,
          options: media.answers.map((a, idx) => ({
            index: idx,
            text: extractTitleText(a.text),
            voters: a.voters,
            chosen: a.chosen,
          })),
        },
      };
    }

    return {
      kind: "unsupported",
      isPlayableVideo: false,
      needsRemux: false,
      isHevc: false,
      isRoundVideo: false,
      hasSpoiler: false,
      fileName: null,
      mimeType: null,
      fileSize: null,
      width: null,
      height: null,
      duration: null,
      dcId: null,
      stickerEmoji: null,
      isAnimatedSticker: false,
      thumbUrl: null,
      mediaUrl: null,
      streamUrl: null,
      remuxUrl: null,
      storyboardUrl: null,
      webpage: null,
      poll: null,
    };
  }

  async close(): Promise<void> {
    this.closed = true;
    this.clearRestoreRetryTimer();
    this.cancelPendingQr();
    await disposeActiveFfmpegProcesses();
    await this.storyboardManager.close();
    await this.sparseCache.close();
    if (this.client) {
      const old = this.client;
      this.client = null;
      try {
        await old.destroy();
      } catch {
        // ignore
      }
    }
  }
}
