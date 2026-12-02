// The media contract: where a repo's large files live (`.gitkanban/media.json`) and the
// pointer file that stands in for one inside the repo. Pure functions over bytes and text,
// mirrored in Swift; the shared vectors in tests/fixtures/media-pointer-vectors.json keep
// both sides honest.

const SPACE = /^[0-9a-f]{32}$/
const KEY = /^[0-9a-f]{64}$/
const SHA256 = /^[0-9a-f]{64}$/

/** The media store a repo uses. Written to `.gitkanban/media.json`. */
export interface MediaConfig {
  version: 1
  /** https base of the media store, no trailing slash, no query or fragment. */
  url: string
  /** 32 lowercase hex. */
  space: string
  /** 64 lowercase hex: the bearer key of the space. */
  key: string
}

function validBaseURL(text: string): boolean {
  let url: URL
  try {
    url = new URL(text)
  } catch {
    return false
  }
  if (url.username || url.password || url.search || url.hash || text.includes('?') || text.includes('#')) return false
  const local = url.hostname === 'localhost' || url.hostname === '127.0.0.1'
  if (url.protocol === 'https:') return true
  return url.protocol === 'http:' && local
}

/**
 * Reads `.gitkanban/media.json`. Strict about the four fields and the version; unknown extra
 * keys are ignored (a later version may add some and an older reader should still work).
 * Returns `null` for anything else.
 */
export function parseMediaConfig(text: string): MediaConfig | null {
  let value: unknown
  try {
    value = JSON.parse(text)
  } catch {
    return null
  }
  if (typeof value !== 'object' || value === null || Array.isArray(value)) return null
  const o = value as Record<string, unknown>
  if (o.version !== 1) return null
  if (typeof o.url !== 'string' || !validBaseURL(o.url)) return null
  if (typeof o.space !== 'string' || !SPACE.test(o.space)) return null
  if (typeof o.key !== 'string' || !KEY.test(o.key)) return null
  return { version: 1, url: o.url.replace(/\/+$/, ''), space: o.space, key: o.key }
}

/** The file's text. Throws on a config `parseMediaConfig` would reject. */
export function serialiseMediaConfig(config: MediaConfig): string {
  const text = JSON.stringify({ version: 1, url: config.url, space: config.space, key: config.key }, null, 2) + '\n'
  if (!parseMediaConfig(text)) throw new Error('invalid media config')
  return text
}

// --- pointer files ----------------------------------------------------------------------

export const MEDIA_POINTER_MAGIC = 'gitkittie-media 1\n'
export const MEDIA_POINTER_MAX_BYTES = 512

/** What a pointer file says about the file it replaces. */
export interface MediaPointer {
  /** SHA-256 of the file's bytes, 64 lowercase hex. */
  sha256: string
  /** Size in bytes. */
  size: number
  /** MIME type, e.g. `image/png`. */
  type: string
  /** Original file name, when known. */
  name?: string
}

// No whitespace or control characters in a type; `type/subtype` shape.
const MIME = /^[^\s\u0000-\u001f\u007f/]+\/[^\s\u0000-\u001f\u007f/]+$/u
const CANONICAL_SIZE = /^(0|[1-9][0-9]{0,15})$/

function validName(name: string): boolean {
  // At least one visible character; no control characters (so no CR, LF or NUL).
  return name.length > 0 && !/[\u0000-\u001f\u007f]/u.test(name)
}

/**
 * The pointer in `bytes`, or `null` when they are ordinary content. A pointer is at most 512
 * bytes of valid UTF-8, begins with `gitkittie-media 1\n` and has exactly these lines in this
 * order, each ending in `\n`: `sha256 <hex>`, `size <n>`, `type <mime>`, optionally `name <text>`.
 */
export function parseMediaPointer(bytes: Uint8Array): MediaPointer | null {
  if (bytes.length === 0 || bytes.length > MEDIA_POINTER_MAX_BYTES) return null
  let text: string
  try {
    text = new TextDecoder('utf-8', { fatal: true, ignoreBOM: true }).decode(bytes)
  } catch {
    return null
  }
  if (!text.startsWith(MEDIA_POINTER_MAGIC)) return null
  if (text.includes('\r') || text.includes('\u0000') || !text.endsWith('\n')) return null
  const lines = text.slice(0, -1).split('\n')
  // lines[0] is the magic; then sha256, size, type, and optionally name.
  if (lines.length !== 4 && lines.length !== 5) return null
  const [, sha, size, type, name] = lines
  if (!sha!.startsWith('sha256 ') || !size!.startsWith('size ') || !type!.startsWith('type ')) return null
  const hash = sha!.slice(7)
  const sizeText = size!.slice(5)
  const mime = type!.slice(5)
  if (!SHA256.test(hash) || !CANONICAL_SIZE.test(sizeText) || !MIME.test(mime)) return null
  const pointer: MediaPointer = { sha256: hash, size: Number(sizeText), type: mime }
  if (name !== undefined) {
    if (!name.startsWith('name ')) return null
    const value = name.slice(5)
    if (!validName(value)) return null
    pointer.name = value
  }
  return pointer
}

/** The pointer file's bytes. Throws when the pointer is invalid or would not fit 512 bytes. */
export function serialiseMediaPointer(pointer: MediaPointer): Uint8Array {
  let text = `${MEDIA_POINTER_MAGIC}sha256 ${pointer.sha256}\nsize ${pointer.size}\ntype ${pointer.type}\n`
  if (pointer.name !== undefined) text += `name ${pointer.name}\n`
  const bytes = new TextEncoder().encode(text)
  const back = parseMediaPointer(bytes)
  if (!back || back.sha256 !== pointer.sha256 || back.size !== pointer.size) {
    throw new Error('invalid media pointer')
  }
  return bytes
}
