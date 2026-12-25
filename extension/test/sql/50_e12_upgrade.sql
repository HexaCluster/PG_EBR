-- NFR-04: Oracle experiment E12 (classic EBR upgrade: split PHONE_NUMBER into COUNTRY_CODE and
-- PHONE_NUMBER_WITHIN_COUNTRY while the old application keeps running), replayed step by step.
-- Every ebr_test.eq compares with the rows Oracle Database 23ai printed for the same script.
-- Documented differences: Oracle '' IS NULL (step 04 shows ' ' where PostgreSQL shows NULL);
-- PL/SQL has no standalone overloading (add_employee is an overload here); step 13 needs CASCADE.
\i test/reset.sql
CREATE EXTENSION dblink;
CREATE SCHEMA ebr_app;
CALL ebr.enable_editions('ebr_app');
CALL ebr.set_edition('ora$base');
\echo === STEP 01: pre-upgrade application in ORA$BASE
CREATE TABLE employees_ (employee_id int PRIMARY KEY, first_name varchar(20), last_name varchar(25), phone_number varchar(20));
CALL ebr.create_editioning_view($$CREATE VIEW employees AS SELECT employee_id, first_name, last_name, phone_number FROM employees_$$);
INSERT INTO employees VALUES (100, 'Steven', 'King', '515.123.4567'), (101, 'Neena', 'Kochhar', '515.123.4568'),
  (145, 'John', 'Russell', '011.44.1344.429268'), (146, 'Karen', 'Partners', '011.44.1344.467268'), (200, 'Jennifer', 'Whalen', '515.123.4444');
CREATE PROCEDURE add_employee(p_id int, p_first text, p_last text, p_phone text) LANGUAGE plpgsql AS $$
BEGIN INSERT INTO employees (employee_id, first_name, last_name, phone_number) VALUES (p_id, p_first, p_last, p_phone); END $$;
CREATE FUNCTION phone_of(p_id int) RETURNS text LANGUAGE plpgsql AS $$
DECLARE r text; BEGIN SELECT phone_number INTO r FROM employees WHERE employee_id = p_id; RETURN r; END $$;
CREATE VIEW app_directory AS SELECT employee_id, first_name || ' ' || last_name AS name, phone_number AS phone FROM employees;
CREATE FUNCTION ebr_test.dir() RETURNS text LANGUAGE sql AS $$
  SELECT string_agg(employee_id || ' ' || name || ' ' || coalesce(phone, '<null>'), ' | ' ORDER BY employee_id) FROM app_directory $$;
SELECT ebr_test.eq(ebr_test.dir(), '100 Steven King 515.123.4567 | 101 Neena Kochhar 515.123.4568 | 145 John Russell 011.44.1344.429268 | 146 Karen Partners 011.44.1344.467268 | 200 Jennifer Whalen 515.123.4444', 'step 01 directory');
SELECT ebr_test.eq(phone_of(145), '011.44.1344.429268', 'step 01 phone_of(145)');
\echo === STEP 02: create the new edition and give the application role USE on it
CALL ebr.create_edition('post_upgrade', 'ora$base');
CALL ebr.grant_use('post_upgrade', 'regress_ebr_app');
SELECT edition_name, parent_edition_name, usable FROM ebr.editions ORDER BY edition_name;
\echo === STEP 03: add the new columns (non-editioned; old editioning view and code unaffected)
ALTER TABLE employees_ ADD COLUMN country_code varchar(5), ADD COLUMN phone_number_within_country varchar(20);
CREATE FUNCTION ebr_test.raw() RETURNS text LANGUAGE sql AS $$
  SELECT string_agg(concat_ws(' ', employee_id, phone_number, country_code, phone_number_within_country), ' | ' ORDER BY employee_id) FROM ebr_app.employees_ $$;
SELECT ebr_test.eq(ebr_test.dir(), '100 Steven King 515.123.4567 | 101 Neena Kochhar 515.123.4568 | 145 John Russell 011.44.1344.429268 | 146 Karen Partners 011.44.1344.467268 | 200 Jennifer Whalen 515.123.4444', 'step 03 old application unaffected');
SELECT object_name, object_type, edition_name, status FROM ebr.objects_ae WHERE owner = 'ebr_app' ORDER BY 1, 3;
\echo === STEP 04: in POST_UPGRADE, redefine the editioning view and the application code
CALL ebr.set_edition('post_upgrade');
CALL ebr.create_editioning_view($$CREATE OR REPLACE VIEW employees AS SELECT employee_id, first_name, last_name, country_code, phone_number_within_country FROM employees_$$);
SELECT object_name, object_type, edition_name, status FROM ebr.objects_ae WHERE owner = 'ebr_app' AND edition_name = 'post_upgrade' ORDER BY 1;
CREATE PROCEDURE add_employee(p_id int, p_first text, p_last text, p_cc text, p_phone text) LANGUAGE plpgsql AS $$
BEGIN INSERT INTO employees (employee_id, first_name, last_name, country_code, phone_number_within_country) VALUES (p_id, p_first, p_last, p_cc, p_phone); END $$;
CREATE OR REPLACE FUNCTION phone_of(p_id int) RETURNS text LANGUAGE plpgsql AS $$
DECLARE r text; BEGIN SELECT country_code || ' ' || phone_number_within_country INTO r FROM employees WHERE employee_id = p_id; RETURN r; END $$;
CREATE OR REPLACE VIEW app_directory AS SELECT employee_id, first_name || ' ' || last_name AS name, country_code || ' ' || phone_number_within_country AS phone FROM employees;
SELECT object_name, object_type, edition_name, status FROM ebr.objects_ae WHERE owner = 'ebr_app' ORDER BY 1, 3, 2;
SELECT ebr_test.eq(ebr_test.dir(), '100 Steven King <null> | 101 Neena Kochhar <null> | 145 John Russell <null> | 146 Karen Partners <null> | 200 Jennifer Whalen <null>', 'step 04 new code, new columns still empty (Oracle prints a blank)');
\echo === STEP 05: forward and reverse crossedition triggers (created disabled, then enabled)
CREATE FUNCTION employees_fwd_fn() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF NEW.phone_number LIKE '011.%' THEN
    NEW.country_code := '+' || split_part(NEW.phone_number, '.', 2);
    NEW.phone_number_within_country := substr(NEW.phone_number, length('011.' || split_part(NEW.phone_number, '.', 2) || '.') + 1);
  ELSE
    NEW.country_code := '+1';
    NEW.phone_number_within_country := NEW.phone_number;
  END IF;
  RETURN NEW;
END $$;
CREATE FUNCTION employees_rev_fn() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF NEW.country_code = '+1' THEN
    NEW.phone_number := NEW.phone_number_within_country;
  ELSE
    NEW.phone_number := '011.' || ltrim(NEW.country_code, '+') || '.' || NEW.phone_number_within_country;
  END IF;
  RETURN NEW;
END $$;
CALL ebr.create_crossedition_trigger('forward', $$CREATE TRIGGER employees_fwd_xed BEFORE INSERT OR UPDATE ON employees_ FOR EACH ROW EXECUTE FUNCTION employees_fwd_fn()$$, disabled => true);
CALL ebr.create_crossedition_trigger('reverse', $$CREATE TRIGGER employees_rev_xed BEFORE INSERT OR UPDATE ON employees_ FOR EACH ROW EXECUTE FUNCTION employees_rev_fn()$$, disabled => true);
SELECT trigger_name, crossedition, status FROM ebr.triggers_ae ORDER BY 1;
CALL ebr.set_trigger_enabled('employees_fwd_xed', 'employees_', true);
CALL ebr.set_trigger_enabled('employees_rev_xed', 'employees_', true);
SELECT trigger_name, crossedition, status FROM ebr.triggers_ae ORDER BY 1;
\echo === STEP 06: apply the forward trigger to the pre-existing rows
CALL ebr.apply_crossedition_trigger('employees_', 'employees_fwd_xed');
SELECT ebr_test.eq(ebr_test.raw(), '100 515.123.4567 +1 515.123.4567 | 101 515.123.4568 +1 515.123.4568 | 145 011.44.1344.429268 +44 1344.429268 | 146 011.44.1344.467268 +44 1344.467268 | 200 515.123.4444 +1 515.123.4444', 'step 06 rows transformed');
\echo === STEP 07: both editions read the same rows through their own editioning view and code
CALL ebr.set_edition('ora$base');
SELECT ebr_test.eq(ebr_test.dir(), '100 Steven King 515.123.4567 | 101 Neena Kochhar 515.123.4568 | 145 John Russell 011.44.1344.429268 | 146 Karen Partners 011.44.1344.467268 | 200 Jennifer Whalen 515.123.4444', 'step 07 ORA$BASE directory');
SELECT ebr_test.eq(phone_of(145), '011.44.1344.429268', 'step 07 ORA$BASE phone_of(145)');
CALL ebr.set_edition('post_upgrade');
SELECT ebr_test.eq(ebr_test.dir(), '100 Steven King +1 515.123.4567 | 101 Neena Kochhar +1 515.123.4568 | 145 John Russell +44 1344.429268 | 146 Karen Partners +44 1344.467268 | 200 Jennifer Whalen +1 515.123.4444', 'step 07 POST_UPGRADE directory');
SELECT ebr_test.eq(phone_of(145), '+44 1344.429268', 'step 07 POST_UPGRADE phone_of(145)');
\echo === STEP 08: concurrent writes: this session (ORA$BASE, old code) keeps its transaction open,
\echo ===          a second session (dblink) in POST_UPGRADE uses the new code and commits meanwhile
CALL ebr.set_edition('ora$base');
BEGIN;
CALL add_employee(300, 'Olga', 'Oldapp', '011.91.80.12345678');
CALL add_employee(301, 'Omar', 'Oldapp', '515.555.0100');
SELECT dblink_connect('writer', 'dbname=' || current_database() || ' port=' || current_setting('port') || ' user=postgres');
SELECT dblink_exec('writer', $$CALL ebr.set_edition('post_upgrade')$$);
SELECT * FROM dblink('writer', $$SELECT ebr.sys_context('USERENV', 'SESSION_EDITION_NAME')$$) AS s(second_session_edition text);
SELECT dblink_exec('writer', $$CALL add_employee(400, 'Newton', 'Isaac', '+44', '1632.960000')$$);
SELECT dblink_exec('writer', $$CALL add_employee(401, 'Nora', 'Local', '+1', '650.555.0199')$$);
SELECT * FROM dblink('writer', $$SELECT ebr_test.dir()$$) AS s(second_session_directory text);
SELECT ebr_test.eq((SELECT * FROM dblink('writer', $$SELECT ebr_test.dir()$$) AS s(d text)),
  '100 Steven King +1 515.123.4567 | 101 Neena Kochhar +1 515.123.4568 | 145 John Russell +44 1344.429268 | 146 Karen Partners +44 1344.467268 | 200 Jennifer Whalen +1 515.123.4444 | 400 Newton Isaac +44 1632.960000 | 401 Nora Local +1 650.555.0199',
  'step 08c second session sees its rows, not the uncommitted ones');
SELECT dblink_disconnect('writer');
COMMIT;
\echo === STEP 09: raw table: old-edition rows got the new columns (forward), new-edition rows got PHONE_NUMBER (reverse)
SELECT ebr_test.eq(ebr_test.raw(), '100 515.123.4567 +1 515.123.4567 | 101 515.123.4568 +1 515.123.4568 | 145 011.44.1344.429268 +44 1344.429268 | 146 011.44.1344.467268 +44 1344.467268 | 200 515.123.4444 +1 515.123.4444 | 300 011.91.80.12345678 +91 80.12345678 | 301 515.555.0100 +1 515.555.0100 | 400 011.44.1632.960000 +44 1632.960000 | 401 650.555.0199 +1 650.555.0199', 'step 09 raw table');
\echo === STEP 10: updates from each edition reach the columns of the other edition
CALL ebr.set_edition('ora$base');
UPDATE employees SET phone_number = '011.33.1.23456789' WHERE employee_id = 100;
UPDATE employees SET last_name = 'Kochhar-Updated' WHERE employee_id = 101;
CALL ebr.set_edition('post_upgrade');
UPDATE employees SET country_code = '+91', phone_number_within_country = '80.4000.1234' WHERE employee_id = 200;
UPDATE employees SET first_name = 'Johnny' WHERE employee_id = 145;
DELETE FROM employees WHERE employee_id = 301;
SELECT ebr_test.eq(ebr_test.raw(), '100 011.33.1.23456789 +33 1.23456789 | 101 515.123.4568 +1 515.123.4568 | 145 011.44.1344.429268 +44 1344.429268 | 146 011.44.1344.467268 +44 1344.467268 | 200 011.91.80.4000.1234 +91 80.4000.1234 | 300 011.91.80.12345678 +91 80.12345678 | 400 011.44.1632.960000 +44 1632.960000 | 401 650.555.0199 +1 650.555.0199', 'step 10 raw table');
CALL ebr.set_edition('ora$base');
SELECT ebr_test.eq(ebr_test.dir(), '100 Steven King 011.33.1.23456789 | 101 Neena Kochhar-Updated 515.123.4568 | 145 Johnny Russell 011.44.1344.429268 | 146 Karen Partners 011.44.1344.467268 | 200 Jennifer Whalen 011.91.80.4000.1234 | 300 Olga Oldapp 011.91.80.12345678 | 400 Newton Isaac 011.44.1632.960000 | 401 Nora Local 650.555.0199', 'step 10 ORA$BASE directory');
CALL ebr.set_edition('post_upgrade');
SELECT ebr_test.eq(ebr_test.dir(), '100 Steven King +33 1.23456789 | 101 Neena Kochhar-Updated +1 515.123.4568 | 145 Johnny Russell +44 1344.429268 | 146 Karen Partners +44 1344.467268 | 200 Jennifer Whalen +91 80.4000.1234 | 300 Olga Oldapp +91 80.12345678 | 400 Newton Isaac +44 1632.960000 | 401 Nora Local +1 650.555.0199', 'step 10 POST_UPGRADE directory');
\echo === STEP 11: switch the database default edition; new sessions start in POST_UPGRADE
CALL ebr.set_default_edition('post_upgrade');
SELECT ebr.default_edition();
SELECT dblink_connect('fresh', 'dbname=' || current_database() || ' port=' || current_setting('port') || ' user=postgres');
SELECT ebr_test.eq((SELECT * FROM dblink('fresh', $$SELECT ebr.sys_context('USERENV', 'CURRENT_EDITION_NAME')$$) AS s(e text)), 'POST_UPGRADE', 'step 11 a new session starts in POST_UPGRADE');
SELECT ebr_test.eq((SELECT * FROM dblink('fresh', $$SELECT phone_of(146)$$) AS s(p text)), '+44 1344.467268', 'step 11 phone_of(146) in the new session');
SELECT dblink_disconnect('fresh');
SET ROLE regress_ebr_app;
SELECT ebr_test.err($$CALL ebr.set_edition('ora$base')$$, '42501', 'step 11 the application role may no longer use ORA$BASE (ORA-38802)', 'permission denied to use edition');
RESET ROLE;
\echo === STEP 12: retire the old edition: drop the crossedition triggers, drop ORA$BASE
CALL ebr.drop_trigger('employees_fwd_xed', 'employees_');
CALL ebr.drop_trigger('employees_rev_xed', 'employees_');
CALL ebr.drop_edition('ora$base', cascade => true);
SELECT edition_name, parent_edition_name, usable FROM ebr.editions ORDER BY edition_name;
SELECT object_name, object_type, edition_name, status FROM ebr.objects_ae WHERE owner = 'ebr_app' ORDER BY 1, 3, 2;
\echo === STEP 13: drop the old column; the application keeps working
\echo ===          (PostgreSQL needs CASCADE: the retired ORA$BASE views that use the column are dropped, where Oracle marks them INVALID)
ALTER TABLE employees_ DROP COLUMN phone_number CASCADE;
SELECT object_name, object_type, edition_name, status FROM ebr.objects_ae WHERE owner = 'ebr_app' ORDER BY 1, 3, 2;
CALL add_employee(500, 'Final', 'Check', '+49', '30.1234567');
SELECT ebr_test.eq(ebr_test.dir(), '100 Steven King +33 1.23456789 | 101 Neena Kochhar-Updated +1 515.123.4568 | 145 Johnny Russell +44 1344.429268 | 146 Karen Partners +44 1344.467268 | 200 Jennifer Whalen +91 80.4000.1234 | 300 Olga Oldapp +91 80.12345678 | 400 Newton Isaac +44 1632.960000 | 401 Nora Local +1 650.555.0199 | 500 Final Check +49 30.1234567', 'step 13 directory');
SELECT ebr_test.eq(phone_of(500), '+49 30.1234567', 'step 13 phone_of(500)');
SELECT ebr_test.eq((SELECT string_agg(concat_ws(' ', employee_id, country_code, phone_number_within_country), ' | ' ORDER BY employee_id) FROM employees_),
  '100 +33 1.23456789 | 101 +1 515.123.4568 | 145 +44 1344.429268 | 146 +44 1344.467268 | 200 +91 80.4000.1234 | 300 +91 80.12345678 | 400 +44 1632.960000 | 401 +1 650.555.0199 | 500 +49 30.1234567', 'step 13 raw table');
RESET search_path;
