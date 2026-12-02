// GitKittie media store: content-addressed files per space in one R2 bucket.
//
//   POST   /v1/spaces                        create a space (with a client proof); returns {space, key}
//   PUT    /v1/spaces/:space/objects/:sha256 store bytes (Bearer key); the body's SHA-256 must be :sha256
//   GET    /v1/spaces/:space/objects/:sha256 the bytes (Bearer key); HEAD the same without a body
//   DELETE /v1/spaces/:space/objects/:sha256 remove one
//   GET    /v1/spaces/:space/objects         {objects: [{sha256,size,uploaded}], next}
//   GET    /v1/spaces/:space/usage           {objects, bytes}
//
// Layout in the bucket: spaces/<space>/meta.json ({keyHash, createdAt}), spaces/<space>/objects/<sha256>,
// clients/<client id>/<yyyy-mm-dd>/<space> (empty markers that count creations, see `CREATIONS_PER_DAY`).
// Only the SHA-256 of a space's key is stored. Nothing is logged but what Cloudflare itself logs.

import { Hono } from "hono";
import { randomHex, sameSecret, sha256Hex, verifiedClient } from "./signature.js";

export interface Env {
  MEDIA: R2Bucket;
}

const SPACE = /^[0-9a-f]{32}$/;
const SHA256 = /^[0-9a-f]{64}$/;
const BEARER = /^Bearer ([0-9a-f]{64})$/;
/** A registration is one short JSON object (or nothing). */
const MAX_REGISTRATION_BYTES = 2_000;
export const MAX_OBJECT_BYTES = 50 * 1024 * 1024;
/** How many spaces one client id may create per UTC day. */
export const CREATIONS_PER_DAY = 20;
const LIST_PAGE = 500;

const app = new Hono<{ Bindings: Env }>();

// Browsers (the web apps) read objects with the Authorization header, so GET and HEAD answer CORS.
// The key is a bearer token, not a cookie, so any origin may ask: it still needs the key.
app.use("*", async (context, next) => {
  await next();
  context.header("Access-Control-Allow-Origin", "*");
  context.header("Access-Control-Expose-Headers", "ETag, Content-Length, Content-Type");
});

app.options("*", (context) =>
  context.body(null, 204, {
    "Access-Control-Allow-Methods": "GET, HEAD, OPTIONS",
    "Access-Control-Allow-Headers": "Authorization, If-None-Match",
    "Access-Control-Max-Age": "86400",
  }),
);

app.get("/", (context) => context.json({ service: "gitkittie-media", ok: true }));

interface SpaceMeta {
  keyHash: string;
  createdAt: string;
}

const metaKey = (space: string): string => `spaces/${space}/meta.json`;
const objectKey = (space: string, sha256: string): string => `spaces/${space}/objects/${sha256}`;
const objectPrefix = (space: string): string => `spaces/${space}/objects/`;

const NOT_FOUND = { error: "not found" } as const;

app.post("/v1/spaces", async (context) => {
  const text = await context.req.text();
  if (text.length > MAX_REGISTRATION_BYTES) return context.json({ error: "payload too large" }, 413);
  const client = await verifiedClient(text, context.req.header("x-gitkanban-client"), Math.floor(Date.now() / 1000));
  if (!client) return context.json({ error: "not accepted" }, 401);

  // Rate limit without any extra Cloudflare resource: each creation leaves an empty marker
  // object under the client's id and the day, and a client with CREATIONS_PER_DAY markers today
  // is turned away. R2 has no atomic counter, so two simultaneous requests can both slip under
  // the limit; the id is chosen by the client, so this stops loops and accidents, not an
  // attacker who rotates ids. (Cloudflare's own rate limiting rules are the answer to that.)
  const day = new Date().toISOString().slice(0, 10);
  const today = await context.env.MEDIA.list({ prefix: `clients/${client}/${day}/`, limit: CREATIONS_PER_DAY });
  if (today.objects.length >= CREATIONS_PER_DAY) return context.json({ error: "too many spaces today" }, 429);

  const space = randomHex(16);
  const key = randomHex(32);
  const meta: SpaceMeta = { keyHash: await sha256Hex(key), createdAt: new Date().toISOString() };
  await context.env.MEDIA.put(`clients/${client}/${day}/${space}`, new Uint8Array(0));
  await context.env.MEDIA.put(metaKey(space), JSON.stringify(meta), { httpMetadata: { contentType: "application/json" } });
  return context.json({ space, key }, 201);
});

type Gate = { ok: true } | { ok: false; status: 401 | 404 };

/** Whether `space` exists and the request carries its key. 404 for a missing space, 401 for a bad key. */
async function gate(env: Env, space: string, authorization: string | undefined): Promise<Gate> {
  if (!SPACE.test(space)) return { ok: false, status: 404 };
  const stored = await env.MEDIA.get(metaKey(space));
  if (!stored) return { ok: false, status: 404 };
  const meta = (await stored.json()) as SpaceMeta;
  const key = BEARER.exec(authorization ?? "")?.[1];
  if (!key) return { ok: false, status: 401 };
  return (await sameSecret(await sha256Hex(key), meta.keyHash)) ? { ok: true } : { ok: false, status: 401 };
}

function refusal(status: 401 | 404) {
  return status === 401 ? { error: "not accepted" } : NOT_FOUND;
}

app.put("/v1/spaces/:space/objects/:sha256", async (context) => {
  const { space, sha256 } = context.req.param();
  if (!SHA256.test(sha256)) return context.json(NOT_FOUND, 404);
  const access = await gate(context.env, space, context.req.header("authorization"));
  if (!access.ok) return context.json(refusal(access.status), access.status);

  const declared = context.req.header("content-length");
  if (declared === undefined) return context.json({ error: "content-length required" }, 411);
  if (!/^\d{1,15}$/.test(declared)) return context.json({ error: "bad content-length" }, 400);
  if (Number(declared) > MAX_OBJECT_BYTES) return context.json({ error: "too large" }, 413);
  if (!context.req.raw.body) return context.json({ error: "body required" }, 400);

  if (await context.env.MEDIA.head(objectKey(space, sha256))) return context.json({ sha256, stored: false }, 200);

  const type = (context.req.header("content-type") ?? "").slice(0, 255) || "application/octet-stream";
  try {
    await context.env.MEDIA.put(objectKey(space, sha256), context.req.raw.body, {
      sha256,
      httpMetadata: { contentType: type },
    });
  } catch (error) {
    // R2 refuses a body whose digest is not the one given (error 10037).
    if (error instanceof Error && /checksum|digest|10037/i.test(error.message)) {
      return context.json({ error: "body does not match sha256" }, 422);
    }
    throw error;
  }
  return context.json({ sha256, stored: true }, 201);
});

app.on(["GET", "HEAD"], "/v1/spaces/:space/objects/:sha256", async (context) => {
  const { space, sha256 } = context.req.param();
  if (!SHA256.test(sha256)) return context.json(NOT_FOUND, 404);
  const access = await gate(context.env, space, context.req.header("authorization"));
  if (!access.ok) return context.json(refusal(access.status), access.status);

  const head = context.req.method === "HEAD";
  const object = head ? await context.env.MEDIA.head(objectKey(space, sha256)) : await context.env.MEDIA.get(objectKey(space, sha256));
  if (!object) return context.json(NOT_FOUND, 404);
  const headers: Record<string, string> = {
    "Content-Type": object.httpMetadata?.contentType ?? "application/octet-stream",
    "Content-Length": String(object.size),
    ETag: object.httpEtag,
    "Cache-Control": "private, max-age=31536000, immutable",
  };
  if (context.req.header("if-none-match") === object.httpEtag) {
    return new Response(null, { status: 304, headers: { ETag: object.httpEtag, "Cache-Control": headers["Cache-Control"]! } });
  }
  if (head) return new Response(null, { status: 200, headers });
  return new Response((object as R2ObjectBody).body, { status: 200, headers });
});

app.delete("/v1/spaces/:space/objects/:sha256", async (context) => {
  const { space, sha256 } = context.req.param();
  if (!SHA256.test(sha256)) return context.json(NOT_FOUND, 404);
  const access = await gate(context.env, space, context.req.header("authorization"));
  if (!access.ok) return context.json(refusal(access.status), access.status);
  if (!(await context.env.MEDIA.head(objectKey(space, sha256)))) return context.json(NOT_FOUND, 404);
  await context.env.MEDIA.delete(objectKey(space, sha256));
  return new Response(null, { status: 204 });
});

app.get("/v1/spaces/:space/objects", async (context) => {
  const { space } = context.req.param();
  const access = await gate(context.env, space, context.req.header("authorization"));
  if (!access.ok) return context.json(refusal(access.status), access.status);
  const cursor = context.req.query("cursor");
  if (cursor !== undefined && (cursor.length === 0 || cursor.length > 2048)) return context.json({ error: "bad cursor" }, 400);
  let page: R2Objects;
  try {
    page = await context.env.MEDIA.list({ prefix: objectPrefix(space), limit: LIST_PAGE, ...(cursor ? { cursor } : {}) });
  } catch {
    return context.json({ error: "bad cursor" }, 400);
  }
  const prefix = objectPrefix(space);
  return context.json({
    objects: page.objects.map((object) => ({
      sha256: object.key.slice(prefix.length),
      size: object.size,
      uploaded: object.uploaded.toISOString(),
    })),
    next: page.truncated ? page.cursor : null,
  });
});

app.get("/v1/spaces/:space/usage", async (context) => {
  const { space } = context.req.param();
  const access = await gate(context.env, space, context.req.header("authorization"));
  if (!access.ok) return context.json(refusal(access.status), access.status);
  let objects = 0;
  let bytes = 0;
  let cursor: string | undefined;
  for (;;) {
    const page = await context.env.MEDIA.list({ prefix: objectPrefix(space), limit: 1000, ...(cursor ? { cursor } : {}) });
    for (const object of page.objects) {
      objects += 1;
      bytes += object.size;
    }
    if (!page.truncated) break;
    cursor = page.cursor;
  }
  return context.json({ objects, bytes });
});

app.notFound((context) => context.json(NOT_FOUND, 404));

export default app;
