import { describe, expect, it } from 'vitest'
import { renderCourseMarkdown, validateCourseMarkdown } from '../../../src/lib/courses/policy/course-markdown'
import markdownCases from '../../fixtures/course-markdown-cases.json'

describe('course Markdown policy (T003)', () => {
  it('renders allowed formatting and rejects links and images', () => {
    const html = renderCourseMarkdown('**bold** [link](https://example.test) ![image](https://example.test/a.png)', 'description')
    expect(html).toContain('<strong>bold</strong>')
    expect(html).not.toMatch(/<a\b|<img\b|https:\/\/example\.test/i)
  })
  it('supports description blocks but keeps titles inline-only', () => {
    expect(renderCourseMarkdown('- first\n- second', 'description')).toMatch(/<ul\b/)
    expect(renderCourseMarkdown('# title\n\n**bold**', 'title')).not.toMatch(/<h[1-6]\b|<ul\b|<ol\b|<p\b/)
  })
  it('does not execute raw HTML or script payloads', () => {
    expect(renderCourseMarkdown('<script>alert(1)</script><img src=x onerror=alert(2)>', 'description')).not.toMatch(/<script\b|<img\b|onerror=/i)
  })

  it('accepts legitimate programming text (review dfa7daa)', () => {
    for (const text of [
      'arr[i][j] = matrix[row][col]',
      'Use `List<int>` and `handlers[name](event)` here',
      'handlers[name](event) fires on click',
      'Run it at http://localhost:3000 locally',
      'The "<div>" element wraps content',
      '```ts\nconst el = "<div>" // [x](https://example.com)\n```',
      'Inline `![alt](https://example.com/x.png)` is code',
    ]) expect(validateCourseMarkdown(text), text).toBeNull()
  })
  it('matches the shared client/SQL case table (review 88f493a)', () => {
    for (const c of markdownCases) {
      expect(validateCourseMarkdown(c.text), c.text).toBe(c.error)
    }
  })
  it('still rejects real links, images and raw HTML outside code', () => {
    expect(validateCourseMarkdown('[click](https://example.com)')).toBe('markdown_links_not_allowed')
    expect(validateCourseMarkdown('![alt](https://example.com/x.png)')).toBe('markdown_images_not_allowed')
    expect(validateCourseMarkdown('<b>bold</b>')).toBe('markdown_html_not_allowed')
    expect(validateCourseMarkdown('`<b>x</b>` then <b>bold</b>')).toBe('markdown_html_not_allowed')
  })
})
