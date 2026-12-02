import { readFileSync } from 'node:fs'
import { join } from 'node:path'
import { describe, expect, it } from 'vitest'
import { parseMediaConfig, parseMediaPointer, serialiseMediaConfig, serialiseMediaPointer } from '../src/index.js'

interface Vector {
  name: string
  hex: string
  pointer: { sha256: string; size: number; type: string; name?: string } | null
}
const fixture = JSON.parse(readFileSync(join(import.meta.dirname, 'fixtures', 'media-pointer-vectors.json'), 'utf8')) as {
  vectors: Vector[]
}
const bytesOf = (hex: string) => new Uint8Array(Buffer.from(hex, 'hex'))

describe('shared media pointer vectors', () => {
  it('has vectors of both kinds', () => {
    expect(fixture.vectors.some((v) => v.pointer)).toBe(true)
    expect(fixture.vectors.filter((v) => !v.pointer).length).toBeGreaterThan(20)
  })
  for (const v of fixture.vectors) {
    it(v.name, () => {
      const bytes = bytesOf(v.hex)
      expect(parseMediaPointer(bytes)).toEqual(v.pointer)
      if (v.pointer) expect(Buffer.from(serialiseMediaPointer(v.pointer)).toString('hex')).toBe(v.hex)
    })
  }
})

describe('media pointer', () => {
  const sha256 = 'f'.repeat(64)
  it('round-trips with and without a name', () => {
    for (const pointer of [
      { sha256, size: 0, type: 'text/plain' },
      { sha256, size: 52428800, type: 'video/mp4', name: 'clip 1.mp4' },
    ]) {
      expect(parseMediaPointer(serialiseMediaPointer(pointer))).toEqual(pointer)
    }
  })
  it('writes the documented text', () => {
    expect(new TextDecoder().decode(serialiseMediaPointer({ sha256, size: 7, type: 'image/png', name: 'a.png' }))).toBe(
      `gitkittie-media 1\nsha256 ${sha256}\nsize 7\ntype image/png\nname a.png\n`,
    )
  })
  it('refuses to write what it would not read', () => {
    expect(() => serialiseMediaPointer({ sha256: sha256.toUpperCase(), size: 1, type: 'a/b' })).toThrow()
    expect(() => serialiseMediaPointer({ sha256, size: -1, type: 'a/b' })).toThrow()
    expect(() => serialiseMediaPointer({ sha256, size: 1.5, type: 'a/b' })).toThrow()
    expect(() => serialiseMediaPointer({ sha256, size: 1, type: 'nope' })).toThrow()
    expect(() => serialiseMediaPointer({ sha256, size: 1, type: 'a/b', name: 'x\ny' })).toThrow()
    expect(() => serialiseMediaPointer({ sha256, size: 1, type: 'a/b', name: 'n'.repeat(600) })).toThrow()
  })
})

describe('media config', () => {
  const good = { version: 1, url: 'https://media.example.com', space: 'a'.repeat(32), key: 'b'.repeat(64) }
  const parse = (o: unknown) => parseMediaConfig(JSON.stringify(o))
  it('round-trips', () => {
    expect(parseMediaConfig(serialiseMediaConfig(good as never))).toEqual(good)
  })
  it('drops a trailing slash and ignores unknown keys', () => {
    expect(parse({ ...good, url: 'https://media.example.com/', extra: 1 })).toEqual(good)
  })
  it('allows plain http only for localhost', () => {
    expect(parse({ ...good, url: 'http://localhost:8787' })).not.toBeNull()
    expect(parse({ ...good, url: 'http://127.0.0.1:8787' })).not.toBeNull()
    expect(parse({ ...good, url: 'http://media.example.com' })).toBeNull()
  })
  it('rejects bad input', () => {
    for (const bad of [
      { ...good, version: 2 },
      { ...good, version: '1' },
      { ...good, url: 'ftp://x.example.com' },
      { ...good, url: 'not a url' },
      { ...good, url: 'https://user:pw@x.example.com' },
      { ...good, url: 'https://x.example.com/?a=1' },
      { ...good, url: 'https://x.example.com/#f' },
      { ...good, url: 5 },
      { ...good, space: 'A'.repeat(32) },
      { ...good, space: 'a'.repeat(31) },
      { ...good, key: 'B'.repeat(64) },
      { ...good, key: 'b'.repeat(63) + 'g' },
      { version: 1, url: good.url, space: good.space },
      null,
      [],
      'text',
    ]) {
      expect(parse(bad)).toBeNull()
    }
    expect(parseMediaConfig('{nope')).toBeNull()
    expect(() => serialiseMediaConfig({ ...good, key: 'x' } as never)).toThrow()
  })
})
