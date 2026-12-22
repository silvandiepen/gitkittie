import type { Context, MiddlewareHandler } from "hono";
import { getCookie } from "hono/cookie";
import { randomSecret, sha256Hex, ulid } from "./crypto.js";
import { DEVICE_PLATFORMS, type AppEnv, type DevicePlatform, type Env, type Principal, type TokenKind } from "./types.js";

export const DEVICE_COOKIE = "shelf_device";
export const DEVICE_COOKIE_SECONDS = 365 * 24 * 3600;
export const DEFAULT_LINK_SECONDS = 15 * 60;
export const MAX_LINK_SECONDS = 7 * 24 * 3600;
/** The longest a link lives that a device without `manage` makes for another device. */
export const DEVICE_LINK_SECONDS = 5 * 60;
/** How many of those links all devices without `manage` can make in an hour, together. */
export const DEVICE_LINKS_PER_HOUR = 5;

interface TokenRow {
  id: string;
  name: string;
  kind: TokenKind;
  last_used_at: number | null;
  manage: number;
  platform: string | null;
}

async function principalFor(env: Env, secret: string, now: number): Promise<Principal | null> {
  const hash = await sha256Hex(secret);
  const row = await env.DB.prepare("SELECT id, name, kind, last_used_at, manage, platform FROM tokens WHERE sha256 = ? AND revoked_at IS NULL")
    .bind(hash)
    .first<TokenRow>();
  if (!row) return null;
  // Touch at most once a minute: the column says "recently", not "exactly".
  if (row.last_used_at === null || now - row.last_used_at >= 60) {
    await env.DB.prepare("UPDATE tokens SET last_used_at = ? WHERE id = ?").bind(now, row.id).run();
  }
  return {
    tokenId: row.id, kind: row.kind, name: row.name,
    manage: row.kind === "push" || row.manage === 1,
    platform: DEVICE_PLATFORMS.includes(row.platform as DevicePlatform) ? (row.platform as DevicePlatform) : null,
  };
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

/** Push tokens, or devices whose login link carried `manage`. Everything under "manage" in the API. */
export function requireManage(c: Context<AppEnv>): Principal | Response {
  const principal = requirePrincipal(c);
  if (principal instanceof Response) return principal;
  if (!principal.manage) return c.json({ error: "this device may not manage the shelf" }, 403);
  return principal;
}

export interface TokenOptions {
  manage?: boolean;
  platform?: DevicePlatform | null;
}

export async function createToken(
  env: Env, name: string, kind: TokenKind, now = Math.floor(Date.now() / 1000), options: TokenOptions = {},
): Promise<{ id: string; secret: string }> {
  const secret = randomSecret(kind === "push" ? "shelf_push" : "shelf_dev");
  const id = ulid();
  await env.DB.prepare("INSERT INTO tokens (id, name, kind, sha256, created_at, manage, platform) VALUES (?, ?, ?, ?, ?, ?, ?)")
    .bind(id, name, kind, await sha256Hex(secret), now, kind === "device" && options.manage ? 1 : 0, kind === "device" ? (options.platform ?? null) : null)
    .run();
  return { id, secret };
}

export async function createLoginLink(
  env: Env,
  name: string,
  createdBy: string | null,
  ttlSeconds: number,
  now = Math.floor(Date.now() / 1000),
  manage = false,
): Promise<{ secret: string; expiresAt: number }> {
  const secret = randomSecret("shelf_link");
  const expiresAt = now + ttlSeconds;
  await env.DB.prepare("INSERT INTO login_links (id, sha256, name, created_by, created_at, expires_at, manage) VALUES (?, ?, ?, ?, ?, ?, ?)")
    .bind(ulid(), await sha256Hex(secret), name, createdBy, now, expiresAt, manage ? 1 : 0)
    .run();
  return { secret, expiresAt };
}

/**
 * A login link made by a device without `manage`. Its earlier unused link stops working, so it has at most one open. The
 * hourly limit counts all such devices together: per device, each added one could add five more. Null when it is reached.
 */
export async function createDeviceLink(
  env: Env, name: string, createdBy: string, ttlSeconds: number, now = Math.floor(Date.now() / 1000),
): Promise<{ secret: string; expiresAt: number } | null> {
  const secret = randomSecret("shelf_link");
  const expiresAt = now + ttlSeconds;
  const id = ulid();
  // One transaction, and the limit is part of the INSERT, so requests at the same moment can't get past it.
  const [made] = await env.DB.batch([
    env.DB.prepare(
      `INSERT INTO login_links (id, sha256, name, created_by, created_at, expires_at, manage)
       SELECT ?, ?, ?, ?, ?, ?, 0 WHERE (
         SELECT COUNT(*) FROM login_links JOIN tokens ON tokens.id = login_links.created_by
         WHERE tokens.kind = 'device' AND tokens.manage = 0 AND login_links.created_at > ?) < ?`,
    ).bind(id, await sha256Hex(secret), name, createdBy, now, expiresAt, now - 3600, DEVICE_LINKS_PER_HOUR),
    env.DB.prepare(
      `UPDATE login_links SET expires_at = ? WHERE created_by = ? AND id <> ? AND used_at IS NULL AND expires_at >= ?
       AND EXISTS (SELECT 1 FROM login_links WHERE id = ?)`,
    ).bind(now - 1, createdBy, id, now, id),
  ]);
  return made!.meta.changes === 1 ? { secret, expiresAt } : null;
}

/** Spend a login link exactly once. The UPDATE is the lock: only one caller can flip used_at. */
export interface Redeemed {
  deviceSecret: string;
  deviceId: string;
  name: string;
  manage: boolean;
}

export async function redeemLoginLink(
  env: Env, secret: string, now = Math.floor(Date.now() / 1000), options: { platform?: DevicePlatform | null; name?: string } = {},
): Promise<Redeemed | null> {
  const hash = await sha256Hex(secret);
  const link = await env.DB.prepare("SELECT id, name, manage FROM login_links WHERE sha256 = ?").bind(hash).first<{ id: string; name: string; manage: number }>();
  if (!link) return null;
  const spent = await env.DB.prepare("UPDATE login_links SET used_at = ? WHERE id = ? AND used_at IS NULL AND expires_at >= ?")
    .bind(now, link.id, now)
    .run();
  if (spent.meta.changes !== 1) return null;
  const name = options.name?.trim().slice(0, 80) || link.name;
  const manage = link.manage === 1;
  const device = await createToken(env, name, "device", now, { manage, platform: options.platform ?? "other" });
  await audit(env, device.id, "login", name, `${link.id}${manage ? " manage" : ""}`);
  return { deviceSecret: device.secret, deviceId: device.id, name, manage };
}

/** Whether a login link can still be redeemed (for the confirm page; does not spend it). */
export async function loginLinkValid(env: Env, secret: string, now = Math.floor(Date.now() / 1000)): Promise<string | null> {
  const row = await env.DB.prepare("SELECT name FROM login_links WHERE sha256 = ? AND used_at IS NULL AND expires_at >= ?")
    .bind(await sha256Hex(secret), now)
    .first<{ name: string }>();
  return row?.name ?? null;
}

/** The platform a browser or app request comes from. `touchPoints` is the client's navigator.maxTouchPoints. */
export function platformFromUserAgent(userAgent: string | undefined, touchPoints = 0): DevicePlatform {
  const ua = userAgent ?? "";
  if (/iPhone|iPad|iPod/.test(ua)) return "ios";
  // iPadOS Safari presents itself as a Mac; only a touch screen tells them apart.
  if (/Macintosh|Mac OS X/.test(ua)) return touchPoints > 1 ? "ios" : "macos";
  return "other";
}

export function parsePlatform(value: unknown): DevicePlatform | null {
  return DEVICE_PLATFORMS.includes(value as DevicePlatform) ? (value as DevicePlatform) : null;
}

export async function audit(env: Env, tokenId: string | null, action: string, target: string | null, detail: string | null = null): Promise<void> {
  await env.DB.prepare("INSERT INTO audit (at, token_id, action, target, detail) VALUES (?, ?, ?, ?, ?)")
    .bind(Math.floor(Date.now() / 1000), tokenId, action, target, detail)
    .run();
}
