-- Run on the source and on the restored database; the two outputs must be identical.
\set ON_ERROR_STOP on
\pset footer off
SET client_min_messages = notice;
SELECT edition_name, parent_edition_name, usable, is_default FROM ebr.editions ORDER BY edition_id;
SELECT owner, object_name, object_type, arguments, edition_name, status FROM ebr.objects_ae ORDER BY 1, 2, 5, 3;
SELECT table_name, editioning_view, trigger_name, edition_name, crossedition, status FROM ebr.triggers_ae ORDER BY 1, 3, 4;
SELECT owner, view_name, table_name, edition_name, read_only FROM ebr.editioning_views_ae ORDER BY 1, 2, 4;
SELECT table_name, trigger_name, edition_name, referenced_trigger_name, ordering_type FROM ebr.trigger_ordering ORDER BY 1, 2, 3, 4;
SELECT trigger_name, edition_name, physical_name FROM ebr.triggers_ae WHERE trigger_name = 'aaa_mark' ORDER BY 2;
SELECT owner, object_name, object_type, arguments, table_name FROM ebr.noneditionable_objects ORDER BY 1, 2;
SELECT * FROM ebr.use_grant ORDER BY 1, 2;
SELECT ebr.search_path_for('v3');
-- behaviour: triggers fire per edition, markers still hide, views bound to the right versions
CALL ebr.set_edition('v2');
SELECT id, phone, tag FROM dir ORDER BY id;
DO $$ BEGIN PERFORM gone(); RAISE EXCEPTION 'gone() should not exist in v2'; EXCEPTION WHEN undefined_function THEN RAISE NOTICE 'gone() is non-existent in v2'; END $$;
BEGIN;
INSERT INTO emp (id, cc, local) VALUES (10, '+44', 'abc');   -- emp_up (row trigger on the editioning view) upper-cases local
SELECT id, phone, cc, local FROM emp_ WHERE id = 10;
SELECT msg FROM log_ WHERE msg LIKE '% 10';
ROLLBACK;
CALL ebr.set_edition('v3');
SELECT shared_f() AS noneditionable_in_v3;
SELECT id, phone, tag FROM dir ORDER BY id;
BEGIN;
INSERT INTO part_ (id) VALUES (1), (11);
SELECT * FROM part_ ORDER BY id;
ALTER TABLE part2 ENABLE TRIGGER part_tr;
INSERT INTO part_ (id) VALUES (12);
SELECT * FROM part_ WHERE id = 12;
SELECT agg_total(id) FROM part_;
ROLLBACK;
DO $$
DECLARE
  failed boolean := false;
  state text;
BEGIN
  BEGIN
    CALL ebr.set_edition('ora$base');
  EXCEPTION WHEN OTHERS THEN
    failed := true;
    GET STACKED DIAGNOSTICS state = RETURNED_SQLSTATE;
    IF state <> '55000' THEN
      RAISE EXCEPTION 'unexpected error switching to retired ora$base: % (%)', SQLERRM, state;
    END IF;
    RAISE NOTICE 'ora$base: %', SQLERRM;
  END;
  IF NOT failed THEN
    RAISE EXCEPTION 'ora$base should be retired';
  END IF;
END $$;
