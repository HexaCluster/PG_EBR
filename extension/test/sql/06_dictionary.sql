-- DICT-01, DICT-04: dictionary views for editions.
\i test/reset.sql
CREATE SCHEMA hr;
CALL ebr.enable_editions('hr');
CALL ebr.create_edition('v2');
CALL ebr.set_default_edition('v2');
SELECT edition_name, parent_edition_name, usable, is_default, edition_id, created_at IS NOT NULL AS has_created_at, retired_at FROM ebr.editions ORDER BY edition_name;
CALL ebr.set_default_edition('ora$base');
SET search_path = public;
SELECT ebr_test.eq(ebr.sys_context('USERENV', 'CURRENT_SCHEMA'), 'public', 'current schema outside editions');
CALL ebr.set_edition('v2');
SELECT ebr_test.eq(current_schema()::text, 'hr$v2', 'physical current schema is the layer');
SELECT ebr_test.eq(ebr.sys_context('USERENV', 'CURRENT_SCHEMA'), 'hr', 'CURRENT_SCHEMA reports the logical schema');
SELECT ebr_test.err($$SELECT ebr.sys_context('USERENV', 'NOPE')$$, '22023', 'unknown parameter');
SELECT ebr_test.eq(ebr.sys_context('OTHER', 'X'), NULL::text, 'other namespaces return null');
