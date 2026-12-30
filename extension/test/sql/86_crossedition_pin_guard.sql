-- A non-superuser function owner cannot remove the search_path pin that makes
-- a crossedition trigger execute in its registered edition.
\i test/reset.sql
CREATE SCHEMA app AUTHORIZATION regress_ebr_dev;
CALL ebr.enable_editions('app');
CALL ebr.create_edition('v2');
CALL ebr.grant_use('v2', 'regress_ebr_dev');
SET ROLE regress_ebr_dev;
CALL ebr.set_edition('ora$base', 'app');
CREATE TABLE t (id int PRIMARY KEY);
CREATE TABLE log_ (msg text);
CREATE FUNCTION fwd_fn() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  INSERT INTO app.log_ VALUES (ebr.current_edition());
  RETURN NEW;
END $$;
CALL ebr.set_edition('v2');
CALL ebr.create_crossedition_trigger('forward',
  $$CREATE TRIGGER fwd BEFORE INSERT ON t FOR EACH ROW EXECUTE FUNCTION fwd_fn()$$);
CALL ebr.set_edition('ora$base');

SELECT ebr_test.err($$ALTER FUNCTION fwd_fn() RESET search_path$$, '55000',
  'RESET search_path is refused', 'cannot change search_path');
SELECT ebr_test.err($$ALTER FUNCTION fwd_fn() RESET ALL$$, '55000',
  'RESET ALL is refused', 'cannot change search_path');
SELECT ebr_test.err($$ALTER FUNCTION fwd_fn() SET search_path = pg_catalog$$, '55000',
  'SET search_path is refused', 'cannot change search_path');
SELECT ebr_test.eq((SELECT EXISTS (SELECT 1 FROM unnest(proconfig) AS c
  WHERE c LIKE 'search_path=%') FROM pg_catalog.pg_proc
  WHERE oid = 'app.fwd_fn()'::regprocedure), true, 'pin remains installed');

-- Root-edition DML still executes the trigger body in v2.
INSERT INTO t VALUES (1);
SELECT ebr_test.eq((SELECT msg FROM log_), 'v2', 'trigger retains its edition after refused changes');
RESET ROLE;
RESET search_path;
