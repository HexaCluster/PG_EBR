-- Shared by every test file: start from a clean extension and a clean set of test schemas,
-- then load the assertion helpers. Kept quiet so expected outputs stay short.
\set ECHO none
\set QUIET on
\set VERBOSITY terse
SET client_min_messages = warning;
DROP EXTENSION IF EXISTS pg_ebr CASCADE;
DROP EXTENSION IF EXISTS dblink;
DO $$
DECLARE r record;
BEGIN
  -- layers and test schemas left by an earlier test file
  FOR r IN SELECT nspname FROM pg_namespace
           WHERE nspname LIKE '%$%' OR nspname IN ('hr', 'sales', 'other', 'ebr_test', 'ebr_app', 'app') LOOP
    EXECUTE format('DROP SCHEMA %I CASCADE', r.nspname);
  END LOOP;
  EXECUTE format('ALTER DATABASE %I RESET search_path', current_database());
  FOR r IN SELECT rolname FROM pg_roles WHERE rolname LIKE 'regress\_ebr\_%' LOOP
    EXECUTE format('ALTER ROLE %I IN DATABASE %I RESET search_path', r.rolname, current_database());
  END LOOP;
END $$;
SET search_path = "$user", public;
CREATE EXTENSION pg_ebr;
-- the whole suite also runs with the C dispatch: PGOPTIONS='-c ebr.test_native=on'
DO $$ BEGIN
  IF current_setting('ebr.test_native', true) = 'on' THEN CALL ebr.set_native_dispatch(true); END IF;
END $$;
DO $$ BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'regress_ebr_app') THEN CREATE ROLE regress_ebr_app LOGIN; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'regress_ebr_dev') THEN CREATE ROLE regress_ebr_dev LOGIN; END IF;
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
