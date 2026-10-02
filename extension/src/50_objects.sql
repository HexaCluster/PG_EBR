-- Editioned objects: classification, non-existent markers, actualization, per-edition drop,
-- the ORA-38818 dependency rule and the object dictionary views. The event trigger functions
-- that drive all of this are in 90_event_triggers.sql.

-- ---------------------------------------------------------------------------------------------
-- Classification
-- ---------------------------------------------------------------------------------------------

-- Kind of a catalog object: view, table, sequence, materialized view, foreign table, index,
-- function, procedure, aggregate, type, trigger, or other.
CREATE FUNCTION ebr._obj_kind(p_classid oid, p_objid oid) RETURNS text
LANGUAGE sql STABLE AS $$
    SELECT CASE p_classid
        WHEN 'pg_class'::regclass THEN
            (SELECT CASE relkind WHEN 'v' THEN 'view' WHEN 'r' THEN 'table' WHEN 'p' THEN 'table'
                                 WHEN 'S' THEN 'sequence' WHEN 'm' THEN 'materialized view'
                                 WHEN 'f' THEN 'foreign table' WHEN 'i' THEN 'index' WHEN 'I' THEN 'index'
                                 WHEN 'c' THEN 'type' ELSE 'other' END
             FROM pg_class WHERE oid = p_objid)
        WHEN 'pg_proc'::regclass THEN
            (SELECT CASE prokind WHEN 'p' THEN 'procedure' WHEN 'a' THEN 'aggregate' ELSE 'function' END
             FROM pg_proc WHERE oid = p_objid)
        WHEN 'pg_type'::regclass THEN 'type'
        WHEN 'pg_trigger'::regclass THEN 'trigger'
        ELSE 'other' END
$$;

-- The editionable-type name a kind belongs to (aggregates are functions).
CREATE FUNCTION ebr._kind_type(p_kind text) RETURNS text
LANGUAGE sql IMMUTABLE AS $$
    SELECT CASE p_kind WHEN 'aggregate' THEN 'function' ELSE p_kind END
$$;

CREATE FUNCTION ebr._obj_namespace(p_classid oid, p_objid oid) RETURNS name
LANGUAGE sql STABLE AS $$
    SELECT n.nspname FROM pg_namespace n WHERE n.oid = CASE p_classid
        WHEN 'pg_class'::regclass THEN (SELECT relnamespace FROM pg_class WHERE oid = p_objid)
        WHEN 'pg_proc'::regclass THEN (SELECT pronamespace FROM pg_proc WHERE oid = p_objid)
        WHEN 'pg_type'::regclass THEN (SELECT typnamespace FROM pg_type WHERE oid = p_objid)
        WHEN 'pg_statistic_ext'::regclass THEN (SELECT stxnamespace FROM pg_statistic_ext WHERE oid = p_objid)
        WHEN 'pg_ts_config'::regclass THEN (SELECT cfgnamespace FROM pg_ts_config WHERE oid = p_objid)
        WHEN 'pg_ts_dict'::regclass THEN (SELECT dictnamespace FROM pg_ts_dict WHERE oid = p_objid)
        WHEN 'pg_ts_parser'::regclass THEN (SELECT prsnamespace FROM pg_ts_parser WHERE oid = p_objid)
        WHEN 'pg_ts_template'::regclass THEN (SELECT tmplnamespace FROM pg_ts_template WHERE oid = p_objid)
        WHEN 'pg_operator'::regclass THEN (SELECT oprnamespace FROM pg_operator WHERE oid = p_objid)
        WHEN 'pg_opclass'::regclass THEN (SELECT opcnamespace FROM pg_opclass WHERE oid = p_objid)
        WHEN 'pg_opfamily'::regclass THEN (SELECT opfnamespace FROM pg_opfamily WHERE oid = p_objid)
        WHEN 'pg_collation'::regclass THEN (SELECT collnamespace FROM pg_collation WHERE oid = p_objid)
        WHEN 'pg_conversion'::regclass THEN (SELECT connamespace FROM pg_conversion WHERE oid = p_objid)
        END
$$;

CREATE FUNCTION ebr._editionable_types(p_schema name) RETURNS text[]
LANGUAGE sql STABLE AS $$
    SELECT editionable_types FROM ebr.enabled_schema WHERE schema_name = p_schema
$$;

-- Is this object editioned? Array types count as their element type; the row type of a
-- relation counts as the relation.
CREATE FUNCTION ebr._is_editioned(p_classid oid, p_objid oid) RETURNS boolean
LANGUAGE plpgsql STABLE AS $$
DECLARE
    t record;
    v_kind text;
    v_schema name;
BEGIN
    IF p_classid = 'pg_type'::regclass THEN
        SELECT typelem, typrelid, typsubscript INTO t FROM pg_type WHERE oid = p_objid;
        IF t.typelem <> 0 AND t.typsubscript = 'array_subscript_handler'::regproc THEN
            RETURN ebr._is_editioned(p_classid, t.typelem);
        END IF;
        IF t.typrelid <> 0 AND (SELECT relkind FROM pg_class WHERE oid = t.typrelid) <> 'c' THEN
            RETURN ebr._is_editioned('pg_class'::regclass, t.typrelid);
        END IF;
    END IF;
    v_kind := ebr._obj_kind(p_classid, p_objid);
    IF v_kind NOT IN ('view', 'function', 'procedure', 'aggregate', 'type') THEN
        RETURN false;
    END IF;
    v_schema := (ebr._layer_info(ebr._obj_namespace(p_classid, p_objid))).schema_name;
    RETURN v_schema IS NOT NULL AND ebr._kind_type(v_kind) = ANY (ebr._editionable_types(v_schema));
END $$;

-- ---------------------------------------------------------------------------------------------
-- Identity of an object within a layer, and the version visible in an edition
-- ---------------------------------------------------------------------------------------------

CREATE FUNCTION ebr._argtypes(p_proc oid) RETURNS text
LANGUAGE sql STABLE AS $$
    SELECT coalesce(string_agg(format_type(t, NULL), ', ' ORDER BY i), '')
    FROM pg_proc p, unnest(p.proargtypes::oid[]) WITH ORDINALITY a(t, i) WHERE p.oid = p_proc
$$;

-- Find, in one layer, the object with the given class, name and argument types.
CREATE FUNCTION ebr._find_in_layer(p_layer name, p_class text, p_name name, p_argtypes text) RETURNS oid
LANGUAGE sql STABLE AS $$
    SELECT CASE p_class
        WHEN 'proc' THEN (SELECT p.oid FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
                          WHERE n.nspname = p_layer AND p.proname = p_name AND ebr._argtypes(p.oid) = p_argtypes)
        WHEN 'rel' THEN (SELECT c.oid FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
                         WHERE n.nspname = p_layer AND c.relname = p_name AND c.relkind = 'v')
        WHEN 'type' THEN (SELECT t.oid FROM pg_type t JOIN pg_namespace n ON n.oid = t.typnamespace
                          WHERE n.nspname = p_layer AND t.typname = p_name)
        END
$$;

CREATE FUNCTION ebr._class_oid(p_class text) RETURNS oid
LANGUAGE sql IMMUTABLE AS $$
    SELECT CASE p_class WHEN 'proc' THEN 'pg_proc'::regclass WHEN 'rel' THEN 'pg_class'::regclass
                        WHEN 'type' THEN 'pg_type'::regclass END::oid
$$;

CREATE FUNCTION ebr._is_marker(p_classid oid, p_objid oid) RETURNS boolean
LANGUAGE sql STABLE AS $$
    SELECT EXISTS (SELECT 1 FROM ebr.nonexistent m
                   WHERE m.objid = p_objid AND ebr._class_oid(m.object_class) = p_classid)
$$;

-- The nearest version of (schema, class, name, argtypes) in the given editions (nearest first).
-- Returns NULL when there is none or when the nearest one is a non-existent marker.
CREATE FUNCTION ebr._visible_version(p_schema name, p_class text, p_name name, p_argtypes text,
                                     p_editions text[], OUT objid oid, OUT edition_name text)
LANGUAGE plpgsql STABLE AS $$
DECLARE
    ed text;
    o oid;
BEGIN
    FOREACH ed IN ARRAY coalesce(p_editions, '{}') LOOP
        SELECT * INTO o FROM ebr._find_in_layer(ebr._layer_of(p_schema, ed), p_class, p_name, p_argtypes);
        IF o IS NOT NULL THEN
            IF ebr._is_marker(ebr._class_oid(p_class), o) THEN
                RETURN;
            END IF;
            objid := o;
            edition_name := ed;
            RETURN;
        END IF;
    END LOOP;
END $$;

-- (class, name, argtypes) of an existing object.
CREATE FUNCTION ebr._identity(p_classid oid, p_objid oid, OUT obj_class text, OUT obj_name name, OUT argtypes text)
LANGUAGE sql STABLE AS $$
    SELECT CASE p_classid WHEN 'pg_proc'::regclass THEN 'proc' WHEN 'pg_class'::regclass THEN 'rel' ELSE 'type' END,
           CASE p_classid
               WHEN 'pg_proc'::regclass THEN (SELECT proname FROM pg_proc WHERE oid = p_objid)
               WHEN 'pg_class'::regclass THEN (SELECT relname FROM pg_class WHERE oid = p_objid)
               ELSE (SELECT typname FROM pg_type WHERE oid = p_objid) END,
           CASE p_classid WHEN 'pg_proc'::regclass THEN ebr._argtypes(p_objid) ELSE '' END
$$;

-- The version that a new object in a layer covers: nearest visible version in the ancestors.
CREATE FUNCTION ebr._covered_version(p_classid oid, p_objid oid, OUT objid oid, OUT edition_name text)
LANGUAGE plpgsql STABLE AS $$
DECLARE
    li record;
    id record;
BEGIN
    SELECT * INTO li FROM ebr._layer_info(ebr._obj_namespace(p_classid, p_objid));
    IF li.schema_name IS NULL THEN RETURN; END IF;
    SELECT * INTO id FROM ebr._identity(p_classid, p_objid);
    SELECT v.objid, v.edition_name INTO objid, edition_name
    FROM ebr._visible_version(li.schema_name, id.obj_class, id.obj_name, id.argtypes,
                              (ebr._chain(li.edition_name))[2:]) v;
END $$;

-- ---------------------------------------------------------------------------------------------
-- Non-existent markers
-- ---------------------------------------------------------------------------------------------

CREATE FUNCTION ebr._nonexistent_relation(p_name text, p_edition text) RETURNS SETOF integer
LANGUAGE plpgsql VOLATILE AS $$
BEGIN
    RAISE EXCEPTION USING ERRCODE = '42P01', MESSAGE = format('relation "%s" does not exist', p_name),
        DETAIL = format('It was dropped in edition %s. Oracle equivalent: ORA-00942', p_edition);
END $$;

CREATE FUNCTION ebr._invalid_relation(p_name text, p_edition text, p_message text) RETURNS SETOF integer
LANGUAGE plpgsql VOLATILE AS $$
BEGIN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = format('view "%s" is invalid in edition %s', p_name, p_edition),
        DETAIL = format('It could not be re-bound after a dependency changed: %s. Redefine it in this edition. Oracle equivalent: ORA-04063', p_message);
END $$;

-- Create (or re-create) the marker object for a registry row and record its oid.
CREATE FUNCTION ebr._create_marker(p_marker integer) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE
    m ebr.nonexistent;
    v_body text;
    v_oid oid;
    v_prev text := current_setting('ebr.internal', true);
BEGIN
    SELECT * INTO m FROM ebr.nonexistent WHERE marker_id = p_marker;
    PERFORM ebr._internal(true);
    IF m.object_class = 'proc' THEN
        IF m.status = 'invalid' THEN
            v_body := format($b$BEGIN RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = %L, DETAIL = %L; END$b$,
                             format('%s %s(%s) is invalid in edition %s', m.object_kind, m.object_name, m.argtypes, m.edition_name),
                             format('It could not be re-bound after a dependency changed: %s. Redefine it in this edition. Oracle equivalent: PLS-00905', m.message));
        ELSE
            v_body := format($b$BEGIN RAISE EXCEPTION USING ERRCODE = '42883', MESSAGE = %L, DETAIL = %L; END$b$,
                             format('%s %s(%s) does not exist', m.object_kind, m.object_name, m.argtypes),
                             format('It was dropped in edition %s. Oracle equivalent: ORA-00904', m.edition_name));
        END IF;
        IF m.object_kind = 'procedure' THEN
            EXECUTE format('CREATE PROCEDURE %I.%I(%s) LANGUAGE plpgsql AS %L',
                           m.layer_schema, m.object_name, m.argtypes, v_body);
        ELSE
            EXECUTE format('CREATE FUNCTION %I.%I(%s) RETURNS %s LANGUAGE plpgsql AS %L',
                           m.layer_schema, m.object_name, m.argtypes, m.result, v_body);
        END IF;
        v_oid := ebr._find_in_layer(m.layer_schema, 'proc', m.object_name, m.argtypes);
    ELSIF m.object_class = 'rel' THEN
        IF m.status = 'invalid' THEN
            EXECUTE format('CREATE VIEW %I.%I AS SELECT %s FROM ebr._invalid_relation(%L, %L, %L) AS n(invalid)',
                           m.layer_schema, m.object_name, coalesce(m.result, 'n.invalid'), m.object_name, m.edition_name, m.message);
        ELSE
            EXECUTE format('CREATE VIEW %I.%I AS SELECT %s FROM ebr._nonexistent_relation(%L, %L) AS n(nonexistent)',
                           m.layer_schema, m.object_name, coalesce(m.result, 'n.nonexistent'), m.object_name, m.edition_name);
        END IF;
        v_oid := ebr._find_in_layer(m.layer_schema, 'rel', m.object_name, '');
    ELSE
        EXECUTE format('CREATE TYPE %I.%I', m.layer_schema, m.object_name);
        v_oid := ebr._find_in_layer(m.layer_schema, 'type', m.object_name, '');
    END IF;
    EXECUTE format('COMMENT ON %s IS %L',
                   CASE m.object_class WHEN 'rel' THEN format('VIEW %I.%I', m.layer_schema, m.object_name)
                                       WHEN 'type' THEN format('TYPE %I.%I', m.layer_schema, m.object_name)
                                       ELSE format('%s %I.%I(%s)', upper(m.object_kind), m.layer_schema, m.object_name, m.argtypes) END,
                   format('pg_ebr: %s in edition %s', CASE m.status WHEN 'invalid' THEN 'invalid' ELSE 'non-existent' END, m.edition_name));
    UPDATE ebr.nonexistent SET objid = v_oid WHERE marker_id = p_marker;
    PERFORM set_config('ebr.internal', coalesce(v_prev, 'off'), true);
END $$;

-- Register and create a marker covering object (p_classid, p_objid) in the current edition's
-- layer of its schema. p_objid is the covered (ancestor) version, used for kind and result type.
CREATE FUNCTION ebr._add_marker(p_schema name, p_edition text, p_classid oid, p_objid oid,
                                p_status text DEFAULT 'dropped', p_message text DEFAULT NULL) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE
    id record;
    v_id integer;
BEGIN
    SELECT * INTO id FROM ebr._identity(p_classid, p_objid);
    INSERT INTO ebr.nonexistent (edition_name, schema_name, layer_schema, object_class, object_kind,
                                 object_name, argtypes, result, status, message)
    VALUES (p_edition, p_schema, ebr._layer_of(p_schema, p_edition), id.obj_class,
            CASE id.obj_class WHEN 'proc' THEN ebr._obj_kind(p_classid, p_objid) WHEN 'rel' THEN 'view' ELSE 'type' END,
            id.obj_name, id.argtypes,
            CASE WHEN id.obj_class = 'proc' AND ebr._obj_kind(p_classid, p_objid) <> 'procedure'
                 THEN pg_get_function_result(p_objid)
                 WHEN id.obj_class = 'rel'           -- the view's columns, so queries on it still compile
                 THEN (SELECT string_agg(format('NULL::%s AS %I', format_type(a.atttypid, a.atttypmod), a.attname), ', ' ORDER BY a.attnum)
                       FROM pg_attribute a WHERE a.attrelid = p_objid AND a.attnum > 0 AND NOT a.attisdropped) END,
            p_status, p_message)
    RETURNING marker_id INTO v_id;
    PERFORM ebr._create_marker(v_id);
    PERFORM ebr._invalidate_plans(p_classid, p_objid);      -- cached plans see the drop (L-21)
END $$;

-- ---------------------------------------------------------------------------------------------
-- Rendering definitions (for actualization and for re-binding dependents, D-009)
-- ---------------------------------------------------------------------------------------------

-- Evaluate a definition under the search_path of an edition, so that names that resolve the
-- same way print unqualified. Returns the previous search_path so the caller can restore it.
CREATE FUNCTION ebr._push_path(p_edition text, p_home name) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE v_prev text := current_setting('search_path');
BEGIN
    PERFORM set_config('search_path', ebr._build_path(p_edition, p_home, v_prev), true);
    RETURN v_prev;
END $$;

CREATE FUNCTION ebr._pop_path(p_prev text) RETURNS void
LANGUAGE sql AS $$ SELECT set_config('search_path', p_prev, true) $$;

-- CREATE [OR REPLACE] statement that re-creates object (p_classid, p_objid) in schema p_target,
-- rendered as seen from edition p_render_edition.
CREATE FUNCTION ebr._definition_sql(p_classid oid, p_objid oid, p_target name, p_render_edition text,
                                    p_replace boolean DEFAULT false) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE
    v_kind text := ebr._obj_kind(p_classid, p_objid);
    v_home name := (ebr._layer_info(ebr._obj_namespace(p_classid, p_objid))).schema_name;
    v_prev text;
    v_sql text;
    v_head text;
    r record;
    t record;
BEGIN
    v_prev := ebr._push_path(p_render_edition, v_home);
    IF v_kind = 'view' THEN
        SELECT c.relname, c.reloptions INTO r FROM pg_class c WHERE c.oid = p_objid;
        v_sql := format('CREATE %sVIEW %I.%I%s AS %s', CASE WHEN p_replace THEN 'OR REPLACE ' ELSE '' END, p_target, r.relname,
                        CASE WHEN r.reloptions IS NULL THEN '' ELSE ' WITH (' || array_to_string(r.reloptions, ', ') || ')' END,
                        rtrim(pg_get_viewdef(p_objid), E'; \n'));
    ELSIF v_kind IN ('function', 'procedure') THEN
        SELECT p.proname, n.nspname INTO r FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace WHERE p.oid = p_objid;
        v_sql := pg_get_functiondef(p_objid);
        v_head := format('CREATE OR REPLACE %s %s(', upper(v_kind), quote_ident(r.nspname) || '.' || quote_ident(r.proname));
        IF left(v_sql, length(v_head)) <> v_head THEN
            PERFORM ebr._raise('XX000', format('unexpected function definition header for %s', p_objid::regprocedure));
        END IF;
        v_sql := format('CREATE %s%s %s(', CASE WHEN p_replace THEN 'OR REPLACE ' ELSE '' END, upper(v_kind),
                        quote_ident(p_target) || '.' || quote_ident(r.proname))
                 || substr(v_sql, length(v_head) + 1);
    ELSIF v_kind = 'type' THEN
        SELECT t2.* INTO t FROM pg_type t2 WHERE t2.oid = p_objid;
        IF t.typtype = 'c' THEN
            SELECT format('CREATE TYPE %I.%I AS (%s)', p_target, t.typname,
                          string_agg(format('%I %s%s', a.attname, format_type(a.atttypid, a.atttypmod),
                                            CASE WHEN a.attcollation <> 0 AND a.attcollation <> (SELECT typcollation FROM pg_type WHERE oid = a.atttypid)
                                                 THEN ' COLLATE ' || a.attcollation::regcollation::text ELSE '' END),
                                     ', ' ORDER BY a.attnum))
            INTO v_sql FROM pg_attribute a WHERE a.attrelid = t.typrelid AND a.attnum > 0 AND NOT a.attisdropped;
        ELSIF t.typtype = 'e' THEN
            SELECT format('CREATE TYPE %I.%I AS ENUM (%s)', p_target, t.typname,
                          string_agg(quote_literal(enumlabel), ', ' ORDER BY enumsortorder))
            INTO v_sql FROM pg_enum WHERE enumtypid = p_objid;
        ELSIF t.typtype = 'd' THEN
            v_sql := format('CREATE DOMAIN %I.%I AS %s', p_target, t.typname, format_type(t.typbasetype, t.typtypmod));
            IF t.typcollation <> 0 AND t.typcollation <> (SELECT typcollation FROM pg_type WHERE oid = t.typbasetype) THEN
                v_sql := v_sql || ' COLLATE ' || t.typcollation::regcollation::text;
            END IF;
            IF t.typdefault IS NOT NULL THEN v_sql := v_sql || ' DEFAULT ' || t.typdefault; END IF;
            IF t.typnotnull THEN v_sql := v_sql || ' NOT NULL'; END IF;
            SELECT v_sql || coalesce(string_agg(' CONSTRAINT ' || quote_ident(conname) || ' ' || pg_get_constraintdef(oid), '' ORDER BY conname), '')
            INTO v_sql FROM pg_constraint WHERE contypid = p_objid AND contype = 'c';
        ELSE
            PERFORM ebr._raise('0A000', format('actualizing type %s (typtype %s) is not supported', p_objid::regtype, t.typtype));
        END IF;
    ELSE
        PERFORM ebr._raise('0A000', format('cannot re-create %s objects', v_kind));
    END IF;
    PERFORM ebr._pop_path(v_prev);
    RETURN v_sql;
END $$;

-- Resolve (kind, name) under the session search_path.
CREATE FUNCTION ebr._resolve(p_kind text, p_name text, OUT classid oid, OUT objid oid)
LANGUAGE plpgsql STABLE AS $$
BEGIN
    CASE lower(p_kind)
    WHEN 'view' THEN
        classid := 'pg_class'::regclass;
        objid := to_regclass(p_name);
        IF objid IS NULL OR (SELECT relkind FROM pg_class WHERE oid = objid) <> 'v' THEN
            PERFORM ebr._raise('42P01', format('view "%s" does not exist', p_name), 'ORA-00942');
        END IF;
    WHEN 'function', 'procedure' THEN
        classid := 'pg_proc'::regclass;
        objid := to_regprocedure(p_name);
        IF objid IS NULL OR ebr._obj_kind(classid, objid) <> lower(p_kind) THEN
            PERFORM ebr._raise('42883', format('%s %s does not exist', lower(p_kind), p_name), 'ORA-04043');
        END IF;
    WHEN 'type' THEN
        classid := 'pg_type'::regclass;
        objid := to_regtype(p_name);
        IF objid IS NULL THEN
            PERFORM ebr._raise('42704', format('type "%s" does not exist', p_name), 'ORA-04043');
        END IF;
    ELSE
        PERFORM ebr._raise('22023', format('unknown object kind "%s" (view, function, procedure, type)', p_kind));
    END CASE;
    IF ebr._is_marker(classid, objid) THEN
        PERFORM ebr._raise(CASE lower(p_kind) WHEN 'view' THEN '42P01' WHEN 'type' THEN '42704' ELSE '42883' END,
                           format('%s %s does not exist', lower(p_kind), p_name), 'ORA-04043');
    END IF;
END $$;

-- ALTER ... COMPILE in a child edition: copy an inherited object into the current edition.
CREATE PROCEDURE ebr.actualize(p_kind text, p_name text)
LANGUAGE plpgsql AS $$
DECLARE
    o record;
    li record;
    v_cur text := ebr.current_edition();
    v_target name;
BEGIN
    SELECT * INTO o FROM ebr._resolve(p_kind, p_name);
    SELECT * INTO li FROM ebr._layer_info(ebr._obj_namespace(o.classid, o.objid));
    IF li.schema_name IS NULL OR NOT ebr._is_editioned(o.classid, o.objid) THEN
        PERFORM ebr._raise('55000', format('%s %s is not an editioned object', p_kind, p_name));
    END IF;
    v_target := ebr._layer_of(li.schema_name, v_cur);
    IF ebr._obj_namespace(o.classid, o.objid) = v_target THEN
        RAISE NOTICE '% % is already actual in edition %', p_kind, p_name, v_cur;
        RETURN;
    END IF;
    EXECUTE ebr._definition_sql(o.classid, o.objid, v_target, li.edition_name);
END $$;

-- DROP of an inherited object: make it non-existent in the current edition (and below).
CREATE PROCEDURE ebr.drop_object(p_kind text, p_name text)
LANGUAGE plpgsql AS $$
DECLARE
    o record;
    li record;
    v_cur text := ebr.current_edition();
    v_target name;
BEGIN
    SELECT * INTO o FROM ebr._resolve(p_kind, p_name);
    SELECT * INTO li FROM ebr._layer_info(ebr._obj_namespace(o.classid, o.objid));
    IF li.schema_name IS NULL OR NOT ebr._is_editioned(o.classid, o.objid) THEN
        PERFORM ebr._raise('55000', format('%s %s is not an editioned object', p_kind, p_name));
    END IF;
    v_target := ebr._layer_of(li.schema_name, v_cur);
    IF ebr._obj_namespace(o.classid, o.objid) = v_target THEN
        -- actual here: a native drop does it (and leaves a marker if an ancestor has it)
        EXECUTE format('DROP %s %s', upper(p_kind),
                       CASE o.classid WHEN 'pg_proc'::regclass THEN o.objid::regprocedure::text
                                      WHEN 'pg_class'::regclass THEN o.objid::regclass::text
                                      ELSE o.objid::regtype::text END);
    ELSE
        PERFORM ebr._add_marker(li.schema_name, v_cur, o.classid, o.objid);
    END IF;
    PERFORM ebr._flush_plan_invalidations();
END $$;

-- ---------------------------------------------------------------------------------------------
-- ORA-38818: non-editioned objects may not depend on editioned ones
-- ---------------------------------------------------------------------------------------------

-- First editioned object that a non-editioned relation (table, matview, index, foreign table)
-- depends on, through its columns, defaults, constraints, indexes or rewrite rules.
CREATE FUNCTION ebr._editioned_dependency(p_relid oid) RETURNS text
LANGUAGE sql STABLE AS $$
    WITH src(classid, objid) AS (
        SELECT 'pg_class'::regclass::oid, p_relid
        UNION ALL SELECT 'pg_attrdef'::regclass, oid FROM pg_attrdef WHERE adrelid = p_relid
        UNION ALL SELECT 'pg_constraint'::regclass, oid FROM pg_constraint WHERE conrelid = p_relid
        UNION ALL SELECT 'pg_class'::regclass, indexrelid FROM pg_index WHERE indrelid = p_relid
        UNION ALL SELECT 'pg_rewrite'::regclass, oid FROM pg_rewrite WHERE ev_class = p_relid
    )
    SELECT pg_describe_object(d.refclassid, d.refobjid, 0)
    FROM src JOIN pg_depend d ON d.classid = src.classid AND d.objid = src.objid
    WHERE d.deptype = 'n' AND NOT (d.refclassid = 'pg_class'::regclass AND d.refobjid = p_relid)
      AND ebr._is_editioned(d.refclassid, d.refobjid)
    LIMIT 1
$$;

CREATE FUNCTION ebr._check_noneditioned(p_relid oid) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE v_dep text := ebr._editioned_dependency(p_relid);
BEGIN
    IF v_dep IS NOT NULL THEN
        PERFORM ebr._raise('42P17', format('%s depends on editioned object %s', pg_describe_object('pg_class'::regclass, p_relid, 0), v_dep),
            'ORA-38818', 'Non-editioned objects (tables, indexes, materialized views) cannot use editioned views, functions or types.');
    END IF;
END $$;

-- R-17 / PLS-00754: a SQL-standard function or procedure that is not editioned may not use
-- editioned objects (argument and result types included). Late-bound bodies are allowed, as
-- Oracle allows dynamic SQL.
CREATE FUNCTION ebr._check_noneditioned_proc(p_proc oid) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE v_dep text;
BEGIN
    SELECT pg_describe_object(d.refclassid, d.refobjid, 0) INTO v_dep
    FROM pg_depend d
    WHERE d.classid = 'pg_proc'::regclass AND d.objid = p_proc AND d.deptype = 'n'
      AND ebr._is_editioned(d.refclassid, d.refobjid)
    LIMIT 1;
    IF v_dep IS NOT NULL THEN
        PERFORM ebr._raise('42P17', format('%s depends on editioned object %s', pg_describe_object('pg_proc'::regclass, p_proc, 0), v_dep),
            'PLS-00754', 'Code that is not editioned cannot use editioned views, functions or types.');
    END IF;
END $$;

-- For enable_editions: the first non-editioned relation anywhere that depends on an object of
-- p_schema that is (now) editioned.
CREATE FUNCTION ebr._first_violation(p_schema name) RETURNS text
LANGUAGE sql STABLE AS $$
    SELECT format('%s depends on %s', pg_describe_object('pg_class'::regclass, c.oid, 0), ebr._editioned_dependency(c.oid))
    FROM pg_class c
    WHERE c.relkind IN ('r', 'p', 'm', 'f', 'i', 'I')
      AND c.relnamespace NOT IN (SELECT oid FROM pg_namespace WHERE nspname IN ('pg_catalog', 'information_schema', 'ebr'))
      AND ebr._editioned_dependency(c.oid) IS NOT NULL
    ORDER BY c.oid LIMIT 1
$$;

-- ---------------------------------------------------------------------------------------------
-- Privileges carried over to a new version (OBJ-07)
-- ---------------------------------------------------------------------------------------------

CREATE FUNCTION ebr._acl_target(p_classid oid, p_objid oid) RETURNS text
LANGUAGE sql STABLE AS $$
    SELECT CASE p_classid
        WHEN 'pg_proc'::regclass THEN
            (CASE WHEN ebr._obj_kind(p_classid, p_objid) = 'procedure' THEN 'PROCEDURE ' ELSE 'FUNCTION ' END)
            || p_objid::regprocedure::text
        WHEN 'pg_class'::regclass THEN 'TABLE ' || p_objid::regclass::text
        ELSE 'TYPE ' || p_objid::regtype::text END
$$;

CREATE FUNCTION ebr._acl_of(p_classid oid, p_objid oid) RETURNS aclitem[]
LANGUAGE sql STABLE AS $$
    SELECT CASE p_classid
        WHEN 'pg_proc'::regclass THEN (SELECT proacl FROM pg_proc WHERE oid = p_objid)
        WHEN 'pg_class'::regclass THEN (SELECT relacl FROM pg_class WHERE oid = p_objid)
        ELSE (SELECT typacl FROM pg_type WHERE oid = p_objid) END
$$;

CREATE FUNCTION ebr._owner_of(p_classid oid, p_objid oid) RETURNS oid
LANGUAGE sql STABLE AS $$
    SELECT CASE p_classid
        WHEN 'pg_proc'::regclass THEN (SELECT proowner FROM pg_proc WHERE oid = p_objid)
        WHEN 'pg_class'::regclass THEN (SELECT relowner FROM pg_class WHERE oid = p_objid)
        ELSE (SELECT typowner FROM pg_type WHERE oid = p_objid) END
$$;

-- Make the grants on p_to match the grants on p_from (owners' own entries excluded).
CREATE FUNCTION ebr._copy_acl(p_classid oid, p_from oid, p_to oid) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE
    v_target text := ebr._acl_target(p_classid, p_to);
    v_from aclitem[] := ebr._acl_of(p_classid, p_from);
    v_from_owner oid := ebr._owner_of(p_classid, p_from);
    v_to_owner oid := ebr._owner_of(p_classid, p_to);
    a record;
BEGIN
    IF v_from IS NULL THEN RETURN; END IF;
    EXECUTE format('REVOKE ALL ON %s FROM PUBLIC', v_target);
    FOR a IN SELECT DISTINCT x.grantee FROM aclexplode(ebr._acl_of(p_classid, p_to)) x
             WHERE x.grantee <> v_to_owner AND x.grantee <> 0 LOOP
        EXECUTE format('REVOKE ALL ON %s FROM %I', v_target, a.grantee::regrole::text);
    END LOOP;
    FOR a IN SELECT x.grantee, x.privilege_type, x.is_grantable FROM aclexplode(v_from) x
             WHERE x.grantee <> v_from_owner LOOP
        EXECUTE format('GRANT %s ON %s TO %s%s', a.privilege_type, v_target,
                       CASE WHEN a.grantee = 0 THEN 'PUBLIC' ELSE quote_ident(a.grantee::regrole::text) END,
                       CASE WHEN a.is_grantable THEN ' WITH GRANT OPTION' ELSE '' END);
    END LOOP;
END $$;

-- Make every backend re-plan cached plans that used an object version (C, pg_ebr.c; L-21).
-- Recorded here, sent by _flush_plan_invalidations at the end of pg_ebr's processing.
CREATE FUNCTION ebr._invalidate_plans(p_classid oid, p_objid oid) RETURNS void
LANGUAGE c VOLATILE STRICT AS 'MODULE_PATHNAME', 'ebr_invalidate_plans';
CREATE FUNCTION ebr._flush_plan_invalidations() RETURNS void
LANGUAGE c VOLATILE AS 'MODULE_PATHNAME', 'ebr_flush_plan_invalidations';

-- Called for a new object in a layer that covers an ancestor version. Dependents are re-bound
-- by ebr._rebind_dependents (60_dependents.sql).
CREATE FUNCTION ebr._on_new_version(p_classid oid, p_objid oid) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE cv record;
BEGIN
    SELECT * INTO cv FROM ebr._covered_version(p_classid, p_objid);
    IF cv.objid IS NULL THEN RETURN; END IF;
    PERFORM ebr._invalidate_plans(p_classid, cv.objid);     -- cached plans re-resolve (L-21)
    PERFORM ebr._copy_acl(p_classid, cv.objid, p_objid);
    -- an actualized editioning view is an editioning view (E08: USER_EDITIONING_VIEWS_AE)
    IF p_classid = 'pg_class'::regclass AND to_regclass('ebr.editioning_view') IS NOT NULL
       AND EXISTS (SELECT 1 FROM ebr.editioning_view WHERE view_oid = cv.objid)
       AND NOT EXISTS (SELECT 1 FROM ebr.editioning_view WHERE view_oid = p_objid)
       AND coalesce(current_setting('ebr.editioning_view', true), '') <> 'on' THEN
        PERFORM ebr._register_editioning_view(p_objid, (SELECT read_only FROM ebr.editioning_view WHERE view_oid = cv.objid));
    END IF;
    PERFORM ebr._rebind_dependents(p_classid, cv.objid, p_objid);
END $$;

CREATE FUNCTION ebr._rebind_dependents(p_classid oid, p_old oid, p_new oid) RETURNS void
LANGUAGE plpgsql AS $$ BEGIN NULL; END $$;

-- Trigger hooks, implemented in 70_triggers.sql.
CREATE FUNCTION ebr._on_trigger_ddl(p_tag text, p_trigger oid) RETURNS void
LANGUAGE plpgsql AS $$ BEGIN NULL; END $$;
CREATE FUNCTION ebr._on_trigger_drop(p_trigger oid) RETURNS void
LANGUAGE plpgsql AS $$ BEGIN NULL; END $$;

