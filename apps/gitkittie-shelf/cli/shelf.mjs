#!/usr/bin/env node
// GitKittie Shelf CLI. No dependencies: Node 22, `unzip`, `plutil` and `sips` (macOS) for reading
// an IPA. Configuration: SHELF_URL (or ~/.config/gitkittie-shelf/config.json {"url": "..."}) and
// SHELF_TOKEN (or the Keychain item app.gitkittie.shelf / push-token).

import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import { createReadStream, mkdtempSync, readFileSync, rmSync, statSync, openSync, readSync, closeSync, existsSync } from "node:fs";
import { homedir, tmpdir } from "node:os";
import { basename, extname, join } from "node:path";
import { parseArgs } from "node:util";

const USAGE = `shelf <command>

  push <file.ipa|file.zip> --app <key> [--channel dev] [--branch B] [--commit C] [--notes TEXT] [--name NAME]
  login-link --name "iPhone 18" [--ttl 15m|24h|900] [--manage]   one-time link that signs a device in (--manage: it may manage the shelf)
  apps                                                 apps and their latest builds
  builds <app> [--channel dev] [--platform ios]
  delete <build-id>
  tokens                                               push tokens and devices
  revoke <token-id>                                    revoke a push token or a device
  new-token --name NAME                                create another push token (printed once)

Environment: SHELF_URL, SHELF_TOKEN (otherwise the Keychain item app.gitkittie.shelf / push-token).`;

function fail(message) {
  console.error(`shelf: ${message}`);
  process.exit(1);
}

function baseUrl() {
  let url = process.env.SHELF_URL;
  const file = join(homedir(), ".config", "gitkittie-shelf", "config.json");
  if (!url && existsSync(file)) url = JSON.parse(readFileSync(file, "utf8")).url;
  if (!url) fail(`no shelf URL: set SHELF_URL or put {"url": "https://…"} in ${file}`);
  return url.replace(/\/+$/, "");
}

function token() {
  if (process.env.SHELF_TOKEN) return process.env.SHELF_TOKEN.trim();
  try {
    return execFileSync("security", ["find-generic-password", "-s", "app.gitkittie.shelf", "-a", "push-token", "-w"], { encoding: "utf8", stdio: ["ignore", "pipe", "ignore"] }).trim();
  } catch {
    return fail("no push token: set SHELF_TOKEN or store it with `security add-generic-password -s app.gitkittie.shelf -a push-token -w`");
  }
}

async function api(method, path, { json, body, headers = {}, expect } = {}) {
  const response = await fetch(`${baseUrl()}${path}`, {
    method,
    headers: { Authorization: `Bearer ${token()}`, ...(json ? { "Content-Type": "application/json" } : {}), ...headers },
    body: json ? JSON.stringify(json) : body,
  });
  const text = await response.text();
  let data = {};
  try {
    data = text ? JSON.parse(text) : {};
  } catch {
    data = { error: text.slice(0, 200) };
  }
  if (!response.ok && response.status !== expect) throw new Error(`${method} ${path}: ${response.status} ${data.error ?? ""}`.trim());
  return data;
}

function plistOf(archive, entryGlob) {
  const raw = execFileSync("unzip", ["-p", archive, entryGlob], { maxBuffer: 64 * 1024 * 1024 });
  return JSON.parse(execFileSync("plutil", ["-convert", "json", "-o", "-", "-"], { input: raw, encoding: "utf8" }));
}

function readInfo(file) {
  const kind = extname(file).toLowerCase();
  if (kind === ".ipa") return { platform: "ios", info: plistOf(file, "Payload/*.app/Info.plist") };
  if (kind === ".zip") return { platform: "macos", info: plistOf(file, "*.app/Contents/Info.plist") };
  return fail("push takes a .ipa (iOS) or a .zip containing the .app (macOS)");
}

function sha256File(file) {
  return new Promise((resolve, reject) => {
    const hash = createHash("sha256");
    createReadStream(file).on("data", (chunk) => hash.update(chunk)).on("end", () => resolve(hash.digest("hex"))).on("error", reject);
  });
}

function readRange(file, start, length) {
  const buffer = Buffer.alloc(length);
  const fd = openSync(file, "r");
  try {
    readSync(fd, buffer, 0, length, start);
  } finally {
    closeSync(fd);
  }
  return buffer;
}

/** The largest AppIcon PNG inside an IPA, normalised to a plain 180px PNG. Absent is fine; a failure is reported. */
function iconFromIpa(file) {
  const entries = execFileSync("unzip", ["-Z1", file], { encoding: "utf8", maxBuffer: 64 * 1024 * 1024 }).split("\n");
  const icons = entries.filter((entry) => /^Payload\/[^/]+\.app\/AppIcon[^/]*\.png$/.test(entry));
  if (icons.length === 0) return null;
  const dir = mkdtempSync(join(tmpdir(), "shelf-icon-"));
  try {
    const best = icons.sort((a, b) => b.length - a.length)[0];
    const raw = join(dir, "raw.png");
    const out = join(dir, "icon.png");
    execFileSync("sh", ["-c", `unzip -p "$1" "$2" > "$3"`, "sh", file, best, raw]);
    execFileSync("sips", ["-s", "format", "png", "-z", "180", "180", raw, "--out", out], { stdio: "ignore" });
    return readFileSync(out);
  } catch (error) {
    console.error(`shelf: could not read an app icon (${error.message}); continuing without`);
    return null;
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}

async function push(positionals, values) {
  const file = positionals[0];
  if (!file || !values.app) fail("usage: shelf push <file.ipa|file.zip> --app <key> [--channel dev] [--branch B] [--commit C] [--notes TEXT]");
  const { platform, info } = readInfo(file);
  const size = statSync(file).size;
  const meta = {
    bundle_id: info.CFBundleIdentifier,
    version: info.CFBundleShortVersionString,
    build_number: info.CFBundleVersion,
    name: values.name ?? info.CFBundleDisplayName ?? info.CFBundleName,
  };
  if (!meta.bundle_id || !meta.version || !meta.build_number) fail("Info.plist lacks CFBundleIdentifier, CFBundleShortVersionString or CFBundleVersion");
  console.error(`${basename(file)}: ${meta.name} ${meta.version} (${meta.build_number}) ${meta.bundle_id}, ${(size / 1048576).toFixed(1)} MB`);
  const sha256 = await sha256File(file);

  const created = await api("POST", "/api/v1/uploads", {
    json: { app: values.app, channel: values.channel ?? "dev", platform, filename: basename(file), size },
  });
  const parts = [];
  try {
    for (let n = 1, offset = 0; offset < size; n += 1, offset += created.part_size) {
      const chunk = readRange(file, offset, Math.min(created.part_size, size - offset));
      for (let attempt = 1; ; attempt += 1) {
        try {
          parts.push(await api("PUT", `/api/v1/uploads/${created.id}/parts/${n}`, { body: chunk }));
          break;
        } catch (error) {
          if (attempt === 3) throw error;
          console.error(`shelf: part ${n} failed (${error.message}), retrying`);
        }
      }
      console.error(`  part ${n}/${created.parts}`);
    }
    const done = await api("POST", `/api/v1/uploads/${created.id}/complete`, {
      json: { parts, sha256, ...meta, branch: values.branch, commit: values.commit, notes: values.notes },
    });
    const icon = platform === "ios" ? iconFromIpa(file) : null;
    if (icon) await api("PUT", `/api/v1/apps/${values.app}/icon`, { body: icon });
    console.log(`pushed ${values.app}/${done.build.channel} ${done.build.version} (${done.build.build}) as ${done.build.id}${done.pruned.length ? `, pruned ${done.pruned.length} old` : ""}`);
  } catch (error) {
    await api("DELETE", `/api/v1/uploads/${created.id}`, { expect: 404 }).catch(() => undefined);
    throw error;
  }
}

function ttlSeconds(text) {
  const match = /^(\d+)([smhd]?)$/.exec(text ?? "");
  if (!match) return fail("--ttl takes 900, 15m, 24h or 2d");
  return Number(match[1]) * { "": 1, s: 1, m: 60, h: 3600, d: 86400 }[match[2]];
}

const when = (seconds) => (seconds ? new Date(seconds * 1000).toISOString().slice(0, 16).replace("T", " ") : "-");

async function main() {
  const [command, ...rest] = process.argv.slice(2);
  const { values, positionals } = parseArgs({
    args: rest,
    allowPositionals: true,
    options: {
      app: { type: "string" }, channel: { type: "string" }, platform: { type: "string" }, branch: { type: "string" }, commit: { type: "string" },
      notes: { type: "string" }, name: { type: "string" }, ttl: { type: "string" }, manage: { type: "boolean" }, json: { type: "boolean" },
    },
  });
  switch (command) {
    case "push":
      return push(positionals, values);
    case "login-link": {
      if (!values.name) fail('usage: shelf login-link --name "iPhone 18" [--ttl 15m|24h]');
      const link = await api("POST", "/api/v1/login-links", { json: { name: values.name, ttl_seconds: ttlSeconds(values.ttl ?? "15m"), manage: values.manage === true } });
      console.error(`valid until ${when(link.expires_at)} UTC, works once${link.manage ? ", the device may manage the shelf" : ""}`);
      return console.log(link.url);
    }
    case "apps": {
      const { apps } = await api("GET", "/api/v1/apps");
      if (values.json) return console.log(JSON.stringify(apps, null, 2));
      for (const app of apps) {
        console.log(`${app.id}  ${app.name}  ${app.bundle_id}`);
        for (const b of app.latest) console.log(`  ${b.channel}/${b.platform}  ${b.version} (${b.build})  ${b.branch ?? ""} ${b.commit ?? ""}  ${when(b.created_at)}`);
      }
      return undefined;
    }
    case "builds": {
      if (!positionals[0]) fail("usage: shelf builds <app> [--channel dev] [--platform ios]");
      const query = new URLSearchParams({ ...(values.channel ? { channel: values.channel } : {}), ...(values.platform ? { platform: values.platform } : {}) });
      const { builds } = await api("GET", `/api/v1/apps/${positionals[0]}/builds?${query}`);
      if (values.json) return console.log(JSON.stringify(builds, null, 2));
      for (const b of builds) console.log(`${b.id}  ${b.channel}/${b.platform}  ${b.version} (${b.build})  ${b.branch ?? "-"}  ${b.commit ?? "-"}  ${(b.size / 1048576).toFixed(1)} MB  ${when(b.created_at)}`);
      return undefined;
    }
    case "delete": {
      if (!positionals[0]) fail("usage: shelf delete <build-id>");
      await api("DELETE", `/api/v1/builds/${positionals[0]}`);
      return console.log(`deleted ${positionals[0]}`);
    }
    case "tokens": {
      const { tokens } = await api("GET", "/api/v1/tokens");
      for (const t of tokens) console.log(`${t.id}  ${t.kind.padEnd(6)}  ${t.name}  created ${when(t.created_at)}  last used ${when(t.last_used_at)}${t.revoked_at ? "  REVOKED" : ""}`);
      return undefined;
    }
    case "revoke": {
      if (!positionals[0]) fail("usage: shelf revoke <token-id>");
      await api("DELETE", `/api/v1/tokens/${positionals[0]}`);
      return console.log(`revoked ${positionals[0]}`);
    }
    case "new-token": {
      if (!values.name) fail("usage: shelf new-token --name NAME");
      const made = await api("POST", "/api/v1/tokens", { json: { name: values.name } });
      return console.log(made.token);
    }
    default:
      return console.log(USAGE);
  }
}

main().catch((error) => fail(error.message));
