-- R-21: row triggers on an editioning view fire for the rows written through the view, whatever
-- part of the statement writes them, and only for those.
\i test/reset.sql
CREATE SCHEMA hr;
CALL ebr.enable_editions('hr');
CALL ebr.set_edition('ora$base');
CREATE TABLE a_ (id int PRIMARY KEY, x text);
CREATE TABLE b_ (id int PRIMARY KEY, y text);
CREATE TABLE log_ (n serial, msg text);
CALL ebr.create_editioning_view($$CREATE VIEW a AS SELECT id AS aid, x AS ax FROM a_$$);
CALL ebr.create_editioning_view($$CREATE VIEW b AS SELECT id AS bid, y AS bz FROM b_$$);
CREATE FUNCTION fa() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN INSERT INTO log_ (msg) VALUES (TG_WHEN || ' ' || TG_TABLE_NAME || ' ' || TG_OP || ' ' || coalesce(NEW.aid, OLD.aid)); RETURN coalesce(NEW, OLD); END $$;
CREATE FUNCTION fb() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN INSERT INTO log_ (msg) VALUES (TG_WHEN || ' ' || TG_TABLE_NAME || ' ' || TG_OP || ' ' || coalesce(NEW.bid, OLD.bid)); RETURN coalesce(NEW, OLD); END $$;
CREATE TRIGGER ta1 BEFORE INSERT OR UPDATE OR DELETE ON a FOR EACH ROW EXECUTE FUNCTION fa();
CREATE TRIGGER ta2 AFTER INSERT OR UPDATE OR DELETE ON a FOR EACH ROW EXECUTE FUNCTION fa();
CREATE TRIGGER tb1 BEFORE INSERT OR UPDATE OR DELETE ON b FOR EACH ROW EXECUTE FUNCTION fb();
CREATE TRIGGER tb2 AFTER INSERT OR UPDATE OR DELETE ON b FOR EACH ROW EXECUTE FUNCTION fb();
CREATE FUNCTION ebr_test.logged() RETURNS text LANGUAGE plpgsql AS $$
DECLARE r text; BEGIN SELECT coalesce(string_agg(msg, ', ' ORDER BY msg), 'nothing') INTO r FROM hr.log_; DELETE FROM hr.log_; RETURN r; END $$;
-- in a WITH clause
WITH i AS (INSERT INTO a VALUES (1, 'x') RETURNING aid) SELECT * FROM i;
SELECT ebr_test.eq(ebr_test.logged(), 'AFTER a INSERT 1, BEFORE a INSERT 1', 'WITH, read by the statement');
WITH i AS (INSERT INTO a VALUES (2, 'x')) SELECT 1 AS one;
SELECT ebr_test.eq(ebr_test.logged(), 'AFTER a INSERT 2, BEFORE a INSERT 2', 'WITH, not read by the statement');
WITH u AS (UPDATE a SET ax = 'u' WHERE aid = 1), d AS (DELETE FROM a WHERE aid = 2) SELECT 1 AS one;
SELECT ebr_test.eq(ebr_test.logged(), 'AFTER a DELETE 2, AFTER a UPDATE 1, BEFORE a DELETE 2, BEFORE a UPDATE 1', 'UPDATE and DELETE in WITH');
-- two views in one statement
WITH i AS (INSERT INTO a VALUES (3, 'x') RETURNING aid) INSERT INTO b SELECT aid, 'y' FROM i;
SELECT ebr_test.eq(ebr_test.logged(), 'AFTER a INSERT 3, AFTER b INSERT 3, BEFORE a INSERT 3, BEFORE b INSERT 3', 'two editioning views');
-- the view and its table in one statement, both ways round
WITH i AS (INSERT INTO a VALUES (4, 'view') RETURNING aid) INSERT INTO a_ SELECT aid + 1, 'direct' FROM i;
SELECT ebr_test.eq(ebr_test.logged(), 'AFTER a INSERT 4, BEFORE a INSERT 4', 'view in WITH, table in the statement');
WITH i AS (INSERT INTO a_ VALUES (6, 'direct') RETURNING id) INSERT INTO a SELECT id + 1, 'view' FROM i;
SELECT ebr_test.eq(ebr_test.logged(), 'AFTER a INSERT 7, BEFORE a INSERT 7', 'table in WITH, view in the statement');
-- the view is only read
INSERT INTO a_ SELECT aid + 100, ax FROM a WHERE aid = 1;
UPDATE a_ SET x = a.ax FROM a WHERE a.aid = a_.id AND a_.id = 101;
SELECT ebr_test.eq(ebr_test.logged(), 'nothing', 'a view that is read does not count');
-- MERGE, ON CONFLICT and a view over the editioning view
CREATE VIEW over_a AS SELECT aid AS oid_, ax FROM a;
WITH i AS (INSERT INTO over_a VALUES (8, 'over')) SELECT 1 AS one;
WITH i AS (INSERT INTO a VALUES (8, 'again') ON CONFLICT (aid) DO UPDATE SET ax = excluded.ax) SELECT 1 AS one;
MERGE INTO a USING (VALUES (8), (9)) s(i) ON a.aid = s.i WHEN MATCHED THEN DELETE WHEN NOT MATCHED THEN INSERT VALUES (i, 'm');
SELECT ebr_test.eq(ebr_test.logged(),
  'AFTER a DELETE 8, AFTER a INSERT 8, AFTER a INSERT 9, AFTER a UPDATE 8, BEFORE a DELETE 8, BEFORE a INSERT 8, BEFORE a INSERT 8, BEFORE a INSERT 9, BEFORE a UPDATE 8',
  'view over the view, ON CONFLICT, MERGE');
EXPLAIN (ANALYZE, COSTS OFF, TIMING OFF, SUMMARY OFF, BUFFERS OFF) WITH i AS (INSERT INTO a VALUES (10, 'x')) INSERT INTO b VALUES (10, 'y');
SELECT ebr_test.eq(ebr_test.logged(), 'AFTER a INSERT 10, AFTER b INSERT 10, BEFORE a INSERT 10, BEFORE b INSERT 10', 'EXPLAIN ANALYZE');
-- more nested queries than the old limit of 128
CREATE FUNCTION rec(n int) RETURNS int LANGUAGE plpgsql AS $$
DECLARE r int; BEGIN IF n = 0 THEN INSERT INTO a VALUES (11, 'deep'); RETURN 0; END IF; SELECT rec(n - 1) INTO r; RETURN r; END $$;
SELECT rec(200);
SELECT ebr_test.eq(ebr_test.logged(), 'AFTER a INSERT 11, BEFORE a INSERT 11', '200 nested queries');
-- DML of the trigger function itself: direct, through a view, and after an error
CREATE FUNCTION fa_nested() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF NEW.aid < 1000 THEN
    INSERT INTO a_ VALUES (NEW.aid + 1000, 'direct');
    INSERT INTO b VALUES (NEW.aid, 'from a');
    BEGIN INSERT INTO a VALUES (NEW.aid + 1000, 'duplicate'); EXCEPTION WHEN unique_violation THEN NULL; END;
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER ta0 BEFORE INSERT ON a FOR EACH ROW EXECUTE FUNCTION fa_nested();
WITH i AS (INSERT INTO a VALUES (12, 'x'), (13, 'x')) SELECT 1 AS one;
SELECT ebr_test.eq(ebr_test.logged(),
  'AFTER a INSERT 12, AFTER a INSERT 13, AFTER b INSERT 12, AFTER b INSERT 13, BEFORE a INSERT 12, BEFORE a INSERT 13, BEFORE b INSERT 12, BEFORE b INSERT 13',
  'DML run by the trigger function');
-- an error leaves no context behind
SELECT ebr_test.err($$INSERT INTO a VALUES (12, 'x')$$, '23505', 'duplicate through the view');
INSERT INTO a_ VALUES (14, 'direct');
SELECT ebr_test.eq(ebr_test.logged(), 'nothing', 'direct DML after an error');
-- a cursor over DML through the view, read row by row
DO $$ DECLARE r record; BEGIN
  FOR r IN INSERT INTO b SELECT g, 'y' FROM generate_series(20, 22) g RETURNING bid LOOP
    INSERT INTO b_ VALUES (r.bid + 100, 'direct');
  END LOOP; END $$;
SELECT ebr_test.eq(ebr_test.logged(), 'AFTER b INSERT 20, AFTER b INSERT 21, AFTER b INSERT 22, BEFORE b INSERT 20, BEFORE b INSERT 21, BEFORE b INSERT 22', 'direct DML while a cursor over DML through the view is open');
RESET search_path;
