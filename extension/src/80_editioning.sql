-- Editioning views (EV-01, EV-02, Oracle E08) and the crossedition trigger commands (XT-01..04,
-- Oracle E09). Oracle keywords with no PostgreSQL equivalent are expressed by wrapping the native
-- statement (D-011).

-- One row per editioning view version.
CREATE TABLE ebr.editioning_view (
    view_oid     regclass PRIMARY KEY,   -- regclass: pg_dump saves these as names (NFR-02)
    schema_name  name NOT NULL,
    view_name    name NOT NULL,
    table_oid    regclass NOT NULL,
    edition_name text NOT NULL REFERENCES ebr.edition ON DELETE CASCADE,
    read_only    boolean NOT NULL DEFAULT false,
    UNIQUE (table_oid, edition_name)
);
GRANT SELECT ON ebr.editioning_view TO PUBLIC;

-- Check that view p_view is a pure projection of one table of its own schema (E08 rules).
CREATE FUNCTION ebr._validate_editioning_view(p_view oid) RETURNS oid
LANGUAGE plpgsql AS $$
DECLARE
    li record;
    v_rule oid := (SELECT oid FROM pg_rewrite WHERE ev_class = p_view AND rulename = '_RETURN');
    v_tables oid[];
    v_table oid;
    v_def text := regexp_replace(pg_get_viewdef(p_view), '\s+', ' ', 'g');
    v_from text;
    v_ncols integer;
    v_nrefs integer;
    v_name text := p_view::regclass::text;
    v_other oid;
BEGIN
    SELECT * INTO li FROM ebr._layer_info(ebr._obj_namespace('pg_class'::regclass, p_view));
    IF li.schema_name IS NULL THEN
        PERFORM ebr._raise('42P17', format('editioning view %s: schema is not enabled for editions', v_name), 'ORA-42314');
    END IF;
    IF EXISTS (SELECT 1 FROM pg_depend WHERE classid = 'pg_rewrite'::regclass AND objid = v_rule
               AND deptype = 'n' AND refclassid <> 'pg_class'::regclass) THEN
        PERFORM ebr._raise('42P17', format('editioning view %s: columns may only refer to base table columns', v_name), 'ORA-42307');
    END IF;
    SELECT array_agg(DISTINCT refobjid) INTO v_tables FROM pg_depend
    WHERE classid = 'pg_rewrite'::regclass AND objid = v_rule AND deptype = 'n'
      AND refclassid = 'pg_class'::regclass AND refobjid <> p_view;
    IF coalesce(array_length(v_tables, 1), 0) <> 1 THEN
        PERFORM ebr._raise('42P17', format('editioning view %s must be a projection of exactly one table', v_name), 'ORA-42307');
    END IF;
    v_table := v_tables[1];
    IF (SELECT relkind FROM pg_class WHERE oid = v_table) NOT IN ('r', 'p') THEN
        PERFORM ebr._raise('42P17', format('editioning view %s: %s must be a table', v_name, v_table::regclass), 'ORA-01702');
    END IF;
    IF (SELECT relnamespace::regnamespace::name FROM pg_class WHERE oid = v_table) <> li.schema_name THEN
        PERFORM ebr._raise('42P17', format('editioning view %s: base table and view must belong to the same schema', v_name), 'ORA-42304');
    END IF;
    -- a projection: SELECT <columns> FROM <table> [alias], nothing else
    v_from := substr(v_def, length(v_def) - position(reverse(' FROM ') IN reverse(v_def)) - 4);
    IF v_def ~* '(^| )(WHERE|GROUP BY|HAVING|ORDER BY|LIMIT|OFFSET|FETCH|UNION|INTERSECT|EXCEPT|WINDOW)( |$)'
       OR v_def ~* '^ ?SELECT DISTINCT'
       OR v_from !~ '^ FROM [A-Za-z0-9_$."]+( [A-Za-z0-9_$"]+)?;?$'
       OR EXISTS (SELECT 1 FROM pg_class WHERE oid = p_view AND array_to_string(reloptions, ',') LIKE '%check_option%') THEN
        PERFORM ebr._raise('42P17', format('editioning view %s must be a plain projection of its table (no WHERE, DISTINCT, JOIN, grouping, set operation or CHECK OPTION)', v_name), 'ORA-03048');
    END IF;
    IF EXISTS (SELECT 1 FROM pg_attribute WHERE attrelid = p_view AND attnum > 0 AND NOT attisdropped
               AND NOT pg_column_is_updatable(p_view, attnum, false)) THEN
        PERFORM ebr._raise('42P17', format('editioning view %s: columns may only refer to base table columns', v_name), 'ORA-42307');
    END IF;
    SELECT count(*) INTO v_ncols FROM pg_attribute WHERE attrelid = p_view AND attnum > 0 AND NOT attisdropped;
    SELECT count(DISTINCT refobjsubid) INTO v_nrefs FROM pg_depend
    WHERE classid = 'pg_rewrite'::regclass AND objid = v_rule AND refobjid = v_table AND refobjsubid > 0;
    IF v_nrefs <> v_ncols THEN
        PERFORM ebr._raise('42P17', format('editioning view %s: duplicate column reference', v_name), 'ORA-42303');
    END IF;
    SELECT view_oid INTO v_other FROM ebr.editioning_view WHERE table_oid = v_table AND edition_name = li.edition_name AND view_oid <> p_view;
    IF v_other IS NOT NULL THEN
        PERFORM ebr._raise('42P17', format('an editioning view (%s) is already defined on this table in edition %s', v_other::regclass, li.edition_name), 'ORA-42300');
    END IF;
    RETURN v_table;
END $$;

CREATE FUNCTION ebr._register_editioning_view(p_view oid, p_read_only boolean DEFAULT false) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE
    v_table oid := ebr._validate_editioning_view(p_view);
    li record;
BEGIN
    SELECT * INTO li FROM ebr._layer_info(ebr._obj_namespace('pg_class'::regclass, p_view));
    INSERT INTO ebr.editioning_view (view_oid, schema_name, view_name, table_oid, edition_name, read_only)
    VALUES (p_view, li.schema_name, (SELECT relname FROM pg_class WHERE oid = p_view), v_table, li.edition_name, p_read_only)
    ON CONFLICT (view_oid) DO UPDATE SET table_oid = excluded.table_oid, view_name = excluded.view_name;
    IF p_read_only THEN
        PERFORM ebr._set_read_only_trigger(p_view, true);
    END IF;
END $$;

-- CREATE [OR REPLACE] EDITIONING VIEW name AS SELECT ... FROM table
CREATE PROCEDURE ebr.create_editioning_view(p_ddl text)
LANGUAGE plpgsql AS $$
BEGIN
    IF p_ddl !~* '^\s*create\s+(or\s+replace\s+)?view\s' THEN
        PERFORM ebr._raise('22023', 'create_editioning_view expects a CREATE [OR REPLACE] VIEW statement');
    END IF;
    PERFORM set_config('ebr.editioning_view', 'on', true);
    PERFORM set_config('ebr._ev_done', '', true);
    EXECUTE p_ddl;
    PERFORM set_config('ebr.editioning_view', '', true);
    IF current_setting('ebr._ev_done', true) = '' THEN
        PERFORM ebr._raise('42P17', 'the statement did not create an editioning view in an edition layer', 'ORA-42314');
    END IF;
END $$;

-- The read-only mode is an INSTEAD OF trigger that refuses DML (ORA-42399).
CREATE FUNCTION ebr._read_only_view() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    RAISE EXCEPTION USING ERRCODE = '42809', MESSAGE = format('cannot perform a DML operation on read-only editioning view %s', TG_TABLE_NAME),
        DETAIL = 'Oracle equivalent: ORA-42399';
END $$;

CREATE FUNCTION ebr._set_read_only_trigger(p_view oid, p_on boolean) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE v_prev text := current_setting('ebr.internal', true);
BEGIN
    PERFORM ebr._internal(true);
    IF EXISTS (SELECT 1 FROM pg_trigger WHERE tgrelid = p_view AND tgname = 'ebr_read_only') THEN
        EXECUTE format('DROP TRIGGER ebr_read_only ON %s', p_view::regclass);
    END IF;
    IF p_on THEN
        EXECUTE format('CREATE TRIGGER ebr_read_only INSTEAD OF INSERT OR UPDATE OR DELETE ON %s FOR EACH ROW EXECUTE FUNCTION ebr._read_only_view()', p_view::regclass);
    END IF;
    PERFORM set_config('ebr.internal', coalesce(v_prev, 'off'), true);
END $$;

-- ALTER VIEW name READ ONLY | READ WRITE (editioning views only, per edition)
CREATE PROCEDURE ebr.set_editioning_view_read_only(p_view text, p_read_only boolean)
LANGUAGE plpgsql AS $$
DECLARE
    v oid := to_regclass(p_view);
    ev ebr.editioning_view;
BEGIN
    SELECT * INTO ev FROM ebr.editioning_view WHERE view_oid = v;
    IF NOT FOUND THEN
        PERFORM ebr._raise('42809', format('%s: read only is only permitted on editioning views', p_view), 'ORA-42310');
    END IF;
    IF ev.edition_name <> ebr.current_edition() THEN
        PERFORM ebr._raise('55000', format('editioning view %s is inherited from edition %s', p_view, ev.edition_name), NULL,
            format('Actualize it first: CALL ebr.actualize(''view'', %L).', p_view));
    END IF;
    PERFORM ebr._set_read_only_trigger(v, p_read_only);
    UPDATE ebr.editioning_view SET read_only = p_read_only WHERE view_oid = v;
END $$;

-- Called from the DDL event trigger for every view statement in a layer.
-- p_replaced: a CREATE [OR REPLACE] of a view that existed before the statement.
CREATE FUNCTION ebr._on_view_ddl(p_view oid, p_replaced boolean) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
    IF coalesce(current_setting('ebr.editioning_view', true), '') = 'on' THEN
        PERFORM ebr._register_editioning_view(p_view,
            coalesce((SELECT read_only FROM ebr.editioning_view WHERE view_oid = p_view), false));
        PERFORM set_config('ebr._ev_done', 'yes', true);
    ELSIF p_replaced AND EXISTS (SELECT 1 FROM ebr.editioning_view WHERE view_oid = p_view) THEN
        -- an ordinary CREATE OR REPLACE VIEW turns an editioning view into an ordinary one (E08)
        PERFORM ebr._set_read_only_trigger(p_view, false);
        DELETE FROM ebr.editioning_view WHERE view_oid = p_view;
    END IF;
END $$;

-- DBA_EDITIONING_VIEWS_AE / DBA_EDITIONING_VIEWS
CREATE VIEW ebr.editioning_views_ae AS
SELECT ev.schema_name AS owner, c.relname AS view_name, t.relname AS table_name, ev.edition_name, ev.read_only
FROM ebr.editioning_view ev JOIN pg_class c ON c.oid = ev.view_oid JOIN pg_class t ON t.oid = ev.table_oid;

GRANT SELECT ON ebr.editioning_views_ae TO PUBLIC;

-- CREATE TRIGGER ... FORWARD | REVERSE CROSSEDITION [DISABLE]
CREATE PROCEDURE ebr.create_crossedition_trigger(p_direction text, p_ddl text, disabled boolean DEFAULT false)
LANGUAGE plpgsql AS $$
DECLARE
    v_dir text := lower(p_direction);
    v_id text;
    v ebr.trigger_version;
    v_prev text := current_setting('ebr.internal', true);
BEGIN
    IF v_dir IS NULL OR v_dir NOT IN ('forward', 'reverse') THEN
        PERFORM ebr._raise('22023', format('crossedition direction must be forward or reverse, not "%s"', p_direction));
    END IF;
    IF p_ddl !~* '^\s*create\s+(or\s+replace\s+)?(constraint\s+)?trigger\s' THEN
        PERFORM ebr._raise('22023', 'create_crossedition_trigger expects a CREATE [OR REPLACE] TRIGGER statement');
    END IF;
    PERFORM set_config('ebr.crossedition_kind', v_dir, true);
    PERFORM set_config('ebr._last_version', '', true);
    EXECUTE p_ddl;
    PERFORM set_config('ebr.crossedition_kind', '', true);
    v_id := coalesce(current_setting('ebr._last_version', true), '');
    IF v_id = '' THEN
        PERFORM ebr._raise('42809', 'crossedition triggers can only be defined on tables of a schema enabled for editions', 'ORA-42306');
    END IF;
    IF disabled THEN
        SELECT * INTO v FROM ebr.trigger_version WHERE version_id = v_id::integer;
        PERFORM ebr._internal(true);
        EXECUTE format('ALTER TABLE %s DISABLE TRIGGER %I', v.table_oid::regclass, v.physical_name);
        PERFORM set_config('ebr.internal', coalesce(v_prev, 'off'), true);
    END IF;
END $$;

-- Applies a forward crossedition trigger to rows of its table with only that trigger firing.
-- Implemented in C (pg_ebr.c): it builds its own UPDATE from the registry and the catalogs and
-- runs it with the caller's privileges. Returns {last key, rows}.
CREATE FUNCTION ebr._apply_forward(p_version integer, p_batch integer, p_after text) RETURNS text[]
LANGUAGE c VOLATILE AS 'MODULE_PATHNAME', 'ebr_apply_forward';

-- DBMS_SQL.PARSE(..., apply_crossedition_trigger => ...): run a no-op update of every row with
-- only this forward trigger firing (R-29). With batch_size, commits after each batch (the
-- procedure must then be called outside an explicit transaction block).
CREATE PROCEDURE ebr.apply_crossedition_trigger(p_table regclass, p_trigger name, batch_size integer DEFAULT NULL)
LANGUAGE plpgsql AS $$
DECLARE
    v_cur text := ebr.current_edition();
    v ebr.trigger_version;
    v_last text;
    v_n bigint;
    v_total bigint := 0;
BEGIN
    SELECT t.* INTO v FROM ebr.trigger_version t
    LEFT JOIN unnest(ebr._descendants(v_cur)) WITH ORDINALITY d(ed, i) ON d.ed = t.edition_name
    WHERE t.table_oid = p_table AND t.trigger_name = p_trigger AND t.kind = 'forward' AND NOT t.nonexistent
    ORDER BY d.i NULLS LAST LIMIT 1;
    IF NOT FOUND THEN
        PERFORM ebr._raise('42704', format('forward crossedition trigger "%s" for table %s does not exist', p_trigger, p_table), 'ORA-04080');
    END IF;
    -- apply mode is held by the C function while it runs its own UPDATE (R-29)
    LOOP
        SELECT r[1], r[2]::bigint INTO v_last, v_n
        FROM ebr._apply_forward(v.version_id, batch_size, v_last) r;
        v_total := v_total + v_n;
        EXIT WHEN batch_size IS NULL OR v_n = 0;
        COMMIT;
    END LOOP;
    RAISE NOTICE 'crossedition trigger % applied to % rows of %', p_trigger, v_total, p_table;
END $$;

-- ---------------------------------------------------------------------------------------------
-- Row triggers on editioning views (Oracle R-21, E08). PostgreSQL refuses row-level BEFORE /
-- AFTER triggers on views, so the ProcessUtility hook (pg_ebr.c) sends CREATE TRIGGER ... ON
-- <editioning view> FOR EACH ROW here. The trigger is created on the base table, executing the
-- C wrapper ebr._ev_trigger, which fires only for DML through the editioning view and converts
-- rows to the view's columns and back. It is an ordinary trigger version (editioned, per
-- edition), marked with the view's name.
-- ---------------------------------------------------------------------------------------------

-- C: for each column of an editioning view (by position), the base table column it projects.
CREATE FUNCTION ebr._ev_column_map(p_view oid) RETURNS integer[]
LANGUAGE c STABLE STRICT AS 'MODULE_PATHNAME', 'ebr_ev_column_map';

-- C trigger wrapper: arguments are the user's trigger function (regprocedure text) and then the
-- user's own trigger arguments.
CREATE FUNCTION ebr._ev_trigger() RETURNS trigger
LANGUAGE c AS 'MODULE_PATHNAME', 'ebr_ev_trigger';

CREATE FUNCTION ebr._create_ev_trigger(p_view oid, p_name name, p_before boolean, p_events integer,
                                       p_columns text[], p_function oid, p_args text[], p_replace boolean)
RETURNS void LANGUAGE plpgsql AS $$
DECLARE
    v_table regclass := (SELECT table_oid FROM ebr.editioning_view WHERE view_oid = p_view);
    v_map integer[] := ebr._ev_column_map(p_view);
    v_events text[] := '{}';
    v_cols text;
BEGIN
    IF v_table IS NULL THEN
        PERFORM ebr._raise('42809', format('%s is not an editioning view', p_view::regclass));
    END IF;
    IF (p_events & 4) <> 0 THEN v_events := v_events || 'INSERT'::text; END IF;
    IF (p_events & 16) <> 0 THEN
        IF p_columns IS NOT NULL AND cardinality(p_columns) > 0 THEN
            -- UPDATE OF view columns becomes UPDATE OF the table columns they project
            SELECT string_agg(quote_ident(ta.attname), ', ' ORDER BY va.attnum) INTO v_cols
            FROM pg_attribute va
            JOIN pg_attribute ta ON ta.attrelid = v_table AND ta.attnum = v_map[va.attnum]
            WHERE va.attrelid = p_view AND va.attname = ANY (p_columns);
            IF v_cols IS NULL OR cardinality(p_columns) <> (SELECT count(*) FROM pg_attribute WHERE attrelid = p_view AND attname = ANY (p_columns)) THEN
                PERFORM ebr._raise('42703', 'UPDATE OF names a column that is not in the editioning view');
            END IF;
            v_events := v_events || ('UPDATE OF ' || v_cols)::text;
        ELSE
            v_events := v_events || 'UPDATE'::text;
        END IF;
    END IF;
    IF (p_events & 8) <> 0 THEN v_events := v_events || 'DELETE'::text; END IF;
    IF cardinality(v_events) = 0 THEN
        PERFORM ebr._raise('0A000', 'row triggers on editioning views support INSERT, UPDATE and DELETE');
    END IF;
    EXECUTE format('CREATE %sTRIGGER %I %s %s ON %s FOR EACH ROW EXECUTE FUNCTION ebr._ev_trigger(%s)',
                   CASE WHEN p_replace THEN 'OR REPLACE ' ELSE '' END, p_name,
                   CASE WHEN p_before THEN 'BEFORE' ELSE 'AFTER' END, array_to_string(v_events, ' OR '), v_table,
                   array_to_string(ARRAY[quote_literal(p_function::regprocedure::text)]
                                   || ARRAY(SELECT quote_literal(a) FROM unnest(coalesce(p_args, '{}')) a), ', '));
    UPDATE ebr.trigger_version SET ev_view_name = (SELECT relname FROM pg_class WHERE oid = p_view)
    WHERE version_id = current_setting('ebr._last_version')::integer;
END $$;

-- The base table of an editioning view (for DROP TRIGGER name ON view).
CREATE FUNCTION ebr._ev_base_table(p_view oid) RETURNS oid
LANGUAGE sql STABLE AS $$ SELECT table_oid FROM ebr.editioning_view WHERE view_oid = p_view $$;
