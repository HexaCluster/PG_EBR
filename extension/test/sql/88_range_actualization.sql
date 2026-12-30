-- Range types are editionable and must be rendered with their range options.
-- Aggregates are in 91_aggregates.sql.
\i test/reset.sql
CREATE SCHEMA app;
CALL ebr.enable_editions('app');
CREATE FUNCTION app.range_subdiff(float8, float8) RETURNS float8
  LANGUAGE sql IMMUTABLE STRICT AS $$ SELECT $1 - $2 $$;
CREATE TYPE app.float_range AS RANGE (
  SUBTYPE = float8,
  SUBTYPE_OPCLASS = float8_ops,
  SUBTYPE_DIFF = app.range_subdiff,
  MULTIRANGE_TYPE_NAME = app.custom_float_multirange
);
CALL ebr.create_edition('v2');
CALL ebr.set_edition('v2', 'app');
CALL ebr.actualize('type', 'app.float_range');
SELECT ebr_test.eq((SELECT rngsubtype = 'float8'::regtype AND rngsubopc IS NOT NULL
  AND rngcanonical = 0 AND rngsubdiff IS NOT NULL
  FROM pg_catalog.pg_range WHERE rngtypid = '"app$v2".float_range'::regtype), true,
  'range options survive actualization');
SELECT ebr_test.eq((SELECT t.typname FROM pg_catalog.pg_type t
  WHERE t.oid = (SELECT rngmultitypid FROM pg_catalog.pg_range
                 WHERE rngtypid = '"app$v2".float_range'::regtype)),
  'custom_float_multirange', 'custom multirange name survives actualization');
SELECT ebr_test.eq(lower('[1.0,2.0)'::"app$v2".float_range), 1.0::float8,
  'actualized range type is usable');
RESET search_path;
