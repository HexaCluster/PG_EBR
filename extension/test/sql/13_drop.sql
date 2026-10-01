-- OBJ-05: drops are per edition (Oracle E04: NON-EXISTENT covering objects).
\i test/reset.sql
CREATE SCHEMA hr;
CALL ebr.enable_editions('hr');
CALL ebr.set_edition('ora$base');
CREATE FUNCTION f() RETURNS text LANGUAGE sql AS $$ SELECT 'f base' $$;
CREATE FUNCTION f2() RETURNS text LANGUAGE sql AS $$ SELECT 'f2 base' $$;
CREATE FUNCTION sr() RETURNS SETOF int LANGUAGE sql AS $$ SELECT 1 $$;
CREATE VIEW v AS SELECT 1 AS x;
CREATE TYPE t AS (a int);
CREATE PROCEDURE p() LANGUAGE plpgsql AS $$ BEGIN NULL; END $$;
CALL ebr.create_edition('v2'); CALL ebr.create_edition('v3');
CALL ebr.set_edition('v2');
-- a native drop of an inherited object would hit the ancestor: refused
SELECT ebr_test.err($$DROP FUNCTION f()$$, '55000', 'native drop of an inherited object refused', 'inherited from edition ora$base');
SELECT ebr_test.eq(to_regprocedure('hr.f()') IS NOT NULL, true, 'root version survived the refused drop');
-- drop_object makes it non-existent here and below, not above
CALL ebr.drop_object('function', 'f()');
SELECT ebr_test.err($$SELECT f()$$, '42883', 'function non-existent in v2', 'function f() does not exist');
CALL ebr.set_edition('v3');
SELECT ebr_test.err($$SELECT f()$$, '42883', 'and in v3');
CALL ebr.set_edition('ora$base');
SELECT ebr_test.eq(f(), 'f base', 'still there in the root');
-- other kinds
CALL ebr.set_edition('v2');
CALL ebr.drop_object('view', 'v');
SELECT ebr_test.err($$SELECT * FROM v$$, '42P01', 'view non-existent', 'relation "v" does not exist');
CALL ebr.drop_object('type', 't');
SELECT ebr_test.err($$SELECT NULL::t$$, '42704', 'type non-existent');
CALL ebr.drop_object('procedure', 'p()');
SELECT ebr_test.err($$CALL p()$$, '42883', 'procedure non-existent');
CALL ebr.drop_object('function', 'sr()');
SELECT ebr_test.err($$SELECT * FROM sr()$$, '42883', 'set-returning function non-existent');
SELECT ebr_test.err($$CALL ebr.drop_object('function', 'f()')$$, '42883', 'dropping a non-existent object again', 'does not exist');
SELECT ebr_test.err($$DROP FUNCTION f()$$, '42883', 'native drop of a non-existent object', 'does not exist');
SELECT ebr_test.err($$CALL ebr.drop_object('function', 'nope()')$$, '42883', 'unknown object');
-- dropping an object actual in v2 that also exists in the root leaves it non-existent (E04 f04b)
CREATE OR REPLACE FUNCTION f2() RETURNS text LANGUAGE sql AS $$ SELECT 'f2 v2' $$;
DROP FUNCTION f2();
SELECT ebr_test.err($$SELECT f2()$$, '42883', 'actual object dropped: ancestor does not show through');
-- dropping an object that exists only here just drops it
CREATE FUNCTION only_v2() RETURNS int LANGUAGE sql AS 'SELECT 2';
DROP FUNCTION only_v2();
SELECT ebr_test.eq((SELECT count(*) FROM pg_proc WHERE proname = 'only_v2')::int, 0, 'no marker when nothing is covered');
-- re-create after drop: the marker is lifted, unrelated markers stay
CREATE FUNCTION unrelated() RETURNS int LANGUAGE sql AS 'SELECT 1';
SELECT ebr_test.err($$SELECT f()$$, '42883', 'unrelated create keeps the marker');
CREATE FUNCTION f(i int) RETURNS text LANGUAGE sql AS $$ SELECT 'f(int) v2' $$;
SELECT ebr_test.err($$SELECT f()$$, '42883', 'other signature keeps the marker');
CREATE FUNCTION f() RETURNS text LANGUAGE sql AS $$ SELECT 'f re-created v2' $$;
SELECT ebr_test.eq(f(), 'f re-created v2', 're-created after drop');
CREATE VIEW v AS SELECT 2 AS x;
SELECT ebr_test.eq((SELECT x FROM v), 2, 'view re-created after drop');
CALL ebr.set_edition('v3');
SELECT ebr_test.eq(f(), 'f re-created v2', 'v3 inherits the re-created version');
-- the root may drop its own objects
CALL ebr.set_edition('ora$base');
DROP FUNCTION sr();
SELECT ebr_test.eq(to_regprocedure('hr.sr()'), NULL, 'root drop is a plain drop');
-- drops cascaded from a table are not per-edition decisions
CREATE TABLE tab (i int);
CREATE VIEW tv AS SELECT i FROM tab;
CALL ebr.set_edition('v2');
CREATE VIEW tv AS SELECT i, 2 AS j FROM tab;
CALL ebr.set_edition('ora$base');
DROP TABLE tab CASCADE;
SELECT ebr_test.eq((SELECT count(*) FROM pg_class WHERE relname = 'tv')::int, 0, 'cascade removed the views in every edition');
RESET search_path;
