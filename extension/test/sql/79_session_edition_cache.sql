-- NFR-03: the session's edition is computed once, not for every row, and is computed again when
-- something it depends on changes: search_path, the user, USE, role membership, the default.
\i test/reset.sql
CREATE EXTENSION dblink;
CREATE SCHEMA hr;
GRANT USAGE ON SCHEMA hr TO PUBLIC;
CALL ebr.enable_editions('hr');
CALL ebr.set_edition('ora$base');
CREATE TABLE t (id int);
CREATE TABLE fired (ed text);
GRANT ALL ON t, fired TO PUBLIC;
CREATE FUNCTION f() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN INSERT INTO hr.fired VALUES ('base'); RETURN NEW; END $$;
CREATE TRIGGER tr BEFORE INSERT ON t FOR EACH ROW EXECUTE FUNCTION f();
CALL ebr.create_edition('v2');
CALL ebr.set_edition('v2');
CREATE OR REPLACE FUNCTION f() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN INSERT INTO hr.fired VALUES ('v2'); RETURN NEW; END $$;
-- cost per row, against the same trigger with an ordinary condition (it was 30 times slower)
CREATE SCHEMA plain;
CREATE UNLOGGED TABLE plain.t (id int);
CREATE UNLOGGED TABLE t_cost (id int);
CREATE FUNCTION plain.nop() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN RETURN NEW; END $$;
CREATE TRIGGER nop BEFORE INSERT ON plain.t FOR EACH ROW WHEN (NEW.id IS NOT NULL) EXECUTE FUNCTION plain.nop();
CREATE TRIGGER nop BEFORE INSERT ON t_cost FOR EACH ROW EXECUTE FUNCTION plain.nop();
CREATE FUNCTION ebr_test.best_ms(tab text) RETURNS float8 LANGUAGE plpgsql AS $$
DECLARE t0 timestamptz; best float8 := 'infinity';
BEGIN
  FOR i IN 1..3 LOOP
    t0 := clock_timestamp();
    EXECUTE 'INSERT INTO ' || tab || ' SELECT generate_series(1, 20000)';
    best := least(best, extract(epoch FROM clock_timestamp() - t0) * 1000);
  END LOOP;
  RETURN best;
END $$;
SELECT ebr_test.eq(ebr_test.best_ms('hr.t_cost') < 5 * ebr_test.best_ms('plain.t'), true, 'the edition check is not a query per row');
-- which version fires for the next row, as p_role with v2's path
CREATE FUNCTION ebr_test.next() RETURNS text LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE r text; BEGIN DELETE FROM hr.fired RETURNING ed INTO r; RETURN r; END $$;
INSERT INTO t VALUES (1);
SELECT ebr_test.eq(ebr_test.next(), 'v2', 'v2');
SET search_path = hr, public;
INSERT INTO hr.t VALUES (1);
SELECT ebr_test.eq(ebr_test.next(), 'base', 'search_path set by hand');
CALL ebr.set_edition('v2');
SET ROLE regress_ebr_app;
INSERT INTO hr.t VALUES (1);
SELECT ebr_test.eq(ebr_test.next(), 'base', 'another user, without USE');
RESET ROLE;
INSERT INTO hr.t VALUES (1);
SELECT ebr_test.eq(ebr_test.next(), 'v2', 'back to the first user');
-- another session is connected all along; grants are made here
SELECT dblink_connect('app', 'dbname=' || current_database() || ' port=' || current_setting('port') || ' user=postgres');
SELECT dblink_exec('app', 'SET ROLE regress_ebr_app');
SELECT dblink_exec('app', 'SET search_path = "hr$v2", hr');
SELECT dblink_exec('app', 'INSERT INTO hr.t VALUES (1)');
SELECT ebr_test.eq(ebr_test.next(), 'base', 'other session: no USE yet');
CALL ebr.grant_use('v2', 'regress_ebr_app');
SELECT dblink_exec('app', 'INSERT INTO hr.t VALUES (1)');
SELECT ebr_test.eq(ebr_test.next(), 'v2', 'other session follows GRANT USE');
CALL ebr.revoke_use('v2', 'regress_ebr_app');
SELECT dblink_exec('app', 'INSERT INTO hr.t VALUES (1)');
SELECT ebr_test.eq(ebr_test.next(), 'base', 'other session follows REVOKE USE');
CALL ebr.grant_use('v2', 'regress_ebr_dev');
SELECT dblink_exec('app', 'INSERT INTO hr.t VALUES (1)');
SELECT ebr_test.eq(ebr_test.next(), 'base', 'USE granted to a role it is not a member of');
GRANT regress_ebr_dev TO regress_ebr_app;
SELECT dblink_exec('app', 'INSERT INTO hr.t VALUES (1)');
SELECT ebr_test.eq(ebr_test.next(), 'v2', 'other session follows a role membership');
REVOKE regress_ebr_dev FROM regress_ebr_app;
SELECT dblink_exec('app', 'INSERT INTO hr.t VALUES (1)');
SELECT ebr_test.eq(ebr_test.next(), 'base', 'and its end');
CALL ebr.set_default_edition('v2', 'regress_ebr_app');
SELECT dblink_exec('app', 'INSERT INTO hr.t VALUES (1)');
SELECT ebr_test.eq(ebr_test.next(), 'v2', 'other session follows the default edition of its role');
SELECT dblink_disconnect('app');
RESET search_path;
