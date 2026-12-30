-- OBJ-09: per-object NONEDITIONABLE (Oracle R-09, E02). A NONEDITIONABLE object is one object for
-- every edition: it lives in the base schema, is never versioned, and follows the rules for
-- non-editioned objects. Its EDITIONABLE property cannot be changed once the schema is enabled
-- (ORA-38825); before that it can, and enabling the schema honours it.
\i test/reset.sql
CREATE SCHEMA hr;
CALL ebr.enable_editions('hr');
CALL ebr.set_edition('ora$base');
CREATE TABLE t (id int PRIMARY KEY, note text);
CREATE FUNCTION ed_f() RETURNS text LANGUAGE sql AS $$ SELECT 'ed base' $$;
CALL ebr.create_edition('v2');
CALL ebr.set_edition('v2');

-- created from v2, it lands in the base schema and is the same object in every edition
CALL ebr.create_noneditionable($$CREATE FUNCTION ne_f() RETURNS text LANGUAGE sql AS 'SELECT ''ne'''$$);
SELECT ebr_test.eq((SELECT pronamespace::regnamespace::text FROM pg_proc WHERE proname = 'ne_f'), 'hr', 'NONEDITIONABLE function lives in the base schema');
CALL ebr.set_edition('ora$base');
SELECT ebr_test.eq(ne_f(), 'ne', 'visible in ora$base too');
CALL ebr.set_edition('v2');
SELECT owner, object_name, object_type, arguments FROM ebr.noneditionable_objects ORDER BY 2;
SELECT ebr_test.eq((SELECT count(*) FROM ebr.objects_ae WHERE object_name = 'ne_f'), 0::bigint, 'not listed as an editioned object');

-- an editioned object may not take its name (ORA-00955), and the flag cannot change (ORA-38825)
SELECT ebr_test.err($$CREATE FUNCTION ne_f() RETURNS text LANGUAGE sql AS 'SELECT ''ed'''$$, '42710', 'editioned copy of a NONEDITIONABLE name (ORA-00955)', 'NONEDITIONABLE');
SELECT ebr_test.err($$CALL ebr.alter_editionable('function', 'ne_f()', true)$$, '55000', 'EDITIONABLE property fixed on an enabled schema (ORA-38825)', 'cannot be altered');
SELECT ebr_test.err($$CALL ebr.alter_editionable('function', 'ed_f()', false)$$, '55000', 'also for editioned objects (ORA-38825)', 'cannot be altered');

-- rules for non-editioned objects apply (ORA-38818, PLS-00754)
SELECT ebr_test.err($$CALL ebr.create_noneditionable('CREATE VIEW ne_v AS SELECT ed_f() AS x')$$, '42P17', 'NONEDITIONABLE view using an editioned function (ORA-38818)', 'depends on editioned object');
SELECT ebr_test.err($$CALL ebr.create_noneditionable('CREATE FUNCTION ne_g() RETURNS text LANGUAGE sql BEGIN ATOMIC SELECT ed_f(); END')$$, '42P17', 'NONEDITIONABLE SQL-standard function using an editioned one (PLS-00754)', 'depends on editioned object');
CALL ebr.create_noneditionable($$CREATE FUNCTION ne_h() RETURNS text LANGUAGE plpgsql AS 'BEGIN RETURN ed_f(); END'$$);
CREATE FUNCTION ed_f() RETURNS text LANGUAGE sql AS $$ SELECT 'ed v2' $$;
SELECT ebr_test.eq(ne_h(), 'ed v2', 'late-bound NONEDITIONABLE body calls the session edition''s version');
SELECT ebr_test.err($$CALL ebr.create_noneditionable('CREATE TABLE x (a int)')$$, '42809', 'only editionable kinds', 'did not create');

-- a NONEDITIONABLE trigger is one plain trigger that fires in every edition
CREATE FUNCTION note_fn() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN NEW.note := coalesce(NEW.note, '') || 'ne;'; RETURN NEW; END $$;
CALL ebr.create_noneditionable($$CREATE TRIGGER ne_t BEFORE INSERT ON t FOR EACH ROW EXECUTE FUNCTION note_fn()$$);
SELECT tgname FROM pg_trigger WHERE tgrelid = 'hr.t'::regclass AND NOT tgisinternal ORDER BY 1;
SELECT ebr_test.eq((SELECT count(*) FROM ebr.triggers_ae WHERE trigger_name = 'ne_t'), 0::bigint, 'no trigger versions');
INSERT INTO t (id) VALUES (1);
CALL ebr.set_edition('ora$base');
INSERT INTO t (id) VALUES (2);
SELECT id, note FROM t ORDER BY id;

-- dropping from any edition drops the one object and its registry row
CALL ebr.set_edition('v2');
DROP FUNCTION ne_h();
DROP TRIGGER ne_t ON t;
SELECT owner, object_name, object_type, arguments, table_name FROM ebr.noneditionable_objects ORDER BY 2;

-- a schema without editions: the flag can change, and enabling honours it (E02)
CALL ebr.set_edition('ora$base');
CREATE SCHEMA sales;
CREATE FUNCTION sales.sf() RETURNS int LANGUAGE sql AS 'SELECT 1';
CREATE FUNCTION sales.sg() RETURNS int LANGUAGE sql AS 'SELECT 2';
CREATE VIEW sales.sv AS SELECT 1 AS a;
CALL ebr.alter_editionable('function', 'sales.sf()', false);
CALL ebr.alter_editionable('function', 'sales.sg()', false);
CALL ebr.alter_editionable('function', 'sales.sg()', true);
SELECT owner, object_name, object_type FROM ebr.noneditionable_objects WHERE owner = 'sales';
CALL ebr.enable_editions('sales');
SELECT object_name, object_type, edition_name FROM ebr.objects_ae WHERE owner = 'sales' ORDER BY 1;
SELECT ebr_test.err($$CALL ebr.alter_editionable('function', 'sales.sf()', true)$$, '55000', 'fixed once the schema is enabled', 'cannot be altered');
