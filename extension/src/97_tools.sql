-- Tools: lint (risks R-01, R-02) and uninstall preparation (NFR-02).

-- Code that silently bypasses editions:
--   * a late-bound body that names an editioned object with its schema (hr.f): the schema always
--     means the root edition's layer (limitation L-01);
--   * a function with its own search_path, which ignores the session edition (R-02).
-- Crossedition trigger functions pinned by pg_ebr are not reported.
CREATE FUNCTION ebr.lint() RETURNS TABLE (object text, issue text)
LANGUAGE sql STABLE AS $$
    WITH ed AS (
        SELECT DISTINCT owner, object_name FROM ebr.objects_ae
        WHERE object_type NOT IN ('TRIGGER', 'NON-EXISTENT')   -- tables are not editioned: qualifying them is fine
    ),
    code AS (
        SELECT p.oid, p.oid::regprocedure::text AS object, p.prosrc, p.proconfig
        FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace JOIN pg_language l ON l.oid = p.prolang
        WHERE n.nspname NOT IN ('pg_catalog', 'information_schema', 'ebr') AND l.lanname IN ('plpgsql', 'sql')
          AND p.prosqlbody IS NULL
    )
    SELECT DISTINCT c.object, format('names %s.%s with its schema: that always resolves in the root edition layer (L-01)', e.owner, e.object_name)
    FROM code c JOIN ed e ON c.prosrc ~* ('(^|[^a-z0-9_$."])' || e.owner || '\.' || e.object_name || '($|[^a-z0-9_$])')
    UNION
    SELECT c.object, 'has its own search_path setting: it ignores the session edition (R-02)'
    FROM code c
    WHERE EXISTS (SELECT 1 FROM unnest(c.proconfig) x WHERE x LIKE 'search_path=%')
      AND NOT EXISTS (SELECT 1 FROM unnest(c.proconfig) x WHERE x LIKE 'ebr.xt_context=%')
$$;

-- Prepare DROP EXTENSION pg_ebr: keep the default edition's behaviour with plain PostgreSQL.
-- Each logical trigger visible in the default edition becomes a plain trigger under its own name;
-- other trigger versions, crossedition triggers, read-only guards and markers are removed.
-- Layer schemas, their objects and search_path defaults are kept.
CREATE PROCEDURE ebr.prepare_uninstall()
LANGUAGE plpgsql AS $$
DECLARE
    v_default text := ebr.default_edition();
    v_chain text[] := ebr._chain(ebr.default_edition());
    k record;
    v ebr.trigger_version;
    v_def text;
    v_prev_path text;
    m record;
BEGIN
    PERFORM ebr._internal(true);
    FOR k IN SELECT DISTINCT table_oid, trigger_name FROM ebr.trigger_version WHERE kind = 'regular' LOOP
        SELECT t.* INTO v FROM ebr.trigger_version t
        JOIN unnest(v_chain) WITH ORDINALITY c(ed, i) ON c.ed = t.edition_name
        WHERE t.table_oid = k.table_oid AND t.trigger_name = k.trigger_name AND t.kind = 'regular'
        ORDER BY c.i LIMIT 1;
        IF FOUND AND NOT v.nonexistent THEN
            v_prev_path := ebr._push_path(v_default, v.schema_name);
            v_def := ebr._versioned_triggerdef(v.trigger_oid, v.trigger_name, 0);
            v_def := regexp_replace(v_def, ' WHEN \(ebr\.trigger_fires\(0\)\)', '');
            v_def := regexp_replace(v_def, 'ebr\.trigger_fires\(0\) AND ', '');
            EXECUTE v_def;
            PERFORM ebr._pop_path(v_prev_path);
        END IF;
    END LOOP;
    FOR v IN SELECT * FROM ebr.trigger_version WHERE NOT nonexistent LOOP
        IF EXISTS (SELECT 1 FROM pg_trigger WHERE oid = v.trigger_oid) THEN
            EXECUTE format('DROP TRIGGER %I ON %s', v.physical_name, v.table_oid);
        END IF;
        IF v.kind <> 'regular' THEN
            RAISE NOTICE 'pg_ebr: % crossedition trigger % on % removed', v.kind, v.trigger_name, v.table_oid;
        END IF;
    END LOOP;
    FOR m IN SELECT view_oid FROM ebr.editioning_view WHERE read_only LOOP
        PERFORM ebr._set_read_only_trigger(m.view_oid, false);
    END LOOP;
    FOR m IN SELECT * FROM ebr.nonexistent LOOP
        IF ebr._find_in_layer(m.layer_schema, m.object_class, m.object_name, m.argtypes) IS NOT NULL THEN
            EXECUTE format('DROP %s %s', CASE m.object_class WHEN 'rel' THEN 'VIEW' WHEN 'type' THEN 'TYPE' ELSE upper(m.object_kind) END,
                           CASE m.object_class WHEN 'proc' THEN format('%I.%I(%s)', m.layer_schema, m.object_name, m.argtypes)
                                               ELSE format('%I.%I', m.layer_schema, m.object_name) END);
        END IF;
    END LOOP;
    DELETE FROM ebr.trigger_version;
    DELETE FROM ebr.nonexistent;
    UPDATE ebr.editioning_view SET read_only = false;
    PERFORM ebr._internal(false);
    RAISE NOTICE 'pg_ebr: ready for DROP EXTENSION; the application keeps the behaviour of edition %', v_default;
END $$;
REVOKE EXECUTE ON PROCEDURE ebr.prepare_uninstall() FROM PUBLIC;
