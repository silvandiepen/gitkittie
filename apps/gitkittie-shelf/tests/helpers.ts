import { env, exports } from "cloudflare:workers";
import { createToken } from "../src/auth.js";
import { sha256Hex } from "../src/crypto.js";

export const ORIGIN = "https://shelf.test";

export function call(path: string, init: RequestInit = {}): Promise<Response> {
  return exports.default.fetch(new Request(`${ORIGIN}${path}`, { redirect: "manual", ...init }));
}

export async function pushToken(name = "test"): Promise<string> {
  return (await createToken(env, name, "push")).secret;
}

export function bearer(token: string, extra: Record<string, string> = {}): Record<string, string> {
  return { Authorization: `Bearer ${token}`, ...extra };
}

export async function sha256Bytes(bytes: Uint8Array): Promise<string> {
  const digest = new Uint8Array(await crypto.subtle.digest("SHA-256", bytes));
  return Array.from(digest, (byte) => byte.toString(16).padStart(2, "0")).join("");
}

export function randomBytes(length: number): Uint8Array {
  const out = new Uint8Array(length);
  for (let offset = 0; offset < length; offset += 65536) crypto.getRandomValues(out.subarray(offset, Math.min(offset + 65536, length)));
  return out;
}

export interface PushOptions {
  app?: string;
  channel?: string;
  platform?: string;
  version?: string;
  build?: string;
  bytes?: Uint8Array;
  /** Part sizes; R2 needs every part but the last to be equal and at least 5 MiB. */
  partSize?: number;
  sha256?: string;
}

/** The full push flow through the Worker's HTTP API: create, parts, complete. */
export async function push(token: string, options: PushOptions = {}): Promise<Response> {
  const bytes = options.bytes ?? randomBytes(2048);
  const platform = options.platform ?? "ios";
  const filename = platform === "ios" ? "App.ipa" : "App.zip";
  const created = await call("/api/v1/uploads", {
    method: "POST",
    headers: bearer(token, { "Content-Type": "application/json" }),
    body: JSON.stringify({ app: options.app ?? "demo-app", channel: options.channel ?? "dev", platform, filename, size: bytes.length }),
  });
  if (created.status !== 201) return created;
  const { id } = (await created.json()) as { id: string };
  const partSize = options.partSize ?? bytes.length;
  const parts: unknown[] = [];
  for (let offset = 0, n = 1; offset < bytes.length; offset += partSize, n += 1) {
    const chunk = bytes.slice(offset, offset + partSize);
    const part = await call(`/api/v1/uploads/${id}/parts/${n}`, { method: "PUT", headers: bearer(token), body: chunk });
    if (part.status !== 200) return part;
    parts.push(await part.json());
  }
  return call(`/api/v1/uploads/${id}/complete`, {
    method: "POST",
    headers: bearer(token, { "Content-Type": "application/json" }),
    body: JSON.stringify({
      parts, sha256: options.sha256 ?? (await sha256Bytes(bytes)), version: options.version ?? "1.0.0", build_number: options.build ?? "1",
      bundle_id: "app.demo", name: "Demo App", branch: "main", commit: "abc1234", notes: "test build",
    }),
  });
}

export { sha256Hex };
