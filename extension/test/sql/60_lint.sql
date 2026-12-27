-- R-01, R-02 mitigation: ebr.lint() finds code that bypasses editions.
\i test/reset.sql
CREATE SCHEMA hr;
CALL ebr.enable_editions('hr');
CALL ebr.set_edition('ora$base');
CREATE FUNCTION f() RETURNS int LANGUAGE sql AS 'SELECT 1';
CREATE TABLE t (id int);
CREATE FUNCTION ok_fn() RETURNS int LANGUAGE plpgsql AS $$ BEGIN RETURN f(); END $$;
CREATE FUNCTION qualified_fn() RETURNS int LANGUAGE plpgsql AS $$ BEGIN RETURN hr.f() + (SELECT count(*) FROM hr.t)::int; END $$;
CREATE FUNCTION pinned_fn() RETURNS int LANGUAGE plpgsql SET search_path = hr AS $$ BEGIN RETURN f(); END $$;
-- This fixture used to be left behind by 16_dependency_rule.sql.  Create it
-- here so this test is independent of test execution order.
CREATE FUNCTION public.pl() RETURNS int LANGUAGE plpgsql AS $$ BEGIN RETURN hr.f(); END $$;
CREATE FUNCTION public.outside() RETURNS int LANGUAGE plpgsql AS $$ BEGIN RETURN hr.f(); END $$;
SELECT object, issue FROM ebr.lint() ORDER BY 1, 2;
