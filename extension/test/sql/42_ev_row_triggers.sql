-- Oracle R-21 (E08): row triggers on an editioning view fire only for DML through that view,
-- and see the view's columns. PostgreSQL has no row triggers on views; pg_ebr places them on
-- the base table behind a C wrapper that converts rows to the view's shape and back.
\i test/reset.sql
CREATE SCHEMA hr;
CALL ebr.enable_editions('hr');
CALL ebr.set_edition('ora$base');
CREATE TABLE emp_ (id int PRIMARY KEY, first_name text, phone text, note text);
CREATE TABLE log_ (seq serial, msg text);
CALL ebr.create_editioning_view($$CREATE VIEW emp AS SELECT id, first_name AS fname, phone FROM emp_$$);
CREATE FUNCTION ev_biu() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  INSERT INTO log_ (msg) VALUES (TG_TABLE_NAME || ' ' || TG_NAME || ' ' || TG_WHEN || ' ' || TG_OP || ' ' || NEW.fname);
  IF NEW.fname = 'skip' THEN RETURN NULL; END IF;
  NEW.fname := upper(NEW.fname);
  RETURN NEW;
END $$;
CREATE FUNCTION ev_after() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  INSERT INTO log_ (msg) VALUES (TG_NAME || ' ' || TG_OP || ' ' || coalesce(NEW.fname, OLD.fname) || ' arg=' || TG_ARGV[0]);
  RETURN NULL;
END $$;
CREATE TRIGGER emp_biu BEFORE INSERT OR UPDATE ON emp FOR EACH ROW EXECUTE FUNCTION ev_biu();
CREATE TRIGGER emp_ad AFTER INSERT OR DELETE ON emp FOR EACH ROW EXECUTE FUNCTION ev_after('x1');
CREATE FUNCTION ebr_test.log() RETURNS text LANGUAGE sql AS $$ SELECT coalesce(string_agg(msg, ' | ' ORDER BY seq), '') FROM hr.log_ $$;
-- Renaming an editioning view keeps the row-trigger restriction attached to
-- the new identity; rollback must restore both registry names.
BEGIN;
ALTER VIEW emp RENAME TO emp_renamed;
SELECT ebr_test.eq((SELECT view_name FROM ebr.editioning_view WHERE view_oid = 'hr.emp_renamed'::regclass), 'emp_renamed', 'editioning view rename updates registry');
SELECT ebr_test.eq((SELECT ev_view_name FROM ebr.trigger_version WHERE trigger_name = 'emp_biu' AND edition_name = 'ora$base'), 'emp_renamed', 'row trigger follows editioning view rename');
ROLLBACK;
SELECT ebr_test.eq((SELECT ev_view_name FROM ebr.trigger_version WHERE trigger_name = 'emp_biu' AND edition_name = 'ora$base'), 'emp', 'rename rollback restores row trigger restriction');
SELECT ebr_test.eq((SELECT count(*) FROM pg_catalog.pg_trigger WHERE tgrelid = 'hr.emp_'::regclass AND tgname IN ('emp_biu$ora$base', 'emp_ad$ora$base'))::int, 2, 'EV physical triggers are present');
-- Turning the view into an ordinary view removes its EV wrappers instead of
-- leaving triggers that cannot map rows.  The transaction rolls everything back.
BEGIN;
CREATE OR REPLACE VIEW emp AS SELECT id, first_name AS fname, phone FROM emp_;
SELECT ebr_test.eq((SELECT count(*) FROM ebr.editioning_view WHERE view_oid = 'hr.emp'::regclass)::int, 0, 'ordinary replacement unregisters editioning view');
SELECT ebr_test.eq((SELECT count(*) FROM ebr.trigger_version WHERE trigger_name = 'emp_biu' AND edition_name = 'ora$base')::int, 0, 'EV row trigger removed with view registration');
SELECT ebr_test.eq((SELECT count(*) FROM pg_catalog.pg_trigger WHERE tgrelid = 'hr.emp_'::regclass AND tgname IN ('emp_biu$ora$base', 'emp_ad$ora$base'))::int, 0, 'ordinary replacement drops physical EV triggers');
INSERT INTO emp VALUES (90, 'ordinary', '000');
SELECT ebr_test.eq((SELECT count(*) FROM emp_ WHERE id = 90)::int, 1, 'DML works after EV trigger cleanup');
ROLLBACK;
SELECT ebr_test.eq((SELECT ev_view_name FROM ebr.trigger_version WHERE trigger_name = 'emp_biu' AND edition_name = 'ora$base'), 'emp', 'rollback restores EV row trigger');
SELECT ebr_test.eq((SELECT count(*) FROM pg_catalog.pg_trigger WHERE tgrelid = 'hr.emp_'::regclass AND tgname IN ('emp_biu$ora$base', 'emp_ad$ora$base'))::int, 2, 'rollback restores physical EV triggers');
-- DML through the editioning view fires them, with the view's column names
INSERT INTO emp VALUES (1, 'steven', '515');
SELECT ebr_test.eq(ebr_test.log(), 'emp emp_biu BEFORE INSERT steven | emp_ad INSERT STEVEN arg=x1', 'triggers on the view fired with view columns');
SELECT ebr_test.eq((SELECT first_name FROM emp_ WHERE id = 1), 'STEVEN', 'BEFORE trigger change reached the table column');
-- direct DML on the table does not fire them
DELETE FROM log_;
INSERT INTO emp_ (id, first_name, note) VALUES (2, 'neena', 'kept');
SELECT ebr_test.eq(ebr_test.log(), '', 'direct table DML does not fire view triggers');
-- reading the view inside table DML is not DML through the view
INSERT INTO emp_ (id, first_name) SELECT id + 100, fname FROM emp WHERE id = 1;
SELECT ebr_test.eq(ebr_test.log(), '', 'the view in FROM does not count');
-- UPDATE and DELETE through the view; columns outside the view are kept
UPDATE emp SET phone = '000' WHERE id = 2;
SELECT ebr_test.eq((SELECT first_name || '/' || phone || '/' || note FROM emp_ WHERE id = 2), 'NEENA/000/kept', 'UPDATE through the view: mapped back, other columns kept');
DELETE FROM log_;
DELETE FROM emp WHERE id = 2;
SELECT ebr_test.eq(ebr_test.log(), 'emp_ad DELETE NEENA arg=x1', 'DELETE fires the AFTER trigger with OLD');
-- returning NULL from a BEFORE trigger skips the row
INSERT INTO emp VALUES (3, 'skip', '1');
SELECT ebr_test.eq((SELECT count(*) FROM emp_ WHERE id = 3)::int, 0, 'BEFORE trigger returning NULL skips the row');
-- restrictions
SELECT ebr_test.err($$CREATE TRIGGER w BEFORE INSERT ON emp FOR EACH ROW WHEN (NEW.fname IS NOT NULL) EXECUTE FUNCTION ev_biu()$$, '0A000', 'WHEN on an editioning view row trigger not supported', 'WHEN');
SELECT table_name, editioning_view, trigger_name, edition_name, crossedition, status FROM ebr.triggers_ae ORDER BY trigger_name;
-- per edition: a child edition redefines the view and has its own trigger version
CALL ebr.create_edition('v2');
CALL ebr.set_edition('v2');
CALL ebr.create_editioning_view($$CREATE OR REPLACE VIEW emp AS SELECT id, first_name AS given_name, phone FROM emp_$$);
CREATE FUNCTION ev_biu2() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN INSERT INTO log_ (msg) VALUES ('v2 ' || TG_OP || ' ' || NEW.given_name); RETURN NEW; END $$;
CREATE OR REPLACE TRIGGER emp_biu BEFORE INSERT OR UPDATE ON emp FOR EACH ROW EXECUTE FUNCTION ev_biu2();
DROP TRIGGER emp_ad ON emp;
DELETE FROM log_;
INSERT INTO emp VALUES (4, 'karen', '2');
CALL ebr.set_edition('ora$base');
INSERT INTO emp VALUES (5, 'john', '3');
SELECT ebr_test.eq(ebr_test.log(), 'v2 INSERT karen | emp emp_biu BEFORE INSERT john | emp_ad INSERT JOHN arg=x1', 'each edition fires its own version; the drop was per edition');
RESET search_path;

-- Native view removal and cascaded view removal must both remove the physical
-- wrappers from the base table, not just unregister the view.
SET search_path = hr, public;
CREATE TABLE ev_drop_base (id int, val text);
CALL ebr.create_editioning_view($$CREATE VIEW ev_drop AS SELECT id, val FROM ev_drop_base$$);
CREATE FUNCTION ev_drop_fn() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN RETURN NEW; END $$;
CREATE TRIGGER ev_drop_trg BEFORE INSERT ON ev_drop FOR EACH ROW EXECUTE FUNCTION ev_drop_fn();
SELECT ebr_test.eq((SELECT count(*) FROM pg_catalog.pg_trigger WHERE tgrelid = 'hr.ev_drop_base'::regclass AND tgname = 'ev_drop_trg$ora$base')::int, 1, 'DROP VIEW starts with a physical EV trigger');
DROP VIEW ev_drop;
SELECT ebr_test.eq((SELECT count(*) FROM pg_catalog.pg_trigger WHERE tgrelid = 'hr.ev_drop_base'::regclass AND tgname = 'ev_drop_trg$ora$base')::int, 0, 'DROP VIEW removes the physical EV trigger');
SELECT ebr_test.eq((SELECT count(*) FROM ebr.editioning_view WHERE schema_name = 'hr' AND view_name = 'ev_drop')::int, 0, 'DROP VIEW unregisters the editioning view');

CREATE TABLE ev_cascade_base (id int, val text);
CALL ebr.create_editioning_view($$CREATE VIEW ev_cascade AS SELECT id, val FROM ev_cascade_base$$);
CREATE TRIGGER ev_cascade_trg BEFORE INSERT ON ev_cascade FOR EACH ROW EXECUTE FUNCTION ev_drop_fn();
SELECT ebr_test.eq((SELECT count(*) FROM pg_catalog.pg_trigger WHERE tgrelid = 'hr.ev_cascade_base'::regclass AND tgname = 'ev_cascade_trg$ora$base')::int, 1, 'cascade starts with a physical EV trigger');
ALTER TABLE ev_cascade_base DROP COLUMN val CASCADE;
SELECT ebr_test.eq((SELECT count(*) FROM pg_catalog.pg_trigger WHERE tgrelid = 'hr.ev_cascade_base'::regclass AND tgname = 'ev_cascade_trg$ora$base')::int, 0, 'cascaded view removal deletes the physical EV trigger');
SELECT ebr_test.eq((SELECT count(*) FROM ebr.editioning_view WHERE schema_name = 'hr' AND view_name = 'ev_cascade')::int, 0, 'cascaded view removal unregisters the editioning view');
RESET search_path;
