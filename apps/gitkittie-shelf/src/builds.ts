import { audit } from "./auth.js";
import type { App, Build, Channel, Env, Platform } from "./types.js";

export function retentionKeep(env: Env): number {
  const keep = Number.parseInt(env.RETENTION_KEEP ?? "10", 10);
  return Number.isFinite(keep) && keep >= 1 ? keep : 10;
}

/** Newest builds kept for one app + channel: the stored setting, else the RETENTION_KEEP variable. */
export async function retentionFor(env: Env, app: string, channel: string): Promise<number> {
  const row = await env.DB.prepare("SELECT keep FROM retention_settings WHERE app = ? AND channel = ?").bind(app, channel).first<{ keep: number }>();
  return row?.keep ?? retentionKeep(env);
}

export interface RetentionSetting {
  app: string;
  channel: string;
  keep: number;
  /** True when a row overrides the default. */
  custom: boolean;
}

/** One entry per app and channel the shelf knows (channel rows or builds), with the keep that applies. */
export async function listRetention(env: Env): Promise<RetentionSetting[]> {
  const { results } = await env.DB.prepare(
    `SELECT t.app AS app, t.channel AS channel, r.keep AS keep FROM
       (SELECT app, name AS channel FROM channels UNION SELECT app, channel FROM builds UNION SELECT app, channel FROM retention_settings) t
     LEFT JOIN retention_settings r ON r.app = t.app AND r.channel = t.channel
     ORDER BY t.app, t.channel`,
  ).all<{ app: string; channel: string; keep: number | null }>();
  const fallback = retentionKeep(env);
  return results.map((row) => ({ app: row.app, channel: row.channel, keep: row.keep ?? fallback, custom: row.keep !== null }));
}

/** Set (keep number) or clear (null) the override for one app + channel. */
export async function setRetention(env: Env, app: string, channel: string, keep: number | null, now = Math.floor(Date.now() / 1000)): Promise<void> {
  if (keep === null) {
    await env.DB.prepare("DELETE FROM retention_settings WHERE app = ? AND channel = ?").bind(app, channel).run();
    return;
  }
  await env.DB.prepare(
    "INSERT INTO retention_settings (app, channel, keep, updated_at) VALUES (?, ?, ?, ?) ON CONFLICT (app, channel) DO UPDATE SET keep = excluded.keep, updated_at = excluded.updated_at",
  ).bind(app, channel, keep, now).run();
}

export async function getApp(env: Env, id: string): Promise<App | null> {
  return env.DB.prepare("SELECT * FROM apps WHERE id = ?").bind(id).first<App>();
}

export async function listApps(env: Env): Promise<App[]> {
  const { results } = await env.DB.prepare("SELECT * FROM apps ORDER BY name COLLATE NOCASE").all<App>();
  return results;
}

export async function getBuild(env: Env, id: string): Promise<Build | null> {
  return env.DB.prepare("SELECT * FROM builds WHERE id = ?").bind(id).first<Build>();
}

export async function listBuilds(env: Env, app: string, opts: { channel?: string; platform?: string; limit?: number } = {}): Promise<Build[]> {
  const where = ["app = ?"];
  const binds: (string | number)[] = [app];
  if (opts.channel) {
    where.push("channel = ?");
    binds.push(opts.channel);
  }
  if (opts.platform) {
    where.push("platform = ?");
    binds.push(opts.platform);
  }
  binds.push(Math.min(Math.max(opts.limit ?? 50, 1), 200));
  const { results } = await env.DB.prepare(`SELECT * FROM builds WHERE ${where.join(" AND ")} ORDER BY id DESC LIMIT ?`)
    .bind(...binds)
    .all<Build>();
  return results;
}

export async function latestBuild(env: Env, app: string, channel: string, platform?: string): Promise<Build | null> {
  const builds = await listBuilds(env, app, { channel, platform, limit: 1 });
  return builds[0] ?? null;
}

/** The newest build for every app + channel + platform, for the home page. */
export async function latestPerTarget(env: Env): Promise<Build[]> {
  const { results } = await env.DB.prepare(
    `SELECT b.* FROM builds b
     WHERE b.id = (SELECT MAX(id) FROM builds WHERE app = b.app AND channel = b.channel AND platform = b.platform)
     ORDER BY b.app, b.channel, b.platform`,
  ).all<Build>();
  return results;
}

export async function deleteBuilds(env: Env, builds: Build[]): Promise<void> {
  if (builds.length === 0) return;
  await env.FILES.delete(builds.map((build) => build.r2_key));
  const statements = builds.map((build) => env.DB.prepare("DELETE FROM builds WHERE id = ?").bind(build.id));
  await env.DB.batch(statements);
}

/**
 * Keep the newest `keep` builds of one app + channel + platform and delete the rest with their
 * files. OFFSET skips the newest, so the newest can never be among the deleted.
 */
export async function applyRetention(env: Env, app: string, channel: Channel | string, platform: Platform | string, keep?: number): Promise<Build[]> {
  const limit = keep ?? (await retentionFor(env, app, channel));
  const { results } = await env.DB.prepare("SELECT * FROM builds WHERE app = ? AND channel = ? AND platform = ? ORDER BY id DESC LIMIT -1 OFFSET ?")
    .bind(app, channel, platform, Math.max(limit, 1))
    .all<Build>();
  await deleteBuilds(env, results);
  for (const build of results) await audit(env, null, "prune", build.id, `${app}/${channel}/${platform} ${build.version} (${build.build_number})`);
  return results;
}

export function buildJson(build: Build): Record<string, unknown> {
  return {
    id: build.id,
    app: build.app,
    channel: build.channel,
    platform: build.platform,
    version: build.version,
    build: build.build_number,
    bundle_id: build.bundle_id,
    branch: build.branch,
    commit: build.commit,
    notes: build.notes,
    size: build.size,
    sha256: build.sha256,
    filename: build.filename,
    created_at: build.created_at,
  };
}
