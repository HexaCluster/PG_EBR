# pg_ebr

**Oracle Edition-Based Redefinition (EBR) for PostgreSQL, as an extension.**

pg_ebr lets several versions of an application's database code (views, functions, procedures, types and triggers) live side by side in one database. Each session chooses its *edition*. Tables stay shared, and crossedition triggers keep old and new column layouts in step while both application versions run. This is the Oracle technique for online application upgrades, and pg_ebr brings it to PostgreSQL:

- no changes to PostgreSQL source code; only hooks and extension APIs that PostgreSQL already provides;
- a C library (`pg_ebr.so`) that holds all of the logic: the per-row hot path, the hooks, and every function and procedure of the editioning logic (the SQL install script only creates tables, views, policies and the C declarations);
- standard `CREATE EXTENSION pg_ebr`.

> **Status:** version 1.0.0, first public release. The known problems are listed in the [ChangeLog](ChangeLog): test it with your application before using it in production. Built and tested on PostgreSQL 18 and 19 (18.7 and 19.0). The Oracle reference behaviour was verified on Oracle Database 23ai Free.

## Why

Oracle applications that use EBR depend on editions for zero-downtime releases: the new release is installed beside the running one, both run at the same time, and sessions move over when ready. PostgreSQL has no editions. pg_ebr provides the same model so that such applications, and the teams that run them, can keep working the same way after a migration to PostgreSQL.

## What it does

| Oracle EBR | pg_ebr |
|---|---|
| Editions (`ORA$BASE` and a chain of children) | `ora$base` installed as the root; `CALL ebr.create_edition('v2')` |
| `ALTER SESSION SET EDITION` | `CALL ebr.set_edition('v2')` |
| `ALTER DATABASE DEFAULT EDITION` | `CALL ebr.set_default_edition('v2')` (also per role) |
| `GRANT USE ON EDITION` | `CALL ebr.grant_use('v2', 'app_role')` |
| `ALTER USER ... ENABLE EDITIONS` | `CALL ebr.enable_editions('app')` |
| `CREATE OR REPLACE VIEW / FUNCTION / PROCEDURE / TYPE` in an edition | The same native statement. It lands in the session's edition; other editions are untouched |
| Inheritance of unchanged objects | Automatic: an edition sees its own objects first, then its parent's |
| `DROP` in one edition (NON-EXISTENT) | Native `DROP` or `CALL ebr.drop_object(...)`. The object disappears in that edition only |
| Editioned triggers | Native `CREATE TRIGGER`. Each edition fires its own versions |
| `CREATE EDITIONING VIEW` | `CALL ebr.create_editioning_view($$CREATE VIEW ...$$)` |
| Triggers on an editioning view | Native `CREATE TRIGGER ... ON <view> FOR EACH ROW`. Fires only for DML through the view and sees the view's columns |
| Forward / reverse crossedition triggers | `CALL ebr.create_crossedition_trigger('forward', $$CREATE TRIGGER ...$$)` |
| `FOLLOWS` / `PRECEDES` | `CALL ebr.create_trigger($$CREATE TRIGGER ...$$, follows => 'other')`; crossedition: `follows =>` (forward) or `precedes =>` (reverse) on `create_crossedition_trigger` |
| `CREATE NONEDITIONABLE FUNCTION / PROCEDURE / VIEW / TYPE / TRIGGER` | `CALL ebr.create_noneditionable($$CREATE FUNCTION ...$$)`: one object for every edition |
| `ALTER ... EDITIONABLE / NONEDITIONABLE` | `CALL ebr.alter_editionable('function', 'f()', false)`, before the schema is enabled (ORA-38825 after) |
| `DBMS_SQL.PARSE(... apply_crossedition_trigger)` | `CALL ebr.apply_crossedition_trigger('table', 'trigger' [, batch_size => n])` |
| `DROP EDITION` (leaf), retire the root | `CALL ebr.drop_edition('v2' [, cascade => true])` |
| `DBA_EDITIONS`, `DBA_OBJECTS_AE`, `DBA_EDITIONING_VIEWS`, `DBA_TRIGGER_ORDERING`, `SYS_CONTEXT` | `ebr.editions`, `ebr.objects_ae`, `ebr.objects`, `ebr.noneditionable_objects`, `ebr.triggers_ae`, `ebr.trigger_ordering`, `ebr.editioning_views`, `ebr.sys_context()` |

How it works, in one paragraph:
- **Editions:** each edition is a layer of schemas (`app$v2` on top of `app`), and a session's edition is its `search_path`.
- **Native DDL:** event triggers give native DDL the EBR behaviour. Objects are placed in the right edition, other editions' copies are protected, drops apply per edition, and views that depend on a redefined object are rebound.
- **Triggers:** trigger versions on the shared tables decide whether they fire through a `WHEN` condition, evaluated by the C library from a cached copy of the registry.
- **Hooks:** two existing PostgreSQL hooks let native statements use the logical trigger names, copy inherited objects into the edition on `ALTER` / `GRANT`, and make schema-qualified names follow the edition. Cached plans are refreshed when a new version appears.

See [Design.md](Design.md) for the full design.

## Requirements

- PostgreSQL 18 or 19 (developed on 18, tested on 18.7 and 19.0). No version-specific features beyond PostgreSQL 14 are used intentionally, but older versions are not tested yet.
- Superuser to install, because event triggers can only be created by a superuser.
- A server where custom C extensions can be installed. Managed services (RDS, Cloud SQL, Azure) do not allow this today, so pg_ebr is for self-managed PostgreSQL.
- Development and tests: `pg_config` and the server development headers (PGXS), and the `dblink` contrib extension for the concurrency test.

## Install

```sh
cd extension
make                 # builds pg_ebr.so and assembles sql/pg_ebr--1.0.0.sql from src/*.sql
sudo make install
```

Load the library in every session, then restart PostgreSQL:

```
# postgresql.conf
shared_preload_libraries = 'pg_ebr'
```

(Per database or role, `session_preload_libraries = 'pg_ebr'` works too.)

```sql
CREATE EXTENSION pg_ebr;
```

### What the C library does

- **Trigger dispatch.** Every editioned trigger checks, per row, whether it belongs to the session's edition. pg_ebr does this from an in-memory cache: about 0.02 microseconds per row and trigger version on bulk inserts, and 0.6 on single-row statements.
- **Trigger context that cannot be faked.** The context of crossedition triggers and of a backfill is held inside the library, so a session cannot switch triggers off with a setting.
- **Editioning logic in C.** Editions (create, drop, retire, enable schemas, `set_edition`, defaults, USE grants, `sys_context`), editioned objects (markers, actualize, per-edition drop, dependency rules, privileges, re-binding of dependents), editioned and crossedition triggers, editioning views, the event triggers, restore, the row-level security helpers and the tools are C functions and procedures. No PL/pgSQL or SQL function bodies remain. Fixed queries keep a prepared plan per call site.
- **Hooks** (two existing PostgreSQL hooks, on by default, `ebr.hooks`):
  - `DROP TRIGGER t ON tab` and `ALTER TABLE tab ENABLE / DISABLE TRIGGER t` work with the trigger's own name, for the session's edition.
  - `ALTER FUNCTION`, `ALTER VIEW`, `COMMENT ON`, `OWNER TO` and `GRANT` / `REVOKE` on an object inherited from a parent edition first give the current edition its own copy, as Oracle does.
  - `GRANT` / `REVOKE ... ON ALL TABLES | FUNCTIONS | PROCEDURES | ROUTINES IN SCHEMA app` act on the objects that the current edition sees. An inherited object is copied only when the statement changes its privileges.
  - Schema-qualified references (`app.get_phone()`, `app.employees`, `CALL app.add_employee(...)`) resolve to the session's edition, as in Oracle.

`SET ebr.hooks = off` (superuser) switches the hooks off. The event triggers underneath then refuse changes to inherited objects instead of copying them, and schema-qualified names mean the root edition.

## Quick start: an online upgrade

```sql
-- 1. Enable editions for the application schema
CALL ebr.enable_editions('app');
CALL ebr.set_edition('ora$base');

-- 2. Today's application: the table is reached through an editioning view
CREATE TABLE employees_ (employee_id int PRIMARY KEY, first_name text, last_name text, phone_number text);
CALL ebr.create_editioning_view($$CREATE VIEW employees AS
    SELECT employee_id, first_name, last_name, phone_number FROM employees_$$);

-- 3. Prepare the new release in a new edition
CALL ebr.create_edition('post_upgrade');
ALTER TABLE employees_ ADD COLUMN country_code varchar(5),
                       ADD COLUMN phone_number_within_country varchar(20);   -- tables are shared
CALL ebr.set_edition('post_upgrade');
CALL ebr.create_editioning_view($$CREATE OR REPLACE VIEW employees AS
    SELECT employee_id, first_name, last_name, country_code, phone_number_within_country FROM employees_$$);
-- ... CREATE OR REPLACE the new versions of views, functions and procedures here ...

-- 4. Keep both layouts in step while both releases run, then backfill
CALL ebr.create_crossedition_trigger('forward', $$CREATE TRIGGER employees_fwd BEFORE INSERT OR UPDATE ON employees_
    FOR EACH ROW EXECUTE FUNCTION employees_fwd_fn()$$);
CALL ebr.create_crossedition_trigger('reverse', $$CREATE TRIGGER employees_rev BEFORE INSERT OR UPDATE ON employees_
    FOR EACH ROW EXECUTE FUNCTION employees_rev_fn()$$);
CALL ebr.apply_crossedition_trigger('employees_', 'employees_fwd');

-- 5. Switch new sessions to the new release
CALL ebr.set_default_edition('post_upgrade');

-- 6. Retire the old release
CALL ebr.drop_trigger('employees_fwd', 'employees_');
CALL ebr.drop_trigger('employees_rev', 'employees_');
CALL ebr.drop_edition('ora$base');
```

This sequence is Oracle's classic EBR example (splitting a phone number column). The test suite replays it step by step, with two concurrent sessions in different editions, and checks every result against the rows Oracle printed.

### Writing edition-friendly code

- Schema-qualified references to functions, procedures and views follow the session's edition (with the hooks, the default). For types, refer to them without the schema prefix: a qualified type name means the root edition's version.
- Do not give editioned functions their own `SET search_path`: it fixes the edition they resolve names in.
- `SELECT * FROM ebr.lint();` lists code with qualified references and fixed `search_path` settings for review.
- Never backfill with a plain `UPDATE` from the new edition: it fires the reverse trigger. Use `ebr.apply_crossedition_trigger`.

## Testing

Each behaviour has a pg_regress test, written before the code it covers. Run as an OS user that is a PostgreSQL superuser with peer authentication:

```sh
bash scripts/build_and_test.sh                 # build, install, full suite, dump / restore test
                                               # (sessions load the library: session_preload_libraries)
bash scripts/build_and_test.sh 30_triggers     # one test
```

The shared test reset refuses to run outside `contrib_regression`.  For another
deliberate disposable database, explicitly set `pg_ebr.test_reset=on` in its
test session options; this is a test-only safeguard, not an extension setting.

**Continuous integration.** `.github/workflows/ci.yml` runs on every pull request and every push to `main`. For PostgreSQL 18 and for PostgreSQL 19 it installs that version, then runs the same `scripts/build_and_test.sh`: build, install, the full suite and the dump / restore test. A failing test fails the check. A second check, "Pull request targets main", fails for a pull request whose base is another branch, because merging it would not reach `main`.

| Test | Covers |
|---|---|
| `01` | The edition tree: root, children, one child per edition, names |
| `02` | Enabling a schema for editions, editionable types |
| `03` | Switching the session edition; the edition follows `search_path` |
| `04` | Database and role default editions, USE privilege |
| `05` | Dropping a leaf edition, retiring the root |
| `06` | Dictionary views and `ebr.sys_context` |
| `10` | Native DDL lands in the current edition; other editions are protected |
| `11` | Tables, sequences, indexes and materialized views stay shared |
| `12` | With the hooks off, the event triggers refuse changes to inherited objects |
| `13` | Drops per edition (non-existent markers) and re-creation |
| `14` | Explicit actualization of views, functions, procedures and types |
| `15` | Privileges carried over to a new version |
| `16` | Shared objects may not depend on editioned ones (ORA-38818) |
| `17` | NONEDITIONABLE objects: one object for every edition; flag fixed once the schema is enabled (ORA-38825) |
| `20` | Re-binding of dependent views and SQL-standard functions |
| `30` | Editioned triggers |
| `40` | Editioning views |
| `41` | Crossedition triggers and applying them to existing rows |
| `42` | Row triggers on editioning views: view columns, only for DML through the view, per edition |
| `43` | `FOLLOWS` / `PRECEDES`: firing order, Oracle's refusals (ORA-25022, ORA-25024, ORA-25025), per edition |
| `50` | The full Oracle upgrade scenario, replayed with concurrent sessions |
| `60` | Lint |
| `61` | Uninstall |
| `62` | Dispatch cache follows changes made by other sessions |
| `63` | Editioned DDL by an ordinary (non-superuser) schema owner; no tampering by other roles |
| `64` | Hooks: trigger DDL by name, implicit actualization |
| `65` | Hooks: schema-qualified names follow the edition |
| `66` | A session cannot switch triggers off through settings |
| `67` | Cached plans and other sessions pick up a new version or a drop in their edition |
| `68` | Security and robustness non-regression tests for the audited fixes |
| `75` | One function attached to a crossedition and a regular trigger by two sessions at once |
| `76` | Hooks: schema-qualified names stay in one edition while other sessions run DDL |
| `77` | Internal queries ignore functions and operators of the caller's `search_path` |
| `78` | The session keeps its edition in `SECURITY DEFINER` functions and referential actions |
| `79` | The dispatch caches the session's edition: cost per row, and every change it must follow |
| `80` | Applying a crossedition trigger declared `UPDATE OF` columns, or that does not fire on `UPDATE` |
| `81` | Applying in batches: skipped rows do not stop it, any orderable key type |
| `82` | Row triggers on editioning views: DML in `WITH` clauses, mixed with direct DML, and deeply nested statements |
| `83` | An object dropped in an edition, directly or by `CASCADE`, stays invisible there, also for the statements that name it |
| `84` | Edition selection from `search_path`, and references to layers outside the edition |
| `85` | Implicit actualization keeps the owner, and is refused to a user who does not own the source |
| `86` | The `search_path` pinned on a crossedition trigger function cannot be removed |
| `87` | A shared aggregate cannot use an editioned function |
| `88` | Actualization of range types |
| `89` | The registry changed by another session during a `REPEATABLE READ` transaction, or while the backend loads its cache |
| `90` | Partitioned tables: versions, partitions with a disabled trigger, editioning views and crossedition triggers |
| `91` | Aggregates: copies, redefined functions, qualified and window calls, drops |
| `92` | `GRANT` / `REVOKE ... ON ALL ... IN SCHEMA` in a child edition |
| `scripts/test_dump_restore.sh` | `pg_dump` then `pg_restore` into a new database; the restored database must behave identically |
| `scripts/test_pg_upgrade.sh` | `pg_upgrade` from one PostgreSQL version to another; the upgraded database must behave identically. Run by hand: it needs both versions installed |

A result becomes an expected output only after review, through `scripts/accept.sh <test>`.  The script can promote reviewed changed or new outputs, but refuses raw failures, connection errors and incomplete pg_regress runs.

Benchmark: `bench/trigger_dispatch.sql` (it also checks how many trigger bodies ran per row).

| Per row | Plain trigger | Editioned trigger | Edition check |
|---|---|---|---|
| Bulk insert | 0.44 µs | 0.45 to 0.47 µs | 0.02 to 0.03 µs |
| Bulk insert, 5 versions on the table | | | 0.32 µs |
| Single-row inserts | 2.76 µs | 3.34 µs | 0.57 µs |

Benchmark: `bench/editioning_logic.sql` (the editioning operations themselves). C compared with the earlier PL/pgSQL implementation, median of 3 runs:

| Operation | PL/pgSQL | C |
|---|---|---|
| `ebr.current_edition()` | 2.1 µs | 1.9 µs |
| `ebr.sys_context('USERENV', ...)` | 3.0 µs | 2.6 µs |
| `CALL ebr.set_edition(...)` | 361 µs | 121 µs |
| `CREATE FUNCTION` (new version in a child edition) | 575 µs | 400 µs |
| `CREATE VIEW` (new version in a child edition) | 567 µs | 489 µs |
| `create_edition` + `drop_edition` | 1,836 µs | 1,215 µs |
| Query with 3 schema-qualified editioned references | 5.4 µs | 5.2 µs |

## Backup and restore

```sh
pg_dump -Fc -d mydb -f mydb.dump
createdb --template=template0 newdb
# ebr.internal is a superuser-only restore switch; pipeline flags are backend-private.
PGOPTIONS='-c ebr.internal=on' pg_restore --single-transaction -d newdb mydb.dump
PGOPTIONS='-c ebr.internal=on' psql -d newdb -c 'CALL ebr.after_restore()'
```

### pg_upgrade

`pg_upgrade` keeps the registry, but not the OIDs of triggers and functions. Install pg_ebr for the new version, have `shared_preload_libraries = 'pg_ebr'` in the new cluster, and after the upgrade, before opening the database to the applications, run in each database that uses pg_ebr:

```sh
PGOPTIONS='-c ebr.internal=on' psql -d mydb -c 'CALL ebr.after_restore()'
```

Until then the crossedition triggers do not know their context and dropped objects are not recognized.

## Uninstall

```sql
CALL ebr.prepare_uninstall();   -- required for every DROP EXTENSION pg_ebr
DROP EXTENSION pg_ebr;          -- keeps the default edition's triggers as plain triggers
```

## Known limitations

The known problems of the current version are listed in the [ChangeLog](ChangeLog).

- Schema-qualified references follow the edition for functions, procedures and views; types and casts not yet.
- Not available on managed PostgreSQL services (custom C extensions required).
- Row triggers on editioning views cannot have `WHEN` conditions, be constraint triggers or use transition tables. Their function must be written in a procedural language: a function written in C, built-in ones such as `tsvector_update_trigger()` included, is refused.
- `FOLLOWS` / `PRECEDES` are fixed when the following trigger is created. If the target is later redefined with a different order in a child edition, redefine the follower there too.
- A NONEDITIONABLE object is replaced with its schema-qualified name from a child edition (`CREATE OR REPLACE FUNCTION app.f() ...`).
- Dropping a column that old-edition views still use needs `CASCADE`. Retire the old edition first.
- No packages, synonyms or libraries (PostgreSQL has no such objects).

[Design.md](Design.md) lists every limitation with its reason and workaround.

## Repository layout

| Path | Contents |
|---|---|
| `extension/` | `pg_ebr.control`, `Makefile` (PGXS), `pg_ebr.c` (dispatch and hooks), `ebr_common.c/.h` (shared helpers), `ebr_editions.c` (editions and sessions), `ebr_objects.c` (editioned objects and dependents), `ebr_triggers.c` (triggers and editioning views), `ebr_ddl.c` (event triggers, restore, security helpers, tools), `src/*.sql` (assembled into the install script) |
| `extension/test/` | pg_regress tests (`sql/`, `expected/`), shared test set-up (`reset.sql`), dump / restore scenario (`dump/`) |
| `scripts/` | `build_and_test.sh`, `accept.sh`, `test_dump_restore.sh`, `test_pg_upgrade.sh` |
| `bench/` | Benchmarks: trigger dispatch, editioning operations |
| `Design.md` | Design and implementation notes |

## [Authors](#authors)

- Avinash Vallapru
- Gilles Darold

## [License](#license)

This extension is free software distributed under the PostgreSQL
License.

    Copyright (c) 2026 Hexacluster Corp.

