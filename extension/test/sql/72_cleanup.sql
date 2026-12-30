-- Lot 1: conservative cleanup of retired leaf editions.
\i test/reset.sql
SELECT ebr_test.eq(
  has_function_privilege('regress_ebr_app', 'ebr.clean_unusable_editions()', 'EXECUTE'),
  false, 'cleanup is admin-only');
CREATE SCHEMA leafdb;
CALL ebr.enable_editions('leafdb');
CALL ebr.create_edition('leaf');
UPDATE ebr.edition SET usable = false WHERE edition_name = 'leaf';
CALL ebr.clean_unusable_editions();
SELECT ebr_test.eq(
  (SELECT count(*)::int FROM ebr.edition WHERE edition_name = 'leaf'),
  0, 'retired leaf edition is removed');
SELECT ebr_test.eq(
  (SELECT count(*)::int FROM pg_namespace WHERE nspname = 'leafdb$leaf'),
  0, 'retired leaf layer schema is removed');

CREATE SCHEMA protdb;
CALL ebr.enable_editions('protdb');
CALL ebr.create_edition('parent');
CALL ebr.create_edition('child', 'parent');
UPDATE ebr.edition SET usable = false WHERE edition_name = 'parent';
CALL ebr.clean_unusable_editions();
SELECT ebr_test.eq(
  (SELECT count(*)::int FROM ebr.edition WHERE edition_name = 'parent'),
  1, 'edition with descendants is preserved');
SELECT ebr_test.eq(
  (SELECT count(*)::int FROM ebr.edition WHERE edition_name = 'child'),
  1, 'descendant is preserved');
SELECT ebr_test.eq(
  (SELECT count(*)::int FROM pg_namespace WHERE nspname = 'protdb$parent'),
  1, 'layer schema of edition with descendants is preserved');

-- dropping an edition does not make a SET LOCAL search_path permanent
SET search_path = public;
BEGIN;
SET LOCAL search_path = protdb;
CALL ebr.drop_edition('child', cascade => true);
SELECT ebr_test.eq(current_setting('search_path'), 'protdb', 'the path is kept in the transaction');
COMMIT;
SELECT ebr_test.eq(current_setting('search_path'), 'public', 'the path of the session is back');
RESET search_path;
