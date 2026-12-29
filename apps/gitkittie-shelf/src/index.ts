import { Hono } from "hono";
import { deleteCookie, setCookie } from "hono/cookie";
import {
  DEFAULT_LINK_SECONDS, DEVICE_COOKIE, DEVICE_COOKIE_SECONDS, MAX_LINK_SECONDS, audit, authenticate, createLoginLink, createToken,
  loginLinkValid, redeemLoginLink, requirePrincipal, requirePush,
} from "./auth.js";
import { applyRetention, buildJson, deleteBuilds, getApp, getBuild, latestBuild, latestPerTarget, listApps, listBuilds } from "./builds.js";
import { signedUrl, verifySigned } from "./signing.js";
import { CHANNELS, PLATFORMS, type AppEnv, type Build, type Env } from "./types.js";
import { uploads } from "./uploads.js";
import { appPage, devicesPage, homePage, loginFailedPage, loginPage, signedOutPage, type DeviceRow, type Links } from "./ui.js";

const app = new Hono<AppEnv>();

app.use("*", async (c, next) => {
  await next();
  c.header("X-Content-Type-Options", "nosniff");
  c.header("Referrer-Policy", "no-referrer");
  if ((c.res.headers.get("content-type") ?? "").startsWith("text/html")) c.header("Cache-Control", "no-store");
});
app.use("*", authenticate);

app.get("/healthz", (c) => c.json({ ok: true }));

// --- install and download URLs ------------------------------------------------------------

function filePath(build: Build): string {
  return `/dl/${build.id}/${encodeURIComponent(build.filename)}`;
}

function manifestPath(build: Build): string {
  return `/dl/${build.id}/manifest.plist`;
}

async function linksFor(env: Env, origin: string, builds: Build[]): Promise<Links> {
  const install = new Map<string, string>();
  const download = new Map<string, string>();
  for (const build of builds) {
    download.set(build.id, await signedUrl(env, origin, filePath(build)));
    if (build.platform === "ios") {
      const manifest = await signedUrl(env, origin, manifestPath(build));
      install.set(build.id, `itms-services://?action=download-manifest&url=${encodeURIComponent(manifest)}`);
    }
  }
  return { install: (build) => install.get(build.id) ?? "", download: (build) => download.get(build.id) ?? "" };
}

async function withLinks(env: Env, origin: string, build: Build): Promise<Record<string, unknown>> {
  const links = await linksFor(env, origin, [build]);
  return {
    ...buildJson(build),
    download_url: links.download(build),
    ...(build.platform === "ios" ? { install_url: links.install(build) } : {}),
  };
}

function escapeXml(value: string): string {
  return value.replace(/[&<>"']/g, (ch) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&apos;" })[ch]!);
}

function manifestXml(build: Build, name: string, ipaUrl: string): string {
  return `<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>items</key><array><dict>
<key>assets</key><array><dict><key>kind</key><string>software-package</string><key>url</key><string>${escapeXml(ipaUrl)}</string></dict></array>
<key>metadata</key><dict><key>bundle-identifier</key><string>${escapeXml(build.bundle_id)}</string><key>bundle-version</key><string>${escapeXml(build.version)}</string><key>kind</key><string>software</string><key>title</key><string>${escapeXml(name)}</string></dict>
</dict></array></dict></plist>
`;
}

// installd and plain downloads carry no cookie, so these are authorised by the signature alone.
app.get("/dl/:id/:file", async (c) => {
  const url = new URL(c.req.url);
  if (!(await verifySigned(c.env, url))) return c.text("This link has expired or is not valid.", 403);
  const build = await getBuild(c.env, c.req.param("id"));
  if (!build) return c.text("Not found", 404);
  if (c.req.param("file") === "manifest.plist") {
    if (build.platform !== "ios") return c.text("Not found", 404);
    const owner = await getApp(c.env, build.app);
    const ipaUrl = await signedUrl(c.env, url.origin, filePath(build));
    return c.body(manifestXml(build, owner?.name ?? build.app, ipaUrl), 200, { "Content-Type": "text/xml; charset=utf-8", "Cache-Control": "no-store" });
  }
  if (c.req.param("file") !== build.filename) return c.text("Not found", 404);
  const wantsRange = c.req.header("range") !== undefined;
  const object = await c.env.FILES.get(build.r2_key, wantsRange ? { range: c.req.raw.headers } : undefined);
  if (!object) return c.text("Not found", 404);
  const headers = new Headers({
    "Content-Type": build.platform === "ios" ? "application/octet-stream" : "application/zip",
    "Content-Disposition": `attachment; filename="${build.filename.replace(/"/g, "")}"`,
    "Accept-Ranges": "bytes",
    "Cache-Control": "private, no-store",
    ETag: object.httpEtag,
  });
  if (wantsRange && object.range) {
    const range = object.range as { offset?: number; length?: number; suffix?: number };
    const offset = range.suffix !== undefined ? build.size - range.suffix : (range.offset ?? 0);
    const length = range.suffix !== undefined ? range.suffix : (range.length ?? build.size - offset);
    headers.set("Content-Range", `bytes ${offset}-${offset + length - 1}/${build.size}`);
    headers.set("Content-Length", String(length));
    return new Response(object.body, { status: 206, headers });
  }
  headers.set("Content-Length", String(build.size));
  return new Response(object.body, { headers });
});

// --- login --------------------------------------------------------------------------------

// GET only shows a button: chat apps and link scanners fetch URLs, and must not spend the link.
app.get("/login/:secret", async (c) => {
  const name = await loginLinkValid(c.env, c.req.param("secret"));
  return name ? c.html(loginPage(name, c.req.param("secret"))) : c.html(loginFailedPage(), 410);
});

app.post("/login/:secret", async (c) => {
  const result = await redeemLoginLink(c.env, c.req.param("secret"));
  if (!result) return c.html(loginFailedPage(), 410);
  setCookie(c, DEVICE_COOKIE, result.deviceSecret, {
    httpOnly: true, secure: true, sameSite: "Lax", path: "/", maxAge: DEVICE_COOKIE_SECONDS,
  });
  return c.redirect("/", 303);
});

// --- web ----------------------------------------------------------------------------------

app.get("/", async (c) => {
  if (!c.get("principal")) return c.html(signedOutPage(), 401);
  const [apps, latest] = await Promise.all([listApps(c.env), latestPerTarget(c.env)]);
  const dev = latest.filter((build) => build.channel === "dev");
  const links = await linksFor(c.env, new URL(c.req.url).origin, dev);
  return c.html(homePage(apps, latest, links));
});

app.get("/apps/:app", async (c) => {
  if (!c.get("principal")) return c.html(signedOutPage(), 401);
  const found = await getApp(c.env, c.req.param("app"));
  if (!found) return c.text("Not found", 404);
  const all = await listBuilds(c.env, found.id, { limit: 200 });
  const channels = CHANNELS.filter((name) => all.some((build) => build.channel === name));
  const requested = c.req.query("channel");
  const channel = requested && channels.includes(requested as never) ? requested : (channels[0] ?? "dev");
  const builds = all.filter((build) => build.channel === channel);
  const links = await linksFor(c.env, new URL(c.req.url).origin, builds);
  return c.html(appPage(found, channels.length ? channels : ["dev"], channel, builds, links));
});

app.get("/apps/:app/icon.png", async (c) => {
  if (!c.get("principal")) return c.text("Unauthorized", 401);
  const object = await c.env.FILES.get(`icons/${c.req.param("app")}.png`);
  if (!object) return c.text("Not found", 404);
  return new Response(object.body, { headers: { "Content-Type": "image/png", "Cache-Control": "private, max-age=3600" } });
});

async function deviceRows(env: Env): Promise<DeviceRow[]> {
  const { results } = await env.DB.prepare("SELECT id, name, created_at, last_used_at FROM tokens WHERE kind = 'device' AND revoked_at IS NULL ORDER BY created_at DESC").all<DeviceRow>();
  return results;
}

app.get("/devices", async (c) => {
  const principal = c.get("principal");
  if (!principal) return c.html(signedOutPage(), 401);
  return c.html(devicesPage(await deviceRows(c.env), principal.tokenId));
});

app.post("/devices/:id/revoke", async (c) => {
  const principal = c.get("principal");
  if (!principal) return c.html(signedOutPage(), 401);
  await revoke(c.env, principal.tokenId, c.req.param("id"), "device");
  if (principal.tokenId === c.req.param("id")) deleteCookie(c, DEVICE_COOKIE, { path: "/" });
  return c.redirect("/devices", 303);
});

async function revoke(env: Env, by: string, id: string, kind: "device" | "push"): Promise<boolean> {
  const done = await env.DB.prepare("UPDATE tokens SET revoked_at = ? WHERE id = ? AND kind = ? AND revoked_at IS NULL")
    .bind(Math.floor(Date.now() / 1000), id, kind)
    .run();
  if (done.meta.changes === 1) await audit(env, by, "token-revoke", id, kind);
  return done.meta.changes === 1;
}

// --- API ----------------------------------------------------------------------------------

const api = new Hono<AppEnv>();

api.get("/me", (c) => {
  const principal = requirePrincipal(c);
  return principal instanceof Response ? principal : c.json({ kind: principal.kind, name: principal.name, id: principal.tokenId });
});

api.get("/apps", async (c) => {
  const principal = requirePrincipal(c);
  if (principal instanceof Response) return principal;
  const [apps, latest] = await Promise.all([listApps(c.env), latestPerTarget(c.env)]);
  return c.json({
    apps: apps.map((entry) => ({
      id: entry.id, name: entry.name, bundle_id: entry.bundle_id, platforms: entry.platforms.split(",").filter(Boolean),
      latest: latest.filter((build) => build.app === entry.id).map(buildJson),
    })),
  });
});

api.get("/apps/:app/builds", async (c) => {
  const principal = requirePrincipal(c);
  if (principal instanceof Response) return principal;
  const origin = new URL(c.req.url).origin;
  const builds = await listBuilds(c.env, c.req.param("app"), {
    channel: c.req.query("channel"), platform: c.req.query("platform"), limit: Number.parseInt(c.req.query("limit") ?? "50", 10) || 50,
  });
  return c.json({ builds: await Promise.all(builds.map((build) => withLinks(c.env, origin, build))) });
});

api.get("/apps/:app/channels/:channel/latest", async (c) => {
  const principal = requirePrincipal(c);
  if (principal instanceof Response) return principal;
  const platform = c.req.query("platform");
  if (platform && !PLATFORMS.includes(platform as never)) return c.json({ error: "unknown platform" }, 400);
  const build = await latestBuild(c.env, c.req.param("app"), c.req.param("channel"), platform);
  if (!build) return c.json({ error: "no build" }, 404);
  return c.json(await withLinks(c.env, new URL(c.req.url).origin, build));
});

api.get("/builds/:id", async (c) => {
  const principal = requirePrincipal(c);
  if (principal instanceof Response) return principal;
  const build = await getBuild(c.env, c.req.param("id"));
  return build ? c.json(await withLinks(c.env, new URL(c.req.url).origin, build)) : c.json({ error: "no such build" }, 404);
});

api.delete("/builds/:id", async (c) => {
  const principal = requirePush(c);
  if (principal instanceof Response) return principal;
  const build = await getBuild(c.env, c.req.param("id"));
  if (!build) return c.json({ error: "no such build" }, 404);
  await deleteBuilds(c.env, [build]);
  await audit(c.env, principal.tokenId, "delete", build.id, `${build.app}/${build.channel}/${build.platform} ${build.version} (${build.build_number})`);
  return c.json({ ok: true });
});

api.post("/retention", async (c) => {
  const principal = requirePush(c);
  if (principal instanceof Response) return principal;
  const targets = await c.env.DB.prepare("SELECT DISTINCT app, channel, platform FROM builds").all<{ app: string; channel: string; platform: string }>();
  const pruned: string[] = [];
  for (const target of targets.results) pruned.push(...(await applyRetention(c.env, target.app, target.channel, target.platform)).map((build) => build.id));
  return c.json({ pruned });
});

api.put("/apps/:app/icon", async (c) => {
  const principal = requirePush(c);
  if (principal instanceof Response) return principal;
  const found = await getApp(c.env, c.req.param("app"));
  if (!found) return c.json({ error: "no such app" }, 404);
  const bytes = await c.req.arrayBuffer();
  const signature = new Uint8Array(bytes.slice(0, 4));
  if (bytes.byteLength === 0 || bytes.byteLength > 1024 * 1024 || signature[0] !== 0x89 || signature[1] !== 0x50) return c.json({ error: "a PNG of at most 1 MB is required" }, 400);
  await c.env.FILES.put(`icons/${found.id}.png`, bytes, { httpMetadata: { contentType: "image/png" } });
  await c.env.DB.prepare("UPDATE apps SET has_icon = 1 WHERE id = ?").bind(found.id).run();
  return c.json({ ok: true });
});

api.route("/uploads", uploads);

api.get("/tokens", async (c) => {
  const principal = requirePush(c);
  if (principal instanceof Response) return principal;
  const { results } = await c.env.DB.prepare("SELECT id, name, kind, created_at, last_used_at, revoked_at FROM tokens ORDER BY created_at DESC").all();
  return c.json({ tokens: results });
});

api.post("/tokens", async (c) => {
  const principal = requirePush(c);
  if (principal instanceof Response) return principal;
  const body = (await c.req.json().catch(() => null)) as { name?: string } | null;
  const name = body?.name?.trim();
  if (!name) return c.json({ error: "name is required" }, 400);
  const token = await createToken(c.env, name.slice(0, 80), "push");
  await audit(c.env, principal.tokenId, "token-create", token.id, name);
  return c.json({ id: token.id, name, kind: "push", token: token.secret }, 201);
});

api.delete("/tokens/:id", async (c) => {
  const principal = requirePush(c);
  if (principal instanceof Response) return principal;
  const id = c.req.param("id");
  const row = await c.env.DB.prepare("SELECT kind FROM tokens WHERE id = ?").bind(id).first<{ kind: "push" | "device" }>();
  if (!row) return c.json({ error: "no such token" }, 404);
  if (row.kind === "push" && id === principal.tokenId) return c.json({ error: "a push token cannot revoke itself" }, 400);
  await revoke(c.env, principal.tokenId, id, row.kind);
  return c.json({ ok: true });
});

api.get("/devices", async (c) => {
  const principal = requirePrincipal(c);
  if (principal instanceof Response) return principal;
  return c.json({ devices: await deviceRows(c.env) });
});

api.post("/login-links", async (c) => {
  const principal = requirePush(c);
  if (principal instanceof Response) return principal;
  const body = (await c.req.json().catch(() => null)) as { name?: string; ttl_seconds?: number } | null;
  const name = body?.name?.trim();
  if (!name) return c.json({ error: "name is required" }, 400);
  const ttl = Math.min(Math.max(Math.floor(Number(body?.ttl_seconds ?? DEFAULT_LINK_SECONDS)) || DEFAULT_LINK_SECONDS, 60), MAX_LINK_SECONDS);
  const link = await createLoginLink(c.env, name.slice(0, 80), principal.tokenId, ttl);
  await audit(c.env, principal.tokenId, "login-link", name, `${ttl}s`);
  return c.json({ url: `${new URL(c.req.url).origin}/login/${link.secret}`, name, expires_at: link.expiresAt }, 201);
});

app.route("/api/v1", api);
app.notFound((c) => (c.req.path.startsWith("/api/") ? c.json({ error: "not found" }, 404) : c.text("Not found", 404)));

export default app;
