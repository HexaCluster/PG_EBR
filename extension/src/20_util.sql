-- Internal helpers, implemented in C (ebr_editions.c, ebr_common.c). Names starting with an
-- underscore are not part of the interface.

-- The edition and its ancestors, nearest first.
CREATE FUNCTION ebr._chain(p_edition text) RETURNS text[]
LANGUAGE c STABLE AS 'MODULE_PATHNAME', 'ebr_chain_sql';

-- The edition and its descendants, nearest first.
CREATE FUNCTION ebr._descendants(p_edition text) RETURNS text[]
LANGUAGE c STABLE AS 'MODULE_PATHNAME', 'ebr_descendants_sql';

-- Logical schema and edition of a layer schema (NULL when the schema is not managed).
CREATE FUNCTION ebr._layer_info(p_schema name, OUT schema_name name, OUT edition_name text)
LANGUAGE c STABLE AS 'MODULE_PATHNAME', 'ebr_layer_info_sql';

-- Split a search_path value into its raw entries (quotes kept).
CREATE FUNCTION ebr._path_entries(p_path text) RETURNS text[]
LANGUAGE c IMMUTABLE AS 'MODULE_PATHNAME', 'ebr_path_entries_sql';

