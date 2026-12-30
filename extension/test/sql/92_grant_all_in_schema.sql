-- GRANT and REVOKE ... ON ALL ... IN SCHEMA act on what the current edition sees, and only there.
\i test/reset.sql
CREATE SCHEMA hr;
CREATE SCHEMA other;
SET search_path = hr;
CREATE TABLE t (id int);
CREATE SEQUENCE s;
CREATE FUNCTION f1() RETURNS int LANGUAGE sql AS 'SELECT 1';
CREATE FUNCTION f2(int, text DEFAULT 'x') RETURNS int LANGUAGE sql AS 'SELECT 2';
CREATE FUNCTION f3() RETURNS int LANGUAGE sql AS 'SELECT 3';
CREATE PROCEDURE p1(INOUT x int) LANGUAGE sql AS 'SELECT 1';
CREATE AGGREGATE a1(int) (SFUNC = int4pl, STYPE = int);
CREATE VIEW w1 AS SELECT id FROM t;
CREATE VIEW w2 AS SELECT id FROM w1;
CREATE FUNCTION other.o() RETURNS int LANGUAGE sql AS 'SELECT 0';
REVOKE EXECUTE ON ALL ROUTINES IN SCHEMA hr, other FROM PUBLIC;
CALL ebr.enable_editions('hr');
CALL ebr.create_edition('v2');
CALL ebr.set_edition('v2');
CREATE OR REPLACE FUNCTION f1() RETURNS int LANGUAGE sql AS 'SELECT 10';
CALL ebr.drop_object('function', 'f3()');
CREATE FUNCTION f4() RETURNS int LANGUAGE sql AS 'SELECT 4';
CREATE VIEW ebr_test.priv AS
SELECT o.edition_name AS edition, o.object_name AS name, o.object_type AS type,
       CASE WHEN o.classid = 'pg_proc'::regclass THEN has_function_privilege('regress_ebr_app', o.objid, 'EXECUTE')
            ELSE has_table_privilege('regress_ebr_app', o.objid, 'SELECT') END AS granted
FROM ebr.objects_ae o WHERE o.owner IN ('hr', 'other') AND o.object_type IN ('FUNCTION', 'PROCEDURE', 'AGGREGATE', 'VIEW', 'TABLE');

-- functions: own, inherited (copied), not the dropped one; an ordinary schema in the same statement
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA hr, other TO regress_ebr_app;
SELECT * FROM ebr_test.priv WHERE type <> 'VIEW' ORDER BY name, edition;
SELECT ebr_test.err('SELECT f3()', '42883', 'the marker of a dropped function stays', 'does not exist');
-- procedures, then all routines: nothing is copied for grants that are already there
CREATE TEMP TABLE before AS SELECT objid FROM ebr.objects_ae WHERE edition_name = 'v2';
CALL ebr.create_edition('v3');
CALL ebr.set_edition('v3');
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA hr TO regress_ebr_app;
SELECT ebr_test.eq((SELECT count(*)::int FROM ebr.objects_ae WHERE edition_name = 'v3'), 0, 'v3: no copy for a grant without effect');
GRANT EXECUTE ON ALL ROUTINES IN SCHEMA hr TO regress_ebr_app;
SELECT ebr_test.eq((SELECT string_agg(object_name, ',') FROM ebr.objects_ae WHERE edition_name = 'v3'), 'p1', 'v3: only the procedure is copied');
REVOKE ALL ON ALL PROCEDURES IN SCHEMA hr FROM regress_ebr_app;
SELECT ebr_test.eq(has_function_privilege('regress_ebr_app', 'p1(int)', 'EXECUTE'), false, 'v3: revoked again');
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA hr TO regress_ebr_app WITH GRANT OPTION;
SELECT ebr_test.eq((SELECT count(*)::int FROM ebr.objects_ae WHERE edition_name = 'v3' AND object_type IN ('FUNCTION', 'AGGREGATE')), 4, 'v3: a grant option is a change');

-- tables are shared, views are not; w2 is copied along with w1, on which it depends
CALL ebr.set_edition('v2');
GRANT SELECT ON ALL TABLES IN SCHEMA hr TO regress_ebr_app;
SELECT * FROM ebr_test.priv WHERE type IN ('VIEW', 'TABLE') ORDER BY name, edition NULLS FIRST;
GRANT USAGE ON ALL SEQUENCES IN SCHEMA hr TO regress_ebr_app;
SELECT ebr_test.eq(has_sequence_privilege('regress_ebr_app', 'hr.s', 'USAGE'), true, 'sequences are shared');
SELECT ebr_test.err('GRANT SELECT ON ALL TABLES IN SCHEMA nope TO regress_ebr_app', '3F000', 'unknown schema', 'does not exist');
SELECT ebr_test.err('GRANT EXECUTE ON ALL TABLES IN SCHEMA hr TO regress_ebr_app', '0LP01', 'wrong privilege', 'invalid privilege');

-- only its owner can have an object copied
GRANT USAGE ON SCHEMA hr TO regress_ebr_app;
CALL ebr.grant_use('v3', 'regress_ebr_app');
CALL ebr.set_edition('v3');
SET ROLE regress_ebr_app;
SELECT ebr_test.err('REVOKE SELECT ON ALL TABLES IN SCHEMA hr FROM regress_ebr_app', '42501', 'not the owner', 'permission denied to change');
RESET ROLE;

-- the root edition
CALL ebr.set_edition('ora$base');
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA hr TO regress_ebr_app;
SELECT ebr_test.eq((SELECT bool_and(granted) FROM ebr_test.priv WHERE edition = 'ora$base' AND type IN ('FUNCTION', 'AGGREGATE')), true, 'root edition');
REVOKE EXECUTE ON ALL FUNCTIONS IN SCHEMA hr FROM regress_ebr_app;
SELECT ebr_test.eq((SELECT bool_and(granted) FROM ebr_test.priv WHERE edition = 'v2' AND type IN ('FUNCTION', 'AGGREGATE')), true, 'the copies of v2 keep their grants');
DROP VIEW ebr_test.priv;
RESET search_path;
