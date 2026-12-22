import { env } from "cloudflare:workers";
import { describe, expect, it } from "vitest";
import { availability } from "../src/availability.js";
import { DEVICE_LINKS_PER_HOUR, createToken, platformFromUserAgent } from "../src/auth.js";
import { bearer, call, push, pushToken } from "./helpers.js";

const json = { "Content-Type": "application/json" };
const IPHONE_UA = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 Mobile/15E148 Safari/604.1";
const MAC_UA = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15";

async function link(token: string, body: Record<string, unknown>): Promise<string> {
  const res = await call("/api/v1/login-links", { method: "POST", headers: bearer(token, json), body: JSON.stringify(body) });
  expect(res.status).toBe(201);
  return new URL(((await res.json()) as { url: string }).url).pathname;
}

interface Signed { token: string; id: string; manage: boolean; platform: string }

/** Sign an app in through the JSON path. */
async function appDevice(admin: string, name: string, manage: boolean, platform = "macos"): Promise<Signed> {
  const path = await link(admin, { name, manage });
  const res = await call(`/api${path.replace("/login", "/v1/login")}/token`, { method: "POST", headers: json, body: JSON.stringify({ platform }) });
  expect(res.status).toBe(201);
  return (await res.json()) as Signed;
}

/** Sign a browser in, with a User-Agent and optional touch points. Returns the cookie. */
async function webDevice(admin: string, name: string, manage: boolean, ua: string, touch = 0): Promise<string> {
  const path = await link(admin, { name, manage });
  const res = await call(path, { method: "POST", headers: { "User-Agent": ua, "Content-Type": "application/x-www-form-urlencoded" }, body: `touch=${touch}` });
  expect(res.status).toBe(303);
  return res.headers.get("set-cookie")!.split(";")[0]!;
}

describe("availability (pure)", () => {
  it("is native on the same platform, secondary for iOS builds on a Mac, unavailable for Mac builds on iOS", () => {
    expect(availability("ios", "ios")).toBe("primary");
    expect(availability("macos", "macos")).toBe("primary");
    expect(availability("macos", "ios")).toBe("secondary");
    expect(availability("ios", "macos")).toBe("unavailable");
    expect(availability(null, "ios")).toBe("primary");
    expect(availability(null, "macos")).toBe("primary");
    expect(availability("other", "macos")).toBe("primary");
  });

  it("tells an iPad on a desktop-class UA from a Mac by touch points", () => {
    expect(platformFromUserAgent(IPHONE_UA)).toBe("ios");
    expect(platformFromUserAgent(MAC_UA, 0)).toBe("macos");
    expect(platformFromUserAgent(MAC_UA, 5)).toBe("ios");
    expect(platformFromUserAgent("curl/8")).toBe("other");
  });
});

describe("manage devices", () => {
  it("lets a device without manage add one more device, for minutes and without manage", async () => {
    const reader = await appDevice(await pushToken(), "Mac", false);
    const ask = (body: Record<string, unknown>) =>
      call("/api/v1/login-links", { method: "POST", headers: bearer(reader.token, json), body: JSON.stringify(body) });
    expect((await ask({ name: "iPhone", manage: true })).status).toBe(403);

    for (const ttl of [undefined, 7 * 86400]) {
      const made = (await (await ask({ name: "iPhone", ttl_seconds: ttl })).json()) as { manage: boolean; expires_at: number };
      expect(made.manage).toBe(false);
      expect(made.expires_at - Math.floor(Date.now() / 1000)).toBeLessThanOrEqual(300);
    }

    const phone = await appDevice(reader.token, "iPhone", false, "ios");
    expect(phone.manage).toBe(false);
    expect(phone.id).not.toBe(reader.id);
    // Each has its own sign-in: signing out on the Mac leaves the iPhone signed in.
    expect((await call("/api/v1/me", { method: "DELETE", headers: bearer(reader.token) })).status).toBe(200);
    expect((await ask({ name: "late" })).status).toBe(401);
    expect((await call("/api/v1/me", { headers: bearer(phone.token) })).status).toBe(200);
  });

  it("limits the links of devices without manage: one open each, and a few an hour together", async () => {
    // Links other tests made count too.
    await env.DB.prepare("UPDATE login_links SET created_at = created_at - 7200").run();
    const admin = await pushToken();
    const first = await appDevice(admin, "Mac", false);
    const spend = (path: string) => call(`/api${path.replace("/login", "/v1/login")}/token`, { method: "POST", headers: json, body: "{}" });

    const old = await link(first.token, { name: "one" });
    const next = await link(first.token, { name: "two" });
    expect((await spend(old)).status).toBe(410);
    const added = await spend(next);
    expect(added.status).toBe(201);

    // The added device shares the same limit, also when all ask at once.
    const second = (await added.json()) as Signed;
    const ask = (token: string) => call("/api/v1/login-links", { method: "POST", headers: bearer(token, json), body: JSON.stringify({ name: "x" }) });
    const answers = await Promise.all([first, second, first, second, first, second].map((device) => ask(device.token)));
    expect(answers.filter((answer) => answer.status === 201)).toHaveLength(DEVICE_LINKS_PER_HOUR - 2);
    expect(answers.filter((answer) => answer.status === 429)).toHaveLength(6 - (DEVICE_LINKS_PER_HOUR - 2));
    const open = await env.DB.prepare("SELECT created_by, COUNT(*) AS n FROM login_links WHERE created_by IN (?, ?) AND used_at IS NULL AND expires_at >= ? GROUP BY created_by")
      .bind(first.id, second.id, Math.floor(Date.now() / 1000)).all<{ n: number }>();
    expect(open.results.every((row) => row.n === 1)).toBe(true);

    // Who may manage has no such limit, and an hour later there is room again.
    expect((await ask(admin)).status).toBe(201);
    await env.DB.prepare("UPDATE login_links SET created_at = created_at - 3600").run();
    expect((await ask(second.token)).status).toBe(201);
  });

  it("a link without manage makes a read-only device; with manage it may manage", async () => {
    const admin = await pushToken();
    const reader = await appDevice(admin, "Reader", false);
    const manager = await appDevice(admin, "Manager", true);
    expect(reader.manage).toBe(false);
    expect(manager.manage).toBe(true);
    for (const path of ["/api/v1/devices", "/api/v1/tokens", "/api/v1/settings"]) {
      expect((await call(path, { headers: bearer(reader.token) })).status).toBe(403);
      expect((await call(path, { headers: bearer(manager.token) })).status).toBe(200);
    }
    expect((await call("/api/v1/apps", { headers: bearer(reader.token) })).status).toBe(200);
    const me = (await (await call("/api/v1/me", { headers: bearer(manager.token) })).json()) as { manage: boolean; platform: string };
    expect(me).toMatchObject({ manage: true, platform: "macos" });
  });

  it("an existing device from before the migration stays read-only", async () => {
    const old = (await createToken(env, "old", "device")).secret;
    expect((await call("/api/v1/devices", { headers: bearer(old) })).status).toBe(403);
    expect((await call("/api/v1/apps", { headers: bearer(old) })).status).toBe(200);
  });

  it("the token path is single use, expires like the cookie path, and does not spend on GET", async () => {
    const admin = await pushToken();
    const path = await link(admin, { name: "Once" });
    expect((await call(path)).status).toBe(200);
    const tokenPath = `/api/v1${path}/token`;
    const first = await call(tokenPath, { method: "POST", headers: json, body: JSON.stringify({ name: "Renamed", platform: "ios" }) });
    expect(first.status).toBe(201);
    const body = (await first.json()) as Signed & { name: string };
    expect(body).toMatchObject({ name: "Renamed", platform: "ios" });
    expect(body.token).toMatch(/^shelf_dev_/);
    expect((await call(tokenPath, { method: "POST" })).status).toBe(410);
    expect((await call(path, { method: "POST" })).status).toBe(410);
    expect((await call("/api/v1/apps", { headers: bearer(body.token) })).status).toBe(200);
    expect((await call("/api/v1/login/shelf_link_nope/token", { method: "POST" })).status).toBe(410);
  });

  it("records the platform from the web sign-in and lists it", async () => {
    const admin = await pushToken();
    await webDevice(admin, "Phone", false, IPHONE_UA);
    await webDevice(admin, "Laptop", false, MAC_UA);
    await webDevice(admin, "iPad desktop", false, MAC_UA, 5);
    const { devices } = (await (await call("/api/v1/devices", { headers: bearer(admin) })).json()) as { devices: { name: string; platform: string }[] };
    const platform = (name: string) => devices.find((device) => device.name === name)?.platform;
    expect(platform("Phone")).toBe("ios");
    expect(platform("Laptop")).toBe("macos");
    expect(platform("iPad desktop")).toBe("ios");
  });

  it("refuses revoking itself with a clear error, offers sign-out, and cannot mint more than a device", async () => {
    const admin = await pushToken();
    const manager = await appDevice(admin, "Self", true);
    const other = await appDevice(admin, "Other", false);
    const self = await call(`/api/v1/tokens/${manager.id}`, { method: "DELETE", headers: bearer(manager.token) });
    expect(self.status).toBe(400);
    expect(((await self.json()) as { error: string }).error).toContain("sign out");
    expect((await call("/api/v1/apps", { headers: bearer(manager.token) })).status).toBe(200);
    expect((await call(`/api/v1/tokens/${other.id}`, { method: "DELETE", headers: bearer(manager.token) })).status).toBe(200);
    expect((await call("/api/v1/apps", { headers: bearer(other.token) })).status).toBe(401);

    // A manage device's link makes a device again; the kind cannot be asked for.
    const made = await call("/api/v1/login-links", { method: "POST", headers: bearer(manager.token, json), body: JSON.stringify({ name: "Kid", manage: true, kind: "push" }) });
    expect(made.status).toBe(201);
    const redeemed = await call(`/api/v1${new URL(((await made.json()) as { url: string }).url).pathname}/token`, { method: "POST" });
    expect(((await redeemed.json()) as { token: string }).token).toMatch(/^shelf_dev_/);

    expect((await call("/api/v1/me", { method: "DELETE", headers: bearer(manager.token) })).status).toBe(200);
    expect((await call("/api/v1/apps", { headers: bearer(manager.token) })).status).toBe(401);
    expect((await call("/api/v1/me", { method: "DELETE", headers: bearer(admin) })).status).toBe(400);
  });

  it("a manage device creates, lists and revokes push tokens; the secret is shown once", async () => {
    const admin = await pushToken();
    const manager = await appDevice(admin, "Tokens", true);
    const created = await call("/api/v1/tokens", { method: "POST", headers: bearer(manager.token, json), body: JSON.stringify({ name: "CI" }) });
    expect(created.status).toBe(201);
    const { id, token } = (await created.json()) as { id: string; token: string };
    expect(token).toMatch(/^shelf_push_/);
    const list = await (await call("/api/v1/tokens", { headers: bearer(manager.token) })).text();
    expect(list).not.toContain(token);
    expect(list).toContain('"CI"');
    expect((await call("/api/v1/apps", { headers: bearer(token) })).status).toBe(200);
    expect((await call(`/api/v1/tokens/${id}`, { method: "DELETE", headers: bearer(manager.token) })).status).toBe(200);
    expect((await call("/api/v1/apps", { headers: bearer(token) })).status).toBe(401);
  });
});

describe("retention settings", () => {
  it("falls back to the variable, stores an override per app and channel, and applies it", async () => {
    const admin = await pushToken();
    const manager = await appDevice(admin, "Settings", true);
    for (let i = 1; i <= 4; i += 1) expect((await push(admin, { app: "set-app", build: String(i) })).status).toBe(201);
    const before = (await (await call("/api/v1/settings", { headers: bearer(manager.token) })).json()) as { default_keep: number; retention: { app: string; channel: string; keep: number; custom: boolean }[] };
    expect(before.default_keep).toBe(10);
    expect(before.retention.find((row) => row.app === "set-app" && row.channel === "dev")).toMatchObject({ keep: 10, custom: false });

    const set = await call("/api/v1/settings/retention", { method: "PUT", headers: bearer(manager.token, json), body: JSON.stringify({ app: "set-app", channel: "dev", keep: 2 }) });
    expect(set.status).toBe(200);
    expect((await call("/api/v1/apps/set-app/builds", { headers: bearer(admin) }).then((r) => r.json()) as { builds: unknown[] }).builds).toHaveLength(4);
    await push(admin, { app: "set-app", build: "5" });
    const { builds } = (await (await call("/api/v1/apps/set-app/builds", { headers: bearer(admin) })).json()) as { builds: { build: string }[] };
    expect(builds.map((build) => build.build)).toEqual(["5", "4"]);

    // Other channels and apps keep the default; clearing returns to it.
    const other = await push(admin, { app: "set-app", channel: "beta", build: "1" });
    expect(other.status).toBe(201);
    const after = (await (await call("/api/v1/settings", { headers: bearer(admin) })).json()) as { retention: { app: string; channel: string; keep: number; custom: boolean }[] };
    expect(after.retention.find((row) => row.app === "set-app" && row.channel === "beta")).toMatchObject({ keep: 10, custom: false });
    await call("/api/v1/settings/retention", { method: "PUT", headers: bearer(admin, json), body: JSON.stringify({ app: "set-app", channel: "dev", keep: null }) });
    const cleared = (await (await call("/api/v1/settings", { headers: bearer(admin) })).json()) as { retention: { app: string; channel: string; keep: number }[] };
    expect(cleared.retention.find((row) => row.app === "set-app" && row.channel === "dev")?.keep).toBe(10);
  });

  it("validates input and refuses read-only devices", async () => {
    const admin = await pushToken();
    await push(admin, { app: "val-app" });
    const put = (token: string, body: unknown) => call("/api/v1/settings/retention", { method: "PUT", headers: bearer(token, json), body: JSON.stringify(body) });
    expect((await put(admin, { app: "val-app", channel: "dev", keep: 0 })).status).toBe(400);
    expect((await put(admin, { app: "val-app", channel: "dev", keep: 2.5 })).status).toBe(400);
    expect((await put(admin, { app: "val-app", channel: "nightly", keep: 3 })).status).toBe(400);
    expect((await put(admin, { app: "nope", channel: "dev", keep: 3 })).status).toBe(404);
    const reader = await appDevice(admin, "RO", false);
    expect((await put(reader.token, { app: "val-app", channel: "dev", keep: 3 })).status).toBe(403);
  });
});

describe("web: availability per device", () => {
  it("a Mac sees iOS builds as not for this Mac, with a QR and the .ipa; a phone sees Mac builds greyed out", async () => {
    const admin = await pushToken();
    await push(admin, { app: "both", platform: "ios", version: "9.1" });
    await push(admin, { app: "both", platform: "macos", version: "9.2" });
    const mac = await webDevice(admin, "MacBook Pro", false, MAC_UA);
    const phone = await webDevice(admin, "iPhone", false, IPHONE_UA);

    const onMac = await (await call("/", { headers: { Cookie: mac } })).text();
    expect(onMac).toContain("9.1");
    expect(onMac).toContain("Not for this Mac");
    expect(onMac).toContain("<svg");
    expect(onMac).toContain("Download .ipa");
    expect(onMac).toContain(">Download</a>");
    expect(onMac).not.toContain(">Install</a>");

    const onPhone = await (await call("/apps/both", { headers: { Cookie: phone } })).text();
    expect(onPhone).toContain("9.2");
    expect(onPhone).toContain("Not available on this device");
    expect(onPhone).toContain(">Install</a>");
    expect(onPhone).not.toContain(">Download</a>");
    expect(onPhone).toContain('class="row off"');
  });
});

describe("web: devices page and invitations", () => {
  it("shows Devices only to managers and lets them invite a device with a link and a QR", async () => {
    const admin = await pushToken();
    const reader = await webDevice(admin, "Reader", false, MAC_UA);
    const manager = await webDevice(admin, "Boss", true, MAC_UA);
    expect(await (await call("/", { headers: { Cookie: reader } })).text()).not.toContain('href="/devices"');
    expect(await (await call("/", { headers: { Cookie: manager } })).text()).toContain('href="/devices"');
    expect((await call("/devices", { headers: { Cookie: reader } })).status).toBe(403);
    expect((await call("/devices/invite", { method: "POST", headers: { Cookie: reader, "Content-Type": "application/x-www-form-urlencoded" }, body: "name=x&ttl=900" })).status).toBe(403);

    const page = await (await call("/devices", { headers: { Cookie: manager } })).text();
    expect(page).toContain("Invite a device");
    expect(page).toContain("Boss");
    expect(page).toContain("Mac · can manage");
    expect(page).toContain("can manage");

    const invited = await call("/devices/invite", {
      method: "POST", headers: { Cookie: manager, "Content-Type": "application/x-www-form-urlencoded" }, body: "name=Guest+iPad&ttl=86400&manage=1",
    });
    expect(invited.status).toBe(200);
    const html = await invited.text();
    expect(html).toContain("Guest iPad");
    expect(html).toContain("<svg");
    expect(html).toContain("Copy link");
    const url = html.match(/id="invite-link">([^<]+)</)![1]!;
    const guest = await call(new URL(url).pathname, { method: "POST", headers: { "User-Agent": IPHONE_UA } });
    expect(guest.status).toBe(303);
    const guestCookie = guest.headers.get("set-cookie")!.split(";")[0]!;
    expect((await call("/devices", { headers: { Cookie: guestCookie } })).status).toBe(200);

    const bad = await call("/devices/invite", { method: "POST", headers: { Cookie: manager, "Content-Type": "application/x-www-form-urlencoded" }, body: "name=&ttl=900" });
    expect(bad.status).toBe(400);
    const badTtl = await call("/devices/invite", { method: "POST", headers: { Cookie: manager, "Content-Type": "application/x-www-form-urlencoded" }, body: "name=A&ttl=5" });
    expect(badTtl.status).toBe(400);
  });

  it("revokes another device but not itself, and signs out explicitly", async () => {
    const admin = await pushToken();
    const manager = await webDevice(admin, "Me", true, MAC_UA);
    const victim = await webDevice(admin, "Victim", false, IPHONE_UA);
    const { devices } = (await (await call("/api/v1/devices", { headers: bearer(admin) })).json()) as { devices: { id: string; name: string }[] };
    const idOf = (name: string) => devices.find((device) => device.name === name)!.id;
    const self = await call(`/devices/${idOf("Me")}/revoke`, { method: "POST", headers: { Cookie: manager } });
    expect(self.status).toBe(400);
    expect(await self.text()).toContain("Use Sign out");
    expect((await call(`/devices/${idOf("Victim")}/revoke`, { method: "POST", headers: { Cookie: manager } })).status).toBe(303);
    expect((await call("/", { headers: { Cookie: victim } })).status).toBe(401);
    expect((await call("/signout", { method: "POST", headers: { Cookie: manager } })).status).toBe(303);
    expect((await call("/", { headers: { Cookie: manager } })).status).toBe(401);
  });
});
