-- Dependent actualization (M6, D-009), implemented in C (ebr_objects.c). PostgreSQL binds views
-- and SQL-standard function bodies (BEGIN ATOMIC) to object OIDs when they are created, so when
-- an object Y is covered by a new version X in edition E, the early-bound dependents of Y must be
-- re-created to bind to X:
--   * a dependent visible in E but actual in an ancestor is actualized into E;
--   * a dependent actual in E or a descendant of E is re-created in place (same OID).
-- Definitions are rendered under the search_path of Y's edition, where Y prints unqualified and
-- every other reference that must keep its binding prints qualified, then executed under the
-- search_path of the edition that will own the result. A dependent that cannot be re-bound is
-- kept (in place) or marked invalid (in the new edition), each attempt in a subtransaction.

-- Early-bound editioned dependents of an object: views (through their rewrite rule) and
-- functions with a SQL-standard body.
CREATE FUNCTION ebr._early_bound_dependents(p_classid oid, p_objid oid)
RETURNS TABLE (classid oid, objid oid)
LANGUAGE c STABLE AS 'MODULE_PATHNAME', 'ebr_early_bound_dependents_sql';

-- Run pg_ebr's own DDL under an edition's search_path, without event trigger processing.
CREATE FUNCTION ebr._exec_in_edition(p_sql text, p_edition text, p_home name) RETURNS void
LANGUAGE c VOLATILE AS 'MODULE_PATHNAME', 'ebr_exec_in_edition_sql';

CREATE FUNCTION ebr._rebind_dependents(p_classid oid, p_old oid, p_new oid) RETURNS void
LANGUAGE c VOLATILE AS 'MODULE_PATHNAME', 'ebr_rebind_dependents_sql';
