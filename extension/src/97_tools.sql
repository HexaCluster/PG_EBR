-- Tools: lint (risks R-01, R-02) and uninstall preparation (NFR-02).

-- Code that silently bypasses editions:
--   * a late-bound body that names an editioned object with its schema (hr.f): the schema always
--     means the root edition's layer (limitation L-01);
--   * a function with its own search_path, which ignores the session edition (R-02).
-- Crossedition trigger functions, which pg_ebr pins on purpose (R-27), are not reported.
CREATE FUNCTION ebr.lint() RETURNS TABLE (object text, issue text)
LANGUAGE c STABLE AS 'MODULE_PATHNAME', 'ebr_lint';

-- Prepare DROP EXTENSION pg_ebr: keep the default edition's behaviour with plain PostgreSQL.
-- Each logical trigger visible in the default edition becomes a plain trigger under its own name;
-- other trigger versions, crossedition triggers, read-only guards and markers are removed.
-- Layer schemas, their objects and search_path defaults are kept.
CREATE PROCEDURE ebr.prepare_uninstall()
LANGUAGE c AS 'MODULE_PATHNAME', 'ebr_prepare_uninstall';
REVOKE EXECUTE ON PROCEDURE ebr.prepare_uninstall() FROM PUBLIC;

-- ---------------------------------------------------------------------------------------------
-- Helpers for the hooks in pg_ebr.c (ebr.hooks, D-024).
-- They are SQL-callable (C since D-029), so the hook only routes and every decision stays
-- testable from SQL.
-- ---------------------------------------------------------------------------------------------

-- Oracle R-12: ALTER / COMMENT / GRANT / OWNER TO on an inherited object first gives the current
-- edition its own copy. Returns true when a copy was made.
CREATE FUNCTION ebr._actualize_if_inherited(p_classid oid, p_objid oid) RETURNS boolean
LANGUAGE c VOLATILE AS 'MODULE_PATHNAME', 'ebr_actualize_if_inherited';

-- A schema-qualified GRANT / REVOKE names one particular version; refuse it when that version
-- belongs to another edition than the session's (the change would leak into that edition).
CREATE FUNCTION ebr._guard_qualified_change(p_classid oid, p_objid oid) RETURNS void
LANGUAGE c VOLATILE AS 'MODULE_PATHNAME', 'ebr_guard_qualified_change';

-- The trigger version the current edition sees for (table, logical name): its physical name, or
-- NULL when the name is not an editioned trigger visible here.
CREATE FUNCTION ebr._visible_trigger(p_table regclass, p_trigger name) RETURNS ebr.trigger_version
LANGUAGE c STABLE AS 'MODULE_PATHNAME', 'ebr_visible_trigger';

CREATE FUNCTION ebr._is_registered_trigger(p_table regclass, p_trigger name) RETURNS boolean
LANGUAGE c STABLE AS 'MODULE_PATHNAME', 'ebr_is_registered_trigger';

-- For ALTER TABLE ... ENABLE / DISABLE TRIGGER name: the physical trigger of the current edition,
-- actualizing an inherited regular version first (Oracle R-12, E06 6.5).
CREATE FUNCTION ebr._trigger_for_alter(p_table regclass, p_trigger name) RETURNS name
LANGUAGE c VOLATILE AS 'MODULE_PATHNAME', 'ebr_trigger_for_alter';

-- For the post_parse_analyze hook: the version of an editioned object that the current
-- edition sees, for a reference that resolved to the root version in a base schema (a
-- schema-qualified name, Oracle R-10). Returns the same oid when nothing else applies, and NULL
-- when the object does not exist in the current edition (dropped there).
CREATE FUNCTION ebr._visible_version_oid(p_classid oid, p_objid oid) RETURNS oid
LANGUAGE c STABLE AS 'MODULE_PATHNAME', 'ebr_visible_version_oid';

-- Base schemas of editions-enabled schemas (where root versions live), for the hook's pre-check.
CREATE FUNCTION ebr._base_schema_oids() RETURNS oid[]
LANGUAGE c STABLE AS 'MODULE_PATHNAME', 'ebr_base_schema_oids';

-- The ProcessUtility hook calls these routines directly in C.
REVOKE EXECUTE ON FUNCTION
    ebr._actualize_if_inherited(oid, oid),
    ebr._guard_qualified_change(oid, oid),
    ebr._trigger_for_alter(regclass, name)
FROM PUBLIC;
