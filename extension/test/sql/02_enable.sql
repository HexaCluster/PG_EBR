-- ED-04: enabling a schema for editions creates one layer per non-root edition.
\i test/reset.sql
CREATE SCHEMA hr;
CREATE TABLE hr.t(id int);
CREATE FUNCTION hr.f() RETURNS text LANGUAGE sql AS $$ SELECT 'base' $$;
CALL ebr.create_edition('v2');
CALL ebr.enable_editions('HR');
SELECT ebr_test.eq((SELECT editionable_types FROM ebr.enabled_schema WHERE schema_name = 'hr'), '{view,function,procedure,type,trigger}'::text[], 'all editionable types by default');
SELECT ebr_test.eq((SELECT count(*) FROM pg_namespace WHERE nspname = 'hr$v2')::int, 1, 'layer hr$v2 created for existing edition');
SELECT ebr_test.eq((SELECT layer_schema FROM ebr.layer WHERE edition_name = 'ora$base' AND schema_name = 'hr')::text, 'hr', 'root layer is the schema itself');
SELECT ebr_test.eq((SELECT nspowner FROM pg_namespace WHERE nspname = 'hr$v2'), (SELECT nspowner FROM pg_namespace WHERE nspname = 'hr'), 'layer owned by schema owner');
CALL ebr.create_edition('v3');
SELECT ebr_test.eq((SELECT count(*) FROM pg_namespace WHERE nspname = 'hr$v3')::int, 1, 'new edition creates layers for enabled schemas');
SELECT ebr_test.err($$CALL ebr.enable_editions('hr')$$, '42710', 'already enabled');
SELECT ebr_test.err($$CALL ebr.enable_editions('nope')$$, '3F000', 'unknown schema');
SELECT ebr_test.err($$CALL ebr.enable_editions('pg_catalog')$$, '42501', 'system schema refused');
SELECT ebr_test.err($$CALL ebr.enable_editions('ebr')$$, '42501', 'extension schema refused');
SELECT ebr_test.err($$CALL ebr.enable_editions('hr$v2')$$, '42501', 'layer schema refused');
CREATE SCHEMA sales;
CALL ebr.enable_editions('sales');
SELECT ebr_test.err($$CALL ebr.enable_editions('other_x', types => ARRAY['table'])$$, '22023', 'tables are never editionable');
SELECT schema_name, position FROM ebr.enabled_schema ORDER BY position;
SELECT edition_name, schema_name, layer_schema FROM ebr.layer ORDER BY schema_name, layer_schema;
