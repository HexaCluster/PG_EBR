-- Editions: create, drop / retire, enable schemas, session and default edition, USE privilege.
-- Implemented in C (ebr_editions.c). Administrative procedures are SECURITY DEFINER with a fixed
-- search_path; EXECUTE on them is revoked from PUBLIC so granting EXECUTE plays the role of
-- Oracle's CREATE / DROP ANY EDITION.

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

-- DROP EDITION name [CASCADE]. On the effective root this retires the edition (ED-10).
-- The public procedure is the authorization boundary.  It runs as the extension owner, uses the
-- caller's search_path only for the in-use check, then switches to a fixed safe path and restores
-- it.  It calls C directly so EXECUTE on the hidden helper is not required.
CREATE PROCEDURE ebr.drop_edition(p_edition text, cascade boolean DEFAULT false)
LANGUAGE c SECURITY DEFINER AS 'MODULE_PATHNAME', 'ebr_drop_edition';

-- Drop only retired leaf editions.  Descendants and effective roots are kept
-- so cleanup cannot change the objects visible to another edition.
CREATE PROCEDURE ebr.clean_unusable_editions()
LANGUAGE c SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS 'MODULE_PATHNAME', 'ebr_clean_unusable_editions';

REVOKE EXECUTE ON PROCEDURE
    ebr.create_edition(text, text),
    ebr.drop_edition(text, boolean),
    ebr.clean_unusable_editions(),
    ebr.enable_editions(name, text[], boolean),
    ebr.set_default_edition(text, name),
    ebr.grant_use(text, name),
    ebr.revoke_use(text, name)
FROM PUBLIC;

-- Oracle's CREATE ANY EDITION / DROP ANY EDITION / ALTER DATABASE: EXECUTE on every
-- administrative procedure.
CREATE PROCEDURE ebr.grant_admin(p_role name)
LANGUAGE c AS 'MODULE_PATHNAME', 'ebr_grant_admin';
REVOKE EXECUTE ON PROCEDURE ebr.grant_admin(name) FROM PUBLIC;
