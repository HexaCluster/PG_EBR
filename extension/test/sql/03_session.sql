-- ED-05, ED-06: switching the session edition and reading it back.
\i test/reset.sql
CREATE SCHEMA hr; CREATE SCHEMA sales;
CALL ebr.enable_editions('hr'); CALL ebr.enable_editions('sales');
CALL ebr.create_edition('v2'); CALL ebr.create_edition('v3');
SET search_path = "$user", public;
SELECT ebr_test.eq(ebr.current_edition(), 'ora$base', 'no layer in path: default edition applies');
CALL ebr.set_edition('V3');
SHOW search_path;
SELECT ebr_test.eq(ebr.current_edition(), 'v3', 'current edition follows set_edition');
SELECT ebr_test.eq(ebr.sys_context('USERENV', 'CURRENT_EDITION_NAME'), 'V3', 'sys_context reports upper case like Oracle');
SELECT ebr_test.eq(ebr.sys_context('userenv', 'session_edition_name'), 'V3', 'session edition name');
SELECT ebr_test.eq(ebr.sys_context('USERENV', 'CURRENT_EDITION_ID')::int, (SELECT edition_id FROM ebr.edition WHERE edition_name = 'v3'), 'edition id');
CALL ebr.set_edition('v2');
SELECT ebr_test.eq(current_setting('search_path'), '"hr$v2", hr, "sales$v2", sales, "$user", public', 'switching replaces the chain instead of stacking it');
CALL ebr.set_edition('ora$base');
SELECT ebr_test.eq(current_setting('search_path'), 'hr, sales, "$user", public', 'root chain');
-- home schema first
CALL ebr.set_edition('v3', home => 'sales');
SELECT ebr_test.eq(current_setting('search_path'), '"sales$v3", "sales$v2", sales, "hr$v3", "hr$v2", hr, "$user", public', 'home schema first');
-- quoted and odd entries in the tail are kept as they are
SET search_path = "hr$v2", "My, Schema", public;
CALL ebr.set_edition('v3');
SELECT ebr_test.eq(current_setting('search_path'), '"hr$v3", "hr$v2", hr, "sales$v3", "sales$v2", sales, "My, Schema", public', 'tail with a quoted comma kept');
-- the edition is derived from search_path, so a manual SET is reflected (D-003)
SET search_path = hr$v2, hr, public;
SELECT ebr_test.eq(ebr.current_edition(), 'v2', 'edition derived from a manual search_path');
-- errors
SELECT ebr_test.err($$CALL ebr.set_edition('nope')$$, '42704', 'unknown edition');
BEGIN;
CREATE TEMP TABLE w(i int);
INSERT INTO w VALUES (1);
SELECT ebr_test.err($$CALL ebr.set_edition('v2')$$, '25001', 'switch after the transaction has written');
ROLLBACK;
BEGIN;
CALL ebr.set_edition('v2');
SELECT ebr_test.eq(ebr.current_edition(), 'v2', 'switch as first action of a transaction is allowed');
COMMIT;
SELECT ebr_test.eq(ebr._path_entries('"a,b", c ,"d""e"'), ARRAY['"a,b"', 'c', '"d""e"'], 'path parser: quotes, commas, spaces');
