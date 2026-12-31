/**
 * Single Markdown policy for course and lesson text (spec 008, T003/T009).
 *
 * Policy (review of dfa7daa): formatting, lists, headings and code are
 * allowed. Real Markdown links, images, autolinks, reference definitions,
 * javascript: URLs and raw HTML outside code are rejected. Programming
 * text must pass: inline code spans and fenced code blocks are ignored
 * when scanning, plain brackets (arr[i][j], handlers[name](event)) are
 * not links, a quoted tag mention ("<div>") is text, and a bare URL in
 * prose (http://localhost:3000) is plain text — the renderer never
 * linkifies it. A link is [text](target) only when the target looks
 * like a URL/path (scheme, www., /, #, or contains . or /), or a
 * reference link whose definition exists in the text.
 */

export type CourseMarkdownErrorCode =
  | 'markdown_links_not_allowed'
  | 'markdown_images_not_allowed'
  | 'markdown_html_not_allowed'

const FENCED_CODE = /^([`~]{3,})[^\n]*\n[\s\S]*?^\1[ \t]*$/gm
const INLINE_CODE = /(`+)(?:(?!\1)[\s\S])*?\1/g
const QUOTED = /"[^"\n]*"|'[^'\n]*'/g
const REFERENCE_DEFINITION = /^[ \t]{0,3}\[([^\]]+)\]:[ \t]*(\S+)/gm
const IMAGE = /!\[([^\]]*)\]\s*(?:\(([^)]*)\)|\[([^\]]*)\])?/g
const LINK = /\[([^\]]+)\]\s*(?:\(([^)]*)\)|\[([^\]]+)\])/g
const AUTOLINK = /<(?:https?|ftp|mailto):[^>\s]+>/i
const JAVASCRIPT_URL = /javascript\s*:/i
const HTML_TAG = /<!--|<\/?[a-zA-Z][a-zA-Z0-9-]*(\s[^>]*)?\/?>/

function stripCode(text: string): string {
  return text.replace(FENCED_CODE, ' ').replace(INLINE_CODE, ' ')
}

function looksLikeUrlTarget(target: string): boolean {
  const t = target.trim().replace(/^<|>$/g, '').split(/\s+/)[0] ?? ''
  if (!t) return false
  return (
    /^[a-zA-Z][a-zA-Z0-9+.-]*:/.test(t) ||
    t.startsWith('www.') ||
    t.startsWith('/') ||
    t.startsWith('#') ||
    t.includes('/') ||
    /\.[a-zA-Z]+($|[/?#])/.test(t)
  )
}

export function validateCourseMarkdown(text: string | null): CourseMarkdownErrorCode | null {
  if (!text) return null
  const scanned = stripCode(text)

  const definitions = new Set<string>()
  for (const m of scanned.matchAll(REFERENCE_DEFINITION)) {
    if (looksLikeUrlTarget(m[2])) definitions.add(m[1].trim().toLowerCase())
  }
  if (definitions.size > 0) return 'markdown_links_not_allowed'

  for (const m of scanned.matchAll(IMAGE)) {
    const target = m[2]
    const ref = m[3]
    if (target !== undefined) return 'markdown_images_not_allowed'
    if (ref !== undefined) return 'markdown_images_not_allowed'
    if (target === undefined && ref === undefined) return 'markdown_images_not_allowed'
  }

  for (const m of scanned.matchAll(LINK)) {
    // Code call/index syntax: handlers[name](event.target), arr[i](x / 2).
    // A bracket glued to an identifier or another bracket is code, not a link.
    const before = m.index > 0 ? scanned[m.index - 1] : ''
    const target = m[2]
    // Glued bracket is code only when target is not a real URL:
    // Click[here](https://evil.com) and Click[here](//evil.com)
    // (protocol-relative) are links, handlers[name](e.x) is code.
    if (/[\w$\])]/.test(before)) {
      const t = (target ?? '').trim().replace(/^<|>$/g, '').split(/\s+/)[0] ?? ''
      const realUrl =
        /^[a-zA-Z][a-zA-Z0-9+.-]*:/.test(t) ||
        t.toLowerCase().startsWith('www.') ||
        t.startsWith('//')
      if (!realUrl) continue
    }
    const ref = m[3]
    if (target !== undefined && looksLikeUrlTarget(target)) return 'markdown_links_not_allowed'
    if (ref !== undefined && definitions.has(ref.trim().toLowerCase())) {
      return 'markdown_links_not_allowed'
    }
  }

  if (AUTOLINK.test(scanned) || JAVASCRIPT_URL.test(scanned)) {
    return 'markdown_links_not_allowed'
  }

  if (HTML_TAG.test(scanned.replace(QUOTED, ' '))) return 'markdown_html_not_allowed'

  return null
}

function escapeHtml(text: string): string {
  return text
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;')
}

function renderInline(text: string): string {
  const codeSpans: string[] = []
  let out = text.replace(INLINE_CODE, (m) => {
    const inner = m.replace(/^`+|`+$/g, '')
    codeSpans.push(`<code>${escapeHtml(inner)}</code>`)
    return `\u0000${codeSpans.length - 1}\u0000`
  })
  out = out
    .replace(/!\[[^\]]*\]\s*(?:\([^)]*\)|\[[^\]]*\])?/g, '')
    .replace(/\[([^\]]+)\]\s*(?:\([^)]*\)|\[[^\]]+\])/g, '$1')
    .replace(/<(?:https?|ftp|mailto):[^>\s]+>/gi, '')
    .replace(/<!--[\s\S]*?-->|<\/?[a-zA-Z][a-zA-Z0-9-]*(\s[^>]*)?\/?>/g, '')
  out = escapeHtml(out)
  out = out
    .replace(/\*\*([^*]+)\*\*/g, '<strong>$1</strong>')
    .replace(/__([^_]+)__/g, '<strong>$1</strong>')
    .replace(/(^|[^*])\*([^*\n]+)\*/g, '$1<em>$2</em>')
    .replace(/(^|[^_])_([^_\n]+)_/g, '$1<em>$2</em>')
  return out.replace(/\u0000(\d+)\u0000/g, (_m, i) => codeSpans[Number(i)] ?? '')
}

export function renderCourseMarkdown(input: string, field: 'title' | 'description'): string {
  if (field === 'title') {
    return renderInline(input.replace(/\s*\n\s*/g, ' ').replace(/^#{1,6}\s+/, ''))
  }
  const blocks: string[] = []
  const lines = input.split('\n')
  let i = 0
  while (i < lines.length) {
    const line = lines[i]
    if (/^\s*$/.test(line)) { i += 1; continue }
    const fence = line.match(/^([`~]{3,})/)
    if (fence) {
      const body: string[] = []
      i += 1
      while (i < lines.length && !lines[i].startsWith(fence[1])) { body.push(lines[i]); i += 1 }
      i += 1
      blocks.push(`<pre><code>${escapeHtml(body.join('\n'))}</code></pre>`)
      continue
    }
    const heading = line.match(/^(#{1,6})\s+(.*)$/)
    if (heading) {
      const level = Math.min(heading[1].length + 1, 6)
      blocks.push(`<h${level}>${renderInline(heading[2])}</h${level}>`)
      i += 1
      continue
    }
    if (/^\s*[-*+]\s+/.test(line)) {
      const items: string[] = []
      while (i < lines.length && /^\s*[-*+]\s+/.test(lines[i])) {
        items.push(`<li>${renderInline(lines[i].replace(/^\s*[-*+]\s+/, ''))}</li>`)
        i += 1
      }
      blocks.push(`<ul>${items.join('')}</ul>`)
      continue
    }
    if (/^\s*\d+[.)]\s+/.test(line)) {
      const items: string[] = []
      while (i < lines.length && /^\s*\d+[.)]\s+/.test(lines[i])) {
        items.push(`<li>${renderInline(lines[i].replace(/^\s*\d+[.)]\s+/, ''))}</li>`)
        i += 1
      }
      blocks.push(`<ol>${items.join('')}</ol>`)
      continue
    }
    const para: string[] = []
    while (
      i < lines.length &&
      !/^\s*$/.test(lines[i]) &&
      !/^(#{1,6})\s+/.test(lines[i]) &&
      !/^\s*[-*+]\s+/.test(lines[i]) &&
      !/^\s*\d+[.)]\s+/.test(lines[i]) &&
      !/^([`~]{3,})/.test(lines[i])
    ) { para.push(lines[i]); i += 1 }
    blocks.push(`<p>${renderInline(para.join(' '))}</p>`)
  }
  return blocks.join('')
}
