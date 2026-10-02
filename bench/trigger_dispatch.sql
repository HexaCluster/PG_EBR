-- NFR-03: per-row cost of editioned trigger dispatch (WHEN ebr.trigger_fires(id)).
-- Same 100,000-row INSERT into: (a) no trigger, (b) a plain trigger, (c) the same trigger as an
-- editioned trigger version, (d) the version plus a second edition in the chain. Best of 3 runs.
\set QUIET on
SET client_min_messages = warning;
DROP DATABASE IF EXISTS ebrbench;
CREATE DATABASE ebrbench;
\c ebrbench
SET client_min_messages = warning;
CREATE EXTENSION pg_ebr;
CREATE SCHEMA app;
CREATE SCHEMA plain;   -- baselines live in a schema WITHOUT editions (otherwise existing triggers become editioned)
CREATE TABLE plain.t_none (id int, v int);
CREATE TABLE plain.t_plain (id int, v int);
CREATE FUNCTION app.bump() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN NEW.v := NEW.v + 1; RETURN NEW; END $$;
CREATE FUNCTION plain.bump() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN NEW.v := NEW.v + 1; RETURN NEW; END $$;
CREATE TRIGGER bump BEFORE INSERT ON plain.t_plain FOR EACH ROW EXECUTE FUNCTION plain.bump();
CALL ebr.enable_editions('app');
CALL ebr.set_edition('ora$base');
CREATE TABLE t_ed (id int, v int);
CREATE TRIGGER bump BEFORE INSERT ON t_ed FOR EACH ROW EXECUTE FUNCTION app.bump();
CREATE TABLE bench_result (variant text, run int, ms numeric);
CREATE PROCEDURE run(p_variant text, p_table text) LANGUAGE plpgsql AS $$
DECLARE t0 timestamptz; i int;
BEGIN
  FOR i IN 1..3 LOOP
    EXECUTE format('TRUNCATE %s', p_table);
    t0 := clock_timestamp();
    EXECUTE format('INSERT INTO %s SELECT g, g FROM generate_series(1, 100000) g', p_table);
    INSERT INTO bench_result VALUES (p_variant, i, extract(epoch FROM clock_timestamp() - t0) * 1000);
  END LOOP;
END $$;
CALL run('a no trigger', 'plain.t_none');
CALL run('b plain trigger', 'plain.t_plain');
CALL run('c editioned trigger, root edition', 'app.t_ed');
CALL ebr.create_edition('v2');
CALL ebr.set_edition('v2');
CALL run('d editioned trigger, seen from child edition', 'app.t_ed');
\set QUIET off
\pset footer off
SELECT variant, round(min(ms), 1) AS best_ms, round(min(ms) * 1000 / 100000, 2) AS us_per_row FROM bench_result GROUP BY variant ORDER BY variant;
SELECT round((min(ms) FILTER (WHERE variant LIKE 'c%') - min(ms) FILTER (WHERE variant LIKE 'b%')) * 1000 / 100000, 2) AS dispatch_us_per_row_root,
       round((min(ms) FILTER (WHERE variant LIKE 'd%') - min(ms) FILTER (WHERE variant LIKE 'b%')) * 1000 / 100000, 2) AS dispatch_us_per_row_child
FROM bench_result;
SELECT version();
\c postgres
DROP DATABASE ebrbench;
