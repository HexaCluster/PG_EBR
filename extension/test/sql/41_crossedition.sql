-- XT-01 to XT-04: crossedition triggers (Oracle E09).
\i test/reset.sql
CREATE SCHEMA hr;
CALL ebr.enable_editions('hr');
CALL ebr.set_edition('ora$base');
CREATE TABLE t09 (id int PRIMARY KEY, a int, b int);
CREATE TABLE log09 (seq serial, msg text);
CREATE FUNCTION fx() RETURNS text LANGUAGE sql AS $$ SELECT 'fx@ora$base' $$;
CREATE FUNCTION reg_fn() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN INSERT INTO log09 (msg) VALUES (format('REG row %s', NEW.id)); RETURN NEW; END $$;
CREATE TRIGGER reg BEFORE INSERT OR UPDATE ON t09 FOR EACH ROW EXECUTE FUNCTION reg_fn();
CALL ebr.create_edition('c1'); CALL ebr.create_edition('c2'); CALL ebr.create_edition('c3');
CALL ebr.set_edition('c1');
CREATE FUNCTION fx() RETURNS text LANGUAGE sql AS $$ SELECT 'fx@c1' $$;
CALL ebr.set_edition('c2');
CREATE FUNCTION fx() RETURNS text LANGUAGE sql AS $$ SELECT 'fx@c2' $$;
-- forward: b := a * 2; reverse: a := b / 2; both log the editions they see and fx()
CREATE FUNCTION fwd_fn() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  NEW.b := NEW.a * 2;
  INSERT INTO log09 (msg) VALUES (format('FWD row %s cur=%s ses=%s %s', NEW.id,
     ebr.sys_context('USERENV', 'CURRENT_EDITION_NAME'), ebr.sys_context('USERENV', 'SESSION_EDITION_NAME'), fx()));
  RETURN NEW;
END $$;
CREATE FUNCTION rev_fn() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  NEW.a := NEW.b / 2;
  INSERT INTO log09 (msg) VALUES (format('REV row %s cur=%s %s', NEW.id, ebr.sys_context('USERENV', 'CURRENT_EDITION_NAME'), fx()));
  RETURN NEW;
END $$;
CALL ebr.create_crossedition_trigger('forward', $$CREATE TRIGGER fwd BEFORE INSERT OR UPDATE ON t09 FOR EACH ROW EXECUTE FUNCTION fwd_fn()$$);
CALL ebr.create_crossedition_trigger('reverse', $$CREATE TRIGGER rev BEFORE INSERT OR UPDATE ON t09 FOR EACH ROW EXECUTE FUNCTION rev_fn()$$);
SELECT table_name, trigger_name, edition_name, crossedition, status FROM ebr.triggers_ae ORDER BY trigger_name;
SELECT ebr_test.err($$CALL ebr.create_crossedition_trigger('sideways', 'CREATE TRIGGER x BEFORE INSERT ON t09 FOR EACH ROW EXECUTE FUNCTION fwd_fn()')$$, '22023', 'direction must be forward or reverse');
CREATE VIEW v09 AS SELECT id FROM t09;
SELECT ebr_test.err($$CALL ebr.create_crossedition_trigger('forward', 'CREATE TRIGGER x INSTEAD OF INSERT ON v09 FOR EACH ROW EXECUTE FUNCTION fwd_fn()')$$, '42809', 'only on tables (ORA-42306)', 'only be defined on tables');
CREATE FUNCTION ebr_test.log09(p_id int) RETURNS text LANGUAGE sql AS $$
  SELECT coalesce(string_agg(msg, ' | ' ORDER BY seq), '') FROM hr.log09 WHERE msg LIKE '% row ' || p_id || '%' $$;
-- XT-01 / XT-02: which triggers fire, by session edition (E09 table), and in which order (R-26)
CALL ebr.set_edition('ora$base');
INSERT INTO t09 (id, a) VALUES (1, 10);
CALL ebr.set_edition('c1');
INSERT INTO t09 (id, a) VALUES (2, 20);
CALL ebr.set_edition('c2');
INSERT INTO t09 (id, b) VALUES (3, 60);
CALL ebr.set_edition('c3');
INSERT INTO t09 (id, b) VALUES (4, 80);
SELECT ebr_test.eq(ebr_test.log09(1), 'REG row 1 | FWD row 1 cur=C2 ses=ORA$BASE fx@c2', 'root session: regular, then forward; the body runs in c2 (R-27)');
SELECT ebr_test.eq(ebr_test.log09(2), 'REG row 2 | FWD row 2 cur=C2 ses=C1 fx@c2', 'c1 session: forward fires');
SELECT ebr_test.eq(ebr_test.log09(3), 'REG row 3 | REV row 3 cur=C2 fx@c2', 'c2 session: reverse fires, forward does not');
SELECT ebr_test.eq(ebr_test.log09(4), 'REG row 4 | REV row 4 cur=C2 fx@c2', 'c3 session: reverse fires');
SELECT id, a, b FROM t09 ORDER BY id;
-- R-28: DML issued in a crossedition body fires no regular triggers
CALL ebr.set_edition('ora$base');
CREATE TABLE t09b (id int, note text);
CREATE FUNCTION regb_fn() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN INSERT INTO log09 (msg) VALUES (format('REGB row %s', NEW.id)); RETURN NEW; END $$;
CREATE TRIGGER regb BEFORE INSERT ON t09b FOR EACH ROW EXECUTE FUNCTION regb_fn();
-- replacing the body in its own edition keeps it pinned to that edition
CALL ebr.set_edition('c2');
CREATE OR REPLACE FUNCTION fwd_fn() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  NEW.b := NEW.a * 2;
  INSERT INTO t09b VALUES (NEW.id + 1000, 'from fwd');
  RETURN NEW;
END $$;
SELECT ebr_test.eq((SELECT array_to_string(proconfig, ';') FROM pg_proc WHERE oid = '"hr$c2".fwd_fn()'::regprocedure), 'search_path="hr$c2", "hr$c1", hr, "$user", public', 'body re-pinned to its edition after CREATE OR REPLACE');
CALL ebr.set_edition('ora$base');
INSERT INTO t09 (id, a) VALUES (5, 50);
SELECT ebr_test.eq(ebr_test.log09(1005), '', 'the body''s insert did not fire the regular trigger');
INSERT INTO t09b VALUES (6, 'direct');
SELECT ebr_test.eq(ebr_test.log09(6), 'REGB row 6', 'direct insert fires it');
-- XT-04: apply a forward trigger to existing rows (R-29: only that trigger fires)
-- (rows are reset with triggers disabled: an update from c2 would fire the reverse trigger, R-29)
ALTER TABLE t09 DISABLE TRIGGER USER;
UPDATE t09 SET a = id * 100, b = NULL WHERE id IN (1, 2);
ALTER TABLE t09 ENABLE TRIGGER USER;
CALL ebr.set_edition('c2');
DELETE FROM log09;
CALL ebr.apply_crossedition_trigger('t09', 'fwd');
SELECT ebr_test.eq((SELECT string_agg(id || ':' || a || ':' || b, ' ' ORDER BY id) FROM t09 WHERE id IN (1, 2)), '1:100:200 2:200:400', 'forward trigger applied to existing rows');
SELECT ebr_test.eq((SELECT count(*) FROM log09 WHERE msg LIKE 'REG %' OR msg LIKE 'REV %')::int, 0, 'no regular or reverse trigger fired during apply');
ALTER TABLE t09 DISABLE TRIGGER USER;
UPDATE t09 SET b = NULL;
ALTER TABLE t09 ENABLE TRIGGER USER;
CALL ebr.apply_crossedition_trigger('t09', 'fwd', batch_size => 2);
SELECT ebr_test.eq((SELECT count(*) FROM t09 WHERE b = a * 2)::int, (SELECT count(*) FROM t09)::int, 'batched apply covers every row');
SELECT ebr_test.err($$CALL ebr.apply_crossedition_trigger('t09', 'rev')$$, '42704', 'only forward triggers can be applied');
-- disabled at creation (FORWARD CROSSEDITION DISABLE), then enabled
CALL ebr.create_crossedition_trigger('forward', $$CREATE TRIGGER fwd2 BEFORE INSERT ON t09 FOR EACH ROW EXECUTE FUNCTION fwd_fn()$$, disabled => true);
SELECT ebr_test.eq((SELECT status FROM ebr.triggers_ae WHERE trigger_name = 'fwd2'), 'DISABLED', 'created disabled');
-- crossedition triggers are dropped by name in their edition
CALL ebr.drop_trigger('fwd2', 't09');
CALL ebr.set_edition('c3');
SELECT ebr_test.err($$CALL ebr.drop_trigger('fwd', 't09')$$, '42704', 'crossedition triggers are not inherited (R-24)');
-- a forward trigger in the root never fires (no ancestors)
CALL ebr.set_edition('ora$base');
CREATE FUNCTION root_fwd_fn() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN INSERT INTO log09 (msg) VALUES (format('ROOTFWD row %s', NEW.id)); RETURN NEW; END $$;
CALL ebr.create_crossedition_trigger('forward', $$CREATE TRIGGER rootfwd BEFORE INSERT ON t09 FOR EACH ROW EXECUTE FUNCTION root_fwd_fn()$$);
INSERT INTO t09 (id, a) VALUES (7, 1);
SELECT ebr_test.eq(ebr_test.log09(7), 'REG row 7', 'root forward trigger never fires');
RESET search_path;
