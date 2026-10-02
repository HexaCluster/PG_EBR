-- Editioned DDL by an ordinary schema owner (not a superuser), and no tampering with the
-- registry by other roles.
\i test/reset.sql
CREATE SCHEMA app AUTHORIZATION regress_ebr_dev;
CALL ebr.enable_editions('app');
CALL ebr.create_edition('v2');
CALL ebr.grant_use('v2', 'regress_ebr_dev');
SET ROLE regress_ebr_dev;
CALL ebr.set_edition('ora$base');
CREATE TABLE emp_ (id int PRIMARY KEY, phone text, cc text);
CREATE TABLE log_ (msg text);
CALL ebr.create_editioning_view($$CREATE VIEW emp AS SELECT id, phone FROM emp_$$);
CREATE FUNCTION f() RETURNS text LANGUAGE sql AS $$ SELECT 'base' $$;
CREATE FUNCTION g() RETURNS text LANGUAGE sql AS $$ SELECT 'g' $$;
CREATE VIEW dir AS SELECT f() AS x;
CREATE FUNCTION audit_fn() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN INSERT INTO log_ VALUES ('audit base ' || NEW.id); RETURN NEW; END $$;
CREATE TRIGGER audit AFTER INSERT ON emp_ FOR EACH ROW EXECUTE FUNCTION audit_fn();
INSERT INTO emp VALUES (1, '011.44.1');
SELECT ebr_test.eq((SELECT string_agg(msg, ',') FROM log_), 'audit base 1', 'owner: trigger version created and fires');
CALL ebr.set_edition('v2');
CREATE OR REPLACE FUNCTION f() RETURNS text LANGUAGE sql AS $$ SELECT 'v2' $$;
SELECT ebr_test.eq((SELECT x FROM dir), 'v2', 'owner: dependent view rebound');
CREATE OR REPLACE FUNCTION audit_fn() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN INSERT INTO log_ VALUES ('audit v2 ' || NEW.id); RETURN NEW; END $$;
CALL ebr.drop_object('function', 'g()');
SELECT ebr_test.err($$SELECT g()$$, '42883', 'owner: per-edition drop');
CALL ebr.create_editioning_view($$CREATE OR REPLACE VIEW emp AS SELECT id, cc FROM emp_$$);
CREATE FUNCTION fwd_fn() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN NEW.cc := split_part(NEW.phone, '.', 2); RETURN NEW; END $$;
CALL ebr.create_crossedition_trigger('forward', $$CREATE TRIGGER fwd BEFORE INSERT OR UPDATE ON emp_ FOR EACH ROW EXECUTE FUNCTION fwd_fn()$$);
CALL ebr.apply_crossedition_trigger('emp_', 'fwd');
SELECT ebr_test.eq((SELECT cc FROM emp WHERE id = 1), '44', 'owner: crossedition trigger applied');
CALL ebr.set_trigger_enabled('audit', 'emp_', false);
CALL ebr.set_trigger_enabled('audit', 'emp_', true);
CALL ebr.actualize('view', 'dir');
CALL ebr.drop_trigger('fwd', 'emp_');
CREATE TRIGGER extra AFTER INSERT ON emp_ FOR EACH ROW EXECUTE FUNCTION audit_fn();
DROP TRIGGER "extra$v2" ON emp_;
SELECT ebr_test.eq((SELECT count(*) FROM ebr.triggers_ae WHERE table_name = 'emp_')::int, 3, 'owner: registry kept in step (audit x2, fwd dropped marker)');
-- EBR-101 as the owner: an ordered trigger and a NONEDITIONABLE function (registry rows under RLS)
CALL ebr.create_trigger($$CREATE TRIGGER aaa_after AFTER INSERT ON emp_ FOR EACH ROW EXECUTE FUNCTION audit_fn()$$, follows => 'audit');
CALL ebr.create_noneditionable($$CREATE FUNCTION owner_ne() RETURNS int LANGUAGE sql AS 'SELECT 1'$$);
SELECT ebr_test.eq((SELECT physical_name::text FROM ebr.triggers_ae WHERE trigger_name = 'aaa_after'), 'audit~aaa_after$v2', 'owner: FOLLOWS ordering');
SELECT ebr_test.eq((SELECT count(*) FROM ebr.noneditionable_objects WHERE object_name = 'owner_ne')::int, 1, 'owner: NONEDITIONABLE registered');
DROP TRIGGER aaa_after ON emp_;
DROP FUNCTION owner_ne();
RESET ROLE;
-- another role cannot tamper with the registry rows of objects it does not own
GRANT USAGE ON SCHEMA app TO regress_ebr_app;
SET ROLE regress_ebr_app;
SELECT ebr_test.err($$INSERT INTO ebr.trigger_version (table_oid, schema_name, table_name, trigger_name, edition_name) VALUES ('app.emp_', 'app', 'emp_', 'x', 'v2')$$, '42501', 'other role: insert refused');
UPDATE ebr.trigger_version SET nonexistent = true;
DELETE FROM ebr.trigger_version;
DELETE FROM ebr.nonexistent;
DELETE FROM ebr.editioning_view;
SELECT ebr_test.err($$INSERT INTO ebr.noneditionable (schema_name, object_class, object_kind, object_name) VALUES ('app', 'proc', 'FUNCTION', 'x')$$, '42501', 'other role: NONEDITIONABLE insert refused');
RESET ROLE;
SELECT ebr_test.eq((SELECT count(*) FILTER (WHERE NOT nonexistent) FROM ebr.trigger_version)::int, 2, 'other role: updates and deletes did not touch the registry');
SELECT ebr_test.eq((SELECT count(*) FROM ebr.nonexistent)::int, 1, 'other role: markers untouched');
SELECT ebr_test.eq((SELECT count(*) FROM ebr.editioning_view)::int, 2, 'other role: editioning views untouched');
RESET search_path;
