-- Shared by every test file: start from a clean extension and a clean set of test schemas,
-- then load the assertion helpers. Kept quiet so expected outputs stay short.
\set ECHO none
\set QUIET on
\set VERBOSITY terse
\set ON_ERROR_STOP on
SET client_min_messages = warning;

-- This script drops extensions, schemas and known test objects.  Never run it
-- against an application database; pg_regress uses contrib_regression.  The
-- explicit override is for a deliberately disposable, named test database.
DO $$
BEGIN
  IF current_database() <> 'contrib_regression'
     AND current_setting('pg_ebr.test_reset', true) IS DISTINCT FROM 'on' THEN
    RAISE EXCEPTION 'refusing destructive pg_ebr test reset in database %', current_database();
  END IF;
END $$;

-- Remember actual layer names before dropping the extension, rather than
-- dropping every schema containing a dollar sign.  The second predicate also
-- cleans layers left by an interrupted earlier test run.
DROP TABLE IF EXISTS pg_temp.ebr_test_schema_cleanup;
CREATE TEMP TABLE ebr_test_schema_cleanup (nspname name PRIMARY KEY);
INSERT INTO ebr_test_schema_cleanup
SELECT nspname FROM pg_catalog.pg_namespace
WHERE nspname IN ('hr', 'sales', 'other', 'ebr_test', 'ebr_app', 'app', 'clean', 'unrelated', 'acl', 'trig', 'rebind', 'leafdb', 'protdb')
   OR (strpos(nspname, '$') > 0 AND split_part(nspname, '$', 1) IN ('hr', 'sales', 'other', 'ebr_test', 'ebr_app', 'app', 'clean', 'unrelated', 'acl', 'trig', 'rebind', 'leafdb', 'protdb'));
DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_catalog.pg_extension WHERE extname = 'pg_ebr') THEN
    INSERT INTO ebr_test_schema_cleanup (nspname)
    SELECT layer_schema FROM ebr.layer
    ON CONFLICT DO NOTHING;
  END IF;
END $$;

-- Test cleanup is a superuser restore operation, not an application uninstall.
SET ebr.internal = on;
DROP EXTENSION IF EXISTS pg_ebr CASCADE;
RESET ebr.internal;
DROP EXTENSION IF EXISTS dblink;

DO $$
DECLARE r record;
BEGIN
  FOR r IN SELECT nspname FROM ebr_test_schema_cleanup LOOP
    EXECUTE format('DROP SCHEMA IF EXISTS %I CASCADE', r.nspname);
  END LOOP;
  EXECUTE format('ALTER DATABASE %I RESET search_path', current_database());
  FOR r IN SELECT rolname FROM pg_catalog.pg_roles WHERE rolname LIKE 'regress\_ebr\_%' LOOP
    EXECUTE format('ALTER ROLE %I IN DATABASE %I RESET search_path', r.rolname, current_database());
  END LOOP;
END $$;
DROP TABLE ebr_test_schema_cleanup;

-- Objects deliberately created in public by the regression scenarios must not
-- leak into the next test (notably the lint test).
DROP FUNCTION IF EXISTS public.plain() CASCADE;
DROP FUNCTION IF EXISTS public.pl() CASCADE;
DROP FUNCTION IF EXISTS public.pf() CASCADE;
DROP FUNCTION IF EXISTS public.outside() CASCADE;
DROP VIEW IF EXISTS public.pv CASCADE;
DROP FUNCTION IF EXISTS public.pa() CASCADE;

SET search_path = "$user", public;
CREATE EXTENSION pg_ebr;
DO $$ BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_roles WHERE rolname = 'regress_ebr_app') THEN CREATE ROLE regress_ebr_app LOGIN; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_roles WHERE rolname = 'regress_ebr_dev') THEN CREATE ROLE regress_ebr_dev LOGIN; END IF;
END $$;
CREATE SCHEMA ebr_test;
-- eq: assert two values are equal; prints "ok: label" or raises "FAIL: label".
CREATE FUNCTION ebr_test.eq(actual anyelement, expected anyelement, label text) RETURNS text
LANGUAGE plpgsql AS $f$
BEGIN
  IF actual IS NOT DISTINCT FROM expected THEN RETURN 'ok: ' || label; END IF;
  RAISE EXCEPTION 'FAIL: % (expected %, got %)', label, expected, actual;
END $f$;
-- err: run a statement and assert it fails with the given SQLSTATE; prints the message.
-- With msg, the message must also contain that text (so a test cannot pass on the wrong error).
CREATE FUNCTION ebr_test.err(stmt text, state text, label text, msg text DEFAULT NULL) RETURNS text
LANGUAGE plpgsql AS $f$
DECLARE m text; s text; d text;
BEGIN
  BEGIN
    EXECUTE stmt;
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS s = RETURNED_SQLSTATE, m = MESSAGE_TEXT, d = PG_EXCEPTION_DETAIL;
    IF msg IS NOT NULL AND strpos(m, msg) = 0 THEN
      RAISE EXCEPTION 'FAIL: % (message "%" does not contain "%")', label, m, msg;
    END IF;
    IF s = state THEN RETURN 'ok: ' || label || ' [' || s || '] ' || m || coalesce(' | ' || nullif(d, ''), ''); END IF;
    RAISE EXCEPTION 'FAIL: % (expected SQLSTATE %, got % %)', label, state, s, m;
  END;
  RAISE EXCEPTION 'FAIL: % (expected SQLSTATE %, statement succeeded)', label, state;
END $f$;
GRANT USAGE ON SCHEMA ebr_test TO PUBLIC;
RESET client_min_messages;
\set QUIET off
\set ECHO all
