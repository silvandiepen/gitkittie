import { isMap, isSeq, parseDocument, stringify, type Node, type YAMLMap } from 'yaml'
import { frontmatterRange } from './frontmatter.js'

interface Edit {
  start: number
  end: number
  text: string
}

function inline(value: unknown): string {
  return stringify(value, {
    collectionStyle: 'flow', lineWidth: 0, doubleQuotedMinMultiLineLength: Infinity,
    defaultStringType: typeof value === 'string' && !value.includes('\n') ? 'PLAIN' : 'QUOTE_DOUBLE',
  }).trimEnd()
}

function blockInsertion(source: string, end: number, lines: string, newline: string): Edit {
  if (source[end - 1] === '\n') return { start: end, end, text: lines + newline }
  const lineEnd = source.indexOf('\n', end)
  const start = lineEnd < 0 ? source.length : lineEnd - (source[lineEnd - 1] === '\r' ? 1 : 0)
  return { start, end: start, text: newline + lines }
}

function indentAt(source: string, offset: number): string {
  return ' '.repeat(offset - source.lastIndexOf('\n', offset - 1) - 1)
}

function appendComment(source: string, node: Node, value: unknown, newline: string): Edit | undefined {
  if (!isSeq<Node>(node) || !node.range) return undefined
  if (node.flow) {
    const last = node.items.at(-1)
    const start = last?.range?.[1] ?? node.range[0] + 1
    return { start, end: start, text: (last ? ', ' : '') + inline(value) }
  }
  const pad = indentAt(source, node.range[0])
  const lines = stringify([value], { lineWidth: 0 }).trimEnd().split('\n').map(line => pad + line).join(newline)
  return blockInsertion(source, node.range[1], lines, newline)
}

/** Set fields on one review entry using YAML's source offsets. Existing lines outside
 * those fields, including comments and the other entries, keep their original text. */
export function spliceReviewEntry(
  text: string, section: 'items' | 'questions', index: number, fields: Record<string, unknown>,
): string {
  const range = frontmatterRange(text)
  if (!range) throw new Error('The review file has no frontmatter')
  const source = text.slice(range.start, range.end)
  const doc = parseDocument(source)
  const entries = doc.get(section, true)
  const entry = isSeq<YAMLMap>(entries) ? entries.items[index] : undefined
  if (!isMap<Node, Node>(entry) || !entry.range) throw new Error('The review entry must be a YAML mapping')
  const newline = text.slice(0, range.start).endsWith('\r\n') ? '\r\n' : '\n'
  const edits: Edit[] = []
  const missing: string[] = []
  for (const [key, value] of Object.entries(fields)) {
    const node = entry.get(key, true)
    if (!node?.range) {
      missing.push(`${key}: ${inline(value)}`)
      continue
    }
    if (key === 'comments' && Array.isArray(value)) {
      const insertion = appendComment(source, node, value.at(-1), newline)
      if (insertion) {
        edits.push(insertion)
        continue
      }
    }
    const [start, end] = node.range
    const space = start === end && source[start - 1] === ':' ? ' ' : ''
    const old = source.slice(start, end)
    const replacement = space + inline(value) + (old.endsWith('\n') ? newline : '')
    if (old !== replacement) edits.push({ start, end, text: replacement })
  }
  if (missing.length) {
    const last = entry.items.at(-1)
    const end = last?.value?.range?.[1] ?? last?.key.range?.[1] ?? entry.range[0] + 1
    if (entry.flow) {
      edits.push({ start: end, end, text: (last ? ', ' : '') + missing.join(', ') })
    } else {
      const pad = indentAt(source, entry.range[0])
      edits.push(blockInsertion(source, end, missing.map(line => pad + line).join(newline), newline))
    }
  }
  let yaml = source
  // Reverse first so that when an empty value shares an offset with an insertion at
  // the end of the row, the insertion is applied before filling the empty value.
  for (const edit of edits.reverse().sort((a, b) => b.start - a.start)) {
    yaml = yaml.slice(0, edit.start) + edit.text + yaml.slice(edit.end)
  }
  const updated = parseDocument(yaml)
  if (updated.errors.length) throw updated.errors[0]
  return text.slice(0, range.start) + yaml + text.slice(range.end)
}
