-- R-29: applying a forward crossedition trigger to existing rows also works when it is declared
-- UPDATE OF columns, the form of Oracle's own example, and never reports work it did not do.
\i test/reset.sql
CREATE SCHEMA hr;
CALL ebr.enable_editions('hr');
CALL ebr.set_edition('ora$base');
CREATE TABLE emp_ (id int PRIMARY KEY, phone text, ext text, cc text, digits text GENERATED ALWAYS AS (replace(phone, '-', '')) STORED);
INSERT INTO emp_ (id, phone) SELECT g, '+33-' || g FROM generate_series(1, 10) g;
CALL ebr.create_edition('v2');
CALL ebr.set_edition('v2');
CREATE FUNCTION fwd() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN NEW.cc := split_part(NEW.phone, '-', 1); RETURN NEW; END $$;
CREATE FUNCTION filled() RETURNS int LANGUAGE sql AS $$ SELECT count(cc)::int FROM hr.emp_ $$;
-- the listed column is not the first one of the table
CALL ebr.create_crossedition_trigger('forward', $$CREATE TRIGGER fx BEFORE INSERT OR UPDATE OF phone ON emp_ FOR EACH ROW EXECUTE FUNCTION fwd()$$);
CALL ebr.apply_crossedition_trigger('emp_', 'fx');
SELECT ebr_test.eq(filled(), 10, 'UPDATE OF one column');
UPDATE emp_ SET cc = NULL;
CALL ebr.apply_crossedition_trigger('emp_', 'fx', batch_size => 3);
SELECT ebr_test.eq(filled(), 10, 'UPDATE OF one column, in batches');
UPDATE emp_ SET cc = NULL;
CALL ebr.create_crossedition_trigger('forward', $$CREATE OR REPLACE TRIGGER fx BEFORE INSERT OR UPDATE OF ext, phone ON emp_ FOR EACH ROW EXECUTE FUNCTION fwd()$$);
CALL ebr.apply_crossedition_trigger('emp_', 'fx');
SELECT ebr_test.eq(filled(), 10, 'UPDATE OF several columns');
UPDATE emp_ SET cc = NULL;
CALL ebr.create_crossedition_trigger('forward', $$CREATE OR REPLACE TRIGGER fx BEFORE INSERT OR UPDATE OF digits ON emp_ FOR EACH ROW EXECUTE FUNCTION fwd()$$);
CALL ebr.apply_crossedition_trigger('emp_', 'fx');
SELECT ebr_test.eq(filled(), 10, 'UPDATE OF a generated column');
UPDATE emp_ SET cc = NULL;
CALL ebr.create_crossedition_trigger('forward', $$CREATE OR REPLACE TRIGGER fx BEFORE INSERT OR UPDATE ON emp_ FOR EACH ROW EXECUTE FUNCTION fwd()$$);
CALL ebr.apply_crossedition_trigger('emp_', 'fx');
SELECT ebr_test.eq(filled(), 10, 'UPDATE without a column list');
CALL ebr.create_crossedition_trigger('forward', $$CREATE OR REPLACE TRIGGER fx BEFORE INSERT ON emp_ FOR EACH ROW EXECUTE FUNCTION fwd()$$);
SELECT ebr_test.err($$CALL ebr.apply_crossedition_trigger('emp_', 'fx')$$, '55000', 'a trigger that does not fire on UPDATE', 'does not fire on UPDATE');
RESET search_path;
