import crypto from "node:crypto";
import type { FastifyReply, FastifyRequest } from "fastify";
import { isLoopbackHost } from "./config.js";

const SCOPED_TOKEN_VERSION = "v1";
const SENSITIVE_QUERY_KEYS = new Set([
  "token",
  "sig",
  "secret",
  "auth",
  "key",
  "password",
  "apikey",
  "api_key",
  "access_token",
]);

function constantTimeEquals(a: string, b: string): boolean {
  const bufA = Buffer.from(a, "utf8");
  const bufB = Buffer.from(b, "utf8");
  if (bufA.length !== bufB.length) {
    return false;
  }
  return crypto.timingSafeEqual(bufA, bufB);
}

/**
 * Constant-time token comparison. Fail-closed: an empty expected token NEVER authenticates.
 */
export function verifyToken(candidate: string | undefined, expected: string): boolean {
  if (!expected || !candidate) {
    return false;
  }
  return constantTimeEquals(candidate, expected);
}

export function isLoopbackAddress(remoteAddress: string | undefined): boolean {
  if (!remoteAddress) return false;
  const raw = remoteAddress.trim().toLowerCase().split("%")[0] || "";
  if (!raw) return false;
  if (raw === "::1" || raw === "0:0:0:0:0:0:0:1") {
    return true;
  }
  const v4 = raw.startsWith("::ffff:") ? raw.slice(7) : raw;
  return /^127(?:\.(?:25[0-5]|2[0-4]\d|1?\d?\d)){3}$/.test(v4);
}

/**
 * Signs a short-lived or scoped HMAC-SHA256 token bound cryptographically to `scope`.
 * Format: `v1.<expiresAtMs>.<nonceHex>.<hmacBase64Url>`
 */
export function signScopedToken(
  secret: string,
  scope: string,
  ttlSec = 3600,
  nowMs = Date.now()
): string {
  if (!secret) {
    throw new Error("signScopedToken requires a non-empty secret");
  }
  if (!scope) {
    throw new Error("signScopedToken requires a non-empty scope");
  }
  if (!Number.isFinite(ttlSec) || ttlSec <= 0) {
    throw new Error("signScopedToken requires a positive finite ttlSec");
  }
  const expiresAtMs = Math.floor(nowMs + ttlSec * 1000);
  const nonce = crypto.randomBytes(12).toString("hex");
  const mac = crypto
    .createHmac("sha256", secret)
    .update(`${SCOPED_TOKEN_VERSION}.${expiresAtMs}.${nonce}.${scope}`)
    .digest("base64url");
  return `${SCOPED_TOKEN_VERSION}.${expiresAtMs}.${nonce}.${mac}`;
}

/**
 * Verifies a scoped HMAC token against `secret`, `expectedScope`, and expiration timestamp.
 */
export function verifyScopedToken(
  secret: string,
  token: string | undefined,
  expectedScope: string,
  nowMs = Date.now()
): boolean {
  if (!secret || !token || !expectedScope) {
    return false;
  }
  const parts = token.trim().split(".");
  if (parts.length !== 4) {
    return false;
  }
  const [ver, expStr, nonce, sig] = parts;
  if (
    ver !== SCOPED_TOKEN_VERSION ||
    !expStr ||
    !/^\d+$/.test(expStr) ||
    !nonce ||
    !/^[a-f0-9]{16,64}$/i.test(nonce) ||
    !sig
  ) {
    return false;
  }
  const expiresAtMs = Number(expStr);
  if (!Number.isSafeInteger(expiresAtMs) || nowMs > expiresAtMs) {
    return false;
  }
  const expectedSig = crypto
    .createHmac("sha256", secret)
    .update(`${SCOPED_TOKEN_VERSION}.${expStr}.${nonce}.${expectedScope}`)
    .digest("base64url");
  return constantTimeEquals(sig, expectedSig);
}

/**
 * Redacts sensitive query parameters (`token`, `sig`, `secret`, etc.) from request URLs for safe logging.
 */
export function redactSensitiveUrl(rawUrl: string | undefined): string {
  if (!rawUrl) return "";
  const qIdx = rawUrl.indexOf("?");
  if (qIdx === -1) return rawUrl;
  const base = rawUrl.slice(0, qIdx);
  const hashIdx = rawUrl.indexOf("#", qIdx);
  const rawQuery = hashIdx === -1 ? rawUrl.slice(qIdx + 1) : rawUrl.slice(qIdx + 1, hashIdx);
  const suffix = hashIdx === -1 ? "" : rawUrl.slice(hashIdx);
  if (!rawQuery) return rawUrl;

  const redactedParts = rawQuery.split("&").map((pair) => {
    if (!pair) return pair;
    const eqIdx = pair.indexOf("=");
    const rawKey = eqIdx === -1 ? pair : pair.slice(0, eqIdx);
    let decodedKey = rawKey;
    try {
      decodedKey = decodeURIComponent(rawKey);
    } catch {
      // keep rawKey
    }
    if (SENSITIVE_QUERY_KEYS.has(decodedKey.trim().toLowerCase())) {
      return `${rawKey}=[REDACTED]`;
    }
    return pair;
  });

  return `${base}?${redactedParts.join("&")}${suffix}`;
}

export function extractBearerToken(request: FastifyRequest): string | undefined {
  const auth = request.headers.authorization;
  if (typeof auth === "string" && auth.toLowerCase().startsWith("bearer ")) {
    const val = auth.slice(7).trim();
    return val || undefined;
  }
  const query = request.query as Record<string, unknown> | undefined;
  if (query && typeof query.token === "string") {
    const val = query.token.trim();
    return val || undefined;
  }
  return undefined;
}

export function extractScopedSignature(request: FastifyRequest): string | undefined {
  const rawHeader = request.headers["x-relay-sig"];
  const headerVal = Array.isArray(rawHeader) ? rawHeader[0] : rawHeader;
  if (typeof headerVal === "string" && headerVal.trim()) {
    return headerVal.trim();
  }
  const query = request.query as Record<string, unknown> | undefined;
  if (query && typeof query.sig === "string" && query.sig.trim()) {
    return query.sig.trim();
  }
  return undefined;
}

function normalizeHostPort(hostHeader: string, protocol: string): string {
  const trimmed = hostHeader.trim().toLowerCase();
  try {
    const parsed = new URL(`${protocol}//${trimmed}`);
    return parsed.host.toLowerCase();
  } catch {
    return trimmed;
  }
}

/**
 * Validates WebSocket Origin header.
 * Requests without an Origin header (native iOS / CLI clients) are allowed.
 * Browser requests carrying Origin must match the request Host or configured allowedOrigins.
 */
export function verifyWsOrigin(
  request: FastifyRequest,
  allowedOrigins?: string[]
): boolean {
  const rawOrigin = request.headers.origin;
  const origin = Array.isArray(rawOrigin) ? rawOrigin[0] : rawOrigin;
  if (!origin || !origin.trim()) {
    return true;
  }
  const trimmedOrigin = origin.trim();
  if (trimmedOrigin.toLowerCase() === "null") {
    return false;
  }

  let parsedOrigin: URL;
  try {
    parsedOrigin = new URL(trimmedOrigin);
  } catch {
    return false;
  }
  if (parsedOrigin.protocol !== "http:" && parsedOrigin.protocol !== "https:") {
    return false;
  }

  if (allowedOrigins && allowedOrigins.length > 0) {
    const normalizedOrigin = `${parsedOrigin.protocol}//${parsedOrigin.host}`.toLowerCase();
    for (const allowed of allowedOrigins) {
      const trimmedAllowed = allowed.trim();
      if (!trimmedAllowed) continue;
      if (trimmedAllowed === "*") return true;
      try {
        const parsedAllowed = new URL(trimmedAllowed);
        if (`${parsedAllowed.protocol}//${parsedAllowed.host}`.toLowerCase() === normalizedOrigin) {
          return true;
        }
      } catch {
        if (trimmedAllowed.toLowerCase() === normalizedOrigin) {
          return true;
        }
      }
    }
  }

  const rawHost = request.headers.host;
  const hostHeader = Array.isArray(rawHost) ? rawHost[0] : rawHost;
  if (!hostHeader || !hostHeader.trim()) {
    return false;
  }

  const expectedHost = normalizeHostPort(hostHeader, parsedOrigin.protocol);
  return parsedOrigin.host.toLowerCase() === expectedHost;
}

export interface VerifyInternalRequestOptions {
  /**
   * Optional fallback allowing the raw secret on non-MCP internal endpoints during migration
   * (e.g. legacy TgBridge before Wave 2 scoped token rollout). Default false.
   */
  allowLegacySecret?: boolean;
}

/**
 * Verifies that an internal route request originates directly from a loopback address
 * without proxy-forwarding headers, and carries a valid scoped HMAC token.
 */
export function verifyInternalRequest(
  request: FastifyRequest,
  secret: string | undefined,
  expectedScope?: string,
  options?: VerifyInternalRequestOptions
): boolean {
  if (!secret) {
    return false;
  }
  if (
    request.headers["x-forwarded-for"] !== undefined ||
    request.headers["x-real-ip"] !== undefined ||
    request.headers["forwarded"] !== undefined
  ) {
    return false;
  }
  if (!isLoopbackAddress(request.socket?.remoteAddress)) {
    return false;
  }
  const rawInternal = request.headers["x-relay-internal-token"];
  const candidate = (Array.isArray(rawInternal) ? rawInternal[0] : rawInternal)?.trim();
  if (!candidate) {
    return false;
  }
  if (expectedScope && verifyScopedToken(secret, candidate, expectedScope)) {
    return true;
  }
  if (options?.allowLegacySecret && verifyToken(candidate, secret)) {
    return true;
  }
  return false;
}

function tryDecodeSegment(raw: string | undefined): string | null {
  if (!raw) return null;
  try {
    const decoded = decodeURIComponent(raw);
    return decoded || null;
  } catch {
    return null;
  }
}

function resolveSwarmMcpScope(pathname: string): string | null {
  const match = /^\/internal\/mcp\/swarms\/([^/]+)\/members\/([^/]+)$/.exec(pathname);
  if (!match) return null;
  const swarmId = tryDecodeSegment(match[1]);
  const memberName = tryDecodeSegment(match[2]);
  if (!swarmId || !memberName) return null;
  return `swarm:${swarmId}:${memberName}`;
}

function resolveTgInternalScope(pathname: string): string | null {
  const match = /^\/internal\/tg\/raw\/([^/]+)\/([^/]+)$/.exec(pathname);
  if (!match) return null;
  const chatId = tryDecodeSegment(match[1]);
  const msgId = tryDecodeSegment(match[2]);
  if (!chatId || !msgId) return null;
  return `tg:raw:${chatId}:${msgId}`;
}

function resolveExternalMediaScopes(pathname: string): string[] {
  let m = /^\/api\/tg\/media\/([^/]+)\/([^/]+)$/.exec(pathname);
  if (m) {
    const cid = tryDecodeSegment(m[1]);
    const mid = tryDecodeSegment(m[2]);
    return cid && mid ? [`tg:media:${cid}:${mid}`] : [];
  }
  m = /^\/api\/tg\/stream\/([^/]+)\/([^/]+)$/.exec(pathname);
  if (m) {
    const cid = tryDecodeSegment(m[1]);
    const mid = tryDecodeSegment(m[2]);
    return cid && mid ? [`tg:stream:${cid}:${mid}`, `tg:media:${cid}:${mid}`] : [];
  }
  m = /^\/api\/tg\/remux\/([^/]+)\/([^/]+)$/.exec(pathname);
  if (m) {
    const cid = tryDecodeSegment(m[1]);
    const mid = tryDecodeSegment(m[2]);
    return cid && mid ? [`tg:remux:${cid}:${mid}`, `tg:media:${cid}:${mid}`] : [];
  }
  m = /^\/api\/tg\/storyboard\/([^/]+)\/([^/]+)$/.exec(pathname);
  if (m) {
    const cid = tryDecodeSegment(m[1]);
    const mid = tryDecodeSegment(m[2]);
    return cid && mid ? [`tg:storyboard:${cid}:${mid}`, `tg:media:${cid}:${mid}`] : [];
  }
  m = /^\/api\/tg\/storyboard\/([^/]+)\/([^/]+)\/sheet\.jpg$/.exec(pathname);
  if (m) {
    const cid = tryDecodeSegment(m[1]);
    const mid = tryDecodeSegment(m[2]);
    return cid && mid ? [`tg:storyboard:${cid}:${mid}`, `tg:media:${cid}:${mid}`] : [];
  }
  m = /^\/api\/tg\/frame\/([^/]+)\/([^/]+)$/.exec(pathname);
  if (m) {
    const cid = tryDecodeSegment(m[1]);
    const mid = tryDecodeSegment(m[2]);
    return cid && mid ? [`tg:frame:${cid}:${mid}`, `tg:media:${cid}:${mid}`] : [];
  }
  m = /^\/api\/tg\/avatar\/([^/]+)$/.exec(pathname);
  if (m) {
    const peerId = tryDecodeSegment(m[1]);
    return peerId ? [`tg:avatar:${peerId}`] : [];
  }
  m = /^\/api\/uploads\/([^/]+)$/.exec(pathname);
  if (m) {
    const id = tryDecodeSegment(m[1]);
    return id ? [`upload:${id}`] : [];
  }
  return [];
}

export interface AuthHookOptions {
  host?: string;
  allowUnauthenticated?: boolean;
  allowedOrigins?: string[];
  /**
   * Allow legacy bare internal secret on `/internal/tg/*` until Wave 2 migrates TgBridge.
   * Defaults to true; `/internal/mcp/*` NEVER allows bare secret.
   */
  allowLegacyTgInternalToken?: boolean;
}

export function makeAuthHook(
  expectedToken: string,
  internalSecret?: string,
  options?: AuthHookOptions
) {
  const allowUnauthOnLoopback =
    !expectedToken &&
    options?.allowUnauthenticated === true &&
    isLoopbackHost(options?.host ?? "127.0.0.1");
  const allowLegacyTgInternal = options?.allowLegacyTgInternalToken !== false;

  return async function requireAuth(
    request: FastifyRequest,
    reply: FastifyReply
  ): Promise<void> {
    const pathname = request.url.split("?")[0] || "/";
    if (pathname === "/healthz") {
      return;
    }

    if (pathname.startsWith("/internal/mcp/")) {
      const scope = resolveSwarmMcpScope(pathname);
      if (
        !scope ||
        !verifyInternalRequest(request, internalSecret, scope, { allowLegacySecret: false })
      ) {
        await reply.code(403).send({ error: "Forbidden" });
      }
      return;
    }

    if (pathname.startsWith("/internal/tg/")) {
      const scope = resolveTgInternalScope(pathname);
      if (
        !verifyInternalRequest(request, internalSecret, scope ?? undefined, {
          allowLegacySecret: allowLegacyTgInternal,
        })
      ) {
        await reply.code(403).send({ error: "Forbidden" });
      }
      return;
    }

    if (pathname === "/ws") {
      if (!verifyWsOrigin(request, options?.allowedOrigins)) {
        await reply.code(403).send({ error: "Forbidden WebSocket origin" });
        return;
      }
    }

    if (allowUnauthOnLoopback) {
      if (!isLoopbackAddress(request.socket?.remoteAddress)) {
        await reply.code(401).send({ error: "Unauthorized" });
      }
      return;
    }

    const candidate = extractBearerToken(request);
    if (verifyToken(candidate, expectedToken)) {
      return;
    }

    if (internalSecret) {
      const sig = extractScopedSignature(request);
      if (sig) {
        const scopes = resolveExternalMediaScopes(pathname);
        if (scopes.some((scope) => verifyScopedToken(internalSecret, sig, scope))) {
          return;
        }
      }
    }

    await reply.code(401).send({ error: "Unauthorized" });
  };
}
