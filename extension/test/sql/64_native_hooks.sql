-- Step 2 of the native track: the ProcessUtility hook of pg_ebr_native (ebr.native_hooks = on).
-- Native DROP / ENABLE / DISABLE of triggers by logical name, and implicit actualization of an
-- inherited object on ALTER, COMMENT, GRANT and OWNER TO (Oracle R-12).
\i test/reset.sql
LOAD 'pg_ebr_native';
SET ebr.native_hooks = on;
CREATE SCHEMA hr;
CALL ebr.enable_editions('hr');
CALL ebr.set_edition('ora$base');
CREATE TABLE t (id int);
CREATE TABLE log_ (msg text);
CREATE FUNCTION tf() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN INSERT INTO log_ VALUES (TG_NAME || ' row ' || NEW.id); RETURN NEW; END $$;
CREATE TRIGGER t1 AFTER INSERT ON t FOR EACH ROW EXECUTE FUNCTION tf();
CREATE TRIGGER t2 AFTER INSERT ON t FOR EACH ROW EXECUTE FUNCTION tf();
CREATE FUNCTION f() RETURNS text LANGUAGE sql AS $$ SELECT 'f' $$;
CREATE FUNCTION g() RETURNS text LANGUAGE sql AS $$ SELECT 'g' $$;
CREATE FUNCTION h() RETURNS text LANGUAGE sql AS $$ SELECT 'h' $$;
CREATE VIEW v AS SELECT 1 AS x;
CREATE VIEW w AS SELECT 1 AS x;
CREATE FUNCTION ebr_test.fired(p_id int) RETURNS text LANGUAGE sql AS $$
  SELECT coalesce(string_agg(split_part(msg, '$', 1), ' | ' ORDER BY msg), '') FROM hr.log_ WHERE msg LIKE '% row ' || p_id $$;
CALL ebr.create_edition('v2');
CALL ebr.set_edition('v2');
-- DROP TRIGGER by logical name drops it in this edition only (E06 6.4)
DROP TRIGGER t1 ON t;
SELECT ebr_test.eq((SELECT string_agg(edition_name || '=' || status, ',' ORDER BY edition_name) FROM ebr.triggers_ae WHERE trigger_name = 't1'), 'ora$base=ENABLED,v2=NON-EXISTENT', 'DROP TRIGGER t1 ON t: per-edition drop');
DROP TRIGGER IF EXISTS t1 ON t;
SELECT ebr_test.err($$DROP TRIGGER t1 ON t$$, '42704', 'already dropped in this edition', 'does not exist');
SELECT ebr_test.err($$DROP TRIGGER nope ON t$$, '42704', 'unknown trigger');
-- ALTER TABLE ... DISABLE TRIGGER by logical name; an inherited trigger is actualized first (E06 6.5)
ALTER TABLE t DISABLE TRIGGER t2;
SELECT ebr_test.eq((SELECT string_agg(edition_name || '=' || status, ',' ORDER BY edition_name) FROM ebr.triggers_ae WHERE trigger_name = 't2'), 'ora$base=ENABLED,v2=DISABLED', 'disable actualizes into v2');
INSERT INTO t VALUES (1);
CALL ebr.set_edition('ora$base');
INSERT INTO t VALUES (2);
SELECT ebr_test.eq(ebr_test.fired(1), '', 'v2: t1 dropped, t2 disabled');
SELECT ebr_test.eq(ebr_test.fired(2), 't1 | t2', 'root: both still fire');
CALL ebr.set_edition('v2');
ALTER TABLE t ENABLE TRIGGER t2;
INSERT INTO t VALUES (3);
SELECT ebr_test.eq(ebr_test.fired(3), 't2', 'v2: t2 enabled again');
-- implicit actualization (R-12)
ALTER FUNCTION f() STABLE;
SELECT ebr_test.eq((SELECT provolatile::text FROM pg_proc WHERE oid = '"hr$v2".f()'::regprocedure) || (SELECT provolatile::text FROM pg_proc WHERE oid = 'hr.f()'::regprocedure), 'sv', 'ALTER FUNCTION actualizes; root unchanged');
COMMENT ON VIEW v IS 'v2 comment';
SELECT ebr_test.eq(coalesce(obj_description('"hr$v2".v'::regclass), '-') || '/' || coalesce(obj_description('hr.v'::regclass), '-'), 'v2 comment/-', 'COMMENT actualizes; root unchanged');
GRANT EXECUTE ON FUNCTION g() TO regress_ebr_app;
SELECT ebr_test.eq(has_function_privilege('regress_ebr_app', '"hr$v2".g()', 'EXECUTE') AND to_regprocedure('"hr$v2".g()') IS NOT NULL, true, 'GRANT actualizes into v2');
REVOKE EXECUTE ON FUNCTION g() FROM PUBLIC;
SELECT ebr_test.eq(has_function_privilege('regress_ebr_dev', 'hr.g()', 'EXECUTE'), true, 'root grants unchanged');
SELECT ebr_test.err($$GRANT EXECUTE ON FUNCTION hr.h() TO regress_ebr_app$$, '55000', 'schema-qualified GRANT on a root version refused from a child edition', 'belongs to edition ora$base');
ALTER VIEW w SET (security_barrier = true);
SELECT ebr_test.eq((SELECT reloptions::text FROM pg_class WHERE oid = '"hr$v2".w'::regclass) || '/' || coalesce((SELECT reloptions::text FROM pg_class WHERE oid = 'hr.w'::regclass), '-'), '{security_barrier=true}/-', 'ALTER VIEW actualizes');
ALTER FUNCTION h() OWNER TO regress_ebr_dev;
SELECT ebr_test.eq((SELECT proowner::regrole::text FROM pg_proc WHERE oid = '"hr$v2".h()'::regprocedure), 'regress_ebr_dev', 'OWNER TO actualizes');
-- physical names still work, and with the hooks switched off the SQL behaviour is unchanged
CALL ebr.set_edition('ora$base');
CREATE FUNCTION k() RETURNS text LANGUAGE sql AS $$ SELECT 'k' $$;
CALL ebr.set_edition('v2');
SET ebr.native_hooks = off;
SELECT ebr_test.err($$ALTER FUNCTION k() STABLE$$, '55000', 'hooks off: inherited object refused as before');
SELECT ebr_test.err($$DROP TRIGGER t2 ON t$$, '42704', 'hooks off: logical trigger names unknown to PostgreSQL');
RESET ebr.native_hooks;
RESET search_path;
