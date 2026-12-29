import type { Context, MiddlewareHandler } from "hono";
import { getCookie } from "hono/cookie";
import { randomSecret, sha256Hex, ulid } from "./crypto.js";
import type { AppEnv, Env, Principal, TokenKind } from "./types.js";

export const DEVICE_COOKIE = "shelf_device";
export const DEVICE_COOKIE_SECONDS = 365 * 24 * 3600;
export const DEFAULT_LINK_SECONDS = 15 * 60;
export const MAX_LINK_SECONDS = 7 * 24 * 3600;

interface TokenRow {
  id: string;
  name: string;
  kind: TokenKind;
  last_used_at: number | null;
}

async function principalFor(env: Env, secret: string, now: number): Promise<Principal | null> {
  const hash = await sha256Hex(secret);
  const row = await env.DB.prepare("SELECT id, name, kind, last_used_at FROM tokens WHERE sha256 = ? AND revoked_at IS NULL")
    .bind(hash)
    .first<TokenRow>();
  if (!row) return null;
  // Touch at most once a minute: the column says "recently", not "exactly".
  if (row.last_used_at === null || now - row.last_used_at >= 60) {
    await env.DB.prepare("UPDATE tokens SET last_used_at = ? WHERE id = ?").bind(now, row.id).run();
  }
  return { tokenId: row.id, kind: row.kind, name: row.name };
}

/** Bearer token (push or device) first, then the device cookie. Sets `principal` or null. */
export const authenticate: MiddlewareHandler<AppEnv> = async (c, next) => {
  const now = Math.floor(Date.now() / 1000);
  let principal: Principal | null = null;
  const header = c.req.header("authorization");
  const bearer = header?.match(/^Bearer\s+(\S+)$/i)?.[1];
  if (bearer) principal = await principalFor(c.env, bearer, now);
  else {
    const cookie = getCookie(c, DEVICE_COOKIE);
    if (cookie) principal = await principalFor(c.env, cookie, now);
  }
  c.set("principal", principal);
  await next();
};

export function requirePrincipal(c: Context<AppEnv>): Principal | Response {
  const principal = c.get("principal");
  if (!principal) return c.json({ error: "unauthorized" }, 401);
  return principal;
}

export function requirePush(c: Context<AppEnv>): Principal | Response {
  const principal = requirePrincipal(c);
  if (principal instanceof Response) return principal;
  if (principal.kind !== "push") return c.json({ error: "a push token is required" }, 403);
  return principal;
}

export async function createToken(env: Env, name: string, kind: TokenKind, now = Math.floor(Date.now() / 1000)): Promise<{ id: string; secret: string }> {
  const secret = randomSecret(kind === "push" ? "shelf_push" : "shelf_dev");
  const id = ulid();
  await env.DB.prepare("INSERT INTO tokens (id, name, kind, sha256, created_at) VALUES (?, ?, ?, ?, ?)")
    .bind(id, name, kind, await sha256Hex(secret), now)
    .run();
  return { id, secret };
}

export async function createLoginLink(
  env: Env,
  name: string,
  createdBy: string | null,
  ttlSeconds: number,
  now = Math.floor(Date.now() / 1000),
): Promise<{ secret: string; expiresAt: number }> {
  const secret = randomSecret("shelf_link");
  const expiresAt = now + ttlSeconds;
  await env.DB.prepare("INSERT INTO login_links (id, sha256, name, created_by, created_at, expires_at) VALUES (?, ?, ?, ?, ?, ?)")
    .bind(ulid(), await sha256Hex(secret), name, createdBy, now, expiresAt)
    .run();
  return { secret, expiresAt };
}

/** Spend a login link exactly once. The UPDATE is the lock: only one caller can flip used_at. */
export async function redeemLoginLink(env: Env, secret: string, now = Math.floor(Date.now() / 1000)): Promise<{ deviceSecret: string; name: string } | null> {
  const hash = await sha256Hex(secret);
  const link = await env.DB.prepare("SELECT id, name FROM login_links WHERE sha256 = ?").bind(hash).first<{ id: string; name: string }>();
  if (!link) return null;
  const spent = await env.DB.prepare("UPDATE login_links SET used_at = ? WHERE id = ? AND used_at IS NULL AND expires_at >= ?")
    .bind(now, link.id, now)
    .run();
  if (spent.meta.changes !== 1) return null;
  const device = await createToken(env, link.name, "device", now);
  await audit(env, device.id, "login", link.name, link.id);
  return { deviceSecret: device.secret, name: link.name };
}

/** Whether a login link can still be redeemed (for the confirm page; does not spend it). */
export async function loginLinkValid(env: Env, secret: string, now = Math.floor(Date.now() / 1000)): Promise<string | null> {
  const row = await env.DB.prepare("SELECT name FROM login_links WHERE sha256 = ? AND used_at IS NULL AND expires_at >= ?")
    .bind(await sha256Hex(secret), now)
    .first<{ name: string }>();
  return row?.name ?? null;
}

export async function audit(env: Env, tokenId: string | null, action: string, target: string | null, detail: string | null = null): Promise<void> {
  await env.DB.prepare("INSERT INTO audit (at, token_id, action, target, detail) VALUES (?, ?, ?, ?, ?)")
    .bind(Math.floor(Date.now() / 1000), tokenId, action, target, detail)
    .run();
}
