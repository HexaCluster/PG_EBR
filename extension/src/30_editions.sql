-- Editions: create, drop / retire, enable schemas, session and default edition, USE privilege.
-- Administrative procedures are SECURITY DEFINER with a fixed search_path; EXECUTE on them is
-- revoked from PUBLIC so granting EXECUTE plays the role of Oracle's CREATE / DROP ANY EDITION.

-- Current edition: derived from search_path every time (D-003).
CREATE FUNCTION ebr.current_edition() RETURNS text
LANGUAGE sql STABLE AS $$
    SELECT coalesce(
        (SELECT l.edition_name
         FROM unnest(current_schemas(false)) WITH ORDINALITY p(n, i)
         JOIN ebr.layer l ON l.layer_schema = p.n
         ORDER BY p.i LIMIT 1),
        ebr.default_edition())
$$;

-- Edition chosen for the session (by set_edition); falls back to the current edition.
CREATE FUNCTION ebr.session_edition() RETURNS text
LANGUAGE sql STABLE AS $$
    SELECT coalesce(nullif(current_setting('ebr.session_edition', true), ''), ebr.current_edition())
$$;

CREATE FUNCTION ebr.default_edition() RETURNS text
LANGUAGE sql STABLE AS $$
    SELECT coalesce((SELECT value FROM ebr.setting WHERE name = 'default_edition'), 'ora$base')
$$;

-- The search_path a connection should use for an edition (for connection strings and pools).
CREATE FUNCTION ebr.search_path_for(p_edition text, home name DEFAULT NULL) RETURNS text
LANGUAGE sql STABLE AS $$
    SELECT ebr._build_path(ebr._edition(p_edition), home,
                           ebr._path_tail())
$$;

-- Grant USAGE on each non-root layer to exactly the roles that hold USE on its edition or on
-- a descendant (using an edition needs its ancestors' layers too). Layer USAGE is owned by pg_ebr.
CREATE FUNCTION ebr._apply_use_grants() RETURNS void
LANGUAGE plpgsql AS $$
DECLARE
    r record;
    g name;
    want name[];
    have name[];
BEGIN
    FOR r IN SELECT l.edition_name, l.layer_schema, n.nspowner::regrole::name AS owner, n.nspacl
             FROM ebr.layer l JOIN pg_namespace n ON n.nspname = l.layer_schema
             WHERE l.layer_schema <> l.schema_name LOOP
        -- USE grants on this edition or a descendant; PUBLIC on the default edition's chain and
        -- each role on its role default's chain (R-04: the default edition needs no grant).
        SELECT coalesce(array_agg(DISTINCT g2), '{}') INTO want FROM (
            SELECT u.grantee AS g2 FROM ebr.use_grant u
            WHERE u.edition_name = ANY (ebr._descendants(r.edition_name))
              AND (u.grantee = 'public' OR EXISTS (SELECT 1 FROM pg_roles WHERE rolname = u.grantee))
            UNION ALL
            SELECT 'public' WHERE r.edition_name = ANY (ebr._chain(ebr.default_edition()))
            UNION ALL
            SELECT d.role_name FROM ebr.role_default d
            WHERE r.edition_name = ANY (ebr._chain(d.edition_name))
              AND EXISTS (SELECT 1 FROM pg_roles WHERE rolname = d.role_name)) x;
        SELECT coalesce(array_agg(DISTINCT CASE WHEN a.grantee = 0 THEN 'public' ELSE a.grantee::regrole::name END), '{}') INTO have
        FROM aclexplode(r.nspacl) a
        WHERE a.privilege_type = 'USAGE' AND (a.grantee = 0 OR a.grantee::regrole::name <> r.owner);
        FOREACH g IN ARRAY want LOOP
            IF NOT g = ANY (have) THEN
                EXECUTE format('GRANT USAGE ON SCHEMA %I TO %s', r.layer_schema, CASE WHEN g = 'public' THEN 'PUBLIC' ELSE quote_ident(g) END);
            END IF;
        END LOOP;
        FOREACH g IN ARRAY have LOOP
            IF NOT g = ANY (want) THEN
                EXECUTE format('REVOKE USAGE ON SCHEMA %I FROM %s', r.layer_schema, CASE WHEN g = 'public' THEN 'PUBLIC' ELSE quote_ident(g) END);
            END IF;
        END LOOP;
    END LOOP;
END $$;

-- Create the layer schema of (schema, edition): owned by the schema's owner, CREATE privileges
-- copied from the schema, USAGE managed by _apply_use_grants.
CREATE FUNCTION ebr._create_layer(p_schema name, p_edition text) RETURNS name
LANGUAGE plpgsql AS $$
DECLARE
    v_layer name := (p_schema || '$' || p_edition)::name;
    v_owner name;
    a record;
BEGIN
    IF octet_length(p_schema || '$' || p_edition) > 63 THEN
        PERFORM ebr._raise('42602', format('layer schema name "%s$%s" would exceed 63 bytes', p_schema, p_edition));
    END IF;
    IF EXISTS (SELECT 1 FROM pg_namespace WHERE nspname = v_layer) THEN
        PERFORM ebr._raise('42P06', format('schema "%s" already exists and is not a pg_ebr layer', v_layer));
    END IF;
    SELECT nspowner::regrole::name INTO v_owner FROM pg_namespace WHERE nspname = p_schema;
    PERFORM ebr._internal(true);
    EXECUTE format('CREATE SCHEMA %I AUTHORIZATION %I', v_layer, v_owner);
    FOR a IN SELECT DISTINCT x.grantee FROM pg_namespace n, aclexplode(n.nspacl) x
             WHERE n.nspname = p_schema AND x.privilege_type = 'CREATE' AND x.grantee <> n.nspowner LOOP
        EXECUTE format('GRANT CREATE ON SCHEMA %I TO %s', v_layer,
                       CASE WHEN a.grantee = 0 THEN 'PUBLIC' ELSE quote_ident(a.grantee::regrole::text) END);
    END LOOP;
    EXECUTE format('COMMENT ON SCHEMA %I IS %L', v_layer,
                   format('pg_ebr layer of schema %s for edition %s', p_schema, p_edition));
    PERFORM ebr._internal(false);
    INSERT INTO ebr.layer VALUES (p_edition, p_schema, v_layer);
    RETURN v_layer;
END $$;

-- Re-apply stored default editions (database and roles) after the chain or the schema set changed.
CREATE FUNCTION ebr._refresh_defaults() RETURNS void
LANGUAGE plpgsql AS $$
DECLARE
    v_tail text := ebr._path_tail();
    r record;
BEGIN
    IF EXISTS (SELECT 1 FROM ebr.enabled_schema) THEN
        EXECUTE format('ALTER DATABASE %I SET search_path TO %s', current_database(),
                       ebr._build_path(ebr.default_edition(), NULL, v_tail));
    END IF;
    FOR r IN SELECT role_name, edition_name FROM ebr.role_default LOOP
        IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = r.role_name) THEN
            EXECUTE format('ALTER ROLE %I IN DATABASE %I SET search_path TO %s', r.role_name,
                           current_database(), ebr._build_path(r.edition_name, NULL, v_tail));
        END IF;
    END LOOP;
END $$;

-- CREATE EDITION name [AS CHILD OF parent]
CREATE PROCEDURE ebr.create_edition(p_name text, p_parent text DEFAULT NULL)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_name text := ebr._norm_edition(p_name);
    v_parent text;
    s record;
BEGIN
    IF EXISTS (SELECT 1 FROM ebr.edition WHERE edition_name = v_name) THEN
        PERFORM ebr._raise('42710', format('edition "%s" already exists', v_name), 'ORA-00955');
    END IF;
    v_parent := CASE WHEN p_parent IS NULL THEN ebr._leaf() ELSE ebr._edition(p_parent) END;
    IF NOT (SELECT usable FROM ebr.edition WHERE edition_name = v_parent) THEN
        PERFORM ebr._raise('55000', format('edition "%s" is unusable (retired) and cannot have a new child', v_parent), 'ORA-38803');
    END IF;
    IF EXISTS (SELECT 1 FROM ebr.edition WHERE parent_name = v_parent) THEN
        PERFORM ebr._raise('55000', format('edition "%s" already has a child', v_parent), 'ORA-38807',
            'An edition can have only one child.');
    END IF;
    INSERT INTO ebr.edition (edition_name, parent_name) VALUES (v_name, v_parent);
    FOR s IN SELECT schema_name FROM ebr.enabled_schema ORDER BY position LOOP
        PERFORM ebr._create_layer(s.schema_name, v_name);
    END LOOP;
    PERFORM ebr._apply_use_grants();
END $$;

-- ALTER USER schema ENABLE EDITIONS [FOR types] [FORCE]
CREATE PROCEDURE ebr.enable_editions(p_schema name, types text[] DEFAULT NULL, force boolean DEFAULT false)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    e record;
    -- ARRAY(SELECT ... FROM unnest(NULL)) is '{}', not NULL, so the default is chosen explicitly.
    v_types text[] := CASE WHEN types IS NULL THEN '{view,function,procedure,type,trigger}'::text[]
                           ELSE ARRAY(SELECT lower(x) FROM unnest(types) x) END;
    v_bad text;
BEGIN
    IF NOT v_types <@ '{view,function,procedure,type,trigger}'::text[] THEN
        PERFORM ebr._raise('22023', format('editionable types must be among view, function, procedure, type, trigger; got %s', types));
    END IF;
    IF p_schema IS NULL THEN
        PERFORM ebr._raise('22004', 'schema name must not be null');
    END IF;
    p_schema := lower(p_schema);
    IF NOT EXISTS (SELECT 1 FROM pg_namespace WHERE nspname = p_schema) THEN
        PERFORM ebr._raise('3F000', format('schema "%s" does not exist', p_schema), 'ORA-01918');
    END IF;
    IF p_schema IN ('pg_catalog', 'information_schema', 'pg_toast', 'ebr') OR p_schema LIKE 'pg\_temp%'
       OR p_schema LIKE 'pg\_toast%' OR p_schema IN (SELECT layer_schema FROM ebr.layer WHERE layer_schema <> schema_name)
       OR p_schema LIKE '%$%' THEN
        PERFORM ebr._raise('42501', format('schema "%s" cannot be enabled for editions', p_schema), NULL);
    END IF;
    IF EXISTS (SELECT 1 FROM ebr.enabled_schema WHERE schema_name = p_schema) THEN
        PERFORM ebr._raise('42710', format('schema "%s" is already enabled for editions', p_schema));
    END IF;
    INSERT INTO ebr.enabled_schema (schema_name, editionable_types) VALUES (p_schema, v_types);
    FOR e IN SELECT edition_name, parent_name FROM ebr.edition ORDER BY edition_id LOOP
        IF e.parent_name IS NULL THEN
            INSERT INTO ebr.layer VALUES (e.edition_name, p_schema, p_schema);
        ELSE
            PERFORM ebr._create_layer(p_schema, e.edition_name);
        END IF;
    END LOOP;
    -- Oracle ORA-38819 analogue: existing non-editioned objects must not depend on objects that
    -- are now editioned, unless forced.
    v_bad := ebr._first_violation(p_schema);
    IF v_bad IS NOT NULL AND NOT force THEN
        PERFORM ebr._raise('42P17', format('cannot enable editions for schema "%s": %s', p_schema, v_bad), 'ORA-38819',
            'Remove the dependency, exclude that object type with types => ..., or use force => true.');
    END IF;
    PERFORM ebr._apply_use_grants();
    PERFORM ebr._after_enable(p_schema);
    PERFORM ebr._refresh_defaults();
END $$;

-- Hook point for later milestones (existing triggers become ora$base trigger versions).
CREATE FUNCTION ebr._after_enable(p_schema name) RETURNS void
LANGUAGE plpgsql AS $$ BEGIN NULL; END $$;

-- ALTER SESSION SET EDITION = name
CREATE PROCEDURE ebr.set_edition(p_edition text, home name DEFAULT NULL)
LANGUAGE plpgsql AS $$
DECLARE
    v_ed text := ebr._edition(p_edition);
    v_home name := lower(home);
    l record;
BEGIN
    IF NOT (SELECT usable FROM ebr.edition WHERE edition_name = v_ed) THEN
        PERFORM ebr._raise('55000', format('edition "%s" is unusable (retired)', v_ed), 'ORA-38803');
    END IF;
    IF pg_current_xact_id_if_assigned() IS NOT NULL THEN
        PERFORM ebr._raise('25001', 'cannot change the edition after the transaction has written data', 'ORA-38814',
            'Switch editions at the start of a transaction.');
    END IF;
    -- R-04: USE on this very edition is needed, except for the database default edition and the
    -- role's own default edition. The root is not special, and USE on a child does not cover its
    -- parent (E12 step 11: ORA$BASE refused once it is not the default). Layer USAGE on ancestors
    -- is still granted by _apply_use_grants, because a child's session must see inherited objects. USE on an edition covers its ancestors (they are part of its chain).
    IF NOT (v_ed = ebr.default_edition()
            OR (SELECT rolsuper FROM pg_roles WHERE rolname = current_user)
            OR EXISTS (SELECT 1 FROM ebr.role_default d WHERE d.edition_name = v_ed AND pg_has_role(current_user, d.role_name, 'MEMBER'))
            OR EXISTS (SELECT 1 FROM ebr.use_grant u
                       WHERE u.edition_name = v_ed
                         AND (u.grantee = 'public' OR (EXISTS (SELECT 1 FROM pg_roles WHERE rolname = u.grantee)
                                                      AND pg_has_role(current_user, u.grantee, 'MEMBER'))))) THEN
        PERFORM ebr._raise('42501', format('permission denied to use edition "%s"', v_ed), 'ORA-38802',
            'GRANT USE: CALL ebr.grant_use(edition, role).');
    END IF;
    IF v_home IS NULL THEN
        SELECT i.schema_name INTO v_home
        FROM unnest(current_schemas(false)) WITH ORDINALITY p(n, o)
        CROSS JOIN LATERAL ebr._layer_info(p.n) i
        WHERE i.schema_name IS NOT NULL ORDER BY o LIMIT 1;
    ELSIF NOT EXISTS (SELECT 1 FROM ebr.enabled_schema WHERE schema_name = v_home) THEN
        PERFORM ebr._raise('3F000', format('schema "%s" is not enabled for editions', v_home));
    END IF;
    PERFORM set_config('search_path', ebr._build_path(v_ed, v_home, current_setting('search_path')), false);
    PERFORM set_config('ebr.session_edition', v_ed, false);
END $$;

-- ALTER DATABASE DEFAULT EDITION = name; with role: the edition for that role's new sessions.
CREATE PROCEDURE ebr.set_default_edition(p_edition text, role name DEFAULT NULL)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_ed text := ebr._edition(p_edition);
BEGIN
    IF NOT (SELECT usable FROM ebr.edition WHERE edition_name = v_ed) THEN
        PERFORM ebr._raise('55000', format('edition "%s" is unusable (retired)', v_ed), 'ORA-38803');
    END IF;
    IF role IS NULL THEN
        INSERT INTO ebr.setting VALUES ('default_edition', v_ed)
        ON CONFLICT (name) DO UPDATE SET value = excluded.value;
    ELSE
        IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = role) THEN
            PERFORM ebr._raise('42704', format('role "%s" does not exist', role), 'ORA-01918');
        END IF;
        INSERT INTO ebr.role_default VALUES (role, v_ed)
        ON CONFLICT (role_name) DO UPDATE SET edition_name = excluded.edition_name;
    END IF;
    PERFORM ebr._apply_use_grants();
    PERFORM ebr._refresh_defaults();
END $$;

-- GRANT / REVOKE USE ON EDITION
CREATE PROCEDURE ebr.grant_use(p_edition text, p_grantee name)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE v_ed text := ebr._edition(p_edition);
BEGIN
    IF lower(p_grantee) = 'public' THEN
        p_grantee := 'public';
    ELSIF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = p_grantee) THEN
        PERFORM ebr._raise('42704', format('role "%s" does not exist', p_grantee), 'ORA-01917');
    END IF;
    INSERT INTO ebr.use_grant VALUES (v_ed, p_grantee) ON CONFLICT DO NOTHING;
    PERFORM ebr._apply_use_grants();
END $$;

CREATE PROCEDURE ebr.revoke_use(p_edition text, p_grantee name)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE v_ed text := ebr._edition(p_edition);
BEGIN
    DELETE FROM ebr.use_grant WHERE edition_name = v_ed
      AND grantee = CASE WHEN lower(p_grantee) = 'public' THEN 'public' ELSE p_grantee END;
    PERFORM ebr._apply_use_grants();
END $$;

-- Hook point for later milestones: remove per-edition state that is not in the layer schemas
-- (trigger versions on base tables, markers).
CREATE FUNCTION ebr._before_drop_edition(p_edition text) RETURNS void
LANGUAGE plpgsql AS $$ BEGIN NULL; END $$;

-- R-31: own objects count, non-existent markers do not. PL/pgSQL so that it may refer to the
-- trigger registry, which is created in a later file.
CREATE FUNCTION ebr._edition_has_objects(p_edition text) RETURNS boolean
LANGUAGE plpgsql STABLE AS $$
BEGIN
    RETURN EXISTS (
        SELECT 1 FROM ebr.layer l JOIN pg_namespace n ON n.nspname = l.layer_schema
        JOIN pg_depend d ON d.refclassid = 'pg_namespace'::regclass AND d.refobjid = n.oid
        WHERE l.edition_name = p_edition AND l.layer_schema <> l.schema_name
          AND NOT (d.classid = 'pg_proc'::regclass AND ebr._is_marker(d.classid, d.objid))
          AND NOT (d.classid = 'pg_class'::regclass AND ebr._is_marker(d.classid, d.objid))
          AND NOT (d.classid = 'pg_type'::regclass AND ebr._is_marker(d.classid, d.objid))
          AND NOT (d.classid = 'pg_type'::regclass AND EXISTS (   -- row and array types of markers
                SELECT 1 FROM pg_type t WHERE t.oid = d.objid AND (t.typrelid <> 0 OR t.typelem <> 0))))
        OR EXISTS (SELECT 1 FROM ebr.trigger_version WHERE edition_name = p_edition AND NOT nonexistent);
END $$;

-- DROP EDITION name [CASCADE]. On the effective root this retires the edition (ED-10).
-- The public procedure runs as the caller so it can see the caller's search_path (a SET clause
-- would hide it); the work is done by the SECURITY DEFINER _drop_edition.
CREATE PROCEDURE ebr.drop_edition(p_edition text, cascade boolean DEFAULT false)
LANGUAGE plpgsql AS $$
DECLARE v_ed text := ebr._edition(p_edition);
BEGIN
    IF v_ed = ebr.current_edition() AND NOT ebr._is_effective_root(v_ed) THEN
        PERFORM ebr._raise('55006', format('edition "%s" is in use by this session', v_ed), 'ORA-38805');
    END IF;
    CALL ebr._drop_edition(v_ed, cascade);
END $$;

CREATE PROCEDURE ebr._drop_edition(p_edition text, p_cascade boolean)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_ed text := p_edition;
    v_has_child boolean := EXISTS (SELECT 1 FROM ebr.edition WHERE parent_name = v_ed);
    l record;
BEGIN
    IF ebr._is_effective_root(v_ed) THEN
        IF NOT v_has_child THEN
            PERFORM ebr._raise('55000', format('root edition "%s" can only be retired once it has a child', v_ed), 'ORA-38810');
        END IF;
        IF NOT (SELECT usable FROM ebr.edition WHERE edition_name = v_ed) THEN
            PERFORM ebr._raise('55000', format('edition "%s" is already retired', v_ed));
        END IF;
        IF v_ed = ebr.default_edition() OR EXISTS (SELECT 1 FROM ebr.role_default WHERE edition_name = v_ed) THEN
            PERFORM ebr._raise('55006', format('edition "%s" is the default edition', v_ed), 'ORA-38805',
                'Make another edition the default first: CALL ebr.set_default_edition(...).');
        END IF;
        -- Retire: objects stay in the layers and remain visible to descendants.
        UPDATE ebr.edition SET usable = false, retired_at = now() WHERE edition_name = v_ed;
        IF v_ed = 'ora$base' THEN
            -- the installed root row is not dumped by pg_dump; its retirement is kept here
            INSERT INTO ebr.setting VALUES ('root_retired_at', now()::text) ON CONFLICT (name) DO NOTHING;
        END IF;
        DELETE FROM ebr.use_grant WHERE edition_name = v_ed;
        RETURN;
    END IF;
    IF v_ed = ebr.default_edition() OR EXISTS (SELECT 1 FROM ebr.role_default WHERE edition_name = v_ed) THEN
        PERFORM ebr._raise('55006', format('edition "%s" is the default edition', v_ed), 'ORA-38805',
            'Make another edition the default first: CALL ebr.set_default_edition(...).');
    END IF;
    IF v_has_child THEN
        PERFORM ebr._raise('2BP01', format('edition "%s" has a child edition', v_ed), 'ORA-38810',
            'Drop the child edition first.');
    END IF;
    IF NOT p_cascade AND ebr._edition_has_objects(v_ed) THEN
        PERFORM ebr._raise('2BP01', format('edition "%s" has objects', v_ed), 'ORA-38811',
            'Use cascade => true to drop the edition and its objects.');
    END IF;
    PERFORM ebr._before_drop_edition(v_ed);
    PERFORM ebr._internal(true);
    FOR l IN SELECT layer_schema FROM ebr.layer WHERE edition_name = v_ed AND layer_schema <> schema_name LOOP
        EXECUTE format('DROP SCHEMA %I CASCADE', l.layer_schema);
    END LOOP;
    PERFORM ebr._internal(false);
    DELETE FROM ebr.edition WHERE edition_name = v_ed;
    PERFORM ebr._apply_use_grants();
END $$;

REVOKE EXECUTE ON PROCEDURE ebr.create_edition(text, text), ebr.drop_edition(text, boolean),
    ebr._drop_edition(text, boolean), ebr.enable_editions(name, text[], boolean), ebr.set_default_edition(text, name),
    ebr.grant_use(text, name), ebr.revoke_use(text, name) FROM PUBLIC;

-- Oracle's CREATE ANY EDITION / DROP ANY EDITION / ALTER DATABASE: EXECUTE on every
-- administrative procedure.
CREATE PROCEDURE ebr.grant_admin(p_role name)
LANGUAGE plpgsql AS $$
BEGIN
    EXECUTE format('GRANT EXECUTE ON PROCEDURE ebr.create_edition(text, text), ebr.drop_edition(text, boolean), '
                   'ebr._drop_edition(text, boolean), ebr.enable_editions(name, text[], boolean), ebr.set_default_edition(text, name), '
                   'ebr.grant_use(text, name), ebr.revoke_use(text, name) TO %I', p_role);
END $$;
REVOKE EXECUTE ON PROCEDURE ebr.grant_admin(name) FROM PUBLIC;
