// The media Worker end to end through its fetch handler. Only R2 is stood in for: a Map that
// implements the few bucket methods the Worker uses (put with the `sha256` check, get, head,
// delete, list with prefix/limit/cursor), the way the relay's tests stand in for the network.

import { beforeEach, describe, expect, it } from "vitest";
import app, { CREATIONS_PER_DAY, MAX_OBJECT_BYTES, type Env } from "../src/index.js";
import { clientProof } from "../src/signature.js";

interface Stored {
  bytes: Uint8Array;
  contentType?: string;
  uploaded: Date;
}

function hex(bytes: Uint8Array): string {
  return [...bytes].map((byte) => byte.toString(16).padStart(2, "0")).join("");
}

async function sha256(bytes: Uint8Array): Promise<string> {
  return hex(new Uint8Array(await crypto.subtle.digest("SHA-256", bytes as BufferSource)));
}

class MemoryBucket {
  readonly files = new Map<string, Stored>();

  private describe(key: string, file: Stored) {
    return {
      key,
      size: file.bytes.length,
      uploaded: file.uploaded,
      httpEtag: `"${key.length}-${file.bytes.length}"`,
      httpMetadata: { contentType: file.contentType },
    };
  }

  async put(key: string, value: string | Uint8Array | ReadableStream, options?: { sha256?: string; httpMetadata?: { contentType?: string } }) {
    const bytes =
      typeof value === "string" ? new TextEncoder().encode(value) : new Uint8Array(await new Response(value as BodyInit).arrayBuffer());
    if (options?.sha256 && options.sha256 !== (await sha256(bytes))) {
      throw new Error("put: The SHA-256 checksum you specified did not match what we received. (10037)");
    }
    this.files.set(key, { bytes, contentType: options?.httpMetadata?.contentType, uploaded: new Date() });
  }

  async head(key: string) {
    const file = this.files.get(key);
    return file ? this.describe(key, file) : null;
  }

  async get(key: string) {
    const file = this.files.get(key);
    if (!file) return null;
    return {
      ...this.describe(key, file),
      body: new Response(file.bytes as BodyInit).body,
      json: async () => JSON.parse(new TextDecoder().decode(file.bytes)) as unknown,
    };
  }

  async delete(key: string) {
    this.files.delete(key);
  }

  async list(options: { prefix?: string; limit?: number; cursor?: string }) {
    const keys = [...this.files.keys()].filter((key) => key.startsWith(options.prefix ?? "")).sort();
    let start = 0;
    if (options.cursor !== undefined) {
      if (!/^after:/.test(options.cursor)) throw new Error("list: bad cursor");
      const after = options.cursor.slice(6);
      start = keys.findIndex((key) => key > after);
      if (start < 0) start = keys.length;
    }
    const limit = options.limit ?? 1000;
    const page = keys.slice(start, start + limit);
    const truncated = start + limit < keys.length;
    return {
      objects: page.map((key) => this.describe(key, this.files.get(key)!)),
      truncated,
      cursor: truncated ? `after:${page[page.length - 1]}` : undefined,
    };
  }
}

let bucket: MemoryBucket;
const env = (): Env => ({ MEDIA: bucket as unknown as R2Bucket });
const call = (path: string, init: RequestInit = {}) => app.fetch(new Request(`https://media.test${path}`, init), env());

const clientID = "c".repeat(32);

async function createSpace(id = clientID): Promise<{ space: string; key: string }> {
  const body = "";
  const response = await call("/v1/spaces", {
    method: "POST",
    body,
    headers: { "x-gitkanban-client": await clientProof(id, body, Math.floor(Date.now() / 1000)) },
  });
  expect(response.status).toBe(201);
  return (await response.json()) as { space: string; key: string };
}

async function put(space: string, key: string, bytes: Uint8Array, options: { hash?: string; type?: string; length?: string | null } = {}) {
  const hash = options.hash ?? (await sha256(bytes));
  const headers: Record<string, string> = { authorization: `Bearer ${key}`, "content-type": options.type ?? "image/png" };
  if (options.length !== null) headers["content-length"] = options.length ?? String(bytes.length);
  return call(`/v1/spaces/${space}/objects/${hash}`, { method: "PUT", body: bytes as BodyInit, headers });
}

const bytesOf = (text: string) => new TextEncoder().encode(text);

beforeEach(() => {
  bucket = new MemoryBucket();
});

describe("POST /v1/spaces", () => {
  it("creates a space and keeps only the hash of the key", async () => {
    const { space, key } = await createSpace();
    expect(space).toMatch(/^[0-9a-f]{32}$/);
    expect(key).toMatch(/^[0-9a-f]{64}$/);
    const meta = JSON.parse(new TextDecoder().decode(bucket.files.get(`spaces/${space}/meta.json`)!.bytes)) as Record<string, string>;
    expect(meta.keyHash).toBe(await sha256(bytesOf(key)));
    expect(meta.createdAt).toMatch(/^\d{4}-\d\d-\d\dT/);
    expect(JSON.stringify([...bucket.files.entries()].map(([k, v]) => [k, new TextDecoder().decode(v.bytes)]))).not.toContain(key);
  });

  it("gives every space its own id and key", async () => {
    const [a, b] = [await createSpace(), await createSpace()];
    expect(a.space).not.toBe(b.space);
    expect(a.key).not.toBe(b.key);
  });

  it("needs a client proof", async () => {
    expect((await call("/v1/spaces", { method: "POST", body: "" })).status).toBe(401);
    const stale = await clientProof(clientID, "", Math.floor(Date.now() / 1000) - 3600);
    expect((await call("/v1/spaces", { method: "POST", body: "", headers: { "x-gitkanban-client": stale } })).status).toBe(401);
    const forBody = await clientProof(clientID, "other", Math.floor(Date.now() / 1000));
    expect((await call("/v1/spaces", { method: "POST", body: "", headers: { "x-gitkanban-client": forBody } })).status).toBe(401);
    expect([...bucket.files.keys()]).toEqual([]);
  });

  it("limits how many spaces one client creates a day", async () => {
    for (let count = 0; count < CREATIONS_PER_DAY; count += 1) await createSpace();
    const body = "";
    const refused = await call("/v1/spaces", {
      method: "POST",
      body,
      headers: { "x-gitkanban-client": await clientProof(clientID, body, Math.floor(Date.now() / 1000)) },
    });
    expect(refused.status).toBe(429);
    // Another client is unaffected.
    await createSpace("d".repeat(32));
  });
});

describe("objects", () => {
  it("stores, reads back, and says what it holds", async () => {
    const { space, key } = await createSpace();
    const bytes = bytesOf("hello media");
    const hash = await sha256(bytes);
    const stored = await put(space, key, bytes);
    expect(stored.status).toBe(201);
    expect(await stored.json()).toEqual({ sha256: hash, stored: true });

    const got = await call(`/v1/spaces/${space}/objects/${hash}`, { headers: { authorization: `Bearer ${key}` } });
    expect(got.status).toBe(200);
    expect(new Uint8Array(await got.arrayBuffer())).toEqual(bytes);
    expect(got.headers.get("content-type")).toBe("image/png");
    expect(got.headers.get("content-length")).toBe(String(bytes.length));
    expect(got.headers.get("etag")).toBeTruthy();
    expect(got.headers.get("cache-control")).toBe("private, max-age=31536000, immutable");

    const head = await call(`/v1/spaces/${space}/objects/${hash}`, { method: "HEAD", headers: { authorization: `Bearer ${key}` } });
    expect(head.status).toBe(200);
    expect(head.headers.get("content-length")).toBe(String(bytes.length));
    expect(head.headers.get("content-type")).toBe("image/png");
    expect(await head.text()).toBe("");

    const again = await call(`/v1/spaces/${space}/objects/${hash}`, {
      headers: { authorization: `Bearer ${key}`, "if-none-match": got.headers.get("etag")! },
    });
    expect(again.status).toBe(304);
  });

  it("treats a second put of the same object as a success that changes nothing", async () => {
    const { space, key } = await createSpace();
    const bytes = bytesOf("same");
    await put(space, key, bytes, { type: "text/plain" });
    const before = bucket.files.get(`spaces/${space}/objects/${await sha256(bytes)}`)!;
    const second = await put(space, key, bytes, { type: "application/other" });
    expect(second.status).toBe(200);
    expect(await second.json()).toEqual({ sha256: await sha256(bytes), stored: false });
    expect(bucket.files.get(`spaces/${space}/objects/${await sha256(bytes)}`)).toBe(before);
    expect(before.contentType).toBe("text/plain");
  });

  it("rejects a body that is not the hash in the path", async () => {
    const { space, key } = await createSpace();
    const wrong = await sha256(bytesOf("something else"));
    const response = await put(space, key, bytesOf("hello"), { hash: wrong });
    expect(response.status).toBe(422);
    expect(bucket.files.has(`spaces/${space}/objects/${wrong}`)).toBe(false);
  });

  it("requires a content length within the limit", async () => {
    const { space, key } = await createSpace();
    expect((await put(space, key, bytesOf("x"), { length: null })).status).toBe(411);
    expect((await put(space, key, bytesOf("x"), { length: String(MAX_OBJECT_BYTES + 1) })).status).toBe(413);
    expect((await put(space, key, bytesOf("x"), { length: "abc" })).status).toBe(400);
    expect((await put(space, key, bytesOf("x"), { length: "-1" })).status).toBe(400);
    expect([...bucket.files.keys()].filter((name) => name.includes("/objects/"))).toEqual([]);
    // Exactly the limit is not refused for its size.
    expect((await put(space, key, bytesOf("x"), { length: String(MAX_OBJECT_BYTES) })).status).not.toBe(413);
  });

  it("deletes, and says 404 afterwards", async () => {
    const { space, key } = await createSpace();
    const bytes = bytesOf("gone soon");
    await put(space, key, bytes);
    const url = `/v1/spaces/${space}/objects/${await sha256(bytes)}`;
    expect((await call(url, { method: "DELETE", headers: { authorization: `Bearer ${key}` } })).status).toBe(204);
    expect((await call(url, { headers: { authorization: `Bearer ${key}` } })).status).toBe(404);
    expect((await call(url, { method: "DELETE", headers: { authorization: `Bearer ${key}` } })).status).toBe(404);
  });
});

describe("authorisation", () => {
  it("answers 401 for a missing or wrong key, on every endpoint", async () => {
    const { space, key } = await createSpace();
    const bytes = bytesOf("secret");
    await put(space, key, bytes);
    const hash = await sha256(bytes);
    const wrong = `Bearer ${"0".repeat(64)}`;
    for (const authorization of [undefined, wrong, `Bearer ${key.toUpperCase()}`, `Basic ${key}`, `Bearer ${key.slice(1)}`]) {
      const headers: Record<string, string> = authorization ? { authorization } : {};
      for (const [method, path] of [
        ["GET", `/v1/spaces/${space}/objects/${hash}`],
        ["HEAD", `/v1/spaces/${space}/objects/${hash}`],
        ["DELETE", `/v1/spaces/${space}/objects/${hash}`],
        ["GET", `/v1/spaces/${space}/objects`],
        ["GET", `/v1/spaces/${space}/usage`],
      ] as const) {
        expect((await call(path, { method, headers })).status, `${method} ${path} ${authorization}`).toBe(401);
      }
      const putAttempt = await call(`/v1/spaces/${space}/objects/${hash}`, {
        method: "PUT",
        body: bytes as BodyInit,
        headers: { ...headers, "content-length": String(bytes.length) },
      });
      expect(putAttempt.status).toBe(401);
    }
    expect(bucket.files.has(`spaces/${space}/objects/${hash}`)).toBe(true);
  });

  it("answers 404 for an unknown space and for an unknown object, the same either way", async () => {
    const { space, key } = await createSpace();
    const hash = await sha256(bytesOf("never stored"));
    const unknownObject = await call(`/v1/spaces/${space}/objects/${hash}`, { headers: { authorization: `Bearer ${key}` } });
    const unknownSpace = await call(`/v1/spaces/${"1".repeat(32)}/objects/${hash}`, { headers: { authorization: `Bearer ${key}` } });
    expect(unknownObject.status).toBe(404);
    expect(unknownSpace.status).toBe(404);
    expect(await unknownObject.text()).toBe(await unknownSpace.text());
  });

  it("rejects path segments that are not strict lowercase hex", async () => {
    const { space, key } = await createSpace();
    const auth = { authorization: `Bearer ${key}` };
    const hash = await sha256(bytesOf("x"));
    for (const path of [
      `/v1/spaces/${space.toUpperCase()}/usage`,
      `/v1/spaces/${space}%2F..%2F${space}/usage`,
      `/v1/spaces/${space.slice(1)}/usage`,
      `/v1/spaces/${space}/objects/${hash.toUpperCase()}`,
      `/v1/spaces/${space}/objects/${hash.slice(1)}`,
      `/v1/spaces/${space}/objects/${hash}%2F..%2Fmeta.json`,
      `/v1/spaces/${space}/objects/..%2Fmeta.json`,
      `/v1/spaces/${space}/objects/${hash}/`,
    ]) {
      expect((await call(path, { headers: auth })).status, path).toBe(404);
    }
  });
});

describe("spaces are isolated", () => {
  it("does not let a key, a listing, usage or a delete reach another space", async () => {
    const a = await createSpace();
    const b = await createSpace();
    const bytes = bytesOf("only in a");
    const hash = await sha256(bytes);
    await put(a.space, a.key, bytes);
    await put(b.space, b.key, bytesOf("only in b"));

    expect((await call(`/v1/spaces/${b.space}/objects/${hash}`, { headers: { authorization: `Bearer ${b.key}` } })).status).toBe(404);
    expect((await call(`/v1/spaces/${a.space}/objects/${hash}`, { headers: { authorization: `Bearer ${b.key}` } })).status).toBe(401);
    expect((await put(a.space, b.key, bytesOf("planted"))).status).toBe(401);
    expect((await call(`/v1/spaces/${b.space}/objects/${hash}`, { method: "DELETE", headers: { authorization: `Bearer ${b.key}` } })).status).toBe(404);

    const list = (await (await call(`/v1/spaces/${b.space}/objects`, { headers: { authorization: `Bearer ${b.key}` } })).json()) as { objects: { sha256: string }[] };
    expect(list.objects.map((o) => o.sha256)).toEqual([await sha256(bytesOf("only in b"))]);
    const usage = await call(`/v1/spaces/${b.space}/usage`, { headers: { authorization: `Bearer ${b.key}` } });
    expect(await usage.json()).toEqual({ objects: 1, bytes: 9 });
    expect(bucket.files.has(`spaces/${a.space}/objects/${hash}`)).toBe(true);
  });
});

describe("listing and usage", () => {
  it("counts objects and bytes", async () => {
    const { space, key } = await createSpace();
    expect(await (await call(`/v1/spaces/${space}/usage`, { headers: { authorization: `Bearer ${key}` } })).json()).toEqual({ objects: 0, bytes: 0 });
    await put(space, key, bytesOf("12345"));
    await put(space, key, bytesOf("1234567"));
    expect(await (await call(`/v1/spaces/${space}/usage`, { headers: { authorization: `Bearer ${key}` } })).json()).toEqual({ objects: 2, bytes: 12 });
  });

  it("pages through objects with a cursor", async () => {
    const { space, key } = await createSpace();
    const wanted: string[] = [];
    for (let index = 0; index < 5; index += 1) {
      const bytes = bytesOf(`object ${index}`);
      await put(space, key, bytes);
      wanted.push(await sha256(bytes));
    }
    // The Worker asks for 500 a page; shrink the stand-in's pages to make it page.
    const realList = bucket.list.bind(bucket);
    bucket.list = (options) => realList({ ...options, limit: Math.min(options.limit ?? 1000, 2) });
    const seen: string[] = [];
    let cursor: string | null = null;
    let pages = 0;
    do {
      const response = await call(`/v1/spaces/${space}/objects${cursor ? `?cursor=${encodeURIComponent(cursor)}` : ""}`, {
        headers: { authorization: `Bearer ${key}` },
      });
      const page = (await response.json()) as { objects: { sha256: string; size: number; uploaded: string }[]; next: string | null };
      for (const object of page.objects) {
        expect(object.size).toBe(8);
        expect(Number.isNaN(Date.parse(object.uploaded))).toBe(false);
        seen.push(object.sha256);
      }
      cursor = page.next;
      pages += 1;
    } while (cursor);
    expect(pages).toBe(3);
    expect([...seen].sort()).toEqual([...wanted].sort());
  });

  it("rejects a bad cursor", async () => {
    const { space, key } = await createSpace();
    expect((await call(`/v1/spaces/${space}/objects?cursor=garbage`, { headers: { authorization: `Bearer ${key}` } })).status).toBe(400);
    expect((await call(`/v1/spaces/${space}/objects?cursor=`, { headers: { authorization: `Bearer ${key}` } })).status).toBe(400);
  });
});

describe("CORS", () => {
  it("answers the preflight for GET and HEAD with Authorization", async () => {
    const response = await call("/v1/spaces/" + "a".repeat(32) + "/objects/" + "b".repeat(64), {
      method: "OPTIONS",
      headers: { origin: "https://app.example", "access-control-request-method": "GET", "access-control-request-headers": "authorization" },
    });
    expect(response.status).toBe(204);
    expect(response.headers.get("access-control-allow-origin")).toBe("*");
    expect(response.headers.get("access-control-allow-methods")).toContain("GET");
    expect(response.headers.get("access-control-allow-methods")).toContain("HEAD");
    expect(response.headers.get("access-control-allow-headers")?.toLowerCase()).toContain("authorization");
  });

  it("marks real responses, errors included, and exposes the ETag", async () => {
    const { space, key } = await createSpace();
    const bytes = bytesOf("cors");
    await put(space, key, bytes);
    const ok = await call(`/v1/spaces/${space}/objects/${await sha256(bytes)}`, { headers: { authorization: `Bearer ${key}`, origin: "https://app.example" } });
    expect(ok.headers.get("access-control-allow-origin")).toBe("*");
    expect(ok.headers.get("access-control-expose-headers")).toContain("ETag");
    const denied = await call(`/v1/spaces/${space}/usage`);
    expect(denied.status).toBe(401);
    expect(denied.headers.get("access-control-allow-origin")).toBe("*");
  });
});
