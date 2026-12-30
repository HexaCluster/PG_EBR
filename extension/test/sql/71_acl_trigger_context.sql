-- Lot 1: routine dependencies, column ACLs, and crossedition trigger contexts.
\i test/reset.sql

-- A SQL-standard routine can depend on an object that is about to become
-- editioned without any relation depending on it.
CREATE SCHEMA app;
CREATE SCHEMA other;
CREATE FUNCTION app.f() RETURNS int LANGUAGE sql AS $$ SELECT 1 $$;
CREATE FUNCTION other.g() RETURNS int LANGUAGE sql RETURN app.f();
SELECT ebr_test.err($$CALL ebr.enable_editions('app')$$, '42P17', 'enable refuses a shared routine dependency', 'depends on');
CALL ebr.enable_editions('app', force => true);

-- Column privileges are copied when a view is covered in a child edition.
CREATE SCHEMA acl;
CALL ebr.enable_editions('acl');
CALL ebr.set_edition('ora$base', 'acl');
CREATE VIEW acl.v AS SELECT 1 AS a, 2 AS b;
GRANT SELECT (a) ON acl.v TO regress_ebr_app;
SELECT ebr_test.eq(
  (SELECT relacl IS NULL FROM pg_class WHERE oid = 'acl.v'::regclass),
  true, 'column ACL fixture has no object ACL');
CALL ebr.create_edition('acl_v2');
CALL ebr.set_edition('acl_v2', 'acl');
CREATE OR REPLACE VIEW v AS SELECT 1 AS a, 2 AS b;
SELECT ebr_test.eq(
  has_column_privilege('regress_ebr_app', '"acl$acl_v2".v', 'a', 'SELECT'),
  true, 'column SELECT privilege is copied to the child view');
SELECT ebr_test.eq(
  has_column_privilege('regress_ebr_app', '"acl$acl_v2".v', 'b', 'SELECT'),
  false, 'unprivileged column remains unprivileged');

-- A function already used by a crossedition trigger cannot later be reused
-- by a regular trigger in another context.
CREATE SCHEMA trig;
CALL ebr.enable_editions('trig');
CALL ebr.set_edition('ora$base', 'trig');
CREATE TABLE trig.t(id int);
CREATE FUNCTION trig.shared_fn() RETURNS trigger LANGUAGE plpgsql
AS $$ BEGIN RETURN NEW; END $$;
CALL ebr.create_edition('trig_v2');
CALL ebr.set_edition('trig_v2', 'trig');
CALL ebr.create_crossedition_trigger('forward',
  $$CREATE TRIGGER xf BEFORE INSERT ON trig.t FOR EACH ROW EXECUTE FUNCTION trig.shared_fn()$$);
CALL ebr.set_edition('ora$base', 'trig');
SELECT ebr_test.err($$CREATE TRIGGER regular_x BEFORE INSERT ON trig.t FOR EACH ROW EXECUTE FUNCTION trig.shared_fn()$$,
  '42710', 'regular trigger cannot reuse a crossedition function', 'another context');

CREATE FUNCTION trig.regular_fn() RETURNS trigger LANGUAGE plpgsql
AS $$ BEGIN RETURN NEW; END $$;
CREATE TRIGGER regular_y BEFORE INSERT ON trig.t FOR EACH ROW EXECUTE FUNCTION trig.regular_fn();
CALL ebr.set_edition('trig_v2', 'trig');
SELECT ebr_test.err($stmt$CALL ebr.create_crossedition_trigger('forward',
  'CREATE TRIGGER xf2 BEFORE INSERT ON trig.t FOR EACH ROW EXECUTE FUNCTION trig.regular_fn()')$stmt$,
  '42710', 'crossedition trigger cannot reuse a regular function', 'another context');
CALL ebr.set_edition('ora$base', 'trig');

-- Creating a new function version in the trigger's own edition must rebind
-- the crossedition trigger in place, rather than leaving it on the ancestor.
CREATE SCHEMA rebind;
CALL ebr.enable_editions('rebind');
CALL ebr.set_edition('ora$base', 'rebind');
CREATE TABLE rebind.t(id int);
CREATE TABLE rebind.log(msg text);
CREATE FUNCTION rebind.fn() RETURNS trigger LANGUAGE plpgsql
AS $$ BEGIN INSERT INTO rebind.log VALUES ('root'); RETURN NEW; END $$;
CALL ebr.create_edition('rebind_v2');
CALL ebr.set_edition('rebind_v2', 'rebind');
CALL ebr.create_crossedition_trigger('forward',
  $$CREATE TRIGGER xf BEFORE INSERT ON rebind.t FOR EACH ROW EXECUTE FUNCTION rebind.fn()$$);
CREATE OR REPLACE FUNCTION fn() RETURNS trigger LANGUAGE plpgsql
AS $$ BEGIN INSERT INTO rebind.log VALUES ('v2'); RETURN NEW; END $$;
CALL ebr.set_edition('ora$base', 'rebind');
INSERT INTO rebind.t VALUES (1);
SELECT ebr_test.eq(
  (SELECT string_agg(msg, ',' ORDER BY msg) FROM rebind.log),
  'v2', 'crossedition trigger follows the new function version');
RESET search_path;
