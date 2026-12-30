-- Registry writes by ordinary object owners (not only superusers).
-- The event triggers run with the privileges of the user issuing the DDL, so the registry rows
-- they maintain must be writable by that user, and by nobody else. Row-level security ties
-- every row to the object it describes; rows whose object is already gone may be removed by
-- anyone (cascaded clean-up). Reading stays open to everyone. The policy helpers are C
-- (ebr_ddl.c), using the system caches and PostgreSQL's own privilege checks.

CREATE FUNCTION ebr._owns_relation(p_rel oid) RETURNS boolean
LANGUAGE c STABLE AS 'MODULE_PATHNAME', 'ebr_owns_relation';

CREATE FUNCTION ebr._relation_gone(p_rel oid) RETURNS boolean
LANGUAGE c STABLE AS 'MODULE_PATHNAME', 'ebr_relation_gone';

CREATE FUNCTION ebr._can_create_in(p_schema name) RETURNS boolean
LANGUAGE c STABLE AS 'MODULE_PATHNAME', 'ebr_can_create_in';

CREATE FUNCTION ebr._schema_gone(p_schema name) RETURNS boolean
LANGUAGE c STABLE AS 'MODULE_PATHNAME', 'ebr_schema_gone';

-- True only while pg_ebr's C code is performing an internal registry write.
-- This is backend-private state and cannot be set by a SQL user.
CREATE FUNCTION ebr._registry_write_trusted() RETURNS boolean
LANGUAGE c STABLE AS 'MODULE_PATHNAME', 'ebr_registry_write_trusted_sql';

ALTER TABLE ebr.trigger_version ENABLE ROW LEVEL SECURITY;
CREATE POLICY read_all ON ebr.trigger_version FOR SELECT USING (true);
CREATE POLICY owner_insert ON ebr.trigger_version FOR INSERT WITH CHECK (ebr._registry_write_trusted() AND ebr._owns_relation(table_oid));
CREATE POLICY owner_update ON ebr.trigger_version FOR UPDATE USING (ebr._registry_write_trusted() AND ebr._owns_relation(table_oid)) WITH CHECK (ebr._registry_write_trusted() AND ebr._owns_relation(table_oid));
CREATE POLICY owner_delete ON ebr.trigger_version FOR DELETE USING ((ebr._registry_write_trusted() AND ebr._owns_relation(table_oid)) OR ebr._relation_gone(table_oid));

ALTER TABLE ebr.nonexistent ENABLE ROW LEVEL SECURITY;
CREATE POLICY read_all ON ebr.nonexistent FOR SELECT USING (true);
CREATE POLICY creator_insert ON ebr.nonexistent FOR INSERT WITH CHECK (ebr._registry_write_trusted() AND ebr._can_create_in(layer_schema));
CREATE POLICY creator_update ON ebr.nonexistent FOR UPDATE USING (ebr._registry_write_trusted() AND ebr._can_create_in(layer_schema)) WITH CHECK (ebr._registry_write_trusted() AND ebr._can_create_in(layer_schema));
CREATE POLICY creator_delete ON ebr.nonexistent FOR DELETE USING ((ebr._registry_write_trusted() AND ebr._can_create_in(layer_schema)) OR ebr._schema_gone(layer_schema));

ALTER TABLE ebr.editioning_view ENABLE ROW LEVEL SECURITY;
CREATE POLICY read_all ON ebr.editioning_view FOR SELECT USING (true);
CREATE POLICY owner_insert ON ebr.editioning_view FOR INSERT WITH CHECK (ebr._registry_write_trusted() AND ebr._owns_relation(view_oid));
CREATE POLICY owner_update ON ebr.editioning_view FOR UPDATE USING (ebr._registry_write_trusted() AND ebr._owns_relation(view_oid)) WITH CHECK (ebr._registry_write_trusted() AND ebr._owns_relation(view_oid));
CREATE POLICY owner_delete ON ebr.editioning_view FOR DELETE USING ((ebr._registry_write_trusted() AND ebr._owns_relation(view_oid)) OR ebr._relation_gone(view_oid));

ALTER TABLE ebr.noneditionable ENABLE ROW LEVEL SECURITY;
CREATE POLICY read_all ON ebr.noneditionable FOR SELECT USING (true);
CREATE POLICY creator_insert ON ebr.noneditionable FOR INSERT WITH CHECK (ebr._registry_write_trusted() AND ebr._can_create_in(schema_name));
CREATE POLICY creator_delete ON ebr.noneditionable FOR DELETE USING ((ebr._registry_write_trusted() AND ebr._can_create_in(schema_name)) OR ebr._schema_gone(schema_name));

-- A dropped base schema is unregistered by whoever dropped it.
ALTER TABLE ebr.enabled_schema ENABLE ROW LEVEL SECURITY;
CREATE POLICY read_all ON ebr.enabled_schema FOR SELECT USING (true);
CREATE POLICY gone_delete ON ebr.enabled_schema FOR DELETE USING (ebr._schema_gone(schema_name));

GRANT INSERT, UPDATE, DELETE ON ebr.trigger_version, ebr.nonexistent, ebr.editioning_view TO PUBLIC;
GRANT INSERT, DELETE ON ebr.noneditionable TO PUBLIC;
GRANT DELETE ON ebr.enabled_schema TO PUBLIC;

-- These entry points are implementation details, not SQL API.  Their C callers
-- invoke the underlying C routines directly, so revoking SQL EXECUTE does not
-- disable the extension's own DDL pipeline.
REVOKE EXECUTE ON FUNCTION
    ebr._raise(text, text, text, text),
    ebr._internal(boolean),
    ebr._exec_in_edition(text, text, name),
    ebr._relocate(oid, oid, text, name),
    ebr._version_trigger(oid, text, text, boolean, name),
    ebr._create_marker(integer),
    ebr._add_marker(name, text, oid, oid, text, text),
    ebr._copy_acl(oid, oid, oid),
    ebr._on_new_version(oid, oid),
    ebr._rebind_dependents(oid, oid, oid),
    ebr._repin_crossedition(oid),
    ebr._apply_use_grants(),
    ebr._refresh_defaults(),
    ebr._create_layer(name, text),
    ebr._push_path(text, name),
    ebr._pop_path(text),
    ebr._forget_version(integer),
    ebr._on_trigger_ddl(text, oid),
    ebr._on_trigger_drop(oid),
    ebr._on_view_ddl(oid, boolean),
    ebr._set_read_only_trigger(oid, boolean),
    ebr._register_editioning_view(oid, boolean),
    ebr._rebind_trigger(integer, text, text),
    ebr._after_enable(name),
    ebr._before_drop_edition(text),
    ebr._create_ev_trigger(oid, name, boolean, integer, text[], oid, text[], boolean),
    ebr._apply_forward(integer, integer, text),
    ebr._pin_crossedition_function(oid, text, text, name),
    ebr._restore_lifted(),
    ebr._on_ddl_start(),
    ebr._on_ddl_end(),
    ebr._on_sql_drop(),
    ebr._registry_changed(),
    ebr._invalidate_plans(oid, oid),
    ebr._flush_plan_invalidations()
FROM PUBLIC;
