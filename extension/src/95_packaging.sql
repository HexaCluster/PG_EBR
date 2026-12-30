-- Packaging (NFR-02): what pg_dump saves, and how to finish a restore.
--
-- Registry tables are extension configuration tables, so pg_dump saves their rows. The installed
-- root edition row is created by this script and therefore excluded; its retirement is kept in
-- ebr.setting (root_retired_at). OIDs cannot survive a restore: tables and views are referenced
-- as regclass (saved by name), and trigger and marker OIDs are recomputed by ebr.after_restore().
--
-- Restore procedure (see README.md, "Backup and restore"):
--   PGOPTIONS='-c ebr.internal=on' pg_restore -d newdb dump   -- event triggers stand aside
--   psql -d newdb -c 'CALL ebr.after_restore()'
SELECT pg_catalog.pg_extension_config_dump('ebr.edition', 'WHERE edition_name <> ''ora$base''');
SELECT pg_catalog.pg_extension_config_dump('ebr.edition_edition_id_seq', '');
SELECT pg_catalog.pg_extension_config_dump('ebr.enabled_schema', '');
SELECT pg_catalog.pg_extension_config_dump('ebr.enabled_schema_position_seq', '');
SELECT pg_catalog.pg_extension_config_dump('ebr.layer', '');
SELECT pg_catalog.pg_extension_config_dump('ebr.setting', '');
SELECT pg_catalog.pg_extension_config_dump('ebr.role_default', '');
SELECT pg_catalog.pg_extension_config_dump('ebr.use_grant', '');
SELECT pg_catalog.pg_extension_config_dump('ebr.nonexistent', '');
SELECT pg_catalog.pg_extension_config_dump('ebr.nonexistent_marker_id_seq', '');
SELECT pg_catalog.pg_extension_config_dump('ebr.trigger_version', '');
SELECT pg_catalog.pg_extension_config_dump('ebr.trigger_version_version_id_seq', '');
SELECT pg_catalog.pg_extension_config_dump('ebr.editioning_view', '');
SELECT pg_catalog.pg_extension_config_dump('ebr.noneditionable', '');

-- Recompute everything that is stored as an OID or derived from the registry.
CREATE PROCEDURE ebr.after_restore()
LANGUAGE c AS 'MODULE_PATHNAME', 'ebr_after_restore';
REVOKE EXECUTE ON PROCEDURE ebr.after_restore() FROM PUBLIC;

-- ---------------------------------------------------------------------------------------------
-- Cache invalidation for the C dispatch
-- ---------------------------------------------------------------------------------------------

-- Every change to the tables the dispatch decision depends on touches ebr.registry_gen. The
-- resulting relcache invalidation reaches every backend, and the C cache reloads.
CREATE TABLE ebr.registry_gen (unused integer);

CREATE FUNCTION ebr._registry_changed() RETURNS trigger
LANGUAGE c SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS 'MODULE_PATHNAME', 'ebr_registry_changed';

CREATE TRIGGER registry_changed AFTER INSERT OR UPDATE OR DELETE OR TRUNCATE ON ebr.edition
    FOR EACH STATEMENT EXECUTE FUNCTION ebr._registry_changed();
CREATE TRIGGER registry_changed AFTER INSERT OR UPDATE OR DELETE OR TRUNCATE ON ebr.layer
    FOR EACH STATEMENT EXECUTE FUNCTION ebr._registry_changed();
CREATE TRIGGER registry_changed AFTER INSERT OR UPDATE OR DELETE OR TRUNCATE ON ebr.enabled_schema
    FOR EACH STATEMENT EXECUTE FUNCTION ebr._registry_changed();
CREATE TRIGGER registry_changed AFTER INSERT OR UPDATE OR DELETE OR TRUNCATE ON ebr.setting
    FOR EACH STATEMENT EXECUTE FUNCTION ebr._registry_changed();
CREATE TRIGGER registry_changed AFTER INSERT OR UPDATE OR DELETE OR TRUNCATE ON ebr.use_grant
    FOR EACH STATEMENT EXECUTE FUNCTION ebr._registry_changed();
CREATE TRIGGER registry_changed AFTER INSERT OR UPDATE OR DELETE OR TRUNCATE ON ebr.role_default
    FOR EACH STATEMENT EXECUTE FUNCTION ebr._registry_changed();
CREATE TRIGGER registry_changed AFTER INSERT OR UPDATE OR DELETE OR TRUNCATE ON ebr.trigger_version
    FOR EACH STATEMENT EXECUTE FUNCTION ebr._registry_changed();
CREATE TRIGGER registry_changed AFTER INSERT OR UPDATE OR DELETE OR TRUNCATE ON ebr.editioning_view
    FOR EACH STATEMENT EXECUTE FUNCTION ebr._registry_changed();
