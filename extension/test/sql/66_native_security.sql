-- Limitation L-19: with the C dispatch, the trigger context cannot be faked by a session.
-- The crossedition context comes from the fmgr hook of pg_ebr_native, apply mode from a C
-- function; the settings ebr.xt_context and ebr.apply_trigger are ignored.
\i test/reset.sql
CALL ebr.set_native_dispatch(true);
CREATE SCHEMA app AUTHORIZATION regress_ebr_dev;
CALL ebr.enable_editions('app');
CALL ebr.create_edition('v2');
CALL ebr.grant_use('v2', 'regress_ebr_dev');
SET ROLE regress_ebr_dev;
CALL ebr.set_edition('ora$base');
CREATE TABLE t (id int PRIMARY KEY, a int, b int);
CREATE TABLE audit_ (msg text);
CREATE FUNCTION audit_fn() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER AS $$
BEGIN INSERT INTO app.audit_ VALUES ('audit ' || NEW.id); RETURN NEW; END $$;
CREATE TRIGGER audit AFTER INSERT OR UPDATE ON t FOR EACH ROW EXECUTE FUNCTION audit_fn();
CALL ebr.set_edition('v2');
CREATE FUNCTION fwd_fn() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN NEW.b := NEW.a * 2; RETURN NEW; END $$;
CALL ebr.create_crossedition_trigger('forward', $$CREATE TRIGGER fwd BEFORE INSERT OR UPDATE ON t FOR EACH ROW EXECUTE FUNCTION fwd_fn()$$);
GRANT USAGE ON SCHEMA app TO regress_ebr_app;
GRANT INSERT, SELECT ON app.t TO regress_ebr_app;
RESET ROLE;
-- a DML-only role tries to switch the triggers off
SET ROLE regress_ebr_app;
CALL ebr.set_edition('ora$base');
SET ebr.apply_trigger = '999';
INSERT INTO app.t (id, a) VALUES (1, 10);
RESET ebr.apply_trigger;
SET ebr.xt_context = 'forward:ora$base';
INSERT INTO app.t (id, a) VALUES (2, 20);
RESET ebr.xt_context;
RESET ROLE;
SELECT ebr_test.eq((SELECT string_agg(msg, ',' ORDER BY msg) FROM app.audit_), 'audit 1,audit 2', 'faked apply / crossedition settings do not suppress the audit trigger');
SELECT ebr_test.eq((SELECT string_agg(id || ':' || b, ',' ORDER BY id) FROM app.t), '1:20,2:40', 'forward trigger fired for both rows from ora$base');
-- the real mechanisms still work
SET ROLE regress_ebr_dev;
CALL ebr.set_edition('v2');
DELETE FROM app.audit_;
UPDATE app.t SET b = NULL;  -- from v2: neither forward (own edition) nor anything but audit fires
SELECT ebr_test.eq((SELECT count(*) FROM app.t WHERE b IS NULL)::int, 2, 'rows reset from v2');
DELETE FROM app.audit_;
CALL ebr.apply_crossedition_trigger('t', 'fwd');
SELECT ebr_test.eq((SELECT string_agg(id || ':' || b, ',' ORDER BY id) FROM app.t), '1:20,2:40', 'apply runs the forward trigger');
SELECT ebr_test.eq((SELECT count(*) FROM app.audit_)::int, 0, 'only the applied trigger fired (R-29)');
UPDATE app.t SET b = NULL;
DELETE FROM app.audit_;
CALL ebr.apply_crossedition_trigger('t', 'fwd', batch_size => 1);
SELECT ebr_test.eq((SELECT string_agg(id || ':' || b, ',' ORDER BY id) FROM app.t), '1:20,2:40', 'batched apply runs the forward trigger');
SELECT ebr_test.eq((SELECT count(*) FROM app.audit_)::int, 0, 'batched: only the applied trigger fired');
RESET ROLE;
RESET search_path;
