-- ebr.apply_crossedition_trigger with batch_size walks the whole table, also when the trigger
-- skips every row of a batch, and with key types that have no max() aggregate (uuid).
\i test/reset.sql
CREATE SCHEMA hr;
CALL ebr.enable_editions('hr');
CALL ebr.set_edition('ora$base');
CREATE TABLE t (id int PRIMARY KEY, a text, b text);
INSERT INTO t SELECT g, 'x' FROM generate_series(1, 20) g;
CREATE TABLE u (id uuid PRIMARY KEY, a text, b text);
INSERT INTO u SELECT md5(g::text)::uuid, 'x' FROM generate_series(1, 20) g;
CREATE TABLE k (id text PRIMARY KEY, a text, b text);
INSERT INTO k SELECT 'it''s "' || g, 'x' FROM generate_series(1, 20) g;
CREATE TABLE empty (id int PRIMARY KEY, b text);
CALL ebr.create_edition('v2');
CALL ebr.set_edition('v2');
CREATE FUNCTION fwd() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN NEW.b := 'ok'; RETURN NEW; END $$;
CREATE FUNCTION fwd_skip() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN
  IF NEW.id <= 6 OR NEW.id > 17 THEN RETURN NULL; END IF; NEW.b := 'ok'; RETURN NEW; END $$;
CALL ebr.create_crossedition_trigger('forward', $$CREATE TRIGGER x BEFORE INSERT OR UPDATE ON t FOR EACH ROW EXECUTE FUNCTION fwd_skip()$$);
CALL ebr.create_crossedition_trigger('forward', $$CREATE TRIGGER x BEFORE INSERT OR UPDATE ON u FOR EACH ROW EXECUTE FUNCTION fwd()$$);
CALL ebr.create_crossedition_trigger('forward', $$CREATE TRIGGER x BEFORE INSERT OR UPDATE ON k FOR EACH ROW EXECUTE FUNCTION fwd()$$);
CALL ebr.create_crossedition_trigger('forward', $$CREATE TRIGGER x BEFORE INSERT OR UPDATE ON empty FOR EACH ROW EXECUTE FUNCTION fwd()$$);
CALL ebr.apply_crossedition_trigger('t', 'x', batch_size => 3);
SELECT ebr_test.eq((SELECT count(b)::int FROM t), 11, 'batches whose rows are all skipped do not stop the walk');
CALL ebr.apply_crossedition_trigger('u', 'x', batch_size => 3);
SELECT ebr_test.eq((SELECT count(b)::int FROM u), 20, 'uuid key');
CALL ebr.apply_crossedition_trigger('k', 'x', batch_size => 1);
SELECT ebr_test.eq((SELECT count(b)::int FROM k), 20, 'text key, one row at a time');
CALL ebr.apply_crossedition_trigger('empty', 'x', batch_size => 3);
RESET search_path;
