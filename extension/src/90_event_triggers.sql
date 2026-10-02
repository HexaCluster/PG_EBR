-- Event triggers: give native DDL the EBR behaviour (architecture page, "Event trigger pipeline").
-- Every function returns immediately while pg_ebr runs its own DDL (ebr.internal = on).
-- Implemented in C (ebr_ddl.c).

-- Snapshot of the objects in all child layers, as ",<class><oid>@<nspoid>," entries. Used at
-- ddl_command_end to tell new objects from replaced ones and to catch ALTER ... SET SCHEMA.
CREATE FUNCTION ebr._layer_snapshot() RETURNS text
LANGUAGE c STABLE AS 'MODULE_PATHNAME', 'ebr_layer_snapshot';

CREATE FUNCTION ebr._class_letter(p_classid oid) RETURNS text
LANGUAGE c IMMUTABLE AS 'MODULE_PATHNAME', 'ebr_class_letter';

CREATE FUNCTION ebr._on_ddl_start() RETURNS event_trigger
LANGUAGE c AS 'MODULE_PATHNAME', 'ebr_on_ddl_start';

-- Put back lifted markers that the statement did not replace.
CREATE FUNCTION ebr._restore_lifted() RETURNS void
LANGUAGE c VOLATILE AS 'MODULE_PATHNAME', 'ebr_restore_lifted';

-- Move a non-editioned object created in a child layer to its base schema (D-007).
CREATE FUNCTION ebr._relocate(p_classid oid, p_objid oid, p_kind text, p_base name) RETURNS void
LANGUAGE c VOLATILE AS 'MODULE_PATHNAME', 'ebr_relocate';

CREATE FUNCTION ebr._on_ddl_end() RETURNS event_trigger
LANGUAGE c AS 'MODULE_PATHNAME', 'ebr_on_ddl_end';

CREATE FUNCTION ebr._on_sql_drop() RETURNS event_trigger
LANGUAGE c AS 'MODULE_PATHNAME', 'ebr_on_sql_drop';

-- CREATE NONEDITIONABLE FUNCTION | PROCEDURE | VIEW | TYPE | TRIGGER ... (R-09, D-033)
CREATE PROCEDURE ebr.create_noneditionable(p_ddl text)
LANGUAGE c AS 'MODULE_PATHNAME', 'ebr_create_noneditionable';

CREATE EVENT TRIGGER ebr_ddl_start ON ddl_command_start EXECUTE FUNCTION ebr._on_ddl_start();
CREATE EVENT TRIGGER ebr_ddl_end ON ddl_command_end EXECUTE FUNCTION ebr._on_ddl_end();
CREATE EVENT TRIGGER ebr_sql_drop ON sql_drop EXECUTE FUNCTION ebr._on_sql_drop();
