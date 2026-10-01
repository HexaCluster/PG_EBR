-- EV-01, EV-02: editioning views (Oracle E08).
\i test/reset.sql
CREATE SCHEMA hr; CREATE SCHEMA other;
CALL ebr.enable_editions('hr');
CALL ebr.set_edition('ora$base');
CREATE TABLE emp_ (id int PRIMARY KEY, first_name text, last_name text, phone text);
CREATE TABLE other.t (id int);
CALL ebr.create_editioning_view($$CREATE VIEW emp AS SELECT id, first_name AS fname, phone FROM emp_$$);
SELECT owner, view_name, table_name, edition_name, read_only FROM ebr.editioning_views_ae ORDER BY edition_name;
-- DML through it works (auto-updatable projection)
INSERT INTO emp VALUES (1, 'Steven', '515.123.4567');
UPDATE emp SET phone = '515.000.0000' WHERE id = 1;
SELECT ebr_test.eq((SELECT first_name || ' ' || phone FROM emp_ WHERE id = 1), 'Steven 515.000.0000', 'DML through the editioning view reaches the table');
-- restrictions (E08 table of rejected forms)
SELECT ebr_test.err($$CALL ebr.create_editioning_view('CREATE VIEW e2 AS SELECT id, upper(first_name) AS f FROM emp_')$$, '42P17', 'expression refused', 'only refer to base table columns');
SELECT ebr_test.err($$CALL ebr.create_editioning_view('CREATE VIEW e3 AS SELECT id FROM emp_ WHERE id > 0')$$, '42P17', 'WHERE refused', 'projection');
SELECT ebr_test.err($$CALL ebr.create_editioning_view('CREATE VIEW e4 AS SELECT DISTINCT id FROM emp_')$$, '42P17', 'DISTINCT refused');
SELECT ebr_test.err($$CALL ebr.create_editioning_view('CREATE VIEW e5 AS SELECT e.id FROM emp_ e JOIN emp_ f ON f.id = e.id')$$, '42P17', 'join refused');
SELECT ebr_test.err($$CALL ebr.create_editioning_view('CREATE VIEW e6 AS SELECT id, id AS id2 FROM emp_')$$, '42P17', 'same column twice refused', 'duplicate column');
SELECT ebr_test.err($$CALL ebr.create_editioning_view('CREATE VIEW e7 AS SELECT id FROM emp')$$, '42P17', 'editioning view over a view refused', 'must be a table');
SELECT ebr_test.err($$CALL ebr.create_editioning_view('CREATE VIEW e8 AS SELECT id FROM other.t')$$, '42P17', 'table of another schema refused', 'same schema');
SELECT ebr_test.err($$CALL ebr.create_editioning_view('CREATE VIEW e9 AS SELECT id FROM emp_ WITH CHECK OPTION')$$, '42P17', 'check option refused');
SELECT ebr_test.err($$CALL ebr.create_editioning_view('CREATE VIEW emp2 AS SELECT id FROM emp_')$$, '42P17', 'second editioning view on the table in the same edition', 'already defined on this table');
SELECT ebr_test.err($$CALL ebr.create_editioning_view('CREATE VIEW other.ov AS SELECT id FROM other.t')$$, '42P17', 'schema without editions refused', 'not enabled for editions');
SELECT ebr_test.err($$CALL ebr.create_editioning_view('CREATE TABLE x (i int)')$$, '22023', 'not a view statement');
SELECT ebr_test.eq((SELECT count(*) FROM pg_class WHERE relname ~ '^e[0-9]$|^emp2$')::int, 0, 'nothing left behind by refused statements');
-- INSTEAD OF triggers are not allowed on an editioning view (ORA-25001)
CREATE FUNCTION io() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN RETURN NEW; END $$;
SELECT ebr_test.err($$CREATE TRIGGER io_t INSTEAD OF INSERT ON emp FOR EACH ROW EXECUTE FUNCTION io()$$, '42809', 'INSTEAD OF on an editioning view refused', 'editioning view');
-- per-edition shape: redefine in a child edition
CALL ebr.create_edition('v2');
CALL ebr.set_edition('v2');
ALTER TABLE emp_ ADD COLUMN cc text;
CALL ebr.create_editioning_view($$CREATE OR REPLACE VIEW emp AS SELECT id, first_name AS fname, last_name, cc FROM emp_$$);
SELECT ebr_test.eq((SELECT string_agg(attname, ',' ORDER BY attnum) FROM pg_attribute WHERE attrelid = to_regclass('emp') AND attnum > 0), 'id,fname,last_name,cc', 'child shape');
CALL ebr.set_edition('ora$base');
SELECT ebr_test.eq((SELECT string_agg(attname, ',' ORDER BY attnum) FROM pg_attribute WHERE attrelid = to_regclass('emp') AND attnum > 0), 'id,fname,phone', 'root shape unchanged');
SELECT owner, view_name, table_name, edition_name, read_only FROM ebr.editioning_views_ae ORDER BY edition_name;
-- read only, per edition (E08: ALTER VIEW ... READ ONLY, ORA-42399)
CALL ebr.set_edition('v2');
CALL ebr.set_editioning_view_read_only('emp', true);
SELECT ebr_test.err($$INSERT INTO emp (id) VALUES (2)$$, '42809', 'DML refused on a read-only editioning view', 'read-only');
CALL ebr.set_edition('ora$base');
INSERT INTO emp (id) VALUES (3);
SELECT ebr_test.eq((SELECT count(*) FROM emp_)::int, 2, 'root edition still writable');
CREATE VIEW plain AS SELECT id FROM emp_;
SELECT ebr_test.err($$CALL ebr.set_editioning_view_read_only('plain', true)$$, '42809', 'read only only for editioning views', 'only permitted on editioning views');
-- replacing an editioning view with an ordinary view is allowed (E08) and unregisters it
CREATE OR REPLACE VIEW emp AS SELECT id, first_name AS fname, phone FROM emp_;
SELECT ebr_test.eq((SELECT count(*) FROM ebr.editioning_views_ae WHERE edition_name = 'ora$base')::int, 0, 'no longer an editioning view');
RESET search_path;
