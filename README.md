# pg_ebr

**Oracle Edition-Based Redefinition (EBR) for PostgreSQL, as an extension.**

pg_ebr lets several versions of an application's database code (views, functions, procedures, types and triggers) live side by side in one database. Each session chooses its *edition*. Tables stay shared, and crossedition triggers keep old and new column layouts in step while both application versions run. This is the Oracle technique for online application upgrades, and pg_ebr brings it to PostgreSQL:

- no changes to PostgreSQL source code and no new hooks;
- SQL and PL/pgSQL, with an optional C library for the per-row hot path;
- standard `CREATE EXTENSION pg_ebr`.

> **Status:** version 0.1.0, experimental. Built and tested on PostgreSQL 18.6. The Oracle reference behaviour was verified on Oracle Database 23ai Free.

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
| Forward / reverse crossedition triggers | `CALL ebr.create_crossedition_trigger('forward', $$CREATE TRIGGER ...$$)` |
| `DBMS_SQL.PARSE(... apply_crossedition_trigger)` | `CALL ebr.apply_crossedition_trigger('table', 'trigger' [, batch_size => n])` |
| `DROP EDITION` (leaf), retire the root | `CALL ebr.drop_edition('v2' [, cascade => true])` |
| `DBA_EDITIONS`, `DBA_OBJECTS_AE`, `DBA_EDITIONING_VIEWS`, `SYS_CONTEXT` | `ebr.editions`, `ebr.objects_ae`, `ebr.objects`, `ebr.triggers_ae`, `ebr.editioning_views`, `ebr.sys_context()` |

How it works, in one paragraph:
- **Editions:** each edition is a layer of schemas (`app$v2` on top of `app`), and a session's edition is its `search_path`.
- **Native DDL:** event triggers give native DDL the EBR behaviour. Objects are placed in the right edition, other editions' copies are protected, drops apply per edition, and views that depend on a redefined object are rebound.
- **Triggers:** trigger versions on the shared tables decide whether they fire through a `WHEN` condition.

See [Design.md](Design.md) for the full design.

## Requirements

- PostgreSQL 18 (developed and tested on 18.6). No version-specific features beyond PostgreSQL 14 are used intentionally, but older versions are not tested yet.
- Superuser to install, because event triggers can only be created by a superuser.
- Development and tests: `pg_config` and the server development headers (PGXS), and the `dblink` contrib extension for the concurrency test.

## Install

```sh
cd extension
make                 # assembles sql/pg_ebr--0.1.0.sql from src/*.sql
sudo make install
```

```sql
CREATE EXTENSION pg_ebr;
```

### Optional: native dispatch (recommended for write-heavy tables)

Every editioned trigger checks, per row, whether it belongs to the session's edition. The PL/pgSQL implementation of that check costs about 13 to 18 microseconds per row and trigger version. The optional C library `pg_ebr_native` does the same check from an in-memory cache, in about 0.05 microseconds (single-row statements: under 1). Its results are identical: the whole test suite runs with both implementations.

```sh
cd native && make && sudo make install
```

```sql
CALL ebr.set_native_dispatch(true);    -- false switches back to PL/pgSQL
```

It needs a server where custom C extensions can be installed, so on managed services the PL/pgSQL dispatch remains the fallback.

### Optional: native DDL and qualified names (hooks)

The same library carries two hooks that PostgreSQL already provides (ProcessUtility and post_parse_analyze). They are switched on per database or role:

```sql
ALTER DATABASE mydb SET session_preload_libraries = 'pg_ebr_native';
ALTER DATABASE mydb SET ebr.native_hooks = on;
```

With the hooks on:

- `DROP TRIGGER t ON tab` and `ALTER TABLE tab ENABLE / DISABLE TRIGGER t` work with the trigger's own name, for the session's edition.
- `ALTER FUNCTION`, `ALTER VIEW`, `COMMENT ON`, `OWNER TO` and `GRANT` / `REVOKE` on an object inherited from a parent edition first give the current edition its own copy, as Oracle does. Without the hooks, `ALTER` and `COMMENT` are refused with a hint.
- Schema-qualified references (`app.get_phone()`, `app.employees`, `CALL app.add_employee(...)`) resolve to the session's edition, as in Oracle. Without the hooks they always mean the root edition's version.

All decisions stay in pg_ebr's SQL. The hooks only route statements to it.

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

- Refer to editioned objects without a schema prefix (`phone_of(1)`, not `app.phone_of(1)`). A schema-qualified name always means the root edition's version.
- Do not give editioned functions their own `SET search_path`.
- `SELECT * FROM ebr.lint();` lists code that breaks either rule.
- Never backfill with a plain `UPDATE` from the new edition: it fires the reverse trigger. Use `ebr.apply_crossedition_trigger`.

## Testing

Each behaviour has a pg_regress test, written before the code it covers. Run as an OS user that is a PostgreSQL superuser with peer authentication:

```sh
bash scripts/build_and_test.sh                 # build, install, full suite, dump / restore test
bash scripts/build_and_test.sh 30_triggers     # one test
```

| Tests | Cover |
|---|---|
| `01` to `06` | Editions, enabling schemas, session and default edition, USE, drop and retire, dictionary |
| `10` to `16` | Editioned DDL, relocation of tables, protection of inherited objects, per-edition drops, actualization, privileges, editioned-dependency rule |
| `20` | Re-binding of dependent views and SQL-standard functions |
| `30` | Editioned triggers |
| `40`, `41` | Editioning views, crossedition triggers |
| `50` | The full Oracle upgrade scenario, replayed with concurrent sessions |
| `60`, `61` | Lint, uninstall |
| `62` | C dispatch, including cache invalidation across sessions |
| `66` | With the C dispatch, faked context settings cannot suppress triggers |
| `63` | Editioned DDL by an ordinary (non-superuser) schema owner; no tampering by other roles |
| `64`, `65` | Hooks: native trigger DDL, implicit actualization, schema-qualified names |
| `scripts/test_dump_restore.sh` | `pg_dump` then `pg_restore` into a new database; the restored database must behave identically |

A result becomes an expected output only after review, through `scripts/accept.sh <test>`. That script refuses any result containing a failure.

`build_and_test.sh` runs the suite three times: with the PL/pgSQL dispatch, with the C dispatch, and with the C dispatch plus the hooks on in every session.

| Benchmark | What it measures |
|---|---|
| `bench/trigger_dispatch.sql` | PL/pgSQL dispatch against a plain trigger |
| `bench/trigger_dispatch_native.sql` | PL/pgSQL against C dispatch; also checks that the expected number of trigger bodies ran per row |

| Edition check, per row and trigger version | PL/pgSQL | C |
|---|---|---|
| Bulk insert | 11.9 to 17.5 µs | 0.02 µs |
| Bulk insert, 5 versions on the table | 76 to 81 µs | 0.33 µs |
| Single-row inserts | 16.7 to 18.4 µs | 0.53 µs |

## Backup and restore

```sh
pg_dump -Fc -d mydb -f mydb.dump
createdb newdb
PGOPTIONS='-c ebr.internal=on' pg_restore -d newdb mydb.dump
psql -d newdb -c 'CALL ebr.after_restore()'
```

## Uninstall

```sql
CALL ebr.prepare_uninstall();   -- keeps the default edition's triggers as plain triggers
DROP EXTENSION pg_ebr;
```

## Known limitations

- Without the hooks, schema-qualified references to editioned objects always mean the root edition's version. With the hooks, functions, procedures and views follow the edition; types and casts do not yet.
- Security, without the C library: pg_ebr passes trigger context through custom settings that any session can set, so a user allowed to run DML could suppress editioned triggers. With the C dispatch (`ebr.set_native_dispatch(true)`) that context lives in the library and the settings are ignored. Use the C dispatch wherever editioned triggers enforce anything.
- Row-level triggers on editioning views are not supported (PostgreSQL does not allow them on views). Statement-level triggers are.
- No `FOLLOWS` / `PRECEDES` trigger clauses, and no per-object `NONEDITIONABLE`.
- Without the hooks, `ALTER` and `COMMENT` on an inherited object are refused with a hint (use `CALL ebr.actualize(...)` first), and `GRANT` on an inherited object changes the parent's version.
- Dropping a column that old-edition views still use needs `CASCADE`. Retire the old edition first.
- No packages, synonyms or libraries (PostgreSQL has no such objects).
- Managed PostgreSQL services: installing needs a way to load an SQL-only extension (for example pg_tle) and a role allowed to create event triggers. Not yet tested.

[Design.md](Design.md) lists every limitation with its reason and workaround.

## Repository layout

| Path | Contents |
|---|---|
| `extension/` | `pg_ebr.control`, `Makefile` (PGXS), `src/*.sql` (assembled into the install script) |
| `extension/test/` | pg_regress tests (`sql/`, `expected/`), shared test set-up (`reset.sql`), dump / restore scenario (`dump/`) |
| `native/` | Optional C library `pg_ebr_native` (fast trigger dispatch, hooks) |
| `scripts/` | `build_and_test.sh`, `accept.sh`, `test_dump_restore.sh` |
| `bench/` | Trigger dispatch benchmarks |
| `Design.md` | Design and implementation notes |
