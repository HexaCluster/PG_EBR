-- NFR-02: removing pg_ebr keeps the application working in the default edition.
\i test/reset.sql
CREATE SCHEMA hr;
CALL ebr.enable_editions('hr');
CALL ebr.set_edition('ora$base');
CREATE TABLE t (id int, note text);
CREATE FUNCTION tf() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN NEW.note := 'base'; RETURN NEW; END $$;
CREATE TRIGGER tr BEFORE INSERT ON t FOR EACH ROW WHEN (NEW.id > 0) EXECUTE FUNCTION tf();
CREATE FUNCTION g() RETURNS text LANGUAGE sql AS $$ SELECT 'g base' $$;
CALL ebr.create_editioning_view($$CREATE VIEW tv AS SELECT id, note FROM t$$);
CALL ebr.create_edition('v2');
CALL ebr.set_edition('v2');
CREATE OR REPLACE FUNCTION tf() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN NEW.note := 'v2'; RETURN NEW; END $$;
CALL ebr.drop_object('function', 'g()');
CALL ebr.actualize('view', 'tv');
SELECT ebr_test.eq((SELECT count(*) FROM ebr.editioning_views_ae WHERE view_name = 'tv')::int, 2, 'an actualized editioning view is an editioning view');
CALL ebr.set_editioning_view_read_only('tv', true);
CALL ebr.set_default_edition('v2');
SELECT ebr_test.err($$DROP EXTENSION pg_ebr$$, '2BP01', 'plain DROP EXTENSION requires preparation', 'explicit uninstall preparation');
-- An unrelated subtransaction rollback must not revoke an already committed
-- preparation; the following DROP proves that the token survived.
CALL ebr.prepare_uninstall();
BEGIN;
DO $$
BEGIN
  BEGIN
    PERFORM 1/0;
  EXCEPTION WHEN OTHERS THEN
    NULL;
  END;
END $$;
COMMIT;
SELECT tgname, pg_get_triggerdef(oid) FROM pg_trigger WHERE tgrelid = 'hr.t'::regclass ORDER BY 1;
DROP EXTENSION pg_ebr;
SET search_path = "hr$v2", hr, public;
INSERT INTO t VALUES (1, NULL);
SELECT ebr_test.eq((SELECT note FROM t WHERE id = 1), 'v2', 'the default edition trigger survives as a plain trigger');
SELECT ebr_test.eq(to_regprocedure('"hr$v2".g()') IS NULL, true, 'markers removed (g() visible again from the base schema)');
SELECT ebr_test.eq((SELECT count(*) FROM pg_namespace WHERE nspname = 'hr$v2')::int, 1, 'layer schemas and their objects are kept');
CREATE EXTENSION pg_ebr;
