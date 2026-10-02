-- Event triggers: give native DDL the EBR behaviour (architecture page, "Event trigger pipeline").
-- Every function returns immediately while pg_ebr runs its own DDL (ebr.internal = on).

-- Snapshot of the objects in all child layers, as ",<class><oid>@<nspoid>," entries. Used at
-- ddl_command_end to tell new objects from replaced ones and to catch ALTER ... SET SCHEMA.
CREATE FUNCTION ebr._layer_snapshot() RETURNS text
LANGUAGE sql STABLE AS $$
    WITH ln AS (
        SELECT n.oid FROM ebr.layer l JOIN pg_namespace n ON n.nspname = l.layer_schema
        WHERE l.layer_schema <> l.schema_name
    )
    SELECT ',' || coalesce(string_agg(k, ','), '') || ','
    FROM (
        SELECT 'p' || p.oid || '@' || p.pronamespace AS k FROM pg_proc p WHERE p.pronamespace IN (SELECT oid FROM ln)
        UNION ALL SELECT 'c' || c.oid || '@' || c.relnamespace FROM pg_class c WHERE c.relnamespace IN (SELECT oid FROM ln)
        UNION ALL SELECT 't' || t.oid || '@' || t.typnamespace FROM pg_type t WHERE t.typnamespace IN (SELECT oid FROM ln)
    ) s
$$;

CREATE FUNCTION ebr._class_letter(p_classid oid) RETURNS text
LANGUAGE sql IMMUTABLE AS $$
    SELECT CASE p_classid WHEN 'pg_proc'::regclass THEN 'p' WHEN 'pg_class'::regclass THEN 'c'
                          WHEN 'pg_type'::regclass THEN 't' ELSE 'x' END
$$;

CREATE FUNCTION ebr._on_ddl_start() RETURNS event_trigger
LANGUAGE plpgsql AS $$
DECLARE
    v_cur text;
    m record;
    v_lifted text := '';
BEGIN
    IF ebr._in_internal() OR to_regclass('ebr.layer') IS NULL THEN RETURN; END IF;
    PERFORM set_config('ebr._snapshot', ebr._layer_snapshot(), true);
    PERFORM set_config('ebr._lifted', '', true);
    IF tg_tag NOT LIKE 'CREATE %' THEN RETURN; END IF;
    -- D-008: lift the current edition's markers whose name appears in the statement; the ones
    -- the statement does not re-create are put back at ddl_command_end.
    v_cur := ebr.current_edition();
    FOR m IN SELECT * FROM ebr.nonexistent WHERE edition_name = v_cur LOOP
        IF current_query() ~* ('(^|[^a-z0-9_$])' || regexp_replace(m.object_name, '([^a-zA-Z0-9_])', '\\\1', 'g') || '($|[^a-z0-9_$])') THEN
            PERFORM ebr._internal(true);
            EXECUTE format('DROP %s %s', CASE m.object_class WHEN 'rel' THEN 'VIEW' WHEN 'type' THEN 'TYPE' ELSE upper(m.object_kind) END,
                           CASE m.object_class WHEN 'proc' THEN format('%I.%I(%s)', m.layer_schema, m.object_name, m.argtypes)
                                               ELSE format('%I.%I', m.layer_schema, m.object_name) END);
            PERFORM ebr._internal(false);
            v_lifted := v_lifted || m.marker_id || ',';
        END IF;
    END LOOP;
    PERFORM set_config('ebr._lifted', v_lifted, true);
END $$;

-- Put back lifted markers that the statement did not replace.
CREATE FUNCTION ebr._restore_lifted() RETURNS void
LANGUAGE plpgsql AS $$
DECLARE
    v_ids text := coalesce(current_setting('ebr._lifted', true), '');
    m record;
BEGIN
    IF v_ids = '' THEN RETURN; END IF;
    PERFORM set_config('ebr._lifted', '', true);
    FOR m IN SELECT * FROM ebr.nonexistent WHERE marker_id::text = ANY (string_to_array(rtrim(v_ids, ','), ',')) LOOP
        IF ebr._find_in_layer(m.layer_schema, m.object_class, m.object_name, m.argtypes) IS NOT NULL THEN
            DELETE FROM ebr.nonexistent WHERE marker_id = m.marker_id;   -- re-created by the user
        ELSE
            PERFORM ebr._create_marker(m.marker_id);
        END IF;
    END LOOP;
END $$;

-- Move a non-editioned object created in a child layer to its base schema (D-007).
CREATE FUNCTION ebr._relocate(p_classid oid, p_objid oid, p_kind text, p_base name) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE v_stmt text;
BEGIN
    v_stmt := CASE p_kind
        WHEN 'table' THEN 'ALTER TABLE ' || p_objid::regclass::text
        WHEN 'sequence' THEN 'ALTER SEQUENCE ' || p_objid::regclass::text
        WHEN 'materialized view' THEN 'ALTER MATERIALIZED VIEW ' || p_objid::regclass::text
        WHEN 'foreign table' THEN 'ALTER FOREIGN TABLE ' || p_objid::regclass::text
        WHEN 'view' THEN 'ALTER VIEW ' || p_objid::regclass::text
        WHEN 'function' THEN 'ALTER FUNCTION ' || p_objid::regprocedure::text
        WHEN 'procedure' THEN 'ALTER PROCEDURE ' || p_objid::regprocedure::text
        WHEN 'aggregate' THEN 'ALTER AGGREGATE ' || p_objid::regprocedure::text
        WHEN 'type' THEN CASE WHEN (SELECT typtype FROM pg_type WHERE oid = p_objid) = 'd'
                              THEN 'ALTER DOMAIN ' ELSE 'ALTER TYPE ' END || p_objid::regtype::text
        END || ' SET SCHEMA ' || quote_ident(p_base);
    PERFORM ebr._internal(true);
    EXECUTE v_stmt;
    PERFORM ebr._internal(false);
END $$;

CREATE FUNCTION ebr._on_ddl_end() RETURNS event_trigger
LANGUAGE plpgsql AS $$
DECLARE
    r record;
    v_cur text;
    v_snap text;
    v_kind text;
    v_nsp name;
    v_nspoid oid;
    li record;
    v_target name;
    v_key text;
    v_in_snap boolean;
    v_moved boolean;
    v_create boolean;
BEGIN
    IF ebr._in_internal() OR to_regclass('ebr.layer') IS NULL THEN RETURN; END IF;
    v_cur := ebr.current_edition();
    v_snap := coalesce(current_setting('ebr._snapshot', true), ',');
    FOR r IN SELECT * FROM pg_event_trigger_ddl_commands() WHERE NOT in_extension AND objid IS NOT NULL AND objid <> 0 LOOP
        IF r.classid = 'pg_trigger'::regclass THEN
            PERFORM ebr._on_trigger_ddl(r.command_tag, r.objid);
            CONTINUE;
        END IF;
        v_kind := ebr._obj_kind(r.classid, r.objid);
        v_nsp := ebr._obj_namespace(r.classid, r.objid);
        -- ORA-38818 applies to non-editioned relations in any schema
        IF v_kind IN ('table', 'materialized view', 'foreign table', 'index') THEN
            PERFORM ebr._check_noneditioned(r.objid);
        ELSIF v_kind = 'view' AND NOT ebr._is_editioned(r.classid, r.objid) THEN
            PERFORM ebr._check_noneditioned(r.objid);          -- R-17: ORA-38818
        ELSIF v_kind IN ('function', 'procedure') AND NOT ebr._is_editioned(r.classid, r.objid) THEN
            PERFORM ebr._check_noneditioned_proc(r.objid);     -- R-17: PLS-00754
        END IF;
        IF v_nsp IS NULL THEN CONTINUE; END IF;
        v_nspoid := (SELECT oid FROM pg_namespace WHERE nspname = v_nsp);
        v_key := ebr._class_letter(r.classid) || r.objid;
        v_in_snap := strpos(v_snap, ',' || v_key || '@') > 0;
        v_moved := v_in_snap AND strpos(v_snap, ',' || v_key || '@' || v_nspoid || ',') = 0;
        v_create := r.command_tag LIKE 'CREATE %';
        SELECT * INTO li FROM ebr._layer_info(v_nsp);
        IF v_moved THEN
            PERFORM ebr._raise('55000', format('cannot move %s out of its edition layer', r.object_identity), NULL,
                'Editioned objects stay in the edition where they were created.');
        END IF;
        IF li.schema_name IS NULL THEN
            IF v_kind = 'view' AND coalesce(current_setting('ebr.editioning_view', true), '') = 'on' THEN
                PERFORM ebr._raise('42P17', format('editioning view %s: schema is not enabled for editions', r.object_identity), 'ORA-42314');
            END IF;
            CONTINUE;
        END IF;
        v_target := ebr._layer_of(li.schema_name, v_cur);
        IF v_kind IN ('view', 'function', 'procedure', 'aggregate', 'type')
           AND ebr._kind_type(v_kind) = ANY (ebr._editionable_types(li.schema_name)) THEN
            -- editioned object: only the current edition's layer may change (D-006)
            IF v_nsp <> v_target THEN
                PERFORM ebr._raise('55000',
                    format('cannot create or change %s %s from edition %s: it belongs to edition %s',
                           v_kind, r.object_identity, v_cur, li.edition_name), NULL,
                    CASE WHEN li.edition_name = ANY (ebr._chain(v_cur))
                         THEN format('Use an unqualified name to create the %s in edition %s, or CALL ebr.actualize(''%s'', ...) first.', v_kind, v_cur, v_kind)
                         ELSE 'Switch to that edition with CALL ebr.set_edition(...).' END);
            END IF;
            IF v_nsp <> li.schema_name AND NOT v_in_snap THEN
                IF NOT v_create THEN
                    PERFORM ebr._raise('55000', format('cannot move %s into edition %s', r.object_identity, v_cur), NULL);
                END IF;
                PERFORM ebr._on_new_version(r.classid, r.objid);
            END IF;
            IF v_kind = 'view' THEN
                PERFORM ebr._on_view_ddl(r.objid, v_create AND NOT (v_nsp <> li.schema_name AND NOT v_in_snap));
            ELSIF v_kind = 'function' AND v_create THEN
                PERFORM ebr._repin_crossedition(r.objid);   -- CREATE OR REPLACE resets SET clauses
            END IF;
        ELSIF v_nsp <> li.schema_name THEN
            -- non-editioned object in a child layer: move it to the base schema (D-007)
            IF v_kind = 'index' OR (v_kind = 'sequence' AND EXISTS (
                   SELECT 1 FROM pg_depend WHERE classid = 'pg_class'::regclass AND objid = r.objid
                   AND refclassid = 'pg_class'::regclass AND deptype IN ('a', 'i'))) THEN
                CONTINUE;   -- moves with its table
            ELSIF v_kind IN ('table', 'sequence', 'materialized view', 'foreign table', 'view', 'function',
                             'procedure', 'aggregate', 'type') THEN
                PERFORM ebr._relocate(r.classid, r.objid, v_kind, li.schema_name);
            ELSE
                PERFORM ebr._raise('0A000', format('%s cannot be created in edition %s', r.object_identity, v_cur), NULL,
                    format('Objects of this kind are not editioned; create it in the root edition or qualify it with schema %s.', li.schema_name));
            END IF;
        END IF;
    END LOOP;
    PERFORM ebr._restore_lifted();
    PERFORM ebr._flush_plan_invalidations();
END $$;

CREATE FUNCTION ebr._on_sql_drop() RETURNS event_trigger
LANGUAGE plpgsql AS $$
DECLARE
    r record;
    v_cur text;
    li record;
    v_target name;
    v_class text;
    v_classid oid;
    v_args text;
    v_kind text;
    cv record;
BEGIN
    IF ebr._in_internal() OR to_regclass('ebr.layer') IS NULL THEN RETURN; END IF;
    IF EXISTS (SELECT 1 FROM pg_event_trigger_dropped_objects() WHERE object_type = 'extension' AND object_name = 'pg_ebr') THEN
        RETURN;
    END IF;
    v_cur := ebr.current_edition();
    -- cascaded drops of tables and trigger versions only clean the trigger registry
    DELETE FROM ebr.trigger_version tv USING pg_event_trigger_dropped_objects() d
    WHERE (d.object_type = 'table' AND tv.table_oid = d.objid)
       OR (d.object_type = 'trigger' AND NOT d.original AND tv.trigger_oid = d.objid);
    -- views and markers removed by a cascade (for example ALTER TABLE ... DROP COLUMN ... CASCADE)
    DELETE FROM ebr.editioning_view ev USING pg_event_trigger_dropped_objects() d
    WHERE d.object_type = 'view' AND ev.view_oid = d.objid;
    DELETE FROM ebr.nonexistent m USING pg_event_trigger_dropped_objects() d
    WHERE NOT d.original AND m.objid = d.objid AND ebr._class_oid(m.object_class) = d.classid;
    FOR r IN SELECT * FROM pg_event_trigger_dropped_objects() WHERE original LOOP
        IF r.object_type = 'trigger' THEN
            PERFORM ebr._on_trigger_drop(r.objid);
            CONTINUE;
        END IF;
        IF r.object_type = 'schema' THEN
            IF EXISTS (SELECT 1 FROM ebr.layer WHERE layer_schema = r.object_name AND layer_schema <> schema_name) THEN
                PERFORM ebr._raise('55000', format('schema %s is an edition layer', r.object_name), NULL,
                    'Drop the edition instead: CALL ebr.drop_edition(...).');
            END IF;
            DELETE FROM ebr.enabled_schema WHERE schema_name = r.object_name;
            CONTINUE;
        END IF;
        IF r.object_type NOT IN ('function', 'procedure', 'aggregate', 'view', 'type', 'domain') THEN CONTINUE; END IF;
        SELECT * INTO li FROM ebr._layer_info(r.schema_name);
        IF li.schema_name IS NULL THEN CONTINUE; END IF;
        v_kind := CASE r.object_type WHEN 'domain' THEN 'type' ELSE r.object_type END;
        IF NOT ebr._kind_type(v_kind) = ANY (ebr._editionable_types(li.schema_name)) THEN CONTINUE; END IF;
        v_class := CASE WHEN r.classid = 'pg_proc'::regclass THEN 'proc' WHEN r.classid = 'pg_class'::regclass THEN 'rel' ELSE 'type' END;
        IF ebr._is_marker(r.classid, r.objid) THEN
            PERFORM ebr._raise(CASE v_class WHEN 'rel' THEN '42P01' WHEN 'type' THEN '42704' ELSE '42883' END,
                               format('%s %s does not exist', v_kind, r.object_identity), 'ORA-04043');
        END IF;
        v_target := ebr._layer_of(li.schema_name, v_cur);
        IF r.schema_name = v_target THEN
            IF v_target <> li.schema_name THEN
                v_args := CASE WHEN v_class = 'proc'
                               THEN coalesce(array_to_string(ARRAY(SELECT format_type(x::regtype, NULL) FROM unnest(r.address_args) x), ', '), '')
                               ELSE '' END;
                SELECT * INTO cv FROM ebr._visible_version(li.schema_name, v_class,
                                           coalesce(r.object_name, r.address_names[array_length(r.address_names, 1)])::name,
                                           v_args, (ebr._chain(v_cur))[2:]);
                IF cv.objid IS NOT NULL THEN
                    PERFORM ebr._add_marker(li.schema_name, v_cur, r.classid, cv.objid);   -- Oracle E04: NON-EXISTENT
                END IF;
            END IF;
        ELSIF li.edition_name = ANY (ebr._chain(v_cur)) THEN
            PERFORM ebr._raise('55000',
                format('cannot drop %s %s from edition %s: it is inherited from edition %s', v_kind, r.object_identity, v_cur, li.edition_name),
                NULL, format('To drop it in edition %s only: CALL ebr.drop_object(''%s'', ...).', v_cur, v_kind));
        ELSE
            PERFORM ebr._raise('55000',
                format('cannot drop %s %s from edition %s: it belongs to edition %s', v_kind, r.object_identity, v_cur, li.edition_name),
                NULL, 'Switch to that edition with CALL ebr.set_edition(...).');
        END IF;
    END LOOP;
    PERFORM ebr._flush_plan_invalidations();
END $$;

CREATE EVENT TRIGGER ebr_ddl_start ON ddl_command_start EXECUTE FUNCTION ebr._on_ddl_start();
CREATE EVENT TRIGGER ebr_ddl_end ON ddl_command_end EXECUTE FUNCTION ebr._on_ddl_end();
CREATE EVENT TRIGGER ebr_sql_drop ON sql_drop EXECUTE FUNCTION ebr._on_sql_drop();
