import { env } from "cloudflare:workers";
import { describe, expect, it } from "vitest";
import { createLoginLink, createToken } from "../src/auth.js";
import { applyRetention } from "../src/builds.js";
import { signedUrl, verifySigned } from "../src/signing.js";
import { ORIGIN, bearer, call, push, pushToken, randomBytes, sha256Bytes } from "./helpers.js";

interface BuildJson {
  id: string; version: string; build: string; sha256: string; install_url?: string; download_url: string; commit: string; branch: string; size: number;
}

async function deviceCookie(token: string, name = "iPhone", manage = false): Promise<string> {
  const link = await call("/api/v1/login-links", { method: "POST", headers: bearer(token, { "Content-Type": "application/json" }), body: JSON.stringify({ name, manage }) });
  const { url } = (await link.json()) as { url: string };
  const login = await call(new URL(url).pathname, { method: "POST" });
  expect(login.status).toBe(303);
  return login.headers.get("set-cookie")!.split(";")[0]!;
}

describe("auth", () => {
  it("refuses requests without credentials, with a wrong token, and a revoked token", async () => {
    expect((await call("/api/v1/apps")).status).toBe(401);
    expect((await call("/")).status).toBe(401);
    expect((await call("/api/v1/apps", { headers: bearer("shelf_push_nope") })).status).toBe(401);
    const { id, secret } = await createToken(env, "temp", "push");
    expect((await call("/api/v1/apps", { headers: bearer(secret) })).status).toBe(200);
    const admin = await pushToken();
    expect((await call(`/api/v1/tokens/${id}`, { method: "DELETE", headers: bearer(admin) })).status).toBe(200);
    expect((await call("/api/v1/apps", { headers: bearer(secret) })).status).toBe(401);
  });

  it("only stores token hashes", async () => {
    const { secret } = await createToken(env, "hash-check", "push");
    const rows = await env.DB.prepare("SELECT sha256 FROM tokens WHERE name = 'hash-check'").all<{ sha256: string }>();
    expect(rows.results[0]!.sha256).toMatch(/^[0-9a-f]{64}$/);
    expect(rows.results[0]!.sha256).not.toContain(secret);
  });

  it("lets a device token read but not push, delete or mint links", async () => {
    const device = (await createToken(env, "reader", "device")).secret;
    expect((await call("/api/v1/apps", { headers: bearer(device) })).status).toBe(200);
    expect((await call("/api/v1/uploads", { method: "POST", headers: bearer(device), body: "{}" })).status).toBe(403);
    expect((await call("/api/v1/login-links", { method: "POST", headers: bearer(device), body: "{}" })).status).toBe(403);
    expect((await call("/api/v1/builds/x", { method: "DELETE", headers: bearer(device) })).status).toBe(403);
  });
});

describe("login links and devices", () => {
  it("a link works exactly once, and viewing it does not spend it", async () => {
    const token = await pushToken();
    const made = await call("/api/v1/login-links", { method: "POST", headers: bearer(token), body: JSON.stringify({ name: "iPhone 18" }) });
    const { url } = (await made.json()) as { url: string };
    const path = new URL(url).pathname;
    const view = await call(path);
    expect(view.status).toBe(200);
    expect(await view.text()).toContain("iPhone 18");
    expect((await call(path)).status).toBe(200);

    const first = await call(path, { method: "POST" });
    expect(first.status).toBe(303);
    const cookie = first.headers.get("set-cookie")!;
    expect(cookie).toMatch(/HttpOnly/i);
    expect(cookie).toMatch(/Secure/i);
    expect(cookie).toMatch(/SameSite=Lax/i);
    expect(cookie).toMatch(/Max-Age=31536000/);
    expect((await call(path, { method: "POST" })).status).toBe(410);
    expect((await call(path)).status).toBe(410);

    const home = await call("/", { headers: { Cookie: cookie.split(";")[0]! } });
    expect(home.status).toBe(200);
    expect(await home.text()).toContain("GitKittie Shelf");
  });

  it("an expired link is refused", async () => {
    const past = Math.floor(Date.now() / 1000) - 3600;
    const link = await createLoginLink(env, "late", null, 900, past);
    expect((await call(`/login/${link.secret}`, { method: "POST" })).status).toBe(410);
  });

  it("honours a longer lifetime, capped at seven days", async () => {
    const token = await pushToken();
    const ask = async (ttl: number) => {
      const res = await call("/api/v1/login-links", { method: "POST", headers: bearer(token), body: JSON.stringify({ name: "x", ttl_seconds: ttl }) });
      return ((await res.json()) as { expires_at: number }).expires_at - Math.floor(Date.now() / 1000);
    };
    expect(await ask(86400)).toBeGreaterThan(86390);
    expect(await ask(86400)).toBeLessThanOrEqual(86400);
    expect(await ask(10 * 86400)).toBeLessThanOrEqual(7 * 86400);
  });

  it("lists devices and a revoked device cookie stops working", async () => {
    const token = await pushToken();
    const cookie = await deviceCookie(token, "Mac mini", true);
    const page = await call("/devices", { headers: { Cookie: cookie } });
    expect(await page.text()).toContain("Mac mini");
    const { devices } = (await (await call("/api/v1/devices", { headers: bearer(token) })).json()) as { devices: { id: string; name: string }[] };
    const mine = devices.find((device) => device.name === "Mac mini")!;
    expect((await call(`/api/v1/tokens/${mine.id}`, { method: "DELETE", headers: bearer(token) })).status).toBe(200);
    expect((await call("/", { headers: { Cookie: cookie } })).status).toBe(401);
  });
});

describe("signed URLs", () => {
  it("accepts a fresh signature and refuses tampering, expiry and another path", async () => {
    const now = Date.now();
    const url = new URL(await signedUrl(env, ORIGIN, "/dl/ABC/manifest.plist", now));
    expect(await verifySigned(env, url, now)).toBe(true);
    expect(await verifySigned(env, url, now + 3599_000)).toBe(true);
    expect(await verifySigned(env, url, now + 3601_000)).toBe(false);
    const other = new URL(url);
    other.pathname = "/dl/XYZ/manifest.plist";
    expect(await verifySigned(env, other, now)).toBe(false);
    const forged = new URL(url);
    forged.searchParams.set("exp", String(Math.floor(now / 1000) + 999999));
    expect(await verifySigned(env, forged, now)).toBe(false);
    const unsigned = new URL(`${ORIGIN}/dl/ABC/manifest.plist`);
    expect(await verifySigned(env, unsigned, now)).toBe(false);
  });
});

describe("push, latest, install and download", () => {
  it("multipart upload registers a build that installs and downloads intact", async () => {
    const token = await pushToken();
    // Two real parts: R2 requires every part but the last to be 5 MiB or more.
    const bytes = randomBytes(5 * 1024 * 1024 + 4321);
    const res = await push(token, { app: "mp-app", bytes, partSize: 5 * 1024 * 1024, version: "2.3.4", build: "77" });
    expect(res.status).toBe(201);

    const latest = await call("/api/v1/apps/mp-app/channels/dev/latest?platform=ios", { headers: bearer(token) });
    expect(latest.status).toBe(200);
    const json = (await latest.json()) as BuildJson;
    expect(json).toMatchObject({ version: "2.3.4", build: "77", branch: "main", commit: "abc1234", size: bytes.length });
    expect(json.sha256).toBe(await sha256Bytes(bytes));
    expect(json.install_url).toMatch(/^itms-services:\/\/\?action=download-manifest&url=https%3A%2F%2Fshelf\.test%2Fdl%2F/);

    // The manifest and IPA are fetched without any credentials, by signature alone.
    const manifestUrl = decodeURIComponent(json.install_url!.split("url=")[1]!);
    const manifest = await call(new URL(manifestUrl).pathname + new URL(manifestUrl).search);
    expect(manifest.status).toBe(200);
    const plist = await manifest.text();
    expect(plist).toContain("<string>app.demo</string>");
    expect(plist).toContain("software-package");
    // The build number, not the version: that is the same for many builds.
    expect(plist).toContain("<key>bundle-version</key><string>77</string>");
    const ipaUrl = new URL(plist.match(/<key>url<\/key><string>([^<]+)<\/string>/)![1]!.replace(/&amp;/g, "&"));
    const ipa = await call(ipaUrl.pathname + ipaUrl.search);
    expect(ipa.status).toBe(200);
    expect(await sha256Bytes(new Uint8Array(await ipa.arrayBuffer()))).toBe(await sha256Bytes(bytes));

    const ranged = await call(ipaUrl.pathname + ipaUrl.search, { headers: { Range: "bytes=10-19" } });
    expect(ranged.status).toBe(206);
    expect(ranged.headers.get("content-range")).toBe(`bytes 10-19/${bytes.length}`);
    expect(new Uint8Array(await ranged.arrayBuffer())).toEqual(bytes.slice(10, 20));

    const unsigned = await call(ipaUrl.pathname);
    expect(unsigned.status).toBe(403);
    const tampered = await call(ipaUrl.pathname + ipaUrl.search.replace(/sig=./, "sig=0"));
    expect(tampered.status).toBe(403);
  });

  it("serves the latest per platform and 404s when there is none", async () => {
    const token = await pushToken();
    await push(token, { app: "two-os", platform: "ios", version: "1.0", build: "1" });
    await push(token, { app: "two-os", platform: "macos", version: "1.1", build: "2" });
    await push(token, { app: "two-os", platform: "ios", version: "1.2", build: "3" });
    const ios = (await (await call("/api/v1/apps/two-os/channels/dev/latest?platform=ios", { headers: bearer(token) })).json()) as BuildJson;
    const mac = (await (await call("/api/v1/apps/two-os/channels/dev/latest?platform=macos", { headers: bearer(token) })).json()) as BuildJson;
    expect(ios.build).toBe("3");
    expect(mac.build).toBe("2");
    expect(mac.install_url).toBeUndefined();
    expect((await call("/api/v1/apps/two-os/channels/beta/latest", { headers: bearer(token) })).status).toBe(404);
    const page = await call("/apps/two-os", { headers: bearer(token) });
    expect(await page.text()).toContain("1.2");
  });

  it("rejects an upload whose sha256 does not match and leaves no object behind", async () => {
    const token = await pushToken();
    const bad = await push(token, { app: "bad-sum", sha256: "0".repeat(64) });
    expect(bad.status).toBe(422);
    expect((await call("/api/v1/apps/bad-sum/channels/dev/latest", { headers: bearer(token) })).status).toBe(404);
    expect((await env.FILES.list({ prefix: "builds/bad-sum/" })).objects).toHaveLength(0);
  });

  it("deletes a build and its file", async () => {
    const token = await pushToken();
    const made = (await (await push(token, { app: "del-app" })).json()) as { build: { id: string } };
    expect((await env.FILES.list({ prefix: "builds/del-app/" })).objects).toHaveLength(1);
    expect((await call(`/api/v1/builds/${made.build.id}`, { method: "DELETE", headers: bearer(token) })).status).toBe(200);
    expect((await env.FILES.list({ prefix: "builds/del-app/" })).objects).toHaveLength(0);
    expect((await call(`/api/v1/builds/${made.build.id}`, { headers: bearer(token) })).status).toBe(404);
  });
});

describe("retention", () => {
  it("keeps the newest 10 per app, channel and platform and deletes files of the rest", async () => {
    const token = await pushToken();
    const ids: string[] = [];
    for (let i = 1; i <= 12; i += 1) {
      const res = await push(token, { app: "keep-app", build: String(i) });
      expect(res.status).toBe(201);
      ids.push(((await res.json()) as { build: { id: string } }).build.id);
    }
    const { builds } = (await (await call("/api/v1/apps/keep-app/builds?channel=dev", { headers: bearer(token) })).json()) as { builds: BuildJson[] };
    expect(builds).toHaveLength(10);
    expect(builds[0]!.build).toBe("12");
    expect(builds.map((build) => build.id)).not.toContain(ids[0]);
    expect((await env.FILES.list({ prefix: "builds/keep-app/" })).objects).toHaveLength(10);
    // Another channel is counted on its own.
    await push(token, { app: "keep-app", channel: "beta" });
    expect((await env.FILES.list({ prefix: "builds/keep-app/" })).objects).toHaveLength(11);
  });

  it("never deletes the newest, however low the setting", async () => {
    const token = await pushToken();
    for (let i = 1; i <= 3; i += 1) await push(token, { app: "floor-app", build: String(i) });
    const pruned = await applyRetention(env, "floor-app", "dev", "ios", 0);
    expect(pruned).toHaveLength(2);
    const { builds } = (await (await call("/api/v1/apps/floor-app/builds", { headers: bearer(token) })).json()) as { builds: BuildJson[] };
    expect(builds.map((build) => build.build)).toEqual(["3"]);
  });
});
