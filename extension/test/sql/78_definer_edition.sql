-- The session's edition does not depend on the user PostgreSQL switches to while a SECURITY
-- DEFINER function or a referential action runs (Oracle R-06, R-19).
\i test/reset.sql
CREATE SCHEMA hr AUTHORIZATION regress_ebr_dev;
GRANT USAGE ON SCHEMA hr TO regress_ebr_app;
CALL ebr.enable_editions('hr');
CALL ebr.set_edition('ora$base');
CREATE TABLE t (id int PRIMARY KEY);
CREATE TABLE child (id int REFERENCES t ON DELETE CASCADE);
CREATE TABLE log_ (n serial, msg text);
ALTER TABLE t OWNER TO regress_ebr_dev;
ALTER TABLE log_ OWNER TO regress_ebr_dev;
GRANT ALL ON t, child, log_, log__n_seq TO regress_ebr_app;
-- child belongs to a role that has no right at all on the edition or its layers
DO $$ BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'regress_ebr_other') THEN CREATE ROLE regress_ebr_other; END IF;
END $$;
GRANT USAGE ON SCHEMA hr TO regress_ebr_other;
ALTER TABLE child OWNER TO regress_ebr_other;
GRANT ALL ON log_, log__n_seq TO regress_ebr_other;
CREATE FUNCTION audit() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN INSERT INTO hr.log_ (msg) VALUES (TG_TABLE_NAME || ' ' || TG_OP || ' base'); RETURN coalesce(NEW, OLD); END $$;
CREATE TRIGGER t_audit BEFORE INSERT ON t FOR EACH ROW EXECUTE FUNCTION audit();
CREATE TRIGGER c_audit BEFORE DELETE ON child FOR EACH ROW EXECUTE FUNCTION audit();
CREATE FUNCTION add_dev(i int) RETURNS text LANGUAGE plpgsql SECURITY DEFINER AS $$ BEGIN INSERT INTO hr.t VALUES (i); RETURN current_user || ' ' || ebr.current_edition(); END $$;
CREATE FUNCTION who_other() RETURNS text LANGUAGE plpgsql SECURITY DEFINER AS $$ BEGIN RETURN current_user || ' ' || ebr.current_edition(); END $$;
ALTER FUNCTION add_dev(int) OWNER TO regress_ebr_dev;
ALTER FUNCTION who_other() OWNER TO regress_ebr_other;
CALL ebr.create_edition('v2');
CALL ebr.grant_use('v2', 'regress_ebr_app');
CALL ebr.set_edition('v2');
CREATE OR REPLACE FUNCTION audit() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN INSERT INTO hr.log_ (msg) VALUES (TG_TABLE_NAME || ' ' || TG_OP || ' v2'); RETURN coalesce(NEW, OLD); END $$;
GRANT EXECUTE ON FUNCTION audit() TO PUBLIC;
SET ROLE regress_ebr_app;
INSERT INTO t VALUES (1);
SELECT ebr_test.eq(add_dev(2), 'regress_ebr_dev v2', 'edition inside a function of the schema owner');
SELECT ebr_test.eq(hr.who_other(), 'regress_ebr_other v2', 'edition inside a function of a role without USE');
INSERT INTO child VALUES (1);
DELETE FROM t WHERE id = 1;
RESET ROLE;
SELECT ebr_test.eq((SELECT string_agg(msg, ', ' ORDER BY n) FROM log_), 't INSERT v2, t INSERT v2, child DELETE v2', 'direct, definer and cascaded DML fire the v2 triggers');
-- a path set by hand does not give an edition without USE
CALL ebr.revoke_use('v2', 'regress_ebr_app');
SET ROLE regress_ebr_app;
SELECT ebr_test.eq(ebr.current_edition(), 'ora$base', 'no USE: the path alone does not select v2');
SELECT ebr_test.err($$CALL ebr.set_edition('v2')$$, '42501', 'no USE: set_edition refused', 'permission denied');
RESET ROLE;
RESET search_path;
DROP SCHEMA hr CASCADE;
DROP OWNED BY regress_ebr_other;
DROP ROLE regress_ebr_other;
