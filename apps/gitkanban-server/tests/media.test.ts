import { createHash, randomBytes } from "node:crypto";
import { createServer, type IncomingMessage, type Server, type ServerResponse } from "node:http";
import type { AddressInfo } from "node:net";
import { readdir } from "node:fs/promises";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { createApp } from "../src/app.js";
import { MediaCache, parseBucketPointer, parseMediaConfig, parseMediaPointer } from "../src/media.js";
import { makeTempDir, type TempDir } from "./helpers.js";

const SPACE = "0123456789abcdef0123456789abcdef";
const KEY = "f".repeat(64);

function sha(bytes: Uint8Array): string {
  return createHash("sha256").update(bytes).digest("hex");
}

function pointerText(bytes: Uint8Array, type: string, name?: string, overrides: { sha256?: string; size?: number } = {}): string {
  return (
    `gitkittie-media 1\nsha256 ${overrides.sha256 ?? sha(bytes)}\nsize ${overrides.size ?? bytes.byteLength}\ntype ${type}\n` +
    (name ? `name ${name}\n` : "")
  );
}

/** A real HTTP server standing in for the media service (and a public bucket address). */
interface FakeService {
  url: string;
  objects: Map<string, Uint8Array>;
  requests: { path: string; authorization: string | undefined }[];
  /** Overrides the response for the next requests. */
  mode: "ok" | "500" | "corrupt" | "hang";
  close(): Promise<void>;
}

async function startService(): Promise<FakeService> {
  const objects = new Map<string, Uint8Array>();
  const requests: FakeService["requests"] = [];
  const service = { objects, requests, mode: "ok" } as FakeService;
  const server: Server = createServer((req: IncomingMessage, res: ServerResponse) => {
    requests.push({ path: req.url ?? "", authorization: req.headers.authorization });
    if (service.mode === "hang") {
      return;
    }
    if (service.mode === "500") {
      res.writeHead(500).end("boom");
      return;
    }
    const match = /^\/v1\/spaces\/([0-9a-f]{32})\/objects\/([0-9a-f]{64})$/.exec(req.url ?? "");
    const publicMatch = /^\/public\/(.+)$/.exec(req.url ?? "");
    let body: Uint8Array | undefined;
    if (match) {
      if (match[1] !== SPACE || req.headers.authorization !== `Bearer ${KEY}`) {
        res.writeHead(401).end();
        return;
      }
      body = objects.get(match[2]!);
    } else if (publicMatch) {
      body = objects.get(decodeURIComponent(publicMatch[1]!));
    }
    if (!body) {
      res.writeHead(404).end();
      return;
    }
    if (service.mode === "corrupt") {
      body = Uint8Array.from(body, (byte, i) => (i === 0 ? byte ^ 0xff : byte));
    }
    res.writeHead(200, { "Content-Type": "application/octet-stream", "Content-Length": String(body.byteLength) });
    res.end(Buffer.from(body));
  });
  await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
  service.url = `http://127.0.0.1:${(server.address() as AddressInfo).port}`;
  service.close = () =>
    new Promise<void>((resolve) => {
      server.closeAllConnections();
      server.close(() => resolve());
    });
  return service;
}

let root: TempDir;
let cache: TempDir;
let service: FakeService;
const video = new Uint8Array(randomBytes(64 * 1024));

beforeEach(async () => {
  root = await makeTempDir();
  cache = await makeTempDir("gks-cache-");
  service = await startService();
  service.objects.set(sha(video), video);
  await root.write("Board/.gitkanban/media.json", JSON.stringify({ version: 1, url: service.url, space: SPACE, key: KEY }));
  await root.write("Board/review/clip.mp4", pointerText(video, "video/mp4", "Clip één.mp4"));
});

afterEach(async () => {
  await service.close();
  await root.cleanup();
  await cache.cleanup();
});

function app(timeoutMs = 2000) {
  return createApp({ root: root.path, allowedLogins: [] }, { mediaCache: new MediaCache(cache.path, { timeoutMs }) });
}

const CLIP = `/api/file?path=${encodeURIComponent("Board/review/clip.mp4")}`;

describe("media pointers on GET /api/file", () => {
  it("serves the verified object with the pointer's type and name", async () => {
    const res = await app().request(CLIP);
    expect(res.status).toBe(200);
    expect(res.headers.get("Content-Type")).toBe("video/mp4");
    expect(res.headers.get("Content-Length")).toBe(String(video.byteLength));
    expect(res.headers.get("ETag")).toBe(`"sha256-${sha(video)}"`);
    expect(res.headers.get("Accept-Ranges")).toBe("bytes");
    expect(res.headers.get("Content-Disposition")).toBe(
      `inline; filename="Clip __n.mp4"; filename*=UTF-8''Clip%20%C3%A9%C3%A9n.mp4`,
    );
    expect(new Uint8Array(await res.arrayBuffer())).toEqual(video);
    expect(service.requests).toEqual([
      { path: `/v1/spaces/${SPACE}/objects/${sha(video)}`, authorization: `Bearer ${KEY}` },
    ]);
  });

  it("serves byte ranges (206) from the cache after one download", async () => {
    const a = app();
    const res = await a.request(CLIP, { headers: { Range: "bytes=100-199" } });
    expect(res.status).toBe(206);
    expect(res.headers.get("Content-Range")).toBe(`bytes 100-199/${video.byteLength}`);
    expect(new Uint8Array(await res.arrayBuffer())).toEqual(video.subarray(100, 200));

    const tail = await a.request(CLIP, { headers: { Range: "bytes=-10" } });
    expect(tail.status).toBe(206);
    expect(new Uint8Array(await tail.arrayBuffer())).toEqual(video.subarray(video.byteLength - 10));

    // A fresh app over the same cache directory doesn't download again either.
    const again = await app().request(CLIP, { headers: { Range: "bytes=0-0" } });
    expect(new Uint8Array(await again.arrayBuffer())).toEqual(video.subarray(0, 1));
    expect(service.requests).toHaveLength(1);
  });

  it("shares one download between concurrent requests", async () => {
    const a = app();
    const responses = await Promise.all(
      [0, 1, 2, 3].map((i) => a.request(CLIP, { headers: { Range: `bytes=${i * 10}-${i * 10 + 9}` } })),
    );
    for (const [i, res] of responses.entries()) {
      expect(new Uint8Array(await res.arrayBuffer())).toEqual(video.subarray(i * 10, i * 10 + 10));
    }
    expect(service.requests).toHaveLength(1);
  });

  it("answers HEAD, 304 and 416 from the pointer without downloading", async () => {
    const a = app();
    const head = await a.request(CLIP, { method: "HEAD" });
    expect(head.status).toBe(200);
    expect(head.headers.get("Content-Length")).toBe(String(video.byteLength));
    const etag = head.headers.get("ETag")!;
    expect((await a.request(CLIP, { headers: { "If-None-Match": etag } })).status).toBe(304);
    const bad = await a.request(CLIP, { headers: { Range: `bytes=${video.byteLength}-` } });
    expect(bad.status).toBe(416);
    expect(bad.headers.get("Content-Range")).toBe(`bytes */${video.byteLength}`);
    expect(service.requests).toHaveLength(0);
  });

  it("serves the pointer text itself with raw=1", async () => {
    const res = await app().request(`${CLIP}&raw=1`);
    expect(res.status).toBe(200);
    expect(await res.text()).toBe(pointerText(video, "video/mp4", "Clip één.mp4"));
    expect(service.requests).toHaveLength(0);
  });

  it("uses the nearest board's media.json", async () => {
    const other = new Uint8Array(randomBytes(300));
    service.objects.set(sha(other), other);
    await root.write("Board/Nested/.gitkanban/media.json", "{}");
    await root.write("Board/Nested/a.png", pointerText(other, "image/png"));
    const res = await app().request(`/api/file?path=${encodeURIComponent("Board/Nested/a.png")}`);
    expect(res.status).toBe(500);
    expect(await res.json()).toMatchObject({ error: "media_config_invalid" });
  });

  it("500s with media_config_missing when no board above has media.json", async () => {
    await root.write("Elsewhere/clip.mp4", pointerText(video, "video/mp4"));
    const res = await app().request(`/api/file?path=${encodeURIComponent("Elsewhere/clip.mp4")}`);
    expect(res.status).toBe(500);
    expect(await res.json()).toMatchObject({ error: "media_config_missing" });
    expect(service.requests).toHaveLength(0);
  });

  it("502s when the media service fails, and never echoes the key", async () => {
    service.mode = "500";
    const res = await app().request(CLIP);
    expect(res.status).toBe(502);
    const text = await res.text();
    expect(JSON.parse(text)).toMatchObject({ error: "media_unavailable", upstreamStatus: 500 });
    expect(text).not.toContain(KEY);
  });

  it("502s when the media service is down", async () => {
    await service.close();
    const res = await app().request(CLIP);
    expect(res.status).toBe(502);
    expect(await res.json()).toMatchObject({ error: "media_unavailable" });
  });

  it("504s when the media service doesn't answer", async () => {
    service.mode = "hang";
    const res = await app(200).request(CLIP);
    expect(res.status).toBe(504);
    expect(await res.json()).toMatchObject({ error: "media_timeout" });
  });

  it("502s on a checksum mismatch and caches nothing", async () => {
    service.mode = "corrupt";
    const res = await app().request(CLIP);
    expect(res.status).toBe(502);
    expect(await res.json()).toMatchObject({ error: "media_checksum_mismatch" });
    expect(await readdir(cache.path)).toEqual([]);
  });

  it("502s on a size mismatch", async () => {
    await root.write("Board/review/short.mp4", pointerText(video, "video/mp4", undefined, { size: video.byteLength - 1 }));
    const res = await app().request(`/api/file?path=${encodeURIComponent("Board/review/short.mp4")}`);
    expect(res.status).toBe(502);
    expect(await res.json()).toMatchObject({ error: "media_checksum_mismatch" });
  });

  it("still refuses hidden files, media.json included", async () => {
    const res = await app().request(`/api/file?path=${encodeURIComponent("Board/.gitkanban/media.json")}`);
    expect(res.status).toBe(403);
  });

  it("never logs the key", async () => {
    const spies = (["log", "error", "warn", "info", "debug"] as const).map((level) => vi.spyOn(console, level));
    service.mode = "500";
    await (await app().request(CLIP)).arrayBuffer();
    service.mode = "ok";
    await (await app().request(CLIP)).arrayBuffer();
    for (const spy of spies) {
      expect(JSON.stringify(spy.mock.calls)).not.toContain(KEY);
      spy.mockRestore();
    }
  });

  it("serves near-miss pointer text as ordinary content", async () => {
    await root.write("Board/notes.txt", "gitkittie-media 1\nhello\n");
    const res = await app().request(`/api/file?path=${encodeURIComponent("Board/notes.txt")}`);
    expect(res.status).toBe(200);
    expect(await res.text()).toBe("gitkittie-media 1\nhello\n");
  });
});

describe("bucket pointers on GET /api/file", () => {
  const image = new Uint8Array(randomBytes(2048));
  const objectKey = `tasks/v1/objects/${sha(image).slice(0, 2)}/${sha(image)}.png`;

  beforeEach(() => {
    service.objects.set(objectKey, image);
  });

  it("serves a missing file from its .bucket pointer's public url", async () => {
    await root.write(
      "Board/review/shot.png.bucket",
      JSON.stringify({ version: 1, key: objectKey, sha256: sha(image), size: image.byteLength, url: `${service.url}/public/${objectKey}` }),
    );
    const res = await app().request(`/api/file?path=${encodeURIComponent("Board/review/shot.png")}`);
    expect(res.status).toBe(200);
    expect(res.headers.get("Content-Type")).toBe("image/png");
    expect(new Uint8Array(await res.arrayBuffer())).toEqual(image);
  });

  it("falls back to publicBaseURL in .tasks/storage.json", async () => {
    await root.write("Board/.tasks/storage.json", JSON.stringify({ enabled: true, endpoint: "", bucket: "b", publicBaseURL: `${service.url}/public/` }));
    await root.write(
      "Board/review/shot.png.bucket",
      JSON.stringify({ version: 1, key: objectKey, sha256: sha(image), size: image.byteLength, contentType: "image/png" }),
    );
    const res = await app().request(`/api/file?path=${encodeURIComponent("Board/review/shot.png")}`, { headers: { Range: "bytes=0-9" } });
    expect(res.status).toBe(206);
    expect(new Uint8Array(await res.arrayBuffer())).toEqual(image.subarray(0, 10));
  });

  it("500s with bucket_not_public when there is no public address", async () => {
    await root.write("Board/review/shot.png.bucket", JSON.stringify({ version: 1, key: objectKey, sha256: sha(image), size: image.byteLength }));
    const res = await app().request(`/api/file?path=${encodeURIComponent("Board/review/shot.png")}`);
    expect(res.status).toBe(500);
    expect(await res.json()).toMatchObject({ error: "bucket_not_public" });
  });

  it("still 404s a missing file without a pointer", async () => {
    expect((await app().request(`/api/file?path=${encodeURIComponent("Board/none.png")}`)).status).toBe(404);
  });
});

describe("codecs", () => {
  it("parses a media pointer exactly like the Swift codec", () => {
    const enc = (text: string) => new TextEncoder().encode(text);
    const hash = "a".repeat(64);
    expect(parseMediaPointer(enc(`gitkittie-media 1\nsha256 ${hash}\nsize 12\ntype video/mp4\n`))).toEqual({
      sha256: hash,
      size: 12,
      type: "video/mp4",
    });
    expect(parseMediaPointer(enc(`gitkittie-media 1\nsha256 ${hash}\nsize 12\ntype video/mp4\nname a b.mp4\n`))?.name).toBe("a b.mp4");
    for (const bad of [
      `gitkittie-media 1\nsha256 ${hash}\nsize 12\ntype video/mp4`, // no trailing newline
      `gitkittie-media 1\nsha256 ${hash.toUpperCase()}\nsize 12\ntype video/mp4\n`,
      `gitkittie-media 1\nsha256 ${hash}\nsize 012\ntype video/mp4\n`,
      `gitkittie-media 1\nsha256 ${hash}\nsize 12\ntype video\n`,
      `gitkittie-media 1\r\nsha256 ${hash}\nsize 12\ntype video/mp4\n`,
      `gitkittie-media 1\nsha256 ${hash}\nsize 12\ntype video/mp4\n\n`,
      `gitkittie-media 1\nsha256 ${hash}\nsize 12\ntype video/mp4\nname \n`,
      `gitkittie-media 1\nsha256 ${hash}\nsize 12\ntype video/mp4\nname ${"x".repeat(500)}\n`,
    ]) {
      expect(parseMediaPointer(enc(bad))).toBeNull();
    }
  });

  it("validates media.json", () => {
    const enc = (value: unknown) => new TextEncoder().encode(JSON.stringify(value));
    expect(parseMediaConfig(enc({ version: 1, url: "https://m.example", space: SPACE, key: KEY }))).toEqual({
      url: "https://m.example",
      space: SPACE,
      key: KEY,
    });
    expect(() => parseMediaConfig(enc({ version: 2, url: "https://m.example", space: SPACE, key: KEY }))).toThrow(/version/);
    expect(() => parseMediaConfig(enc({ version: 1, url: "http://m.example", space: SPACE, key: KEY }))).toThrow(/https/);
    expect(() => parseMediaConfig(enc({ version: 1, url: "https://m.example", space: "x", key: KEY }))).toThrow(/space/);
    expect(() => parseMediaConfig(enc({ version: 1, url: "https://m.example", space: SPACE, key: "k" }))).toThrow(/key/);
    // The key never ends up in an error message.
    try {
      parseMediaConfig(enc({ version: 1, url: "nope", space: SPACE, key: KEY }));
    } catch (error) {
      expect(String(error)).not.toContain(KEY);
    }
  });

  it("parses bucket pointers", () => {
    const enc = (value: unknown) => new TextEncoder().encode(JSON.stringify(value));
    expect(parseBucketPointer(enc({ key: "k", sha256: "A".repeat(64), size: 3 }))).toEqual({ key: "k", sha256: "a".repeat(64), size: 3 });
    expect(parseBucketPointer(enc({ key: "k", sha256: "x", size: 3 }))).toBeNull();
    expect(parseBucketPointer(new TextEncoder().encode("not json"))).toBeNull();
  });
});
