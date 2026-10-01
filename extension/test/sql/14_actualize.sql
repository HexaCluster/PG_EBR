-- OBJ-06: explicit actualization.
\i test/reset.sql
CREATE SCHEMA hr;
CALL ebr.enable_editions('hr');
CALL ebr.set_edition('ora$base');
CREATE TABLE emp (id int, name text);
INSERT INTO emp VALUES (1, 'a');
CREATE FUNCTION f(i int DEFAULT 1) RETURNS text LANGUAGE plpgsql STABLE AS $$ BEGIN RETURN 'f ' || i; END $$;
CREATE FUNCTION fa(i int) RETURNS int LANGUAGE sql BEGIN ATOMIC SELECT i + 1; END;
CREATE PROCEDURE p(INOUT x int) LANGUAGE plpgsql AS $$ BEGIN x := x + 1; END $$;
CREATE VIEW v WITH (security_barrier = true) AS SELECT id, upper(name) AS uname FROM emp WHERE id > 0;
CREATE VIEW vc AS SELECT id, name FROM emp WHERE id > 0 WITH LOCAL CHECK OPTION;
CREATE TYPE t AS (a int, b text);
CREATE TYPE e AS ENUM ('x', 'y');
CREATE DOMAIN d AS int DEFAULT 5 NOT NULL CHECK (VALUE > 0);
CALL ebr.create_edition('v2');
CALL ebr.set_edition('v2');
CALL ebr.actualize('function', 'f(int)');
CALL ebr.actualize('function', 'fa(int)');
CALL ebr.actualize('procedure', 'p(int)');
CALL ebr.actualize('view', 'v');
CALL ebr.actualize('view', 'vc');
CALL ebr.actualize('type', 't');
CALL ebr.actualize('type', 'e');
CALL ebr.actualize('type', 'd');
SELECT ebr_test.eq((SELECT string_agg(object_type || ' ' || object_name, ', ' ORDER BY object_type, object_name) FROM ebr.objects_ae WHERE edition_name = 'v2'),
                   'FUNCTION f, FUNCTION fa, PROCEDURE p, TYPE d, TYPE e, TYPE t, VIEW v, VIEW vc', 'all actualized into v2');
SELECT ebr_test.eq(f(), 'f 1', 'function copy works, default kept');
SELECT ebr_test.eq((SELECT provolatile::text FROM pg_proc WHERE oid = '"hr$v2".f(int)'::regprocedure), 's', 'volatility kept');
SELECT ebr_test.eq(fa(1), 2, 'BEGIN ATOMIC copy works');
SELECT ebr_test.eq((SELECT uname FROM v), 'A', 'view copy works');
SELECT ebr_test.eq((SELECT reloptions::text FROM pg_class WHERE oid = '"hr$v2".v'::regclass), '{security_barrier=true}', 'view options kept');
SELECT ebr_test.err($$INSERT INTO vc VALUES (-1, 'z')$$, '44000', 'check option kept');
SELECT ebr_test.eq((ROW(1, 'x')::t).b, 'x', 'composite type copy');
SELECT ebr_test.eq('y'::e, 'y'::e, 'enum copy');
SELECT ebr_test.err($$SELECT 0::d$$, '23514', 'domain check kept');
SELECT ebr_test.eq((SELECT typdefault FROM pg_type WHERE oid = '"hr$v2".d'::regtype), '5', 'domain default kept');
-- actualizing an actual object is a no-op; unknown object errors
CALL ebr.actualize('function', 'f(int)');
SELECT ebr_test.err($$CALL ebr.actualize('view', 'nope')$$, '42P01', 'unknown view');
SELECT ebr_test.err($$CALL ebr.actualize('widget', 'x')$$, '22023', 'unknown kind');
RESET search_path;
