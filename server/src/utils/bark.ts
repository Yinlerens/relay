import dns from "node:dns";
import net from "node:net";

export interface BarkOptions {
  allowPrivate?: boolean;
  throwOnError?: boolean;
  skipDnsCheck?: boolean;
  fetchImpl?: typeof fetch;
}

export interface BarkSendResult {
  ok: boolean;
  status?: number;
  error?: string;
}

function httpError(statusCode: number, message: string): Error & { statusCode: number } {
  const err = new Error(message) as Error & { statusCode: number };
  err.statusCode = statusCode;
  return err;
}

function isCloudMetadataIp(ip: string): boolean {
  const normalized = ip.trim().toLowerCase().replace(/^\[|\]$/g, "");
  const v4 = normalized.startsWith("::ffff:") ? normalized.slice(7) : normalized;
  return v4 === "169.254.169.254" || normalized === "fd00:ec2::254";
}

export function isPrivateOrReservedIp(rawIp: string): boolean {
  const normalized = rawIp.trim().toLowerCase().replace(/^\[|\]$/g, "").split("%")[0] || "";
  if (!normalized) return true;

  const v4Candidate = normalized.startsWith("::ffff:") ? normalized.slice(7) : normalized;
  if (net.isIPv4(v4Candidate)) {
    const parts = v4Candidate.split(".").map((n) => Number.parseInt(n, 10));
    if (parts.length !== 4 || parts.some((n) => !Number.isFinite(n) || n < 0 || n > 255)) {
      return true;
    }
    const [a, b] = parts as [number, number, number, number];
    if (a === 0) return true; // 0.0.0.0/8
    if (a === 10) return true; // 10.0.0.0/8
    if (a === 127) return true; // 127.0.0.0/8 loopback
    if (a === 169 && b === 254) return true; // link-local / metadata
    if (a === 172 && b >= 16 && b <= 31) return true; // 172.16.0.0/12
    if (a === 192 && b === 168) return true; // 192.168.0.0/16
    if (a === 100 && b >= 64 && b <= 127) return true; // 100.64.0.0/10 CGNAT
    if (a >= 224) return true; // multicast & reserved
    return false;
  }

  if (net.isIPv6(normalized)) {
    if (normalized === "::" || normalized === "::1" || normalized === "0:0:0:0:0:0:0:1") {
      return true;
    }
    if (/^(?:fc|fd)[0-9a-f]{2}:/i.test(normalized)) return true; // ULA fc00::/7
    if (/^fe[89ab][0-9a-f]:/i.test(normalized)) return true; // link-local fe80::/10
    if (/^ff[0-9a-f]{2}:/i.test(normalized)) return true; // multicast ff00::/8
    return false;
  }

  return false;
}

const BLOCKED_METADATA_HOSTS = new Set([
  "metadata.google.internal",
  "metadata.goog",
  "169.254.169.254",
]);

/**
 * Validates a Bark notification URL.
 * - By default (`allowPrivate = false`), requires `https://` and blocks loopback/private/local/metadata hosts.
 * - When `allowPrivate = true` (explicit LAN self-hosted Bark mode), permits `http://` and private/LAN hosts
 *   while still blocking non-HTTP(S) protocols and cloud metadata endpoints.
 */
export function validateBarkUrl(rawUrl: string, opts?: { allowPrivate?: boolean }): string {
  const trimmed = rawUrl.trim().replace(/\/+$/, "");
  if (!trimmed) return "";

  let parsed: URL;
  try {
    parsed = new URL(trimmed);
  } catch {
    throw httpError(400, "Invalid Bark URL format");
  }

  const allowPrivate = Boolean(opts?.allowPrivate);
  if (allowPrivate) {
    if (parsed.protocol !== "https:" && parsed.protocol !== "http:") {
      throw httpError(400, "Bark URL must use http:// or https://");
    }
  } else {
    if (parsed.protocol !== "https:") {
      throw httpError(
        400,
        "Bark URL must use https:// (set RELAY_ALLOW_PRIVATE_BARK=1 to allow private/http self-hosted Bark)"
      );
    }
  }

  const host = parsed.hostname.trim().toLowerCase().replace(/^\[|\]$/g, "");
  if (!host) {
    throw httpError(400, "Bark URL must include a hostname");
  }
  if (BLOCKED_METADATA_HOSTS.has(host) || isCloudMetadataIp(host)) {
    throw httpError(400, "Bark URL target is not allowed");
  }

  if (!allowPrivate) {
    if (
      host === "localhost" ||
      host.endsWith(".localhost") ||
      host.endsWith(".local") ||
      host.endsWith(".internal")
    ) {
      throw httpError(
        400,
        "Private/loopback Bark URL is blocked (set RELAY_ALLOW_PRIVATE_BARK=1 for self-hosted LAN Bark)"
      );
    }
    if (net.isIP(host) !== 0 && isPrivateOrReservedIp(host)) {
      throw httpError(
        400,
        "Private/loopback Bark IP is blocked (set RELAY_ALLOW_PRIVATE_BARK=1 for self-hosted LAN Bark)"
      );
    }
  }

  return trimmed;
}

export async function sendBarkNotification(
  barkUrl: string,
  title: string,
  body: string,
  opts?: BarkOptions
): Promise<BarkSendResult> {
  let normalized: string;
  try {
    normalized = validateBarkUrl(barkUrl, { allowPrivate: opts?.allowPrivate });
  } catch (err) {
    if (opts?.throwOnError) throw err;
    return { ok: false, error: err instanceof Error ? err.message : String(err) };
  }
  if (!normalized) {
    return { ok: false, error: "Bark URL is empty" };
  }

  const parsed = new URL(normalized);
  const host = parsed.hostname.trim().toLowerCase().replace(/^\[|\]$/g, "");

  if (!opts?.skipDnsCheck && net.isIP(host) === 0) {
    try {
      const records = await dns.promises.lookup(host, { all: true });
      for (const rec of records) {
        if (isCloudMetadataIp(rec.address)) {
          const err = httpError(400, "Bark URL resolved to blocked metadata IP");
          if (opts?.throwOnError) throw err;
          return { ok: false, error: err.message };
        }
        if (!opts?.allowPrivate && isPrivateOrReservedIp(rec.address)) {
          const err = httpError(
            400,
            "Bark URL resolved to a private/loopback IP (set RELAY_ALLOW_PRIVATE_BARK=1 for self-hosted LAN Bark)"
          );
          if (opts?.throwOnError) throw err;
          return { ok: false, error: err.message };
        }
      }
    } catch (err) {
      if ((err as { statusCode?: number })?.statusCode === 400) {
        if (opts?.throwOnError) throw err;
        return { ok: false, error: err instanceof Error ? err.message : String(err) };
      }
      // DNS lookup errors will surface cleanly from fetch below
    }
  }

  const doFetch = opts?.fetchImpl ?? fetch;
  try {
    const res = await doFetch(normalized, {
      method: "POST",
      headers: { "Content-Type": "application/json; charset=utf-8" },
      body: JSON.stringify({
        title,
        body,
        group: "Relay",
        sound: "minuet",
      }),
      redirect: "error",
      signal: AbortSignal.timeout(5000),
    });

    if (!res.ok) {
      let detail = "";
      try {
        detail = (await res.text()).trim().slice(0, 200);
      } catch {
        // ignore body read error
      }
      const message = detail
        ? `Bark push failed with HTTP ${res.status}: ${detail}`
        : `Bark push failed with HTTP ${res.status}`;
      if (opts?.throwOnError) {
        throw httpError(502, message);
      }
      return { ok: false, status: res.status, error: message };
    }

    return { ok: true, status: res.status };
  } catch (err) {
    if (opts?.throwOnError) throw err;
    return {
      ok: false,
      error: err instanceof Error ? err.message : String(err),
    };
  }
}
