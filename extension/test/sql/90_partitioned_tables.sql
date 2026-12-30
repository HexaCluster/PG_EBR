-- Row triggers and editioning views on partitioned tables. PostgreSQL clones the row triggers of a
-- partitioned table on each partition: only the trigger of the table itself is a version.
\i test/reset.sql
CREATE SCHEMA hr;
SET search_path = hr;
CREATE TABLE m (id int PRIMARY KEY, dropped int, amount int, seen text) PARTITION BY RANGE (id);
ALTER TABLE m DROP COLUMN dropped;
CREATE TABLE m1 PARTITION OF m FOR VALUES FROM (0) TO (100);
-- other column positions, and one more level
CREATE TABLE m2 (seen text, amount int, id int NOT NULL PRIMARY KEY) PARTITION BY RANGE (id);
CREATE TABLE m2a (amount int, id int NOT NULL PRIMARY KEY, seen text);
ALTER TABLE m2 ATTACH PARTITION m2a FOR VALUES FROM (100) TO (150);
CREATE TABLE m2b PARTITION OF m2 FOR VALUES FROM (150) TO (200);
ALTER TABLE m ATTACH PARTITION m2 FOR VALUES FROM (100) TO (200);
CREATE FUNCTION tf() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN NEW.seen := 'base'; RETURN NEW; END $$;
CREATE TRIGGER tr BEFORE INSERT ON m FOR EACH ROW EXECUTE FUNCTION tf();
ALTER TABLE m2b DISABLE TRIGGER tr;
CREATE VIEW ebr_test.states AS
SELECT tgrelid::regclass::text AS tab, tgname::text AS trg, tgenabled FROM pg_trigger tg JOIN pg_class c ON c.oid = tgrelid
WHERE relnamespace = 'hr'::regnamespace AND NOT tgisinternal;

CALL ebr.enable_editions('hr');
SELECT * FROM ebr_test.states ORDER BY 1, 2;
SELECT ebr_test.eq((SELECT count(*)::int FROM ebr.trigger_version), 1, 'the clones are not versions');
CALL ebr.set_edition('ora$base');
CALL ebr.create_edition('v2');
CALL ebr.set_edition('v2');
CREATE OR REPLACE FUNCTION tf() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN NEW.seen := 'v2'; RETURN NEW; END $$;
INSERT INTO m (id) VALUES (1), (101), (151);
CALL ebr.set_edition('ora$base');
INSERT INTO m (id) VALUES (2), (102), (152);
SELECT ebr_test.eq((SELECT string_agg(id || ':' || coalesce(seen, '-'), ' ' ORDER BY id) FROM m),
                   '1:v2 2:base 101:v2 102:base 151:- 152:-', 'each edition fires its version; the disabled partition stays so');

-- a partition created, attached and detached after the schema was enabled
CALL ebr.set_edition('v2');
CREATE TABLE m3 PARTITION OF m FOR VALUES FROM (200) TO (300);
INSERT INTO m (id) VALUES (201);
CREATE TABLE m4 (LIKE m);
ALTER TABLE m ATTACH PARTITION m4 FOR VALUES FROM (300) TO (400);
INSERT INTO m (id) VALUES (301);
SELECT ebr_test.eq((SELECT string_agg(seen, ' ') FROM m WHERE id > 200), 'v2 v2', 'new partitions have the triggers');
ALTER TABLE m DETACH PARTITION m4;
SELECT ebr_test.eq((SELECT count(*)::int FROM ebr_test.states WHERE tab = 'm4'), 0, 'a detached partition loses them');

-- the logical name works on a partition too, for the current edition
ALTER TABLE m1 DISABLE TRIGGER tr;
SELECT * FROM ebr_test.states WHERE tab IN ('m', 'm1') ORDER BY 1, 2;
CALL ebr.set_trigger_enabled('tr', 'm1', true);
SELECT ebr_test.eq((SELECT tgenabled::text FROM ebr_test.states WHERE tab = 'm1' AND trg = 'tr$v2'), 'O', 'enabled again');
SELECT ebr_test.err('ALTER TABLE m1 DISABLE TRIGGER "tr$ora$base"', '55000', 'the version of another edition is protected on a partition', 'belongs to edition');

-- row triggers on an editioning view
CREATE TABLE log (n int GENERATED ALWAYS AS IDENTITY, x text);
CALL ebr.create_editioning_view('CREATE VIEW mv AS SELECT amount AS a, id FROM m');
CREATE FUNCTION evb() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN
  IF TG_OP = 'DELETE' THEN RETURN OLD; END IF; NEW.a := NEW.a * 2; RETURN NEW; END $$;
CREATE FUNCTION eva() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN
  INSERT INTO log (x) VALUES (concat_ws(' ', TG_OP, TG_TABLE_NAME, TG_NAME, 'old', OLD.id, OLD.a, 'new', NEW.id, NEW.a)); RETURN NULL; END $$;
CREATE TRIGGER evb BEFORE INSERT OR UPDATE OF a OR DELETE ON mv FOR EACH ROW EXECUTE FUNCTION evb();
CREATE TRIGGER eva AFTER INSERT OR UPDATE OR DELETE ON mv FOR EACH ROW EXECUTE FUNCTION eva();
INSERT INTO mv (id, a) VALUES (10, 1), (110, 2), (160, 3);
UPDATE mv SET a = a + 1 WHERE id IN (10, 110, 160);
DELETE FROM mv WHERE id = 110;
INSERT INTO m (id, amount) VALUES (11, 1), (111, 1);
SELECT x FROM log ORDER BY n;
SELECT ebr_test.eq((SELECT string_agg(id || ':' || amount, ' ' ORDER BY id) FROM m WHERE amount IS NOT NULL),
                   '10:6 11:1 111:1 160:14', 'changes of the BEFORE trigger reach the right columns; not fired by direct DML');

-- crossedition triggers
ALTER TABLE m ADD COLUMN cents int;
CREATE FUNCTION xf() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN NEW.cents := NEW.amount * 100; RETURN NEW; END $$;
CALL ebr.create_crossedition_trigger('forward', 'CREATE TRIGGER xt BEFORE INSERT OR UPDATE ON m FOR EACH ROW EXECUTE FUNCTION xf()');
CALL ebr.apply_crossedition_trigger('m', 'xt', 2);
CALL ebr.set_edition('ora$base');
INSERT INTO m (id, amount) VALUES (20, 5), (120, 6);
SELECT ebr_test.eq((SELECT string_agg(id || ':' || cents, ' ' ORDER BY id) FROM m WHERE cents IS NOT NULL),
                   '10:600 11:100 20:500 111:100 120:600 160:1400', 'applied to every partition, and fired from the parent edition');

-- uninstall keeps the states of the partitions
CALL ebr.drop_edition('v2', cascade => true);
ALTER TABLE m DROP COLUMN cents;
BEGIN;
CALL ebr.prepare_uninstall();
SELECT * FROM ebr_test.states ORDER BY 1, 2;
ROLLBACK;
DROP VIEW ebr_test.states;
RESET search_path;
