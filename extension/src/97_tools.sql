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

-- The trigger version the current edition sees for (table, logical name): its physical name, or
-- NULL when the name is not an editioned trigger visible here.
CREATE FUNCTION ebr._visible_trigger(p_table regclass, p_trigger name) RETURNS ebr.trigger_version
LANGUAGE c STABLE AS 'MODULE_PATHNAME', 'ebr_visible_trigger';

CREATE FUNCTION ebr._is_registered_trigger(p_table regclass, p_trigger name) RETURNS boolean
LANGUAGE c STABLE AS 'MODULE_PATHNAME', 'ebr_is_registered_trigger';

-- The ProcessUtility hook calls these routines directly in C.

