-- Editions: create, drop / retire, enable schemas, session and default edition, USE privilege.
-- Implemented in C (ebr_editions.c). Administrative procedures are SECURITY DEFINER with a fixed
-- search_path; EXECUTE on them is revoked from PUBLIC so granting EXECUTE plays the role of
-- Oracle's CREATE / DROP ANY EDITION.

-- Authorization predicate shared by session and registry checks.
CREATE FUNCTION ebr._can_use_edition(p_edition text) RETURNS boolean
LANGUAGE c STABLE AS 'MODULE_PATHNAME', 'ebr_can_use_edition_sql';

-- Current edition: derived from search_path every time (D-003), but only for an edition
-- that the caller is authorized to use.
CREATE FUNCTION ebr.current_edition() RETURNS text
LANGUAGE c STABLE AS 'MODULE_PATHNAME', 'ebr_current_edition_sql';

-- Edition chosen for the session (by set_edition); falls back to the current edition.
CREATE FUNCTION ebr.session_edition() RETURNS text
LANGUAGE c STABLE AS 'MODULE_PATHNAME', 'ebr_session_edition_sql';

CREATE FUNCTION ebr.default_edition() RETURNS text
LANGUAGE c STABLE AS 'MODULE_PATHNAME', 'ebr_default_edition_sql';

-- The search_path a connection should use for an edition (for connection strings and pools).
CREATE FUNCTION ebr.search_path_for(p_edition text, home name DEFAULT NULL) RETURNS text
LANGUAGE c STABLE AS 'MODULE_PATHNAME', 'ebr_search_path_for_sql';

-- Grant USAGE on each non-root layer to exactly the roles that hold USE on its edition or on
-- a descendant (using an edition needs its ancestors' layers too). Layer USAGE is owned by pg_ebr.
CREATE FUNCTION ebr._apply_use_grants() RETURNS void
LANGUAGE c VOLATILE AS 'MODULE_PATHNAME', 'ebr_apply_use_grants_sql';

-- Create the layer schema of (schema, edition): owned by the schema's owner, CREATE privileges
-- copied from the schema, USAGE managed by _apply_use_grants.
CREATE FUNCTION ebr._create_layer(p_schema name, p_edition text) RETURNS name
LANGUAGE c VOLATILE AS 'MODULE_PATHNAME', 'ebr_create_layer_sql';

-- Re-apply stored default editions (database and roles) after the chain or the schema set changed.
CREATE FUNCTION ebr._refresh_defaults() RETURNS void
LANGUAGE c VOLATILE AS 'MODULE_PATHNAME', 'ebr_refresh_defaults_sql';

-- CREATE EDITION name [AS CHILD OF parent]
CREATE PROCEDURE ebr.create_edition(p_name text, p_parent text DEFAULT NULL)
LANGUAGE c SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS 'MODULE_PATHNAME', 'ebr_create_edition';

-- ALTER USER schema ENABLE EDITIONS [FOR types] [FORCE]
CREATE PROCEDURE ebr.enable_editions(p_schema name, types text[] DEFAULT NULL, force boolean DEFAULT false)
LANGUAGE c SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS 'MODULE_PATHNAME', 'ebr_enable_editions';

-- ALTER SESSION SET EDITION = name
CREATE PROCEDURE ebr.set_edition(p_edition text, home name DEFAULT NULL)
LANGUAGE c AS 'MODULE_PATHNAME', 'ebr_set_edition';

-- ALTER DATABASE DEFAULT EDITION = name; with role: the edition for that role's new sessions.
CREATE PROCEDURE ebr.set_default_edition(p_edition text, role name DEFAULT NULL)
LANGUAGE c SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS 'MODULE_PATHNAME', 'ebr_set_default_edition';

-- GRANT / REVOKE USE ON EDITION
CREATE PROCEDURE ebr.grant_use(p_edition text, p_grantee name)
LANGUAGE c SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS 'MODULE_PATHNAME', 'ebr_grant_use';

CREATE PROCEDURE ebr.revoke_use(p_edition text, p_grantee name)
LANGUAGE c SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS 'MODULE_PATHNAME', 'ebr_revoke_use';

-- R-31: own objects count, non-existent markers do not.
CREATE FUNCTION ebr._edition_has_objects(p_edition text) RETURNS boolean
LANGUAGE c STABLE AS 'MODULE_PATHNAME', 'ebr_edition_has_objects_sql';

-- DROP EDITION name [CASCADE]. On the effective root this retires the edition (ED-10).
-- The public procedure is the authorization boundary.  It runs as the extension owner, uses the
-- caller's search_path only for the in-use check, then switches to a fixed safe path and restores
-- it.  It calls C directly so EXECUTE on the hidden helper is not required.
CREATE PROCEDURE ebr.drop_edition(p_edition text, cascade boolean DEFAULT false)
LANGUAGE c SECURITY DEFINER AS 'MODULE_PATHNAME', 'ebr_drop_edition';

CREATE PROCEDURE ebr._drop_edition(p_edition text, p_cascade boolean)
LANGUAGE c SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS 'MODULE_PATHNAME', 'ebr_drop_edition_impl';

-- Drop only retired leaf editions.  Descendants and effective roots are kept
-- so cleanup cannot change the objects visible to another edition.
CREATE PROCEDURE ebr.clean_unusable_editions()
LANGUAGE c SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS 'MODULE_PATHNAME', 'ebr_clean_unusable_editions';

REVOKE EXECUTE ON PROCEDURE ebr.create_edition(text, text), ebr.drop_edition(text, boolean),
    ebr._drop_edition(text, boolean), ebr.clean_unusable_editions(), ebr.enable_editions(name, text[], boolean), ebr.set_default_edition(text, name),
    ebr.grant_use(text, name), ebr.revoke_use(text, name) FROM PUBLIC;

-- Oracle's CREATE ANY EDITION / DROP ANY EDITION / ALTER DATABASE: EXECUTE on every
-- administrative procedure.
CREATE PROCEDURE ebr.grant_admin(p_role name)
LANGUAGE c AS 'MODULE_PATHNAME', 'ebr_grant_admin';
REVOKE EXECUTE ON PROCEDURE ebr.grant_admin(name) FROM PUBLIC;
