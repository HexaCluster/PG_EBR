-- Event triggers: give native DDL the EBR behaviour (architecture page, "Event trigger pipeline").
-- Every function returns immediately while pg_ebr runs its own DDL (ebr.internal = on).
-- Implemented in C (ebr_ddl.c).

CREATE FUNCTION ebr._on_ddl_start() RETURNS event_trigger
LANGUAGE c AS 'MODULE_PATHNAME', 'ebr_on_ddl_start';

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
