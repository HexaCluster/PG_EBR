-- A statement with several schema-qualified names resolves all of them in the session's edition,
-- whatever DDL other sessions commit meanwhile. The other session creates and drops an unrelated
-- table in a loop; before the fix more than 100 of these statements mixed two editions.
\i test/reset.sql
CREATE EXTENSION dblink;
CREATE SCHEMA hr;
CALL ebr.enable_editions('hr');
CALL ebr.set_edition('ora$base');
DO $$ BEGIN FOR i IN 1..6 LOOP
  EXECUTE format('CREATE FUNCTION f%s() RETURNS text LANGUAGE sql AS ''SELECT ''''base''''''', i);
  EXECUTE format('CREATE VIEW v%s AS SELECT ''base''::text AS x', i);
END LOOP; END $$;
CALL ebr.create_edition('v2');
CALL ebr.set_edition('v2');
DO $$ BEGIN FOR i IN 1..6 LOOP
  EXECUTE format('CREATE OR REPLACE FUNCTION f%s() RETURNS text LANGUAGE sql AS ''SELECT ''''v2''''''', i);
  EXECUTE format('CREATE OR REPLACE VIEW v%s AS SELECT ''v2''::text AS x', i);
END LOOP; END $$;
SELECT dblink_connect('noise', 'dbname=' || current_database() || ' port=' || current_setting('port') || ' user=postgres');
SELECT dblink_send_query('noise', $$DO $d$ BEGIN
  FOR i IN 1..600 LOOP CREATE TABLE public.ebr_noise (id int); COMMIT; DROP TABLE public.ebr_noise; COMMIT; END LOOP; END $d$ $$);
CREATE TABLE ebr_test.result (statements int, mixed int);
-- one transaction per statement: a lock already held does not read the invalidation queue
DO $$
DECLARE r text; n int := 0; mixed int := 0;
BEGIN
  WHILE public.dblink_is_busy('noise') = 1 OR n < 1000 LOOP
    EXECUTE 'SELECT a.x || b.x || c.x || d.x || e.x || f.x || hr.f1() || hr.f2() || hr.f3() || hr.f4() || hr.f5() || hr.f6()'
            ' FROM hr.v1 a, hr.v2 b, hr.v3 c, hr.v4 d, hr.v5 e, hr.v6 f' INTO r;
    n := n + 1;
    IF r <> repeat('v2', 12) THEN mixed := mixed + 1; END IF;
    COMMIT;
  END LOOP;
  INSERT INTO ebr_test.result VALUES (n, mixed);
END $$;
SELECT ebr_test.eq((SELECT statements >= 1000 FROM ebr_test.result), true, 'statements were run during the DDL');
SELECT ebr_test.eq((SELECT mixed FROM ebr_test.result), 0, 'no statement mixes two editions');
SELECT * FROM dblink_get_result('noise') AS r(x text);
SELECT dblink_disconnect('noise');
RESET search_path;
