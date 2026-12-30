-- Two sessions attach one function to a crossedition and to a regular trigger at the same time.
-- The second one waits and is refused. A registry that is already ambiguous only stops the
-- function concerned, never the other queries of the database.
\i test/reset.sql
CREATE EXTENSION dblink;
CREATE SCHEMA hr;
CALL ebr.enable_editions('hr');
CALL ebr.set_edition('ora$base');
CREATE TABLE t (id int);
CREATE TABLE t2 (id int);
CREATE FUNCTION public.outside() RETURNS int LANGUAGE plpgsql AS $$ BEGIN RETURN 1; END $$;
CALL ebr.create_edition('v2');
CALL ebr.set_edition('v2');
CREATE FUNCTION fx() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN RETURN NEW; END $$;
SET client_min_messages = warning;
-- run p_first in session a and p_second in session b while a's transaction is still open; returns b's error
CREATE FUNCTION ebr_test.race(p_first text, p_second text, p_isolation text) RETURNS text LANGUAGE plpgsql AS $f$
DECLARE conn text := 'dbname=' || current_database() || ' port=' || current_setting('port') || ' user=postgres';
        pid_b int; msg text; r text;
BEGIN
  PERFORM public.dblink_connect('a', conn), public.dblink_connect('b', conn);
  PERFORM public.dblink_exec('a', $$CALL ebr.set_edition('v2')$$), public.dblink_exec('b', $$CALL ebr.set_edition('v2')$$);
  SELECT pid INTO pid_b FROM public.dblink('b', 'SELECT pg_backend_pid()') x(pid int);
  PERFORM public.dblink_exec('b', 'BEGIN ISOLATION LEVEL ' || p_isolation);
  PERFORM * FROM public.dblink('b', 'SELECT count(*) FROM ebr.edition') x(n bigint);   -- takes b's snapshot
  PERFORM public.dblink_exec('a', 'BEGIN'), public.dblink_exec('a', p_first);
  PERFORM public.dblink_send_query('b', p_second);
  FOR i IN 1..500 LOOP
    EXIT WHEN cardinality(pg_blocking_pids(pid_b)) > 0;
    PERFORM pg_sleep(0.01);
  END LOOP;
  PERFORM public.dblink_exec('a', 'COMMIT');
  BEGIN
    PERFORM * FROM public.dblink_get_result('b') x(res text);
  EXCEPTION WHEN OTHERS THEN
    msg := SQLERRM;
  END;
  PERFORM * FROM public.dblink_get_result('b', false) x(res text);
  PERFORM public.dblink_exec('b', CASE WHEN msg IS NULL THEN 'COMMIT' ELSE 'ROLLBACK' END);
  PERFORM public.dblink_disconnect('a'), public.dblink_disconnect('b');
  RETURN coalesce(msg, 'no error');
END $f$;
SELECT ebr_test.race($$CALL ebr.create_crossedition_trigger('forward', 'CREATE TRIGGER x1 BEFORE INSERT ON hr.t FOR EACH ROW EXECUTE FUNCTION fx()')$$,
                     $$CREATE TRIGGER r1 BEFORE INSERT ON hr.t2 FOR EACH ROW EXECUTE FUNCTION fx()$$, 'READ COMMITTED');
CREATE FUNCTION fy() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN RETURN NEW; END $$;
SELECT ebr_test.race($$CALL ebr.create_crossedition_trigger('reverse', 'CREATE TRIGGER x2 BEFORE INSERT ON hr.t FOR EACH ROW EXECUTE FUNCTION fy()')$$,
                     $$CREATE TRIGGER r2 BEFORE INSERT ON hr.t2 FOR EACH ROW EXECUTE FUNCTION fy()$$, 'REPEATABLE READ');
SELECT ebr_test.eq((SELECT count(*)::int FROM ebr.trigger_version WHERE trigger_name IN ('r1', 'r2')), 0, 'the regular triggers were refused');
SELECT ebr_test.eq(public.outside(), 1, 'other functions run');
-- a registry made ambiguous by an earlier version
CREATE FUNCTION fz() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN RETURN NEW; END $$;
CREATE TABLE t3 (id int);
CREATE TRIGGER z1 BEFORE INSERT ON t FOR EACH ROW EXECUTE FUNCTION fz();
CREATE TRIGGER z2 BEFORE INSERT ON t3 FOR EACH ROW EXECUTE FUNCTION fz();
UPDATE ebr.trigger_version SET kind = 'forward' WHERE trigger_name = 'z1';
SELECT ebr_test.eq(public.outside(), 1, 'ambiguous registry: other functions still run');
SELECT ebr_test.err($$INSERT INTO t3 VALUES (1)$$, '55000', 'ambiguous registry: only the shared function is refused', 'more than one trigger context');
DROP TRIGGER z1 ON t;
INSERT INTO t3 VALUES (1);
SELECT ebr_test.eq((SELECT count(*)::int FROM t3), 1, 'dropping one of the triggers repairs it');
RESET search_path;
