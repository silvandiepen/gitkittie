import { realpathSync } from "node:fs";
import { open, readFile, stat } from "node:fs/promises";
import { basename, join } from "node:path";
import { Readable } from "node:stream";
import { Hono } from "hono";
import { defaultCacheDir, type ServerConfig } from "./config.js";
import { etagFor, etagMatches } from "./etag.js";
import { HttpError } from "./errors.js";
import { PathLocks, currentEtag, deleteFile, listDirectory, writeFileAtomic } from "./files.js";
import { decodeHeaderWord } from "./headers.js";
import { contentTypeFor } from "./mime.js";
import {
  BUCKET_POINTER_MAX_BYTES,
  BUCKET_POINTER_SUFFIX,
  MEDIA_CONFIG_PATH,
  MEDIA_POINTER_MAX_BYTES,
  MediaCache,
  STORAGE_CONFIG_PATH,
  bucketPublicUrl,
  mediaObjectUrl,
  parseBucketPointer,
  parseMediaConfig,
  parseMediaPointer,
  readNearestConfig,
  type BucketPointer,
  type MediaPointer,
} from "./media.js";
import { parseRelPath, resolveExisting, resolveForWrite, type ResolvedPath } from "./paths.js";
import { parseRange } from "./range.js";
import { SharedWatcher } from "./watcher.js";

export const MAX_UPLOAD_BYTES = 200 * 1024 * 1024;
export const PING_INTERVAL_MS = 25_000;

export interface AppOptions {
  /** Shared watcher for `/api/events`; created from the root when omitted. */
  watcher?: SharedWatcher;
  pingIntervalMs?: number;
  maxUploadBytes?: number;
  /** Cache for resolved media/bucket objects; built from `config.cacheDir` when omitted. */
  mediaCache?: MediaCache;
}

const LOGIN_HEADER = "Tailscale-User-Login";
const NAME_HEADER = "Tailscale-User-Name";

/** Builds the HTTP app for one served root. Pure apart from the filesystem it serves. */
export function createApp(
  config: Pick<ServerConfig, "root" | "allowedLogins" | "cacheDir" | "mediaCacheMaxBytes">,
  options: AppOptions = {},
): Hono {
  const rootReal = realpathSync(config.root);
  const watcher = options.watcher ?? new SharedWatcher(rootReal);
  const pingIntervalMs = options.pingIntervalMs ?? PING_INTERVAL_MS;
  const maxUploadBytes = options.maxUploadBytes ?? MAX_UPLOAD_BYTES;
  const allowed = new Set(config.allowedLogins);
  const locks = new PathLocks();
  const mediaCache =
    options.mediaCache ??
    new MediaCache(join(config.cacheDir ?? defaultCacheDir(), "media"), { maxBytes: config.mediaCacheMaxBytes });

  const app = new Hono();

  app.onError((error, c) => {
    if (error instanceof HttpError) {
      const body: Record<string, unknown> = { error: error.code, ...error.extra };
      if (error.message !== error.code) {
        body.message = error.message;
      }
      return c.json(body, error.status);
    }
    console.error("[gitkanban-server] unhandled error:", error);
    return c.json({ error: "internal" }, 500);
  });

  app.notFound((c) => c.json({ error: "not_found" }, 404));

  app.get("/api/health", (c) => c.json({ ok: true, root: basename(rootReal) }));

  app.use("/api/*", async (c, next) => {
    if (allowed.size > 0) {
      const login = c.req.header(LOGIN_HEADER)?.trim();
      if (!login || !allowed.has(login)) {
        return c.json({ error: "forbidden_login" }, 403);
      }
    }
    await next();
  });

  app.get("/api/whoami", (c) => {
    const login = c.req.header(LOGIN_HEADER)?.trim() || null;
    const name = c.req.header(NAME_HEADER)?.trim();
    return c.json({ login, name: name ? decodeHeaderWord(name) : null });
  });

  app.get("/api/list", async (c) => {
    const dir = await resolveExisting(rootReal, c.req.query("path"));
    return c.json(await listDirectory(rootReal, dir));
  });

  app.get("/api/file", async (c) => {
    // `raw=1` serves the stored bytes as they are, pointer text included (for tools that
    // read pointers themselves). Otherwise pointers are resolved to the file they stand for.
    const raw = c.req.query("raw") === "1";
    const requested = c.req.query("path");
    let file: ResolvedPath;
    try {
      file = await resolveExisting(rootReal, requested);
    } catch (error) {
      if (!raw && error instanceof HttpError && error.code === "not_found") {
        const bucket = await readBucketPointer(requested);
        if (bucket) {
          return serveBucketObject(c.req.raw, bucket.file, bucket.pointer);
        }
      }
      throw error;
    }
    // Open first and fstat the handle, so headers and bytes describe the same file even
    // if it's replaced mid-request.
    const handle = await open(file.real, "r");
    let handedOff = false;
    try {
      const stats = await handle.stat({ bigint: true });
      if (!stats.isFile()) {
        throw new HttpError(400, "not_a_file", `"${file.rel}" is not a file.`);
      }
      const size = Number(stats.size);
      if (!raw && size <= MEDIA_POINTER_MAX_BYTES && size > 0) {
        const { buffer, bytesRead } = await handle.read({ buffer: Buffer.alloc(size), position: 0 });
        const pointer = parseMediaPointer(buffer.subarray(0, bytesRead));
        if (pointer) {
          return serveMediaObject(c.req.raw, file, pointer);
        }
      }
      const etag = etagFor(stats);
      const headers = new Headers({
        "Content-Type": contentTypeFor(file.real),
        ETag: etag,
        "Last-Modified": stats.mtime.toUTCString(),
        "Accept-Ranges": "bytes",
        "Cache-Control": "no-cache",
      });
      return await sendBytes(c.req.raw, size, headers, async (start, end) => {
        handedOff = true;
        return handle.createReadStream({ start, end, autoClose: true });
      });
    } finally {
      if (!handedOff) {
        await handle.close();
      }
    }
  });

  /** A media pointer: the object from the board's media service, verified and cached. */
  async function serveMediaObject(request: Request, file: ResolvedPath, pointer: MediaPointer): Promise<Response> {
    const headers = objectHeaders(pointer.sha256, pointer.type, pointer.name ?? basename(file.rel));
    return sendBytes(request, pointer.size, headers, async (start, end) => {
      const path = await mediaCache.ensure(pointer.sha256, pointer.size, async () => {
        const settings = await readNearestConfig(rootReal, file.real, MEDIA_CONFIG_PATH);
        if (!settings) {
          throw new HttpError(500, "media_config_missing", `"${file.rel}" is kept on the media service, and its board has no ${MEDIA_CONFIG_PATH}.`);
        }
        const config = parseMediaConfig(settings);
        return { url: mediaObjectUrl(config, pointer.sha256), headers: { Authorization: `Bearer ${config.key}` } };
      });
      return openCached(path, start, end);
    });
  }

  /** `<path>.bucket` beside a missing file, when it holds a bucket pointer. */
  async function readBucketPointer(requested: string | undefined): Promise<{ file: ResolvedPath; pointer: BucketPointer } | null> {
    const segments = parseRelPath(requested);
    if (segments.length === 0) {
      return null;
    }
    let pointerFile: ResolvedPath;
    try {
      pointerFile = await resolveExisting(rootReal, `${segments.join("/")}${BUCKET_POINTER_SUFFIX}`);
      const stats = await stat(pointerFile.real);
      if (!stats.isFile() || stats.size > BUCKET_POINTER_MAX_BYTES) {
        return null;
      }
    } catch (error) {
      if (error instanceof HttpError && error.code === "not_found") {
        return null;
      }
      throw error;
    }
    const pointer = parseBucketPointer(await readFile(pointerFile.real));
    if (!pointer) {
      return null;
    }
    const rel = segments.join("/");
    return { file: { rel, real: pointerFile.real.slice(0, -BUCKET_POINTER_SUFFIX.length) }, pointer };
  }

  /** A bucket pointer: the object from the bucket's public address, verified and cached. */
  async function serveBucketObject(request: Request, file: ResolvedPath, pointer: BucketPointer): Promise<Response> {
    const headers = objectHeaders(pointer.sha256, pointer.contentType ?? contentTypeFor(file.rel), basename(file.rel));
    return sendBytes(request, pointer.size, headers, async (start, end) => {
      const path = await mediaCache.ensure(pointer.sha256, pointer.size, async () => {
        const storage = await readNearestConfig(rootReal, file.real, STORAGE_CONFIG_PATH);
        const url = bucketPublicUrl(pointer, storage);
        if (!url) {
          throw new HttpError(
            500,
            "bucket_not_public",
            `"${file.rel}" is in a bucket without a public address, and the folder server has no bucket keys.`,
          );
        }
        return { url };
      });
      return openCached(path, start, end);
    });
  }

  app.put("/api/file", async (c) => {
    const declared = Number(c.req.header("Content-Length") ?? "0");
    if (declared > maxUploadBytes) {
      throw new HttpError(413, "payload_too_large", `Body exceeds ${maxUploadBytes} bytes.`);
    }
    const target = await resolveForWrite(rootReal, c.req.query("path"));
    const ifMatch = c.req.header("If-Match");
    const ifNoneMatch = c.req.header("If-None-Match");
    return locks.run(target.target, async () => {
      const etag = await currentEtag(target.target);
      checkPreconditions(etag, ifMatch, ifNoneMatch);
      const fresh = { ...target, exists: etag !== null };
      const newEtag = await writeFileAtomic(fresh, c.req.raw.body, maxUploadBytes);
      return c.json({ etag: newEtag }, 200, { ETag: newEtag });
    });
  });

  app.delete("/api/file", async (c) => {
    const target = await resolveForWrite(rootReal, c.req.query("path"));
    const ifMatch = c.req.header("If-Match");
    return locks.run(target.target, async () => {
      const etag = await currentEtag(target.target);
      if (etag === null) {
        throw new HttpError(404, "not_found", `No such path "${target.rel}".`);
      }
      checkPreconditions(etag, ifMatch, undefined);
      await deleteFile({ ...target, exists: true });
      return c.body(null, 204);
    });
  });

  app.get("/api/events", (c) => {
    const encoder = new TextEncoder();
    const signal = c.req.raw.signal;
    let cleanup: () => void = () => undefined;

    const body = new ReadableStream<Uint8Array>({
      start(controller) {
        let open = true;
        const send = (text: string): void => {
          if (open) {
            controller.enqueue(encoder.encode(text));
          }
        };
        const ping = setInterval(() => send(": ping\n\n"), pingIntervalMs);
        const unsubscribe = watcher.subscribe({
          onChange: (paths) => send(`event: change\ndata: ${JSON.stringify({ paths })}\n\n`),
          onClose: () => {
            if (open) {
              cleanup();
              controller.close();
            }
          },
        });
        const onAbort = (): void => {
          if (open) {
            cleanup();
            controller.close();
          }
        };
        cleanup = () => {
          if (!open) {
            return;
          }
          open = false;
          clearInterval(ping);
          unsubscribe();
          signal.removeEventListener("abort", onAbort);
        };
        signal.addEventListener("abort", onAbort);
        send("retry: 3000\n: connected\n\n");
      },
      cancel() {
        cleanup();
      },
    });

    return new Response(body, {
      headers: {
        "Content-Type": "text/event-stream; charset=utf-8",
        "Cache-Control": "no-cache, no-transform",
        "X-Accel-Buffering": "no",
      },
    });
  });

  return app;
}

/**
 * `If-Match` (any listed ETag must equal the current one; fails when the file is missing)
 * and `If-None-Match: *` (create-only; fails when the file exists). Either failure is 412
 * `{ "error": "conflict", "etag": <current or null> }`.
 */
function checkPreconditions(current: string | null, ifMatch: string | undefined, ifNoneMatch: string | undefined): void {
  if (ifMatch !== undefined) {
    const matches =
      current !== null &&
      ifMatch
        .split(",")
        .map((candidate) => candidate.trim())
        .some((candidate) => candidate === "*" || candidate === current);
    if (!matches) {
      throw new HttpError(412, "conflict", undefined, { etag: current });
    }
  }
  if (ifNoneMatch !== undefined && current !== null && etagMatches(ifNoneMatch, current)) {
    throw new HttpError(412, "conflict", undefined, { etag: current });
  }
}

/** Headers for a resolved pointer object. Content-addressed, so the ETag is its SHA-256. */
function objectHeaders(sha256: string, type: string, name: string): Headers {
  const headers = new Headers({
    "Content-Type": type,
    ETag: `"sha256-${sha256}"`,
    "Accept-Ranges": "bytes",
    "Cache-Control": "no-cache",
    "X-GitKanban-Pointer": "resolved",
  });
  if (name) {
    headers.set("Content-Disposition", contentDisposition(name));
  }
  return headers;
}

/** `inline` with an ASCII fallback and the RFC 5987 UTF-8 name, so a download keeps it. */
function contentDisposition(name: string): string {
  const fallback = name.replace(/[^\x20-\x7e]|["\\]/g, "_");
  const encoded = encodeURIComponent(name).replace(/['()*]/g, (char) => `%${char.charCodeAt(0).toString(16).toUpperCase()}`);
  return `inline; filename="${fallback}"; filename*=UTF-8''${encoded}`;
}

async function openCached(path: string, start: number, end: number): Promise<Readable> {
  const handle = await open(path, "r");
  return handle.createReadStream({ start, end, autoClose: true });
}

/**
 * Conditional GET, single Range, HEAD and streaming for `size` bytes described by `headers`
 * (which must carry the ETag). `openStream` is only called when a body is actually sent, so
 * a 304, 416 or HEAD never touches the bytes (or downloads a pointer's object).
 */
async function sendBytes(
  request: Request,
  size: number,
  headers: Headers,
  openStream: (start: number, end: number) => Promise<Readable>,
): Promise<Response> {
  const etag = headers.get("ETag") ?? "";
  const ifNoneMatch = request.headers.get("If-None-Match");
  if (ifNoneMatch && etagMatches(ifNoneMatch, etag)) {
    return new Response(null, { status: 304, headers });
  }

  const range = parseRange(request.headers.get("Range") ?? undefined, size);
  if (range.kind === "unsatisfiable") {
    headers.set("Content-Range", `bytes */${size}`);
    headers.set("Content-Type", "application/json; charset=utf-8");
    headers.delete("Content-Disposition");
    return new Response(JSON.stringify({ error: "range_not_satisfiable" }), { status: 416, headers });
  }

  const start = range.kind === "partial" ? range.range.start : 0;
  const end = range.kind === "partial" ? range.range.end : size - 1;
  const length = size === 0 ? 0 : end - start + 1;
  headers.set("Content-Length", String(length));
  const status = range.kind === "partial" ? 206 : 200;
  if (range.kind === "partial") {
    headers.set("Content-Range", `bytes ${start}-${end}/${size}`);
  }

  if (request.method === "HEAD" || length === 0) {
    return new Response(null, { status, headers });
  }
  const stream = await openStream(start, end);
  return new Response(Readable.toWeb(stream) as ReadableStream<Uint8Array>, { status, headers });
}
