-- Scenario for the dump / restore test (NFR-02): every kind of registry row.
\set ON_ERROR_STOP on
SET client_min_messages = warning;
CREATE EXTENSION pg_ebr;
CREATE SCHEMA app;
CALL ebr.enable_editions('app');
CALL ebr.set_edition('ora$base');
CREATE TABLE emp_ (id int PRIMARY KEY, phone text, cc text, local text);
CREATE TABLE log_ (msg text);
CALL ebr.create_editioning_view($$CREATE VIEW emp AS SELECT id, phone FROM emp_$$);
CREATE FUNCTION f() RETURNS text LANGUAGE sql AS $$ SELECT 'f base' $$;
CREATE FUNCTION gone() RETURNS text LANGUAGE sql AS $$ SELECT 'gone base' $$;
CREATE VIEW dir AS SELECT id, phone, f() AS tag FROM emp;
CREATE FUNCTION audit_fn() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN INSERT INTO log_ VALUES ('audit ' || NEW.id); RETURN NEW; END $$;
CREATE TRIGGER audit AFTER INSERT ON emp_ FOR EACH ROW EXECUTE FUNCTION audit_fn();
-- an ordered trigger: name order would fire it first, FOLLOWS puts it after audit (R-26)
CREATE FUNCTION mark_fn() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN INSERT INTO log_ VALUES ('mark ' || NEW.id); RETURN NEW; END $$;
CALL ebr.create_trigger($$CREATE TRIGGER aaa_mark AFTER INSERT ON emp_ FOR EACH ROW EXECUTE FUNCTION mark_fn()$$, follows => 'audit');
-- a NONEDITIONABLE function: one object for every edition (R-09)
CALL ebr.create_noneditionable($$CREATE FUNCTION shared_f() RETURNS text LANGUAGE sql AS 'SELECT ''shared'''$$);
INSERT INTO emp VALUES (1, '011.44.1'), (2, '515.1');
CALL ebr.create_edition('v2');
CALL ebr.set_edition('v2');
CALL ebr.create_editioning_view($$CREATE OR REPLACE VIEW emp AS SELECT id, cc, local FROM emp_$$);
CREATE OR REPLACE FUNCTION f() RETURNS text LANGUAGE sql AS $$ SELECT 'f v2' $$;
CREATE OR REPLACE VIEW dir AS SELECT id, cc || ' ' || local AS phone, f() AS tag FROM emp;
CALL ebr.drop_object('function', 'gone()');
CREATE FUNCTION fwd_fn() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  NEW.cc := CASE WHEN NEW.phone LIKE '011.%' THEN '+' || split_part(NEW.phone, '.', 2) ELSE '+1' END;
  NEW.local := CASE WHEN NEW.phone LIKE '011.%' THEN split_part(NEW.phone, '.', 3) ELSE NEW.phone END;
  RETURN NEW;
END $$;
CREATE FUNCTION rev_fn() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  NEW.phone := CASE WHEN NEW.cc = '+1' THEN NEW.local ELSE '011.' || ltrim(NEW.cc, '+') || '.' || NEW.local END;
  RETURN NEW;
END $$;
CALL ebr.create_crossedition_trigger('forward', $$CREATE TRIGGER fwd BEFORE INSERT OR UPDATE ON emp_ FOR EACH ROW EXECUTE FUNCTION fwd_fn()$$);
CALL ebr.create_crossedition_trigger('reverse', $$CREATE TRIGGER rev BEFORE INSERT OR UPDATE ON emp_ FOR EACH ROW EXECUTE FUNCTION rev_fn()$$);
CALL ebr.apply_crossedition_trigger('emp_', 'fwd');
CREATE FUNCTION ev_up() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN NEW.local := upper(NEW.local); RETURN NEW; END $$;
CREATE TRIGGER emp_up BEFORE INSERT ON emp FOR EACH ROW EXECUTE FUNCTION ev_up();   -- on the v2 editioning view
CREATE OR REPLACE FUNCTION audit_fn() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN INSERT INTO log_ VALUES ('audit v2 ' || NEW.id); RETURN NEW; END $$;
CALL ebr.set_editioning_view_read_only('emp', false);
-- a partitioned table with a trigger, disabled on one partition, and an aggregate
CREATE TABLE part_ (id int, seen text) PARTITION BY RANGE (id);
CREATE TABLE part1 PARTITION OF part_ FOR VALUES FROM (0) TO (10);
CREATE TABLE part2 PARTITION OF part_ FOR VALUES FROM (10) TO (20);
CREATE FUNCTION part_fn() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN NEW.seen := 'part v2'; RETURN NEW; END $$;
CREATE TRIGGER part_tr BEFORE INSERT ON part_ FOR EACH ROW EXECUTE FUNCTION part_fn();
ALTER TABLE part2 DISABLE TRIGGER part_tr;
CREATE FUNCTION agg_sf(int, int) RETURNS int LANGUAGE sql IMMUTABLE AS $$ SELECT $1 + $2 $$;
CREATE AGGREGATE agg_total(int) (SFUNC = agg_sf, STYPE = int, INITCOND = '0');
-- The role is created and cleaned up by scripts/test_dump_restore.sh.
CALL ebr.grant_use('v2', 'regress_ebr_dumpapp');
CALL ebr.create_edition('v3');
CALL ebr.set_default_edition('v2');
CALL ebr.drop_edition('ora$base');
