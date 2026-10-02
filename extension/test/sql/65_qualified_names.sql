-- Step 3 of the native track: schema-qualified references follow the session's edition
-- (Oracle R-10; limitation L-01 without the hooks). post_parse_analyze hook of pg_ebr_native.
\i test/reset.sql
LOAD 'pg_ebr_native';
SET ebr.native_hooks = on;
CREATE SCHEMA hr;
CALL ebr.enable_editions('hr');
CALL ebr.set_edition('ora$base');
CREATE TABLE t (id int);
INSERT INTO t VALUES (1);
CREATE FUNCTION f() RETURNS text LANGUAGE sql AS $$ SELECT 'f base' $$;
CREATE FUNCTION g() RETURNS text LANGUAGE sql AS $$ SELECT 'g base' $$;
CREATE FUNCTION sr() RETURNS SETOF text LANGUAGE sql AS $$ SELECT 'sr base' $$;
CREATE VIEW v AS SELECT 'v base'::text AS x;
CREATE VIEW w AS SELECT 1 AS a;
CREATE PROCEDURE p(INOUT r text) LANGUAGE plpgsql AS $$ BEGIN r := 'p base'; END $$;
CREATE FUNCTION caller() RETURNS text LANGUAGE plpgsql AS $$ BEGIN RETURN hr.f(); END $$;
CALL ebr.create_edition('v2');
CALL ebr.set_edition('v2');
CREATE OR REPLACE FUNCTION f() RETURNS text LANGUAGE sql AS $$ SELECT 'f v2' $$;
CREATE OR REPLACE FUNCTION sr() RETURNS SETOF text LANGUAGE sql AS $$ SELECT 'sr v2' $$;
CREATE OR REPLACE VIEW v AS SELECT 'v v2'::text AS x;
CREATE OR REPLACE PROCEDURE p(INOUT r text) LANGUAGE plpgsql AS $$ BEGIN r := 'p v2'; END $$;
CALL ebr.drop_object('function', 'g()');
CREATE VIEW w AS SELECT 'b'::text AS b, 2 AS c;
SELECT ebr_test.eq(hr.f(), 'f v2', 'qualified function call follows the edition');
SELECT ebr_test.eq((SELECT x FROM hr.v), 'v v2', 'qualified view follows the edition');
SELECT ebr_test.eq((SELECT * FROM hr.sr()), 'sr v2', 'qualified function in FROM follows the edition');
SELECT ebr_test.eq(caller(), 'f v2', 'qualified call inside inherited PL/pgSQL code follows the edition');
CALL hr.p(NULL);
SELECT ebr_test.eq((SELECT count(*) FROM hr.t)::int, 1, 'tables are not editioned: unaffected');
SELECT ebr_test.err($$SELECT hr.g()$$, '42883', 'object dropped in this edition does not exist', 'does not exist');
-- prepared statements are re-analysed when the edition changes
PREPARE q AS SELECT hr.f() AS via_prepared;
EXECUTE q;
CALL ebr.set_edition('ora$base');
EXECUTE q;
SELECT ebr_test.eq(hr.f(), 'f base', 'root session: root version');
SELECT ebr_test.eq("hr$v2".f(), 'f v2', 'an explicit layer name is left alone');
-- a version with another shape cannot be swapped in silently
CALL ebr.set_edition('v2');
SELECT ebr_test.err($$SELECT * FROM hr.w$$, '42P17', 'different column shape refused', 'different');
SELECT ebr_test.eq((SELECT b FROM w), 'b', 'the unqualified name works');
-- hooks off: qualified names mean the root layer again (L-01)
SET ebr.native_hooks = off;
SELECT ebr_test.eq(hr.f(), 'f base', 'hooks off: root version');
RESET ebr.native_hooks;
DEALLOCATE q;
RESET search_path;
