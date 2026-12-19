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

/**
 * Validates a Bark notification URL (`http://` or `https://` with a non-empty hostname).
 */
export function validateBarkUrl(rawUrl: string, _opts?: { allowPrivate?: boolean }): string {
  const trimmed = rawUrl.trim().replace(/\/+$/, "");
  if (!trimmed) return "";

  let parsed: URL;
  try {
    parsed = new URL(trimmed);
  } catch {
    throw httpError(400, "Invalid Bark URL format");
  }

  if (parsed.protocol !== "https:" && parsed.protocol !== "http:") {
    throw httpError(400, "Bark URL must use http:// or https://");
  }

  const host = parsed.hostname.trim();
  if (!host) {
    throw httpError(400, "Bark URL must include a hostname");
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
