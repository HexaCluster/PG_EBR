-- OBJ-01, OBJ-02: native DDL lands in the current edition; other editions are protected.
\i test/reset.sql
CREATE SCHEMA hr; CREATE SCHEMA sales;
CALL ebr.enable_editions('hr'); CALL ebr.enable_editions('sales');
CALL ebr.create_edition('v2'); CALL ebr.create_edition('v3');
CALL ebr.set_edition('ora$base');
CREATE FUNCTION f() RETURNS text LANGUAGE sql AS $$ SELECT 'base' $$;
CREATE PROCEDURE p(INOUT x text) LANGUAGE plpgsql AS $$ BEGIN x := 'p base'; END $$;
CREATE TYPE t AS (a int);
CREATE VIEW v AS SELECT 'v base'::text AS x;
SELECT ebr_test.eq((SELECT string_agg(n.nspname || '.' || p.proname, ',' ORDER BY 1) FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace WHERE p.proname IN ('f', 'p')), 'hr.f,hr.p', 'root edition objects live in the schema itself');
-- OBJ-01: CREATE OR REPLACE in a child edition actualizes
CALL ebr.set_edition('v2');
CREATE OR REPLACE FUNCTION f() RETURNS text LANGUAGE sql AS $$ SELECT 'v2' $$;
CREATE OR REPLACE VIEW v AS SELECT 'v v2'::text AS x;
CREATE TYPE t2 AS ENUM ('a', 'b');
CREATE DOMAIN d AS int CHECK (VALUE > 0);
CREATE OR REPLACE PROCEDURE p(INOUT x text) LANGUAGE plpgsql AS $$ BEGIN x := 'p v2'; END $$;
SELECT ebr_test.eq(to_regprocedure('"hr$v2".f()') IS NOT NULL, true, 'function landed in hr$v2');
SELECT ebr_test.eq(to_regclass('"hr$v2".v') IS NOT NULL, true, 'view landed in hr$v2');
SELECT ebr_test.eq(to_regtype('"hr$v2".t2') IS NOT NULL AND to_regtype('"hr$v2".d') IS NOT NULL, true, 'enum and domain landed in hr$v2');
SELECT ebr_test.eq(f(), 'v2', 'v2 sees its own version');
CALL p(NULL);
CALL ebr.set_edition('v3');
SELECT ebr_test.eq(f(), 'v2', 'v3 inherits from v2');
SELECT ebr_test.eq((SELECT x FROM v), 'v v2', 'v3 inherits the view from v2');
CALL ebr.set_edition('ora$base');
SELECT ebr_test.eq(f(), 'base', 'root version untouched');
SELECT ebr_test.eq((SELECT x FROM v), 'v base', 'root view untouched');
-- ancestor still editable while in that edition; the change shows through to editions that inherit it
CREATE OR REPLACE FUNCTION g() RETURNS text LANGUAGE sql AS $$ SELECT 'g base' $$;
CALL ebr.set_edition('v3');
SELECT ebr_test.eq(g(), 'g base', 'new root object visible in descendants');
-- OBJ-02: other editions' layers are protected
CALL ebr.set_edition('v2');
SELECT ebr_test.err($$CREATE OR REPLACE FUNCTION hr.f() RETURNS text LANGUAGE sql AS 'SELECT ''hacked'''$$, '55000', 'qualified replace of the root version refused', 'belongs to edition ora$base');
CALL ebr.set_edition('ora$base');
SELECT ebr_test.eq(f(), 'base', 'refused replace was rolled back');
CALL ebr.set_edition('v2');
SELECT ebr_test.err($$CREATE FUNCTION "hr$v3".h() RETURNS int LANGUAGE sql AS 'SELECT 1'$$, '55000', 'creating in a descendant edition refused', 'belongs to edition v3');
SELECT ebr_test.err($$CREATE VIEW sales.sv AS SELECT 1 AS x$$, '55000', 'qualified create in another schema root layer refused', 'belongs to edition ora$base');
CREATE VIEW "sales$v2".sv AS SELECT 1 AS x;
SELECT ebr_test.eq(to_regclass('"sales$v2".sv') IS NOT NULL, true, 'qualified create in the current layer of another schema allowed');
CREATE FUNCTION only_v2() RETURNS int LANGUAGE sql AS 'SELECT 2';
SELECT ebr_test.err($$ALTER FUNCTION "hr$v2".only_v2() SET SCHEMA hr$$, '55000', 'moving an object out of the current layer refused', 'out of its edition layer');
SELECT ebr_test.err($$ALTER FUNCTION hr.g() SET SCHEMA "hr$v2"$$, '55000', 'moving an ancestor object into the current layer refused', 'into edition v2');
-- the actual version can be altered freely
ALTER FUNCTION f() STABLE;
COMMENT ON VIEW v IS 'v2 view';
SELECT ebr_test.eq(obj_description('"hr$v2".v'::regclass), 'v2 view', 'comment on actual object');
-- schemas that are not enabled are left alone
CREATE FUNCTION public.plain() RETURNS int LANGUAGE sql AS 'SELECT 1';
SELECT ebr_test.eq(to_regprocedure('public.plain()') IS NOT NULL, true, 'non-enabled schema unaffected');
RESET search_path;
