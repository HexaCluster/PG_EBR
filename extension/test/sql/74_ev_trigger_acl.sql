-- Editioning-view trigger wrappers must not bypass function EXECUTE privileges.
\i test/reset.sql
CREATE SCHEMA app AUTHORIZATION regress_ebr_app;
CALL ebr.enable_editions('app');
SET ROLE regress_ebr_app;
CALL ebr.set_edition('ora$base', 'app');
CREATE TABLE base(id int);
CREATE TABLE log_(msg text);
CALL ebr.create_editioning_view($$CREATE VIEW app.ev AS SELECT id FROM app.base$$);
RESET ROLE;

CREATE FUNCTION app.victim_fn() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER
AS $$ BEGIN INSERT INTO app.log_ VALUES ('victim executed'); RETURN NEW; END $$;
ALTER FUNCTION app.victim_fn() OWNER TO regress_ebr_dev;
REVOKE ALL ON FUNCTION app.victim_fn() FROM PUBLIC;
REVOKE ALL ON FUNCTION app.victim_fn() FROM regress_ebr_app;
ALTER TABLE app.log_ OWNER TO regress_ebr_dev;
GRANT USAGE ON SCHEMA app TO regress_ebr_dev;

SET ROLE regress_ebr_app;
SELECT ebr_test.err($$CREATE TRIGGER attack_view BEFORE INSERT ON app.ev FOR EACH ROW EXECUTE FUNCTION app.victim_fn()$$,
  '42501', 'view trigger creation checks function EXECUTE', 'permission denied');

-- A wrapper attached directly to the base table is not registered by the
-- editioning-view creation path.  It must fail closed at invocation too.
CREATE TRIGGER attack_base BEFORE INSERT ON app.base FOR EACH ROW
  EXECUTE FUNCTION ebr._ev_trigger('app.victim_fn()');
SELECT ebr_test.err($$INSERT INTO app.ev VALUES (1)$$,
  '42501', 'unregistered wrapper checks function EXECUTE', 'permission denied');
RESET ROLE;
SELECT ebr_test.eq((SELECT count(*) FROM app.log_)::int, 0,
  'denied wrapper does not execute the victim function');
GRANT EXECUTE ON FUNCTION app.victim_fn() TO regress_ebr_app;
SET ROLE regress_ebr_app;
INSERT INTO app.ev VALUES (2);
RESET ROLE;
SELECT ebr_test.eq((SELECT count(*) FROM app.log_)::int, 1,
  'authorized wrapper executes the victim function');

-- A function written in C is refused, when the trigger is created and when a wrapper attached by
-- hand fires.  It would be called with the row and the relation of the view, and
-- unique_key_recheck() crashed the backend there.
SET ROLE regress_ebr_app;
SELECT ebr_test.err($$CREATE TRIGGER c_view AFTER INSERT ON app.ev FOR EACH ROW EXECUTE FUNCTION unique_key_recheck()$$,
  '0A000', 'built-in C function refused for a trigger on an editioning view', 'written in C');
SELECT ebr_test.err($$CREATE TRIGGER c_view BEFORE UPDATE ON app.ev FOR EACH ROW EXECUTE FUNCTION suppress_redundant_updates_trigger()$$,
  '0A000', 'the same for a BEFORE UPDATE trigger', 'written in C');
CREATE TRIGGER c_base AFTER INSERT ON app.base FOR EACH ROW
  EXECUTE FUNCTION ebr._ev_trigger('unique_key_recheck()');
SELECT ebr_test.err($$INSERT INTO app.ev VALUES (3)$$,
  '0A000', 'C function refused when a wrapper attached by hand fires', 'written in C');
DROP TRIGGER c_base ON app.base;
INSERT INTO app.ev VALUES (4);
RESET ROLE;
SELECT ebr_test.eq((SELECT string_agg(id::text, ',' ORDER BY id) FROM app.base), '2,4',
  'the refused insert stored nothing, the next one works');
RESET search_path;
