import { Hono } from "hono";
import { audit, requirePush } from "./auth.js";
import { applyRetention, buildJson, getApp } from "./builds.js";
import { sha256Stream, ulid } from "./crypto.js";
import { CHANNELS, PLATFORMS, type AppEnv, type Build, type Channel, type Platform } from "./types.js";

/** R2 wants equal parts (except the last) of at least 5 MiB; the Worker takes at most 100 MB a request. */
export const PART_SIZE = 50 * 1024 * 1024;
const MAX_PART = 64 * 1024 * 1024;
const MAX_FILE = 4 * 1024 * 1024 * 1024;
const SLUG = /^[a-z0-9][a-z0-9-]{1,40}$/;

interface UploadRow {
  id: string;
  app: string;
  channel: Channel;
  platform: Platform;
  filename: string;
  size: number;
  r2_key: string;
  r2_upload: string;
  created_by: string | null;
}

function cleanFilename(name: string): string {
  const base = name.split(/[\\/]/).pop() ?? "";
  return base.replace(/[^\w.\- ()]/g, "_").slice(0, 120);
}

function text(value: unknown, max: number): string | null {
  return typeof value === "string" && value.trim() !== "" ? value.trim().slice(0, max) : null;
}

export const uploads = new Hono<AppEnv>();

// 1. create: choose the target and open an R2 multipart upload. The upload id is the build id.
uploads.post("/", async (c) => {
  const who = requirePush(c);
  if (who instanceof Response) return who;
  const body = (await c.req.json().catch(() => null)) as Record<string, unknown> | null;
  const app = text(body?.app, 41);
  const channel = body?.channel as Channel;
  const platform = body?.platform as Platform;
  const filename = cleanFilename(String(body?.filename ?? ""));
  const size = Number(body?.size);
  if (!app || !SLUG.test(app)) return c.json({ error: "app must be a slug like gitkittie-terminal" }, 400);
  if (!CHANNELS.includes(channel)) return c.json({ error: `channel must be one of ${CHANNELS.join(", ")}` }, 400);
  if (!PLATFORMS.includes(platform)) return c.json({ error: `platform must be one of ${PLATFORMS.join(", ")}` }, 400);
  if (!filename) return c.json({ error: "filename is required" }, 400);
  if (!Number.isInteger(size) || size <= 0 || size > MAX_FILE) return c.json({ error: "size must be a positive integer of bytes" }, 400);

  const id = ulid();
  const key = `builds/${app}/${channel}/${platform}/${id}/${filename}`;
  const mpu = await c.env.FILES.createMultipartUpload(key, {
    httpMetadata: { contentType: platform === "ios" ? "application/octet-stream" : "application/zip" },
  });
  await c.env.DB.prepare(
    "INSERT INTO uploads (id, app, channel, platform, filename, size, r2_key, r2_upload, created_by, created_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
  )
    .bind(id, app, channel, platform, filename, size, key, mpu.uploadId, who.tokenId, Math.floor(Date.now() / 1000))
    .run();
  return c.json({ id, part_size: PART_SIZE, parts: Math.ceil(size / PART_SIZE) }, 201);
});

async function loadUpload(c: { env: AppEnv["Bindings"] }, id: string): Promise<UploadRow | null> {
  return c.env.DB.prepare("SELECT * FROM uploads WHERE id = ?").bind(id).first<UploadRow>();
}

// 2. parts: stream the body straight into R2; nothing is buffered here.
uploads.put("/:id/parts/:n", async (c) => {
  const who = requirePush(c);
  if (who instanceof Response) return who;
  const row = await loadUpload(c, c.req.param("id"));
  if (!row) return c.json({ error: "no such upload" }, 404);
  const partNumber = Number.parseInt(c.req.param("n"), 10);
  if (!Number.isInteger(partNumber) || partNumber < 1 || partNumber > 10000) return c.json({ error: "part number must be 1-10000" }, 400);
  const length = Number.parseInt(c.req.header("content-length") ?? "", 10);
  if (!Number.isInteger(length) || length <= 0 || length > MAX_PART) return c.json({ error: "a Content-Length of at most 64 MB is required" }, 400);
  if (!c.req.raw.body) return c.json({ error: "empty body" }, 400);
  const mpu = c.env.FILES.resumeMultipartUpload(row.r2_key, row.r2_upload);
  const part = await mpu.uploadPart(partNumber, c.req.raw.body);
  return c.json({ partNumber: part.partNumber, etag: part.etag });
});

// 3. complete: assemble, check size and SHA-256 against what the client declared, register.
uploads.post("/:id/complete", async (c) => {
  const who = requirePush(c);
  if (who instanceof Response) return who;
  const row = await loadUpload(c, c.req.param("id"));
  if (!row) return c.json({ error: "no such upload" }, 404);
  const body = (await c.req.json().catch(() => null)) as Record<string, unknown> | null;
  const parts = body?.parts as { partNumber: number; etag: string }[] | undefined;
  const sha256 = text(body?.sha256, 64)?.toLowerCase();
  const version = text(body?.version, 60);
  const buildNumber = text(body?.build_number, 60);
  const bundleId = text(body?.bundle_id, 200);
  if (!Array.isArray(parts) || parts.length === 0) return c.json({ error: "parts are required" }, 400);
  if (!sha256 || !/^[0-9a-f]{64}$/.test(sha256)) return c.json({ error: "sha256 (hex) is required" }, 400);
  if (!version || !buildNumber || !bundleId) return c.json({ error: "version, build_number and bundle_id are required" }, 400);

  const mpu = c.env.FILES.resumeMultipartUpload(row.r2_key, row.r2_upload);
  try {
    await mpu.complete(parts);
  } catch (error) {
    return c.json({ error: `could not assemble the parts: ${(error as Error).message}` }, 422);
  }
  const object = await c.env.FILES.get(row.r2_key);
  const reject = async (message: string) => {
    await c.env.FILES.delete(row.r2_key);
    await c.env.DB.prepare("DELETE FROM uploads WHERE id = ?").bind(row.id).run();
    return c.json({ error: message }, 422);
  };
  if (!object) return reject("the assembled file is missing");
  if (object.size !== row.size) {
    await object.body.cancel();
    return reject(`size mismatch: declared ${row.size}, received ${object.size}`);
  }
  const actual = await sha256Stream(object.body);
  if (actual !== sha256) return reject("sha256 mismatch: the upload was corrupted, push it again");

  const now = Math.floor(Date.now() / 1000);
  const name = text(body?.name, 80) ?? version;
  const existing = await getApp(c.env, row.app);
  const platforms = new Set((existing?.platforms ?? "").split(",").filter(Boolean));
  platforms.add(row.platform);
  const build: Build = {
    id: row.id,
    app: row.app,
    channel: row.channel,
    platform: row.platform,
    version,
    build_number: buildNumber,
    bundle_id: bundleId,
    branch: text(body?.branch, 200),
    commit: text(body?.commit, 64),
    filename: row.filename,
    size: row.size,
    sha256,
    r2_key: row.r2_key,
    created_at: now,
    created_by: who.tokenId,
    notes: text(body?.notes, 2000),
  };
  await c.env.DB.batch([
    c.env.DB.prepare(
      "INSERT INTO apps (id, name, bundle_id, platforms, created_at) VALUES (?, ?, ?, ?, ?) ON CONFLICT(id) DO UPDATE SET name = excluded.name, bundle_id = excluded.bundle_id, platforms = excluded.platforms",
    ).bind(row.app, existing && !text(body?.name, 80) ? existing.name : name, bundleId, [...platforms].sort().join(","), now),
    c.env.DB.prepare("INSERT OR IGNORE INTO channels (app, name, visibility) VALUES (?, ?, 'private')").bind(row.app, row.channel),
    c.env.DB.prepare(
      `INSERT INTO builds (id, app, channel, platform, version, build_number, bundle_id, branch, "commit", filename, size, sha256, r2_key, created_at, created_by, notes)
       VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
    ).bind(
      build.id, build.app, build.channel, build.platform, build.version, build.build_number, build.bundle_id,
      build.branch, build.commit, build.filename, build.size, build.sha256, build.r2_key, build.created_at, build.created_by, build.notes,
    ),
    c.env.DB.prepare("DELETE FROM uploads WHERE id = ?").bind(row.id),
  ]);
  await audit(c.env, who.tokenId, "push", build.id, `${build.app}/${build.channel}/${build.platform} ${version} (${buildNumber})`);
  const pruned = await applyRetention(c.env, build.app, build.channel, build.platform);
  return c.json({ build: buildJson(build), pruned: pruned.map((old) => old.id) }, 201);
});

// Abandon an upload and free the parts already stored.
uploads.delete("/:id", async (c) => {
  const who = requirePush(c);
  if (who instanceof Response) return who;
  const row = await loadUpload(c, c.req.param("id"));
  if (!row) return c.json({ error: "no such upload" }, 404);
  await c.env.FILES.resumeMultipartUpload(row.r2_key, row.r2_upload).abort();
  await c.env.DB.prepare("DELETE FROM uploads WHERE id = ?").bind(row.id).run();
  return c.json({ ok: true });
});
