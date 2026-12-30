-- Aggregates are editionable routines too: a shared aggregate cannot use an
-- editioned transition function, while a shared aggregate on shared code remains valid.
\i test/reset.sql
CREATE SCHEMA app;
CALL ebr.enable_editions('app');
CREATE FUNCTION app.transition(int, int) RETURNS int LANGUAGE sql IMMUTABLE AS $$ SELECT $1 + $2 $$;
CREATE SCHEMA clean;
CREATE FUNCTION clean.transition(int, int) RETURNS int LANGUAGE sql IMMUTABLE AS $$ SELECT $1 + $2 $$;
SELECT ebr_test.err($$CREATE AGGREGATE clean.a(int) (
  SFUNC = app.transition, STYPE = int, INITCOND = '0')$$, '42P17',
  'shared aggregate cannot depend on editioned transition', 'depends on editioned object');
CREATE AGGREGATE clean.ok(int) (
  SFUNC = clean.transition, STYPE = int, INITCOND = '0');
SELECT ebr_test.eq((SELECT count(*) FROM pg_catalog.pg_proc
  WHERE oid = 'clean.ok(int)'::regprocedure)::int, 1,
  'aggregate on shared transition is allowed');
DROP SCHEMA clean CASCADE;
RESET search_path;
