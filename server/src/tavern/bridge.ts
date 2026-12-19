import crypto from "node:crypto";
import fs from "node:fs";
import type { SessionManager } from "../acp/manager.js";
import type { AppConfig } from "../config.js";
import type { RelayDatabase } from "../db.js";
import { sendBarkNotification } from "../utils/bark.js";
import { TavernAuthStore } from "./auth-store.js";
import {
  applyIncrementalChatDiff,
  buildExtractChatMessagesScript,
  buildTavernAvatarUrl,
  finalizeExtractedMessages,
  normalizeChatFileName,
  readCharacterChatsDiskSnapshotAsync,
  type RawExtractedMessage,
} from "./dom-extractor.js";
import {
  cleanupStaleChromiumProfileLocks,
  detectLinuxSandboxRestriction,
  findFallbackChromiumExecutables,
  formatTavernLaunchError,
  isChromiumSandboxLaunchError,
  isClosedContextError,
  isMissingBrowserExecutableError,
  isTransientNavigationEvalError,
  resolveNoSandboxMode,
  type NoSandboxMode,
} from "./browser-launch.js";
import type {
  PwBrowserContext,
  PwModule,
  PwPage,
  PwResponse,
} from "./browser-types.js";
import { parseTimestampToMs } from "./browser-types.js";
import {
  classifyTavernError,
  extractTavernResponseError,
  formatTavernHttpError,
  httpError,
} from "./errors.js";
import {
  TAVERN_BIND_PAGE_EVENTS_SCRIPT,
  TAVERN_CURRENT_META_SCRIPT,
  TAVERN_EXTRACT_CHARACTERS_SCRIPT,
  TAVERN_FETCH_LOGIN_USERS_SCRIPT,
  TAVERN_REFRESH_CHARACTERS_SCRIPT,
  TAVERN_STREAM_DELTA_SCRIPT,
  TAVERN_UI_PROBE_SCRIPT,
} from "./page-scripts.js";
import type {
  TavernBridgeLike,
  TavernCharacter,
  TavernChatFile,
  TavernChatState,
  TavernCurrentOptions,
  TavernErrorKind,
  TavernGenerationError,
  TavernLoginUser,
  TavernMessage,
  TavernSelectInput,
  TavernStatus,
  TavernSwipeDirection,
} from "./types.js";

export {
  classifyTavernError,
  extractTavernResponseError,
  formatTavernHttpError,
  cleanupStaleChromiumProfileLocks,
  detectLinuxSandboxRestriction,
  findFallbackChromiumExecutables,
  formatTavernLaunchError,
  isChromiumSandboxLaunchError,
  isMissingBrowserExecutableError,
  resolveNoSandboxMode,
};

const DEFAULT_EVAL_TIMEOUT_MS = 15_000;
const LONG_EVAL_TIMEOUT_MS = 30_000;
const DEFAULT_LAUNCH_TIMEOUT_MS = 30_000;
const DISPOSE_CLOSE_TIMEOUT_MS = 5_000;
const MAX_TAVERN_ERROR_BODY_CHARS = 256 * 1024;

export interface TavernBridgeOptions {
  playwrightLoader?: () => Promise<PwModule>;
  maxPages?: number;
  idleTabTtlMs?: number;
  evalTimeoutMs?: number;
  launchTimeoutMs?: number;
  noSandbox?: boolean;
  executablePath?: string;
  linuxSandboxRestricted?: boolean;
  platform?: NodeJS.Platform;
  fallbackExecutableFinder?: () => string[];
}

interface TavernPageSession {
  id: number;
  page: PwPage;
  queue: Promise<unknown>;
  ready: boolean;
  characterId: number | null;
  characterName: string | null;
  characterAvatar: string | null;
  chatFile: string | null;
  claimedForCharId: number | null;
  claimCount: number;
  isGenerating: boolean;
  sawLiveGenerating: boolean;
  generationStartedAt: number;
  lastUsedAt: number;

  streamPollTimer: NodeJS.Timeout | null;
  deltaThrottleTimer: NodeJS.Timeout | null;
  finalizeTimer: NodeJS.Timeout | null;
  delayedCheckTimer: NodeJS.Timeout | null;
  renderRefreshTimer: NodeJS.Timeout | null;
  lastDeltaEmitAt: number;
  lastDeltaKey: string;
  deltaInFlight: boolean;

  lastSyncedDiskSig: string;
  lastSyncedCharAvatar: string;
  localWriteGraceUntil: number;
  postLocalSnapshotTimer: NodeJS.Timeout | null;
  externalSyncDebounceTimer: NodeJS.Timeout | null;
  externalSyncPendingSig: string;
  externalSyncInFlight: boolean;

  lastErrorEmitAt: number;
  lastErrorEmitKey: string;
  lastGenerationError: TavernGenerationError | null;
}

export class TavernBridge implements TavernBridgeLike {
  private readonly authStore: TavernAuthStore;
  private readonly maxPages: number;
  private readonly idleTabTtlMs: number;
  private readonly evalTimeoutMs: number;
  private readonly longEvalTimeoutMs: number;
  private readonly launchTimeoutMs: number;
  private readonly noSandboxMode: NoSandboxMode;
  private readonly isLinuxPlatform: boolean;
  private readonly linuxSandboxRestricted: boolean;
  private readonly configuredExecutablePath: string | null;
  private readonly fallbackExecutableFinder: () => string[];
  private readonly playwrightLoader: () => Promise<PwModule>;
  private readonly pageToSession = new WeakMap<PwPage, TavernPageSession>();
  private readonly boundPages = new WeakSet<PwPage>();

  private resolvedNoSandbox = false;
  private resolvedExecutablePath: string | null = null;
  private context: PwBrowserContext | null = null;
  private sessions: TavernPageSession[] = [];
  private nextSessionId = 1;
  private initPromise: Promise<void> | null = null;
  private poolQueue: Promise<unknown> = Promise.resolve();
  private disposed = false;

  private ready = false;
  private needsLogin = false;
  private handle: string | null = null;
  private focusedCharacterId: number | null = null;
  private lastError: string | null = null;
  private loginUsers: TavernLoginUser[] = [];

  private externalSyncPollTimer: NodeJS.Timeout | null = null;
  private externalWatcherTickInFlight = false;
  private idleReapTimer: NodeJS.Timeout | null = null;

  constructor(
    private readonly config: AppConfig,
    private readonly db: RelayDatabase,
    private readonly sessionManager: SessionManager,
    options?: TavernBridgeOptions
  ) {
    this.authStore = new TavernAuthStore(
      config.tavernAuthPath,
      config.relayToken,
      config.dataDir
    );
    const rawMax = options?.maxPages ?? config.tavernMaxPages ?? 4;
    this.maxPages = Math.min(6, Math.max(1, rawMax));
    this.idleTabTtlMs = options?.idleTabTtlMs ?? 30 * 60_000;
    this.evalTimeoutMs =
      typeof options?.evalTimeoutMs === "number" && options.evalTimeoutMs > 0
        ? options.evalTimeoutMs
        : DEFAULT_EVAL_TIMEOUT_MS;
    this.longEvalTimeoutMs =
      typeof options?.evalTimeoutMs === "number" && options.evalTimeoutMs > 0
        ? Math.min(LONG_EVAL_TIMEOUT_MS, options.evalTimeoutMs * 2)
        : LONG_EVAL_TIMEOUT_MS;
    this.launchTimeoutMs =
      typeof options?.launchTimeoutMs === "number" && options.launchTimeoutMs > 0
        ? options.launchTimeoutMs
        : DEFAULT_LAUNCH_TIMEOUT_MS;
    this.isLinuxPlatform = (options?.platform ?? process.platform) === "linux";
    this.noSandboxMode = resolveNoSandboxMode(options?.noSandbox);
    if (typeof options?.linuxSandboxRestricted === "boolean") {
      this.linuxSandboxRestricted = options.linuxSandboxRestricted;
    } else {
      this.linuxSandboxRestricted = detectLinuxSandboxRestriction({
        platform: options?.platform,
      }).restricted;
    }
    const rawExecPath =
      options?.executablePath ??
      process.env.RELAY_TAVERN_EXECUTABLE_PATH ??
      process.env.PLAYWRIGHT_CHROMIUM_EXECUTABLE_PATH ??
      "";
    this.configuredExecutablePath = rawExecPath.trim() || null;
    this.fallbackExecutableFinder =
      options?.fallbackExecutableFinder ?? (() => findFallbackChromiumExecutables());
    this.playwrightLoader =
      options?.playwrightLoader ??
      (async () => {
        const playwrightModuleName = "playwright";
        return (await import(playwrightModuleName)) as PwModule;
      });
  }

  private createEmptySession(page: PwPage): TavernPageSession {
    return {
      id: this.nextSessionId++,
      page,
      queue: Promise.resolve(),
      ready: false,
      characterId: null,
      characterName: null,
      characterAvatar: null,
      chatFile: null,
      claimedForCharId: null,
      claimCount: 0,
      isGenerating: false,
      sawLiveGenerating: false,
      generationStartedAt: 0,
      lastUsedAt: Date.now(),

      streamPollTimer: null,
      deltaThrottleTimer: null,
      finalizeTimer: null,
      delayedCheckTimer: null,
      renderRefreshTimer: null,
      lastDeltaEmitAt: 0,
      lastDeltaKey: "",
      deltaInFlight: false,

      lastSyncedDiskSig: "",
      lastSyncedCharAvatar: "",
      localWriteGraceUntil: 0,
      postLocalSnapshotTimer: null,
      externalSyncDebounceTimer: null,
      externalSyncPendingSig: "",
      externalSyncInFlight: false,

      lastErrorEmitAt: 0,
      lastErrorEmitKey: "",
      lastGenerationError: null,
    };
  }

  private claimSession(session: TavernPageSession, characterId: number | null): void {
    if (characterId !== null) {
      session.claimedForCharId = characterId;
    }
    session.claimCount += 1;
    session.lastUsedAt = Date.now();
  }

  private releaseSessionClaim(session: TavernPageSession): void {
    session.claimCount = Math.max(0, session.claimCount - 1);
    if (session.claimCount === 0) {
      session.claimedForCharId = null;
    }
  }

  private getExpectedOrigin(): string | null {
    try {
      return new URL(this.config.stUrl).origin;
    } catch {
      return null;
    }
  }

  private async evaluateWithTimeout<R = unknown, A = unknown>(
    page: PwPage,
    fn: string | ((arg: A) => R | Promise<R>),
    arg?: A,
    timeoutMs = this.evalTimeoutMs
  ): Promise<R> {
    let timer: NodeJS.Timeout | null = null;
    try {
      const timeoutPromise = new Promise<never>((_resolve, reject) => {
        timer = setTimeout(() => {
          reject(httpError(504, "Tavern browser operation timed out"));
        }, timeoutMs);
      });
      return await Promise.race([page.evaluate<R, A>(fn, arg), timeoutPromise]);
    } finally {
      if (timer) {
        clearTimeout(timer);
      }
    }
  }

  private liveSessions(): TavernPageSession[] {
    return this.sessions.filter((s) => !s.page.isClosed());
  }

  private getControlSession(): TavernPageSession | null {
    const alive = this.liveSessions();
    if (alive.length === 0) return null;
    if (this.focusedCharacterId !== null) {
      const focused = alive.find((s) => s.ready && s.characterId === this.focusedCharacterId);
      if (focused) return focused;
    }
    return alive.find((s) => s.ready) ?? alive[0];
  }

  private buildStatus(forSession?: TavernPageSession | null): TavernStatus {
    const alive = this.liveSessions().filter((s) => s.ready);
    const generatingCharacterIds = Array.from(
      new Set(
        alive
          .filter((s) => s.isGenerating && s.characterId !== null)
          .map((s) => s.characterId as number)
      )
    ).sort((a, b) => a - b);

    const generationErrorsByCharacter: Record<string, TavernGenerationError> = {};
    for (const s of alive) {
      if (s.lastGenerationError && s.characterId !== null) {
        generationErrorsByCharacter[String(s.characterId)] = s.lastGenerationError;
      }
    }

    const focused =
      (this.focusedCharacterId !== null
        ? alive.find((s) => s.characterId === this.focusedCharacterId)
        : undefined) ??
      alive[0] ??
      null;
    const statusSession = forSession ?? focused;

    return {
      enabled: this.config.tavernEnabled,
      ready: this.ready,
      needsLogin: this.needsLogin,
      handle: this.handle,
      publicUrl: this.config.stPublicUrl,
      currentCharacterId: statusSession?.characterId ?? null,
      currentCharacterName: statusSession?.characterName ?? null,
      currentChatFile: statusSession?.chatFile ?? null,
      isGenerating: generatingCharacterIds.length > 0 || alive.some((s) => s.isGenerating),
      generatingCharacterIds,
      lastError: this.lastError,
      lastGenerationError:
        statusSession?.lastGenerationError ??
        Object.values(generationErrorsByCharacter)[0] ??
        null,
      ...(Object.keys(generationErrorsByCharacter).length > 0
        ? { generationErrorsByCharacter }
        : {}),
    };
  }

  private emitStatus(): void {
    this.sessionManager.emitExternal("tavern_status", "tavern", {
      status: this.buildStatus(),
    });
  }

  clearGenerationError(characterId?: number): { ok: true; status: TavernStatus } {
    for (const s of this.sessions) {
      if (characterId === undefined || s.characterId === characterId) {
        s.lastGenerationError = null;
      }
    }
    this.emitStatus();
    return { ok: true, status: this.buildStatus() };
  }

  private emitTavernError(
    session: TavernPageSession,
    message: string,
    statusCode?: number,
    explicitKind?: TavernErrorKind
  ): void {
    const clean = message.replace(/\s+/g, " ").trim().slice(0, 280);
    if (!clean || this.disposed) return;

    const now = Date.now();
    if (
      now - session.lastErrorEmitAt < 2500 &&
      (clean === session.lastErrorEmitKey ||
        (!statusCode && session.lastErrorEmitKey.includes("(")))
    ) {
      return;
    }
    session.lastErrorEmitAt = now;
    session.lastErrorEmitKey = clean;

    const errObj: TavernGenerationError = {
      id: crypto.randomUUID(),
      characterId: session.characterId,
      characterName: session.characterName,
      chatFile: session.chatFile,
      code: statusCode ?? null,
      kind: explicitKind ?? classifyTavernError(clean, statusCode),
      message: clean,
      occurredAt: now,
    };
    session.lastGenerationError = errObj;

    if (session.isGenerating) {
      this.stopStreamPolling(session);
      session.isGenerating = false;
      session.sawLiveGenerating = false;
      session.generationStartedAt = 0;
    }
    this.emitStatus();

    this.sessionManager.emitExternal("tavern_error", "tavern", errObj);

    const barkUrl = this.db.getSetting("bark_url");
    if (barkUrl) {
      const charLabel = session.characterName || "角色";
      void sendBarkNotification(barkUrl, `酒馆 · ${charLabel}生成失败`, clean);
    }
  }

  private enqueuePool<T>(fn: () => Promise<T>): Promise<T> {
    const run = this.poolQueue.then(fn, fn);
    this.poolQueue = run.then(
      () => undefined,
      () => undefined
    );
    return run;
  }

  private enqueueOnSession<T>(session: TavernPageSession, fn: () => Promise<T>): Promise<T> {
    const run = session.queue.then(fn, fn);
    session.queue = run.then(
      () => undefined,
      () => undefined
    );
    return run;
  }

  warmup(): void {
    if (!this.config.tavernEnabled || this.disposed) return;
    void this.ensureInitialized().catch((err) => {
      console.error(`[tavern] warmup failed: ${formatTavernLaunchError(err)}`);
    });
  }

  private async ensureInitialized(): Promise<void> {
    if (!this.config.tavernEnabled) {
      throw httpError(503, "Tavern bridge is disabled");
    }
    if (this.disposed) {
      throw httpError(503, "Tavern bridge has been disposed");
    }
    if (
      this.context &&
      this.liveSessions().length > 0 &&
      (this.ready || this.needsLogin)
    ) {
      return;
    }
    if (this.initPromise) {
      return this.initPromise;
    }

    this.lastError = null;
    this.initPromise = this.launchAndConnect()
      .catch((err) => {
        const formatted = formatTavernLaunchError(err);
        this.lastError = formatted;
        this.ready = false;
        this.emitStatus();
        const statusCode = (err as { statusCode?: number } | null)?.statusCode;
        if (typeof statusCode === "number" && statusCode >= 400 && statusCode < 600) {
          throw err;
        }
        throw httpError(503, formatted);
      })
      .finally(() => {
        this.initPromise = null;
      });

    return this.initPromise;
  }

  private async attachSessionListeners(session: TavernPageSession): Promise<void> {
    const page = session.page;
    this.pageToSession.set(page, session);
    if (this.boundPages.has(page)) {
      return;
    }

    page.on("response", (rawRes: unknown) => {
      const active = this.pageToSession.get(page);
      if (!active || !this.sessions.includes(active)) return;
      const res = rawRes as (PwResponse & { finished?: () => Promise<unknown> }) | undefined;
      if (!res || typeof res.status !== "function" || typeof res.url !== "function") return;
      const url = res.url();
      if (
        !/\/api\/backends\/[^/]+\/generate\b|\/api\/(?:google|openai|anthropic|claude|openrouter)\/|\/generate\b/i.test(
          url
        )
      ) {
        return;
      }
      const status = res.status();
      const hdrs = typeof res.headers === "function" ? res.headers() : {};
      const contentType = String(
        hdrs["content-type"] || hdrs["Content-Type"] || ""
      ).toLowerCase();
      const isJson = contentType.includes("json");
      const isSse = contentType.includes("event-stream");
      if (status < 400 && !isJson && !isSse) {
        return;
      }
      const rawContentLen = hdrs["content-length"] || hdrs["Content-Length"];
      const declaredLen =
        typeof rawContentLen === "string" && /^\d+$/.test(rawContentLen.trim())
          ? Number(rawContentLen.trim())
          : null;
      if (status < 400 && declaredLen !== null && declaredLen > MAX_TAVERN_ERROR_BODY_CHARS) {
        return;
      }

      const deltaKeyAtStart = active.lastDeltaKey;
      void (async () => {
        try {
          if (status < 400 && isSse) {
            if (typeof res.finished === "function") {
              await res.finished().catch(() => {});
            }
            const afterFinish = this.pageToSession.get(page);
            if (!afterFinish || !this.sessions.includes(afterFinish)) return;
            // Skip buffering multi-MB successful SSE streams when live streaming text was already produced
            if (afterFinish.lastDeltaKey !== deltaKeyAtStart && afterFinish.lastDeltaKey !== "") {
              return;
            }
          }
          const rawBody = await res.text().catch(() => "");
          if (!rawBody) return;
          const current = this.pageToSession.get(page);
          if (!current || !this.sessions.includes(current)) return;
          if (
            status < 400 &&
            isSse &&
            current.lastDeltaKey !== deltaKeyAtStart &&
            current.lastDeltaKey !== ""
          ) {
            return;
          }
          const boundedBody =
            rawBody.length > MAX_TAVERN_ERROR_BODY_CHARS
              ? rawBody.slice(0, MAX_TAVERN_ERROR_BODY_CHARS)
              : rawBody;
          const extracted = extractTavernResponseError(status, contentType, boundedBody);
          if (extracted) {
            this.emitTavernError(
              current,
              extracted.message,
              extracted.code ?? undefined,
              extracted.kind
            );
          }
        } catch {
          // ignore transient response read failure
        }
      })();
    });

    const detachDeadPage = (isCrash: boolean) => {
      const active = this.pageToSession.get(page);
      this.pageToSession.delete(page);
      if (!active) return;
      this.cleanupSessionTimers(active);
      active.ready = false;
      active.isGenerating = false;
      active.sawLiveGenerating = false;
      active.generationStartedAt = 0;
      const idx = this.sessions.indexOf(active);
      if (idx !== -1) {
        this.sessions.splice(idx, 1);
      }
      if (active.characterId !== null && this.focusedCharacterId === active.characterId) {
        const nextAlive = this.liveSessions().find((s) => s.ready && s.characterId !== null);
        this.focusedCharacterId = nextAlive?.characterId ?? null;
      }
      if (isCrash) {
        if (!page.isClosed()) {
          void page.close().catch(() => {});
        }
        if (this.liveSessions().filter((s) => s.ready).length === 0) {
          this.ready = false;
          this.lastError = "酒馆浏览器标签页渲染进程崩溃，将在下次请求自动恢复";
        }
      } else if (this.liveSessions().filter((s) => s.ready).length === 0) {
        this.ready = false;
      }
      if (!this.disposed) {
        this.emitStatus();
      }
    };

    page.on("close", () => detachDeadPage(false));
    page.on("crash", () => detachDeadPage(true));

    try {
      await page.exposeFunction("__relayTavernEvent", (name: unknown, payload: unknown) => {
        const active = this.pageToSession.get(page);
        if (!active || !this.sessions.includes(active)) return;
        this.handlePageEvent(active, String(name || ""), payload);
      });
    } catch {
      // Function already exposed on reused page
    }

    this.boundPages.add(page);
  }

  private async createAndInitSession(
    existingPage?: PwPage,
    skipAutoLogin = false
  ): Promise<TavernPageSession> {
    if (this.disposed) {
      throw httpError(503, "Tavern bridge has been disposed");
    }
    if (!this.context) {
      throw httpError(503, "Tavern browser context unavailable");
    }
    const page = existingPage ?? (await this.context.newPage());
    if (this.disposed) {
      if (!existingPage && !page.isClosed()) {
        await page.close().catch(() => {});
      }
      throw httpError(503, "Tavern bridge has been disposed");
    }
    const session = this.createEmptySession(page);
    await this.attachSessionListeners(session);
    this.sessions.push(session);

    try {
      await page.goto(this.config.stUrl, { waitUntil: "domcontentloaded", timeout: 30_000 });
      await this.waitForAppOrLogin(session, skipAutoLogin);
      return session;
    } catch (err) {
      this.cleanupSessionTimers(session);
      const idx = this.sessions.indexOf(session);
      if (idx !== -1) {
        this.sessions.splice(idx, 1);
      }
      if (this.pageToSession.get(page) === session) {
        this.pageToSession.delete(page);
      }
      if (!page.isClosed()) {
        // Close failed newly-spawned tabs immediately; for an existingPrimary tab, close it only if
        // another page keeps the persistent context alive (otherwise WeakMap rebinding cleanly recovers on retry).
        const openPages = this.context?.pages().filter((p) => !p.isClosed()) ?? [];
        if (!existingPage || openPages.length > 1) {
          await page.close().catch(() => {});
        }
      }
      throw err;
    }
  }

  private shouldUseNoSandboxInitially(): boolean {
    if (this.noSandboxMode === "force_on") return true;
    if (this.noSandboxMode === "force_off") return false;
    return this.resolvedNoSandbox || this.linuxSandboxRestricted;
  }

  private async launchContextAttempt(
    pw: PwModule,
    useNoSandbox: boolean,
    executablePath?: string
  ): Promise<PwBrowserContext> {
    const launchArgs = ["--disable-dev-shm-usage", "--disable-gpu"];
    if (useNoSandbox) {
      launchArgs.unshift("--no-sandbox");
    }
    const launchOpts: Record<string, unknown> = {
      headless: true,
      viewport: { width: 390, height: 844 },
      deviceScaleFactor: 2,
      args: launchArgs,
      timeout: this.launchTimeoutMs,
    };
    if (executablePath) {
      launchOpts.executablePath = executablePath;
    }
    return pw.chromium.launchPersistentContext(this.config.tavernProfileDir, launchOpts);
  }

  private async launchContextWithSandboxFallback(
    pw: PwModule,
    executablePath?: string
  ): Promise<PwBrowserContext> {
    const initialNoSandbox = this.shouldUseNoSandboxInitially();
    try {
      return await this.launchContextAttempt(pw, initialNoSandbox, executablePath);
    } catch (err) {
      if (
        !this.disposed &&
        !initialNoSandbox &&
        this.noSandboxMode === "auto" &&
        this.isLinuxPlatform &&
        isChromiumSandboxLaunchError(err)
      ) {
        console.warn(
          "[tavern] Chromium sandbox launch failed on Linux; retrying once with --no-sandbox"
        );
        const ctx = await this.launchContextAttempt(pw, true, executablePath);
        this.resolvedNoSandbox = true;
        return ctx;
      }
      throw err;
    }
  }

  private async launchBrowserContext(pw: PwModule): Promise<PwBrowserContext> {
    cleanupStaleChromiumProfileLocks(this.config.tavernProfileDir);

    const primaryExec = this.resolvedExecutablePath || this.configuredExecutablePath || undefined;
    try {
      return await this.launchContextWithSandboxFallback(pw, primaryExec);
    } catch (primaryErr) {
      if (this.disposed || !isMissingBrowserExecutableError(primaryErr)) {
        throw primaryErr;
      }
      if (this.resolvedExecutablePath && primaryExec === this.resolvedExecutablePath) {
        this.resolvedExecutablePath = null;
      }
      if (this.configuredExecutablePath) {
        throw primaryErr;
      }

      const candidates = this.fallbackExecutableFinder().filter((cand) => cand !== primaryExec);
      if (candidates.length === 0) {
        throw primaryErr;
      }

      let lastErr: unknown = primaryErr;
      for (const candidate of candidates) {
        if (this.disposed) {
          throw httpError(503, "Tavern bridge has been disposed");
        }
        try {
          console.warn(
            `[tavern] Playwright pinned Chromium binary missing; falling back to ${candidate}`
          );
          const ctx = await this.launchContextWithSandboxFallback(pw, candidate);
          this.resolvedExecutablePath = candidate;
          return ctx;
        } catch (candErr) {
          lastErr = candErr;
        }
      }
      throw lastErr;
    }
  }

  private async launchAndConnect(allowClosedContextRetry = true): Promise<void> {
    if (this.disposed) {
      throw httpError(503, "Tavern bridge has been disposed");
    }
    const hadExistingContext = Boolean(this.context);
    if (!this.context) {
      fs.mkdirSync(this.config.tavernProfileDir, { recursive: true });
      const pw = await this.playwrightLoader();
      if (this.disposed) {
        throw httpError(503, "Tavern bridge has been disposed");
      }
      const createdContext = await this.launchBrowserContext(pw);
      if (this.disposed) {
        await createdContext.close().catch(() => {});
        throw httpError(503, "Tavern bridge has been disposed");
      }
      createdContext.on("close", () => {
        if (this.context === createdContext) {
          this.context = null;
          for (const s of this.sessions) {
            this.cleanupSessionTimers(s);
            s.ready = false;
          }
          this.sessions = [];
          this.ready = false;
          this.focusedCharacterId = null;
          this.stopGlobalTimers();
          if (!this.disposed) {
            this.emitStatus();
          }
        }
      });
      this.context = createdContext;
    }

    try {
      const existingPages = this.context.pages().filter((p) => !p.isClosed());
      for (const extra of existingPages.slice(1)) {
        await extra.close().catch(() => {});
      }

      const existingPrimary = existingPages[0];
      const reused = existingPrimary
        ? this.sessions.find((s) => s.page === existingPrimary)
        : undefined;

      if (reused) {
        await this.attachSessionListeners(reused);
        await reused.page.goto(this.config.stUrl, {
          waitUntil: "domcontentloaded",
          timeout: 30_000,
        });
        await this.waitForAppOrLogin(reused, false);
      } else {
        await this.createAndInitSession(existingPrimary, false);
      }
    } catch (err) {
      if (hadExistingContext && allowClosedContextRetry && !this.disposed && isClosedContextError(err)) {
        const oldContext = this.context;
        this.context = null;
        for (const s of this.sessions) {
          this.cleanupSessionTimers(s);
          s.ready = false;
        }
        this.sessions = [];
        if (oldContext) {
          await oldContext.close().catch(() => {});
        }
        await this.launchAndConnect(false);
        return;
      }
      throw err;
    }
  }

  private async waitForAppOrLogin(
    session: TavernPageSession,
    skipAutoLogin: boolean
  ): Promise<void> {
    const page = session.page;
    if (!page || page.isClosed()) {
      throw httpError(503, "Tavern browser page unavailable");
    }

    const markReadyAndBind = async () => {
      if (this.disposed || page.isClosed()) {
        throw httpError(503, "Tavern bridge has been disposed");
      }
      session.ready = true;
      session.lastUsedAt = Date.now();
      this.ready = true;
      this.needsLogin = false;
      this.lastError = null;
      this.loginUsers = [];
      const saved = this.authStore.loadCredentials();
      if (!this.handle && saved?.handle) {
        this.handle = saved.handle;
      }
      await this.bindPageEvents(session);
      await this.syncSessionSelectionMeta(session);
      if (this.focusedCharacterId === null && session.characterId !== null) {
        this.focusedCharacterId = session.characterId;
      }
      await this.captureBaselineDiskSnapshot(session);
      this.startExternalChatWatcher();
      this.startIdleTabReaper();
      this.emitStatus();
    };

    const expectedOrigin = this.getExpectedOrigin();
    const deadline = Date.now() + 25_000;
    let contextSeenAt: number | null = null;

    while (Date.now() < deadline) {
      if (this.disposed || page.isClosed()) {
        throw httpError(503, "Tavern bridge has been disposed");
      }
      let probe: {
        isLogin: boolean;
        hasContext: boolean;
        charCount: number;
        preloaderVisible: boolean;
        origin?: string;
        pathname?: string;
      };
      try {
        probe = await this.evaluateWithTimeout<{
          isLogin: boolean;
          hasContext: boolean;
          charCount: number;
          preloaderVisible: boolean;
          origin?: string;
          pathname?: string;
        }>(page, TAVERN_UI_PROBE_SCRIPT);
      } catch (err) {
        if (!this.disposed && !page.isClosed() && isTransientNavigationEvalError(err)) {
          await new Promise((r) => setTimeout(r, 250));
          continue;
        }
        throw err;
      }

      // Prefer hasContext over isLogin so a character card injecting #loginButton can never trigger auto-login
      if (probe.hasContext) {
        if (contextSeenAt === null) {
          contextSeenAt = Date.now();
        }
        const elapsedSinceContext = Date.now() - contextSeenAt;
        const settled =
          (!probe.preloaderVisible && (probe.charCount > 0 || elapsedSinceContext >= 2500)) ||
          (probe.charCount > 0 && elapsedSinceContext >= 3000) ||
          elapsedSinceContext >= 8000;

        if (settled) {
          // Short stabilization window for extensions / character list hydration
          await new Promise((r) => setTimeout(r, 500));
          await markReadyAndBind();
          return;
        }
      } else if (probe.isLogin) {
        const probeOriginTrusted =
          !expectedOrigin || !probe.origin || probe.origin === expectedOrigin;
        const probePathTrusted =
          !probe.pathname ||
          probe.pathname === "/login" ||
          probe.pathname.startsWith("/login/");

        if (!skipAutoLogin && probeOriginTrusted && probePathTrusted) {
          const saved = this.authStore.loadCredentials();
          if (saved) {
            const ok = await this.performLoginInPage(session, saved.handle, saved.password).catch(
              () => ({ ok: false, error: "" })
            );
            if (ok.ok) {
              this.handle = saved.handle;
              await page.goto(this.config.stUrl, {
                waitUntil: "domcontentloaded",
                timeout: 30_000,
              });
              await this.waitForAppOrLogin(session, true);
              return;
            }
          }
        }

        session.ready = false;
        this.ready = false;
        this.needsLogin = true;
        this.lastError = null;
        this.loginUsers = probeOriginTrusted ? await this.fetchLoginUsersInPage(session) : [];
        this.emitStatus();
        return;
      }

      await new Promise((r) => setTimeout(r, 250));
    }

    // Fallback: if context appeared (e.g. genuine 0-character account), proceed cleanly
    if (contextSeenAt !== null) {
      await markReadyAndBind();
      return;
    }

    throw new Error("Timed out waiting for SillyTavern UI to initialize");
  }

  private async fetchLoginUsersInPage(session: TavernPageSession): Promise<TavernLoginUser[]> {
    const page = session.page;
    if (!page || page.isClosed()) return [];
    try {
      return await this.evaluateWithTimeout<TavernLoginUser[]>(
        page,
        TAVERN_FETCH_LOGIN_USERS_SCRIPT
      );
    } catch {
      return [];
    }
  }

  private async performLoginInPage(
    session: TavernPageSession,
    handle: string,
    password: string
  ): Promise<{ ok: boolean; error?: string }> {
    const page = session.page;
    if (!page || page.isClosed()) {
      return { ok: false, error: "Tavern browser page unavailable" };
    }
    const expectedOrigin = this.getExpectedOrigin();
    const rawPageUrl = page.url();
    if (rawPageUrl) {
      try {
        const parsed = new URL(rawPageUrl);
        if (expectedOrigin && parsed.origin !== expectedOrigin) {
          return { ok: false, error: "Refusing to send Tavern credentials to unexpected origin" };
        }
        if (parsed.pathname !== "/login" && !parsed.pathname.startsWith("/login/")) {
          return { ok: false, error: "Refusing to send Tavern credentials outside /login page" };
        }
      } catch {
        return { ok: false, error: "Invalid Tavern login page URL" };
      }
    }
    return this.evaluateWithTimeout<{ ok: boolean; error?: string }, { handle: string; password: string }>(
      page,
      async ({ handle: h, password: p }) => {
        try {
          const pathname = window.location?.pathname || "";
          if (pathname && pathname !== "/login" && !pathname.startsWith("/login/")) {
            return { ok: false, error: "Not on SillyTavern login page" };
          }
          const csrfRes = await fetch("/csrf-token");
          const csrfData = (await csrfRes.json()) as { token?: string };
          const res = await fetch("/api/users/login", {
            method: "POST",
            headers: {
              "Content-Type": "application/json",
              "X-CSRF-Token": csrfData.token || "",
            },
            body: JSON.stringify({ handle: h, password: p }),
          });
          if (!res.ok) {
            const errData = (await res.json().catch(() => ({}))) as { error?: string };
            return { ok: false, error: errData.error || `Login failed (${res.status})` };
          }
          const data = (await res.json()) as { handle?: string };
          return data.handle ? { ok: true } : { ok: false, error: "Login response missing handle" };
        } catch (err) {
          return { ok: false, error: String(err) };
        }
      },
      { handle, password },
      this.longEvalTimeoutMs
    );
  }

  private async bindPageEvents(session: TavernPageSession): Promise<void> {
    const page = session.page;
    if (!page || page.isClosed()) return;
    await this.evaluateWithTimeout(page, TAVERN_BIND_PAGE_EVENTS_SCRIPT);
  }

  private async syncSessionSelectionMeta(session: TavernPageSession): Promise<void> {
    const page = session.page;
    if (!page || page.isClosed() || !session.ready) return;
    try {
      const meta = await this.evaluateWithTimeout<{
        characterId: number | null;
        characterName: string | null;
        characterAvatar: string | null;
        chatFile: string | null;
        isLiveGenerating: boolean;
      }>(page, TAVERN_CURRENT_META_SCRIPT);
      session.characterId = meta.characterId;
      session.characterName = meta.characterName;
      session.characterAvatar = meta.characterAvatar;
      session.chatFile = meta.chatFile;
      this.reconcileLiveGenerating(session, meta.isLiveGenerating);
    } catch {
      // ignore transient eval error
    }
  }

  private async captureBaselineDiskSnapshot(session: TavernPageSession): Promise<void> {
    const avatar = session.characterAvatar;
    const snap = await readCharacterChatsDiskSnapshotAsync(
      this.config.stDataDir,
      this.handle,
      avatar
    );
    if (session.characterAvatar !== avatar) return;
    session.lastSyncedCharAvatar = avatar ?? "";
    session.lastSyncedDiskSig = snap?.signature ?? "";
  }

  private markLocalMutationAndSnapshot(session: TavernPageSession): void {
    session.localWriteGraceUntil = Date.now() + 2_500;
    void this.captureBaselineDiskSnapshot(session).catch(() => {});
    if (session.postLocalSnapshotTimer) {
      clearTimeout(session.postLocalSnapshotTimer);
    }
    session.postLocalSnapshotTimer = setTimeout(() => {
      session.postLocalSnapshotTimer = null;
      if (!this.disposed && session.ready && !session.page.isClosed()) {
        void this.captureBaselineDiskSnapshot(session).catch(() => {});
      }
    }, 1400);
    session.postLocalSnapshotTimer.unref();
  }

  private clearSessionExternalTimers(session: TavernPageSession): void {
    if (session.externalSyncDebounceTimer) {
      clearTimeout(session.externalSyncDebounceTimer);
      session.externalSyncDebounceTimer = null;
    }
    if (session.postLocalSnapshotTimer) {
      clearTimeout(session.postLocalSnapshotTimer);
      session.postLocalSnapshotTimer = null;
    }
    session.externalSyncPendingSig = "";
    session.externalSyncInFlight = false;
  }

  private cleanupSessionTimers(session: TavernPageSession): void {
    this.stopStreamPolling(session);
    this.clearFinalizationTimers(session);
    this.clearSessionExternalTimers(session);
  }

  private stopGlobalTimers(): void {
    if (this.externalSyncPollTimer) {
      clearInterval(this.externalSyncPollTimer);
      this.externalSyncPollTimer = null;
    }
    if (this.idleReapTimer) {
      clearInterval(this.idleReapTimer);
      this.idleReapTimer = null;
    }
  }

  private startIdleTabReaper(): void {
    if (this.idleReapTimer || this.disposed) return;
    this.idleReapTimer = setInterval(() => {
      if (this.disposed) return;
      void this.enqueuePool(async () => {
        if (this.disposed) return;
        const alive = this.liveSessions();
        if (alive.length <= 1) return;
        const now = Date.now();
        for (const s of alive.slice(1)) {
          if (
            !s.isGenerating &&
            s.claimCount === 0 &&
            s.characterId !== this.focusedCharacterId &&
            now - s.lastUsedAt > this.idleTabTtlMs
          ) {
            await this.closeExtraSession(s);
          }
        }
      }).catch(() => {});
    }, 60_000);
    this.idleReapTimer.unref();
  }

  private async closeExtraSession(session: TavernPageSession): Promise<void> {
    this.cleanupSessionTimers(session);
    session.ready = false;
    const idx = this.sessions.indexOf(session);
    if (idx !== -1) {
      this.sessions.splice(idx, 1);
    }
    if (this.pageToSession.get(session.page) === session) {
      this.pageToSession.delete(session.page);
    }
    if (!session.page.isClosed()) {
      await session.page.close().catch(() => {});
    }
  }

  private startExternalChatWatcher(): void {
    if (this.externalSyncPollTimer || !this.config.stDataDir || this.disposed) return;
    this.externalSyncPollTimer = setInterval(() => {
      if (this.disposed || !this.ready || this.externalWatcherTickInFlight) return;
      this.externalWatcherTickInFlight = true;
      void (async () => {
        try {
          for (const session of this.liveSessions()) {
            if (
              this.disposed ||
              !this.ready ||
              !session.ready ||
              session.isGenerating ||
              session.claimCount > 0 ||
              session.externalSyncInFlight ||
              Date.now() < session.localWriteGraceUntil ||
              session.characterId === null ||
              !session.characterAvatar
            ) {
              continue;
            }
            const avatarAtCheck = session.characterAvatar;
            const snap = await readCharacterChatsDiskSnapshotAsync(
              this.config.stDataDir,
              this.handle,
              avatarAtCheck
            );
            if (!snap || session.characterAvatar !== avatarAtCheck) continue;
            if (session.lastSyncedCharAvatar !== avatarAtCheck) {
              session.lastSyncedCharAvatar = avatarAtCheck;
              session.lastSyncedDiskSig = snap.signature;
              continue;
            }
            if (snap.signature === session.lastSyncedDiskSig) continue;
            if (
              snap.signature === session.externalSyncPendingSig &&
              session.externalSyncDebounceTimer
            ) {
              continue;
            }

            session.externalSyncPendingSig = snap.signature;
            if (session.externalSyncDebounceTimer) {
              clearTimeout(session.externalSyncDebounceTimer);
            }
            session.externalSyncDebounceTimer = setTimeout(() => {
              session.externalSyncDebounceTimer = null;
              session.externalSyncPendingSig = "";
              if (
                this.disposed ||
                !this.ready ||
                !session.ready ||
                session.page.isClosed() ||
                session.isGenerating ||
                session.claimCount > 0 ||
                session.externalSyncInFlight
              ) {
                return;
              }
              session.externalSyncInFlight = true;
              void this.enqueueOnSession(session, async () => {
                const reloaded = await this.syncExternalChatIfStale(session, {
                  allowChatSwitch: true,
                });
                if (reloaded) {
                  const state = await this.extractChatState(session);
                  this.sessionManager.emitExternal("tavern_chat_updated", "tavern", { state });
                }
              })
                .catch(() => {})
                .finally(() => {
                  session.externalSyncInFlight = false;
                });
            }, 600);
            session.externalSyncDebounceTimer.unref();
          }
        } finally {
          this.externalWatcherTickInFlight = false;
        }
      })();
    }, 2500);
    this.externalSyncPollTimer.unref();
  }

  /**
   * Checks whether SillyTavern's backend/disk state for this session's active character changed
   * externally (e.g., user sent a message or created a branch in the web UI) and reloads Playwright in-place.
   * Must ONLY be called from inside `this.enqueueOnSession(session, ...)`.
   */
  private async syncExternalChatIfStale(
    session: TavernPageSession,
    opts?: {
      allowChatSwitch?: boolean;
      targetChatFile?: string;
      forceCheckApi?: boolean;
    }
  ): Promise<boolean> {
    if (
      this.disposed ||
      !this.ready ||
      !session.ready ||
      session.page.isClosed() ||
      session.isGenerating ||
      session.characterId === null
    ) {
      return false;
    }

    const snap = await readCharacterChatsDiskSnapshotAsync(
      this.config.stDataDir,
      this.handle,
      session.characterAvatar
    );

    if (
      snap &&
      !opts?.forceCheckApi &&
      session.characterAvatar &&
      session.lastSyncedCharAvatar === session.characterAvatar &&
      snap.signature === session.lastSyncedDiskSig
    ) {
      return false;
    }

    const inGraceWindow = Date.now() < session.localWriteGraceUntil;

    try {
      const check = await this.evaluateWithTimeout<
        {
          ok: boolean;
          chatFileChanged: boolean;
          countChanged: boolean;
          lastTextChanged: boolean;
          targetChat: string;
        },
        {
          characterId: number;
          allowChatSwitch: boolean;
          targetChatFile?: string;
        }
      >(
        session.page,
        async ({ characterId, allowChatSwitch, targetChatFile }) => {
          const g = globalThis as Record<string, any>;
          const st = g.SillyTavern;
          const ctx = st && typeof st.getContext === "function" ? st.getContext() : null;
          if (!ctx || !Array.isArray(ctx.characters) || !ctx.characters[characterId]) {
            return {
              ok: false,
              chatFileChanged: false,
              countChanged: false,
              lastTextChanged: false,
              targetChat: "",
            };
          }
          const norm = (s: unknown) =>
            String(s || "")
              .trim()
              .replace(/\.jsonl$/i, "");
          const ch = ctx.characters[characterId];
          const memChat = norm(
            (typeof ctx.getCurrentChatId === "function" ? ctx.getCurrentChatId() : ctx.chatId) ||
              ch.chat ||
              ""
          );
          const memCount = Array.isArray(ctx.chat) ? ctx.chat.length : 0;
          const memLastMes = memCount > 0 ? String(ctx.chat[memCount - 1]?.mes || "") : "";

          let activeChat = memChat;
          try {
            const charRes = await fetch("/api/characters/get", {
              method: "POST",
              headers: ctx.getRequestHeaders(),
              body: JSON.stringify({ avatar_url: ch.avatar }),
            });
            if (charRes.ok) {
              const freshChar = (await charRes.json()) as Record<string, any>;
              const fetchedChat = norm(freshChar?.chat);
              if (fetchedChat) activeChat = fetchedChat;
            }
          } catch {
            // keep memChat on transient error
          }

          const requestedNorm = norm(targetChatFile);
          const resolvedTarget =
            requestedNorm || (allowChatSwitch && activeChat ? activeChat : memChat);

          let diskCount: number | null = null;
          let diskLastMes: string | null = null;
          try {
            const chatsRes = await fetch("/api/characters/chats", {
              method: "POST",
              headers: ctx.getRequestHeaders(),
              body: JSON.stringify({ avatar_url: ch.avatar }),
            });
            if (chatsRes.ok) {
              const data = (await chatsRes.json()) as Record<string, any> | Array<Record<string, any>>;
              const items = Array.isArray(data) ? data : Object.values(data || {});
              const matched = items.find((x) => x && norm(x.file_name) === resolvedTarget);
              if (matched) {
                if (matched.chat_items !== undefined && matched.chat_items !== null) {
                  const n = Number(matched.chat_items);
                  if (Number.isFinite(n)) diskCount = n;
                }
                if (typeof matched.mes === "string") {
                  diskLastMes = matched.mes;
                }
              }
            }
          } catch {
            // ignore transient /chats error
          }

          const chatFileChanged = Boolean(resolvedTarget && resolvedTarget !== memChat);
          const countChanged = diskCount !== null && diskCount !== memCount;
          let lastTextChanged = false;
          if (diskLastMes !== null) {
            const sameExact = diskLastMes === memLastMes;
            const samePrefix =
              diskLastMes.length >= 40 && memLastMes.startsWith(diskLastMes);
            lastTextChanged = !sameExact && !samePrefix;
          }

          return {
            ok: true,
            chatFileChanged,
            countChanged,
            lastTextChanged,
            targetChat: resolvedTarget,
          };
        },
        {
          characterId: session.characterId,
          allowChatSwitch: opts?.allowChatSwitch !== false,
          targetChatFile: opts?.targetChatFile,
        }
      );

      if (!check.ok) return false;

      const hasApiDiff = check.chatFileChanged || check.countChanged || check.lastTextChanged;
      if (inGraceWindow && !hasApiDiff) {
        await this.captureBaselineDiskSnapshot(session);
        return false;
      }
      if (!snap && !hasApiDiff) {
        return false;
      }

      if (hasApiDiff || snap) {
        await this.evaluateWithTimeout<
          void,
          { characterId: number; targetChat: string; chatFileChanged: boolean }
        >(
          session.page,
          async ({ characterId, targetChat, chatFileChanged }) => {
            const g = globalThis as Record<string, any>;
            const st = g.SillyTavern;
            const ctx = st && typeof st.getContext === "function" ? st.getContext() : null;
            if (!ctx || !Array.isArray(ctx.characters) || !ctx.characters[characterId]) return;
            if (chatFileChanged && targetChat) {
              ctx.characters[characterId].chat = targetChat;
            }
            if (typeof ctx.reloadCurrentChat === "function") {
              await ctx.reloadCurrentChat();
            }
          },
          {
            characterId: session.characterId,
            targetChat: check.targetChat,
            chatFileChanged: check.chatFileChanged,
          }
        );

        await new Promise((r) => setTimeout(r, 350));
        await this.syncSessionSelectionMeta(session);
        await this.captureBaselineDiskSnapshot(session);
        return true;
      }

      return false;
    } catch {
      return false;
    }
  }

  private reconcileLiveGenerating(session: TavernPageSession, isLiveGenerating: boolean): void {
    if (isLiveGenerating) {
      session.sawLiveGenerating = true;
      return;
    }
    if (!session.isGenerating) return;
    const stale =
      session.sawLiveGenerating ||
      session.generationStartedAt === 0 ||
      Date.now() - session.generationStartedAt > 3_000;
    if (stale) {
      session.isGenerating = false;
      session.sawLiveGenerating = false;
      session.generationStartedAt = 0;
      this.stopStreamPolling(session);
    }
  }

  private scheduleRenderRefresh(session: TavernPageSession): void {
    if (session.renderRefreshTimer) {
      clearTimeout(session.renderRefreshTimer);
    }
    const expectedCharId = session.characterId;
    session.renderRefreshTimer = setTimeout(() => {
      session.renderRefreshTimer = null;
      if (
        this.disposed ||
        session.isGenerating ||
        !session.ready ||
        session.page.isClosed() ||
        !this.sessions.includes(session)
      ) {
        return;
      }
      if (expectedCharId !== null && session.characterId !== expectedCharId) {
        return;
      }
      this.claimSession(session, expectedCharId);
      void this.enqueueOnSession(session, async () => {
        try {
          if (
            this.disposed ||
            session.isGenerating ||
            !session.ready ||
            session.page.isClosed() ||
            !this.sessions.includes(session)
          ) {
            return;
          }
          if (expectedCharId !== null && session.characterId !== expectedCharId) {
            return;
          }
          const state = await this.extractChatState(session);
          if (
            expectedCharId !== null &&
            state.character &&
            state.character.id !== expectedCharId
          ) {
            return;
          }
          this.sessionManager.emitExternal("tavern_chat_updated", "tavern", { state });
        } finally {
          this.releaseSessionClaim(session);
        }
      }).catch(() => {});
    }, 350);
    session.renderRefreshTimer.unref();
  }

  private handlePageEvent(session: TavernPageSession, eventName: string, payload: unknown): void {
    if (this.disposed || session.page.isClosed()) return;
    const payloadObj =
      payload && typeof payload === "object" ? (payload as Record<string, unknown>) : null;
    const payloadLiveGen =
      typeof payloadObj?.isLiveGenerating === "boolean" ? payloadObj.isLiveGenerating : undefined;

    switch (eventName) {
      case "GENERATION_STARTED": {
        const genType = typeof payloadObj?.genType === "string" ? payloadObj.genType.toLowerCase() : "";
        if (payloadObj?.dryRun === true || payloadObj?.isQuiet === true || genType === "quiet") {
          return;
        }
        this.clearFinalizationTimers(session);
        session.lastGenerationError = null;
        session.isGenerating = true;
        session.generationStartedAt = Date.now();
        session.sawLiveGenerating = Boolean(payloadLiveGen);
        session.lastDeltaKey = "";
        this.emitStatus();
        this.startStreamPolling(session);
        break;
      }

      case "STREAM_TOKEN_RECEIVED": {
        session.lastGenerationError = null;
        if (!session.isGenerating) {
          session.isGenerating = true;
          session.generationStartedAt = Date.now();
          session.sawLiveGenerating = true;
          this.emitStatus();
          this.startStreamPolling(session);
        } else {
          session.sawLiveGenerating = true;
        }
        this.scheduleDeltaEmit(session);
        break;
      }

      case "GENERATION_ENDED":
      case "GENERATION_STOPPED": {
        this.stopStreamPolling(session);
        this.scheduleFinalization(session, eventName === "GENERATION_ENDED");
        break;
      }

      case "MESSAGE_RECEIVED":
      case "CHARACTER_MESSAGE_RENDERED": {
        if (payloadLiveGen === false && session.isGenerating) {
          this.stopStreamPolling(session);
          this.scheduleFinalization(session, true);
        } else if (!session.isGenerating && payloadLiveGen !== true) {
          this.scheduleRenderRefresh(session);
        }
        break;
      }

      case "MESSAGE_SWIPED":
      case "CHAT_CHANGED": {
        if (!session.isGenerating) {
          this.scheduleRenderRefresh(session);
        }
        break;
      }

      case "TOAST_ERROR": {
        const msg = typeof payloadObj?.message === "string" ? payloadObj.message : "";
        const level = typeof payloadObj?.level === "string" ? payloadObj.level : "error";
        if (msg) {
          if (
            level === "warning" &&
            !session.isGenerating &&
            !/prohibited|safety|block|quota|429|empty|candidate|error|fail|timeout|limit|refuse|拒绝|失败|异常|限流|审核|拦截/i.test(
              msg
            )
          ) {
            return;
          }
          this.emitTavernError(session, msg);
        }
        break;
      }
    }
  }

  private startStreamPolling(session: TavernPageSession): void {
    if (session.streamPollTimer) return;
    session.streamPollTimer = setInterval(() => {
      if (!session.isGenerating || this.disposed || session.page.isClosed()) {
        this.stopStreamPolling(session);
        return;
      }
      this.scheduleDeltaEmit(session);
    }, 100);
    session.streamPollTimer.unref();
  }

  private stopStreamPolling(session: TavernPageSession): void {
    if (session.streamPollTimer) {
      clearInterval(session.streamPollTimer);
      session.streamPollTimer = null;
    }
    if (session.deltaThrottleTimer) {
      clearTimeout(session.deltaThrottleTimer);
      session.deltaThrottleTimer = null;
    }
  }

  private clearFinalizationTimers(session: TavernPageSession): void {
    if (session.finalizeTimer) {
      clearTimeout(session.finalizeTimer);
      session.finalizeTimer = null;
    }
    if (session.delayedCheckTimer) {
      clearTimeout(session.delayedCheckTimer);
      session.delayedCheckTimer = null;
    }
    if (session.renderRefreshTimer) {
      clearTimeout(session.renderRefreshTimer);
      session.renderRefreshTimer = null;
    }
  }

  private scheduleDeltaEmit(session: TavernPageSession): void {
    const now = Date.now();
    const elapsed = now - session.lastDeltaEmitAt;
    if (elapsed >= 65) {
      session.lastDeltaEmitAt = now;
      void this.emitCurrentStreamDelta(session);
      return;
    }
    if (!session.deltaThrottleTimer) {
      session.deltaThrottleTimer = setTimeout(() => {
        session.deltaThrottleTimer = null;
        session.lastDeltaEmitAt = Date.now();
        void this.emitCurrentStreamDelta(session);
      }, 65 - elapsed);
      session.deltaThrottleTimer.unref();
    }
  }

  private async emitCurrentStreamDelta(session: TavernPageSession): Promise<void> {
    const page = session.page;
    if (!page || page.isClosed() || !session.ready || !session.isGenerating || session.deltaInFlight) {
      return;
    }
    session.deltaInFlight = true;
    try {
      const snap = await this.evaluateWithTimeout<{
        isLiveGenerating: boolean;
        mesId: number | null;
        text: string;
        reasoning: string;
      } | null>(page, TAVERN_STREAM_DELTA_SCRIPT);

      if (!snap || !session.isGenerating) return;

      if (!snap.isLiveGenerating) {
        const timedOut =
          session.generationStartedAt > 0 && Date.now() - session.generationStartedAt > 3_000;
        if (session.sawLiveGenerating || timedOut) {
          const shouldNotify = session.sawLiveGenerating;
          this.stopStreamPolling(session);
          this.scheduleFinalization(session, shouldNotify);
        }
        return;
      }

      session.sawLiveGenerating = true;
      if (snap.mesId === null) return;

      const key = `${snap.mesId}:${snap.text.length}:${snap.reasoning.length}:${snap.text.slice(-32)}`;
      if (key === session.lastDeltaKey) return;
      session.lastDeltaKey = key;

      this.sessionManager.emitExternal("tavern_stream_delta", "tavern", {
        characterId: session.characterId,
        chatFile: session.chatFile,
        mesId: snap.mesId,
        text: snap.text,
        reasoning: snap.reasoning,
      });
    } catch {
      // ignore transient poll failure
    } finally {
      session.deltaInFlight = false;
    }
  }

  private scheduleFinalization(session: TavernPageSession, notifyBark: boolean): void {
    this.clearFinalizationTimers(session);
    const expectedCharId = session.characterId;
    // Wait 450ms for MVU & JS-Slash-Runner scripts to finish mutating DOM/variables
    session.finalizeTimer = setTimeout(() => {
      session.finalizeTimer = null;
      void this.runFinalization(session, notifyBark, expectedCharId);
    }, 450);
    session.finalizeTimer.unref();
  }

  private async runFinalization(
    session: TavernPageSession,
    notifyBark: boolean,
    expectedCharId: number | null = session.characterId
  ): Promise<void> {
    if (
      this.disposed ||
      !session.ready ||
      session.page.isClosed() ||
      !this.sessions.includes(session)
    ) {
      return;
    }
    if (expectedCharId !== null && session.characterId !== null && session.characterId !== expectedCharId) {
      return;
    }

    this.claimSession(session, expectedCharId);
    await this.enqueueOnSession(session, async () => {
      try {
        if (
          this.disposed ||
          !session.ready ||
          session.page.isClosed() ||
          !this.sessions.includes(session)
        ) {
          return;
        }
        if (
          expectedCharId !== null &&
          session.characterId !== null &&
          session.characterId !== expectedCharId
        ) {
          return;
        }

        session.isGenerating = false;
        session.sawLiveGenerating = false;
        session.generationStartedAt = 0;

        const state = await this.extractChatState(session);
        const emittedCharId = state.character?.id ?? session.characterId;
        if (expectedCharId !== null && emittedCharId !== null && emittedCharId !== expectedCharId) {
          this.emitStatus();
          return;
        }

        const lastMsg = state.messages[state.messages.length - 1] ?? null;
        if (lastMsg) {
          if (!lastMsg.isUser) {
            session.lastGenerationError = null;
          }
          lastMsg.isStreaming = false;
          this.sessionManager.emitExternal("tavern_message_finalized", "tavern", {
            characterId: emittedCharId,
            chatFile: state.chatFile,
            message: lastMsg,
            variables: state.variables,
            isGenerating: false,
          });
        }
        this.emitStatus();
        this.markLocalMutationAndSnapshot(session);

        if (notifyBark && lastMsg && !lastMsg.isUser) {
          const barkUrl = this.db.getSetting("bark_url");
          if (barkUrl) {
            const preview =
              lastMsg.rawText.replace(/\s+/g, " ").trim().slice(0, 90) || "新回复已生成";
            void sendBarkNotification(
              barkUrl,
              `酒馆 · ${state.character?.name || lastMsg.name || "角色"}`,
              preview
            );
          }
        }

        // Re-check 1200ms later for delayed DOM/iframe scripts (MVU/JS-Slash-Runner)
        if (lastMsg) {
          const prevMesId = lastMsg.mesId;
          const prevHash = lastMsg.renderedHash;
          const delayExpectedCharId = emittedCharId;
          session.delayedCheckTimer = setTimeout(() => {
            session.delayedCheckTimer = null;
            if (
              this.disposed ||
              session.isGenerating ||
              !session.ready ||
              session.page.isClosed() ||
              !this.sessions.includes(session)
            ) {
              return;
            }
            if (delayExpectedCharId !== null && session.characterId !== delayExpectedCharId) {
              return;
            }
            this.claimSession(session, delayExpectedCharId);
            void this.enqueueOnSession(session, async () => {
              try {
                if (
                  this.disposed ||
                  session.isGenerating ||
                  !session.ready ||
                  session.page.isClosed() ||
                  !this.sessions.includes(session)
                ) {
                  return;
                }
                if (delayExpectedCharId !== null && session.characterId !== delayExpectedCharId) {
                  return;
                }
                const nextState = await this.extractChatState(session);
                const nextCharId = nextState.character?.id ?? session.characterId;
                if (
                  delayExpectedCharId !== null &&
                  nextCharId !== null &&
                  nextCharId !== delayExpectedCharId
                ) {
                  return;
                }
                const updated = nextState.messages.find((m) => m.mesId === prevMesId);
                if (updated && updated.renderedHash !== prevHash) {
                  updated.isStreaming = false;
                  this.sessionManager.emitExternal("tavern_message_finalized", "tavern", {
                    characterId: nextCharId,
                    chatFile: nextState.chatFile,
                    message: updated,
                    variables: nextState.variables,
                    isGenerating: false,
                  });
                }
              } finally {
                this.releaseSessionClaim(session);
              }
            }).catch(() => {});
          }, 1200);
          session.delayedCheckTimer.unref();
        }
      } catch {
        this.emitStatus();
      } finally {
        this.releaseSessionClaim(session);
      }
    });
  }

  private async extractCharactersInternal(session: TavernPageSession): Promise<TavernCharacter[]> {
    const page = session.page;
    if (!page || page.isClosed() || !session.ready) return [];
    const raw = await this.evaluateWithTimeout<
      Array<{
        id: number;
        name: string;
        avatar: string;
        chat: string | null;
        lastChatRaw: unknown;
        tags: string[];
        tagline: string;
      }>
    >(page, TAVERN_EXTRACT_CHARACTERS_SCRIPT);

    return raw
      .map((c) => ({
        id: c.id,
        name: c.name,
        avatar: c.avatar,
        avatarUrl: buildTavernAvatarUrl(c.avatar),
        chat: c.chat,
        lastChatAt: parseTimestampToMs(c.lastChatRaw),
        tags: c.tags,
        tagline: c.tagline,
      }))
      .sort((a, b) => b.lastChatAt - a.lastChatAt || a.name.localeCompare(b.name));
  }

  private async extractChatState(
    session: TavernPageSession,
    options?: TavernCurrentOptions
  ): Promise<TavernChatState> {
    await this.syncSessionSelectionMeta(session);
    if (!session.ready || session.page.isClosed()) {
      return {
        status: this.buildStatus(session),
        character: null,
        chatFile: null,
        userName: "User",
        messages: [],
        variables: {},
        totalMessageCount: 0,
        hasMore: false,
      };
    }

    const characters = await this.extractCharactersInternal(session);
    const character =
      session.characterId !== null
        ? characters.find((c) => c.id === session.characterId) ?? null
        : null;

    const extracted = await this.evaluateWithTimeout<{
      userName: string;
      messages: RawExtractedMessage[];
      variables: Record<string, unknown>;
      totalMessageCount: number;
      hasMore: boolean;
      isLiveGenerating: boolean;
    }>(
      session.page,
      buildExtractChatMessagesScript({
        limit: options?.limit ?? 25,
        beforeMesId: options?.beforeMesId,
      })
    );

    this.reconcileLiveGenerating(session, Boolean(extracted.isLiveGenerating));
    const messages = finalizeExtractedMessages(extracted.messages || []);
    return {
      status: this.buildStatus(session),
      character,
      chatFile: session.chatFile,
      userName: extracted.userName || "User",
      messages,
      variables: extracted.variables || {},
      totalMessageCount: extracted.totalMessageCount ?? messages.length,
      hasMore: Boolean(extracted.hasMore),
    };
  }

  private async acquireSessionForCharacterUnlocked(
    characterId: number
  ): Promise<{ session: TavernPageSession; reusedExistingChar: boolean; evictedVictim: boolean }> {
    await this.ensureInitialized();
    if (!this.ready) {
      throw httpError(409, "Tavern is not logged in");
    }

    const alive = this.liveSessions();

    // 1. Existing tab already holding (and not claimed by another character) or claimed for this character
    const existing = alive.find(
      (s) =>
        s.ready &&
        ((s.claimCount > 0 && s.claimedForCharId === characterId) ||
          (s.characterId === characterId &&
            (s.claimCount === 0 || s.claimedForCharId === characterId)))
    );
    if (existing) {
      this.claimSession(existing, characterId);
      return {
        session: existing,
        reusedExistingChar: existing.characterId === characterId,
        evictedVictim: false,
      };
    }

    // 2. Idle unclaimed tab with no character loaded yet
    const blankIdle = alive.find(
      (s) => s.ready && !s.isGenerating && s.claimCount === 0 && s.characterId === null
    );
    if (blankIdle) {
      this.claimSession(blankIdle, characterId);
      return { session: blankIdle, reusedExistingChar: false, evictedVictim: false };
    }

    // 3. Allocate a new Playwright tab in the shared context if under pool cap
    if (alive.length < this.maxPages) {
      const spawned = await this.createAndInitSession(undefined, true);
      if (!spawned.ready || this.needsLogin) {
        throw httpError(409, "Tavern is not logged in");
      }
      this.claimSession(spawned, characterId);
      return { session: spawned, reusedExistingChar: false, evictedVictim: false };
    }

    // 4. Pool is at capacity: evict LRU idle, non-generating, unclaimed tab
    // Timers/errors on the victim are cleared inside enqueueOnSession so in-flight work is never disturbed.
    const candidates = alive
      .filter((s) => s.ready && !s.isGenerating && s.claimCount === 0)
      .sort((a, b) => a.lastUsedAt - b.lastUsedAt);
    const victim = candidates[0];
    if (!victim) {
      throw httpError(
        429,
        `同时生成的角色会话已达上限（${this.maxPages} 个），请等待其中一个完成或先停止`
      );
    }

    this.claimSession(victim, characterId);
    return { session: victim, reusedExistingChar: false, evictedVictim: true };
  }

  private async acquireSessionForCharacter(
    characterId: number
  ): Promise<{ session: TavernPageSession; reusedExistingChar: boolean; evictedVictim: boolean }> {
    return this.enqueuePool(() => this.acquireSessionForCharacterUnlocked(characterId));
  }

  private async resolveSessionForAction(characterId?: number): Promise<{
    session: TavernPageSession;
    expectedCharacterId: number | null;
    needsSelect: boolean;
    evictedVictim: boolean;
  }> {
    return this.enqueuePool(async () => {
      await this.ensureInitialized();
      if (!this.ready) {
        throw httpError(409, "Tavern is not logged in");
      }

      const targetId = characterId ?? this.focusedCharacterId;
      if (targetId !== null) {
        const alive = this.liveSessions();
        const hit = alive.find(
          (s) =>
            s.ready &&
            ((s.claimCount > 0 && s.claimedForCharId === targetId) ||
              (s.characterId === targetId &&
                (s.claimCount === 0 || s.claimedForCharId === targetId)))
        );
        if (hit) {
          this.claimSession(hit, targetId);
          return {
            session: hit,
            expectedCharacterId: targetId,
            needsSelect: hit.characterId !== targetId,
            evictedVictim: false,
          };
        }
        const acq = await this.acquireSessionForCharacterUnlocked(targetId);
        return {
          session: acq.session,
          expectedCharacterId: targetId,
          needsSelect: !acq.reusedExistingChar,
          evictedVictim: acq.evictedVictim,
        };
      }

      const fallback = this.getControlSession();
      if (!fallback || !fallback.ready) {
        throw httpError(409, "Tavern is not logged in");
      }
      this.claimSession(fallback, fallback.characterId);
      return {
        session: fallback,
        expectedCharacterId: fallback.characterId,
        needsSelect: false,
        evictedVictim: false,
      };
    });
  }

  private async performSelectOnPage(
    session: TavernPageSession,
    input: { characterId: number; chatFile?: string; createNew?: boolean }
  ): Promise<void> {
    try {
      await this.evaluateWithTimeout<
        void,
        { characterId: number; chatFile?: string; createNew?: boolean }
      >(
        session.page,
        async ({ characterId, chatFile, createNew }) => {
          const g = globalThis as Record<string, any>;
          const st = g.SillyTavern;
          const ctx = st && typeof st.getContext === "function" ? st.getContext() : null;
          if (!ctx || !Array.isArray(ctx.characters)) {
            throw new Error(`Character not found: ${characterId}`);
          }
          if (!ctx.characters[characterId] && typeof ctx.getCharacters === "function") {
            await ctx.getCharacters();
          }
          if (!ctx.characters[characterId]) {
            throw new Error(`Character not found: ${characterId}`);
          }

          for (let attempt = 0; attempt < 5; attempt++) {
            const curCtx = st.getContext();
            if (!curCtx.characters[characterId] && typeof curCtx.getCharacters === "function") {
              await curCtx.getCharacters();
            }
            await curCtx.selectCharacterById(String(characterId));
            const afterCtx = st.getContext();
            const rawAfter = afterCtx?.characterId;
            const afterId =
              rawAfter !== undefined && rawAfter !== null && rawAfter !== ""
                ? Number(rawAfter)
                : NaN;
            if (afterId === characterId) {
              break;
            }
            if (attempt < 4) {
              await new Promise((r) => setTimeout(r, 250));
            }
          }
          const verifyCtx = st.getContext();
          const rawVerified = verifyCtx?.characterId;
          const verifiedId =
            rawVerified !== undefined && rawVerified !== null && rawVerified !== ""
              ? Number(rawVerified)
              : NaN;
          if (verifiedId !== characterId) {
            throw new Error("ST_SELECT_MISMATCH");
          }

          if (createNew) {
            await verifyCtx.executeSlashCommandsWithOptions("/newchat");
          } else if (chatFile && chatFile.trim()) {
            const cleanName = chatFile.trim().replace(/\.jsonl$/i, "");
            await verifyCtx.openCharacterChat(cleanName);
          }
        },
        {
          characterId: input.characterId,
          chatFile: input.chatFile,
          createNew: input.createNew,
        },
        this.longEvalTimeoutMs
      );
    } catch (err) {
      const msg = err instanceof Error ? err.message : String(err);
      if (msg.includes("ST_SELECT_MISMATCH")) {
        throw httpError(409, "切换角色失败，请稍后重试");
      }
      throw err;
    }

    // Give ST DOM + extensions (MVU / JS-Slash-Runner) time to render the newly loaded chat
    await new Promise((r) => setTimeout(r, 350));
    await this.syncSessionSelectionMeta(session);
  }

  private async runActionOnSession<T>(
    characterId: number | undefined,
    opts: { isWrite: boolean; allowWhileGenerating?: boolean },
    fn: (session: TavernPageSession, expectedCharacterId: number | null) => Promise<T>
  ): Promise<T> {
    const resolved = await this.resolveSessionForAction(characterId);
    const { session, expectedCharacterId, needsSelect, evictedVictim } = resolved;

    return this.enqueueOnSession(session, async () => {
      try {
        if (!this.ready || !session.ready || session.page.isClosed()) {
          throw httpError(409, "Tavern is not logged in");
        }
        if (evictedVictim) {
          this.clearFinalizationTimers(session);
          this.clearSessionExternalTimers(session);
          session.lastGenerationError = null;
        }
        session.lastUsedAt = Date.now();

        if (needsSelect && expectedCharacterId !== null) {
          await this.syncSessionSelectionMeta(session);
          if (session.characterId !== expectedCharacterId) {
            if (session.isGenerating) {
              throw httpError(409, "当前角色正在生成回复，请先停止后再切换角色");
            }
            session.lastGenerationError = null;
            await this.performSelectOnPage(session, { characterId: expectedCharacterId });
            this.markLocalMutationAndSnapshot(session);
          }
        }

        // Always verify live page character matches expectedCharacterId before write mutations
        if (opts.isWrite) {
          await this.syncSessionSelectionMeta(session);
          if (expectedCharacterId !== null && session.characterId !== expectedCharacterId) {
            throw httpError(
              409,
              `角色会话不一致（预期 ${expectedCharacterId}，当前 ${session.characterId ?? "none"}），请重试`
            );
          }
          if (!opts.allowWhileGenerating && session.isGenerating) {
            throw httpError(409, "当前角色正在生成回复，请等待完成或先停止");
          }
        }

        return await fn(session, expectedCharacterId);
      } finally {
        this.releaseSessionClaim(session);
      }
    });
  }

  async getStatus(): Promise<{ status: TavernStatus; loginUsers?: TavernLoginUser[] }> {
    if (!this.config.tavernEnabled) {
      return { status: this.buildStatus() };
    }
    try {
      await this.ensureInitialized();
      const ctrl = this.getControlSession();
      if (this.ready && ctrl && !ctrl.isGenerating && ctrl.claimCount === 0) {
        await this.enqueueOnSession(ctrl, async () => {
          if (this.ready && ctrl.ready && !ctrl.isGenerating && !ctrl.page.isClosed()) {
            await this.syncSessionSelectionMeta(ctrl);
          }
        });
      }
    } catch {
      // lastError already recorded
    }
    return {
      status: this.buildStatus(),
      ...(this.needsLogin ? { loginUsers: this.loginUsers } : {}),
    };
  }

  async login(handle: string, password: string): Promise<{ status: TavernStatus }> {
    return this.enqueuePool(async () => {
      const cleanHandle = String(handle || "").trim();
      if (!cleanHandle) {
        throw httpError(400, "handle is required");
      }
      await this.ensureInitialized();
      for (const extra of this.liveSessions().slice(1)) {
        await this.enqueueOnSession(extra, () => this.closeExtraSession(extra));
      }
      const primary = this.getControlSession();
      if (!primary) {
        throw httpError(503, "Tavern browser page unavailable");
      }
      this.claimSession(primary, null);
      return this.enqueueOnSession(primary, async () => {
        try {
          const page = primary.page;
          if (!page.url().includes("/login")) {
            await page.goto(`${this.config.stUrl}/login`, {
              waitUntil: "domcontentloaded",
              timeout: 30_000,
            });
          }
          const res = await this.performLoginInPage(primary, cleanHandle, String(password ?? ""));
          if (!res.ok) {
            this.lastError = res.error || "Invalid credentials";
            this.emitStatus();
            throw httpError(401, this.lastError);
          }

          this.authStore.saveCredentials({ handle: cleanHandle, password: String(password ?? "") });
          this.handle = cleanHandle;
          await page.goto(this.config.stUrl, { waitUntil: "domcontentloaded", timeout: 30_000 });
          await this.waitForAppOrLogin(primary, true);
          this.focusedCharacterId = primary.characterId;
          return { status: this.buildStatus() };
        } finally {
          this.releaseSessionClaim(primary);
        }
      });
    });
  }

  async reload(): Promise<{ status: TavernStatus; characters: TavernCharacter[] }> {
    return this.enqueuePool(async () => {
      await this.ensureInitialized();
      for (const extra of this.liveSessions().slice(1)) {
        await this.enqueueOnSession(extra, () => this.closeExtraSession(extra));
      }
      const primary = this.getControlSession();
      if (!primary) {
        throw httpError(503, "Tavern browser page unavailable");
      }
      this.claimSession(primary, null);
      return this.enqueueOnSession(primary, async () => {
        try {
          this.cleanupSessionTimers(primary);
          primary.isGenerating = false;
          primary.sawLiveGenerating = false;
          primary.generationStartedAt = 0;
          primary.lastGenerationError = null;
          await primary.page.reload({ waitUntil: "domcontentloaded", timeout: 30_000 });
          await this.waitForAppOrLogin(primary, false);
          this.focusedCharacterId = primary.characterId;
          const characters = this.ready ? await this.extractCharactersInternal(primary) : [];
          this.markLocalMutationAndSnapshot(primary);
          return { status: this.buildStatus(), characters };
        } finally {
          this.releaseSessionClaim(primary);
        }
      });
    });
  }

  async listCharacters(): Promise<{ status: TavernStatus; characters: TavernCharacter[] }> {
    return this.enqueuePool(async () => {
      await this.ensureInitialized();
      const alive = this.liveSessions();
      const focusedSessionBefore =
        this.focusedCharacterId !== null
          ? alive.find((s) => s.ready && s.characterId === this.focusedCharacterId) ?? null
          : null;
      const focusedAvatarBefore = focusedSessionBefore?.characterAvatar ?? null;

      const idlePrimary = alive.find((s) => s.ready && !s.isGenerating && s.claimCount === 0) ?? null;

      if (this.ready && idlePrimary) {
        this.claimSession(idlePrimary, null);
        try {
          const res = await this.enqueueOnSession(idlePrimary, async () => {
            await this.syncSessionSelectionMeta(idlePrimary);
            return this.evaluateWithTimeout<{ changedSet?: boolean; activeDeleted?: boolean }>(
              idlePrimary.page,
              TAVERN_REFRESH_CHARACTERS_SCRIPT
            ).catch(() => undefined);
          });

          if (res?.activeDeleted) {
            await this.enqueueOnSession(idlePrimary, async () => {
              await idlePrimary.page.reload({ waitUntil: "domcontentloaded", timeout: 30_000 });
              await this.waitForAppOrLogin(idlePrimary, false);
            });
            for (const other of alive) {
              if (
                other !== idlePrimary &&
                !other.isGenerating &&
                other.claimCount === 0 &&
                !other.page.isClosed()
              ) {
                await this.enqueueOnSession(other, () => this.closeExtraSession(other));
              }
            }
            const freshAfterDelete = await this.enqueueOnSession(idlePrimary, () =>
              this.extractCharactersInternal(idlePrimary)
            );
            // Reconcile surviving (generating/claimed) tabs after character index shifts
            for (const sess of this.liveSessions()) {
              if (!sess.characterAvatar) continue;
              const moved = freshAfterDelete.find((c) => c.avatar === sess.characterAvatar);
              if (moved && moved.id !== sess.characterId) {
                sess.characterId = moved.id;
              }
            }
            if (focusedAvatarBefore) {
              const movedFocus = freshAfterDelete.find((c) => c.avatar === focusedAvatarBefore);
              this.focusedCharacterId = movedFocus ? movedFocus.id : idlePrimary.characterId;
            } else {
              this.focusedCharacterId = idlePrimary.characterId;
            }
            this.emitStatus();
          } else if (res?.changedSet) {
            await this.enqueueOnSession(idlePrimary, async () => {
              await this.syncSessionSelectionMeta(idlePrimary);
              await this.captureBaselineDiskSnapshot(idlePrimary);
            });
            for (const other of alive) {
              if (
                other === idlePrimary ||
                other.page.isClosed() ||
                other.isGenerating ||
                other.claimCount > 0
              ) {
                continue;
              }
              this.claimSession(other, null);
              try {
                await this.enqueueOnSession(other, async () => {
                  const otherRes = await this.evaluateWithTimeout<{
                    changedSet?: boolean;
                    activeDeleted?: boolean;
                  }>(other.page, TAVERN_REFRESH_CHARACTERS_SCRIPT).catch(() => undefined);
                  if (otherRes?.activeDeleted) {
                    await this.closeExtraSession(other);
                  } else {
                    await this.syncSessionSelectionMeta(other);
                    await this.captureBaselineDiskSnapshot(other);
                  }
                });
              } finally {
                this.releaseSessionClaim(other);
              }
            }
            // Reconcile ALL tabs (both idle and generating) and focusedCharacterId after index shifts
            const freshList = await this.enqueueOnSession(idlePrimary, () =>
              this.extractCharactersInternal(idlePrimary)
            );
            for (const sess of this.liveSessions()) {
              if (!sess.characterAvatar) continue;
              const moved = freshList.find((c) => c.avatar === sess.characterAvatar);
              if (moved && moved.id !== sess.characterId) {
                sess.characterId = moved.id;
              }
            }
            if (focusedAvatarBefore) {
              const movedFocus = freshList.find((c) => c.avatar === focusedAvatarBefore);
              this.focusedCharacterId =
                movedFocus?.id ??
                this.liveSessions().find((s) => s.ready && s.characterId !== null)?.characterId ??
                null;
            }
            this.emitStatus();
          }
        } finally {
          this.releaseSessionClaim(idlePrimary);
        }
      }

      const reader = idlePrimary ?? this.getControlSession();
      const characters =
        this.ready && reader
          ? await this.enqueueOnSession(reader, () => this.extractCharactersInternal(reader))
          : [];
      return { status: this.buildStatus(), characters };
    });
  }

  async listCharacterChats(
    characterId: number
  ): Promise<{ characterId: number; chats: TavernChatFile[] }> {
    const targetSession = await this.enqueuePool(async () => {
      await this.ensureInitialized();
      const hit =
        this.liveSessions().find((s) => s.ready && s.characterId === characterId) ??
        this.getControlSession();
      if (!this.ready || !hit) {
        throw httpError(409, "Tavern is not logged in");
      }
      this.claimSession(hit, null);
      return hit;
    });

    return this.enqueueOnSession(targetSession, async () => {
      try {
        if (!this.ready || !targetSession.ready || targetSession.page.isClosed()) {
          throw httpError(409, "Tavern is not logged in");
        }
        const rawChats = await this.evaluateWithTimeout<
          Array<{
            fileName: string;
            lastMessage: string;
            messageCount: number;
            updatedAtRaw: unknown;
            isCurrent: boolean;
          }>,
          number
        >(
          targetSession.page,
          async (charId) => {
            const g = globalThis as Record<string, any>;
            const st = g.SillyTavern;
            const ctx = st && typeof st.getContext === "function" ? st.getContext() : null;
            if (!ctx || !Array.isArray(ctx.characters) || !ctx.characters[charId]) {
              throw new Error("Character not found");
            }
            const ch = ctx.characters[charId];
            const res = await fetch("/api/characters/chats", {
              method: "POST",
              headers: ctx.getRequestHeaders(),
              body: JSON.stringify({ avatar_url: ch.avatar }),
            });
            if (!res.ok) {
              throw new Error(`Failed to fetch chats (${res.status})`);
            }
            const data = (await res.json()) as Record<string, any> | Array<Record<string, any>>;
            const items = Array.isArray(data) ? data : Object.values(data || {});
            const currentChat = String(ch.chat || "").replace(/\.jsonl$/i, "");
            return items
              .filter((x) => x && typeof x.file_name === "string")
              .map((x) => {
                const fn = String(x.file_name);
                const clean = fn.replace(/\.jsonl$/i, "");
                return {
                  fileName: fn,
                  lastMessage: String(x.mes || "").replace(/\s+/g, " ").trim().slice(0, 140),
                  messageCount: Number(x.chat_items || 0),
                  updatedAtRaw: x.last_mes ?? 0,
                  isCurrent: clean === currentChat,
                };
              });
          },
          characterId
        );

        const chats: TavernChatFile[] = rawChats
          .map((c) => ({
            fileName: c.fileName,
            displayName: c.fileName.replace(/\.jsonl$/i, ""),
            lastMessage: c.lastMessage,
            messageCount: c.messageCount,
            updatedAt: parseTimestampToMs(c.updatedAtRaw),
            isCurrent: c.isCurrent,
          }))
          .sort((a, b) => b.updatedAt - a.updatedAt);

        return { characterId, chats };
      } finally {
        this.releaseSessionClaim(targetSession);
      }
    });
  }

  async selectCharacter(input: TavernSelectInput): Promise<{ state: TavernChatState }> {
    const { session, evictedVictim } = await this.acquireSessionForCharacter(input.characterId);
    return this.enqueueOnSession(session, async () => {
      try {
        if (!this.ready || !session.ready || session.page.isClosed()) {
          throw httpError(409, "Tavern is not logged in");
        }
        if (evictedVictim) {
          this.clearFinalizationTimers(session);
          this.clearSessionExternalTimers(session);
          session.lastGenerationError = null;
        }

        const prevFocused = this.focusedCharacterId;
        this.focusedCharacterId = input.characterId;
        session.lastUsedAt = Date.now();

        await this.syncSessionSelectionMeta(session);

        const requestedChat = normalizeChatFileName(input.chatFile);
        const currentChat = normalizeChatFileName(session.chatFile);
        const hitFastPath =
          !input.createNew &&
          session.characterId === input.characterId &&
          (!requestedChat || requestedChat === currentChat);

        let externallyReloaded = false;
        if (hitFastPath) {
          if (!session.isGenerating) {
            externallyReloaded = await this.syncExternalChatIfStale(session, {
              allowChatSwitch: !requestedChat,
              targetChatFile: requestedChat || undefined,
            });
          }
        } else {
          if (session.isGenerating) {
            throw httpError(409, "当前角色正在生成回复，请先停止后再切换聊天记录");
          }
          session.lastGenerationError = null;
          await this.performSelectOnPage(session, {
            characterId: input.characterId,
            chatFile: input.chatFile,
            createNew: input.createNew,
          });
        }

        const fullState = await this.extractChatState(session);
        if (fullState.character && fullState.character.id !== input.characterId) {
          throw httpError(409, "角色状态不一致，请重试");
        }

        let clearedStaleGen = false;
        if (!hitFastPath && session.isGenerating && !session.sawLiveGenerating) {
          session.isGenerating = false;
          session.generationStartedAt = 0;
          this.stopStreamPolling(session);
          fullState.status = this.buildStatus(session);
          clearedStaleGen = true;
        }
        if (!hitFastPath) {
          this.markLocalMutationAndSnapshot(session);
        }
        if (!hitFastPath || externallyReloaded) {
          this.sessionManager.emitExternal("tavern_chat_updated", "tavern", { state: fullState });
        }
        if (clearedStaleGen || prevFocused !== this.focusedCharacterId) {
          this.emitStatus();
        }

        const diffedState = input.createNew
          ? fullState
          : applyIncrementalChatDiff(fullState, input.knownChatFile, input.knownHashes);
        return { state: diffedState };
      } finally {
        this.releaseSessionClaim(session);
      }
    });
  }

  async getCurrentState(options?: TavernCurrentOptions): Promise<{ state: TavernChatState }> {
    if (!this.config.tavernEnabled) {
      return {
        state: {
          status: this.buildStatus(),
          character: null,
          chatFile: null,
          userName: "User",
          messages: [],
          variables: {},
          totalMessageCount: 0,
          hasMore: false,
        },
      };
    }

    return this.runActionOnSession(
      options?.characterId,
      { isWrite: false, allowWhileGenerating: true },
      async (session) => {
        if (options?.beforeMesId === undefined && !session.isGenerating) {
          await this.syncExternalChatIfStale(session, { allowChatSwitch: true });
        }
        const state = await this.extractChatState(session, options);
        return { state };
      }
    );
  }

  async sendMessage(
    text: string,
    characterId?: number
  ): Promise<{ ok: true; state: TavernChatState }> {
    const clean = String(text || "").trim();
    if (!clean) {
      throw httpError(400, "text is required");
    }
    return this.runActionOnSession(
      characterId,
      { isWrite: true, allowWhileGenerating: false },
      async (session, expectedCharacterId) => {
        if (characterId !== undefined) {
          this.focusedCharacterId = characterId;
        }
        await this.syncExternalChatIfStale(session, { allowChatSwitch: true });
        if (expectedCharacterId !== null && session.characterId !== expectedCharacterId) {
          throw httpError(409, "角色会话不一致，请重试");
        }

        await this.evaluateWithTimeout<void, string>(
          session.page,
          (msgText) => {
            const g = globalThis as Record<string, any>;
            const doc = g.document;
            const ta = doc?.querySelector("#send_textarea");
            const btn = doc?.querySelector("#send_but");
            if (!ta || !btn) {
              throw new Error("SillyTavern composer is not available");
            }
            ta.value = msgText;
            ta.dispatchEvent(new g.Event("input", { bubbles: true }));
            btn.click();
          },
          clean
        );

        this.clearFinalizationTimers(session);
        session.lastGenerationError = null;
        session.isGenerating = true;
        session.generationStartedAt = Date.now();
        session.sawLiveGenerating = false;
        session.lastDeltaKey = "";
        this.emitStatus();
        this.startStreamPolling(session);

        await new Promise((r) => setTimeout(r, 180));
        const state = await this.extractChatState(session);
        this.markLocalMutationAndSnapshot(session);
        this.sessionManager.emitExternal("tavern_chat_updated", "tavern", { state });
        return { ok: true, state };
      }
    );
  }

  async stopGeneration(characterId?: number): Promise<{ stopped: boolean }> {
    if (!this.ready) {
      return { stopped: false };
    }
    const alive = this.liveSessions().filter((s) => s.ready);
    const session =
      characterId !== undefined
        ? alive.find((s) => s.characterId === characterId) ?? null
        : (this.focusedCharacterId !== null
            ? alive.find((s) => s.characterId === this.focusedCharacterId && s.isGenerating)
            : undefined) ??
          alive.find((s) => s.isGenerating) ??
          this.getControlSession();

    if (!session || session.page.isClosed()) {
      return { stopped: false };
    }

    const wasGenerating = session.isGenerating;
    const stopped = await this.evaluateWithTimeout<boolean>(
      session.page,
      `(() => {
        const st = window.SillyTavern;
        const ctx = st && typeof st.getContext === "function" ? st.getContext() : null;
        if (ctx && typeof ctx.stopGeneration === "function") {
          ctx.stopGeneration();
          return true;
        }
        const stopBtn = document.querySelector("#mes_stop");
        if (stopBtn) {
          stopBtn.click();
          return true;
        }
        return false;
      })()`
    ).catch(() => false);

    if (stopped || wasGenerating) {
      this.stopStreamPolling(session);
      this.clearFinalizationTimers(session);
      session.isGenerating = false;
      session.sawLiveGenerating = false;
      session.generationStartedAt = 0;
      this.emitStatus();
    }
    return { stopped: Boolean(stopped || wasGenerating) };
  }

  async regenerate(characterId?: number): Promise<{ ok: true }> {
    return this.runActionOnSession(
      characterId,
      { isWrite: true, allowWhileGenerating: false },
      async (session, expectedCharacterId) => {
        if (characterId !== undefined) {
          this.focusedCharacterId = characterId;
        }
        await this.syncExternalChatIfStale(session, { allowChatSwitch: true });
        if (expectedCharacterId !== null && session.characterId !== expectedCharacterId) {
          throw httpError(409, "角色会话不一致，请重试");
        }
        await this.evaluateWithTimeout(
          session.page,
          `(() => {
            const st = window.SillyTavern;
            const ctx = st && typeof st.getContext === "function" ? st.getContext() : null;
            if (ctx && typeof ctx.generate === "function") {
              void ctx.generate("regenerate");
              return;
            }
            const btn = document.querySelector("#option_regenerate");
            if (btn) btn.click();
          })()`
        );
        this.clearFinalizationTimers(session);
        session.lastGenerationError = null;
        session.isGenerating = true;
        session.generationStartedAt = Date.now();
        session.sawLiveGenerating = false;
        session.lastDeltaKey = "";
        this.emitStatus();
        this.startStreamPolling(session);
        return { ok: true };
      }
    );
  }

  async continueGeneration(characterId?: number): Promise<{ ok: true }> {
    return this.runActionOnSession(
      characterId,
      { isWrite: true, allowWhileGenerating: false },
      async (session, expectedCharacterId) => {
        if (characterId !== undefined) {
          this.focusedCharacterId = characterId;
        }
        await this.syncExternalChatIfStale(session, { allowChatSwitch: true });
        if (expectedCharacterId !== null && session.characterId !== expectedCharacterId) {
          throw httpError(409, "角色会话不一致，请重试");
        }
        await this.evaluateWithTimeout(
          session.page,
          `(() => {
            const st = window.SillyTavern;
            const ctx = st && typeof st.getContext === "function" ? st.getContext() : null;
            if (ctx && typeof ctx.generate === "function") {
              void ctx.generate("continue");
              return;
            }
            const btn = document.querySelector("#option_continue");
            if (btn) btn.click();
          })()`
        );
        this.clearFinalizationTimers(session);
        session.lastGenerationError = null;
        session.isGenerating = true;
        session.generationStartedAt = Date.now();
        session.sawLiveGenerating = false;
        session.lastDeltaKey = "";
        this.emitStatus();
        this.startStreamPolling(session);
        return { ok: true };
      }
    );
  }

  async swipe(
    mesId: number,
    direction: TavernSwipeDirection,
    characterId?: number
  ): Promise<{ message: TavernMessage | null; state: TavernChatState }> {
    return this.runActionOnSession(
      characterId,
      { isWrite: true, allowWhileGenerating: false },
      async (session) => {
        await this.evaluateWithTimeout<void, { mesId: number; direction: TavernSwipeDirection }>(
          session.page,
          async ({ mesId: targetId, direction: dir }) => {
            const g = globalThis as Record<string, any>;
            const doc = g.document;
            const st = g.SillyTavern;
            const ctx = st && typeof st.getContext === "function" ? st.getContext() : null;
            if (!ctx || !Array.isArray(ctx.chat) || !ctx.chat[targetId]) {
              throw new Error(`Message not found: ${targetId}`);
            }
            const mes = ctx.chat[targetId];
            const swipes = Array.isArray(mes.swipes) ? mes.swipes : [mes.mes];
            const curIdx = typeof mes.swipe_id === "number" ? mes.swipe_id : 0;
            const isLast = targetId === ctx.chat.length - 1;

            if (dir === "new") {
              if (!isLast) {
                throw new Error("Can only generate a new swipe for the latest message");
              }
              if (curIdx < swipes.length - 1 && ctx.swipe && typeof ctx.swipe.to === "function") {
                await ctx.swipe.to(targetId, swipes.length - 1);
              }
              if (ctx.swipe && typeof ctx.swipe.right === "function") {
                void ctx.swipe.right();
              } else {
                const btn = doc?.querySelector(`.mes[mesid="${targetId}"] .swipe_right`);
                btn?.click();
              }
              return;
            }

            if (dir === "left") {
              if (isLast && ctx.swipe && typeof ctx.swipe.left === "function") {
                await ctx.swipe.left();
              } else {
                const btn = doc?.querySelector(`.mes[mesid="${targetId}"] .swipe_left`);
                btn?.click();
              }
              return;
            }

            if (dir === "right") {
              if (isLast && ctx.swipe && typeof ctx.swipe.right === "function") {
                void ctx.swipe.right();
              } else {
                const btn = doc?.querySelector(`.mes[mesid="${targetId}"] .swipe_right`);
                btn?.click();
              }
            }
          },
          { mesId, direction }
        );

        await new Promise((r) => setTimeout(r, 280));
        const state = await this.extractChatState(session);
        const message = state.messages.find((m) => m.mesId === mesId) ?? null;
        this.markLocalMutationAndSnapshot(session);
        this.sessionManager.emitExternal("tavern_chat_updated", "tavern", { state });
        return { message, state };
      }
    );
  }

  async editMessage(
    mesId: number,
    text: string,
    characterId?: number
  ): Promise<{ message: TavernMessage | null; state: TavernChatState }> {
    return this.runActionOnSession(
      characterId,
      { isWrite: true, allowWhileGenerating: true },
      async (session) => {
        await this.evaluateWithTimeout<void, { mesId: number; text: string }>(
          session.page,
          async ({ mesId: targetId, text: nextText }) => {
            const g = globalThis as Record<string, any>;
            const st = g.SillyTavern;
            const ctx = st && typeof st.getContext === "function" ? st.getContext() : null;
            if (!ctx || !Array.isArray(ctx.chat) || !ctx.chat[targetId]) {
              throw new Error(`Message not found: ${targetId}`);
            }
            const mes = ctx.chat[targetId];
            mes.mes = nextText;
            if (Array.isArray(mes.swipes)) {
              const idx = typeof mes.swipe_id === "number" ? mes.swipe_id : 0;
              if (idx >= 0 && idx < mes.swipes.length) {
                mes.swipes[idx] = nextText;
              }
            }
            if (typeof ctx.updateMessageBlock === "function") {
              ctx.updateMessageBlock(targetId, mes);
            }
            const evType = ctx.eventTypes?.MESSAGE_EDITED || "message_edited";
            if (ctx.eventSource && typeof ctx.eventSource.emit === "function") {
              await ctx.eventSource.emit(evType, targetId);
            }
            if (typeof ctx.saveChat === "function") {
              await ctx.saveChat();
            }
          },
          { mesId, text }
        );

        await new Promise((r) => setTimeout(r, 250));
        const state = await this.extractChatState(session);
        const message = state.messages.find((m) => m.mesId === mesId) ?? null;
        this.markLocalMutationAndSnapshot(session);
        this.sessionManager.emitExternal("tavern_chat_updated", "tavern", { state });
        return { message, state };
      }
    );
  }

  async deleteMessage(
    mesId: number,
    characterId?: number
  ): Promise<{ ok: true; state: TavernChatState }> {
    return this.runActionOnSession(
      characterId,
      { isWrite: true, allowWhileGenerating: false },
      async (session) => {
        await this.evaluateWithTimeout<void, number>(
          session.page,
          async (targetId) => {
            const g = globalThis as Record<string, any>;
            const st = g.SillyTavern;
            const ctx = st && typeof st.getContext === "function" ? st.getContext() : null;
            if (!ctx || !Array.isArray(ctx.chat) || !ctx.chat[targetId]) {
              throw new Error(`Message not found: ${targetId}`);
            }
            if (typeof ctx.deleteMessage === "function") {
              await ctx.deleteMessage(targetId);
            } else {
              ctx.chat.splice(targetId, 1);
              if (typeof ctx.saveChat === "function") {
                await ctx.saveChat();
              }
              if (typeof ctx.reloadCurrentChat === "function") {
                await ctx.reloadCurrentChat();
              }
            }
          },
          mesId
        );

        await new Promise((r) => setTimeout(r, 250));
        const state = await this.extractChatState(session);
        this.markLocalMutationAndSnapshot(session);
        this.sessionManager.emitExternal("tavern_chat_updated", "tavern", { state });
        return { ok: true, state };
      }
    );
  }

  async runSlash(
    command: string,
    characterId?: number
  ): Promise<{ ok: true; result?: string; state: TavernChatState }> {
    const clean = String(command || "").trim();
    if (!clean) {
      throw httpError(400, "command is required");
    }
    return this.runActionOnSession(
      characterId,
      { isWrite: true, allowWhileGenerating: true },
      async (session) => {
        const result = await this.evaluateWithTimeout<string | undefined, string>(
          session.page,
          async (cmd) => {
            const g = globalThis as Record<string, any>;
            const st = g.SillyTavern;
            const ctx = st && typeof st.getContext === "function" ? st.getContext() : null;
            if (!ctx || typeof ctx.executeSlashCommandsWithOptions !== "function") {
              throw new Error("Slash command engine is not available");
            }
            const out = await ctx.executeSlashCommandsWithOptions(cmd);
            if (out && out.pipe !== undefined && out.pipe !== null && String(out.pipe) !== "") {
              return String(out.pipe);
            }
            return undefined;
          },
          clean,
          this.longEvalTimeoutMs
        );

        await new Promise((r) => setTimeout(r, 250));
        const state = await this.extractChatState(session);
        this.markLocalMutationAndSnapshot(session);
        this.sessionManager.emitExternal("tavern_chat_updated", "tavern", { state });
        return { ok: true, ...(result !== undefined ? { result } : {}), state };
      }
    );
  }

  async getAssetCookieHeader(): Promise<string> {
    if (!this.context) return "";
    try {
      const cookies = await this.context.cookies(this.config.stUrl);
      return cookies.map((c) => `${c.name}=${c.value}`).join("; ");
    } catch {
      return "";
    }
  }

  async dispose(): Promise<void> {
    this.disposed = true;
    this.stopGlobalTimers();
    for (const s of this.sessions) {
      this.cleanupSessionTimers(s);
      s.ready = false;
    }
    this.sessions = [];
    this.focusedCharacterId = null;
    const ctx = this.context;
    this.context = null;
    this.ready = false;
    if (ctx) {
      let timer: NodeJS.Timeout | null = null;
      try {
        await Promise.race([
          ctx.close().catch(() => {}),
          new Promise<void>((resolve) => {
            timer = setTimeout(resolve, DISPOSE_CLOSE_TIMEOUT_MS);
            timer.unref?.();
          }),
        ]);
      } finally {
        if (timer) clearTimeout(timer);
      }
    }
  }
}
