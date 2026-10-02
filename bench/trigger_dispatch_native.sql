-- NFR-03, step 1 of the native track: PL/pgSQL dispatch versus the C library pg_ebr_native.
-- Per-row cost of the edition check, best of 3 runs, for:
--   bulk     one INSERT of 100,000 rows
--   single   20,000 single-row INSERT statements (each a new command)
--   5 vers   bulk insert into a table carrying 5 versions of one trigger (4 editions)
-- Baselines: no trigger, and the same trigger as a plain (non-editioned) trigger.
\set QUIET on
SET client_min_messages = warning;
DROP DATABASE IF EXISTS ebrbench;
CREATE DATABASE ebrbench;
\c ebrbench
SET client_min_messages = warning;
CREATE EXTENSION pg_ebr;
CREATE SCHEMA app;
CREATE SCHEMA plain;   -- baselines live in a schema WITHOUT editions (otherwise existing triggers become editioned)
CREATE FUNCTION app.bump() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN NEW.v := NEW.v + 1; RETURN NEW; END $$;
CREATE TABLE plain.t_none (id int, v int);
CREATE TABLE plain.t_plain (id int, v int);
CREATE FUNCTION plain.bump() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN NEW.v := NEW.v + 1; RETURN NEW; END $$;
CREATE TRIGGER bump BEFORE INSERT ON plain.t_plain FOR EACH ROW EXECUTE FUNCTION plain.bump();
CALL ebr.enable_editions('app');
CALL ebr.set_edition('ora$base');
CREATE TABLE t_ed (id int, v int);
CREATE TRIGGER bump BEFORE INSERT ON t_ed FOR EACH ROW EXECUTE FUNCTION app.bump();
CREATE TABLE t_multi (id int, v int);
CREATE TRIGGER bump BEFORE INSERT ON t_multi FOR EACH ROW EXECUTE FUNCTION app.bump();
CALL ebr.create_edition('v2'); CALL ebr.create_edition('v3'); CALL ebr.create_edition('v4');
CALL ebr.set_edition('v2'); CREATE OR REPLACE TRIGGER bump BEFORE INSERT ON t_multi FOR EACH ROW EXECUTE FUNCTION app.bump();
CALL ebr.set_edition('v3'); CREATE OR REPLACE TRIGGER bump BEFORE INSERT ON t_multi FOR EACH ROW EXECUTE FUNCTION app.bump();
CALL ebr.set_edition('v4'); CREATE OR REPLACE TRIGGER bump BEFORE INSERT ON t_multi FOR EACH ROW EXECUTE FUNCTION app.bump();
CALL ebr.set_edition('v3'); CREATE TRIGGER bump2 BEFORE INSERT ON t_multi FOR EACH ROW EXECUTE FUNCTION app.bump();
CREATE TABLE public.bench_result (dispatch text, variant text, run int, ms numeric, rows int, fired text);
CREATE PROCEDURE public.run(p_dispatch text, p_variant text, p_table text, p_edition text, p_mode text) LANGUAGE plpgsql AS $$
DECLARE t0 timestamptz; i int; j int; fired_s text; n int := CASE p_mode WHEN 'single' THEN 20000 ELSE 100000 END;
BEGIN
  CALL ebr.set_edition(p_edition);
  FOR i IN 1..3 LOOP
    EXECUTE format('TRUNCATE %s', p_table);
    t0 := clock_timestamp();
    IF p_mode = 'single' THEN
      FOR j IN 1..n LOOP EXECUTE format('INSERT INTO %s VALUES ($1, $1)', p_table) USING j; END LOOP;
    ELSE
      EXECUTE format('INSERT INTO %s SELECT g, g FROM generate_series(1, %s) g', p_table, n);
    END IF;
    INSERT INTO public.bench_result VALUES (p_dispatch, p_variant, i, extract(epoch FROM clock_timestamp() - t0) * 1000, n, NULL);
    -- correctness: how many times the trigger body ran per row (v - id)
    EXECUTE format('SELECT string_agg(DISTINCT (v - id)::text, '','') FROM %s', p_table) INTO fired_s;
    UPDATE public.bench_result SET fired = fired_s WHERE dispatch = p_dispatch AND variant = p_variant AND run = i;
  END LOOP;
END $$;
CALL public.run('-', 'bulk   no trigger', 'plain.t_none', 'ora$base', 'bulk');
CALL public.run('-', 'bulk   plain trigger', 'plain.t_plain', 'ora$base', 'bulk');
CALL public.run('-', 'single no trigger', 'plain.t_none', 'ora$base', 'single');
CALL public.run('-', 'single plain trigger', 'plain.t_plain', 'ora$base', 'single');
-- (top-level calls: an edition switch is refused once a transaction has written, R-05)
CALL ebr.set_native_dispatch(false);
CALL public.run('plpgsql', 'bulk   editioned, root edition', 't_ed', 'ora$base', 'bulk');
CALL public.run('plpgsql', 'bulk   editioned, child edition v4', 't_ed', 'v4', 'bulk');
CALL public.run('plpgsql', 'bulk   5 versions, edition v4', 't_multi', 'v4', 'bulk');
CALL public.run('plpgsql', 'single editioned, child edition v4', 't_ed', 'v4', 'single');
CALL ebr.set_native_dispatch(true);
CALL public.run('c', 'bulk   editioned, root edition', 't_ed', 'ora$base', 'bulk');
CALL public.run('c', 'bulk   editioned, child edition v4', 't_ed', 'v4', 'bulk');
CALL public.run('c', 'bulk   5 versions, edition v4', 't_multi', 'v4', 'bulk');
CALL public.run('c', 'single editioned, child edition v4', 't_ed', 'v4', 'single');
-- baseline again at the end, to expose any order or warm-up effect
CALL public.run('-', 'bulk   plain trigger (again, last)', 'plain.t_plain', 'ora$base', 'bulk');
\set QUIET off
\pset footer off
\echo '== trigger bodies executed per row (must be 0 without trigger, 1 for one trigger, 2 for t_multi in v4)'
SELECT dispatch, variant, string_agg(DISTINCT fired, ',') AS fired_per_row FROM public.bench_result GROUP BY 1, 2 ORDER BY 2, 1;
\echo '== per-row cost (best of 3), microseconds'
WITH b AS (SELECT dispatch, variant, min(ms) * 1000 / max(rows) AS us FROM public.bench_result GROUP BY 1, 2),
     base AS (SELECT variant, us FROM b WHERE variant LIKE '%plain trigger')   -- first baseline run
SELECT b.variant, b.dispatch, round(b.us, 2) AS us_per_row,
       round(b.us - (SELECT us FROM base WHERE base.variant = split_part(b.variant, ' ', 1) || CASE WHEN b.variant LIKE 'single%' THEN ' plain trigger' ELSE '   plain trigger' END), 2) AS dispatch_overhead_us
FROM b ORDER BY split_part(b.variant, ' ', 1), b.variant, b.dispatch;
\echo '== C versus PL/pgSQL dispatch overhead'
WITH b AS (SELECT dispatch, variant, min(ms) * 1000 / max(rows) AS us FROM public.bench_result GROUP BY 1, 2),
     o AS (SELECT b.variant, b.dispatch,
                  b.us - (SELECT p.us FROM b p WHERE p.variant = CASE WHEN b.variant LIKE 'single%' THEN 'single plain trigger' ELSE 'bulk   plain trigger' END) AS ov
           FROM b WHERE b.dispatch <> '-')
SELECT variant, round(max(ov) FILTER (WHERE dispatch = 'plpgsql'), 2) AS plpgsql_us, round(max(ov) FILTER (WHERE dispatch = 'c'), 2) AS c_us,
       round(max(ov) FILTER (WHERE dispatch = 'plpgsql') / nullif(max(ov) FILTER (WHERE dispatch = 'c'), 0), 1) AS speedup
FROM o GROUP BY variant ORDER BY variant;
SELECT version();
\c postgres
DROP DATABASE ebrbench;
