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
  readCharacterChatsDiskSnapshot,
  type RawExtractedMessage,
} from "./dom-extractor.js";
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

export { classifyTavernError, extractTavernResponseError, formatTavernHttpError };

export interface TavernBridgeOptions {
  playwrightLoader?: () => Promise<PwModule>;
  maxPages?: number;
  idleTabTtlMs?: number;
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
  listenersAttached: boolean;
}

export class TavernBridge implements TavernBridgeLike {
  private readonly authStore: TavernAuthStore;
  private readonly maxPages: number;
  private readonly idleTabTtlMs: number;
  private readonly playwrightLoader: () => Promise<PwModule>;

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
      listenersAttached: false,
    };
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
    void this.ensureInitialized().catch(() => {
      // Errors are captured on lastError; keep server startup resilient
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

    this.initPromise = this.launchAndConnect()
      .catch((err) => {
        this.lastError = err instanceof Error ? err.message : String(err);
        this.ready = false;
        this.emitStatus();
        throw err;
      })
      .finally(() => {
        this.initPromise = null;
      });

    return this.initPromise;
  }

  private async attachSessionListeners(session: TavernPageSession): Promise<void> {
    if (session.listenersAttached) return;
    session.listenersAttached = true;

    session.page.on("response", (rawRes: unknown) => {
      const res = rawRes as PwResponse | undefined;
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
      if (status < 400 && !contentType.includes("json") && !contentType.includes("event-stream")) {
        return;
      }
      void res
        .text()
        .catch(() => "")
        .then((body) => {
          const extracted = extractTavernResponseError(status, contentType, body);
          if (extracted) {
            this.emitTavernError(
              session,
              extracted.message,
              extracted.code ?? undefined,
              extracted.kind
            );
          }
        });
    });

    session.page.on("close", () => {
      this.cleanupSessionTimers(session);
      session.ready = false;
      const idx = this.sessions.indexOf(session);
      if (idx !== -1) {
        this.sessions.splice(idx, 1);
      }
      if (session.characterId !== null && this.focusedCharacterId === session.characterId) {
        const nextAlive = this.liveSessions().find((s) => s.ready && s.characterId !== null);
        this.focusedCharacterId = nextAlive?.characterId ?? null;
      }
      if (!this.disposed) {
        this.emitStatus();
      }
    });

    try {
      await session.page.exposeFunction("__relayTavernEvent", (name: unknown, payload: unknown) => {
        this.handlePageEvent(session, String(name || ""), payload);
      });
    } catch {
      // Function already exposed on reused page
    }
  }

  private async createAndInitSession(
    existingPage?: PwPage,
    skipAutoLogin = false
  ): Promise<TavernPageSession> {
    if (!this.context) {
      throw httpError(503, "Tavern browser context unavailable");
    }
    const page = existingPage ?? (await this.context.newPage());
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
      if (!existingPage && !page.isClosed()) {
        await page.close().catch(() => {});
      }
      throw err;
    }
  }

  private async launchAndConnect(): Promise<void> {
    if (!this.context) {
      fs.mkdirSync(this.config.tavernProfileDir, { recursive: true });
      const pw = await this.playwrightLoader();
      const createdContext = await pw.chromium.launchPersistentContext(
        this.config.tavernProfileDir,
        {
          headless: true,
          viewport: { width: 390, height: 844 },
          deviceScaleFactor: 2,
          args: ["--no-sandbox", "--disable-dev-shm-usage", "--disable-gpu"],
        }
      );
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
      this.captureBaselineDiskSnapshot(session);
      this.startExternalChatWatcher();
      this.startIdleTabReaper();
      this.emitStatus();
    };

    const deadline = Date.now() + 25_000;
    let contextSeenAt: number | null = null;

    while (Date.now() < deadline) {
      const probe = await page.evaluate<{
        isLogin: boolean;
        hasContext: boolean;
        charCount: number;
        preloaderVisible: boolean;
      }>(TAVERN_UI_PROBE_SCRIPT);

      if (probe.isLogin) {
        if (!skipAutoLogin) {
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
        this.loginUsers = await this.fetchLoginUsersInPage(session);
        this.emitStatus();
        return;
      }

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
      return await page.evaluate<TavernLoginUser[]>(TAVERN_FETCH_LOGIN_USERS_SCRIPT);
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
    return page.evaluate<{ ok: boolean; error?: string }, { handle: string; password: string }>(
      async ({ handle: h, password: p }) => {
        try {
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
      { handle, password }
    );
  }

  private async bindPageEvents(session: TavernPageSession): Promise<void> {
    const page = session.page;
    if (!page || page.isClosed()) return;
    await page.evaluate(TAVERN_BIND_PAGE_EVENTS_SCRIPT);
  }

  private async syncSessionSelectionMeta(session: TavernPageSession): Promise<void> {
    const page = session.page;
    if (!page || page.isClosed() || !session.ready) return;
    try {
      const meta = await page.evaluate<{
        characterId: number | null;
        characterName: string | null;
        characterAvatar: string | null;
        chatFile: string | null;
        isLiveGenerating: boolean;
      }>(TAVERN_CURRENT_META_SCRIPT);
      session.characterId = meta.characterId;
      session.characterName = meta.characterName;
      session.characterAvatar = meta.characterAvatar;
      session.chatFile = meta.chatFile;
      this.reconcileLiveGenerating(session, meta.isLiveGenerating);
    } catch {
      // ignore transient eval error
    }
  }

  private captureBaselineDiskSnapshot(session: TavernPageSession): void {
    const snap = readCharacterChatsDiskSnapshot(
      this.config.stDataDir,
      this.handle,
      session.characterAvatar
    );
    session.lastSyncedCharAvatar = session.characterAvatar ?? "";
    session.lastSyncedDiskSig = snap?.signature ?? "";
  }

  private markLocalMutationAndSnapshot(session: TavernPageSession): void {
    session.localWriteGraceUntil = Date.now() + 2_500;
    this.captureBaselineDiskSnapshot(session);
    if (session.postLocalSnapshotTimer) {
      clearTimeout(session.postLocalSnapshotTimer);
    }
    session.postLocalSnapshotTimer = setTimeout(() => {
      session.postLocalSnapshotTimer = null;
      if (!this.disposed && session.ready && !session.page.isClosed()) {
        this.captureBaselineDiskSnapshot(session);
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
      const alive = this.liveSessions();
      if (alive.length <= 1) return;
      const now = Date.now();
      for (const s of alive.slice(1)) {
        if (
          !s.isGenerating &&
          s.claimedForCharId === null &&
          s.characterId !== this.focusedCharacterId &&
          now - s.lastUsedAt > this.idleTabTtlMs
        ) {
          void this.closeExtraSession(s);
        }
      }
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
    if (!session.page.isClosed()) {
      await session.page.close().catch(() => {});
    }
  }

  private startExternalChatWatcher(): void {
    if (this.externalSyncPollTimer || !this.config.stDataDir || this.disposed) return;
    this.externalSyncPollTimer = setInterval(() => {
      if (this.disposed || !this.ready) return;

      for (const session of this.liveSessions()) {
        if (
          !session.ready ||
          session.isGenerating ||
          session.claimedForCharId !== null ||
          session.externalSyncInFlight ||
          Date.now() < session.localWriteGraceUntil ||
          session.characterId === null ||
          !session.characterAvatar
        ) {
          continue;
        }
        const snap = readCharacterChatsDiskSnapshot(
          this.config.stDataDir,
          this.handle,
          session.characterAvatar
        );
        if (!snap) continue;
        if (session.lastSyncedCharAvatar !== session.characterAvatar) {
          session.lastSyncedCharAvatar = session.characterAvatar;
          session.lastSyncedDiskSig = snap.signature;
          continue;
        }
        if (snap.signature === session.lastSyncedDiskSig) continue;
        if (snap.signature === session.externalSyncPendingSig && session.externalSyncDebounceTimer) {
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

    const snap = readCharacterChatsDiskSnapshot(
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
      const check = await session.page.evaluate<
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
        this.captureBaselineDiskSnapshot(session);
        return false;
      }
      if (!snap && !hasApiDiff) {
        return false;
      }

      if (hasApiDiff || snap) {
        await session.page.evaluate<
          void,
          { characterId: number; targetChat: string; chatFileChanged: boolean }
        >(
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
        this.captureBaselineDiskSnapshot(session);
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
    session.renderRefreshTimer = setTimeout(() => {
      session.renderRefreshTimer = null;
      if (!this.disposed && !session.isGenerating && session.ready && !session.page.isClosed()) {
        void this.extractChatState(session)
          .then((state) => {
            this.sessionManager.emitExternal("tavern_chat_updated", "tavern", { state });
          })
          .catch(() => {});
      }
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
    if (!page || page.isClosed() || !session.ready || !session.isGenerating) return;
    try {
      const snap = await page.evaluate<{
        isLiveGenerating: boolean;
        mesId: number | null;
        text: string;
        reasoning: string;
      } | null>(TAVERN_STREAM_DELTA_SCRIPT);

      if (!snap) return;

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
    }
  }

  private scheduleFinalization(session: TavernPageSession, notifyBark: boolean): void {
    this.clearFinalizationTimers(session);
    // Wait 450ms for MVU & JS-Slash-Runner scripts to finish mutating DOM/variables
    session.finalizeTimer = setTimeout(() => {
      session.finalizeTimer = null;
      void this.runFinalization(session, notifyBark);
    }, 450);
    session.finalizeTimer.unref();
  }

  private async runFinalization(session: TavernPageSession, notifyBark: boolean): Promise<void> {
    if (this.disposed || !session.ready || session.page.isClosed()) return;
    session.isGenerating = false;
    session.sawLiveGenerating = false;
    session.generationStartedAt = 0;
    try {
      const state = await this.extractChatState(session);
      const emittedCharId = state.character?.id ?? session.characterId;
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
        session.delayedCheckTimer = setTimeout(() => {
          session.delayedCheckTimer = null;
          if (this.disposed || session.isGenerating || !session.ready || session.page.isClosed()) {
            return;
          }
          void this.extractChatState(session)
            .then((nextState) => {
              const updated = nextState.messages.find((m) => m.mesId === prevMesId);
              if (updated && updated.renderedHash !== prevHash) {
                updated.isStreaming = false;
                this.sessionManager.emitExternal("tavern_message_finalized", "tavern", {
                  characterId: nextState.character?.id ?? session.characterId,
                  chatFile: nextState.chatFile,
                  message: updated,
                  variables: nextState.variables,
                  isGenerating: false,
                });
              }
            })
            .catch(() => {});
        }, 1200);
        session.delayedCheckTimer.unref();
      }
    } catch {
      this.emitStatus();
    }
  }

  private async extractCharactersInternal(session: TavernPageSession): Promise<TavernCharacter[]> {
    const page = session.page;
    if (!page || page.isClosed() || !session.ready) return [];
    const raw = await page.evaluate<
      Array<{
        id: number;
        name: string;
        avatar: string;
        chat: string | null;
        lastChatRaw: unknown;
        tags: string[];
        tagline: string;
      }>
    >(TAVERN_EXTRACT_CHARACTERS_SCRIPT);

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

    const extracted = await session.page.evaluate<{
      userName: string;
      messages: RawExtractedMessage[];
      variables: Record<string, unknown>;
      totalMessageCount: number;
      hasMore: boolean;
      isLiveGenerating: boolean;
    }>(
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

  private async acquireSessionForCharacter(
    characterId: number
  ): Promise<{ session: TavernPageSession; reusedExistingChar: boolean }> {
    return this.enqueuePool(async () => {
      await this.ensureInitialized();
      if (!this.ready) {
        throw httpError(409, "Tavern is not logged in");
      }

      const alive = this.liveSessions();

      // 1. Existing tab already holding or claimed for this character
      const existing = alive.find(
        (s) => s.ready && (s.characterId === characterId || s.claimedForCharId === characterId)
      );
      if (existing) {
        existing.claimedForCharId = characterId;
        existing.lastUsedAt = Date.now();
        return { session: existing, reusedExistingChar: existing.characterId === characterId };
      }

      // 2. Idle tab with no character loaded yet
      const blankIdle = alive.find(
        (s) => s.ready && !s.isGenerating && s.claimedForCharId === null && s.characterId === null
      );
      if (blankIdle) {
        blankIdle.claimedForCharId = characterId;
        blankIdle.lastUsedAt = Date.now();
        return { session: blankIdle, reusedExistingChar: false };
      }

      // 3. Allocate a new Playwright tab in the shared context if under pool cap
      if (alive.length < this.maxPages) {
        const spawned = await this.createAndInitSession(undefined, true);
        if (!spawned.ready || this.needsLogin) {
          throw httpError(409, "Tavern is not logged in");
        }
        spawned.claimedForCharId = characterId;
        spawned.lastUsedAt = Date.now();
        return { session: spawned, reusedExistingChar: false };
      }

      // 4. Pool is at capacity: evict LRU idle, non-generating, unclaimed tab
      const candidates = alive
        .filter((s) => s.ready && !s.isGenerating && s.claimedForCharId === null)
        .sort((a, b) => a.lastUsedAt - b.lastUsedAt);
      const victim = candidates[0];
      if (!victim) {
        throw httpError(
          429,
          `同时生成的角色会话已达上限（${this.maxPages} 个），请等待其中一个完成或先停止`
        );
      }

      this.clearFinalizationTimers(victim);
      this.clearSessionExternalTimers(victim);
      victim.lastGenerationError = null;
      victim.claimedForCharId = characterId;
      victim.lastUsedAt = Date.now();
      return { session: victim, reusedExistingChar: false };
    });
  }

  private async resolveSessionForAction(characterId?: number): Promise<TavernPageSession> {
    await this.ensureInitialized();
    if (!this.ready) {
      throw httpError(409, "Tavern is not logged in");
    }

    const targetId = characterId ?? this.focusedCharacterId;
    if (targetId !== null) {
      const hit = this.liveSessions().find((s) => s.ready && s.characterId === targetId);
      if (hit) {
        hit.lastUsedAt = Date.now();
        return hit;
      }
      await this.selectCharacter({ characterId: targetId });
      const loaded = this.liveSessions().find((s) => s.ready && s.characterId === targetId);
      if (!loaded) {
        throw httpError(409, "角色会话不可用，请重试");
      }
      loaded.lastUsedAt = Date.now();
      return loaded;
    }

    const fallback = this.getControlSession();
    if (!fallback || !fallback.ready) {
      throw httpError(409, "Tavern is not logged in");
    }
    fallback.lastUsedAt = Date.now();
    return fallback;
  }

  async getStatus(): Promise<{ status: TavernStatus; loginUsers?: TavernLoginUser[] }> {
    if (!this.config.tavernEnabled) {
      return { status: this.buildStatus() };
    }
    try {
      await this.ensureInitialized();
      const ctrl = this.getControlSession();
      if (this.ready && ctrl && !ctrl.isGenerating) {
        await this.syncSessionSelectionMeta(ctrl);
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
        await this.closeExtraSession(extra);
      }
      const primary = this.getControlSession();
      if (!primary) {
        throw httpError(503, "Tavern browser page unavailable");
      }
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
    });
  }

  async reload(): Promise<{ status: TavernStatus; characters: TavernCharacter[] }> {
    return this.enqueuePool(async () => {
      await this.ensureInitialized();
      for (const extra of this.liveSessions().slice(1)) {
        await this.closeExtraSession(extra);
      }
      const primary = this.getControlSession();
      if (!primary) {
        throw httpError(503, "Tavern browser page unavailable");
      }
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
    });
  }

  async listCharacters(): Promise<{ status: TavernStatus; characters: TavernCharacter[] }> {
    return this.enqueuePool(async () => {
      await this.ensureInitialized();
      const alive = this.liveSessions();
      const idlePrimary = alive.find((s) => s.ready && !s.isGenerating) ?? null;

      if (this.ready && idlePrimary) {
        await this.syncSessionSelectionMeta(idlePrimary);
        const res = await idlePrimary.page
          .evaluate<{ changedSet?: boolean; activeDeleted?: boolean }>(
            TAVERN_REFRESH_CHARACTERS_SCRIPT
          )
          .catch(() => undefined);

        if (res?.activeDeleted) {
          await idlePrimary.page.reload({ waitUntil: "domcontentloaded", timeout: 30_000 });
          await this.waitForAppOrLogin(idlePrimary, false);
          for (const other of alive) {
            if (other !== idlePrimary && !other.isGenerating && !other.page.isClosed()) {
              await this.closeExtraSession(other);
            }
          }
          this.emitStatus();
        } else if (res?.changedSet) {
          await this.syncSessionSelectionMeta(idlePrimary);
          this.captureBaselineDiskSnapshot(idlePrimary);
          for (const other of alive) {
            if (other === idlePrimary || other.page.isClosed() || other.isGenerating) continue;
            const otherRes = await other.page
              .evaluate<{ changedSet?: boolean; activeDeleted?: boolean }>(
                TAVERN_REFRESH_CHARACTERS_SCRIPT
              )
              .catch(() => undefined);
            if (otherRes?.activeDeleted) {
              await this.closeExtraSession(other);
            } else {
              await this.syncSessionSelectionMeta(other);
              this.captureBaselineDiskSnapshot(other);
            }
          }
          // Reconcile any generating tabs whose numeric index may have shifted
          const freshList = await this.extractCharactersInternal(idlePrimary);
          for (const genSess of this.liveSessions()) {
            if (!genSess.isGenerating || !genSess.characterAvatar) continue;
            const moved = freshList.find((c) => c.avatar === genSess.characterAvatar);
            if (moved && moved.id !== genSess.characterId) {
              if (this.focusedCharacterId === genSess.characterId) {
                this.focusedCharacterId = moved.id;
              }
              genSess.characterId = moved.id;
            }
          }
          this.emitStatus();
        }
      }

      const reader = idlePrimary ?? this.getControlSession();
      const characters =
        this.ready && reader ? await this.extractCharactersInternal(reader) : [];
      return { status: this.buildStatus(), characters };
    });
  }

  async listCharacterChats(
    characterId: number
  ): Promise<{ characterId: number; chats: TavernChatFile[] }> {
    await this.ensureInitialized();
    const targetSession =
      this.liveSessions().find((s) => s.ready && s.characterId === characterId) ??
      this.getControlSession();
    if (!this.ready || !targetSession) {
      throw httpError(409, "Tavern is not logged in");
    }

    const rawChats = await targetSession.page.evaluate<
      Array<{
        fileName: string;
        lastMessage: string;
        messageCount: number;
        updatedAtRaw: unknown;
        isCurrent: boolean;
      }>,
      number
    >(async (charId) => {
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
    }, characterId);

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
  }

  async selectCharacter(input: TavernSelectInput): Promise<{ state: TavernChatState }> {
    const { session } = await this.acquireSessionForCharacter(input.characterId);
    return this.enqueueOnSession(session, async () => {
      try {
        if (!this.ready || !session.ready || session.page.isClosed()) {
          throw httpError(409, "Tavern is not logged in");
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

          try {
            await session.page.evaluate<
              void,
              { characterId: number; chatFile?: string; createNew?: boolean }
            >(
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
              }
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
        if (session.claimedForCharId === input.characterId) {
          session.claimedForCharId = null;
        }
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

    const session = await this.resolveSessionForAction(options?.characterId);
    if (options?.beforeMesId === undefined) {
      return this.enqueueOnSession(session, async () => {
        if (!session.isGenerating) {
          await this.syncExternalChatIfStale(session, { allowChatSwitch: true });
        }
        const state = await this.extractChatState(session, options);
        return { state };
      });
    }
    const state = await this.extractChatState(session, options);
    return { state };
  }

  async sendMessage(
    text: string,
    characterId?: number
  ): Promise<{ ok: true; state: TavernChatState }> {
    const clean = String(text || "").trim();
    if (!clean) {
      throw httpError(400, "text is required");
    }
    const session = await this.resolveSessionForAction(characterId);
    return this.enqueueOnSession(session, async () => {
      if (!this.ready || !session.ready || session.page.isClosed()) {
        throw httpError(409, "Tavern is not logged in");
      }
      if (characterId !== undefined) {
        this.focusedCharacterId = characterId;
      }
      session.lastUsedAt = Date.now();

      await this.syncExternalChatIfStale(session, { allowChatSwitch: true });

      await session.page.evaluate<void, string>((msgText) => {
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
      }, clean);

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
    });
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
    const stopped = await session.page
      .evaluate<boolean>(`(() => {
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
      })()`)
      .catch(() => false);

    if (stopped || wasGenerating) {
      this.stopStreamPolling(session);
      session.isGenerating = false;
      session.sawLiveGenerating = false;
      session.generationStartedAt = 0;
      this.emitStatus();
    }
    return { stopped: Boolean(stopped || wasGenerating) };
  }

  async regenerate(characterId?: number): Promise<{ ok: true }> {
    const session = await this.resolveSessionForAction(characterId);
    return this.enqueueOnSession(session, async () => {
      if (!this.ready || !session.ready || session.page.isClosed()) {
        throw httpError(409, "Tavern is not logged in");
      }
      if (characterId !== undefined) {
        this.focusedCharacterId = characterId;
      }
      session.lastUsedAt = Date.now();
      await this.syncExternalChatIfStale(session, { allowChatSwitch: true });
      await session.page.evaluate(`(() => {
        const st = window.SillyTavern;
        const ctx = st && typeof st.getContext === "function" ? st.getContext() : null;
        if (ctx && typeof ctx.generate === "function") {
          void ctx.generate("regenerate");
          return;
        }
        const btn = document.querySelector("#option_regenerate");
        if (btn) btn.click();
      })()`);
      this.clearFinalizationTimers(session);
      session.lastGenerationError = null;
      session.isGenerating = true;
      session.generationStartedAt = Date.now();
      session.sawLiveGenerating = false;
      session.lastDeltaKey = "";
      this.emitStatus();
      this.startStreamPolling(session);
      return { ok: true };
    });
  }

  async continueGeneration(characterId?: number): Promise<{ ok: true }> {
    const session = await this.resolveSessionForAction(characterId);
    return this.enqueueOnSession(session, async () => {
      if (!this.ready || !session.ready || session.page.isClosed()) {
        throw httpError(409, "Tavern is not logged in");
      }
      if (characterId !== undefined) {
        this.focusedCharacterId = characterId;
      }
      session.lastUsedAt = Date.now();
      await this.syncExternalChatIfStale(session, { allowChatSwitch: true });
      await session.page.evaluate(`(() => {
        const st = window.SillyTavern;
        const ctx = st && typeof st.getContext === "function" ? st.getContext() : null;
        if (ctx && typeof ctx.generate === "function") {
          void ctx.generate("continue");
          return;
        }
        const btn = document.querySelector("#option_continue");
        if (btn) btn.click();
      })()`);
      this.clearFinalizationTimers(session);
      session.lastGenerationError = null;
      session.isGenerating = true;
      session.generationStartedAt = Date.now();
      session.sawLiveGenerating = false;
      session.lastDeltaKey = "";
      this.emitStatus();
      this.startStreamPolling(session);
      return { ok: true };
    });
  }

  async swipe(
    mesId: number,
    direction: TavernSwipeDirection,
    characterId?: number
  ): Promise<{ message: TavernMessage | null; state: TavernChatState }> {
    const session = await this.resolveSessionForAction(characterId);
    return this.enqueueOnSession(session, async () => {
      if (!this.ready || !session.ready || session.page.isClosed()) {
        throw httpError(409, "Tavern is not logged in");
      }
      session.lastUsedAt = Date.now();

      await session.page.evaluate<void, { mesId: number; direction: TavernSwipeDirection }>(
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
    });
  }

  async editMessage(
    mesId: number,
    text: string,
    characterId?: number
  ): Promise<{ message: TavernMessage | null; state: TavernChatState }> {
    const session = await this.resolveSessionForAction(characterId);
    return this.enqueueOnSession(session, async () => {
      if (!this.ready || !session.ready || session.page.isClosed()) {
        throw httpError(409, "Tavern is not logged in");
      }
      session.lastUsedAt = Date.now();

      await session.page.evaluate<void, { mesId: number; text: string }>(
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
    });
  }

  async deleteMessage(
    mesId: number,
    characterId?: number
  ): Promise<{ ok: true; state: TavernChatState }> {
    const session = await this.resolveSessionForAction(characterId);
    return this.enqueueOnSession(session, async () => {
      if (!this.ready || !session.ready || session.page.isClosed()) {
        throw httpError(409, "Tavern is not logged in");
      }
      session.lastUsedAt = Date.now();

      await session.page.evaluate<void, number>(async (targetId) => {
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
      }, mesId);

      await new Promise((r) => setTimeout(r, 250));
      const state = await this.extractChatState(session);
      this.markLocalMutationAndSnapshot(session);
      this.sessionManager.emitExternal("tavern_chat_updated", "tavern", { state });
      return { ok: true, state };
    });
  }

  async runSlash(
    command: string,
    characterId?: number
  ): Promise<{ ok: true; result?: string; state: TavernChatState }> {
    const clean = String(command || "").trim();
    if (!clean) {
      throw httpError(400, "command is required");
    }
    const session = await this.resolveSessionForAction(characterId);
    return this.enqueueOnSession(session, async () => {
      if (!this.ready || !session.ready || session.page.isClosed()) {
        throw httpError(409, "Tavern is not logged in");
      }
      session.lastUsedAt = Date.now();

      const result = await session.page.evaluate<string | undefined, string>(async (cmd) => {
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
      }, clean);

      await new Promise((r) => setTimeout(r, 250));
      const state = await this.extractChatState(session);
      this.markLocalMutationAndSnapshot(session);
      this.sessionManager.emitExternal("tavern_chat_updated", "tavern", { state });
      return { ok: true, ...(result !== undefined ? { result } : {}), state };
    });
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
      try {
        await ctx.close();
      } catch {
        // ignore close failure
      }
    }
  }
}
