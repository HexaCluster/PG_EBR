-- R-14: an object dropped in an edition does not exist there, whichever way it was dropped, and
-- whatever names it: the version of the parent edition never shows through.
\i test/reset.sql
CREATE SCHEMA hr;
CALL ebr.enable_editions('hr');
CALL ebr.set_edition('ora$base');
CREATE FUNCTION f() RETURNS int LANGUAGE sql AS $$ SELECT 1 $$;
CREATE FUNCTION f(int) RETURNS int LANGUAGE sql AS $$ SELECT 10 $$;
CREATE VIEW v1 AS SELECT f() AS x;
CREATE VIEW v2 AS SELECT x FROM v1;
CREATE FUNCTION g(a int) RETURNS int LANGUAGE sql RETURN (SELECT x + a FROM v2);
CREATE VIEW old_v AS SELECT 1 AS x;
CREATE FUNCTION old_f() RETURNS int LANGUAGE sql AS $$ SELECT 1 $$;
CREATE TABLE t (id int, extra int);
CREATE VIEW tv AS SELECT id FROM t;
CALL ebr.create_edition('v2');
CALL ebr.create_edition('v3');
SET client_min_messages = warning;
-- cascade: the dependents rebound to v2's version are dropped with it
CALL ebr.set_edition('v2');
CREATE OR REPLACE FUNCTION f() RETURNS int LANGUAGE sql AS $$ SELECT 2 $$;
SELECT ebr_test.eq(g(1), 3, 'dependents rebound in v2');
CALL ebr.set_edition('v3');
CREATE VIEW only_v3 AS SELECT f() AS y;
CALL ebr.actualize('view', 'v2');
CALL ebr.set_edition('v2');
DROP FUNCTION f() CASCADE;
SELECT ebr_test.err('SELECT f()', '42883', 'v2: the function', 'does not exist');
SELECT ebr_test.err('SELECT * FROM v1', '42P01', 'v2: a view on it', 'does not exist');
SELECT ebr_test.err('SELECT * FROM v2', '42P01', 'v2: a view on the view', 'does not exist');
SELECT ebr_test.err('SELECT g(1)', '42883', 'v2: a SQL-standard function on the view', 'does not exist');
SELECT ebr_test.eq(f(1), 10, 'v2: the other overload is untouched');
CALL ebr.set_edition('v3');
SELECT ebr_test.err('SELECT * FROM v2', '42P01', 'v3 inherits the drop', 'does not exist');
SELECT ebr_test.eq((SELECT string_agg(edition_name || ' ' || object_name, ', ' ORDER BY edition_name, object_name) FROM ebr.nonexistent), 'v2 f, v2 g, v2 v1, v2 v2', 'one marker for each object, in the first edition where it is missing');
CALL ebr.set_edition('ora$base');
SELECT ebr_test.eq(g(1), 2, 'the parent edition is untouched');
CALL ebr.set_edition('v2');
CREATE OR REPLACE FUNCTION f() RETURNS int LANGUAGE sql AS $$ SELECT 3 $$;
CREATE VIEW v1 AS SELECT f() AS x;
SELECT ebr_test.eq((SELECT x FROM v1), 3, 'dropped objects can be created again');
-- a column dropped with its views
ALTER TABLE t DROP COLUMN extra;
CREATE OR REPLACE VIEW tv AS SELECT id, 2 AS ed FROM t;
ALTER TABLE t ADD COLUMN c2 int;
CREATE OR REPLACE VIEW tv AS SELECT id, 2 AS ed, c2 FROM t;
ALTER TABLE t DROP COLUMN c2 CASCADE;
SELECT ebr_test.err('SELECT * FROM tv', '42P01', 'v2: view dropped with a column', 'does not exist');
CALL ebr.set_edition('ora$base');
SELECT ebr_test.eq((SELECT count(*)::int FROM tv), 0, 'the parent version of the view is kept');
-- a statement that names a dropped object does not find the parent version
CALL ebr.set_edition('v2');
CALL ebr.drop_object('view', 'old_v');
CALL ebr.drop_object('function', 'old_f()');
SELECT ebr_test.err('CREATE VIEW n AS SELECT * FROM old_v', '42P01', 'view on a dropped view', 'does not exist');
SELECT ebr_test.err('CREATE VIEW n AS SELECT old_f() AS x', '42883', 'view on a dropped function', 'does not exist');
SELECT ebr_test.err('CREATE FUNCTION n() RETURNS int LANGUAGE sql RETURN (SELECT x FROM old_v)', '42P01', 'SQL-standard function on a dropped view', 'does not exist');
SELECT ebr_test.err('CREATE TABLE n AS SELECT * FROM old_v', '42P01', 'CREATE TABLE AS on a dropped view', 'does not exist');
SELECT ebr_test.eq((SELECT count(*)::int FROM ebr.objects_ae WHERE object_name = 'n'), 0, 'nothing was created');
SELECT ebr_test.err('SELECT * FROM old_v', '42P01', 'the marker is still there', 'does not exist');
-- replacing a dropped object, with the overload and the type of object that count
CREATE FUNCTION old_f(int) RETURNS int LANGUAGE sql AS $$ SELECT $1 $$;
SELECT ebr_test.err('SELECT old_f()', '42883', 'another signature does not bring old_f() back', 'does not exist');
CREATE FUNCTION old_f() RETURNS text LANGUAGE sql AS $$ SELECT 'new' $$;
SELECT ebr_test.eq(old_f(), 'new', 'old_f() created again, with another type');
CREATE VIEW old_v AS SELECT 'new'::text AS x;
SELECT ebr_test.eq((SELECT x FROM old_v), 'new', 'old_v created again, with another shape');
-- a view that has to be bound again, but uses another object dropped in the edition
CALL ebr.set_edition('ora$base');
CREATE FUNCTION fa() RETURNS int LANGUAGE sql AS $$ SELECT 1 $$;
CREATE FUNCTION fb() RETURNS int LANGUAGE sql AS $$ SELECT 1 $$;
CREATE VIEW vab AS SELECT fa() AS a, fb() AS b;
CALL ebr.set_edition('v2');
CALL ebr.drop_object('function', 'fb()');
CREATE OR REPLACE FUNCTION fa() RETURNS int LANGUAGE sql AS $$ SELECT 2 $$;
SELECT ebr_test.err('SELECT * FROM vab', '55000', 'it is invalid in the edition', 'is invalid in edition v2');
SELECT ebr_test.err('CREATE VIEW n AS SELECT * FROM vab', '55000', 'and cannot be used by a new view', 'is invalid in edition v2');
CREATE FUNCTION fb() RETURNS int LANGUAGE sql AS $$ SELECT 2 $$;
CREATE VIEW vab AS SELECT fa() AS a, fb() AS b;
SELECT ebr_test.eq((SELECT a + b FROM vab), 4, 'until it is defined again');
RESET search_path;
