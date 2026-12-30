-- Editioned triggers (M7) and crossedition triggers (M8), D-010, D-015. Implemented in C
-- (ebr_triggers.c); the registry table and the dictionary view stay SQL.
-- A trigger lives on a table, which is not editioned, so each edition's version of logical
-- trigger T is a physical trigger on the table with the condition WHEN (ebr.trigger_fires(id)).
-- Physical names order the firing the way Oracle does (R-26), because PostgreSQL fires triggers
-- of the same timing in name order:
--   regular   T$edition                        (letters sort before "~")
--   forward   ~xf<edition id>_T$edition        ascending edition id: nearest descendant first
--   reverse   ~xr<9999 - edition id>_T$edition descending edition id: session edition up to root

CREATE TABLE ebr.trigger_version (
    version_id    integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY CHECK (version_id > 0),
    table_oid     regclass NOT NULL,   -- regclass: pg_dump saves it as a name (NFR-02)
    schema_name   name NOT NULL,
    table_name    name NOT NULL,
    trigger_name  name NOT NULL,
    edition_name  text NOT NULL REFERENCES ebr.edition ON DELETE CASCADE,
    kind          text NOT NULL DEFAULT 'regular' CHECK (kind IN ('regular', 'forward', 'reverse')),
    physical_name name,
    trigger_oid   oid,
    nonexistent   boolean NOT NULL DEFAULT false,
    ev_view_name  name,                -- set for row triggers declared on an editioning view (R-21)
    -- FOLLOWS / PRECEDES (R-26, D-032): the sort key in the physical name and what it refers to
    order_key     text,
    ordering      text CHECK (ordering IN ('FOLLOWS', 'PRECEDES')),
    referenced    name[],
    UNIQUE (table_oid, trigger_name, edition_name)
);
CREATE INDEX trigger_version_lookup ON ebr.trigger_version (table_oid, trigger_name);
GRANT SELECT ON ebr.trigger_version TO PUBLIC;

CREATE FUNCTION ebr._physical_trigger_name(p_name name, p_edition text, p_kind text) RETURNS name
LANGUAGE c STABLE AS 'MODULE_PATHNAME', 'ebr_physical_trigger_name_sql';

-- The session's edition chain, nearest first.
CREATE FUNCTION ebr._session_chain() RETURNS text[]
LANGUAGE c STABLE AS 'MODULE_PATHNAME', 'ebr_session_chain_sql';

-- Does trigger version p_version fire for the current statement? (R-19, R-25, R-28, R-29)
-- Implemented in C (pg_ebr.c) from a per-backend cache of the registry; the crossedition context
-- and apply mode are held in the library, never in session settings.
CREATE FUNCTION ebr.trigger_fires(p_version integer) RETURNS boolean
LANGUAGE c STABLE STRICT AS 'MODULE_PATHNAME', 'ebr_trigger_fires';

-- Turn the definition of physical trigger p_trigger into the definition of version p_version:
-- new physical name, dispatch condition added in front of any user WHEN condition.
CREATE FUNCTION ebr._versioned_triggerdef(p_trigger oid, p_physical name, p_version integer) RETURNS text
LANGUAGE c STABLE AS 'MODULE_PATHNAME', 'ebr_versioned_triggerdef_sql';

-- Crossedition trigger bodies run in the trigger's edition (R-27): their function is pinned with
-- SET search_path.  This is an internal entry point; the C caller invokes it directly and only
-- the function owner (or a superuser) is authorized to change the function's global settings.
CREATE FUNCTION ebr._pin_crossedition_function(p_function oid, p_edition text, p_kind text, p_schema name) RETURNS void
LANGUAGE c SET search_path = pg_catalog, pg_temp AS 'MODULE_PATHNAME', 'ebr_pin_crossedition_function';

-- Make physical trigger p_trigger (just created by the user, or pre-existing) the p_kind
-- version of its logical trigger in p_edition.
CREATE FUNCTION ebr._version_trigger(p_trigger oid, p_edition text, p_kind text, p_replace boolean,
                                     p_logical name DEFAULT NULL) RETURNS integer
LANGUAGE c VOLATILE AS 'MODULE_PATHNAME', 'ebr_version_trigger_sql';

-- Re-apply the crossedition pinning after CREATE OR REPLACE of a crossedition trigger function
-- (CREATE OR REPLACE resets a function's SET clauses).
CREATE FUNCTION ebr._repin_crossedition(p_function oid) RETURNS void
LANGUAGE c VOLATILE AS 'MODULE_PATHNAME', 'ebr_repin_crossedition';

-- Is this table's schema enabled with editioned triggers?
CREATE FUNCTION ebr._table_has_editioned_triggers(p_table oid) RETURNS boolean
LANGUAGE c STABLE AS 'MODULE_PATHNAME', 'ebr_table_has_editioned_triggers_sql';

CREATE FUNCTION ebr._on_trigger_ddl(p_tag text, p_trigger oid) RETURNS void
LANGUAGE c VOLATILE AS 'MODULE_PATHNAME', 'ebr_on_trigger_ddl';

-- Is there a regular version of (table, trigger) visible from the parent of p_edition?
CREATE FUNCTION ebr._ancestor_trigger_visible(p_table oid, p_trigger name, p_edition text) RETURNS boolean
LANGUAGE c STABLE AS 'MODULE_PATHNAME', 'ebr_ancestor_trigger_visible_sql';

-- After the physical trigger of a version in the current edition is gone: leave a NON-EXISTENT
-- version when an ancestor version would otherwise show through (R-14), else forget it.
CREATE FUNCTION ebr._forget_version(p_version integer) RETURNS void
LANGUAGE c VOLATILE AS 'MODULE_PATHNAME', 'ebr_forget_version_sql';

CREATE FUNCTION ebr._on_trigger_drop(p_trigger oid) RETURNS void
LANGUAGE c VOLATILE AS 'MODULE_PATHNAME', 'ebr_on_trigger_drop';

-- DROP TRIGGER name ON table, per edition (E06 6.4).
CREATE PROCEDURE ebr.drop_trigger(p_trigger name, p_table regclass)
LANGUAGE c AS 'MODULE_PATHNAME', 'ebr_drop_trigger';

-- ALTER TRIGGER name ENABLE | DISABLE, for the version the current edition sees. An inherited
-- version is actualized first, as Oracle does (R-12).
CREATE PROCEDURE ebr.set_trigger_enabled(p_trigger name, p_table regclass, p_enabled boolean)
LANGUAGE c AS 'MODULE_PATHNAME', 'ebr_set_trigger_enabled';

-- Copy a regular trigger version so that it runs the new version of its function (dependent
-- rebinding for triggers, see 60_dependents.sql). In place when p_edition is the version's own.
CREATE FUNCTION ebr._rebind_trigger(p_version integer, p_edition text, p_render_edition text) RETURNS void
LANGUAGE c VOLATILE AS 'MODULE_PATHNAME', 'ebr_rebind_trigger_sql';

-- Existing triggers of a newly enabled schema become root versions.
CREATE FUNCTION ebr._after_enable(p_schema name) RETURNS void
LANGUAGE c VOLATILE AS 'MODULE_PATHNAME', 'ebr_after_enable';

CREATE FUNCTION ebr._before_drop_edition(p_edition text) RETURNS void
LANGUAGE c VOLATILE AS 'MODULE_PATHNAME', 'ebr_before_drop_edition';

-- DBA_TRIGGERS across editions, with the crossedition attribute.
CREATE VIEW ebr.triggers_ae AS
SELECT tv.schema_name AS owner,
       coalesce(c.relname, tv.table_name) AS table_name,
       tv.trigger_name,
       tv.edition_name,
       CASE tv.kind WHEN 'regular' THEN 'NO' ELSE upper(tv.kind) END AS crossedition,
       CASE WHEN tv.nonexistent THEN 'NON-EXISTENT' WHEN tg.tgenabled = 'D' THEN 'DISABLED' ELSE 'ENABLED' END AS status,
       tv.physical_name,
       tv.version_id,
       tv.ev_view_name AS editioning_view
FROM ebr.trigger_version tv
LEFT JOIN pg_trigger tg ON tg.oid = tv.trigger_oid
LEFT JOIN pg_class c ON c.oid = tv.table_oid;

GRANT SELECT ON ebr.triggers_ae TO PUBLIC;

-- USER_TRIGGER_ORDERING across editions.
CREATE VIEW ebr.trigger_ordering AS
SELECT tv.schema_name AS owner,
       coalesce(c.relname, tv.table_name) AS table_name,
       tv.trigger_name,
       tv.edition_name,
       r.ref AS referenced_trigger_name,
       tv.ordering AS ordering_type
FROM ebr.trigger_version tv
CROSS JOIN LATERAL unnest(tv.referenced) AS r(ref)
LEFT JOIN pg_class c ON c.oid = tv.table_oid
WHERE NOT tv.nonexistent;

GRANT SELECT ON ebr.trigger_ordering TO PUBLIC;
