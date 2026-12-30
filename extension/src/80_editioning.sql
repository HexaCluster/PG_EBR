-- Editioning views (EV-01, EV-02, Oracle E08) and the crossedition trigger commands (XT-01..04,
-- Oracle E09). Oracle keywords with no PostgreSQL equivalent are expressed by wrapping the native
-- statement (D-011). Implemented in C (ebr_triggers.c); tables and views stay SQL.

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
LANGUAGE c VOLATILE AS 'MODULE_PATHNAME', 'ebr_validate_editioning_view_sql';

CREATE FUNCTION ebr._register_editioning_view(p_view oid, p_read_only boolean DEFAULT false) RETURNS void
LANGUAGE c VOLATILE AS 'MODULE_PATHNAME', 'ebr_register_editioning_view_sql';

-- CREATE [OR REPLACE] EDITIONING VIEW name AS SELECT ... FROM table
CREATE PROCEDURE ebr.create_editioning_view(p_ddl text)
LANGUAGE c AS 'MODULE_PATHNAME', 'ebr_create_editioning_view';

-- The read-only mode is an INSTEAD OF trigger that refuses DML (ORA-42399).
CREATE FUNCTION ebr._read_only_view() RETURNS trigger
LANGUAGE c AS 'MODULE_PATHNAME', 'ebr_read_only_view';

CREATE FUNCTION ebr._set_read_only_trigger(p_view oid, p_on boolean) RETURNS void
LANGUAGE c VOLATILE AS 'MODULE_PATHNAME', 'ebr_set_read_only_trigger_sql';

-- ALTER VIEW name READ ONLY | READ WRITE (editioning views only, per edition)
CREATE PROCEDURE ebr.set_editioning_view_read_only(p_view text, p_read_only boolean)
LANGUAGE c AS 'MODULE_PATHNAME', 'ebr_set_editioning_view_read_only';

-- Called from the DDL event trigger for every view statement in a layer.
-- p_replaced: a CREATE [OR REPLACE] of a view that existed before the statement.
CREATE FUNCTION ebr._on_view_ddl(p_view oid, p_replaced boolean) RETURNS void
LANGUAGE c VOLATILE AS 'MODULE_PATHNAME', 'ebr_on_view_ddl';

-- DBA_EDITIONING_VIEWS_AE / DBA_EDITIONING_VIEWS
CREATE VIEW ebr.editioning_views_ae AS
SELECT ev.schema_name AS owner, c.relname AS view_name, t.relname AS table_name, ev.edition_name, ev.read_only
FROM ebr.editioning_view ev JOIN pg_class c ON c.oid = ev.view_oid JOIN pg_class t ON t.oid = ev.table_oid;

GRANT SELECT ON ebr.editioning_views_ae TO PUBLIC;

-- CREATE TRIGGER ... FORWARD | REVERSE CROSSEDITION [DISABLE] [FOLLOWS t, ... | PRECEDES t, ...]
CREATE PROCEDURE ebr.create_crossedition_trigger(p_direction text, p_ddl text, disabled boolean DEFAULT false,
                                                 follows text DEFAULT NULL, precedes text DEFAULT NULL)
LANGUAGE c AS 'MODULE_PATHNAME', 'ebr_create_crossedition_trigger';

-- CREATE TRIGGER ... FOLLOWS t, ... (regular editioned triggers; PRECEDES is refused, ORA-25025)
CREATE PROCEDURE ebr.create_trigger(p_ddl text, follows text DEFAULT NULL, precedes text DEFAULT NULL)
LANGUAGE c AS 'MODULE_PATHNAME', 'ebr_create_trigger';

-- Applies a forward crossedition trigger to rows of its table with only that trigger firing.
-- Implemented in C (pg_ebr.c): it builds its own UPDATE from the registry and the catalogs and
-- runs it with the caller's privileges. Returns {last key, rows}.
CREATE FUNCTION ebr._apply_forward(p_version integer, p_batch integer, p_after text) RETURNS text[]
LANGUAGE c VOLATILE AS 'MODULE_PATHNAME', 'ebr_apply_forward';

-- DBMS_SQL.PARSE(..., apply_crossedition_trigger => ...): run a no-op update of every row with
-- only this forward trigger firing (R-29). With batch_size, commits after each batch (the
-- procedure must then be called outside an explicit transaction block).
CREATE PROCEDURE ebr.apply_crossedition_trigger(p_table regclass, p_trigger name, batch_size integer DEFAULT NULL)
LANGUAGE c AS 'MODULE_PATHNAME', 'ebr_apply_crossedition_trigger';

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
RETURNS void LANGUAGE c VOLATILE AS 'MODULE_PATHNAME', 'ebr_create_ev_trigger';

-- The base table of an editioning view (for DROP TRIGGER name ON view).
CREATE FUNCTION ebr._ev_base_table(p_view oid) RETURNS oid
LANGUAGE c STABLE AS 'MODULE_PATHNAME', 'ebr_ev_base_table';
