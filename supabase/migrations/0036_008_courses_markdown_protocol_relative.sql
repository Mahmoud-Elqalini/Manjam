-- 008 Courses review fixes round 3. Applied migrations unchanged;
-- redefined from the latest (0035) definition.
-- Markdown: a protocol-relative target (//evil.com) is a real URL, so a
-- glued bracket before it is a link, not code: Click[here](//evil.com)
-- is rejected like Click[here](https://evil.com), while
-- handlers[name](e.x) and arr[i](x / 2) still pass. Shared fixture
-- cases added (tests/fixtures/course-markdown-cases.json).

CREATE OR REPLACE FUNCTION private.course_markdown_error(p_text text)
RETURNS text LANGUAGE plpgsql IMMUTABLE
SET search_path = pg_temp
AS $fn$
DECLARE
  v text;
  m text[];
  v_target text;
  v_defs text[] := '{}';
BEGIN
  IF p_text IS NULL OR btrim(p_text) = '' THEN RETURN NULL; END IF;
  -- Fences span lines: [\s\S] not .*? under (?m).
  v := regexp_replace(p_text, '(?m)^```[^\n]*\n[\s\S]*?^```[ \t]*$', ' ', 'g');
  v := regexp_replace(v, '(?m)^~~~[^\n]*\n[\s\S]*?^~~~[ \t]*$', ' ', 'g');
  v := regexp_replace(v, '`[^`]*`', ' ', 'g');
  -- Reference definitions with URL-like targets.
  FOR m IN SELECT regexp_matches(v, '(?m)^[ \t]{0,3}\[([^\]]+)\]:[ \t]*(\S+)', 'g') LOOP
    IF private.course_markdown_url_like(m[2]) THEN
      v_defs := array_append(v_defs, lower(btrim(m[1])));
    END IF;
  END LOOP;
  IF array_length(v_defs, 1) IS NOT NULL THEN RETURN 'markdown_links_not_allowed'; END IF;
  -- Images: any ![..](..), ![..][..] or bare ![..].
  IF v ~ '!\[[^\]]*\]' THEN RETURN 'markdown_images_not_allowed'; END IF;
  -- Links: [text](target) / [text][ref]. A bracket glued to an
  -- identifier/bracket is code only when the target is not a real URL
  -- (handlers[name](event.target) passes; Click[here](https://evil.com),
  -- Click[here](//evil.com) and see[this](www.x.com) are links).
  FOR m IN SELECT regexp_matches(v, '(^|.)\[([^\]]+)\]\s*(?:\(([^)]*)\)|\[([^\]]+)\])', 'g') LOOP
    IF m[1] ~ '[A-Za-z0-9_$\])]' AND m[3] IS NOT NULL THEN
      v_target := split_part(btrim(regexp_replace(m[3], '^<|>$', '', 'g')), ' ', 1);
      IF NOT (v_target ~ '^[a-zA-Z][a-zA-Z0-9+.-]*:' OR lower(v_target) LIKE 'www.%'
              OR v_target LIKE '//%') THEN
        CONTINUE;
      END IF;
    END IF;
    IF m[3] IS NOT NULL AND private.course_markdown_url_like(m[3]) THEN
      RETURN 'markdown_links_not_allowed';
    END IF;
    IF m[4] IS NOT NULL AND lower(btrim(m[4])) = ANY (v_defs) THEN
      RETURN 'markdown_links_not_allowed';
    END IF;
  END LOOP;
  IF v ~* '<(https?|ftp|mailto):[^>\s]+>' OR v ~* 'javascript\s*:' THEN
    RETURN 'markdown_links_not_allowed';
  END IF;
  v := regexp_replace(v, '"[^"\n]*"|''[^''\n]*''', ' ', 'g');
  IF v ~ '<!--|</?[a-zA-Z][a-zA-Z0-9-]*(\s[^>]*)?/?>' THEN
    RETURN 'markdown_html_not_allowed';
  END IF;
  RETURN NULL;
END;
$fn$;

CREATE OR REPLACE FUNCTION private.course_markdown_url_like(p_target text)
RETURNS boolean LANGUAGE plpgsql IMMUTABLE
SET search_path = pg_temp
AS $fn$
DECLARE v text;
BEGIN
  v := split_part(btrim(regexp_replace(COALESCE(p_target, ''), '^<|>$', '', 'g')), ' ', 1);
  v := split_part(v, E'\t', 1);
  IF v = '' THEN RETURN false; END IF;
  RETURN v ~ '^[a-zA-Z][a-zA-Z0-9+.-]*:'
      OR v LIKE 'www.%' OR v LIKE '/%' OR v LIKE '#%'
      OR position('/' in v) > 0
      OR v ~ '\.[a-zA-Z]+($|[/?#])';
END;
$fn$;

REVOKE ALL ON FUNCTION private.course_markdown_error(text) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION private.course_markdown_url_like(text) FROM PUBLIC, anon, authenticated, service_role;
