import fs from "node:fs";
import os from "node:os";
import path from "node:path";

export type NoSandboxMode = "auto" | "force_on" | "force_off";

export interface LinuxSandboxProbeDeps {
  platform?: NodeJS.Platform;
  getuid?: () => number;
  existsSync?: (p: string) => boolean;
  readFileSync?: (p: string, enc: BufferEncoding) => string;
}

export interface LinuxSandboxProbeResult {
  restricted: boolean;
  reason: string | null;
}

export interface FallbackExecutableOptions {
  platform?: NodeJS.Platform;
  arch?: string;
  homeDir?: string;
  env?: NodeJS.ProcessEnv;
  cacheDirs?: string[];
  systemPaths?: string[];
  maxCandidates?: number;
}

export interface StaleLockCleanupDeps {
  platform?: NodeJS.Platform;
  hostname?: () => string;
  kill?: (pid: number, signal: number) => void;
  lstatSync?: (p: string) => { isSymbolicLink: () => boolean };
  readlinkSync?: (p: string) => string;
  rmSync?: (p: string, opts: { force: boolean }) => void;
}

export function resolveNoSandboxMode(
  explicitOption?: boolean,
  envValue: string | undefined = process.env.RELAY_TAVERN_NO_SANDBOX
): NoSandboxMode {
  if (explicitOption === true) return "force_on";
  if (explicitOption === false) return "force_off";
  const normalized = (envValue ?? "").trim().toLowerCase();
  if (!normalized || normalized === "auto") return "auto";
  if (normalized === "1" || normalized === "true" || normalized === "yes" || normalized === "on") {
    return "force_on";
  }
  if (normalized === "0" || normalized === "false" || normalized === "no" || normalized === "off") {
    return "force_off";
  }
  return "auto";
}

export function detectLinuxSandboxRestriction(
  deps?: LinuxSandboxProbeDeps
): LinuxSandboxProbeResult {
  const platform = deps?.platform ?? process.platform;
  if (platform !== "linux") {
    return { restricted: false, reason: null };
  }

  const getuid =
    deps?.getuid ?? (typeof process.getuid === "function" ? process.getuid : undefined);
  if (getuid) {
    try {
      if (getuid() === 0) {
        return { restricted: true, reason: "running as root (uid=0)" };
      }
    } catch {
      // ignore
    }
  }

  const exists = deps?.existsSync ?? fs.existsSync;
  const readText = (filePath: string): string | null => {
    try {
      if (deps?.readFileSync) {
        return deps.readFileSync(filePath, "utf8");
      }
      return fs.readFileSync(filePath, "utf8");
    } catch {
      return null;
    }
  };

  try {
    if (exists("/.dockerenv") || exists("/.containerenv")) {
      return { restricted: true, reason: "container environment detected" };
    }
  } catch {
    // ignore
  }

  const cgroup = readText("/proc/1/cgroup");
  if (cgroup && /(?:docker|containerd|kubepods|lxc|podman)/i.test(cgroup)) {
    return { restricted: true, reason: "container cgroup detected" };
  }

  const unprivClone = readText("/proc/sys/kernel/unprivileged_userns_clone")?.trim();
  if (unprivClone === "0") {
    return { restricted: true, reason: "kernel.unprivileged_userns_clone=0" };
  }

  const apparmorUserns = readText(
    "/proc/sys/kernel/apparmor_restrict_unprivileged_userns"
  )?.trim();
  if (apparmorUserns === "1") {
    return {
      restricted: true,
      reason: "kernel.apparmor_restrict_unprivileged_userns=1",
    };
  }

  return { restricted: false, reason: null };
}

export function isMissingBrowserExecutableError(err: unknown): boolean {
  const msg = err instanceof Error ? err.message : String(err ?? "");
  return (
    /executable doesn'?t exist/i.test(msg) ||
    /please run the following command to download new browsers/i.test(msg) ||
    /npx playwright install/i.test(msg) ||
    (/ENOENT/i.test(msg) && /(?:chrom|headless[-_]shell|playwright)/i.test(msg))
  );
}

export function isChromiumSandboxLaunchError(err: unknown): boolean {
  if (isMissingBrowserExecutableError(err)) {
    return false;
  }
  const msg = err instanceof Error ? err.message : String(err ?? "");
  if (/SingletonLock|ProcessSingleton/i.test(msg)) {
    return false;
  }
  if (
    /no usable sandbox|suid sandbox|apparmor|clone_newuser|unprivileged_userns|user.?namespace|zygote_host_impl|--no-sandbox|setuid_sandbox_host|namespace_sandbox/i.test(
      msg
    )
  ) {
    return true;
  }
  if (
    /(?:operation not permitted|permission denied)/i.test(msg) &&
    /(?:sandbox|zygote|uid_map|launchPersistentContext|chrom|browser)/i.test(msg)
  ) {
    return true;
  }
  if (
    /target page, context or browser has been closed|browser has been closed/i.test(msg) &&
    /(?:SIGTRAP|SIGABRT|signal=5|signal=6|exitCode=1|sandbox|zygote|apparmor)/i.test(msg)
  ) {
    return true;
  }
  return false;
}

export function isTransientNavigationEvalError(err: unknown): boolean {
  const msg = err instanceof Error ? err.message : String(err ?? "");
  return (
    /execution context was destroyed/i.test(msg) ||
    /cannot find context with specified id/i.test(msg) ||
    /most likely because of a navigation/i.test(msg) ||
    /navigating frame was detached/i.test(msg)
  );
}

export function isClosedContextError(err: unknown): boolean {
  const msg = err instanceof Error ? err.message : String(err ?? "");
  return /target page, context or browser has been closed|browser has been closed|context has been closed/i.test(
    msg
  );
}

function isExecutableFile(filePath: string, platform: NodeJS.Platform): boolean {
  try {
    const stat = fs.statSync(filePath);
    if (!stat.isFile()) return false;
    if (platform !== "win32") {
      fs.accessSync(filePath, fs.constants.X_OK);
    }
    return true;
  } catch {
    return false;
  }
}

function headlessShellSubpaths(platform: NodeJS.Platform, arch: string): string[] {
  if (platform === "linux") {
    return arch === "arm64"
      ? [
          path.join("chrome-headless-shell-linux-arm64", "chrome-headless-shell"),
          path.join("chrome-linux", "headless_shell"),
          path.join("chrome-headless-shell-linux64", "chrome-headless-shell"),
        ]
      : [
          path.join("chrome-headless-shell-linux64", "chrome-headless-shell"),
          path.join("chrome-linux", "headless_shell"),
          path.join("chrome-headless-shell-linux-arm64", "chrome-headless-shell"),
        ];
  }
  if (platform === "darwin") {
    return arch === "arm64"
      ? [
          path.join("chrome-headless-shell-mac-arm64", "chrome-headless-shell"),
          path.join("chrome-headless-shell-mac-x64", "chrome-headless-shell"),
        ]
      : [
          path.join("chrome-headless-shell-mac-x64", "chrome-headless-shell"),
          path.join("chrome-headless-shell-mac-arm64", "chrome-headless-shell"),
        ];
  }
  return [
    path.join("chrome-headless-shell-win64", "chrome-headless-shell.exe"),
    path.join("chrome-win", "headless_shell.exe"),
  ];
}

function fullChromiumSubpaths(platform: NodeJS.Platform, arch: string): string[] {
  if (platform === "linux") {
    return arch === "arm64"
      ? [
          path.join("chrome-linux-arm64", "chrome"),
          path.join("chrome-linux", "chrome"),
          path.join("chrome-linux64", "chrome"),
        ]
      : [
          path.join("chrome-linux64", "chrome"),
          path.join("chrome-linux", "chrome"),
          path.join("chrome-linux-arm64", "chrome"),
        ];
  }
  if (platform === "darwin") {
    return arch === "arm64"
      ? [
          path.join(
            "chrome-mac-arm64",
            "Google Chrome for Testing.app",
            "Contents",
            "MacOS",
            "Google Chrome for Testing"
          ),
          path.join("chrome-mac", "Chromium.app", "Contents", "MacOS", "Chromium"),
        ]
      : [
          path.join(
            "chrome-mac-x64",
            "Google Chrome for Testing.app",
            "Contents",
            "MacOS",
            "Google Chrome for Testing"
          ),
          path.join("chrome-mac", "Chromium.app", "Contents", "MacOS", "Chromium"),
        ];
  }
  return [path.join("chrome-win64", "chrome.exe"), path.join("chrome-win", "chrome.exe")];
}

function defaultCacheDirs(
  platform: NodeJS.Platform,
  homeDir: string,
  env: NodeJS.ProcessEnv
): string[] {
  const dirs: string[] = [];
  const custom = env.PLAYWRIGHT_BROWSERS_PATH?.trim();
  if (custom && custom !== "0") {
    dirs.push(path.resolve(custom));
  }
  if (platform === "linux") {
    dirs.push(path.join(homeDir, ".cache", "ms-playwright"));
  } else if (platform === "darwin") {
    dirs.push(path.join(homeDir, "Library", "Caches", "ms-playwright"));
  } else if (platform === "win32") {
    const localAppData = env.LOCALAPPDATA?.trim() || path.join(homeDir, "AppData", "Local");
    dirs.push(path.join(localAppData, "ms-playwright"));
  }
  return Array.from(new Set(dirs));
}

function defaultSystemPaths(platform: NodeJS.Platform): string[] {
  if (platform === "linux") {
    return [
      "/usr/bin/chromium",
      "/usr/bin/chromium-browser",
      "/usr/bin/google-chrome",
      "/usr/bin/google-chrome-stable",
      "/snap/bin/chromium",
    ];
  }
  if (platform === "darwin") {
    return [
      "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
      "/Applications/Chromium.app/Contents/MacOS/Chromium",
    ];
  }
  return [];
}

/**
 * Discovers installed Chromium / chrome-headless-shell binaries when Playwright's
 * pinned revision executable is absent (e.g., after an npm upgrade without running
 * `npx playwright install`). Returns newest cached revisions first, then system Chrome.
 */
export function findFallbackChromiumExecutables(options?: FallbackExecutableOptions): string[] {
  const platform = options?.platform ?? process.platform;
  const arch = options?.arch ?? process.arch;
  const homeDir = options?.homeDir ?? os.homedir();
  const env = options?.env ?? process.env;
  const maxCandidates = options?.maxCandidates ?? 4;
  const cacheDirs = options?.cacheDirs ?? defaultCacheDirs(platform, homeDir, env);
  const systemPaths = options?.systemPaths ?? defaultSystemPaths(platform);

  const candidates: string[] = [];
  const seen = new Set<string>();
  const addCandidate = (p: string): void => {
    if (candidates.length >= maxCandidates) return;
    if (seen.has(p)) return;
    if (isExecutableFile(p, platform)) {
      seen.add(p);
      candidates.push(p);
    }
  };

  const shellSubs = headlessShellSubpaths(platform, arch);
  const fullSubs = fullChromiumSubpaths(platform, arch);

  for (const cacheDir of cacheDirs) {
    if (candidates.length >= maxCandidates) break;
    let entries: fs.Dirent[];
    try {
      entries = fs.readdirSync(cacheDir, { withFileTypes: true });
    } catch {
      continue;
    }

    const shellRevs: Array<{ rev: number; name: string }> = [];
    const fullRevs: Array<{ rev: number; name: string }> = [];
    for (const entry of entries) {
      if (!entry.isDirectory()) continue;
      const shellMatch = entry.name.match(/^chromium_headless_shell-(\d+)$/);
      if (shellMatch) {
        shellRevs.push({ rev: Number(shellMatch[1]), name: entry.name });
        continue;
      }
      const fullMatch = entry.name.match(/^chromium-(\d+)$/);
      if (fullMatch) {
        fullRevs.push({ rev: Number(fullMatch[1]), name: entry.name });
      }
    }

    shellRevs.sort((a, b) => b.rev - a.rev);
    fullRevs.sort((a, b) => b.rev - a.rev);

    for (const item of shellRevs) {
      for (const sub of shellSubs) {
        addCandidate(path.join(cacheDir, item.name, sub));
      }
    }
    for (const item of fullRevs) {
      for (const sub of fullSubs) {
        addCandidate(path.join(cacheDir, item.name, sub));
      }
    }
  }

  for (const sysPath of systemPaths) {
    addCandidate(sysPath);
  }

  return candidates;
}

/**
 * Safely removes stale Chromium `SingletonLock` / `SingletonSocket` / `SingletonCookie`
 * files left behind after an unclean process kill on the same host (only when the recorded
 * PID is confirmed dead via ESRCH). Never removes a lock held by a live process.
 */
export function cleanupStaleChromiumProfileLocks(
  profileDir: string,
  deps?: StaleLockCleanupDeps
): boolean {
  const platform = deps?.platform ?? process.platform;
  if (platform === "win32") return false;

  const lockPath = path.join(profileDir, "SingletonLock");
  const lstatFn = deps?.lstatSync ?? ((p: string) => fs.lstatSync(p));
  const readlinkFn = deps?.readlinkSync ?? ((p: string) => fs.readlinkSync(p));
  const rmFn = deps?.rmSync ?? ((p: string, opts: { force: boolean }) => fs.rmSync(p, opts));

  let linkTarget: string;
  try {
    const stat = lstatFn(lockPath);
    if (!stat.isSymbolicLink()) return false;
    linkTarget = readlinkFn(lockPath);
  } catch {
    return false;
  }

  const sepIdx = linkTarget.lastIndexOf("-");
  if (sepIdx <= 0) return false;
  const lockHost = linkTarget.slice(0, sepIdx);
  const pidStr = linkTarget.slice(sepIdx + 1);
  if (!/^\d+$/.test(pidStr)) return false;
  const pid = Number(pidStr);
  if (!Number.isSafeInteger(pid) || pid <= 0) return false;

  const currentHost = (deps?.hostname ?? os.hostname)();
  if (lockHost !== currentHost) return false;

  const killFn = deps?.kill ?? ((p: number, s: number) => process.kill(p, s));
  try {
    killFn(pid, 0);
    // Process still exists -> lock is live, do NOT remove
    return false;
  } catch (err) {
    const code = (err as NodeJS.ErrnoException)?.code;
    if (code !== "ESRCH") {
      // EPERM or other error means process may still be alive -> do NOT remove
      return false;
    }
  }

  for (const name of ["SingletonLock", "SingletonSocket", "SingletonCookie"]) {
    try {
      rmFn(path.join(profileDir, name), { force: true });
    } catch {
      // ignore
    }
  }
  return true;
}

/**
 * Converts verbose Playwright / Chromium startup failures (including ASCII box art)
 * into a concise, actionable, secret-free error message for logs and client UI.
 */
export function formatTavernLaunchError(err: unknown): string {
  const raw = err instanceof Error ? err.message : String(err ?? "Unknown Tavern startup error");
  if (isMissingBrowserExecutableError(err)) {
    const pathMatch = raw.match(/Executable doesn'?t exist at ([^\r\n]+)/i);
    const missingHint = pathMatch?.[1] ? `（缺失：${pathMatch[1].trim().slice(0, 140)}）` : "";
    return `无头浏览器可执行文件缺失${missingHint}，请在服务端执行 npx playwright install chromium，或设置 RELAY_TAVERN_EXECUTABLE_PATH。`;
  }
  if (isChromiumSandboxLaunchError(err)) {
    return "Chromium 沙箱启动失败（Linux AppArmor/容器限制了无特权命名空间），请确认未设置 RELAY_TAVERN_NO_SANDBOX=0 或开启 RELAY_TAVERN_NO_SANDBOX=1。";
  }
  if (/SingletonLock|ProcessSingleton/i.test(raw)) {
    return "Chromium 配置文件锁冲突（SingletonLock），请清理残留无头浏览器进程后重试。";
  }
  if (/ECONNREFUSED|ERR_CONNECTION_REFUSED/i.test(raw)) {
    return "无法连接到 SillyTavern 服务（连接被拒绝），请确认 SillyTavern 正在运行且 ST_URL 配置正确。";
  }
  if (/Timed out waiting for SillyTavern UI to initialize/i.test(raw)) {
    return "等待 SillyTavern 页面就绪超时，请检查 SillyTavern 服务响应与登录状态。";
  }

  const cleaned = raw
    .replace(/[╔╗╚╝║═]+/g, " ")
    .replace(
      /(password|token|cookie|authorization|secret|bearer)(\s*[:=]\s*)[^\s,;'"}\]]+/gi,
      "$1$2<REDACTED>"
    )
    .replace(/\s+/g, " ")
    .trim();

  if (!cleaned) {
    return "酒馆无头引擎启动失败";
  }
  return cleaned.length > 260 ? `${cleaned.slice(0, 257)}…` : cleaned;
}
