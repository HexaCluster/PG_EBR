-- OBJ-08: a non-editioned object may not depend on an editioned one (Oracle ORA-38818).
\i test/reset.sql
CREATE SCHEMA hr;
CALL ebr.enable_editions('hr');
CALL ebr.set_edition('ora$base');
CREATE FUNCTION f() RETURNS int LANGUAGE sql IMMUTABLE AS 'SELECT 1';
CREATE TYPE t AS (a int);
CREATE DOMAIN d AS int;
CREATE VIEW v AS SELECT 1 AS x;
CREATE TABLE ok (id int);
SELECT ebr_test.err($$CREATE TABLE bad1 (c t)$$, '42P17', 'column of an editioned type', 'depends on editioned');
SELECT ebr_test.err($$CREATE TABLE bad2 (c d)$$, '42P17', 'column of an editioned domain');
SELECT ebr_test.err($$CREATE TABLE bad3 (c int DEFAULT f())$$, '42P17', 'default calling an editioned function');
SELECT ebr_test.err($$CREATE TABLE bad4 (c int CHECK (c > f()))$$, '42P17', 'check calling an editioned function');
SELECT ebr_test.err($$CREATE INDEX bad5 ON ok ((id + f()))$$, '42P17', 'index expression on an editioned function');
SELECT ebr_test.err($$CREATE MATERIALIZED VIEW bad6 AS SELECT x FROM v$$, '42P17', 'materialized view on an editioned view');
SELECT ebr_test.err($$ALTER TABLE ok ADD COLUMN c int DEFAULT f()$$, '42P17', 'ALTER TABLE adding a dependency');
SELECT ebr_test.eq((SELECT count(*) FROM pg_class WHERE relname LIKE 'bad%')::int, 0, 'nothing created');
-- R-17: views and SQL-standard functions of schemas without editions cannot use editioned objects
SELECT ebr_test.err($$CREATE VIEW public.pv AS SELECT hr.f() AS x$$, '42P17', 'view in a non-editioned schema', 'depends on editioned');
SELECT ebr_test.err($$CREATE FUNCTION public.pa() RETURNS int LANGUAGE sql BEGIN ATOMIC SELECT hr.f(); END$$, '42P17', 'BEGIN ATOMIC function in a non-editioned schema');
CREATE FUNCTION public.pl() RETURNS int LANGUAGE plpgsql AS $$ BEGIN RETURN hr.f(); END $$;
SELECT ebr_test.eq(public.pl(), 1, 'late-bound code may call editioned objects (Oracle: dynamic SQL is allowed)');
-- the same from a child edition (table relocated, then checked)
CALL ebr.create_edition('v2');
CALL ebr.set_edition('v2');
SELECT ebr_test.err($$CREATE TABLE bad7 (c int DEFAULT f())$$, '42P17', 'from a child edition too');
-- non-editioned dependencies are fine
CREATE FUNCTION public.pf() RETURNS int LANGUAGE sql IMMUTABLE AS 'SELECT 2';
CREATE TABLE good (id serial, c int DEFAULT public.pf(), r ok);
SELECT ebr_test.eq(to_regclass('hr.good') IS NOT NULL, true, 'non-editioned dependencies allowed');
-- enable_editions checks existing objects
CREATE SCHEMA sales;
CREATE FUNCTION sales.sf() RETURNS int LANGUAGE sql IMMUTABLE AS 'SELECT 3';
CREATE TABLE sales.st (c int DEFAULT sales.sf());
SELECT ebr_test.err($$CALL ebr.enable_editions('sales')$$, '42P17', 'enable refused while a table depends on an editionable object', 'st');
-- types that are not editioned (Oracle: ENABLE EDITIONS FOR a subset of types)
CALL ebr.enable_editions('sales', types => ARRAY['view', 'procedure', 'trigger']);
SELECT ebr_test.eq((SELECT editionable_types::text FROM ebr.enabled_schema WHERE schema_name = 'sales'), '{view,procedure,trigger}', 'subset recorded');
CALL ebr.set_edition('v2', home => 'sales');
CREATE FUNCTION sf2() RETURNS int LANGUAGE sql IMMUTABLE AS 'SELECT 4';
SELECT ebr_test.eq(to_regprocedure('sales.sf2()') IS NOT NULL, true, 'non-editionable function relocated to the base schema');
CREATE TABLE st2 (c int DEFAULT sf2());
SELECT ebr_test.eq(to_regclass('sales.st2') IS NOT NULL, true, 'table may use a non-editioned function');
RESET search_path;
