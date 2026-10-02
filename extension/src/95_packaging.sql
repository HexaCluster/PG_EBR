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

-- Recompute everything that is stored as an OID or derived from the registry.
CREATE PROCEDURE ebr.after_restore()
LANGUAGE plpgsql AS $$
DECLARE m record;
BEGIN
    IF EXISTS (SELECT 1 FROM ebr.setting WHERE name = 'root_retired_at') THEN
        UPDATE ebr.edition SET usable = false, retired_at = (SELECT value::timestamptz FROM ebr.setting WHERE name = 'root_retired_at')
        WHERE edition_name = 'ora$base';
    END IF;
    UPDATE ebr.trigger_version tv SET trigger_oid = tg.oid
    FROM pg_trigger tg WHERE tg.tgrelid = tv.table_oid AND tg.tgname = tv.physical_name;
    UPDATE ebr.trigger_version SET trigger_oid = NULL WHERE nonexistent;
    FOR m IN SELECT * FROM ebr.nonexistent LOOP
        UPDATE ebr.nonexistent SET objid = ebr._find_in_layer(m.layer_schema, m.object_class, m.object_name, m.argtypes)
        WHERE marker_id = m.marker_id;
    END LOOP;
    PERFORM ebr._apply_use_grants();
    PERFORM ebr._refresh_defaults();
    IF EXISTS (SELECT 1 FROM ebr.setting WHERE name = 'native_dispatch' AND value = 'on') THEN
        CALL ebr.set_native_dispatch(true);   -- function definitions of an extension are not dumped
    END IF;
    RAISE NOTICE 'pg_ebr: registry re-linked: % editions, % schemas, % trigger versions, % markers, % editioning views',
        (SELECT count(*) FROM ebr.edition), (SELECT count(*) FROM ebr.enabled_schema),
        (SELECT count(*) FROM ebr.trigger_version), (SELECT count(*) FROM ebr.nonexistent),
        (SELECT count(*) FROM ebr.editioning_view);
END $$;
REVOKE EXECUTE ON PROCEDURE ebr.after_restore() FROM PUBLIC;

-- ---------------------------------------------------------------------------------------------
-- Native dispatch (optional C library pg_ebr_native, D-022)
-- ---------------------------------------------------------------------------------------------

-- Every change to the tables the dispatch decision depends on touches ebr.registry_gen. The
-- resulting relcache invalidation reaches every backend, and the C cache reloads.
CREATE TABLE ebr.registry_gen (unused integer);

CREATE FUNCTION ebr._registry_changed() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE v_prev text := current_setting('ebr.internal', true);
BEGIN
    PERFORM set_config('ebr.internal', 'on', true);
    ALTER TABLE ebr.registry_gen SET (fillfactor = 100);
    PERFORM set_config('ebr.internal', coalesce(v_prev, 'off'), true);
    RETURN NULL;
END $$;

CREATE TRIGGER registry_changed AFTER INSERT OR UPDATE OR DELETE OR TRUNCATE ON ebr.edition
    FOR EACH STATEMENT EXECUTE FUNCTION ebr._registry_changed();
CREATE TRIGGER registry_changed AFTER INSERT OR UPDATE OR DELETE OR TRUNCATE ON ebr.layer
    FOR EACH STATEMENT EXECUTE FUNCTION ebr._registry_changed();
CREATE TRIGGER registry_changed AFTER INSERT OR UPDATE OR DELETE OR TRUNCATE ON ebr.enabled_schema
    FOR EACH STATEMENT EXECUTE FUNCTION ebr._registry_changed();
CREATE TRIGGER registry_changed AFTER INSERT OR UPDATE OR DELETE OR TRUNCATE ON ebr.setting
    FOR EACH STATEMENT EXECUTE FUNCTION ebr._registry_changed();
CREATE TRIGGER registry_changed AFTER INSERT OR UPDATE OR DELETE OR TRUNCATE ON ebr.trigger_version
    FOR EACH STATEMENT EXECUTE FUNCTION ebr._registry_changed();

-- Is ebr.trigger_fires the C implementation?
CREATE FUNCTION ebr.native_dispatch() RETURNS boolean
LANGUAGE sql STABLE AS $$
    SELECT l.lanname = 'c' FROM pg_proc p JOIN pg_language l ON l.oid = p.prolang
    WHERE p.oid = 'ebr.trigger_fires(integer)'::regprocedure
$$;

-- Switch ebr.trigger_fires between the PL/pgSQL reference and the C library. The function keeps
-- its OID, so existing trigger versions use the new implementation at once.
CREATE PROCEDURE ebr.set_native_dispatch(p_on boolean)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE v_prev text := current_setting('ebr.internal', true);
BEGIN
    PERFORM set_config('ebr.internal', 'on', true);
    IF p_on THEN
        BEGIN
            CREATE OR REPLACE FUNCTION ebr.trigger_fires(p_version integer) RETURNS boolean
            LANGUAGE c STABLE STRICT AS '$libdir/pg_ebr_native', 'ebr_trigger_fires';
            -- apply mode held in C (limitation L-19): see ebr.apply_crossedition_trigger
            IF to_regprocedure('ebr._native_apply(integer, integer, text)') IS NULL THEN
                CREATE FUNCTION ebr._native_apply(p_version integer, p_batch integer, p_after text) RETURNS text[]
                LANGUAGE c VOLATILE AS '$libdir/pg_ebr_native', 'ebr_native_apply';
                ALTER EXTENSION pg_ebr ADD FUNCTION ebr._native_apply(integer, integer, text);
            END IF;
        EXCEPTION WHEN undefined_file THEN
            PERFORM ebr._raise('58P01', 'the C library pg_ebr_native is not installed', NULL,
                'Build and install native/ (make && make install), or keep the PL/pgSQL dispatch.');
        END;
        INSERT INTO ebr.setting VALUES ('native_dispatch', 'on') ON CONFLICT (name) DO UPDATE SET value = 'on';
    ELSE
        EXECUTE replace(pg_get_functiondef('ebr._trigger_fires_sql(integer)'::regprocedure),
                        'ebr._trigger_fires_sql(', 'ebr.trigger_fires(');
        IF to_regprocedure('ebr._native_apply(integer, integer, text)') IS NOT NULL THEN
            ALTER EXTENSION pg_ebr DROP FUNCTION ebr._native_apply(integer, integer, text);
            DROP FUNCTION ebr._native_apply(integer, integer, text);
        END IF;
        DELETE FROM ebr.setting WHERE name = 'native_dispatch';
    END IF;
    PERFORM set_config('ebr.internal', coalesce(v_prev, 'off'), true);
END $$;
REVOKE EXECUTE ON PROCEDURE ebr.set_native_dispatch(boolean) FROM PUBLIC;
