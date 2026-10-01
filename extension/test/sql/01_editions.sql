-- ED-01, ED-02, ED-03: the edition tree.
\i test/reset.sql
-- ED-01 root exists from installation
SELECT ebr_test.eq((SELECT array_agg(edition_name) FROM ebr.edition), ARRAY['ora$base'], 'root edition ora$base installed');
SELECT ebr_test.eq((SELECT parent_name FROM ebr.edition WHERE edition_name = 'ora$base'), NULL::text, 'root has no parent');
-- ED-02 child of the leaf by default, explicit parent, case folding
CALL ebr.create_edition('V2');
SELECT ebr_test.eq((SELECT parent_name FROM ebr.edition WHERE edition_name = 'v2'), 'ora$base', 'v2 is child of ora$base (default: the leaf)');
CALL ebr.create_edition('v3', 'V2');
SELECT ebr_test.eq((SELECT parent_name FROM ebr.edition WHERE edition_name = 'v3'), 'v2', 'explicit parent, case-insensitive');
-- ED-03 single child, duplicates, bad names, unknown parent
SELECT ebr_test.err($$CALL ebr.create_edition('v2b', 'v2')$$, '55000', 'second child of v2 rejected');
SELECT ebr_test.err($$CALL ebr.create_edition('v3')$$, '42710', 'duplicate edition name rejected');
SELECT ebr_test.err($$CALL ebr.create_edition('V3')$$, '42710', 'duplicate is case-insensitive');
SELECT ebr_test.err($$CALL ebr.create_edition('bad name')$$, '42602', 'invalid edition name rejected');
SELECT ebr_test.err($$CALL ebr.create_edition('1abc')$$, '42602', 'name must start with a letter or underscore');
SELECT ebr_test.err($$CALL ebr.create_edition(repeat('x', 60))$$, '42602', 'name too long for layer schemas');
SELECT ebr_test.err($$CALL ebr.create_edition('v9', 'nope')$$, '42704', 'unknown parent rejected');
SELECT ebr_test.err($$CALL ebr.create_edition(NULL)$$, '22004', 'null name rejected');
SELECT ebr_test.err($$CALL ebr.create_edition('ora$v9')$$, '42602', 'ora$ names are reserved (R-02)', 'reserved');
SELECT edition_name, parent_name, usable FROM ebr.edition ORDER BY edition_id;
