-- OBJ-07: privileges on the covered version carry over to the new version.
\i test/reset.sql
CREATE SCHEMA hr;
GRANT USAGE ON SCHEMA hr TO regress_ebr_app;
CALL ebr.enable_editions('hr');
CALL ebr.set_edition('ora$base');
CREATE FUNCTION f() RETURNS text LANGUAGE sql AS $$ SELECT 'base' $$;
REVOKE EXECUTE ON FUNCTION f() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION f() TO regress_ebr_app;
CREATE TABLE emp (id int);
CREATE VIEW v AS SELECT id FROM emp;
GRANT SELECT ON v TO regress_ebr_app WITH GRANT OPTION;
CALL ebr.create_edition('v2');
CALL ebr.grant_use('v2', 'regress_ebr_app');
CALL ebr.set_edition('v2');
CREATE OR REPLACE FUNCTION f() RETURNS text LANGUAGE sql AS $$ SELECT 'v2' $$;
CREATE OR REPLACE VIEW v AS SELECT id, 1 AS extra FROM emp;
SELECT ebr_test.eq(has_function_privilege('regress_ebr_app', '"hr$v2".f()', 'EXECUTE'), true, 'EXECUTE carried over');
SELECT ebr_test.eq(has_function_privilege('regress_ebr_dev', '"hr$v2".f()', 'EXECUTE'), false, 'PUBLIC revoke carried over');
SELECT ebr_test.eq(has_table_privilege('regress_ebr_app', '"hr$v2".v', 'SELECT WITH GRANT OPTION'), true, 'SELECT with grant option carried over');
-- replacing again in the same edition does not re-add a revoked grant
REVOKE EXECUTE ON FUNCTION f() FROM regress_ebr_app;
CREATE OR REPLACE FUNCTION f() RETURNS text LANGUAGE sql AS $$ SELECT 'v2 again' $$;
SELECT ebr_test.eq(has_function_privilege('regress_ebr_app', '"hr$v2".f()', 'EXECUTE'), false, 'edition-local revoke respected');
SET ROLE regress_ebr_app;
CALL ebr.set_edition('v2');
SELECT ebr_test.eq((SELECT count(*) FROM v)::int, 0, 'app can read the v2 view');
RESET ROLE;
RESET search_path;
