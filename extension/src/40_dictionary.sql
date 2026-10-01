-- Dictionary views and SYS_CONTEXT. Object-level views (objects_ae, objects, triggers_ae,
-- editioning_views) are defined with the features they describe, in later files.

-- DBA_EDITIONS
CREATE VIEW ebr.editions AS
SELECT e.edition_name,
       e.parent_name AS parent_edition_name,
       e.usable,
       (e.edition_name = ebr.default_edition()) AS is_default,
       e.edition_id,
       e.created_at,
       e.retired_at
FROM ebr.edition e;

-- SYS_CONTEXT('USERENV', ...) for the parameters that concern editions. Edition names are
-- returned in upper case, as Oracle does; other namespaces return NULL.
CREATE FUNCTION ebr.sys_context(p_namespace text, p_parameter text) RETURNS text
LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_cur text;
    v_ses text;
BEGIN
    IF upper(p_namespace) <> 'USERENV' THEN
        RETURN NULL;
    END IF;
    CASE upper(p_parameter)
    WHEN 'CURRENT_EDITION_NAME' THEN RETURN upper(ebr.current_edition());
    WHEN 'SESSION_EDITION_NAME' THEN RETURN upper(ebr.session_edition());
    WHEN 'CURRENT_EDITION_ID' THEN
        v_cur := ebr.current_edition();
        RETURN (SELECT edition_id::text FROM ebr.edition WHERE edition_name = v_cur);
    WHEN 'SESSION_EDITION_ID' THEN
        v_ses := ebr.session_edition();
        RETURN (SELECT edition_id::text FROM ebr.edition WHERE edition_name = v_ses);
    WHEN 'CURRENT_SCHEMA' THEN
        RETURN coalesce((ebr._layer_info(current_schema())).schema_name::text, current_schema()::text);
    ELSE
        PERFORM ebr._raise('22023', format('unsupported USERENV parameter "%s"', p_parameter), 'ORA-02003');
    END CASE;
    RETURN NULL;
END $$;

GRANT SELECT ON ebr.editions TO PUBLIC;
