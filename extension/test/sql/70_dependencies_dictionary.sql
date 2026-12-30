-- Lot 1: enable-time dependency checks and dictionary coverage.
\i test/reset.sql
CREATE SCHEMA app;
CREATE SCHEMA other;
CREATE SCHEMA clean;
CREATE SCHEMA unrelated;
CREATE FUNCTION app.f() RETURNS int LANGUAGE sql AS $$ SELECT 1 $$;
CREATE VIEW other.v AS SELECT app.f() AS x;
CREATE FUNCTION unrelated.f() RETURNS int LANGUAGE sql AS $$ SELECT 2 $$;
CREATE VIEW other.unrelated_v AS SELECT unrelated.f() AS x;

-- A non-editioned view in another schema depends on app.f, which becomes
-- editioned here.  The unrelated dependency must not be blamed for app.
SELECT ebr_test.err($$CALL ebr.enable_editions('app')$$, '42P17', 'enable refuses a shared relation dependency', 'depends on');
CALL ebr.enable_editions('app', force => true);
-- The remaining app violation must not block an unrelated schema.
CALL ebr.enable_editions('clean');

CREATE TABLE app.t(id int);
SELECT ebr_test.eq(
  (SELECT count(*)::int FROM ebr.objects_ae
   WHERE owner = 'app' AND object_name = 't' AND edition_name IS NULL AND object_type = 'TABLE'),
  1, 'objects_ae includes shared tables');
SELECT ebr_test.eq(
  (SELECT count(*)::int FROM ebr.objects_ae
   WHERE owner = 'other' AND object_name = 'v' AND edition_name IS NULL),
  1, 'objects_ae includes non-editioned views');
SELECT ebr_test.eq(
  (SELECT count(*)::int FROM ebr.objects
   WHERE owner = 'app' AND object_name = 't' AND edition_name IS NULL),
  1, 'objects includes shared tables visible to the session');
SELECT ebr_test.eq(
  (SELECT count(*)::int FROM ebr.objects
   WHERE owner = 'app' AND object_name = 'f' AND edition_name = 'ora$base'),
  1, 'objects includes the visible root routine');
RESET search_path;
