-- Implicit actualization must preserve the source owner and must not let a
-- non-owner turn an inherited SECURITY DEFINER function into their own copy.
\i test/reset.sql
CREATE SCHEMA app AUTHORIZATION regress_ebr_dev;
GRANT USAGE, CREATE ON SCHEMA app TO regress_ebr_app;
CALL ebr.enable_editions('app');
CALL ebr.create_edition('v2');
CALL ebr.grant_use('v2', 'regress_ebr_dev');
CALL ebr.grant_use('v2', 'regress_ebr_app');
SET ROLE regress_ebr_dev;
CALL ebr.set_edition('ora$base', 'app');
CREATE FUNCTION secdef() RETURNS int LANGUAGE sql SECURITY DEFINER AS $$ SELECT 42 $$;
REVOKE ALL ON FUNCTION secdef() FROM PUBLIC;
REVOKE ALL ON FUNCTION secdef() FROM regress_ebr_app;
RESET ROLE;

SET ROLE regress_ebr_app;
CALL ebr.set_edition('v2', 'app');
SELECT ebr_test.err($$COMMENT ON FUNCTION app.secdef() IS 'attack'$$, '42501',
  'non-owner COMMENT cannot actualize', 'permission denied');
SELECT ebr_test.err($$ALTER FUNCTION app.secdef() SET search_path = pg_catalog$$, '42501',
  'non-owner ALTER cannot actualize', 'permission denied');
SELECT ebr_test.err($$GRANT EXECUTE ON FUNCTION secdef() TO regress_ebr_app$$, '42501',
  'non-owner GRANT cannot actualize', 'permission denied');
SELECT ebr_test.eq(to_regprocedure('app$v2.secdef()') IS NULL, true,
  'denied implicit actualization leaves no copy');
RESET ROLE;

-- The owner can actualize, and the copy retains both owner and revoked ACL.
SET ROLE regress_ebr_dev;
CALL ebr.set_edition('v2', 'app');
COMMENT ON FUNCTION secdef() IS 'owner actualization';
RESET ROLE;
SELECT ebr_test.eq((SELECT pg_get_userbyid(proowner) FROM pg_catalog.pg_proc
  WHERE oid = 'app$v2.secdef()'::regprocedure), 'regress_ebr_dev',
  'actualized copy preserves source owner');
SELECT ebr_test.eq(has_function_privilege('regress_ebr_app', 'app$v2.secdef()', 'EXECUTE'), false,
  'actualized copy preserves revoked EXECUTE');
RESET search_path;
