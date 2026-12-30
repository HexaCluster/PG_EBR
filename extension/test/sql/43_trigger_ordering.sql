-- TRG-07: FOLLOWS / PRECEDES (Oracle R-26, E09 9.3). Regular and forward triggers may FOLLOW
-- triggers of their own kind, reverse triggers may PRECEDE reverse triggers; anything else is
-- refused as in Oracle (ORA-25025, ORA-25024, ORA-25022).
\i test/reset.sql
CREATE SCHEMA hr;
CALL ebr.enable_editions('hr');
CALL ebr.set_edition('ora$base');
CREATE TABLE t (id int PRIMARY KEY, a int, b int);
CREATE TABLE log (seq serial, msg text);
-- every trigger logs its own label (first argument)
CREATE FUNCTION lg() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN INSERT INTO log (msg) VALUES (format('%s:%s', TG_ARGV[0], NEW.id)); RETURN NEW; END $$;
CREATE FUNCTION lg_forward_c1() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN INSERT INTO log (msg) VALUES (format('%s:%s', TG_ARGV[0], NEW.id)); RETURN NEW; END $$;
CREATE FUNCTION lg_forward_c2() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN INSERT INTO log (msg) VALUES (format('%s:%s', TG_ARGV[0], NEW.id)); RETURN NEW; END $$;
CREATE FUNCTION lg_reverse_c1() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN INSERT INTO log (msg) VALUES (format('%s:%s', TG_ARGV[0], NEW.id)); RETURN NEW; END $$;
CREATE FUNCTION ebr_test.order_of(p_id int) RETURNS text LANGUAGE sql AS $$
  SELECT coalesce(string_agg(split_part(msg, ':', 1), ' ' ORDER BY seq), '') FROM hr.log WHERE split_part(msg, ':', 2) = p_id::text $$;

-- regular triggers fire in name order; FOLLOWS puts a trigger after another one
CREATE TRIGGER alpha BEFORE INSERT ON t FOR EACH ROW EXECUTE FUNCTION lg('alpha');
CREATE TRIGGER zeta BEFORE INSERT ON t FOR EACH ROW EXECUTE FUNCTION lg('zeta');
CALL ebr.create_trigger($$CREATE TRIGGER aaa BEFORE INSERT ON t FOR EACH ROW EXECUTE FUNCTION lg('aaa')$$, follows => 'zeta');
CALL ebr.create_trigger($$CREATE TRIGGER beta BEFORE INSERT ON t FOR EACH ROW EXECUTE FUNCTION lg('beta')$$, follows => 'aaa');
CALL ebr.create_trigger($$CREATE TRIGGER abc BEFORE INSERT ON t FOR EACH ROW EXECUTE FUNCTION lg('abc')$$, follows => 'alpha, zeta');
INSERT INTO t (id) VALUES (1);
SELECT ebr_test.eq(ebr_test.order_of(1), 'alpha zeta aaa beta abc', 'FOLLOWS: after its target, chains and lists honoured');

-- refused combinations and unknown targets
SELECT ebr_test.err($$CALL ebr.create_trigger('CREATE TRIGGER r1 BEFORE INSERT ON t FOR EACH ROW EXECUTE FUNCTION lg(''r1'')', precedes => 'alpha')$$, '42601', 'regular trigger with PRECEDES (ORA-25025)', 'PRECEDES');
SELECT ebr_test.err($$CALL ebr.create_trigger('CREATE TRIGGER r2 BEFORE INSERT ON t FOR EACH ROW EXECUTE FUNCTION lg(''r2'')', follows => 'nope')$$, '42704', 'FOLLOWS an unknown trigger (ORA-04080)', 'does not exist');
SELECT ebr_test.err($$CALL ebr.create_trigger('CREATE TRIGGER r3 BEFORE INSERT ON t FOR EACH ROW EXECUTE FUNCTION lg(''r3'')', follows => 'alpha', precedes => 'zeta')$$, '42601', 'FOLLOWS and PRECEDES together', 'both');
SELECT ebr_test.err($$CALL ebr.create_trigger('CREATE VIEW x AS SELECT 1')$$, '22023', 'create_trigger expects CREATE TRIGGER');
SELECT count(*) AS leftover_triggers FROM pg_trigger WHERE tgrelid = 'hr.t'::regclass AND tgname LIKE 'r_$%';

-- crossedition triggers in c1 and c2
CALL ebr.create_edition('c1');
CALL ebr.create_edition('c2');
CALL ebr.set_edition('c1');
CALL ebr.create_crossedition_trigger('forward', $$CREATE TRIGGER fwd_z BEFORE INSERT ON t FOR EACH ROW EXECUTE FUNCTION lg_forward_c1('fwd_z')$$);
CALL ebr.create_crossedition_trigger('forward', $$CREATE TRIGGER fwd_a BEFORE INSERT ON t FOR EACH ROW EXECUTE FUNCTION lg_forward_c1('fwd_a')$$, follows => 'fwd_z');
CALL ebr.create_crossedition_trigger('reverse', $$CREATE TRIGGER rev_a BEFORE INSERT ON t FOR EACH ROW EXECUTE FUNCTION lg_reverse_c1('rev_a')$$);
CALL ebr.create_crossedition_trigger('reverse', $$CREATE TRIGGER rev_z BEFORE INSERT ON t FOR EACH ROW EXECUTE FUNCTION lg_reverse_c1('rev_z')$$, precedes => 'rev_a');
SELECT ebr_test.err($$CALL ebr.create_crossedition_trigger('forward', 'CREATE TRIGGER f9 BEFORE INSERT ON t FOR EACH ROW EXECUTE FUNCTION lg_forward_c1(''f9'')', precedes => 'fwd_z')$$, '42601', 'forward trigger with PRECEDES (ORA-25025)', 'PRECEDES');
SELECT ebr_test.err($$CALL ebr.create_crossedition_trigger('reverse', 'CREATE TRIGGER r9 BEFORE INSERT ON t FOR EACH ROW EXECUTE FUNCTION lg_reverse_c1(''r9'')', follows => 'rev_a')$$, '42601', 'reverse trigger with FOLLOWS (ORA-25024)', 'FOLLOWS');
SELECT ebr_test.err($$CALL ebr.create_crossedition_trigger('forward', 'CREATE TRIGGER f8 BEFORE INSERT ON t FOR EACH ROW EXECUTE FUNCTION lg_forward_c1(''f8'')', follows => 'alpha')$$, '42809', 'forward FOLLOWS regular (ORA-25022)', 'different type');
SELECT ebr_test.err($$CALL ebr.create_crossedition_trigger('reverse', 'CREATE TRIGGER r8 BEFORE INSERT ON t FOR EACH ROW EXECUTE FUNCTION lg_reverse_c1(''r8'')', precedes => 'zeta')$$, '42809', 'reverse PRECEDES regular (ORA-25022)', 'different type');
SELECT ebr_test.err($$CALL ebr.create_trigger('CREATE TRIGGER r7 BEFORE INSERT ON t FOR EACH ROW EXECUTE FUNCTION lg(''r7'')', follows => 'fwd_z')$$, '42809', 'regular FOLLOWS forward (ORA-25022)', 'different type');
-- a forward trigger in c2 may follow one of c1 (edition order agrees)
CALL ebr.set_edition('c2');
CALL ebr.create_crossedition_trigger('forward', $$CREATE TRIGGER fwd_b BEFORE INSERT ON t FOR EACH ROW EXECUTE FUNCTION lg_forward_c2('fwd_b')$$, follows => 'fwd_a');
-- a root session fires regular, then forward (c1 in FOLLOWS order, then c2)
CALL ebr.set_edition('ora$base');
INSERT INTO t (id) VALUES (2);
SELECT ebr_test.eq(ebr_test.order_of(2), 'alpha zeta aaa beta abc fwd_z fwd_a fwd_b', 'forward FOLLOWS order within and across editions');
-- a c1 session fires its own reverse triggers in PRECEDES order, and c2's forward trigger
CALL ebr.set_edition('c1');
INSERT INTO t (id) VALUES (3);
SELECT ebr_test.eq(ebr_test.order_of(3), 'alpha zeta aaa beta abc fwd_b rev_z rev_a', 'reverse PRECEDES order');

-- per edition: aaa redefined in c2 without FOLLOWS fires in name order there; ora$base unchanged
CALL ebr.set_edition('c2');
CREATE OR REPLACE TRIGGER aaa BEFORE INSERT ON t FOR EACH ROW EXECUTE FUNCTION lg('aaa2');
INSERT INTO t (id) VALUES (4);
SELECT ebr_test.eq(ebr_test.order_of(4), 'aaa2 alpha zeta beta abc rev_z rev_a', 'redefined without FOLLOWS: name order in c2 (c1 reverse triggers fire too, R-26)');
CALL ebr.set_edition('ora$base');
INSERT INTO t (id) VALUES (5);
SELECT ebr_test.eq(ebr_test.order_of(5), 'alpha zeta aaa beta abc fwd_z fwd_a fwd_b', 'root edition keeps its order');
-- disabling an inherited ordered trigger in c1 actualizes it with its order
CALL ebr.set_edition('c1');
ALTER TABLE t DISABLE TRIGGER alpha;
ALTER TABLE t ENABLE TRIGGER alpha;
SELECT edition_name, physical_name FROM ebr.triggers_ae WHERE trigger_name IN ('beta', 'alpha') ORDER BY 1, 2;
CALL ebr.set_edition('c1');
ALTER TABLE t DISABLE TRIGGER beta;
SELECT edition_name, physical_name, status FROM ebr.triggers_ae WHERE trigger_name = 'beta' ORDER BY 1;
ALTER TABLE t ENABLE TRIGGER beta;
INSERT INTO t (id) VALUES (6);
SELECT ebr_test.eq(ebr_test.order_of(6), 'alpha zeta aaa beta abc fwd_b rev_z rev_a', 'actualized copy keeps FOLLOWS');

-- dictionary (USER_TRIGGER_ORDERING)
SELECT table_name, trigger_name, edition_name, referenced_trigger_name, ordering_type
FROM ebr.trigger_ordering ORDER BY 3, 2, 4;
