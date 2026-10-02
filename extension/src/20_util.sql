-- Internal helpers, implemented in C (ebr_editions.c, ebr_common.c). Names starting with an
-- underscore are not part of the interface.

-- Raise with the closest SQLSTATE and the Oracle code in DETAIL (D-013).
CREATE FUNCTION ebr._raise(p_state text, p_message text, p_oracle text DEFAULT NULL, p_hint text DEFAULT NULL)
RETURNS void LANGUAGE c VOLATILE AS 'MODULE_PATHNAME', 'ebr_raise_sql';

-- Normalize and validate an edition name (lower case, unquoted identifier rules, 30 characters).
CREATE FUNCTION ebr._norm_edition(p_name text) RETURNS text
LANGUAGE c IMMUTABLE AS 'MODULE_PATHNAME', 'ebr_norm_edition_sql';

-- Resolve an existing edition name.
CREATE FUNCTION ebr._edition(p_name text) RETURNS text
LANGUAGE c STABLE AS 'MODULE_PATHNAME', 'ebr_edition_sql';

-- The edition and its ancestors, nearest first.
CREATE FUNCTION ebr._chain(p_edition text) RETURNS text[]
LANGUAGE c STABLE AS 'MODULE_PATHNAME', 'ebr_chain_sql';

-- The edition and its descendants, nearest first.
CREATE FUNCTION ebr._descendants(p_edition text) RETURNS text[]
LANGUAGE c STABLE AS 'MODULE_PATHNAME', 'ebr_descendants_sql';

-- The current leaf (the edition without a child).
CREATE FUNCTION ebr._leaf() RETURNS text
LANGUAGE c STABLE AS 'MODULE_PATHNAME', 'ebr_leaf_sql';

-- An edition is an effective root when it has no usable ancestor (the root, or the child of a
-- retired root).
CREATE FUNCTION ebr._is_effective_root(p_edition text) RETURNS boolean
LANGUAGE c STABLE AS 'MODULE_PATHNAME', 'ebr_is_effective_root_sql';

-- Logical schema and edition of a layer schema (NULL when the schema is not managed).
CREATE FUNCTION ebr._layer_info(p_schema name, OUT schema_name name, OUT edition_name text)
LANGUAGE c STABLE AS 'MODULE_PATHNAME', 'ebr_layer_info_sql';

-- Layer schema of (schema, edition).
CREATE FUNCTION ebr._layer_of(p_schema name, p_edition text) RETURNS name
LANGUAGE c STABLE AS 'MODULE_PATHNAME', 'ebr_layer_of_sql';

-- True for any layer of an enabled schema, including the base schema itself.
CREATE FUNCTION ebr._is_managed_schema(p_schema name) RETURNS boolean
LANGUAGE c STABLE AS 'MODULE_PATHNAME', 'ebr_is_managed_schema_sql';

-- Split a search_path value into its raw entries (quotes kept).
CREATE FUNCTION ebr._path_entries(p_path text) RETURNS text[]
LANGUAGE c IMMUTABLE AS 'MODULE_PATHNAME', 'ebr_path_entries_sql';

-- The identifier an entry names (quotes removed, unquoted part folded to lower case).
CREATE FUNCTION ebr._path_ident(p_entry text) RETURNS text
LANGUAGE c IMMUTABLE AS 'MODULE_PATHNAME', 'ebr_path_ident_sql';

-- The layer schemas of an edition's chain for every enabled schema, home schema first.
CREATE FUNCTION ebr._chain_layers(p_edition text, p_home name DEFAULT NULL) RETURNS name[]
LANGUAGE c STABLE AS 'MODULE_PATHNAME', 'ebr_chain_layers_sql';

-- search_path text: the chain's layers, then the entries of p_tail that pg_ebr does not manage.
CREATE FUNCTION ebr._build_path(p_edition text, p_home name, p_tail text) RETURNS text
LANGUAGE c STABLE AS 'MODULE_PATHNAME', 'ebr_build_path_sql';

CREATE FUNCTION ebr._path_tail() RETURNS text
LANGUAGE c STABLE AS 'MODULE_PATHNAME', 'ebr_path_tail_sql';

-- Run internal DDL without the event triggers reacting to it (transaction-local marker).
CREATE FUNCTION ebr._internal(p_on boolean) RETURNS void
LANGUAGE c VOLATILE AS 'MODULE_PATHNAME', 'ebr_internal_sql';

CREATE FUNCTION ebr._in_internal() RETURNS boolean
LANGUAGE c STABLE AS 'MODULE_PATHNAME', 'ebr_in_internal_sql';
