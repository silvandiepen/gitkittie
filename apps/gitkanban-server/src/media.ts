import { createHash, randomBytes } from "node:crypto";
import { createWriteStream } from "node:fs";
import { mkdir, readFile, readdir, realpath, rename, stat, unlink, utimes } from "node:fs/promises";
import { dirname, join, sep } from "node:path";
import { Readable, Transform } from "node:stream";
import { pipeline } from "node:stream/promises";
import { HttpError, errnoCode } from "./errors.js";

/**
 * Server-side resolution of the two kinds of pointer a board can keep instead of a big file:
 *
 * - **GitKittie media pointers** (`gitkittie-media 1`): the file itself is a ≤512-byte text
 *   file naming an object on the media service set in the board's `.gitkanban/media.json`.
 *   The service needs a bearer key that lives in that (hidden) file, so only the server can
 *   fetch the object; the key never leaves this process and is never logged.
 * - **Bucket pointers** (`<file>.bucket`, JSON): the file sits in an S3/R2 bucket. The server
 *   has no bucket keys, so it can only fetch objects that have a public address (the pointer's
 *   `url`, or `publicBaseURL` from the board's `.tasks/storage.json`).
 *
 * Mirrors `MediaPointer.swift` / `MediaReader.swift` / `BucketStorage.swift` in GitKanbanKit.
 */

// MARK: Media pointer

export interface MediaPointer {
  sha256: string;
  size: number;
  type: string;
  name?: string;
}

export const MEDIA_POINTER_MAX_BYTES = 512;
const MAGIC = "gitkittie-media 1\n";

function isLowerHex(text: string, length: number): boolean {
  return text.length === length && /^[0-9a-f]+$/.test(text);
}

/**
 * The pointer `bytes` are, or `null` when they are ordinary content. Exactly as strict as the
 * Swift codec: ≤512 bytes, fixed line order, trailing newline, no CR/NUL, lowercase hex,
 * canonical decimal size, `type` a `a/b` token, optional printable `name`.
 */
export function parseMediaPointer(bytes: Uint8Array): MediaPointer | null {
  if (bytes.byteLength > MEDIA_POINTER_MAX_BYTES || bytes.byteLength < MAGIC.length) {
    return null;
  }
  const buffer = Buffer.from(bytes.buffer, bytes.byteOffset, bytes.byteLength);
  if (buffer.subarray(0, MAGIC.length).toString("latin1") !== MAGIC) {
    return null;
  }
  if (buffer.includes(0x0d) || buffer.includes(0x00)) {
    return null;
  }
  let text: string;
  try {
    text = new TextDecoder("utf-8", { fatal: true }).decode(buffer);
  } catch {
    return null;
  }
  const lines = text.split("\n");
  if (lines.pop() !== "") {
    return null;
  }
  if ((lines.length !== 4 && lines.length !== 5) || lines[0] !== "gitkittie-media 1") {
    return null;
  }
  const value = (line: string | undefined, key: string): string | null =>
    line !== undefined && line.startsWith(`${key} `) ? line.slice(key.length + 1) : null;

  const sha256 = value(lines[1], "sha256");
  if (sha256 === null || !isLowerHex(sha256, 64)) {
    return null;
  }
  const digits = value(lines[2], "size");
  if (digits === null || !/^(0|[1-9][0-9]{0,15})$/.test(digits)) {
    return null;
  }
  const size = Number(digits);
  if (!Number.isSafeInteger(size)) {
    return null;
  }
  const type = value(lines[3], "type");
  if (type === null || type.length === 0 || !/^[\x21-\x7e]+$/.test(type)) {
    return null;
  }
  const parts = type.split("/");
  if (parts.length !== 2 || !parts[0] || !parts[1]) {
    return null;
  }
  const pointer: MediaPointer = { sha256, size, type };
  if (lines.length === 5) {
    const name = value(lines[4], "name");
    // Printable: no C0 controls and no DEL.
    if (name === null || name.length === 0 || /[\u0000-\u001f\u007f]/.test(name)) {
      return null;
    }
    pointer.name = name;
  }
  return pointer;
}

// MARK: Media config

export interface MediaConfig {
  url: string;
  space: string;
  /** Bearer token for the media service. Never log, never send to a client. */
  key: string;
}

export const MEDIA_CONFIG_PATH = ".gitkanban/media.json";

function isAllowedServiceUrl(raw: string): boolean {
  let url: URL;
  try {
    url = new URL(raw);
  } catch {
    return false;
  }
  if (!url.hostname) {
    return false;
  }
  return url.protocol === "https:" || (url.protocol === "http:" && (url.hostname === "localhost" || url.hostname === "127.0.0.1"));
}

/** Parses `media.json`. 500 `media_config_invalid` for anything but a usable version 1. */
export function parseMediaConfig(bytes: Uint8Array): MediaConfig {
  const invalid = (reason: string): HttpError =>
    new HttpError(500, "media_config_invalid", `The board's ${MEDIA_CONFIG_PATH} is not valid: ${reason}.`);
  let raw: unknown;
  try {
    raw = JSON.parse(Buffer.from(bytes).toString("utf8"));
  } catch {
    throw invalid("not a JSON object");
  }
  if (typeof raw !== "object" || raw === null || Array.isArray(raw)) {
    throw invalid("not a JSON object");
  }
  const { version, url, space, key } = raw as Record<string, unknown>;
  if (version !== 1) {
    throw invalid("unsupported version");
  }
  if (typeof url !== "string" || !isAllowedServiceUrl(url)) {
    throw invalid("url must be an https address");
  }
  if (typeof space !== "string" || !isLowerHex(space, 32)) {
    throw invalid("space must be 32 lowercase hex characters");
  }
  if (typeof key !== "string" || !isLowerHex(key, 64)) {
    throw invalid("key must be 64 lowercase hex characters");
  }
  return { url, space, key };
}

/** The object URL for a pointer: `{url}/v1/spaces/{space}/objects/{sha256}`, query and fragment dropped. */
export function mediaObjectUrl(config: MediaConfig, sha256: string): string {
  const url = new URL(config.url);
  url.pathname = `/v1/spaces/${config.space}/objects/${sha256}`;
  url.search = "";
  url.hash = "";
  return url.toString();
}

// MARK: Bucket pointer

export interface BucketPointer {
  key: string;
  sha256: string;
  size: number;
  contentType?: string;
  url?: string;
}

export const BUCKET_POINTER_SUFFIX = ".bucket";
export const BUCKET_POINTER_MAX_BYTES = 64 * 1024;
export const STORAGE_CONFIG_PATH = ".tasks/storage.json";

/** Parses a `.bucket` pointer file, or `null` when it isn't one. */
export function parseBucketPointer(bytes: Uint8Array): BucketPointer | null {
  if (bytes.byteLength > BUCKET_POINTER_MAX_BYTES) {
    return null;
  }
  let raw: unknown;
  try {
    raw = JSON.parse(Buffer.from(bytes).toString("utf8"));
  } catch {
    return null;
  }
  if (typeof raw !== "object" || raw === null || Array.isArray(raw)) {
    return null;
  }
  const { key, sha256, size, contentType, url } = raw as Record<string, unknown>;
  if (typeof key !== "string" || key.length === 0 || typeof sha256 !== "string" || !Number.isSafeInteger(size) || (size as number) < 0) {
    return null;
  }
  const normalised = sha256.toLowerCase();
  if (!isLowerHex(normalised, 64)) {
    return null;
  }
  const pointer: BucketPointer = { key, sha256: normalised, size: size as number };
  if (typeof contentType === "string" && /^[\x21-\x7e]+\/[\x21-\x7e]+$/.test(contentType)) {
    pointer.contentType = contentType;
  }
  if (typeof url === "string" && url.length > 0) {
    pointer.url = url;
  }
  return pointer;
}

/** The public address of a bucket object: the pointer's own `url`, else `publicBaseURL` + key. */
export function bucketPublicUrl(pointer: BucketPointer, storageConfig: Uint8Array | null): string | null {
  const candidates: string[] = [];
  if (pointer.url) {
    candidates.push(pointer.url);
  }
  if (storageConfig) {
    try {
      const raw = JSON.parse(Buffer.from(storageConfig).toString("utf8")) as Record<string, unknown>;
      const base = typeof raw.publicBaseURL === "string" ? raw.publicBaseURL.trim().replace(/\/+$/, "") : "";
      if (base) {
        candidates.push(`${base}/${pointer.key.split("/").map(encodeURIComponent).join("/")}`);
      }
    } catch {
      // An unreadable storage.json just means no public base address.
    }
  }
  return candidates.find(isAllowedServiceUrl) ?? null;
}

// MARK: Finding a board's settings

/**
 * Reads the nearest `<ancestor>/<configRel>` from the directory holding `fileReal` up to
 * `rootReal` (the served folder holds many repositories; the closest one owns the file).
 * The config's realpath must stay inside the root. Returns `null` when there is none.
 */
export async function readNearestConfig(rootReal: string, fileReal: string, configRel: string): Promise<Uint8Array | null> {
  let dir = dirname(fileReal);
  for (;;) {
    if (dir !== rootReal && !dir.startsWith(rootReal + sep)) {
      return null;
    }
    const candidate = join(dir, ...configRel.split("/"));
    try {
      const real = await realpath(candidate);
      if (real.startsWith(rootReal + sep)) {
        return await readFile(real);
      }
    } catch (error) {
      const code = errnoCode(error);
      if (code !== "ENOENT" && code !== "ENOTDIR") {
        throw error;
      }
    }
    if (dir === rootReal) {
      return null;
    }
    dir = dirname(dir);
  }
}

// MARK: Verified object cache

export interface FetchSpec {
  url: string;
  /** Extra request headers (e.g. `Authorization`). Never logged or echoed. */
  headers?: Record<string, string>;
}

export interface MediaCacheOptions {
  /** Stop waiting for response headers, or for the next body chunk, after this long. */
  timeoutMs?: number;
  /** Prune least-recently-used objects once the cache grows past this. */
  maxBytes?: number;
}

export const DEFAULT_MEDIA_TIMEOUT_MS = 60_000;
export const DEFAULT_MEDIA_CACHE_MAX_BYTES = 5 * 1024 * 1024 * 1024;

/**
 * Content-addressed cache of verified objects: `<dir>/<sha256>`. An object is only ever
 * renamed into place after its size and SHA-256 matched, so a hit is trusted after a size
 * check. Concurrent requests for the same object share one download.
 */
export class MediaCache {
  private readonly inFlight = new Map<string, Promise<string>>();
  private readonly timeoutMs: number;
  private readonly maxBytes: number;

  constructor(
    readonly dir: string,
    options: MediaCacheOptions = {},
  ) {
    this.timeoutMs = options.timeoutMs ?? DEFAULT_MEDIA_TIMEOUT_MS;
    this.maxBytes = options.maxBytes ?? DEFAULT_MEDIA_CACHE_MAX_BYTES;
  }

  /** Absolute path of the verified object, downloading it first when it isn't cached. */
  async ensure(sha256: string, size: number, source: () => Promise<FetchSpec>): Promise<string> {
    const path = join(this.dir, sha256);
    try {
      const stats = await stat(path);
      if (stats.isFile() && stats.size === size) {
        const now = new Date();
        await utimes(path, now, now).catch(() => undefined);
        return path;
      }
      await unlink(path).catch(() => undefined);
    } catch (error) {
      if (errnoCode(error) !== "ENOENT") {
        throw error;
      }
    }
    const pending = this.inFlight.get(sha256);
    if (pending) {
      return pending;
    }
    const download = (async () => {
      try {
        await this.download(path, sha256, size, await source());
        await this.prune(sha256);
        return path;
      } finally {
        this.inFlight.delete(sha256);
      }
    })();
    this.inFlight.set(sha256, download);
    return download;
  }

  private async download(target: string, sha256: string, size: number, spec: FetchSpec): Promise<void> {
    await mkdir(this.dir, { recursive: true });
    const controller = new AbortController();
    let timer = setTimeout(() => controller.abort(), this.timeoutMs);
    const touch = (): void => {
      clearTimeout(timer);
      timer = setTimeout(() => controller.abort(), this.timeoutMs);
    };
    const temp = join(this.dir, `.${sha256}-${randomBytes(6).toString("hex")}.part`);
    let renamed = false;
    try {
      let response: Response;
      try {
        response = await fetch(spec.url, { headers: spec.headers ?? {}, signal: controller.signal, redirect: "follow" });
      } catch {
        if (controller.signal.aborted) {
          throw new HttpError(504, "media_timeout", "The media service did not answer in time.");
        }
        throw new HttpError(502, "media_unavailable", "The media service could not be reached.");
      }
      if (response.status !== 200 || !response.body) {
        await response.body?.cancel().catch(() => undefined);
        throw new HttpError(502, "media_unavailable", `The media service could not load the file (HTTP ${response.status}).`, {
          upstreamStatus: response.status,
        });
      }
      const hash = createHash("sha256");
      let received = 0;
      const body = Readable.fromWeb(response.body as import("node:stream/web").ReadableStream<Uint8Array>);
      const verify = new Transform({
        transform(chunk: Buffer, _encoding, callback) {
          touch();
          received += chunk.byteLength;
          if (received > size) {
            callback(new HttpError(502, "media_checksum_mismatch", `The media service sent more than the expected ${size} bytes.`));
            return;
          }
          hash.update(chunk);
          callback(null, chunk);
        },
      });
      try {
        await pipeline(body, verify, createWriteStream(temp, { flags: "wx" }));
      } catch (error) {
        if (error instanceof HttpError) {
          throw error;
        }
        if (controller.signal.aborted) {
          throw new HttpError(504, "media_timeout", "The media service stopped sending the file.");
        }
        throw new HttpError(502, "media_unavailable", "The download from the media service broke off.");
      }
      if (received !== size) {
        throw new HttpError(502, "media_checksum_mismatch", `The download was incomplete (${received} of ${size} bytes).`);
      }
      if (hash.digest("hex") !== sha256) {
        throw new HttpError(502, "media_checksum_mismatch", "The downloaded media does not match its fingerprint.");
      }
      await rename(temp, target);
      renamed = true;
    } finally {
      clearTimeout(timer);
      if (!renamed) {
        await unlink(temp).catch(() => undefined);
      }
    }
  }

  /** Drops least-recently-used objects (never `keep`) until the cache fits `maxBytes`. */
  private async prune(keep: string): Promise<void> {
    const names = await readdir(this.dir);
    const objects: { name: string; size: number; used: number }[] = [];
    let total = 0;
    for (const name of names) {
      if (name.startsWith(".")) {
        continue;
      }
      try {
        const stats = await stat(join(this.dir, name));
        if (stats.isFile()) {
          objects.push({ name, size: stats.size, used: stats.mtimeMs });
          total += stats.size;
        }
      } catch {
        // Removed meanwhile.
      }
    }
    objects.sort((a, b) => a.used - b.used);
    for (const object of objects) {
      if (total <= this.maxBytes) {
        break;
      }
      if (object.name === keep) {
        continue;
      }
      await unlink(join(this.dir, object.name)).catch(() => undefined);
      total -= object.size;
    }
  }
}
