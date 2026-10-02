-- OBJ-04: with the hooks off, ALTER / COMMENT on an inherited object is refused by the event
-- triggers (the safety net under the hooks; with the hooks on they actualize, see 64).
\i test/reset.sql
SET ebr.hooks = off;
CREATE SCHEMA hr;
CALL ebr.enable_editions('hr');
CALL ebr.set_edition('ora$base');
CREATE FUNCTION f() RETURNS text LANGUAGE sql AS $$ SELECT 'base' $$;
CREATE VIEW v AS SELECT 1 AS x;
CALL ebr.create_edition('v2');
CALL ebr.set_edition('v2');
SELECT ebr_test.err($$ALTER FUNCTION f() STABLE$$, '55000', 'alter inherited function refused', 'belongs to edition ora$base');
SELECT ebr_test.err($$COMMENT ON FUNCTION f() IS 'x'$$, '55000', 'comment on inherited function refused');
SELECT ebr_test.err($$ALTER VIEW v RENAME TO v9$$, '55000', 'rename inherited view refused');
SELECT ebr_test.eq(to_regclass('hr.v') IS NOT NULL, true, 'view still there under its name');
CALL ebr.actualize('function', 'f()');
ALTER FUNCTION f() STABLE;
SELECT ebr_test.eq((SELECT provolatile FROM pg_proc WHERE oid = '"hr$v2".f()'::regprocedure)::text, 's', 'after actualize the edition copy can be altered');
SELECT ebr_test.eq((SELECT provolatile FROM pg_proc WHERE oid = 'hr.f()'::regprocedure)::text, 'v', 'root version unchanged');
RESET ebr.hooks;
RESET search_path;
