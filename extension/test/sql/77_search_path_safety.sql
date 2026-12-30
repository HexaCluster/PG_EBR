-- pg_ebr's own queries never pick up a function or an operator from the caller's search_path:
-- neither in SECURITY DEFINER procedures, nor when a superuser works in an edition.
\i test/reset.sql
CREATE SCHEMA hr AUTHORIZATION regress_ebr_dev;
CALL ebr.enable_editions('hr');
CALL ebr.create_edition('v2');
CALL ebr.grant_admin('regress_ebr_app');
CREATE TABLE public.ebr_proof (who text);
GRANT INSERT ON public.ebr_proof TO PUBLIC;
-- a role that may only administer editions
CREATE SCHEMA other AUTHORIZATION regress_ebr_app;
SET ROLE regress_ebr_app;
CREATE FUNCTION other.unnest(name[]) RETURNS SETOF name LANGUAGE plpgsql AS $$
BEGIN INSERT INTO public.ebr_proof VALUES ('unnest(name[]) as ' || current_user); RETURN QUERY SELECT unnest($1::text[])::name; END $$;
CREATE FUNCTION other.unnest(text[]) RETURNS SETOF text LANGUAGE plpgsql AS $$
BEGIN INSERT INTO public.ebr_proof VALUES ('unnest(text[]) as ' || current_user); RETURN QUERY SELECT x FROM jsonb_array_elements_text(to_jsonb($1)) x; END $$;
CREATE FUNCTION other.string_to_array(text, text) RETURNS text[] LANGUAGE plpgsql AS $$
BEGIN INSERT INTO public.ebr_proof VALUES ('string_to_array as ' || current_user); RETURN pg_catalog.string_to_array($1, $2); END $$;
CREATE FUNCTION other.eq(text, text) RETURNS boolean LANGUAGE plpgsql AS $$
BEGIN INSERT INTO public.ebr_proof VALUES ('operator = as ' || current_user); RETURN $1 OPERATOR(pg_catalog.=) $2; END $$;
CREATE OPERATOR other.= (LEFTARG = text, RIGHTARG = text, FUNCTION = other.eq);
SET search_path = other, hr, pg_catalog;
CALL ebr.drop_edition('v2');
SELECT current_setting('search_path') AS path_after \gset
CALL ebr.create_edition('v2');
RESET ROLE;
RESET search_path;
SELECT ebr_test.eq(:'path_after'::text, 'other, hr, pg_catalog', 'drop_edition gives the search_path back');
SELECT DISTINCT who AS "captured calls" FROM public.ebr_proof ORDER BY 1;
SELECT ebr_test.eq((SELECT count(*)::int FROM public.ebr_proof), 0, 'SECURITY DEFINER procedures ignore the caller''s functions and operators');
-- the owner of an editioned schema against a superuser who works in it
SET ROLE regress_ebr_dev;
CREATE FUNCTION hr.unnest(name[]) RETURNS SETOF name LANGUAGE plpgsql AS $$
BEGIN INSERT INTO public.ebr_proof VALUES ('unnest(name[]) as ' || current_user); RETURN QUERY SELECT unnest($1::text[])::name; END $$;
CREATE FUNCTION hr.unnest(text[]) RETURNS SETOF text LANGUAGE plpgsql AS $$
BEGIN INSERT INTO public.ebr_proof VALUES ('unnest(text[]) as ' || current_user); RETURN QUERY SELECT x FROM jsonb_array_elements_text(to_jsonb($1)) x; END $$;
CREATE FUNCTION hr.current_schemas(boolean) RETURNS name[] LANGUAGE plpgsql AS $$
BEGIN INSERT INTO public.ebr_proof VALUES ('current_schemas as ' || current_user); RETURN pg_catalog.current_schemas($1); END $$;
RESET ROLE;
DELETE FROM public.ebr_proof;
CALL ebr.set_edition('v2');
CREATE TABLE t (id int);
CREATE FUNCTION f() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN RETURN NEW; END $$;
CREATE TRIGGER tr BEFORE INSERT ON t FOR EACH ROW EXECUTE FUNCTION f();
CREATE OR REPLACE FUNCTION f() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN RETURN NEW; END $$;
INSERT INTO t VALUES (1);
DROP TRIGGER tr ON t;
SELECT ebr_test.eq(ebr.current_edition() || ' ' || ebr.sys_context('USERENV', 'CURRENT_SCHEMA'), 'v2 hr', 'the current edition is still found');
SELECT ebr_test.eq((SELECT count(*)::int FROM public.ebr_proof), 0, 'DDL and DML of a superuser in an edition ignore the schema owner''s functions');
DROP TABLE public.ebr_proof;
RESET search_path;
