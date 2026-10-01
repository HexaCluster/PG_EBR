-- DEP-01, DEP-02: early-bound dependents follow a redefinition into the edition (D-009).
\i test/reset.sql
CREATE SCHEMA hr; CREATE SCHEMA sales;
CALL ebr.enable_editions('hr'); CALL ebr.enable_editions('sales');
CALL ebr.set_edition('ora$base');
CREATE FUNCTION f() RETURNS text LANGUAGE sql AS $$ SELECT 'base' $$;
CREATE FUNCTION helper() RETURNS text LANGUAGE sql AS $$ SELECT 'h' $$;
CREATE VIEW v AS SELECT f() AS x, helper() AS h;
CREATE VIEW vv AS SELECT x FROM v;
CREATE FUNCTION fa() RETURNS text LANGUAGE sql BEGIN ATOMIC SELECT f(); END;
CREATE FUNCTION c() RETURNS text LANGUAGE plpgsql AS $$ BEGIN RETURN f(); END $$;
CREATE VIEW sales.sv AS SELECT f() AS x;
GRANT SELECT ON v TO regress_ebr_app;
CALL ebr.create_edition('v2'); CALL ebr.create_edition('v3');
-- v3 actualizes a view bound to the root f() before v2 redefines f()
CALL ebr.set_edition('v3');
CREATE VIEW w AS SELECT f() AS x;
CALL ebr.set_edition('v2');
CREATE OR REPLACE FUNCTION f() RETURNS text LANGUAGE sql AS $$ SELECT 'v2' $$;
SELECT ebr_test.eq((SELECT x FROM v), 'v2', 'view on the redefined function follows it (DEP-01)');
SELECT ebr_test.eq((SELECT h FROM v), 'h', 'other references of the view unchanged');
SELECT ebr_test.eq((SELECT x FROM vv), 'v2', 'view on that view follows too (DEP-02, transitive)');
SELECT ebr_test.eq(fa(), 'v2', 'BEGIN ATOMIC function follows (DEP-02)');
SELECT ebr_test.eq(c(), 'v2', 'PL/pgSQL is late bound anyway');
CALL ebr.set_edition('v2', home => 'sales');
SELECT ebr_test.eq((SELECT x FROM sv), 'v2', 'dependent in another schema follows into its own layer');
SELECT ebr_test.eq((SELECT string_agg(owner || '.' || object_name, ', ' ORDER BY owner, object_name) FROM ebr.objects_ae WHERE edition_name = 'v2'),
                   'hr.f, hr.fa, hr.v, hr.vv, sales.sv', 'exactly the dependents were actualized into v2');
SELECT ebr_test.eq(has_table_privilege('regress_ebr_app', '"hr$v2".v', 'SELECT'), true, 'actualized dependent keeps its grants');
-- the home schema is kept by set_edition until changed (see the user guide), so switch back to hr
CALL ebr.set_edition('ora$base', home => 'hr');
SELECT ebr_test.eq(current_schema()::text, 'hr', 'home schema back to hr');
-- the root edition is untouched
SELECT ebr_test.eq((SELECT x FROM v) || (SELECT x FROM vv) || fa() || c() || (SELECT x FROM sales.sv), 'basebasebasebasebase', 'root edition still sees the root f()');
-- the descendant's own copy bound to the root f() is re-bound in place (it now inherits v2's f)
CALL ebr.set_edition('v3');
SELECT ebr_test.eq((SELECT x FROM w), 'v2', 'descendant copy re-bound in place');
SELECT ebr_test.eq((SELECT x FROM v), 'v2', 'v3 inherits the actualized view from v2');
-- a third redefinition only moves what v3 sees
CREATE OR REPLACE FUNCTION f() RETURNS text LANGUAGE sql AS $$ SELECT 'v3' $$;
SELECT ebr_test.eq((SELECT x FROM v) || (SELECT x FROM w) || fa(), 'v3v3v3', 'v3 dependents follow the v3 version');
CALL ebr.set_edition('v2');
SELECT ebr_test.eq((SELECT x FROM v) || fa(), 'v2v2', 'v2 unchanged');
-- redefining a view re-binds views on it
CALL ebr.set_edition('ora$base');
CREATE VIEW base_v AS SELECT 1 AS n;
CREATE VIEW on_base_v AS SELECT n FROM base_v;
CALL ebr.set_edition('v2');
CREATE OR REPLACE VIEW base_v AS SELECT 2 AS n;
SELECT ebr_test.eq((SELECT n FROM on_base_v), 2, 'view on a redefined view follows it');
RESET search_path;
