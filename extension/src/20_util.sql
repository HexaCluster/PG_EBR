-- Internal helpers. Names starting with an underscore are not part of the interface.

-- Raise with the closest SQLSTATE and the Oracle code in DETAIL (D-013).
CREATE FUNCTION ebr._raise(p_state text, p_message text, p_oracle text DEFAULT NULL, p_hint text DEFAULT NULL)
RETURNS void LANGUAGE plpgsql AS $$
BEGIN
    RAISE EXCEPTION USING ERRCODE = p_state, MESSAGE = p_message,
        DETAIL = CASE WHEN p_oracle IS NULL THEN '' ELSE 'Oracle equivalent: ' || p_oracle END,
        HINT = coalesce(p_hint, '');
END $$;

-- Normalize and validate an edition name (lower case, unquoted identifier rules, 30 characters).
CREATE FUNCTION ebr._norm_edition(p_name text) RETURNS text
LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE n text := lower(btrim(p_name));
BEGIN
    IF p_name IS NULL THEN
        PERFORM ebr._raise('22004', 'edition name must not be null');
    END IF;
    IF n LIKE 'ora$%' AND n <> 'ora$base' THEN
        PERFORM ebr._raise('42602', format('edition name "%s" is reserved (ora$ prefix)', p_name), 'ORA-38804');
    END IF;
    IF n !~ '^[a-z_][a-z0-9_$]*$' THEN
        PERFORM ebr._raise('42602', format('invalid edition name "%s"', p_name), 'ORA-00931',
            'Use letters, digits, underscore and dollar sign, starting with a letter or underscore.');
    END IF;
    IF length(n) > 30 THEN
        PERFORM ebr._raise('42602', format('edition name "%s" is longer than 30 characters', p_name), 'ORA-00972');
    END IF;
    RETURN n;
END $$;

-- Resolve an existing edition name.
CREATE FUNCTION ebr._edition(p_name text) RETURNS text
LANGUAGE plpgsql STABLE AS $$
DECLARE n text := ebr._norm_edition(p_name);
BEGIN
    IF NOT EXISTS (SELECT 1 FROM ebr.edition WHERE edition_name = n) THEN
        PERFORM ebr._raise('42704', format('edition "%s" does not exist', p_name), 'ORA-38802');
    END IF;
    RETURN n;
END $$;

-- The edition and its ancestors, nearest first.
CREATE FUNCTION ebr._chain(p_edition text) RETURNS text[]
LANGUAGE sql STABLE AS $$
    WITH RECURSIVE c(edition_name, parent_name, depth) AS (
        SELECT edition_name, parent_name, 0 FROM ebr.edition WHERE edition_name = p_edition
        UNION ALL
        SELECT e.edition_name, e.parent_name, c.depth + 1
        FROM ebr.edition e JOIN c ON e.edition_name = c.parent_name
    )
    SELECT array_agg(edition_name ORDER BY depth) FROM c
$$;

-- The edition and its descendants, nearest first.
CREATE FUNCTION ebr._descendants(p_edition text) RETURNS text[]
LANGUAGE sql STABLE AS $$
    WITH RECURSIVE c(edition_name, depth) AS (
        SELECT edition_name, 0 FROM ebr.edition WHERE edition_name = p_edition
        UNION ALL
        SELECT e.edition_name, c.depth + 1
        FROM ebr.edition e JOIN c ON e.parent_name = c.edition_name
    )
    SELECT array_agg(edition_name ORDER BY depth) FROM c
$$;

-- The current leaf (the edition without a child).
CREATE FUNCTION ebr._leaf() RETURNS text
LANGUAGE sql STABLE AS $$
    SELECT e.edition_name FROM ebr.edition e
    WHERE NOT EXISTS (SELECT 1 FROM ebr.edition c WHERE c.parent_name = e.edition_name)
$$;

-- An edition is an effective root when it has no usable ancestor (the root, or the child of a
-- retired root).
CREATE FUNCTION ebr._is_effective_root(p_edition text) RETURNS boolean
LANGUAGE sql STABLE AS $$
    SELECT NOT EXISTS (
        SELECT 1 FROM unnest(ebr._chain(p_edition)) WITH ORDINALITY a(ed, i)
        JOIN ebr.edition e ON e.edition_name = a.ed
        WHERE a.i > 1 AND e.usable)
$$;

-- Logical schema and edition of a layer schema (NULL when the schema is not managed).
CREATE FUNCTION ebr._layer_info(p_schema name, OUT schema_name name, OUT edition_name text)
LANGUAGE sql STABLE AS $$
    SELECT l.schema_name, l.edition_name FROM ebr.layer l WHERE l.layer_schema = p_schema
$$;

-- Layer schema of (schema, edition).
CREATE FUNCTION ebr._layer_of(p_schema name, p_edition text) RETURNS name
LANGUAGE sql STABLE AS $$
    SELECT layer_schema FROM ebr.layer WHERE schema_name = p_schema AND edition_name = p_edition
$$;

-- True for the root edition's layer of a schema, i.e. the base schema itself.
CREATE FUNCTION ebr._is_managed_schema(p_schema name) RETURNS boolean
LANGUAGE sql STABLE AS $$
    SELECT EXISTS (SELECT 1 FROM ebr.layer WHERE layer_schema = p_schema)
$$;

-- Split a search_path value into its raw entries (quotes kept).
CREATE FUNCTION ebr._path_entries(p_path text) RETURNS text[]
LANGUAGE sql IMMUTABLE AS $$
    SELECT coalesce(array_agg(btrim(m[1]) ORDER BY ord), '{}')
    FROM regexp_matches(coalesce(p_path, ''), '((?:"[^"]*"|[^,"])+)', 'g') WITH ORDINALITY AS r(m, ord)
    WHERE btrim(m[1]) <> ''
$$;

-- The identifier an entry names (quotes removed, unquoted part folded to lower case).
CREATE FUNCTION ebr._path_ident(p_entry text) RETURNS text
LANGUAGE sql IMMUTABLE AS $$
    SELECT CASE WHEN p_entry ~ '^".*"$' THEN replace(substr(p_entry, 2, length(p_entry) - 2), '""', '"')
                ELSE lower(p_entry) END
$$;

-- The layer schemas of an edition's chain for every enabled schema, home schema first.
CREATE FUNCTION ebr._chain_layers(p_edition text, p_home name DEFAULT NULL) RETURNS name[]
LANGUAGE sql STABLE AS $$
    SELECT coalesce(array_agg(l.layer_schema ORDER BY (s.schema_name = p_home) DESC, s.position, c.i), '{}')
    FROM ebr.enabled_schema s
    CROSS JOIN unnest(ebr._chain(p_edition)) WITH ORDINALITY c(ed, i)
    JOIN ebr.layer l ON l.schema_name = s.schema_name AND l.edition_name = c.ed
$$;

-- search_path text: the chain's layers, then the entries of p_tail that pg_ebr does not manage.
CREATE FUNCTION ebr._build_path(p_edition text, p_home name, p_tail text) RETURNS text
LANGUAGE sql STABLE AS $$
    SELECT array_to_string(
        ARRAY(SELECT quote_ident(x) FROM unnest(ebr._chain_layers(p_edition, p_home)) x)
        || ARRAY(SELECT t FROM unnest(ebr._path_entries(p_tail)) WITH ORDINALITY u(t, i)
                 WHERE NOT ebr._is_managed_schema(ebr._path_ident(t)::name) ORDER BY i),
        ', ')
$$;

CREATE FUNCTION ebr._path_tail() RETURNS text
LANGUAGE sql STABLE AS $$
    SELECT coalesce((SELECT value FROM ebr.setting WHERE name = 'path_tail'), '"$user", public')
$$;

-- Run internal DDL without the event triggers reacting to it.
CREATE FUNCTION ebr._internal(p_on boolean) RETURNS void
LANGUAGE sql AS $$
    SELECT set_config('ebr.internal', CASE WHEN p_on THEN 'on' ELSE 'off' END, true)
$$;

CREATE FUNCTION ebr._in_internal() RETURNS boolean
LANGUAGE sql STABLE AS $$
    SELECT coalesce(current_setting('ebr.internal', true), '') = 'on'
$$;
