-- DBA_OBJECTS_AE and DBA_OBJECTS for editioned and shared objects (DICT-02, DICT-03).
-- Defined after all the registries they read.

CREATE VIEW ebr.objects_ae AS
WITH o AS (
    -- Editioned routines, views and types in every layer.
    SELECT l.schema_name, l.edition_name, 'pg_proc'::regclass::oid AS classid, p.oid AS objid, p.proname AS object_name,
           CASE p.prokind WHEN 'p' THEN 'PROCEDURE' WHEN 'a' THEN 'AGGREGATE' ELSE 'FUNCTION' END AS object_type,
           ebr._argtypes(p.oid) AS argtypes,
           CASE p.prokind WHEN 'p' THEN 'procedure' ELSE 'function' END AS type_class
    FROM ebr.layer l JOIN pg_namespace n ON n.nspname = l.layer_schema JOIN pg_proc p ON p.pronamespace = n.oid
    UNION ALL
    SELECT l.schema_name, l.edition_name, 'pg_class'::regclass, c.oid, c.relname, 'VIEW', '', 'view'
    FROM ebr.layer l JOIN pg_namespace n ON n.nspname = l.layer_schema JOIN pg_class c ON c.relnamespace = n.oid
    WHERE c.relkind = 'v'
    UNION ALL
    SELECT l.schema_name, l.edition_name, 'pg_type'::regclass, t.oid, t.typname, 'TYPE', '', 'type'
    FROM ebr.layer l JOIN pg_namespace n ON n.nspname = l.layer_schema JOIN pg_type t ON t.typnamespace = n.oid
    WHERE (t.typtype IN ('e', 'd', 'r') OR (t.typtype = 'c' AND (SELECT relkind FROM pg_class WHERE oid = t.typrelid) = 'c')
           OR (t.typtype = 'p' AND NOT t.typisdefined))

    -- Shared objects have no edition.  _is_editioned excludes the root and
    -- layer versions already returned above, while retaining objects whose
    -- type was not enabled for editions.
    UNION ALL
    SELECT coalesce((SELECT l.schema_name FROM ebr.layer l WHERE l.layer_schema = n.nspname), n.nspname),
           NULL::text, 'pg_proc'::regclass::oid, p.oid, p.proname,
           CASE p.prokind WHEN 'p' THEN 'PROCEDURE' WHEN 'a' THEN 'AGGREGATE' ELSE 'FUNCTION' END,
           ebr._argtypes(p.oid),
           CASE p.prokind WHEN 'p' THEN 'procedure' ELSE 'function' END
    FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname NOT IN ('pg_catalog', 'information_schema', 'ebr', 'pg_toast')
      AND n.nspname NOT LIKE 'pg\_temp%'
      AND NOT ebr._is_editioned('pg_proc'::regclass, p.oid)
    UNION ALL
    SELECT coalesce((SELECT l.schema_name FROM ebr.layer l WHERE l.layer_schema = n.nspname), n.nspname),
           NULL::text, 'pg_class'::regclass::oid, c.oid, c.relname,
           CASE c.relkind WHEN 'v' THEN 'VIEW' WHEN 'm' THEN 'MATERIALIZED VIEW' WHEN 'S' THEN 'SEQUENCE'
                WHEN 'i' THEN 'INDEX' WHEN 'I' THEN 'INDEX' WHEN 'f' THEN 'FOREIGN TABLE'
                WHEN 'p' THEN 'PARTITIONED TABLE' ELSE 'TABLE' END,
           '', 'relation'
    FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE c.relkind IN ('r', 'p', 'm', 'f', 'i', 'I', 'v', 'S')
      AND n.nspname NOT IN ('pg_catalog', 'information_schema', 'ebr', 'pg_toast')
      AND n.nspname NOT LIKE 'pg\_temp%'
      AND NOT ebr._is_editioned('pg_class'::regclass, c.oid)
    UNION ALL
    SELECT coalesce((SELECT l.schema_name FROM ebr.layer l WHERE l.layer_schema = n.nspname), n.nspname),
           NULL::text, 'pg_type'::regclass::oid, t.oid, t.typname, 'TYPE', '', 'type'
    FROM pg_type t JOIN pg_namespace n ON n.oid = t.typnamespace
    WHERE (t.typtype IN ('e', 'd', 'r') OR (t.typtype = 'c' AND (SELECT relkind FROM pg_class WHERE oid = t.typrelid) = 'c')
           OR (t.typtype = 'p' AND NOT t.typisdefined))
      AND n.nspname NOT IN ('pg_catalog', 'information_schema', 'ebr', 'pg_toast')
      AND n.nspname NOT LIKE 'pg\_temp%'
      AND NOT ebr._is_editioned('pg_type'::regclass, t.oid)
)
SELECT o.schema_name AS owner,
       o.object_name,
       CASE WHEN m.status = 'dropped' THEN 'NON-EXISTENT' ELSE o.object_type END AS object_type,
       o.argtypes AS arguments,
       o.edition_name,
       o.classid,
       o.objid,
       CASE WHEN m.status = 'invalid' THEN 'INVALID' ELSE 'VALID' END AS status
FROM o
LEFT JOIN ebr.enabled_schema s
  ON o.edition_name IS NOT NULL AND s.schema_name = o.schema_name AND o.type_class = ANY (s.editionable_types)
LEFT JOIN ebr.noneditionable ne
  ON ne.schema_name = o.schema_name AND ne.object_name = o.object_name AND ne.argtypes = o.argtypes
 AND ne.object_class = CASE o.classid WHEN 'pg_proc'::regclass THEN 'proc' WHEN 'pg_class'::regclass THEN 'rel' ELSE 'type' END
LEFT JOIN ebr.nonexistent m
  ON m.objid = o.objid AND ebr._class_oid(m.object_class) = o.classid AND m.edition_name = o.edition_name
WHERE (o.edition_name IS NULL OR s.schema_name IS NOT NULL)
  AND ne.object_name IS NULL
UNION ALL
SELECT tv.schema_name, tv.trigger_name,
       CASE WHEN tv.nonexistent THEN 'NON-EXISTENT' ELSE 'TRIGGER' END,
       tv.table_name::text COLLATE "default", tv.edition_name, 'pg_trigger'::regclass::oid, tv.trigger_oid, 'VALID'
FROM ebr.trigger_version tv;

-- The editioned objects visible in the current edition, with the edition each is actual in,
-- plus shared objects not hidden by a visible editioned object of the same identity.
CREATE VIEW ebr.objects AS
WITH nearest AS (
    SELECT DISTINCT ON (a.owner, a.object_name, a.arguments, (a.classid))
           a.owner, a.object_name, a.object_type, a.arguments, a.edition_name, a.classid, a.objid, a.status
    FROM ebr.objects_ae a
    JOIN unnest(ebr._chain(ebr.current_edition())) WITH ORDINALITY c(ed, i) ON c.ed = a.edition_name
    ORDER BY a.owner, a.object_name, a.arguments, a.classid, c.i
)
SELECT owner, object_name, object_type, arguments, edition_name, classid, objid, status
FROM nearest
WHERE object_type <> 'NON-EXISTENT'
UNION ALL
SELECT a.owner, a.object_name, a.object_type, a.arguments, a.edition_name, a.classid, a.objid, a.status
FROM ebr.objects_ae a
WHERE a.edition_name IS NULL AND a.object_type <> 'NON-EXISTENT'
  AND NOT EXISTS (SELECT 1 FROM nearest n
                  WHERE n.owner = a.owner AND n.object_name = a.object_name
                    AND n.arguments = a.arguments AND n.classid = a.classid);

GRANT SELECT ON ebr.objects_ae, ebr.objects TO PUBLIC;

-- NONEDITIONABLE objects (USER_OBJECTS.EDITIONABLE = 'N').
CREATE VIEW ebr.noneditionable_objects AS
SELECT schema_name AS owner, object_name, object_kind AS object_type, argtypes AS arguments, table_name
FROM ebr.noneditionable;

GRANT SELECT ON ebr.noneditionable_objects TO PUBLIC;

-- DBA_EDITIONING_VIEWS: the editioning views visible in the current edition.
CREATE VIEW ebr.editioning_views AS
SELECT a.owner, a.view_name, a.table_name, a.edition_name, a.read_only
FROM ebr.editioning_views_ae a
JOIN ebr.objects o ON o.owner = a.owner AND o.object_name = a.view_name AND o.object_type = 'VIEW' AND o.edition_name = a.edition_name;

GRANT SELECT ON ebr.editioning_views TO PUBLIC;
