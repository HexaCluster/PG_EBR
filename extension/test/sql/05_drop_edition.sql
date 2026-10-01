-- ED-09 drop a leaf edition, ED-10 retire the root.
\i test/reset.sql
CREATE SCHEMA hr;
CALL ebr.enable_editions('hr');
CALL ebr.create_edition('v2'); CALL ebr.create_edition('v3');
SELECT ebr_test.err($$CALL ebr.drop_edition('v2')$$, '2BP01', 'edition with a child cannot be dropped');
SELECT ebr_test.err($$CALL ebr.drop_edition('nope')$$, '42704', 'unknown edition');
-- a leaf with objects needs cascade
CALL ebr.set_edition('v3');
CREATE VIEW v AS SELECT 1 AS x;
CALL ebr.set_edition('ora$base');
SELECT ebr_test.err($$CALL ebr.drop_edition('v3')$$, '2BP01', 'leaf holding objects needs cascade');
-- markers alone do not count as objects (R-31)
CALL ebr.create_edition('v4');
CALL ebr.set_edition('v4');
CALL ebr.drop_object('view', 'v');
CALL ebr.set_edition('ora$base');
CALL ebr.drop_edition('v4');
SELECT ebr_test.eq((SELECT count(*) FROM ebr.edition WHERE edition_name = 'v4')::int, 0, 'edition holding only markers dropped without cascade');
CALL ebr.drop_edition('v3', cascade => true);
SELECT ebr_test.eq((SELECT count(*) FROM pg_namespace WHERE nspname = 'hr$v3')::int, 0, 'layer dropped with the edition');
SELECT ebr_test.eq((SELECT count(*) FROM ebr.edition WHERE edition_name = 'v3')::int, 0, 'edition row removed');
-- default edition cannot be dropped
CALL ebr.set_default_edition('v2');
SELECT ebr_test.err($$CALL ebr.drop_edition('v2')$$, '55006', 'default edition cannot be dropped (ORA-38805)', 'is the default edition');
-- own session in the edition
CALL ebr.set_default_edition('ora$base');
CALL ebr.set_edition('v2');
SELECT ebr_test.err($$CALL ebr.drop_edition('v2')$$, '55006', 'edition in use by this session');
CALL ebr.set_edition('ora$base');
CALL ebr.drop_edition('v2');
SELECT ebr_test.eq((SELECT count(*) FROM ebr.edition)::int, 1, 'back to the root only');
-- root retire: needs a child, keeps the base layer, becomes unusable
SELECT ebr_test.err($$CALL ebr.drop_edition('ora$base')$$, '55000', 'root without a child cannot be retired', 'only be retired once it has a child');
CREATE FUNCTION hr.f() RETURNS text LANGUAGE sql AS $$ SELECT 'base' $$;
CALL ebr.create_edition('v2');
SELECT ebr_test.err($$CALL ebr.drop_edition('ora$base')$$, '55006', 'default root cannot be retired', 'is the default edition');
CALL ebr.set_default_edition('v2');
CALL ebr.set_edition('v2');
CALL ebr.drop_edition('ora$base');
SELECT edition_name, parent_name, usable FROM ebr.edition ORDER BY edition_id;
SELECT ebr_test.eq(f(), 'base', 'objects of the retired root stay visible to the child');
SELECT ebr_test.err($$CALL ebr.set_edition('ora$base')$$, '55000', 'retired edition is unusable (ORA-38803)', 'unusable');
SELECT ebr_test.err($$CALL ebr.create_edition('x', 'ora$base')$$, '55000', 'no child of a retired edition');
SHOW search_path;
RESET search_path;
