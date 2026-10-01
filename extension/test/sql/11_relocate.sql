-- OBJ-03: non-editioned objects created in a child edition go to the base schema.
\i test/reset.sql
CREATE SCHEMA hr;
CALL ebr.enable_editions('hr');
CALL ebr.create_edition('v2');
CALL ebr.set_edition('v2');
CREATE TABLE emp (id serial PRIMARY KEY, name text UNIQUE);
SELECT ebr_test.eq((SELECT string_agg(relname || '@' || relnamespace::regnamespace::text, ',' ORDER BY relname) FROM pg_class WHERE relname LIKE 'emp%'),
                   'emp@hr,emp_id_seq@hr,emp_name_key@hr,emp_pkey@hr', 'table with its sequence and indexes moved to hr');
CREATE SEQUENCE s1;
CREATE MATERIALIZED VIEW mv AS SELECT 1 AS x;
CREATE TABLE part (id int, d date) PARTITION BY RANGE (d);
CREATE TABLE part_2026 PARTITION OF part FOR VALUES FROM ('2026-01-01') TO ('2027-01-01');
CREATE TABLE ctas AS SELECT 1 AS x;
CREATE INDEX emp_lower_name ON emp (lower(name));
SELECT ebr_test.eq((SELECT string_agg(relname, ',' ORDER BY relname) FROM pg_class WHERE relnamespace = 'hr'::regnamespace AND relname IN ('s1', 'mv', 'part', 'part_2026', 'ctas', 'emp_lower_name')),
                   'ctas,emp_lower_name,mv,part,part_2026,s1', 'sequence, matview, partitions, CTAS, index all in hr');
SELECT ebr_test.eq((SELECT count(*) FROM pg_class WHERE relnamespace = '"hr$v2"'::regnamespace)::int, 0, 'nothing non-editioned left in the layer');
INSERT INTO emp (name) VALUES ('a');
CALL ebr.set_edition('ora$base');
SELECT ebr_test.eq((SELECT count(*) FROM emp)::int, 1, 'table visible and shared in the root edition');
CALL ebr.set_edition('v2');
SELECT ebr_test.err($$CREATE TABLE emp (x int)$$, '42P07', 'name clash with the base table');
SELECT ebr_test.err($$CREATE STATISTICS st ON id, name FROM emp$$, '0A000', 'kinds without an Oracle equivalent refused in a child layer', 'cannot be created in edition');
SELECT ebr_test.err($$CREATE TEXT SEARCH CONFIGURATION tsc (COPY = english)$$, '0A000', 'text search configuration refused in a child layer');
-- in the root edition anything goes, as before
CALL ebr.set_edition('ora$base');
CREATE STATISTICS st ON id, name FROM emp;
SELECT ebr_test.eq(to_regclass('hr.emp') IS NOT NULL AND EXISTS (SELECT 1 FROM pg_statistic_ext WHERE stxname = 'st' AND stxnamespace = 'hr'::regnamespace), true, 'root edition create unchanged');
RESET search_path;
