-- Cost of the editioning logic (not the per-row trigger dispatch): session functions, edition
-- switches, schema-qualified references resolved by the post_parse_analyze hook, editioned DDL
-- through the event triggers, and creating / dropping editions. Run with the library loaded:
--   PGOPTIONS='-c session_preload_libraries=pg_ebr' psql -X -q -d ebrbench -f bench/editioning_logic.sql
-- Prints microseconds per operation.
\set ON_ERROR_STOP on
SET client_min_messages = warning;
DROP EXTENSION IF EXISTS pg_ebr CASCADE;
DROP SCHEMA IF EXISTS app CASCADE;
DROP SCHEMA IF EXISTS "app$v2" CASCADE;
DROP SCHEMA IF EXISTS "app$v3" CASCADE;
CREATE EXTENSION pg_ebr;
CREATE SCHEMA app;
SET search_path = app, public;
DO $$
BEGIN
    FOR i IN 1..100 LOOP
        EXECUTE format('CREATE FUNCTION app.f%s() RETURNS int LANGUAGE sql AS ''SELECT %s''', i, i);
        EXECUTE format('CREATE VIEW app.v%s AS SELECT %s AS n', i, i);
    END LOOP;
END $$;
CALL ebr.enable_editions('app');
CALL ebr.create_edition('v2');
CALL ebr.create_edition('v3');
CALL ebr.grant_use('v3', 'public');
CALL ebr.set_edition('v3');

CREATE TEMP TABLE result (metric text, us_per_op numeric);

-- 1. current edition, derived from search_path
DO $$
DECLARE t0 timestamptz := clock_timestamp(); x text;
BEGIN
    FOR i IN 1..20000 LOOP x := ebr.current_edition(); END LOOP;
    INSERT INTO result VALUES ('ebr.current_edition()', round(extract(epoch FROM clock_timestamp() - t0) * 1e6 / 20000, 2));
END $$;

-- 2. SYS_CONTEXT
DO $$
DECLARE t0 timestamptz := clock_timestamp(); x text;
BEGIN
    FOR i IN 1..20000 LOOP x := ebr.sys_context('USERENV', 'CURRENT_EDITION_NAME'); END LOOP;
    INSERT INTO result VALUES ('ebr.sys_context(...)', round(extract(epoch FROM clock_timestamp() - t0) * 1e6 / 20000, 2));
END $$;

-- 3. edition switches
DO $$
DECLARE t0 timestamptz := clock_timestamp();
BEGIN
    FOR i IN 1..2000 LOOP
        CALL ebr.set_edition(CASE WHEN i % 2 = 0 THEN 'v3' ELSE 'v2' END);
    END LOOP;
    INSERT INTO result VALUES ('CALL ebr.set_edition(...)', round(extract(epoch FROM clock_timestamp() - t0) * 1e6 / 2000, 2));
END $$;
CALL ebr.set_edition('v3');

-- 4. statements with schema-qualified editioned references (parse + analyze + hook), and the
--    same statements unqualified, for comparison
DO $$
DECLARE t0 timestamptz := clock_timestamp(); x int;
BEGIN
    FOR i IN 1..5000 LOOP EXECUTE 'SELECT app.f1() + app.f2() + (SELECT n FROM app.v3)' INTO x; END LOOP;
    INSERT INTO result VALUES ('query, 3 qualified references', round(extract(epoch FROM clock_timestamp() - t0) * 1e6 / 5000, 2));
END $$;
DO $$
DECLARE t0 timestamptz := clock_timestamp(); x int;
BEGIN
    FOR i IN 1..5000 LOOP EXECUTE 'SELECT f1() + f2() + (SELECT n FROM v3)' INTO x; END LOOP;
    INSERT INTO result VALUES ('query, 3 unqualified references', round(extract(epoch FROM clock_timestamp() - t0) * 1e6 / 5000, 2));
END $$;

-- 5. editioned DDL: new versions in v3 (event triggers, new-version handling, grants)
DO $$
DECLARE t0 timestamptz := clock_timestamp();
BEGIN
    FOR i IN 1..100 LOOP
        EXECUTE format('CREATE OR REPLACE FUNCTION f%s() RETURNS int LANGUAGE sql AS ''SELECT %s''', i, i * 10);
    END LOOP;
    INSERT INTO result VALUES ('CREATE FUNCTION (new version)', round(extract(epoch FROM clock_timestamp() - t0) * 1e6 / 100, 2));
END $$;
DO $$
DECLARE t0 timestamptz := clock_timestamp();
BEGIN
    FOR i IN 1..100 LOOP
        EXECUTE format('CREATE OR REPLACE VIEW v%s AS SELECT %s AS n', i, i * 10);
    END LOOP;
    INSERT INTO result VALUES ('CREATE VIEW (new version)', round(extract(epoch FROM clock_timestamp() - t0) * 1e6 / 100, 2));
END $$;

-- 6. create and drop an edition (one enabled schema)
CALL ebr.set_edition('v3');
DO $$
DECLARE t0 timestamptz := clock_timestamp();
BEGIN
    FOR i IN 1..50 LOOP
        CALL ebr.create_edition('tmp');
        CALL ebr.drop_edition('tmp');
    END LOOP;
    INSERT INTO result VALUES ('create_edition + drop_edition', round(extract(epoch FROM clock_timestamp() - t0) * 1e6 / 50, 2));
END $$;

SELECT metric, us_per_op FROM result;
