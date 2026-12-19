import { hmacHex, safeEqual } from "./crypto.js";
import type { Env } from "./types.js";

/** Signed URLs are for installd and plain downloads, which carry no cookie. */
export function signedTtl(env: Env): number {
  const ttl = Number.parseInt(env.SIGNED_URL_TTL ?? "3600", 10);
  return Number.isFinite(ttl) && ttl > 0 ? ttl : 3600;
}

async function signature(env: Env, path: string, exp: number): Promise<string> {
  return hmacHex(env.URL_SIGNING_KEY, `${path}\n${exp}`);
}

/** `<origin><path>?exp=<unix>&sig=<hmac>`; `path` must already be URL-encoded. */
export async function signedUrl(env: Env, origin: string, path: string, now = Date.now()): Promise<string> {
  const exp = Math.floor(now / 1000) + signedTtl(env);
  return `${origin}${path}?exp=${exp}&sig=${await signature(env, path, exp)}`;
}

export async function verifySigned(env: Env, url: URL, now = Date.now()): Promise<boolean> {
  const exp = Number.parseInt(url.searchParams.get("exp") ?? "", 10);
  const sig = url.searchParams.get("sig") ?? "";
  if (!Number.isFinite(exp) || exp < Math.floor(now / 1000)) return false;
  return safeEqual(sig, await signature(env, url.pathname, exp));
}
