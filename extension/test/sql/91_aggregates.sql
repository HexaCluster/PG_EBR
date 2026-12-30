-- Aggregates are editioned: they are copied with all their options, follow the redefinition of the
-- functions they use, and can be dropped in an edition.
\i test/reset.sql
CREATE SCHEMA hr;
SET search_path = hr;
CREATE TABLE t (g int, v int);
INSERT INTO t VALUES (1, 1), (1, 2), (2, 10);
CREATE FUNCTION sf(int, int) RETURNS int LANGUAGE sql IMMUTABLE AS $$ SELECT $1 + $2 $$;
CREATE FUNCTION inv(int, int) RETURNS int LANGUAGE sql IMMUTABLE AS $$ SELECT $1 - $2 $$;
CREATE FUNCTION ff(int, int) RETURNS int LANGUAGE sql IMMUTABLE AS $$ SELECT $1 $$;
CREATE FUNCTION osf(numeric[], anyelement) RETURNS numeric[] LANGUAGE sql IMMUTABLE AS $$ SELECT $1 $$;
CREATE FUNCTION opf(internal, float8, anyelement) RETURNS float8 LANGUAGE internal IMMUTABLE AS 'percentile_disc_final';
CREATE AGGREGATE total(v int) (SFUNC = sf, STYPE = int, SSPACE = 8, FINALFUNC = ff, FINALFUNC_EXTRA,
  FINALFUNC_MODIFY = SHAREABLE, COMBINEFUNC = sf, INITCOND = '0', MSFUNC = sf, MINVFUNC = inv, MSTYPE = int,
  MSSPACE = 16, MFINALFUNC = ff, MFINALFUNC_EXTRA, MFINALFUNC_MODIFY = READ_ONLY, MINITCOND = '0', PARALLEL = SAFE);
CREATE AGGREGATE biggest(int) (SFUNC = int4larger, STYPE = int, SORTOP = >);
CREATE AGGREGATE cnt(*) (SFUNC = int8inc, STYPE = int8, INITCOND = '0');
CREATE AGGREGATE vari(VARIADIC int[]) (SFUNC = array_cat, STYPE = int[]);
CREATE AGGREGATE odisc(float8 ORDER BY anyelement) (SFUNC = ordered_set_transition, STYPE = internal, FINALFUNC = opf, FINALFUNC_EXTRA);
CREATE AGGREGATE hrank(VARIADIC "any" ORDER BY VARIADIC "any") (SFUNC = ordered_set_transition_multi, STYPE = internal,
  FINALFUNC = rank_final, FINALFUNC_EXTRA, HYPOTHETICAL);
CREATE VIEW totals AS SELECT g, total(v) AS s FROM t GROUP BY g;
GRANT EXECUTE ON FUNCTION total(int) TO regress_ebr_app;
CREATE FUNCTION caller() RETURNS int LANGUAGE plpgsql AS $$ BEGIN RETURN (SELECT hr.total(v) FROM hr.t); END $$;

CALL ebr.enable_editions('hr');
CALL ebr.create_edition('v2');
CALL ebr.create_edition('v3');
CALL ebr.set_edition('v2');

-- 1. A copy has the same definition
CALL ebr.actualize('aggregate', 'total(int)');
CALL ebr.actualize('aggregate', 'cnt(*)');
CALL ebr.actualize('aggregate', 'vari(int[])');
CALL ebr.actualize('aggregate', 'odisc(float8, anyelement)');
CALL ebr.actualize('aggregate', 'hrank("any")');
COMMENT ON AGGREGATE biggest(int) IS 'copied by the comment';
CREATE FUNCTION ebr_test.agg(p_schema text) RETURNS TABLE (name name, args text, def jsonb) LANGUAGE sql AS $$
  SELECT p.proname, pg_get_function_arguments(p.oid),
         to_jsonb(a) - 'aggfnoid' || jsonb_build_object('parallel', p.proparallel, 'variadic', p.provariadic, 'owner', p.proowner,
                                                        'strict', p.proisstrict, 'volatile', p.provolatile, 'result', p.prorettype)
  FROM pg_aggregate a JOIN pg_proc p ON p.oid = a.aggfnoid WHERE p.pronamespace = p_schema::regnamespace $$;
SELECT ebr_test.eq((SELECT count(*)::int FROM (SELECT * FROM ebr_test.agg('hr') EXCEPT SELECT * FROM ebr_test.agg('"hr$v2"')) x), 0, 'the 6 copies are identical');
SELECT ebr_test.eq((SELECT count(*)::int FROM ebr_test.agg('"hr$v2"')), 6, '6 copies');
SELECT ebr_test.eq((SELECT has_function_privilege('regress_ebr_app', '"hr$v2".total(int)', 'EXECUTE')), true, 'grants are copied');

-- 2. Redefining the transition function of an inherited aggregate gives a new version of it, and of its dependents
CALL ebr.set_edition('v3');
CREATE OR REPLACE FUNCTION sf(int, int) RETURNS int LANGUAGE sql IMMUTABLE AS $$ SELECT $1 + $2 * 100 $$;
SELECT object_name, object_type, edition_name FROM ebr.objects WHERE owner = 'hr' AND object_name IN ('sf', 'total', 'totals', 'biggest') ORDER BY 1;
SELECT ebr_test.eq((SELECT string_agg(s::text, ',' ORDER BY g) FROM totals), '300,1000', 'v3: the view uses the new version');
CALL ebr.set_edition('v2');
SELECT ebr_test.eq((SELECT string_agg(s::text, ',' ORDER BY g) FROM totals), '3,10', 'v2: unchanged');
-- in place, when the aggregate already belongs to the edition
CREATE OR REPLACE FUNCTION sf(int, int) RETURNS int LANGUAGE sql IMMUTABLE AS $$ SELECT $1 + $2 * 10 $$;
SELECT ebr_test.eq((SELECT string_agg(s::text, ',' ORDER BY g) FROM totals), '30,100', 'v2: bound to the new function');
SELECT ebr_test.eq((SELECT total(v) FROM t), 130, 'v2: called directly');

-- 3. Schema-qualified references, as an aggregate and as a window function
SELECT ebr_test.eq((SELECT hr.total(v) FROM hr.t), 130, 'qualified aggregate');
SELECT ebr_test.eq((SELECT string_agg(s::text, ',') FROM (SELECT hr.total(v) OVER (ORDER BY v ROWS 1 PRECEDING) AS s FROM hr.t) x),
                   '10,30,129', 'qualified window aggregate (inv() is still the one of the root edition)');
SELECT ebr_test.eq(caller(), 130, 'qualified in PL/pgSQL code');
CALL ebr.set_edition('ora$base');
SELECT ebr_test.eq((SELECT hr.total(v) FROM hr.t), 13, 'root edition');
SELECT ebr_test.eq(caller(), 13, 'root edition, PL/pgSQL');

-- 4. Redefined and dropped with the native statements
CALL ebr.set_edition('v3');
CREATE OR REPLACE AGGREGATE biggest(int) (SFUNC = int4smaller, STYPE = int);
SELECT ebr_test.eq((SELECT biggest(v) FROM t), 1, 'v3: redefined');
CALL ebr.drop_object('aggregate', 'cnt(*)');
SELECT ebr_test.err('SELECT cnt()', '42883', 'v3: dropped', 'does not exist');
SELECT ebr_test.err('SELECT hr.cnt(*) FROM hr.t', '42883', 'v3: dropped, qualified', 'does not exist');
DROP AGGREGATE biggest(int);
SELECT ebr_test.err('SELECT biggest(1)', '42883', 'v3: the version of the edition dropped', 'does not exist');
CREATE AGGREGATE cnt(*) (SFUNC = int8inc, STYPE = int8, INITCOND = '100');
SELECT ebr_test.eq((SELECT hr.cnt(*) FROM t), 103::bigint, 'v3: created again');
DROP FUNCTION sf(int, int) CASCADE;
SELECT ebr_test.err('SELECT total(1)', '42883', 'v3: dropped by CASCADE with its function', 'does not exist');
CALL ebr.set_edition('v2');
SELECT ebr_test.eq((SELECT ARRAY[biggest(v), cnt(*)] FROM t), ARRAY[10, 3]::bigint[], 'v2: unchanged');

-- 5. A version that can not take the place of the other in a call already analysed
CALL ebr.drop_object('aggregate', 'biggest(int)');
CREATE FUNCTION biggest(int) RETURNS int LANGUAGE sql AS 'SELECT 1';
SELECT ebr_test.err('SELECT hr.biggest(v) FROM hr.t', '42P17', 'an aggregate replaced by a function', 'same kind');
RESET search_path;
