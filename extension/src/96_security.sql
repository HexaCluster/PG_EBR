-- Registry writes by ordinary object owners (not only superusers).
-- The event triggers run with the privileges of the user issuing the DDL, so the registry rows
-- they maintain must be writable by that user, and by nobody else. Row-level security ties
-- every row to the object it describes; rows whose object is already gone may be removed by
-- anyone (cascaded clean-up). Reading stays open to everyone.

CREATE FUNCTION ebr._owns_relation(p_rel oid) RETURNS boolean
LANGUAGE sql STABLE AS $$
    SELECT EXISTS (SELECT 1 FROM pg_class c WHERE c.oid = p_rel AND pg_has_role(current_user, c.relowner, 'MEMBER'))
$$;

CREATE FUNCTION ebr._relation_gone(p_rel oid) RETURNS boolean
LANGUAGE sql STABLE AS $$
    SELECT NOT EXISTS (SELECT 1 FROM pg_class c WHERE c.oid = p_rel)
$$;

CREATE FUNCTION ebr._can_create_in(p_schema name) RETURNS boolean
LANGUAGE sql STABLE AS $$
    SELECT EXISTS (SELECT 1 FROM pg_namespace n WHERE n.nspname = p_schema AND has_schema_privilege(n.oid, 'CREATE'))
$$;

CREATE FUNCTION ebr._schema_gone(p_schema name) RETURNS boolean
LANGUAGE sql STABLE AS $$
    SELECT NOT EXISTS (SELECT 1 FROM pg_namespace n WHERE n.nspname = p_schema)
$$;

ALTER TABLE ebr.trigger_version ENABLE ROW LEVEL SECURITY;
CREATE POLICY read_all ON ebr.trigger_version FOR SELECT USING (true);
CREATE POLICY owner_insert ON ebr.trigger_version FOR INSERT WITH CHECK (ebr._owns_relation(table_oid));
CREATE POLICY owner_update ON ebr.trigger_version FOR UPDATE USING (ebr._owns_relation(table_oid)) WITH CHECK (ebr._owns_relation(table_oid));
CREATE POLICY owner_delete ON ebr.trigger_version FOR DELETE USING (ebr._owns_relation(table_oid) OR ebr._relation_gone(table_oid));

ALTER TABLE ebr.nonexistent ENABLE ROW LEVEL SECURITY;
CREATE POLICY read_all ON ebr.nonexistent FOR SELECT USING (true);
CREATE POLICY creator_insert ON ebr.nonexistent FOR INSERT WITH CHECK (ebr._can_create_in(layer_schema));
CREATE POLICY creator_update ON ebr.nonexistent FOR UPDATE USING (ebr._can_create_in(layer_schema)) WITH CHECK (ebr._can_create_in(layer_schema));
CREATE POLICY creator_delete ON ebr.nonexistent FOR DELETE USING (ebr._can_create_in(layer_schema) OR ebr._schema_gone(layer_schema));

ALTER TABLE ebr.editioning_view ENABLE ROW LEVEL SECURITY;
CREATE POLICY read_all ON ebr.editioning_view FOR SELECT USING (true);
CREATE POLICY owner_insert ON ebr.editioning_view FOR INSERT WITH CHECK (ebr._owns_relation(view_oid));
CREATE POLICY owner_update ON ebr.editioning_view FOR UPDATE USING (ebr._owns_relation(view_oid)) WITH CHECK (ebr._owns_relation(view_oid));
CREATE POLICY owner_delete ON ebr.editioning_view FOR DELETE USING (ebr._owns_relation(view_oid) OR ebr._relation_gone(view_oid));

-- A dropped base schema is unregistered by whoever dropped it.
ALTER TABLE ebr.enabled_schema ENABLE ROW LEVEL SECURITY;
CREATE POLICY read_all ON ebr.enabled_schema FOR SELECT USING (true);
CREATE POLICY gone_delete ON ebr.enabled_schema FOR DELETE USING (ebr._schema_gone(schema_name));

GRANT INSERT, UPDATE, DELETE ON ebr.trigger_version, ebr.nonexistent, ebr.editioning_view TO PUBLIC;
GRANT DELETE ON ebr.enabled_schema TO PUBLIC;
