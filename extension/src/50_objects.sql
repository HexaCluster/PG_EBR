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

CREATE FUNCTION ebr._obj_namespace(p_classid oid, p_objid oid) RETURNS name
LANGUAGE c STABLE AS 'MODULE_PATHNAME', 'ebr_obj_namespace_sql';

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

-- ---------------------------------------------------------------------------------------------
-- Non-existent markers
-- ---------------------------------------------------------------------------------------------

-- Bodies of the view markers: they raise when the view is read.
CREATE FUNCTION ebr._nonexistent_relation(p_name text, p_edition text) RETURNS SETOF integer
LANGUAGE c VOLATILE AS 'MODULE_PATHNAME', 'ebr_nonexistent_relation';

CREATE FUNCTION ebr._invalid_relation(p_name text, p_edition text, p_message text) RETURNS SETOF integer
LANGUAGE c VOLATILE AS 'MODULE_PATHNAME', 'ebr_invalid_relation';

-- ---------------------------------------------------------------------------------------------
-- Rendering definitions (for actualization and for re-binding dependents, D-009)
-- ---------------------------------------------------------------------------------------------

-- ALTER ... COMPILE in a child edition: copy an inherited object into the current edition.
CREATE PROCEDURE ebr.actualize(p_kind text, p_name text)
LANGUAGE c AS 'MODULE_PATHNAME', 'ebr_actualize';

-- DROP of an inherited object: make it non-existent in the current edition (and below).
CREATE PROCEDURE ebr.drop_object(p_kind text, p_name text)
LANGUAGE c AS 'MODULE_PATHNAME', 'ebr_drop_object';

-- ---------------------------------------------------------------------------------------------
-- ORA-38818: non-editioned objects may not depend on editioned ones
-- ---------------------------------------------------------------------------------------------

-- ---------------------------------------------------------------------------------------------
-- Privileges carried over to a new version (OBJ-07)
-- ---------------------------------------------------------------------------------------------

