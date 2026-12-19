// Server-rendered pages: plain template strings, one stylesheet, no client script. Mobile first,
// dark and light from the system setting, the accent is the GitKittie blue the Dev Shelf used.

import type { App, Build } from "./types.js";

export function esc(value: unknown): string {
  return String(value ?? "").replace(/[&<>"']/g, (ch) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" })[ch]!);
}

export function formatSize(bytes: number): string {
  if (bytes >= 1024 * 1024 * 1024) return `${(bytes / 1024 ** 3).toFixed(1)} GB`;
  if (bytes >= 1024 * 1024) return `${(bytes / 1024 ** 2).toFixed(1)} MB`;
  return `${Math.max(1, Math.round(bytes / 1024))} KB`;
}

export function formatAge(seconds: number, now = Math.floor(Date.now() / 1000)): string {
  const delta = Math.max(0, now - seconds);
  if (delta < 60) return "just now";
  if (delta < 3600) return `${Math.floor(delta / 60)} min ago`;
  if (delta < 86400) return `${Math.floor(delta / 3600)} h ago`;
  return `${Math.floor(delta / 86400)} d ago`;
}

const CSS = `
:root{color-scheme:light dark;--bg:#fff;--surface:#f4f5f7;--line:#e3e5ea;--text:#14161a;--muted:#6b7080;--accent:#2f6df0;--on-accent:#fff;--icon:56px}
@media (prefers-color-scheme:dark){:root{--bg:#0e0f12;--surface:#17191e;--line:#262932;--text:#f2f3f5;--muted:#8d92a0;--accent:#4f8cff}}
*{box-sizing:border-box}
body{margin:0;background:var(--bg);color:var(--text);font:16px/1.5 -apple-system,BlinkMacSystemFont,"SF Pro Text",system-ui,sans-serif;-webkit-text-size-adjust:100%}
main{max-width:46rem;margin:0 auto;padding:max(1.5rem,env(safe-area-inset-top)) 1.25rem 4rem}
header.top{display:flex;align-items:baseline;justify-content:space-between;gap:1rem;margin-bottom:2.5rem}
header.top a{color:var(--text);text-decoration:none}
.brand{font-weight:650;font-size:1.05rem;letter-spacing:-.01em}
nav a{color:var(--muted);font-size:.9rem;margin-left:1rem}
h1{font-size:2rem;line-height:1.15;letter-spacing:-.02em;margin:0 0 .5rem}
h2{font-size:1.1rem;margin:2.5rem 0 .75rem}
p.lead,.muted{color:var(--muted)}
ul.plain{list-style:none;margin:0;padding:0}
.row{display:flex;align-items:center;gap:1rem;padding:1rem 0;border-top:1px solid var(--line)}
ul.plain>li:first-child .row{border-top:0}
.row .grow{flex:1;min-width:0}
.row a.title{color:var(--text);text-decoration:none;font-weight:600}
.icon{width:var(--icon);height:var(--icon);border-radius:22.5%;object-fit:cover;background:var(--surface);flex:none;display:grid;place-items:center;font-weight:600;color:var(--muted);font-size:1.4rem}
.meta{color:var(--muted);font-size:.875rem;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
.btn{display:inline-block;border:0;border-radius:999px;background:var(--accent);color:var(--on-accent);font:inherit;font-weight:600;font-size:.95rem;padding:.55rem 1.25rem;text-decoration:none;cursor:pointer;flex:none}
.btn.quiet{background:var(--surface);color:var(--text)}
.tabs{display:flex;gap:.5rem;margin:0 0 1rem}
.tabs a{color:var(--muted);text-decoration:none;padding:.3rem .8rem;border-radius:999px;font-size:.9rem}
.tabs a[aria-current=page]{background:var(--surface);color:var(--text)}
code{font:.85em ui-monospace,SFMono-Regular,Menlo,monospace}
.empty{padding:2rem 0;color:var(--muted)}
form.inline{display:inline;margin:0}
a{color:var(--accent)}
`;

export interface PageOptions {
  title: string;
  body: string;
  signedIn?: boolean;
}

export function page({ title, body, signedIn }: PageOptions): string {
  const nav = signedIn ? `<nav><a href="/">Apps</a><a href="/devices">Devices</a></nav>` : "";
  return `<!doctype html><html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover">
<meta name="robots" content="noindex"><meta name="color-scheme" content="light dark">
<title>${esc(title)} · GitKittie Shelf</title><style>${CSS}</style></head>
<body><main><header class="top"><a class="brand" href="/">GitKittie Shelf</a>${nav}</header>${body}</main></body></html>`;
}

function iconTag(app: App): string {
  return app.has_icon
    ? `<img class="icon" src="/apps/${encodeURIComponent(app.id)}/icon.png" alt="" width="56" height="56">`
    : `<div class="icon" aria-hidden="true">${esc(app.name.slice(0, 1).toUpperCase())}</div>`;
}

export interface Links {
  /** Signed itms-services link, iOS builds only. */
  install: (build: Build) => string;
  /** Signed download URL. */
  download: (build: Build) => string;
}

function action(build: Build, links: Links): string {
  return build.platform === "ios"
    ? `<a class="btn" href="${esc(links.install(build))}">Install</a>`
    : `<a class="btn" href="${esc(links.download(build))}">Download</a>`;
}

export function signedOutPage(): string {
  return page({
    title: "Private",
    body: `<h1>This shelf is private.</h1>
<p class="lead">Open a login link on this device to sign in. Create one with <code>shelf login-link --name "iPhone"</code>.</p>`,
  });
}

export function loginPage(name: string, secret: string): string {
  return page({
    title: "Sign in",
    body: `<h1>Sign in this device</h1>
<p class="lead">This adds <strong>${esc(name)}</strong> to your shelf. The link works once.</p>
<form method="post" action="/login/${esc(encodeURIComponent(secret))}"><button class="btn" type="submit">Sign in as ${esc(name)}</button></form>`,
  });
}

export function loginFailedPage(): string {
  return page({
    title: "Link not valid",
    body: `<h1>This link is no longer valid.</h1><p class="lead">Login links work once and expire. Create a new one with <code>shelf login-link</code>.</p>`,
  });
}

export function homePage(apps: App[], latest: Build[], links: Links, now = Math.floor(Date.now() / 1000)): string {
  const items = apps
    .map((app) => {
      const mine = latest.filter((build) => build.app === app.id);
      const dev = mine.find((build) => build.channel === "dev" && build.platform === "ios") ?? mine.find((build) => build.channel === "dev") ?? mine[0];
      const summary = mine.length
        ? mine.map((b) => `${esc(b.channel)} ${esc(b.platform)} ${esc(b.version)} (${esc(b.build_number)})`).join(" · ")
        : "No builds yet";
      return `<li><div class="row"><a href="/apps/${encodeURIComponent(app.id)}">${iconTag(app)}</a>
<div class="grow"><a class="title" href="/apps/${encodeURIComponent(app.id)}">${esc(app.name)}</a>
<div class="meta">${summary}${dev ? ` · ${esc(formatAge(dev.created_at, now))}` : ""}</div></div>${dev ? action(dev, links) : ""}</div></li>`;
    })
    .join("");
  return page({
    title: "Apps",
    signedIn: true,
    body: `<h1>Apps</h1><p class="lead">The latest development and beta builds.</p>${
      apps.length ? `<ul class="plain">${items}</ul>` : `<p class="empty">Nothing on the shelf yet. Push a build with <code>shelf push</code>.</p>`
    }`,
  });
}

export function appPage(app: App, channels: string[], channel: string, builds: Build[], links: Links, now = Math.floor(Date.now() / 1000)): string {
  const tabs = channels.map((name) => `<a href="?channel=${esc(name)}"${name === channel ? ' aria-current="page"' : ""}>${esc(name)}</a>`).join("");
  const rows = builds
    .map(
      (build) => `<li><div class="row"><div class="grow"><div><strong>${esc(build.version)}</strong> <span class="muted">(${esc(build.build_number)}) · ${esc(build.platform)}</span></div>
<div class="meta">${[build.branch, build.commit && `<code>${esc(build.commit)}</code>`, formatAge(build.created_at, now), formatSize(build.size)]
        .filter(Boolean)
        .map((part) => (typeof part === "string" && part.startsWith("<code>") ? part : esc(part)))
        .join(" · ")}</div>${build.notes ? `<div class="meta">${esc(build.notes)}</div>` : ""}</div>${action(build, links)}</div></li>`,
    )
    .join("");
  return page({
    title: app.name,
    signedIn: true,
    body: `<div class="row" style="border:0;padding-top:0">${iconTag(app)}<div><h1 style="margin:0">${esc(app.name)}</h1><div class="meta">${esc(app.bundle_id)}</div></div></div>
<div class="tabs" style="margin-top:1.5rem">${tabs}</div>
${builds.length ? `<ul class="plain">${rows}</ul>` : `<p class="empty">No ${esc(channel)} builds.</p>`}`,
  });
}

export interface DeviceRow {
  id: string;
  name: string;
  created_at: number;
  last_used_at: number | null;
}

export function devicesPage(devices: DeviceRow[], currentId: string, now = Math.floor(Date.now() / 1000)): string {
  const rows = devices
    .map(
      (device) => `<li><div class="row"><div class="grow"><strong>${esc(device.name)}</strong>${device.id === currentId ? ' <span class="muted">(this device)</span>' : ""}
<div class="meta">Signed in ${esc(formatAge(device.created_at, now))} · ${device.last_used_at ? `last used ${esc(formatAge(device.last_used_at, now))}` : "never used"}</div></div>
<form class="inline" method="post" action="/devices/${esc(device.id)}/revoke"><button class="btn quiet" type="submit">Revoke</button></form></div></li>`,
    )
    .join("");
  return page({
    title: "Devices",
    signedIn: true,
    body: `<h1>Devices</h1><p class="lead">Phones and Macs signed in to this shelf. Add one with <code>shelf login-link</code>.</p>
${devices.length ? `<ul class="plain">${rows}</ul>` : `<p class="empty">No devices.</p>`}`,
  });
}
