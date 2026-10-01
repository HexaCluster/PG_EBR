-- Dependent actualization (M6, D-009). PostgreSQL binds views and SQL-standard function bodies
-- (BEGIN ATOMIC) to object OIDs when they are created, so when an object Y is covered by a new
-- version X in edition E, the early-bound dependents of Y must be re-created to bind to X:
--   * a dependent visible in E but actual in an ancestor is actualized into E;
--   * a dependent actual in E or a descendant of E is re-created in place (same OID).
-- Definitions are rendered under the search_path of Y's edition, where Y prints unqualified and
-- every other reference that must keep its binding prints qualified, then executed under the
-- search_path of the edition that will own the result.

-- Early-bound editioned dependents of an object: views (through their rewrite rule) and
-- functions with a SQL-standard body.
CREATE FUNCTION ebr._early_bound_dependents(p_classid oid, p_objid oid)
RETURNS TABLE (classid oid, objid oid)
LANGUAGE sql STABLE AS $$
    SELECT DISTINCT x.classid, x.objid FROM (
        SELECT 'pg_class'::regclass::oid AS classid, rw.ev_class AS objid
        FROM pg_depend d JOIN pg_rewrite rw ON d.classid = 'pg_rewrite'::regclass AND rw.oid = d.objid
        JOIN pg_class c ON c.oid = rw.ev_class AND c.relkind = 'v'
        WHERE d.refclassid = p_classid AND d.refobjid = p_objid AND d.deptype = 'n'
          AND NOT (p_classid = 'pg_class'::regclass AND rw.ev_class = p_objid)
        UNION ALL
        SELECT 'pg_proc'::regclass, p.oid
        FROM pg_depend d JOIN pg_proc p ON d.classid = 'pg_proc'::regclass AND p.oid = d.objid
        WHERE d.refclassid = p_classid AND d.refobjid = p_objid AND d.deptype = 'n' AND p.prosqlbody IS NOT NULL
    ) x
    WHERE ebr._is_editioned(x.classid, x.objid) AND NOT ebr._is_marker(x.classid, x.objid)
$$;

-- Run pg_ebr's own DDL under an edition's search_path, without event trigger processing.
CREATE FUNCTION ebr._exec_in_edition(p_sql text, p_edition text, p_home name) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE
    v_prev_path text;
    v_prev_int text := current_setting('ebr.internal', true);
BEGIN
    v_prev_path := ebr._push_path(p_edition, p_home);
    PERFORM ebr._internal(true);
    EXECUTE p_sql;
    PERFORM set_config('ebr.internal', coalesce(v_prev_int, 'off'), true);
    PERFORM ebr._pop_path(v_prev_path);
END $$;

CREATE OR REPLACE FUNCTION ebr._rebind_dependents(p_classid oid, p_old oid, p_new oid) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE
    v_new_ed text;
    v_old_ed text;
    v_chain text[];
    v_below text[];
    d record;
    dl record;
    di record;
    vis record;
    v_target name;
    v_newoid oid;
    v_msg text;
BEGIN
    v_new_ed := (ebr._layer_info(ebr._obj_namespace(p_classid, p_new))).edition_name;
    v_old_ed := (ebr._layer_info(ebr._obj_namespace(p_classid, p_old))).edition_name;
    v_chain := ebr._chain(v_new_ed);
    v_below := ebr._descendants(v_new_ed);
    FOR d IN SELECT * FROM ebr._early_bound_dependents(p_classid, p_old) LOOP
        SELECT * INTO dl FROM ebr._layer_info(ebr._obj_namespace(d.classid, d.objid));
        SELECT * INTO di FROM ebr._identity(d.classid, d.objid);
        IF dl.edition_name = ANY (v_below) THEN
            -- actual in the new version's edition or below: re-create in place
            BEGIN
                PERFORM ebr._exec_in_edition(
                    ebr._definition_sql(d.classid, d.objid, ebr._obj_namespace(d.classid, d.objid), v_old_ed, true),
                    dl.edition_name, dl.schema_name);
            EXCEPTION WHEN OTHERS THEN
                GET STACKED DIAGNOSTICS v_msg = MESSAGE_TEXT;
                RAISE NOTICE 'pg_ebr: % in edition % keeps its previous binding: %',
                    pg_describe_object(d.classid, d.objid, 0), dl.edition_name, v_msg;
            END;
        ELSIF dl.edition_name = ANY (v_chain) THEN
            -- actual in an ancestor: actualize into the new version's edition if visible there
            SELECT * INTO vis FROM ebr._visible_version(dl.schema_name, di.obj_class, di.obj_name, di.argtypes, v_chain);
            IF vis.objid IS DISTINCT FROM d.objid THEN CONTINUE; END IF;
            v_target := ebr._layer_of(dl.schema_name, v_new_ed);
            BEGIN
                PERFORM ebr._exec_in_edition(ebr._definition_sql(d.classid, d.objid, v_target, v_old_ed),
                                             v_new_ed, dl.schema_name);
            EXCEPTION WHEN OTHERS THEN
                -- Oracle keeps the dependent INVALID in the edition until it is redefined (E12 step 04)
                GET STACKED DIAGNOSTICS v_msg = MESSAGE_TEXT;
                PERFORM ebr._add_marker(dl.schema_name, v_new_ed, d.classid, d.objid, 'invalid', v_msg);
                RAISE NOTICE 'pg_ebr: % is invalid in edition % until it is redefined there: %',
                    pg_describe_object(d.classid, d.objid, 0), v_new_ed, v_msg;
                CONTINUE;
            END;
            v_newoid := ebr._find_in_layer(v_target, di.obj_class, di.obj_name, di.argtypes);
            PERFORM ebr._on_new_version(d.classid, v_newoid);   -- grants, then its own dependents
        END IF;
    END LOOP;
    -- Regular trigger versions that execute the old function (a PostgreSQL trigger's body is its
    -- function, so a new function version is a new trigger version, as in Oracle E06 6.2).
    IF p_classid = 'pg_proc'::regclass THEN
        FOR d IN SELECT tv.version_id, tv.edition_name, tv.table_oid, tv.trigger_name
                 FROM ebr.trigger_version tv JOIN pg_trigger tg ON tg.oid = tv.trigger_oid
                 WHERE tg.tgfoid = p_old AND tv.kind = 'regular' AND NOT tv.nonexistent LOOP
            IF d.edition_name = ANY (v_below) THEN
                PERFORM ebr._rebind_trigger(d.version_id, d.edition_name, v_old_ed);
            ELSIF d.edition_name = ANY (v_chain) AND d.version_id = (
                    SELECT t.version_id FROM ebr.trigger_version t
                    JOIN unnest(v_chain) WITH ORDINALITY c(ed, i) ON c.ed = t.edition_name
                    WHERE t.table_oid = d.table_oid AND t.trigger_name = d.trigger_name AND t.kind = 'regular'
                    ORDER BY c.i LIMIT 1) THEN
                PERFORM ebr._rebind_trigger(d.version_id, v_new_ed, v_old_ed);
            END IF;
        END LOOP;
    END IF;
END $$;
