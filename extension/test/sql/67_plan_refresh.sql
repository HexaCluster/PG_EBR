-- L-21: cached plans that resolved an object by search_path pick up a newer version created in
-- the session's edition (or a drop there) without reconnecting.
\i test/reset.sql
CREATE EXTENSION dblink;
CREATE SCHEMA hr;
CALL ebr.enable_editions('hr');
CALL ebr.set_edition('ora$base');
CREATE FUNCTION f() RETURNS text LANGUAGE sql AS $$ SELECT 'f base' $$;
CREATE VIEW v AS SELECT 'v base'::text AS x;
CREATE FUNCTION caller() RETURNS text LANGUAGE plpgsql AS $$ BEGIN RETURN f() || ' / ' || (SELECT x FROM v); END $$;
CALL ebr.create_edition('v2');
CALL ebr.set_edition('v2');
-- plans cached while v2 still inherits everything
PREPARE q AS SELECT f() AS f_now, (SELECT x FROM v) AS v_now;
EXECUTE q;
SELECT ebr_test.eq(caller(), 'f base / v base', 'cached PL/pgSQL plans: inherited versions');
-- a new version in the session's own edition
CREATE OR REPLACE FUNCTION f() RETURNS text LANGUAGE sql AS $$ SELECT 'f v2' $$;
CREATE OR REPLACE VIEW v AS SELECT 'v v2'::text AS x;
EXECUTE q;
SELECT ebr_test.eq(caller(), 'f v2 / v v2', 'cached PL/pgSQL plans follow the new versions');
-- another session with a cached plan
SELECT dblink_connect('other', 'dbname=' || current_database() || ' port=' || current_setting('port') || ' user=postgres');
SELECT dblink_exec('other', $$CALL ebr.set_edition('v2')$$);
SELECT * FROM dblink('other', $$SELECT caller()$$) AS r(x text);
CREATE OR REPLACE FUNCTION f() RETURNS text LANGUAGE sql AS $$ SELECT 'f v2 again' $$;
SELECT ebr_test.eq((SELECT x FROM dblink('other', $$SELECT caller()$$) AS r(x text)), 'f v2 again / v v2', 'replacing in place: other session follows (PostgreSQL itself)');
CALL ebr.create_edition('v3');
SELECT dblink_exec('other', $$CALL ebr.set_edition('v3')$$);
SELECT * FROM dblink('other', $$SELECT caller()$$) AS r(x text);
CALL ebr.set_edition('v3');
CREATE OR REPLACE FUNCTION f() RETURNS text LANGUAGE sql AS $$ SELECT 'f v3' $$;
SELECT ebr_test.eq((SELECT x FROM dblink('other', $$SELECT caller()$$) AS r(x text)), 'f v3 / v v2', 'new version in v3: the other session in v3 follows');
-- a drop in the edition
CALL ebr.drop_object('view', 'v');
SELECT ebr_test.err($$SELECT caller()$$, '42P01', 'cached plan sees the drop in this edition');
SELECT dblink_disconnect('other');
DEALLOCATE q;
RESET search_path;
