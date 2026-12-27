-- Non-regression tests for the security and robustness fixes.
\i test/reset.sql
CREATE SCHEMA app AUTHORIZATION regress_ebr_dev;
CALL ebr.enable_editions('app');
CALL ebr.create_edition('v2');
CALL ebr.create_edition('v3');
CALL ebr.grant_use('v2', 'regress_ebr_dev');
CALL ebr.grant_use('v3', 'regress_ebr_dev');
CALL ebr.grant_use('v3', 'regress_ebr_app');
SET ROLE regress_ebr_dev;
CALL ebr.set_edition('ora$base');
CREATE TABLE t (id int PRIMARY KEY, val int);
CREATE TABLE log_ (msg text);
CREATE FUNCTION tr_fn() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN RETURN NEW; END $$;
CREATE TRIGGER tr AFTER INSERT ON t FOR EACH ROW EXECUTE FUNCTION tr_fn();
CREATE TABLE batch_t (id int PRIMARY KEY, val int);
CREATE FUNCTION batch_fn() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN NEW.val := NEW.val + 1; RETURN NEW; END $$;
CREATE TABLE ev_base (id int PRIMARY KEY, val text);
CREATE TABLE ev_log (msg text);
CREATE FUNCTION ev_fn() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN INSERT INTO ev_log VALUES (TG_TABLE_NAME || ':' || TG_OP || ':' || NEW.val); RETURN NEW; END $$;
CALL ebr.create_editioning_view($$CREATE VIEW ev AS SELECT id, val FROM ev_base$$);
CREATE TRIGGER ev_trg BEFORE INSERT ON ev FOR EACH ROW EXECUTE FUNCTION ev_fn();
CREATE VIEW not_ev AS SELECT id FROM t;
CALL ebr.set_edition('v2');
CALL ebr.create_crossedition_trigger('forward', $$CREATE TRIGGER batch_fwd BEFORE INSERT OR UPDATE ON batch_t FOR EACH ROW EXECUTE FUNCTION batch_fn()$$);
INSERT INTO batch_t VALUES (1, 0);
CALL ebr.set_edition('ora$base');

-- Registry tables are readable, but their rows cannot be written directly by
-- an object owner.  The C pipeline has a separate backend-private capability.
SELECT ebr_test.err($$INSERT INTO ebr.trigger_version (table_oid, schema_name, table_name, trigger_name, edition_name) VALUES ('app.t', 'app', 't', 'forged', 'v2')$$, '42501', 'owner direct trigger registry insert denied', 'row-level security');
SELECT ebr_test.err($$INSERT INTO ebr.nonexistent (edition_name, schema_name, layer_schema, object_class, object_kind, object_name) VALUES ('v2', 'app', 'app$v2', 'proc', 'function', 'forged')$$, '42501', 'owner direct marker insert denied', 'row-level security');
SELECT ebr_test.err($$INSERT INTO ebr.editioning_view (view_oid, schema_name, view_name, table_oid, edition_name) VALUES ('app.not_ev', 'app', 'not_ev', 'app.t', 'v2')$$, '42501', 'owner direct view registry insert denied', 'row-level security');
UPDATE ebr.trigger_version SET nonexistent = true WHERE trigger_name = 'tr';
DELETE FROM ebr.trigger_version WHERE trigger_name = 'tr';
SELECT ebr_test.eq((SELECT count(*) FROM ebr.trigger_version WHERE trigger_name = 'tr' AND NOT nonexistent)::int, 1, 'owner direct registry update and delete affect no rows');
UPDATE ebr.nonexistent SET status = 'invalid';
DELETE FROM ebr.nonexistent;
UPDATE ebr.editioning_view SET read_only = true;
DELETE FROM ebr.editioning_view;
SELECT ebr_test.eq((SELECT count(*) FROM ebr.editioning_view WHERE view_oid = 'app.ev'::regclass)::int, 1, 'owner direct view registry changes affect no rows');

-- IDs are values, never array indexes.  A sparse maximum ID and a negative ID
-- must not cause a large allocation or a backend crash.
RESET ROLE;
INSERT INTO ebr.trigger_version (version_id, table_oid, schema_name, table_name, trigger_name, edition_name, kind, nonexistent)
OVERRIDING SYSTEM VALUE VALUES (2147483647, 'app.t'::regclass, 'app', 't', 'large_id', 'v2', 'regular', true);
SELECT ebr_test.eq(ebr.trigger_fires(2147483647), false, 'maximum sparse version ID is safe');
SELECT ebr_test.eq(ebr.trigger_fires(-1000000), false, 'negative version ID is safe');
SELECT ebr_test.err($$INSERT INTO ebr.trigger_version (version_id, table_oid, schema_name, table_name, trigger_name, edition_name) OVERRIDING SYSTEM VALUE VALUES (-1, 'app.t', 'app', 't', 'negative_id', 'v2')$$, '23514', 'negative identity value rejected');
DELETE FROM ebr.trigger_version WHERE version_id = 2147483647;

-- Internal switches and pipeline flags are not user controls.
SET ROLE regress_ebr_dev;
CALL ebr.set_edition('ora$base');
SELECT ebr_test.err($$SET ebr.internal = on$$, '42501', 'ebr.internal is superuser only', 'permission denied');
SELECT ebr_test.err($$SET ebr.session_edition = 'v2'$$, '42501', 'session edition GUC is superuser only', 'permission denied');
SET ebr.crossedition_kind = 'forward';
CREATE TABLE flag_t (id int);
CREATE FUNCTION flag_fn() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN RETURN NEW; END $$;
CREATE TRIGGER flag_tr AFTER INSERT ON flag_t FOR EACH ROW EXECUTE FUNCTION flag_fn();
SELECT ebr_test.eq((SELECT kind FROM ebr.trigger_version WHERE trigger_name = 'flag_tr' AND edition_name = 'ora$base'), 'regular', 'crossedition_kind placeholder has no effect');
RESET ebr.crossedition_kind;
SET ebr.editioning_view = 'on';
CREATE VIEW not_ev2 AS SELECT id FROM flag_t;
SELECT ebr_test.eq((SELECT count(*) FROM ebr.editioning_view WHERE view_oid = 'app.not_ev2'::regclass)::int, 0, 'editioning_view placeholder has no effect');
RESET ebr.editioning_view;

-- USE on a child does not authorize its parent through a manual path, and
-- revoking USE takes effect without waiting for a search_path change.
SET ROLE regress_ebr_app;
SET search_path = app, public;
CALL ebr.set_edition('v3');
SELECT ebr_test.err($$CALL ebr.set_edition('v2')$$, '42501', 'child USE does not authorize parent');
SET search_path = app$v2, app, public;
SELECT ebr_test.eq(ebr.current_edition(), 'ora$base', 'manual parent path is not authorized');
SELECT ebr_test.err($$SELECT ebr.search_path_for('v2')$$, '42501', 'search_path_for checks USE');
RESET ROLE;
CALL ebr.revoke_use('v3', 'regress_ebr_app');
GRANT USAGE ON SCHEMA app$v3 TO regress_ebr_app;
SET ROLE regress_ebr_app;
SELECT ebr_test.eq(ebr.current_edition(), 'ora$base', 'USE revocation invalidates cached edition');
RESET ROLE;
CALL ebr.grant_use('v3', 'regress_ebr_app');

-- Session edition state follows transaction rollback.
SET ROLE regress_ebr_dev;
CALL ebr.set_edition('ora$base');
BEGIN;
CALL ebr.set_edition('v2');
ROLLBACK;
SELECT ebr_test.eq(ebr.session_edition(), 'ora$base', 'rollback restores private session edition');
SELECT ebr_test.eq(ebr.current_edition(), 'ora$base', 'rollback restores current edition');

-- A table owner cannot pin another role's function.  The legitimate pin was
-- created by a superuser; the attacker keeps the function owner's settings.
RESET ROLE;
CALL ebr.set_edition('ora$base');
CREATE TABLE app.pin_t (id int PRIMARY KEY);
ALTER TABLE app.pin_t OWNER TO regress_ebr_app;
CREATE FUNCTION app.pin_fn() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN RETURN NEW; END $$;
ALTER FUNCTION app.pin_fn() OWNER TO regress_ebr_dev;
GRANT USAGE ON SCHEMA app TO regress_ebr_app;
CALL ebr.set_edition('v2');
CALL ebr.create_crossedition_trigger('forward', $$CREATE TRIGGER pin_trg BEFORE INSERT ON app.pin_t FOR EACH ROW EXECUTE FUNCTION app.pin_fn()$$);
CALL ebr.set_edition('ora$base');
ALTER FUNCTION app.pin_fn() RESET search_path;
SET ROLE regress_ebr_app;
CALL ebr.set_edition('v3');
SELECT ebr_test.err($$CALL ebr.create_crossedition_trigger('forward', $dd$CREATE TRIGGER pin_attack BEFORE INSERT ON app.pin_t FOR EACH ROW EXECUTE FUNCTION app.pin_fn()$dd$)$$, '42501', 'table owner cannot pin another role function', 'permission denied');
SELECT ebr_test.err($$SELECT ebr._pin_crossedition_function('app.pin_fn()'::regprocedure::oid, 'v3', 'forward', 'app')$$, '42501', 'pin helper is revoked', 'permission denied');
RESET ROLE;
SELECT ebr_test.eq((SELECT proconfig FROM pg_proc WHERE oid = 'app.pin_fn()'::regprocedure) IS NULL, true, 'unauthorized pin left proconfig unchanged');

-- Mutating internal SQL entry points are not public API.
SET ROLE regress_ebr_app;
SELECT ebr_test.err($$SELECT ebr._version_trigger(0, 'v2', 'regular', false, 'x')$$, '42501', '_version_trigger revoked', 'permission denied');
SELECT ebr_test.err($$SELECT ebr._exec_in_edition('SELECT 1', 'v2', NULL)$$, '42501', '_exec_in_edition revoked', 'permission denied');
SELECT ebr_test.err($$SELECT ebr._actualize_if_inherited(0, 0)$$, '42501', '_actualize_if_inherited revoked', 'permission denied');
SELECT ebr_test.err($$SELECT ebr._forget_version(1)$$, '42501', '_forget_version revoked', 'permission denied');
SELECT ebr_test.err($$SELECT ebr._apply_forward(1, 0, NULL)$$, '42501', '_apply_forward revoked', 'permission denied');
SELECT ebr_test.err($$SELECT ebr._restore_lifted()$$, '42501', '_restore_lifted revoked', 'permission denied');
RESET ROLE;

-- Internal event, registry and plan helpers are not executable SQL API.
SELECT ebr_test.eq(has_function_privilege('regress_ebr_app', 'ebr._registry_changed()', 'EXECUTE'), false, '_registry_changed revoked');
SELECT ebr_test.eq(has_function_privilege('regress_ebr_app', 'ebr._on_ddl_start()', 'EXECUTE'), false, '_on_ddl_start revoked');
SELECT ebr_test.eq(has_function_privilege('regress_ebr_app', 'ebr._on_ddl_end()', 'EXECUTE'), false, '_on_ddl_end revoked');
SELECT ebr_test.eq(has_function_privilege('regress_ebr_app', 'ebr._on_sql_drop()', 'EXECUTE'), false, '_on_sql_drop revoked');
SELECT ebr_test.eq(has_function_privilege('regress_ebr_app', 'ebr._on_view_ddl(oid,boolean)', 'EXECUTE'), false, '_on_view_ddl revoked');
SELECT ebr_test.eq(has_function_privilege('regress_ebr_app', 'ebr._on_trigger_ddl(text,oid)', 'EXECUTE'), false, '_on_trigger_ddl revoked');
SELECT ebr_test.eq(has_function_privilege('regress_ebr_app', 'ebr._on_trigger_drop(oid)', 'EXECUTE'), false, '_on_trigger_drop revoked');
SELECT ebr_test.eq(has_function_privilege('regress_ebr_app', 'ebr._create_layer(name,text)', 'EXECUTE'), false, '_create_layer revoked');
SELECT ebr_test.eq(has_function_privilege('regress_ebr_app', 'ebr._push_path(text,name)', 'EXECUTE'), false, '_push_path revoked');
SELECT ebr_test.eq(has_function_privilege('regress_ebr_app', 'ebr._apply_use_grants()', 'EXECUTE'), false, '_apply_use_grants revoked');
SELECT ebr_test.eq(has_function_privilege('regress_ebr_app', 'ebr._refresh_defaults()', 'EXECUTE'), false, '_refresh_defaults revoked');
SELECT ebr_test.eq(has_function_privilege('regress_ebr_app', 'ebr._invalidate_plans(oid,oid)', 'EXECUTE'), false, '_invalidate_plans revoked');
SELECT ebr_test.eq(has_function_privilege('regress_ebr_app', 'ebr._flush_plan_invalidations()', 'EXECUTE'), false, '_flush_plan_invalidations revoked');

-- A forged row naming another role's object is not a marker.
BEGIN;
INSERT INTO ebr.nonexistent (edition_name, schema_name, layer_schema, object_class, object_kind, object_name, argtypes, objid)
VALUES ('v2', 'app', 'app$v2', 'proc', 'function', 'pin_fn', '', 'app.pin_fn()'::regprocedure::oid);
SELECT ebr_test.eq(ebr._is_marker('pg_proc'::regclass, 'app.pin_fn()'::regprocedure::oid), false, 'forged marker row is ignored');
ROLLBACK;

-- Marker authenticity is checked both while the object exists and during
-- sql_drop, after its comment and catalog entry have disappeared.
RESET ROLE;
CALL ebr.set_edition('ora$base');
CREATE FUNCTION app.marker_fn() RETURNS int LANGUAGE sql AS 'SELECT 1';
CALL ebr.set_edition('v2');
CREATE FUNCTION marker_fn() RETURNS int LANGUAGE sql AS 'SELECT 2';
CALL ebr.drop_object('function', 'marker_fn()');
SELECT ebr_test.eq(ebr._is_marker('pg_proc'::regclass, 'app$v2.marker_fn()'::regprocedure::oid), true, 'legitimate marker positive control');
SELECT ebr_test.err($$DROP FUNCTION "app$v2".marker_fn()$$, '42883', 'legitimate marker survives native drop attempt', 'does not exist');
BEGIN;
UPDATE ebr.nonexistent SET layer_schema = 'app' WHERE objid = 'app$v2.marker_fn()'::regprocedure::oid;
SELECT ebr_test.eq(ebr._is_marker('pg_proc'::regclass, 'app$v2.marker_fn()'::regprocedure::oid), false, 'mismatched marker layer is ignored');
ROLLBACK;
BEGIN;
UPDATE ebr.nonexistent SET edition_name = 'v3' WHERE objid = 'app$v2.marker_fn()'::regprocedure::oid;
SELECT ebr_test.eq(ebr._is_marker('pg_proc'::regclass, 'app$v2.marker_fn()'::regprocedure::oid), false, 'mismatched marker edition is ignored');
ROLLBACK;
BEGIN;
COMMENT ON FUNCTION "app$v2".marker_fn() IS 'forged comment';
SELECT ebr_test.eq(ebr._is_marker('pg_proc'::regclass, 'app$v2.marker_fn()'::regprocedure::oid), false, 'mismatched marker comment is ignored');
ROLLBACK;

-- A fully populated forged row is not writable by an ordinary role, even
-- when it names a real victim function and every metadata column is present.
SET ROLE regress_ebr_dev;
SELECT ebr_test.err($$INSERT INTO ebr.nonexistent (marker_id, edition_name, schema_name, layer_schema, object_class, object_kind, object_name, argtypes, result, objid, status, message) VALUES (900002, 'v2', 'app', 'app$v2', 'proc', 'function', 'pin_fn', '', 'trigger', 'app.pin_fn()'::regprocedure::oid, 'dropped', 'forged')$$, '42501', 'fully populated forged marker insert denied', 'row-level security');
RESET ROLE;
SELECT ebr_test.eq((SELECT count(*) FROM ebr.nonexistent WHERE marker_id = 900002)::int, 0, 'forged marker row was not stored');

-- The dropped-object fallback also rejects a real, non-marker object with a
-- forged registry row.  The pre-drop snapshot contains only genuine markers.
CREATE FUNCTION forged_drop() RETURNS int LANGUAGE sql AS 'SELECT 1';
INSERT INTO ebr.nonexistent (marker_id, edition_name, schema_name, layer_schema, object_class, object_kind, object_name, argtypes, result, objid, status, message)
VALUES (900001, 'v2', 'app', 'app$v2', 'proc', 'function', 'forged_drop', '', 'int', 'app$v2.forged_drop()'::regprocedure::oid, 'dropped', NULL);
DROP FUNCTION forged_drop();
SELECT ebr_test.eq(to_regprocedure('app$v2.forged_drop()') IS NULL, true, 'forged dropped object is not treated as a marker');
DELETE FROM ebr.nonexistent WHERE marker_id = 900001;

-- Granting only the public drop_edition procedure is sufficient; the hidden
-- SECURITY DEFINER helper does not need a separate grant.
CALL ebr.create_edition('drop_grant');
CREATE ROLE regress_ebr_drop LOGIN;
GRANT EXECUTE ON PROCEDURE ebr.drop_edition(text, boolean) TO regress_ebr_drop;
SET search_path = app, public;
SET ROLE regress_ebr_drop;
CALL ebr.drop_edition('drop_grant');
RESET ROLE;
SELECT ebr_test.eq(current_setting('search_path'), 'app, public', 'drop_edition restores caller search_path');
SELECT ebr_test.eq((SELECT count(*) FROM ebr.edition WHERE edition_name = 'drop_grant')::int, 0, 'public drop_edition grant works without helper grant');
RESET search_path;
CALL ebr.set_edition('v2');
DROP OWNED BY regress_ebr_drop;
DROP ROLE regress_ebr_drop;

-- Batch arguments are validated, atomic batched calls are rejected, and the
-- internal apply routine still works for the legitimate caller.
SET ROLE regress_ebr_dev;
CALL ebr.set_edition('ora$base');
SELECT ebr_test.err($$CALL ebr.apply_crossedition_trigger('batch_t', 'batch_fwd', 0)$$, '22023', 'zero batch size rejected', 'batch_size');
SELECT ebr_test.err($$CALL ebr.apply_crossedition_trigger('batch_t', 'batch_fwd', -1)$$, '22023', 'negative batch size rejected', 'batch_size');
SELECT ebr_test.err($$CALL ebr.apply_crossedition_trigger('batch_t', 'batch_fwd', 1)$$, '25001', 'atomic batched call rejected', 'non-atomic');
CALL ebr.apply_crossedition_trigger('batch_t', 'batch_fwd');
SELECT ebr_test.eq((SELECT val FROM batch_t WHERE id = 1), 1, 'unbatched apply works without SQL helper');
CALL ebr.apply_crossedition_trigger('batch_t', 'batch_fwd', batch_size => 1);
SELECT ebr_test.eq((SELECT val FROM batch_t WHERE id = 1), 2, 'non-atomic batched apply works');

-- Physical names cannot be used to alter another edition's trigger, while the
-- logical API still actualizes and changes only the current edition.
CREATE TABLE app.shared_t (id int);
CREATE FUNCTION app.shared_fn() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN RETURN NEW; END $$;
CALL ebr.set_edition('v2');
CALL ebr.create_crossedition_trigger('forward', $$CREATE TRIGGER shared_fwd BEFORE INSERT ON app.shared_t FOR EACH ROW EXECUTE FUNCTION app.shared_fn()$$);
SELECT ebr_test.err($$CALL ebr.create_crossedition_trigger('reverse', $dd$CREATE TRIGGER shared_rev BEFORE INSERT ON app.shared_t FOR EACH ROW EXECUTE FUNCTION app.shared_fn()$dd$)$$, '42710', 'ambiguous crossedition function reuse rejected', 'another context');
SELECT ebr_test.err($$ALTER TABLE t DISABLE TRIGGER USER$$, '55000', 'non-superuser TRIGGER USER cannot cross editions', 'ALL or USER');
SELECT ebr_test.err($$ALTER TABLE t DISABLE TRIGGER ALL$$, '55000', 'non-superuser TRIGGER ALL cannot cross editions', 'ALL or USER');
SELECT ebr_test.err($$ALTER TABLE t ENABLE TRIGGER USER$$, '55000', 'non-superuser ENABLE TRIGGER USER cannot cross editions', 'ALL or USER');
SELECT ebr_test.err($$ALTER TABLE t ENABLE TRIGGER ALL$$, '55000', 'non-superuser ENABLE TRIGGER ALL cannot cross editions', 'ALL or USER');
SELECT ebr_test.eq((SELECT tgenabled::text FROM pg_catalog.pg_trigger WHERE tgrelid = 'app.t'::regclass AND tgname = 'tr$ora$base'), 'O', 'ALL and USER attempts preserve root trigger');
SELECT ebr_test.err($$ALTER TABLE t DISABLE TRIGGER "tr$ora$base"$$, '55000', 'physical trigger name cannot cross editions', 'belongs to edition');
ALTER TABLE t DISABLE TRIGGER tr;
SELECT ebr_test.eq((SELECT status FROM ebr.triggers_ae WHERE trigger_name = 'tr' AND edition_name = 'v2'), 'DISABLED', 'logical alter disables child version');
SELECT ebr_test.eq((SELECT status FROM ebr.triggers_ae WHERE trigger_name = 'tr' AND edition_name = 'ora$base'), 'ENABLED', 'logical alter preserves root version');

-- Rebinding an inherited row trigger preserves its editioning-view restriction.
CALL ebr.set_edition('ora$base');
CALL ebr.set_edition('v2');
CALL ebr.set_trigger_enabled('ev_trg', 'ev_base', true);
SELECT ebr_test.eq((SELECT ev_view_name FROM ebr.trigger_version WHERE trigger_name = 'ev_trg' AND edition_name = 'v2'), 'ev', 'rebind preserves editioning view name');
DELETE FROM ev_log;
INSERT INTO ev_base VALUES (1, 'direct');
SELECT ebr_test.eq((SELECT count(*) FROM ev_log)::int, 0, 'rebound row trigger ignores direct table DML');
INSERT INTO ev VALUES (2, 'view');
SELECT ebr_test.eq((SELECT count(*) FROM ev_log)::int, 1, 'rebound row trigger fires through view');

-- Short SQLSTATE input is safe, and rollback disarms uninstall preparation.
RESET ROLE;
SELECT ebr_test.err($$SELECT ebr._raise('', 'x')$$, 'XX000', 'short SQLSTATE uses fallback', 'x');

-- A preparation made inside an aborted subtransaction must not survive.
BEGIN;
DO $$
BEGIN
  BEGIN
    CALL ebr.prepare_uninstall();
    RAISE EXCEPTION 'rollback nested preparation';
  EXCEPTION WHEN OTHERS THEN
    NULL;
  END;
END $$;
COMMIT;
SELECT ebr_test.err($$DROP EXTENSION pg_ebr$$, '2BP01', 'subtransaction rollback disarms preparation', 'explicit uninstall preparation');

-- Excessive subtransaction nesting fails closed instead of leaving the
-- privileged pipeline or uninstall token armed.
CREATE FUNCTION ebr_test.deep_nesting(n int) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF n > 0 THEN
    BEGIN
      PERFORM ebr_test.deep_nesting(n - 1);
    EXCEPTION WHEN OTHERS THEN
      NULL;
    END;
  END IF;
END $$;
CALL ebr.prepare_uninstall();
SELECT ebr_test.deep_nesting(70);
SELECT ebr_test.err($$DROP EXTENSION pg_ebr$$, '2BP01', 'excessive nesting fails closed', 'explicit uninstall preparation');
DROP FUNCTION ebr_test.deep_nesting(int);

-- A failed prepared DROP consumes the token even when its exception
-- subtransaction is rolled back.  A retry needs a fresh preparation.
BEGIN;
CALL ebr.prepare_uninstall();
DO $$
BEGIN
  BEGIN
    EXECUTE 'DROP EXTENSION pg_ebr';
  EXCEPTION WHEN OTHERS THEN
    NULL;
  END;
END $$;
COMMIT;
SELECT ebr_test.err($$DROP EXTENSION pg_ebr$$, '2BP01', 'failed drop consumes uninstall preparation', 'explicit uninstall preparation');

BEGIN;
CALL ebr.prepare_uninstall();
ROLLBACK;
SELECT ebr_test.err($$DROP EXTENSION pg_ebr CASCADE$$, '2BP01', 'rollback disarms uninstall preparation', 'explicit uninstall preparation');
SELECT ebr_test.err($$DROP EXTENSION pg_ebr$$, '2BP01', 'plain drop requires preparation', 'explicit uninstall preparation');
RESET search_path;

-- Function argument types in marker identity must not depend on the caller's
-- search_path.  Create the marker while the type is visible unqualified, then
-- attempt a native drop after resetting the path.
CALL ebr.set_edition('ora$base');
SET search_path = app, public;
CREATE TYPE marker_token AS ENUM ('a', 'b');
CREATE FUNCTION typed_marker_fn(marker_token) RETURNS int LANGUAGE sql AS 'SELECT 1';
CALL ebr.set_edition('v2');
SET search_path = app$v2, app, public;
CREATE FUNCTION typed_marker_fn(marker_token) RETURNS int LANGUAGE sql AS 'SELECT 2';
CALL ebr.drop_object('function', 'typed_marker_fn(marker_token)');
SELECT ebr_test.eq((SELECT argtypes FROM ebr.nonexistent WHERE object_name = 'typed_marker_fn' AND layer_schema = 'app$v2'), 'app.marker_token', 'marker argument type is search_path independent');
RESET search_path;
SELECT ebr_test.err($$DROP FUNCTION "app$v2".typed_marker_fn(app.marker_token)$$, '42883', 'native typed marker drop is blocked after search_path change', 'does not exist');
