-- ED-07 default edition, ED-08 USE privilege.
\i test/reset.sql
CREATE SCHEMA hr;
CALL ebr.enable_editions('hr');
CALL ebr.create_edition('v2'); CALL ebr.create_edition('v3');
SELECT ebr_test.eq(ebr.default_edition(), 'ora$base', 'default edition starts at the root');
SELECT ebr.search_path_for('v3');
SELECT ebr_test.err($$SELECT ebr.search_path_for('nope')$$, '42704', 'search_path_for unknown edition');
CALL ebr.set_default_edition('v2');
SELECT ebr_test.eq(ebr.default_edition(), 'v2', 'database default edition set');
SELECT ebr_test.eq((SELECT c FROM pg_db_role_setting, unnest(setconfig) c WHERE setdatabase = (SELECT oid FROM pg_database WHERE datname = current_database()) AND setrole = 0 AND c LIKE 'search_path=%'),
                   'search_path="hr$v2", hr, "$user", public', 'database search_path carries the chain');
CALL ebr.set_default_edition('v3', role => 'regress_ebr_app');
SELECT ebr_test.eq((SELECT c FROM pg_db_role_setting, unnest(setconfig) c WHERE setrole = 'regress_ebr_app'::regrole AND c LIKE 'search_path=%'),
                   'search_path="hr$v3", "hr$v2", hr, "$user", public', 'role default edition');
-- USE privilege (with the database default back at the root)
CALL ebr.set_default_edition('ora$base');
CALL ebr.set_default_edition('ora$base', role => 'regress_ebr_app');
GRANT USAGE ON SCHEMA hr TO regress_ebr_app;
SET ROLE regress_ebr_app;
SELECT ebr_test.err($$CALL ebr.set_edition('v2')$$, '42501', 'no USE privilege on v2');
CALL ebr.set_edition('ora$base');
SELECT ebr_test.eq(ebr.current_edition(), 'ora$base', 'root is usable by everyone');
RESET ROLE;
CALL ebr.grant_use('v3', 'regress_ebr_app');
SELECT ebr_test.eq(has_schema_privilege('regress_ebr_app', 'hr$v2', 'USAGE'), true, 'USE on v3 gives USAGE on the ancestor layer too');
SET ROLE regress_ebr_app;
CALL ebr.set_edition('v3');
SELECT ebr_test.eq(ebr.current_edition(), 'v3', 'granted edition usable');
SELECT ebr_test.err($$CALL ebr.set_edition('v2')$$, '42501', 'USE on a child does not cover its parent (E12 step 11)', 'permission denied');
RESET ROLE;
CALL ebr.revoke_use('v3', 'regress_ebr_app');
SELECT ebr_test.eq(has_schema_privilege('regress_ebr_app', 'hr$v3', 'USAGE'), false, 'revoke removes USAGE');
SELECT ebr_test.eq(has_schema_privilege('regress_ebr_app', 'hr$v2', 'USAGE'), false, 'revoke removes implied ancestor USAGE');
SELECT ebr_test.eq((SELECT count(*) FROM ebr.use_grant)::int, 0, 'grant registry empty');
CALL ebr.grant_use('v2', 'PUBLIC');
SELECT ebr_test.eq(has_schema_privilege('regress_ebr_dev', 'hr$v2', 'USAGE'), true, 'USE granted to PUBLIC');
CALL ebr.revoke_use('v2', 'public');
SELECT ebr_test.err($$CALL ebr.grant_use('nope', 'regress_ebr_app')$$, '42704', 'grant on unknown edition');
-- R-04: the database default edition is usable without USE
CALL ebr.set_default_edition('v3');
SET ROLE regress_ebr_app;
CALL ebr.set_edition('v3');
SELECT ebr_test.eq(ebr.current_edition(), 'v3', 'default edition usable without USE (R-04)');
SELECT ebr_test.eq(has_schema_privilege('hr$v2', 'USAGE') AND has_schema_privilege('hr$v3', 'USAGE'), true, 'its layers are readable (PUBLIC USAGE on the default chain)');
SELECT ebr_test.err($$CALL ebr.set_edition('v2')$$, '42501', 'but not its ancestors that are not granted');
RESET ROLE;
CALL ebr.set_default_edition('ora$base');
RESET search_path;
