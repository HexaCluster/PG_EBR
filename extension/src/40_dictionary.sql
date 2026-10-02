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
LANGUAGE c STABLE AS 'MODULE_PATHNAME', 'ebr_sys_context';

GRANT SELECT ON ebr.editions TO PUBLIC;
