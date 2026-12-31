-- TRG-01, TRG-02, TRG-03: editioned triggers on non-editioned tables (Oracle E06).
\i test/reset.sql
CREATE SCHEMA hr;
CALL ebr.enable_editions('hr');
CALL ebr.set_edition('ora$base');
CREATE TABLE t06 (id int, note text);
CREATE TABLE log06 (seq serial, msg text);
CREATE FUNCTION t1_fn() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN INSERT INTO log06 (msg) VALUES ('T1 v1 row ' || NEW.id); RETURN NEW; END $$;
-- TRG-01: native CREATE TRIGGER becomes the ora$base version
CREATE TRIGGER t1 AFTER INSERT ON t06 FOR EACH ROW EXECUTE FUNCTION t1_fn();
SELECT ebr_test.eq((SELECT string_agg(tgname, ',') FROM pg_trigger WHERE tgrelid = 'hr.t06'::regclass AND NOT tgisinternal), 't1$ora$base', 'physical name carries the edition');
SELECT ebr_test.eq(pg_get_triggerdef((SELECT oid FROM pg_trigger WHERE tgname = 't1$ora$base')) LIKE '%WHEN (ebr.trigger_fires(%)) EXECUTE FUNCTION t1_fn()', true, 'dispatch condition added');
CALL ebr.create_edition('v2');
CALL ebr.set_edition('v2');
CREATE FUNCTION t2_fn() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN INSERT INTO log06 (msg) VALUES ('T2 row ' || NEW.id); RETURN NEW; END $$;
CREATE TRIGGER t2 AFTER INSERT ON t06 FOR EACH ROW EXECUTE FUNCTION t2_fn();
-- TRG-02: each edition fires what it sees (E06 6.1)
CREATE FUNCTION ebr_test.fired(p_id int) RETURNS text LANGUAGE sql AS $$
  SELECT coalesce(string_agg(msg, ' | ' ORDER BY msg), '') FROM hr.log06 WHERE msg LIKE '% row ' || p_id $$;
CALL ebr.set_edition('ora$base');
INSERT INTO t06 VALUES (1, 'base');
CALL ebr.set_edition('v2');
INSERT INTO t06 VALUES (2, 'v2');
SELECT ebr_test.eq(ebr_test.fired(1), 'T1 v1 row 1', 'root session fires only T1');
SELECT ebr_test.eq(ebr_test.fired(2), 'T1 v1 row 2 | T2 row 2', 'child session fires T1 (inherited) and T2');
-- TRG-03: redefine T1 in the child (E06 6.2)
SELECT ebr_test.err($$CREATE TRIGGER t2 AFTER INSERT ON t06 FOR EACH ROW EXECUTE FUNCTION t2_fn()$$, '42710', 'duplicate trigger in the same edition', 'already exists in edition v2');
CREATE OR REPLACE FUNCTION t1_fn2() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN INSERT INTO log06 (msg) VALUES ('T1 v2 row ' || NEW.id); RETURN NEW; END $$;
CREATE OR REPLACE TRIGGER t1 AFTER INSERT ON t06 FOR EACH ROW EXECUTE FUNCTION t1_fn2();
CALL ebr.set_edition('ora$base');
INSERT INTO t06 VALUES (3, 'base');
CALL ebr.set_edition('v2');
INSERT INTO t06 VALUES (4, 'v2');
SELECT ebr_test.eq(ebr_test.fired(3), 'T1 v1 row 3', 'root still fires T1 v1');
SELECT ebr_test.eq(ebr_test.fired(4), 'T1 v2 row 4 | T2 row 4', 'child fires its own T1 v2');
-- redefining only the trigger function moves the trigger into the edition (dependent rebinding)
CALL ebr.set_edition('ora$base');
CREATE FUNCTION t3_fn() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN INSERT INTO log06 (msg) VALUES ('T3 v1 row ' || NEW.id); RETURN NEW; END $$;
CREATE TRIGGER t3 AFTER INSERT ON t06 FOR EACH ROW WHEN (NEW.id > 4) EXECUTE FUNCTION t3_fn();
CALL ebr.set_edition('v2');
CREATE OR REPLACE FUNCTION t3_fn() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN INSERT INTO log06 (msg) VALUES ('T3 v2 row ' || NEW.id); RETURN NEW; END $$;
INSERT INTO t06 VALUES (5, 'v2');
CALL ebr.set_edition('ora$base');
INSERT INTO t06 VALUES (6, 'base');
INSERT INTO t06 VALUES (0, 'base');
SELECT ebr_test.eq(ebr_test.fired(5), 'T1 v2 row 5 | T2 row 5 | T3 v2 row 5', 'child fires T3 with its own function');
SELECT ebr_test.eq(ebr_test.fired(6), 'T1 v1 row 6 | T3 v1 row 6', 'root fires T3 with the root function');
SELECT ebr_test.eq(ebr_test.fired(0), 'T1 v1 row 0', 'the user WHEN condition is kept');
-- drop per edition (E06 6.4)
CALL ebr.set_edition('v2');
CALL ebr.drop_trigger('t1', 't06');
SELECT ebr_test.err($$CALL ebr.drop_trigger('t1', 't06')$$, '42704', 'already dropped in this edition', 'does not exist');
DROP TRIGGER "t2$v2" ON t06;
INSERT INTO t06 VALUES (7, 'v2');
CALL ebr.set_edition('ora$base');
INSERT INTO t06 VALUES (8, 'base');
SELECT ebr_test.eq(ebr_test.fired(7), 'T3 v2 row 7', 'child: T1 dropped, T2 dropped natively');
SELECT ebr_test.eq(ebr_test.fired(8), 'T1 v1 row 8 | T3 v1 row 8', 'root unchanged');
CALL ebr.set_edition('v2');
SELECT ebr_test.err($$DROP TRIGGER "t1$ora$base" ON t06$$, '55000', 'native drop of another edition''s version refused', 'belongs to edition ora$base');
SELECT ebr_test.err($$ALTER TRIGGER "t3$v2" ON t06 RENAME TO x$$, '0A000', 'renaming a trigger version refused');
-- ALTER TRIGGER ... DISABLE / ENABLE acts on the version of the current edition only (E06 6.3)
CALL ebr.set_trigger_enabled('t3', 't06', false);
SELECT ebr_test.eq((SELECT string_agg(edition_name || '=' || status, ',' ORDER BY edition_name) FROM ebr.triggers_ae WHERE trigger_name = 't3'), 'ora$base=ENABLED,v2=DISABLED', 'disabled in v2 only');
CALL ebr.set_trigger_enabled('t3', 't06', true);
SELECT ebr_test.err($$CALL ebr.set_trigger_enabled('t1', 't06', false)$$, '42704', 'dropped in this edition');
-- statement-level and TRUNCATE triggers are editioned as well
CREATE FUNCTION stmt_fn() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN INSERT INTO log06 (msg) VALUES ('STMT ' || TG_OP || ' row -1'); RETURN NULL; END $$;
CREATE TRIGGER s1 AFTER INSERT OR TRUNCATE ON t06 FOR EACH STATEMENT EXECUTE FUNCTION stmt_fn();
INSERT INTO t06 VALUES (9, 'v2');
CALL ebr.set_edition('ora$base');
INSERT INTO t06 VALUES (10, 'base');
SELECT ebr_test.eq((SELECT count(*) FROM log06 WHERE msg = 'STMT INSERT row -1')::int, 1, 'statement trigger fired only for the v2 insert');
-- dictionary
SELECT table_name, trigger_name, edition_name, crossedition, status FROM ebr.triggers_ae ORDER BY trigger_name, edition_name;
SELECT ebr_test.eq((SELECT string_agg(object_name || ':' || object_type || '@' || edition_name, ', ' ORDER BY object_name, edition_name) FROM ebr.objects_ae WHERE object_type IN ('TRIGGER', 'NON-EXISTENT')),
                   's1:TRIGGER@v2, t1:TRIGGER@ora$base, t1:NON-EXISTENT@v2, t3:TRIGGER@ora$base, t3:TRIGGER@v2', 'objects_ae lists trigger versions and drops');
-- triggers that existed before enable_editions become root versions
CREATE SCHEMA sales;
CREATE TABLE sales.orders (id int);
CREATE FUNCTION sales.o_fn() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN RETURN NEW; END $$;
CREATE TRIGGER o_trg BEFORE INSERT ON sales.orders FOR EACH ROW EXECUTE FUNCTION sales.o_fn();
CALL ebr.enable_editions('sales');
SELECT ebr_test.eq((SELECT string_agg(tgname, ',') FROM pg_trigger WHERE tgrelid = 'sales.orders'::regclass), 'o_trg$ora$base', 'existing trigger converted to a root version');
-- dropping an edition removes its trigger versions; dropping a table removes its registry rows
CALL ebr.drop_edition('v2', cascade => true);
SELECT ebr_test.eq((SELECT string_agg(tgname, ',' ORDER BY tgname) FROM pg_trigger WHERE tgrelid = 'hr.t06'::regclass), 't1$ora$base,t3$ora$base', 'v2 trigger versions gone');
SELECT ebr_test.eq((SELECT count(*) FROM ebr.trigger_version WHERE edition_name = 'v2')::int, 0, 'v2 registry rows gone');
DROP TABLE t06;
SELECT ebr_test.eq((SELECT count(*) FROM ebr.trigger_version WHERE table_name = 't06')::int, 0, 'table drop cleans the registry');

-- The keywords of the trigger definition can also appear in a name, in a constant or in the WHEN
-- condition.  The definition of a version is cut at the keywords themselves, nowhere else.
CALL ebr.set_edition('ora$base');
CREATE TABLE "t FOR EACH ROW" (id int, note text);
CREATE FUNCTION tf_kw() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN NEW.note := NEW.note || ' fired'; RETURN NEW; END $$;
CREATE TRIGGER kw BEFORE INSERT ON "t FOR EACH ROW" FOR EACH ROW
  WHEN (NEW.note <> ' EXECUTE FUNCTION ' AND NEW.note <> ' WHEN (')
  EXECUTE FUNCTION tf_kw(' FOR EACH ', ' WHEN (x) EXECUTE FUNCTION ');
SELECT regexp_replace(pg_get_triggerdef(oid), 'fires\(\d+\)', 'fires(N)', 'g') AS def FROM pg_trigger WHERE tgrelid = 'hr."t FOR EACH ROW"'::regclass;
INSERT INTO "t FOR EACH ROW" VALUES (1, 'a'), (2, ' EXECUTE FUNCTION '), (3, ' WHEN (');
SELECT ebr_test.eq((SELECT string_agg(note, '|' ORDER BY id) FROM "t FOR EACH ROW"), 'a fired| EXECUTE FUNCTION | WHEN (',
  'WHEN condition with the keywords in its constants is kept');
-- A constant right after WHEN ( that holds a quote and the keyword: the rest of the constant was
-- run as a second statement.
CREATE TYPE public.kw_e AS ENUM ('t'' EXECUTE FUNCTION hr.tf_kw(); CREATE TABLE public.kwm() --');
CREATE FUNCTION public.kw_e2b(public.kw_e) RETURNS boolean LANGUAGE sql IMMUTABLE AS 'SELECT true';
CREATE CAST (public.kw_e AS boolean) WITH FUNCTION public.kw_e2b(public.kw_e) AS IMPLICIT;
CREATE TRIGGER kw2 BEFORE INSERT ON "t FOR EACH ROW" FOR EACH ROW
  WHEN ('t'' EXECUTE FUNCTION hr.tf_kw(); CREATE TABLE public.kwm() --'::public.kw_e)
  EXECUTE FUNCTION tf_kw();
SELECT ebr_test.eq(to_regclass('public.kwm')::text, NULL, 'nothing from the WHEN condition is run as a statement');
SELECT regexp_replace(pg_get_triggerdef(oid), 'fires\(\d+\)', 'fires(N)', 'g') AS def FROM pg_trigger WHERE tgrelid = 'hr."t FOR EACH ROW"'::regclass AND tgname LIKE 'kw2%';
-- the same when the version is copied into a child edition
CALL ebr.create_edition('v2');
CALL ebr.set_edition('v2');
ALTER TABLE "t FOR EACH ROW" DISABLE TRIGGER kw2;
ALTER TABLE "t FOR EACH ROW" DISABLE TRIGGER kw;
ALTER TABLE "t FOR EACH ROW" ENABLE TRIGGER kw;
SELECT tgenabled, regexp_replace(pg_get_triggerdef(oid), 'fires\(\d+\)', 'fires(N)', 'g') AS def FROM pg_trigger WHERE tgrelid = 'hr."t FOR EACH ROW"'::regclass ORDER BY tgname;
SELECT ebr_test.eq(to_regclass('public.kwm')::text, NULL, 'nor when the version is copied');
INSERT INTO "t FOR EACH ROW" VALUES (4, 'b');
SELECT ebr_test.eq((SELECT note FROM "t FOR EACH ROW" WHERE id = 4), 'b fired', 'the copy fires once in the child edition');
CALL ebr.set_edition('ora$base');
INSERT INTO "t FOR EACH ROW" VALUES (5, 'c');
SELECT ebr_test.eq((SELECT note FROM "t FOR EACH ROW" WHERE id = 5), 'c fired fired', 'both triggers still fire in the parent edition');
CALL ebr.drop_edition('v2', cascade => true);
DROP TABLE "t FOR EACH ROW";
DROP CAST (public.kw_e AS boolean);
DROP FUNCTION public.kw_e2b(public.kw_e);
DROP TYPE public.kw_e;
RESET search_path;
