-- NFR-03: the optional C dispatch (native/pg_ebr_native.c) decides exactly like the PL/pgSQL
-- reference, and its per-session cache follows changes made by this and by other sessions.
\i test/reset.sql
CREATE EXTENSION dblink;
CALL ebr.set_native_dispatch(true);
SELECT ebr_test.eq(ebr.native_dispatch(), true, 'C dispatch active');
CREATE SCHEMA hr;
CALL ebr.enable_editions('hr');
CALL ebr.set_edition('ora$base');
CREATE TABLE t (id int);
CREATE TABLE log_ (msg text);
CREATE FUNCTION f1() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN INSERT INTO log_ VALUES ('T1 base row ' || NEW.id); RETURN NEW; END $$;
CREATE TRIGGER t1 AFTER INSERT ON t FOR EACH ROW EXECUTE FUNCTION f1();
CREATE FUNCTION ebr_test.fired(p_id int) RETURNS text LANGUAGE sql AS $$
  SELECT coalesce(string_agg(msg, ' | ' ORDER BY msg), '') FROM hr.log_ WHERE msg LIKE '% row ' || p_id $$;
CALL ebr.create_edition('v2');
CALL ebr.set_edition('v2');
INSERT INTO t VALUES (1);
SELECT ebr_test.eq(ebr_test.fired(1), 'T1 base row 1', 'inherited version fires in v2');
-- registry change in this session (redefining the function creates a v2 trigger version)
CREATE OR REPLACE FUNCTION f1() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN INSERT INTO log_ VALUES ('T1 v2 row ' || NEW.id); RETURN NEW; END $$;
INSERT INTO t VALUES (2);
SELECT ebr_test.eq(ebr_test.fired(2), 'T1 v2 row 2', 'cache follows a change made by this session');
-- search_path change
CALL ebr.set_edition('ora$base');
INSERT INTO t VALUES (3);
SELECT ebr_test.eq(ebr_test.fired(3), 'T1 base row 3', 'cache follows an edition switch');
-- another session caches, then this session changes the registry
SELECT dblink_connect('other', 'dbname=' || current_database() || ' user=postgres');
SELECT dblink_exec('other', $$CALL ebr.set_edition('v2')$$);
SELECT dblink_exec('other', $$INSERT INTO t VALUES (4)$$);
SELECT ebr_test.eq(ebr_test.fired(4), 'T1 v2 row 4', 'other session fires the v2 version');
CALL ebr.set_edition('v2');
CREATE FUNCTION f9() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN INSERT INTO log_ VALUES ('T9 v2 row ' || NEW.id); RETURN NEW; END $$;
CREATE TRIGGER t9 AFTER INSERT ON t FOR EACH ROW EXECUTE FUNCTION f9();
SELECT dblink_exec('other', $$INSERT INTO t VALUES (5)$$);
SELECT ebr_test.eq(ebr_test.fired(5), 'T1 v2 row 5 | T9 v2 row 5', 'other session sees a trigger created after it cached (invalidation)');
CALL ebr.drop_trigger('t9', 't');
SELECT dblink_exec('other', $$INSERT INTO t VALUES (6)$$);
SELECT ebr_test.eq(ebr_test.fired(6), 'T1 v2 row 6', 'and sees its drop');
SELECT dblink_disconnect('other');
-- the setting survives in the registry, and the switch back restores the reference
SELECT ebr_test.eq((SELECT value FROM ebr.setting WHERE name = 'native_dispatch'), 'on', 'setting recorded for after_restore');
CALL ebr.set_native_dispatch(false);
SELECT ebr_test.eq(ebr.native_dispatch(), false, 'PL/pgSQL dispatch restored');
INSERT INTO t VALUES (7);
SELECT ebr_test.eq(ebr_test.fired(7), 'T1 v2 row 7', 'same decision after switching back');
RESET search_path;
