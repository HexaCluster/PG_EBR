-- Edition selection and explicit layer references must not execute an object from an
-- inconsistent edition.  Ancestor layers remain readable for Oracle-style inheritance.
\i test/reset.sql
CREATE SCHEMA app;
GRANT USAGE ON SCHEMA app TO regress_ebr_app;
CALL ebr.enable_editions('app');
CALL ebr.create_edition('v2');
CALL ebr.create_edition('v3');
CALL ebr.grant_use('v2', 'regress_ebr_app');
CALL ebr.grant_use('v3', 'regress_ebr_app');
CALL ebr.set_edition('ora$base', 'app');
CREATE FUNCTION f() RETURNS text LANGUAGE sql AS $$ SELECT 'f base' $$;
CALL ebr.set_edition('v2');
CREATE OR REPLACE FUNCTION f() RETURNS text LANGUAGE sql AS $$ SELECT 'f v2' $$;
CALL ebr.set_edition('v3');
CREATE OR REPLACE FUNCTION f() RETURNS text LANGUAGE sql AS $$ SELECT 'f v3' $$;
CALL ebr.set_edition('ora$base');

-- Two authorized layers from different branches of the lookup chain are ambiguous.
SET search_path = app$v2, app$v3, app, public;
SELECT ebr_test.err($$SELECT ebr.current_edition()$$, '42501',
  'authorized mixed edition path is refused', 'outside edition');
RESET search_path;

-- If only the descendant is authorized, an ancestor before it must not shadow it.
CALL ebr.revoke_use('v2', 'regress_ebr_app');
SET ROLE regress_ebr_app;
SET search_path = app$v2, app$v3, app, public;
SELECT ebr_test.err($$SELECT ebr.current_edition()$$, '42501',
  'ancestor before selected edition is refused', 'precedes edition');
RESET search_path;

-- The same ancestor is valid when explicitly named from the descendant edition.
CALL ebr.set_edition('v3', 'app');
SELECT ebr_test.eq("app$v2".f(), 'f v2', 'explicit ancestor remains readable');
RESET ROLE;

-- A descendant layer cannot be named while working in its ancestor edition.
CALL ebr.set_edition('v2', 'app');
SELECT ebr_test.err($$SELECT "app$v3".f()$$, '42501',
  'explicit descendant layer is refused', 'cannot access edition');
SELECT ebr_test.eq(f(), 'f v2', 'ordinary lookup still uses the selected edition');
RESET search_path;
