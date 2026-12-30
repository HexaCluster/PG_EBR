-- Public object commands must enforce object ownership before using the
-- internal actualization or marker pipeline.
\i test/reset.sql
CREATE SCHEMA app AUTHORIZATION regress_ebr_dev;
GRANT USAGE, CREATE ON SCHEMA app TO regress_ebr_app;
CALL ebr.enable_editions('app');
CALL ebr.create_edition('v2');
CALL ebr.grant_use('v2', 'regress_ebr_app');
SET ROLE regress_ebr_dev;
CALL ebr.set_edition('ora$base', 'app');
CREATE FUNCTION actualize_me() RETURNS int LANGUAGE sql AS $$ SELECT 42 $$;
CREATE FUNCTION drop_me() RETURNS int LANGUAGE sql AS $$ SELECT 43 $$;
CREATE TABLE tr_t(id int);
CREATE FUNCTION tr_fn() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN RETURN NEW; END $$;
CREATE TRIGGER tr BEFORE INSERT ON tr_t FOR EACH ROW EXECUTE FUNCTION tr_fn();
RESET ROLE;

SET ROLE regress_ebr_app;
CALL ebr.set_edition('v2', 'app');
SELECT ebr_test.err($$CALL ebr.actualize('function', 'app.actualize_me()')$$,
  '42501', 'non-owner actualize is denied', 'permission denied');
SELECT ebr_test.err($$CALL ebr.drop_object('function', 'app.drop_me()')$$,
  '42501', 'non-owner drop_object is denied', 'permission denied');
SELECT ebr_test.err($$CALL ebr.drop_trigger('tr', 'app.tr_t')$$,
  '42501', 'non-owner inherited trigger drop is denied');
SELECT ebr_test.eq(
  (SELECT count(*) FROM ebr.nonexistent WHERE object_name = 'drop_me')::int,
  0, 'denied drop_object leaves no marker');
SELECT ebr_test.eq(
  (SELECT count(*) FROM ebr.trigger_version
   WHERE table_oid = 'app.tr_t'::regclass AND edition_name = 'v2' AND nonexistent)::int,
  0, 'denied trigger drop leaves no registry marker');
SELECT ebr_test.eq(to_regprocedure('app$v2.actualize_me()') IS NULL, true,
  'denied actualize leaves no child copy');
RESET ROLE;
RESET search_path;
