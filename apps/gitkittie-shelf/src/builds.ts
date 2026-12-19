import { audit } from "./auth.js";
import type { App, Build, Channel, Env, Platform } from "./types.js";

export function retentionKeep(env: Env): number {
  const keep = Number.parseInt(env.RETENTION_KEEP ?? "10", 10);
  return Number.isFinite(keep) && keep >= 1 ? keep : 10;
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
export async function applyRetention(env: Env, app: string, channel: Channel | string, platform: Platform | string, keep = retentionKeep(env)): Promise<Build[]> {
  const { results } = await env.DB.prepare("SELECT * FROM builds WHERE app = ? AND channel = ? AND platform = ? ORDER BY id DESC LIMIT -1 OFFSET ?")
    .bind(app, channel, platform, Math.max(keep, 1))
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
