-- Editioned objects: classification, non-existent markers, actualization, per-edition drop,
-- the ORA-38818 dependency rule and privileges carried to new versions. Implemented in C
-- (ebr_objects.c). The event trigger functions that drive all of this are in
-- 90_event_triggers.sql.

-- ---------------------------------------------------------------------------------------------
-- NONEDITIONABLE objects (R-09, D-033): one object for every edition, kept in the base schema.
-- Identified by name (not OID), so the rows survive dump and restore unchanged. Triggers carry
-- their table's name.
-- ---------------------------------------------------------------------------------------------
CREATE TABLE ebr.noneditionable (
    schema_name  name NOT NULL,
    object_class text NOT NULL CHECK (object_class IN ('proc', 'rel', 'type', 'trigger')),
    object_kind  text NOT NULL,
    object_name  name NOT NULL,
    argtypes     text NOT NULL DEFAULT '',
    table_name   name NOT NULL DEFAULT '',
    PRIMARY KEY (schema_name, object_class, object_name, argtypes, table_name)
);
GRANT SELECT ON ebr.noneditionable TO PUBLIC;

-- ALTER FUNCTION | PROCEDURE | VIEW | TYPE name EDITIONABLE | NONEDITIONABLE: only on schemas that
-- are not enabled for editions; enabling them later honours it (E02). ORA-38825 otherwise.
CREATE PROCEDURE ebr.alter_editionable(p_kind text, p_name text, p_editionable boolean)
LANGUAGE c AS 'MODULE_PATHNAME', 'ebr_alter_editionable';

-- ---------------------------------------------------------------------------------------------
-- Classification
-- ---------------------------------------------------------------------------------------------

-- Kind of a catalog object: view, table, sequence, materialized view, foreign table, index,
-- function, procedure, aggregate, type, trigger, or other.
CREATE FUNCTION ebr._obj_kind(p_classid oid, p_objid oid) RETURNS text
LANGUAGE c STABLE AS 'MODULE_PATHNAME', 'ebr_obj_kind_sql';

-- The editionable-type name a kind belongs to (aggregates are functions).
CREATE FUNCTION ebr._kind_type(p_kind text) RETURNS text
LANGUAGE c IMMUTABLE AS 'MODULE_PATHNAME', 'ebr_kind_type_sql';

CREATE FUNCTION ebr._obj_namespace(p_classid oid, p_objid oid) RETURNS name
LANGUAGE c STABLE AS 'MODULE_PATHNAME', 'ebr_obj_namespace_sql';

CREATE FUNCTION ebr._editionable_types(p_schema name) RETURNS text[]
LANGUAGE c STABLE AS 'MODULE_PATHNAME', 'ebr_editionable_types_sql';

-- Is this object editioned? Array types count as their element type; the row type of a
-- relation counts as the relation.
CREATE FUNCTION ebr._is_editioned(p_classid oid, p_objid oid) RETURNS boolean
LANGUAGE c STABLE AS 'MODULE_PATHNAME', 'ebr_is_editioned_sql';

-- ---------------------------------------------------------------------------------------------
-- Identity of an object within a layer, and the version visible in an edition
-- ---------------------------------------------------------------------------------------------

CREATE FUNCTION ebr._argtypes(p_proc oid) RETURNS text
LANGUAGE c STABLE AS 'MODULE_PATHNAME', 'ebr_argtypes_sql';

-- Canonical, search_path-independent type rendering used by marker identity.
CREATE FUNCTION ebr._format_type(p_type oid) RETURNS text
LANGUAGE c IMMUTABLE AS 'MODULE_PATHNAME', 'ebr_format_type_sql';

-- Find, in one layer, the object with the given class, name and argument types.
CREATE FUNCTION ebr._find_in_layer(p_layer name, p_class text, p_name name, p_argtypes text) RETURNS oid
LANGUAGE c STABLE AS 'MODULE_PATHNAME', 'ebr_find_in_layer_sql';

CREATE FUNCTION ebr._class_oid(p_class text) RETURNS oid
LANGUAGE c IMMUTABLE AS 'MODULE_PATHNAME', 'ebr_class_oid_sql';

CREATE FUNCTION ebr._is_marker(p_classid oid, p_objid oid) RETURNS boolean
LANGUAGE c STABLE AS 'MODULE_PATHNAME', 'ebr_is_marker_sql';

-- The nearest version of (schema, class, name, argtypes) in the given editions (nearest first).
-- Returns NULLs when there is none or when the nearest one is a non-existent marker.
CREATE FUNCTION ebr._visible_version(p_schema name, p_class text, p_name name, p_argtypes text,
                                     p_editions text[], OUT objid oid, OUT edition_name text)
LANGUAGE c STABLE AS 'MODULE_PATHNAME', 'ebr_visible_version_sql';

-- (class, name, argtypes) of an existing object.
CREATE FUNCTION ebr._identity(p_classid oid, p_objid oid, OUT obj_class text, OUT obj_name name, OUT argtypes text)
LANGUAGE c STABLE AS 'MODULE_PATHNAME', 'ebr_identity_sql';

-- The version that a new object in a layer covers: nearest visible version in the ancestors.
CREATE FUNCTION ebr._covered_version(p_classid oid, p_objid oid, OUT objid oid, OUT edition_name text)
LANGUAGE c STABLE AS 'MODULE_PATHNAME', 'ebr_covered_version_sql';

-- ---------------------------------------------------------------------------------------------
-- Non-existent markers
-- ---------------------------------------------------------------------------------------------

-- Bodies of the view markers: they raise when the view is read.
CREATE FUNCTION ebr._nonexistent_relation(p_name text, p_edition text) RETURNS SETOF integer
LANGUAGE c VOLATILE AS 'MODULE_PATHNAME', 'ebr_nonexistent_relation';

CREATE FUNCTION ebr._invalid_relation(p_name text, p_edition text, p_message text) RETURNS SETOF integer
LANGUAGE c VOLATILE AS 'MODULE_PATHNAME', 'ebr_invalid_relation';

-- Create (or re-create) the marker object for a registry row and record its oid.
CREATE FUNCTION ebr._create_marker(p_marker integer) RETURNS void
LANGUAGE c VOLATILE AS 'MODULE_PATHNAME', 'ebr_create_marker_sql';

-- Register and create a marker covering object (p_classid, p_objid) in the current edition's
-- layer of its schema. p_objid is the covered (ancestor) version, used for kind and result type.
CREATE FUNCTION ebr._add_marker(p_schema name, p_edition text, p_classid oid, p_objid oid,
                                p_status text DEFAULT 'dropped', p_message text DEFAULT NULL) RETURNS void
LANGUAGE c VOLATILE AS 'MODULE_PATHNAME', 'ebr_add_marker_sql';

-- ---------------------------------------------------------------------------------------------
-- Rendering definitions (for actualization and for re-binding dependents, D-009)
-- ---------------------------------------------------------------------------------------------

-- Evaluate a definition under the search_path of an edition, so that names that resolve the
-- same way print unqualified. Returns the previous search_path so the caller can restore it.
CREATE FUNCTION ebr._push_path(p_edition text, p_home name) RETURNS text
LANGUAGE c VOLATILE AS 'MODULE_PATHNAME', 'ebr_push_path_sql';

CREATE FUNCTION ebr._pop_path(p_prev text) RETURNS void
LANGUAGE c VOLATILE AS 'MODULE_PATHNAME', 'ebr_pop_path_sql';

-- CREATE [OR REPLACE] statement that re-creates object (p_classid, p_objid) in schema p_target,
-- rendered as seen from edition p_render_edition.
CREATE FUNCTION ebr._definition_sql(p_classid oid, p_objid oid, p_target name, p_render_edition text,
                                    p_replace boolean DEFAULT false) RETURNS text
LANGUAGE c VOLATILE AS 'MODULE_PATHNAME', 'ebr_definition_sql_sql';

-- Resolve (kind, name) under the session search_path.
CREATE FUNCTION ebr._resolve(p_kind text, p_name text, OUT classid oid, OUT objid oid)
LANGUAGE c STABLE AS 'MODULE_PATHNAME', 'ebr_resolve_sql';

-- ALTER ... COMPILE in a child edition: copy an inherited object into the current edition.
CREATE PROCEDURE ebr.actualize(p_kind text, p_name text)
LANGUAGE c AS 'MODULE_PATHNAME', 'ebr_actualize';

-- DROP of an inherited object: make it non-existent in the current edition (and below).
CREATE PROCEDURE ebr.drop_object(p_kind text, p_name text)
LANGUAGE c AS 'MODULE_PATHNAME', 'ebr_drop_object';

-- ---------------------------------------------------------------------------------------------
-- ORA-38818: non-editioned objects may not depend on editioned ones
-- ---------------------------------------------------------------------------------------------

-- First editioned object that a non-editioned relation (table, matview, index, foreign table)
-- depends on, through its columns, defaults, constraints, indexes or rewrite rules.
CREATE FUNCTION ebr._editioned_dependency(p_relid oid) RETURNS text
LANGUAGE c STABLE AS 'MODULE_PATHNAME', 'ebr_editioned_dependency_sql';

CREATE FUNCTION ebr._check_noneditioned(p_relid oid) RETURNS void
LANGUAGE c VOLATILE AS 'MODULE_PATHNAME', 'ebr_check_noneditioned';

-- R-17 / PLS-00754: a SQL-standard function or procedure that is not editioned may not use
-- editioned objects (argument and result types included). Late-bound bodies are allowed, as
-- Oracle allows dynamic SQL.
CREATE FUNCTION ebr._check_noneditioned_proc(p_proc oid) RETURNS void
LANGUAGE c VOLATILE AS 'MODULE_PATHNAME', 'ebr_check_noneditioned_proc';

-- For enable_editions: the first non-editioned relation anywhere that depends on an object of
-- p_schema that is (now) editioned.
CREATE FUNCTION ebr._first_violation(p_schema name) RETURNS text
LANGUAGE c STABLE AS 'MODULE_PATHNAME', 'ebr_first_violation_sql';

-- ---------------------------------------------------------------------------------------------
-- Privileges carried over to a new version (OBJ-07)
-- ---------------------------------------------------------------------------------------------

CREATE FUNCTION ebr._acl_target(p_classid oid, p_objid oid) RETURNS text
LANGUAGE c STABLE AS 'MODULE_PATHNAME', 'ebr_acl_target_sql';

CREATE FUNCTION ebr._acl_of(p_classid oid, p_objid oid) RETURNS aclitem[]
LANGUAGE c STABLE AS 'MODULE_PATHNAME', 'ebr_acl_of_sql';

CREATE FUNCTION ebr._owner_of(p_classid oid, p_objid oid) RETURNS oid
LANGUAGE c STABLE AS 'MODULE_PATHNAME', 'ebr_owner_of_sql';

-- Make the grants on p_to match the grants on p_from (owners' own entries excluded).
CREATE FUNCTION ebr._copy_acl(p_classid oid, p_from oid, p_to oid) RETURNS void
LANGUAGE c VOLATILE AS 'MODULE_PATHNAME', 'ebr_copy_acl_sql';

-- Make every backend re-plan cached plans that used an object version (C, pg_ebr.c; L-21).
-- Recorded here, sent by _flush_plan_invalidations at the end of pg_ebr's processing.
CREATE FUNCTION ebr._invalidate_plans(p_classid oid, p_objid oid) RETURNS void
LANGUAGE c VOLATILE STRICT AS 'MODULE_PATHNAME', 'ebr_invalidate_plans';
CREATE FUNCTION ebr._flush_plan_invalidations() RETURNS void
LANGUAGE c VOLATILE AS 'MODULE_PATHNAME', 'ebr_flush_plan_invalidations';

-- Called for a new object in a layer that covers an ancestor version: plans, grants, editioning
-- view registration, then re-binding of dependents (60_dependents.sql).
CREATE FUNCTION ebr._on_new_version(p_classid oid, p_objid oid) RETURNS void
LANGUAGE c VOLATILE AS 'MODULE_PATHNAME', 'ebr_on_new_version_sql';
