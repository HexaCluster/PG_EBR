-- Tools: lint (risks R-01, R-02) and uninstall preparation (NFR-02).

-- Code that silently bypasses editions:
--   * a late-bound body that names an editioned object with its schema (hr.f): the schema always
--     means the root edition's layer (limitation L-01);
--   * a function with its own search_path, which ignores the session edition (R-02).
-- Crossedition trigger functions, which pg_ebr pins on purpose (R-27), are not reported.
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
      AND NOT EXISTS (SELECT 1 FROM ebr.trigger_version tv JOIN pg_trigger tg ON tg.oid = tv.trigger_oid
                      WHERE tv.kind <> 'regular' AND tg.tgfoid = c.oid)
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

-- ---------------------------------------------------------------------------------------------
-- Helpers for the hooks in pg_ebr.c (ebr.hooks, D-024).
-- They are plain SQL so that the behaviour is defined (and testable) here, not in C.
-- ---------------------------------------------------------------------------------------------

-- Oracle R-12: ALTER / COMMENT / GRANT / OWNER TO on an inherited object first gives the current
-- edition its own copy. Returns true when a copy was made.
CREATE FUNCTION ebr._actualize_if_inherited(p_classid oid, p_objid oid) RETURNS boolean
LANGUAGE plpgsql AS $$
DECLARE
    li record;
    v_cur text := ebr.current_edition();
    v_target name;
BEGIN
    IF NOT ebr._is_editioned(p_classid, p_objid) OR ebr._is_marker(p_classid, p_objid) THEN
        RETURN false;
    END IF;
    SELECT * INTO li FROM ebr._layer_info(ebr._obj_namespace(p_classid, p_objid));
    v_target := ebr._layer_of(li.schema_name, v_cur);
    IF ebr._obj_namespace(p_classid, p_objid) = v_target
       OR NOT li.edition_name = ANY ((ebr._chain(v_cur))[2:]) THEN
        RETURN false;
    END IF;
    EXECUTE ebr._definition_sql(p_classid, p_objid, v_target, li.edition_name);
    RETURN true;
END $$;

-- A schema-qualified GRANT / REVOKE names one particular version; refuse it when that version
-- belongs to another edition than the session's (the change would leak into that edition).
CREATE FUNCTION ebr._guard_qualified_change(p_classid oid, p_objid oid) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE
    li record;
    v_cur text := ebr.current_edition();
BEGIN
    IF NOT ebr._is_editioned(p_classid, p_objid) THEN RETURN; END IF;
    SELECT * INTO li FROM ebr._layer_info(ebr._obj_namespace(p_classid, p_objid));
    IF li.edition_name IS DISTINCT FROM v_cur THEN
        PERFORM ebr._raise('55000', format('cannot change privileges of %s from edition %s: it belongs to edition %s',
                           pg_describe_object(p_classid, p_objid, 0), v_cur, li.edition_name), NULL,
            'Name it without the schema to change the version of the current edition (it is actualized first).');
    END IF;
END $$;

-- The trigger version the current edition sees for (table, logical name): its physical name, or
-- NULL when the name is not an editioned trigger visible here.
CREATE FUNCTION ebr._visible_trigger(p_table regclass, p_trigger name) RETURNS ebr.trigger_version
LANGUAGE sql STABLE AS $$
    SELECT t.* FROM ebr.trigger_version t
    JOIN unnest(ebr._chain(ebr.current_edition())) WITH ORDINALITY c(ed, i) ON c.ed = t.edition_name
    WHERE t.table_oid = p_table AND t.trigger_name = p_trigger
      AND (t.kind = 'regular' OR t.edition_name = ebr.current_edition())
    ORDER BY c.i LIMIT 1
$$;

CREATE FUNCTION ebr._is_registered_trigger(p_table regclass, p_trigger name) RETURNS boolean
LANGUAGE sql STABLE AS $$
    SELECT EXISTS (SELECT 1 FROM ebr.trigger_version WHERE table_oid = p_table AND trigger_name = p_trigger)
$$;

-- For ALTER TABLE ... ENABLE / DISABLE TRIGGER name: the physical trigger of the current edition,
-- actualizing an inherited regular version first (Oracle R-12, E06 6.5).
CREATE FUNCTION ebr._trigger_for_alter(p_table regclass, p_trigger name) RETURNS name
LANGUAGE plpgsql AS $$
DECLARE
    v ebr.trigger_version := ebr._visible_trigger(p_table, p_trigger);
    v_cur text := ebr.current_edition();
BEGIN
    IF v.version_id IS NULL OR v.nonexistent THEN RETURN NULL; END IF;
    IF v.edition_name <> v_cur THEN
        PERFORM ebr._rebind_trigger(v.version_id, v_cur, v.edition_name);
        v := ebr._visible_trigger(p_table, p_trigger);
    END IF;
    RETURN v.physical_name;
END $$;

-- For the post_parse_analyze hook: the version of an editioned object that the current
-- edition sees, for a reference that resolved to the root version in a base schema (a
-- schema-qualified name, Oracle R-10). Returns the same oid when nothing else applies, and NULL
-- when the object does not exist in the current edition (dropped there).
CREATE FUNCTION ebr._visible_version_oid(p_classid oid, p_objid oid) RETURNS oid
LANGUAGE plpgsql STABLE AS $$
DECLARE
    li record;
    id record;
    vis record;
BEGIN
    IF NOT ebr._is_editioned(p_classid, p_objid) THEN RETURN p_objid; END IF;
    SELECT * INTO li FROM ebr._layer_info(ebr._obj_namespace(p_classid, p_objid));
    IF li.schema_name IS NULL OR ebr._obj_namespace(p_classid, p_objid) <> li.schema_name THEN
        RETURN p_objid;                       -- an explicit layer name is left alone
    END IF;
    SELECT * INTO id FROM ebr._identity(p_classid, p_objid);
    SELECT * INTO vis FROM ebr._visible_version(li.schema_name, id.obj_class, id.obj_name, id.argtypes,
                                                ebr._chain(ebr.current_edition()));
    RETURN vis.objid;
END $$;

-- Base schemas of editions-enabled schemas (where root versions live), for the hook's pre-check.
CREATE FUNCTION ebr._base_schema_oids() RETURNS oid[]
LANGUAGE sql STABLE AS $$
    SELECT coalesce(array_agg(n.oid), '{}') FROM ebr.enabled_schema s JOIN pg_namespace n ON n.nspname = s.schema_name
$$;
