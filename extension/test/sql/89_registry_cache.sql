-- The backend's cache of the registry, when the registry changes at an inconvenient moment.
\i test/reset.sql
CREATE EXTENSION IF NOT EXISTS dblink;
CREATE SCHEMA hr;
CALL ebr.enable_editions('hr');
CALL ebr.set_edition('ora$base');
CREATE TABLE t (id int, seen text);
CREATE FUNCTION tf() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN NEW.seen := 'base'; RETURN NEW; END $$;
CREATE FUNCTION tf2() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN NEW.seen := 'v2'; RETURN NEW; END $$;
CREATE TRIGGER tr BEFORE INSERT ON t FOR EACH ROW EXECUTE FUNCTION tf();
CREATE FUNCTION f() RETURNS text LANGUAGE sql AS $$ SELECT 'f' $$;
CREATE VIEW vw AS SELECT 'vw'::text AS x;
CALL ebr.create_edition('v2');
CALL ebr.set_edition('v2');

-- 1. Another session changes edition v2 while this one is in a REPEATABLE READ transaction. The
-- change must be seen at the latest when that transaction ends.
INSERT INTO t VALUES (1);
SELECT hr.f(), x FROM hr.vw;
SELECT dblink_connect('other', 'dbname=' || current_database() || ' port=' || current_setting('port') || ' user=postgres');
BEGIN ISOLATION LEVEL REPEATABLE READ;
SELECT count(*) > 0 AS snapshot_taken FROM pg_class;
SELECT dblink_exec('other', $$CALL ebr.set_edition('v2')$$);
SELECT dblink_exec('other', $$CREATE OR REPLACE TRIGGER tr BEFORE INSERT ON hr.t FOR EACH ROW EXECUTE FUNCTION hr.tf2()$$);
SELECT dblink_exec('other', $$CALL ebr.drop_object('FUNCTION', 'f()')$$);
SELECT dblink_exec('other', $$CALL ebr.drop_object('VIEW', 'vw')$$);
INSERT INTO t VALUES (2);
DO $$ BEGIN PERFORM hr.f(); EXCEPTION WHEN undefined_function THEN NULL; END $$;
DO $$ BEGIN PERFORM x FROM hr.vw; EXCEPTION WHEN undefined_table THEN NULL; END $$;
COMMIT;
INSERT INTO t VALUES (3);
SELECT ebr_test.eq((SELECT seen FROM t WHERE id = 3), 'v2', 'the trigger created meanwhile fires after the transaction');
SELECT ebr_test.err('SELECT hr.f()', '42883', 'the function dropped meanwhile is gone after the transaction', 'does not exist');
SELECT ebr_test.err('SELECT x FROM hr.vw', '42P01', 'the view dropped meanwhile is gone after the transaction', 'does not exist');
SELECT dblink_disconnect('other');

-- 2. An invalidation that arrives while the cache is being loaded, every time (servers built with
-- assertions only: elsewhere the setting accepts nothing but 0).
SELECT version_id AS id FROM ebr.trigger_version WHERE edition_name = 'v2' \gset
SELECT set_config(name, least(max_val::int, 1)::text, false) FROM pg_settings WHERE name = 'debug_discard_caches' \gset
SELECT ebr.trigger_fires(:id) AS fires \gset
RESET debug_discard_caches;
SELECT ebr_test.eq(:'fires'::boolean, true, 'the trigger fires whatever is invalidated meanwhile');
SELECT ebr_test.err('CALL ebr.grant_admin(NULL)', '22004', 'a NULL role is refused', 'must not be null');
RESET search_path;
