# pg_ebr design

This document explains how Oracle Edition-Based Redefinition (EBR) is mapped onto PostgreSQL, why each design choice was made, and how the extension is built and tested. Identifiers used in code comments are defined here:
- **D-nn**: design decisions;
- **R-nn**: Oracle behaviour rules;
- **L-nn**: limitations;
- capability IDs such as **ED-01**, used in test headers.

## 1. The constraint

PostgreSQL has no editions, and pg_ebr may not change PostgreSQL's source code or add hooks. Everything is therefore built from stock features:
- schemas and `search_path`;
- event triggers (`ddl_command_start`, `ddl_command_end`, `sql_drop`);
- ordinary triggers with `WHEN` conditions;
- functions' `SET` clauses;
- the catalog functions (`pg_get_viewdef`, `pg_get_functiondef`, `pg_get_triggerdef`).

The extension is a C library (`pg_ebr.so`) that holds all of its logic: the per-row hot path, the hooks and every function and procedure (D-027, D-029). The SQL install script creates only tables, views, row-level security policies and the `LANGUAGE c` declarations. It uses existing PostgreSQL hooks and APIs only; nothing changes PostgreSQL core. Custom C extensions are required, so managed PostgreSQL services are out of scope.

Before the design was fixed, two things were established by experiment:

1. **Oracle's real behaviour.** It was checked on Oracle Database 23ai Free (Release 23.26.3) with 13 re-runnable experiments, not taken from the documentation alone. The result is the 36 rules in section 9. Ten places where Oracle behaved differently from its documentation were recorded.
2. **PostgreSQL's behaviour.** A probe script confirmed the mechanisms pg_ebr relies on:
   - an unqualified `CREATE OR REPLACE` creates the object in the first `search_path` schema, even when the name exists further down;
   - PL/pgSQL re-resolves names when `search_path` changes;
   - views bind to object OIDs when they are created;
   - a trigger `WHEN` clause may call a function;
   - `ddl_command_end` may run DDL, and `sql_drop` may abort a drop.

## 2. Model: an edition is a layer of schemas

For every schema `S` enabled for editions:
- the root edition's layer is `S` itself;
- edition `E`'s layer is the schema `S$E` (D-002, D-004).

Tables and other non-editioned objects always live in `S`.

```
session in v3   ->  search_path = app$v3, app$v2, app, ...
session in v2   ->  search_path = app$v2, app, ...
session in root ->  search_path = app, ...

app$v3   get_phone() v3
app$v2   employees (view) v2, get_phone() v2
app      employees (view), get_phone(), report()     <- root edition objects
         employees_ (table), sequences, indexes      <- shared, not editioned
```

- **Inheritance:** an object is *actual* in the edition whose layer holds it and *inherited* by every edition below it. Name resolution takes the first match, so a session in v3 gets `get_phone()` v3, the employees view from v2, and `report()` from the root. This is exactly Oracle's rule R-10 for unqualified names.
- **Session edition:** `ebr.set_edition('v3')` writes that `search_path` for every enabled schema, home schema first, and keeps entries that pg_ebr does not manage (such as `public`) at the end.
- **Current edition:** `ebr.current_edition()` is always derived from `search_path`, never stored separately (D-003). The edition the session reports and the objects it actually uses therefore cannot disagree, even after a manual `SET search_path`. The user who issued the statement needs USE on the edition; running a `SECURITY DEFINER` function or a referential action under another owner does not change it (D-035).
- **Late binding:** PL/pgSQL and string-bodied SQL functions resolve names when they run. An inherited function running in v3 therefore calls the v3 versions of whatever it uses, as Oracle does.
- **Root layer:** keeping the root edition's objects in `S` itself means enabling editions on an existing (for example migrated) schema moves nothing and breaks no existing reference. In plain PostgreSQL a schema-qualified name (`app.get_phone()`) would then always mean the root version. The post_parse_analyze hook (section 7b) makes such references follow the session's edition for functions, procedures and views; for types it remains limitation L-01.

## 3. Statements

Oracle-only statements have no PostgreSQL keyword and cannot be added without parser hooks, so they become procedures in schema `ebr` (D-005). Everything PostgreSQL already has a statement for stays native and gets EBR behaviour from event triggers. Where Oracle adds a keyword to an existing statement (`EDITIONING`, `FORWARD CROSSEDITION`), the native statement is passed to a wrapper (D-011):

```sql
CALL ebr.create_editioning_view($$CREATE OR REPLACE VIEW e AS SELECT a, b AS c FROM t$$);
CALL ebr.create_crossedition_trigger('forward', $$CREATE TRIGGER x BEFORE INSERT OR UPDATE ON t
     FOR EACH ROW EXECUTE FUNCTION x_fn()$$ [, disabled => true]);
```

| Oracle | pg_ebr |
|---|---|
| `CREATE EDITION e [AS CHILD OF p]` | `CALL ebr.create_edition('e' [, 'p'])` |
| `DROP EDITION e [CASCADE]` | `CALL ebr.drop_edition('e' [, cascade => true])` |
| `ALTER USER s ENABLE EDITIONS [FOR types] [FORCE]` | `CALL ebr.enable_editions('s' [, types => ARRAY[...]] [, force => true])` |
| `ALTER SESSION SET EDITION = e` | `CALL ebr.set_edition('e' [, home => 'schema'])` |
| `ALTER DATABASE DEFAULT EDITION = e` | `CALL ebr.set_default_edition('e' [, role => 'r'])` |
| `GRANT / REVOKE USE ON EDITION e` | `CALL ebr.grant_use('e', 'r')`, `CALL ebr.revoke_use('e', 'r')` |
| `CREATE / DROP ANY EDITION` privilege | `CALL ebr.grant_admin('r')` |
| `ALTER ... COMPILE` (actualize) | `CALL ebr.actualize('view' / 'function' / 'procedure' / 'type', 'name')` |
| `DROP` of an inherited object | `CALL ebr.drop_object(kind, name)` |
| `DROP TRIGGER t` | `CALL ebr.drop_trigger('t', 'table')` |
| `ALTER TRIGGER t ENABLE / DISABLE` | `CALL ebr.set_trigger_enabled('t', 'table', true / false)` |
| `ALTER VIEW e READ ONLY / READ WRITE` | `CALL ebr.set_editioning_view_read_only('e', true / false)` |
| Apply a forward trigger | `CALL ebr.apply_crossedition_trigger('table', 'trigger' [, batch_size => n])` |
| `SYS_CONTEXT('USERENV', ...)` | `ebr.sys_context('USERENV', ...)` |
| Service edition / connection edition | `SELECT ebr.search_path_for('e')`, for `options=-c search_path=...` |

## 4. The event trigger pipeline

| Event | Work |
|---|---|
| `ddl_command_start` | Snapshot of the objects in all child layers (to tell new objects from replaced ones, and to catch `ALTER ... SET SCHEMA`). For `CREATE` statements, lift the current edition's marker that the created object replaces (section 5). |
| `ddl_command_end` | For each object the statement created or changed: |
| | **Editioned object outside the current edition's layer:** refused (D-006). Rejecting is safe because the error aborts the whole statement, which also rolls back an accidental `CREATE OR REPLACE` of an ancestor's version. |
| | **Non-editioned object (table, sequence, materialized view, foreign table) created in a child layer:** moved to the base schema with `ALTER ... SET SCHEMA`; indexes and owned sequences move with their table (D-007). Kinds Oracle has no equivalent for are refused in a child layer. |
| | **Table, index or materialized view anywhere, and views or SQL-standard functions of schemas without editions:** must not depend on editioned objects (Oracle ORA-38818 / PLS-00754, R-17). |
| | **New object that covers an ancestor version:** the covered version's privileges are copied (R-36), its early-bound dependents are rebound (section 6), and an editioning view stays an editioning view. |
| | **`CREATE TRIGGER` on a table of an enabled schema:** becomes a trigger version (section 7). |
| | **Function used by a crossedition trigger:** re-pinned (section 8). |
| | **Lifted markers the statement did not replace:** put back. |
| `sql_drop` | **Drop of an inherited object:** refused, with a hint to use `ebr.drop_object`. **Drop of an object actual in the current edition that an ancestor also has:** leaves a marker. **Cascaded drops** (`DROP ... CASCADE`, a dropped table or column): clean the registry, and leave a marker for each object an ancestor also has, in the edition it was dropped from. |

When pg_ebr runs DDL of its own, it sets the transaction-local flag `ebr.internal = on`, and the three handlers return immediately. The same flag, set with `PGOPTIONS`, lets `pg_restore` replay a dump.

## 5. Markers: dropping in one edition

`search_path` cannot hide a name that exists further down the path. To make an inherited object disappear in one edition only, as Oracle does with a NON-EXISTENT entry (R-14), pg_ebr covers it in that edition's layer with a *marker* (D-008):

| Dropped object | Marker | What a user sees |
|---|---|---|
| Function, procedure or aggregate | Function or procedure with the same signature, body raises | `function f() does not exist` (SQLSTATE 42883) |
| View | View with the same columns, over a set-returning function that raises | `relation "v" does not exist` (42P01) |
| Type | Shell type | `type "t" is only a shell` (42704, L-04) |

- Markers are recorded in `ebr.nonexistent`.
- A later `CREATE` of the same name in that edition works normally. `ddl_command_start` lifts the marker with the name (and, for a routine, the argument types) of the created object, taken from the parsed statement, and `ddl_command_end` restores it if the statement did not re-create the object. A new view or SQL-standard routine that names an object dropped or invalid in the edition was bound to its marker, and is refused.
- Dropping an object that is actual in an edition also leaves a marker when an ancestor has the object, so the ancestor's version never shows through again (verified on Oracle).

The same mechanism, with status `invalid`, records a dependent that could not be rebound (section 6). The marker raises "is invalid in edition ...", and redefining the object lifts it.

## 6. Dependents: rebinding early-bound objects

PostgreSQL binds views, SQL-standard (`BEGIN ATOMIC`) function bodies and the functions of an aggregate to object OIDs at creation. When object `Y` is covered by a new version `X` in edition `E`, every early-bound dependent of `Y` is re-created so that it binds to `X` (D-009):

- A dependent actual in an ancestor of `E`, and visible in `E`, is copied into `E`'s layer. The copy's own dependents are processed in turn, which gives the transitive closure.
- A dependent actual in `E` or a descendant of `E` is re-created in place, keeping its OID.

**Rendering trick.** The dependent's definition is rendered with `pg_get_viewdef` / `pg_get_functiondef` (or from `pg_aggregate`) under the `search_path` of `Y`'s edition, then executed under the target edition's path. `ruleutils` prints a name unqualified exactly when it resolves to the same object under the current path. So `Y` prints unqualified and rebinds to `X`, while every other reference that must keep its binding prints qualified.

**Trigger functions.** A trigger whose function is redefined in `E` gets an `E` version that executes the new function (D-020). In Oracle the trigger body is the trigger itself; in PostgreSQL it is the function.

**Dependents that no longer compile.** If a dependent fails against the new version (for example a view using a column the new editioning view no longer exposes), it becomes an INVALID marker in `E`, with a NOTICE, instead of aborting the redefinition (D-016). Oracle's documented upgrade order redefines the editioning view before the views on it, and Oracle keeps those views INVALID until they are redefined.

## 7. Editioned triggers

A trigger belongs to a table, and tables are not editioned, so several editions' versions of one logical trigger must coexist on the same table (D-010):

- Each version is a physical trigger whose `WHEN` clause starts with `ebr.trigger_fires(version_id)`. Any `WHEN` condition the user wrote is kept and combined with `AND`.
- The registry `ebr.trigger_version` maps each version to its table, logical name, edition and kind.

Physical names encode Oracle's firing order (D-015, R-26), because PostgreSQL fires triggers with the same timing in name order:

| Kind | Physical name | Order |
|---|---|---|
| regular | `name$edition` | first (letters sort before `~`) |
| forward crossedition | `~xf<edition id>_name$edition` | nearest descendant edition first |
| reverse crossedition | `~xr<9999 - edition id>_name$edition` | from the session's edition up to the root |

`ebr.trigger_fires(id)` decides, in this order:

1. **Inside a crossedition trigger body** (tracked by the library's fmgr hook): regular triggers never fire. Forward triggers fire only if defined in editions below the body's edition; reverse triggers only if defined in editions above it (R-28).
2. **While a forward trigger is being applied:** only that trigger fires (R-29).
3. **Forward trigger:** fires when the session's edition is a proper ancestor of the trigger's edition (R-25).
4. **Reverse trigger:** fires when the session's edition is the trigger's edition or a descendant (R-25).
5. **Regular trigger:** fires when this version is the nearest version of its logical trigger in the session's chain and is not dropped there (R-19).

**FOLLOWS / PRECEDES (D-032).** The order is part of the physical name. A version's sort key is its logical name. One that FOLLOWS other triggers gets the greatest of their keys, then `~`, then its name. One that PRECEDES others gets the smallest key, then `!`, then its name. In byte order `~` sorts after the `$` that ends every key, and `!` sorts before it. So `zeta~aaa$v2` fires after `zeta$ora$base` and after every other version of `zeta`, and `rev_a!rev_z$c1` fires before `rev_a$c1`. The rules are Oracle's:
- FOLLOWS is allowed for regular and forward triggers, PRECEDES for reverse triggers (ORA-25025, ORA-25024);
- a target must be of the same kind (ORA-25022) and visible in the creating edition (ORA-04080).

Targets in other editions keep the edition order of the table above. A copy made by actualization keeps its key. `ebr.trigger_ordering` lists the pairs, like `DBA_TRIGGER_ORDERING`.

Native `CREATE [OR REPLACE] TRIGGER` creates the version for the current edition. Drop and enable go through `ebr.drop_trigger` and `ebr.set_trigger_enabled`, because the user does not know the physical name. Existing triggers become root-edition versions when a schema is enabled.

## 7a. The C library

The library has six source files:
- `pg_ebr.c`: trigger dispatch, the hooks, crossedition context and the editioning-view wrapper;
- `ebr_common.c` / `ebr_common.h`: helpers shared by the C modules (error raising with the Oracle code, SPI query helpers, the edition graph, `search_path` parsing and building);
- `ebr_editions.c`: the SQL-callable functions and procedures for editions, sessions, default editions, USE grants and `sys_context`;
- `ebr_objects.c`: editioned objects: classification, visible versions, markers, rendering definitions, actualize and drop, the ORA-38818 rules, privileges and re-binding of dependents;
- `ebr_triggers.c`: trigger versions, crossedition commands (the batched apply commits through a non-atomic SPI connection), editioning views and row triggers declared on them;
- `ebr_ddl.c`: the event trigger pipeline, restore and registry change notification, the row-level security helpers, lint, uninstall preparation and the helpers the hooks call.

Simple catalog lookups use the system caches. Catalog queries and rendering run as SQL through SPI. Each fixed query is prepared once per call site and its plan is kept (PostgreSQL re-plans it when the objects it uses or `search_path` change); statements built at run time, such as DDL, are never cached (D-030). Queries run with every argument passed as text and cast in the statement, so definitions are printed exactly as PostgreSQL prints them. Where the earlier PL/pgSQL caught errors (re-binding a dependent), the C code runs the step in a subtransaction. The bodies of generated function markers stay PL/pgSQL, so a dump carries their message. Messages, SQLSTATEs, Oracle codes and hints are the same as before the port; the test suite checks them.

`extension/pg_ebr.c` implements `ebr.trigger_fires` from a per-backend memory cache of the registry and the edition tree.

**Keeping the cache correct**
- Every statement that changes `ebr.edition`, `ebr.layer`, `ebr.enabled_schema`, `ebr.setting`, `ebr.use_grant`, `ebr.role_default`, `ebr.editioning_view` or `ebr.trigger_version` touches the small table `ebr.registry_gen`, through a statement trigger.
- PostgreSQL delivers the resulting relcache invalidation to every backend. The library registers for it with `CacheRegisterRelcacheCallback`.
- The session's edition is recomputed only when `search_path`, the current or the outer user, a role membership or the registry changes. USE grants and role defaults are part of the registry.

**Trigger context that a session cannot fake (D-026)**
- While a crossedition trigger body runs, the existing fmgr hook keeps a context stack in library memory (`needs_fmgr_hook` marks the functions of registered crossedition trigger versions). This gives rule R-28.
- Apply mode (R-29) is held by `ebr.apply_crossedition_trigger` while it runs. That function builds its own `UPDATE` from the registry and catalogs, never from caller input, and runs it with the caller's privileges.
- Neither is a session setting, so no `SET` can switch triggers off.

**Cost** (`bench/trigger_dispatch.sql`, against the same trigger as a plain trigger)
- Bulk inserts: 0.02 to 0.03 microseconds per row and version.
- Five versions on one table: 0.32.
- Single-row statements: 0.57.
- The first design did this check in PL/pgSQL, at 12 to 18 microseconds per row and version. That is why the library exists.

**Partitioned tables.** PostgreSQL copies a row trigger, with its `WHEN` condition, on every partition, present or future. Only the trigger of the partitioned table is recorded as a version. A partition can have it disabled: this is kept when the trigger is versioned or copied into an edition, and `ALTER TABLE partition ENABLE / DISABLE TRIGGER t` accepts the logical name.

## 7b. Hooks (existing PostgreSQL hooks)

The library installs two hooks. They are active while `ebr.hooks` is on, which is the default; the setting is superuser-only. Load the library in every session with `shared_preload_libraries` (or `session_preload_libraries`) so they apply from the first statement. The hooks:
- stand aside while an extension script runs and during pg_ebr's own DDL;
- take every decision through a SQL-callable helper, so the hook only routes (D-024); since D-029 those helpers are C functions too.

With `ebr.hooks = off`, the event triggers underneath stay in force as the safety net: they refuse changes to inherited objects instead of copying them.

**ProcessUtility hook**
- `DROP TRIGGER t ON tab` with a logical name becomes `ebr.drop_trigger` (`IF EXISTS` included). Physical names still go through the event triggers.
- `ALTER TABLE tab ENABLE / DISABLE TRIGGER t` is translated to the current edition's physical trigger, actualizing an inherited version first (Oracle R-12, E06 6.5).
- `ALTER FUNCTION / PROCEDURE`, `ALTER VIEW`, `COMMENT ON`, `ALTER ... OWNER TO` and `GRANT / REVOKE` resolve their target first. An inherited editioned object is actualized into the current edition, and the original statement then runs against the copy.
- `GRANT / REVOKE ... ON ALL ... IN SCHEMA S` is replaced by the list of the objects of `S` that the current edition sees, because PostgreSQL would only find the root versions, in `S` itself. An inherited object is actualized only when the statement changes its privileges, so that a grant repeated by a deployment script does not copy the whole schema. Tables and sequences are shared: their privileges are too.
- A schema-qualified `GRANT` / `REVOKE` that names another edition's version is refused, because the change would leak into that edition.

**post_parse_analyze hook (R-10)**
- After PostgreSQL resolves a query, references to editioned functions, procedures (`CALL`) and views that resolved to the root version in a base schema are replaced by the version the session's edition sees. This covers schema-qualified names, inside inherited PL/pgSQL code too.
- Prepared statements are re-analysed by PostgreSQL when `search_path` changes, and follow the new edition.
- The replacement needs the same column shape (views) or result type (functions), otherwise an error asks for the unqualified name. Analysis has already fixed column positions and types.
- Aggregates are replaced too, also when called as window functions; the version must be of the same kind (a call of an aggregate cannot become a call of a function).
- An object dropped in the edition gives "does not exist".
- An explicit layer name (`"app$v2".f()`) means that very version (D-025). It can only be used from the edition of the layer or from a descendant of it; from another edition the reference is refused (42501, ORA-38802).
- Resolutions and the list of layers are cached per session and cleared on any function or relation change, and at the end of a `REPEATABLE READ` or `SERIALIZABLE` transaction, whose snapshot can be older than the change. The registry cache used by triggers is read with a catalog snapshot for the same reason.
- Not covered: types and casts in qualified form (L-01).

**Cached plans (L-21 resolved).** When a new version or a marker covers an object, the covered version is recorded. At the end of pg_ebr's processing, PostgreSQL's ordinary invalidation for it is sent. Every backend then re-plans the cached plans that used it (prepared statements, PL/pgSQL), and the re-plan resolves to the new version. The sending is deferred because PostgreSQL refuses new subtransactions while invalidations are pending.

## 7c. NONEDITIONABLE objects (D-033)

`CALL ebr.create_noneditionable($$CREATE ...$$)` runs the statement with a transaction-local marker:
- a function, procedure, view or type is moved to the base schema and registered in `ebr.noneditionable` by name, so the row survives a dump unchanged;
- a trigger stays one plain trigger under its own name, with no dispatch condition.

From then on the object is not editioned:
- `ebr._is_editioned` returns false for it, so the rules for shared objects apply (ORA-38818, PLS-00754);
- it is left out of `ebr.objects_ae` and listed in `ebr.noneditionable_objects`;
- it can be dropped or replaced from any edition (schema-qualified);
- an editioned object may not take its name in any edition (ORA-00955).

`ebr.alter_editionable` changes the flag only while the schema is not enabled for editions. Enabling the schema later honours it (Oracle E02); afterwards it fails with ORA-38825.

## 8. Crossedition triggers and editioning views

**Crossedition triggers**
- Defined only on tables (R-23).
- Not inherited: they exist only in their own edition, and a drop leaves a NON-EXISTENT row (R-24).
- Their bodies resolve names in their own edition (R-27). pg_ebr pins the trigger function with `SET search_path` to its edition's chain (D-018); rule R-28 comes from the fmgr hook (section 7a). `CREATE OR REPLACE FUNCTION` resets a function's `SET` clauses, so the pinning is re-applied after every replace.
- `ebr.apply_crossedition_trigger` runs `UPDATE t SET c = c` with only the named trigger firing. `c` is the list of the trigger's `UPDATE OF` columns, or the first updatable column; a trigger that does not fire on `UPDATE` is refused. With `batch_size`, it walks the primary key and commits after each batch.

**Editioning views** (R-20 to R-22)
- `ebr.create_editioning_view` runs the native statement, then checks that the view is a plain projection: columns of exactly one table of the same schema, with renames allowed, and no expression, filter, join, grouping, set operation, `DISTINCT` or check option. It must be auto-updatable column by column.
- Only one editioning view per table per edition.
- Read-only mode is per edition, implemented as an `INSTEAD OF` guard.
- Statement triggers on the view are native PostgreSQL and fire only for DML through it.
- **Row triggers on the view (R-21, D-028).** PostgreSQL refuses row-level BEFORE / AFTER triggers on views, so the ProcessUtility hook catches `CREATE [OR REPLACE] TRIGGER ... ON <editioning view> FOR EACH ROW` and creates the trigger on the base table. That table trigger runs the C wrapper `ebr._ev_trigger` with the user's function and arguments, and is an ordinary, editioned trigger version marked with the view's name. On a partitioned table PostgreSQL clones it on each partition: the wrapper finds the version from the trigger it was cloned from, and the columns by name, since their positions can differ.
  - It fires only for DML through the view: the ExecutorStart hook finds the view that each `ModifyTable` node of the plan writes through (the main statement and each `WITH` clause), and the library follows the node being executed; the ExecutorFinish hook covers the functions of AFTER triggers. A view counts when its permission info carries INSERT, UPDATE or DELETE; a view read in FROM does not.
  - The wrapper converts the row to the view's columns, using the mapping from the view's `_RETURN` rule. It calls the user's function with the view as `TG_TABLE_NAME` and the logical trigger name as `TG_NAME`, and writes the changes back over the table row. Columns outside the view are kept, and NULL skips the row.
  - `DROP TRIGGER name ON view` drops the version of the current edition.
  - As in Oracle (E08), a root-edition trigger keeps firing for DML through a child's redefined editioning view.
  - Not supported: `WHEN` conditions, constraint triggers, transition tables.

## 9. Oracle rules and coverage

Verified on Oracle Database 23ai Free. "Full": same behaviour. "Emulated": same outcome, different form or a documented edge. "Gap": not implemented.

| Rule | Oracle behaviour (short) | pg_ebr |
|---|---|---|
| R-01 | One chain of editions; one child each (ORA-38807) | Full |
| R-02 | Names are identifiers; `ORA$` prefix reserved (ORA-38804) | Emulated: names folded to lower case |
| R-03 | One database default edition; running sessions keep theirs | Full |
| R-04 | USE needed per edition, except for the default edition; missing and not granted both give ORA-38802 | Full |
| R-05 | Edition switch only at the start of a transaction (ORA-38814) | Emulated: top-level-only rule not enforced |
| R-06 | SESSION_EDITION and CURRENT_EDITION differ only inside crossedition triggers | Full |
| R-07 | Only code is editioned; tables, indexes, sequences, materialized views are shared | Full (no packages, synonyms, libraries) |
| R-08 | ENABLE EDITIONS [FOR types] is one-way; refused if shared objects depend on the schema's code, unless FORCE (ORA-38819) | Full |
| R-09 | Per-object NONEDITIONABLE | Full: `ebr.create_noneditionable`, `ebr.alter_editionable` (ORA-38825) |
| R-10 | Lookup walks from the session edition up to the root, first match wins | Emulated: unqualified names only (L-01) |
| R-11 | `*_OBJECTS` shows what the edition sees; `*_OBJECTS_AE` shows every edition | Full |
| R-12 | Actualization on CREATE OR REPLACE, COMPILE, ALTER TRIGGER, GRANT, recompilation | Emulated: implicit forms refused with a hint (L-07) |
| R-13 | A parent change shows through until the child has its own copy | Full |
| R-14 | DROP leaves a NON-EXISTENT marker; the parent version never shows through again | Full |
| R-15 | Package state per edition | Gap (no packages) |
| R-16 | Invalidation per edition, lazy | Emulated: eager rebinding, INVALID markers |
| R-17 | Shared objects may not reference editioned ones (ORA-38818, PLS-00754) | Full |
| R-18 | Evaluation editions for materialized views and virtual columns | Gap |
| R-19 | DML fires the regular triggers visible in the session's edition | Full |
| R-20 | Editioning view: projection of one table, same schema, one per table per edition | Full |
| R-21 | Triggers on editioning views fire only for DML through the view | Full (row triggers through a base-table wrapper, D-028) |
| R-22 | READ ONLY editioning views per edition (ORA-42399) | Full |
| R-23 | Crossedition triggers only on tables (ORA-42306) | Full |
| R-24 | Crossedition triggers are not inherited | Full |
| R-25 | Forward triggers fire for DML from ancestor editions; reverse from own and descendant editions | Full |
| R-26 | Order: regular, forward nearest first, reverse own edition up to root; FOLLOWS / PRECEDES | Full: order encoded in physical names (D-032), Oracle's refusals |
| R-27 | Crossedition bodies resolve names in their own edition | Full |
| R-28 | DML from a crossedition body fires only descendant forward or ancestor reverse triggers | Full |
| R-29 | Applying a forward trigger fires only that trigger | Full |
| R-30 | Moving the default edition does not change what fires | Full |
| R-31 | Drop only a leaf or the root; not the default or one in use (ORA-38805); CASCADE for own objects (ORA-38811) | Emulated: other sessions' use cannot be seen (L-15) |
| R-32 | Retire: move the default, revoke USE, drop the crossedition triggers, drop the edition | Full |
| R-33 | A dropped root is unusable (ORA-38803); its objects stay inherited | Full |
| R-34 | Cleanup utilities for unusable editions | Gap |
| R-35 | Table DDL is shared; old-edition copies become INVALID | Emulated: CASCADE needed (L-11) |
| R-36 | Grants belong to each edition's copy and are carried over by CREATE OR REPLACE | Full |

Errors are raised with the closest PostgreSQL SQLSTATE, with the Oracle code in the message detail (D-013), for example `DETAIL: Oracle equivalent: ORA-38807`.

## 10. Catalog

| Table | One row per |
|---|---|
| `ebr.edition` | edition (`parent_name` UNIQUE: one child per edition) |
| `ebr.enabled_schema` | schema enabled for editions, with its editionable types |
| `ebr.layer` | (edition, schema), with its layer schema |
| `ebr.setting` | setting that differs from its default (default edition, path tail, root retirement) |
| `ebr.role_default` | role with its own default edition |
| `ebr.use_grant` | USE grant |
| `ebr.nonexistent` | marker (dropped or invalid) |
| `ebr.trigger_version` | (table, logical trigger, edition) |
| `ebr.editioning_view` | editioning view version |

**Writes by ordinary owners (D-023).** The event triggers run with the privileges of the user issuing the DDL. Row-level security lets that user write exactly the registry rows of objects they own:
- `ebr.trigger_version` rows: the table's owner;
- `ebr.editioning_view` rows: the view's owner;
- `ebr.nonexistent` rows: roles that may create objects in that edition's layer.

Rows whose object is already gone may be removed by anyone (cascaded clean-up), and reading is open. Attaching the crossedition pinning to a function needs superuser rights, so it goes through a definer-rights helper. That helper only pins a function to the edition and kind its registered trigger version records.

**Privileges.** Administrative procedures are `SECURITY DEFINER` with a fixed `search_path`, and EXECUTE on them is revoked from PUBLIC; `ebr.grant_admin` grants them all. Procedures that must see the caller's `search_path` (`set_edition`, the edition-in-use check of `drop_edition`) run as the caller.

Layer schemas belong to the base schema's owner. USAGE on a layer is managed by pg_ebr (D-017). A role gets USAGE on a layer when:
- it holds USE on that layer's edition or a descendant (it must see what it inherits);
- or the layer's edition is in the chain of the database default edition (granted to PUBLIC) or of the role's own default edition.

The USE check itself is per edition: USE on a child does not cover its parent (verified on Oracle).

**Dump and restore (D-019).**
- Registries are extension configuration tables, so `pg_dump` saves them.
- Tables and views are stored as `regclass`, so they are saved by name.
- Trigger and marker OIDs are recomputed by `ebr.after_restore()`.
- Only non-default settings are stored, and the installed root row is excluded; its retirement is kept as a setting.

## 11. Decisions

| ID | Decision |
|---|---|
| D-001 | SQL and PL/pgSQL only, packaged with PGXS; no C module |
| D-002 | An edition is a layer of schemas; the root's layer is the schema itself; tables live in the schema |
| D-003 | The session's edition is its `search_path`; the current edition is always derived from it |
| D-004 | Layer schema name `schema$edition`; edition names lower case, 30 characters at most |
| D-005 | Oracle-only statements are `ebr.*` procedures; native statements stay native |
| D-006 | Editioned DDL may only target the current edition's layer; anything else is refused |
| D-007 | Non-editioned objects created in a child layer move to the base schema |
| D-008 | Per-edition drop through marker objects, lifted and restored around re-creation |
| D-009 | Early-bound dependents re-rendered under the covered object's edition and rebound |
| D-010 | Trigger versions as physical triggers with a dispatch `WHEN` condition |
| D-011 | Oracle-only keywords expressed by wrapping the native statement |
| D-013 | Closest SQLSTATE, Oracle code in the error detail |
| D-014 | (Superseded by D-028) |
| D-015 | Physical trigger names encode the crossedition firing order |
| D-016 | Dependents that no longer compile become INVALID markers |
| D-017 | USE checked per edition; default edition needs no grant; root not special |
| D-018 | Crossedition functions pinned with `SET search_path`, re-pinned after replace |
| D-019 | Dump and restore through configuration tables, `regclass` columns and `ebr.after_restore()` |
| D-020 | Redefining a trigger function creates a trigger version in that edition |
| D-022 | C implementation of the per-row dispatch (cached registry); existing hooks allowed |
| D-023 | Registry writes through row-level security tied to object ownership |
| D-024 | Hooks behind `ebr.hooks` (on by default); decisions in SQL helpers, C only routes |
| D-025 | Qualified-name resolution swaps only root-version references in base schemas, with a shape check. References to a layer outside the current edition and its ancestors are refused |
| D-026 | Trigger context held in the library (fmgr hook, C apply), not in session settings |
| D-027 | The C library is required; no pure-SQL mode; managed services out of scope |
| D-028 | Row triggers on editioning views: on the base table behind a C wrapper, firing only for DML through the view |
| D-029 | Editioning logic ported from PL/pgSQL to C in four stages; suite byte-identical at each stage |
| D-030 | Fixed SPI queries keep a prepared plan per call site; dynamic statements are not cached |
| D-031 | CI runs the full suite and dump / restore for every pull request; pull requests must target `main` |
| D-032 | FOLLOWS / PRECEDES encoded as sort keys in physical trigger names |
| D-033 | NONEDITIONABLE objects registered by name, kept in the base schema, treated as non-editioned |
| D-034 | The library's own queries run with `search_path = pg_catalog, pg_temp`; what depends on the caller's path is read in C before the query. DDL and the statements of a backfill keep the caller's path |
| D-035 | The current edition is accepted for the current user or for the user who issued the statement, and `search_path` is read as written |

## 12. Limitations

| ID | Limitation | Workaround |
|---|---|---|
| L-01 | Schema-qualified references to types (and casts to them) still mean the root edition's version; with `ebr.hooks = off`, all qualified references do | Unqualified names; `ebr.lint()` finds offenders |
| L-02 | A function with its own `SET search_path` ignores the session edition | Remove the clause; `ebr.lint()` reports it |
| L-03 | Oracle-only statements are procedures | See section 3 |
| L-04 | A dropped type reports "is only a shell"; markers fail when used, not when parsed | None needed |
| L-05 | Row triggers on editioning views cannot have `WHEN` conditions, be constraint triggers or use transition tables | Test the condition inside the trigger function |
| L-06 | FOLLOWS / PRECEDES are fixed when the following trigger is created; a target redefined later with another order in a child edition does not move the follower | Redefine the follower in that edition too |
| L-07 | With `ebr.hooks = off`, ALTER / COMMENT on an inherited object are refused, and GRANT changes the parent's version | Keep the hooks on, or `CALL ebr.actualize(...)` first |
| L-08 | Routines can be overloaded: a new signature adds an overload | `ebr.drop_object` the old signature in the new edition |
| L-09 | No packages, synonyms, libraries | Package members become functions |
| L-10 | No evaluation editions for materialized views or virtual columns; a NONEDITIONABLE object is replaced from a child edition only with its schema-qualified name | Qualify the name with the base schema |
| L-11 | Dropping a column used by old-edition views needs CASCADE | Retire the old edition first |
| L-12 | Dependents are rebound eagerly; failures become INVALID at once | Redefine them in the edition |
| L-13 | Edition names are lower case | None |
| L-14 | Installing needs a superuser and a server that allows custom C extensions; managed PostgreSQL services are not supported | Self-managed PostgreSQL |
| L-15 | Another session's use of an edition cannot be seen when dropping it | Move the default, revoke USE, wait, then drop |
| L-16 | SESSION_EDITION falls back to the current edition if `set_edition` was never called | Call `ebr.set_edition` once per session |
| L-17 | The "top-level statement only" rule for switching editions is not enforced | None needed |
| L-18 | Restore needs `PGOPTIONS='-c ebr.internal=on'` and `CALL ebr.after_restore()` | See the README |
| L-19 | `ebr.internal` (pg_ebr's own DDL marker) can be set by a session; it only bypasses pg_ebr's DDL placement rules for objects that session may change anyway | None needed: not a security boundary |
| L-20 | The hooks apply from the first statement only when the library is preloaded | `shared_preload_libraries` (or `session_preload_libraries`) |

## 13. How it is built and tested

**Test runs.** `scripts/build_and_test.sh` builds and installs the extension, runs the suite with the library loaded in every session, then runs the dump / restore test. The same script runs in CI (`.github/workflows/ci.yml`) for every pull request and every push to `main`, on PostgreSQL 18 and 19; its exit status is the check result.

**Sources.** `extension/pg_ebr.c`, `ebr_common.c`, `ebr_editions.c`, `ebr_objects.c` and `ebr_triggers.c` are the C library. `extension/src/*.sql` is assembled in name order into `sql/pg_ebr--1.0.0.sql`:

| File | Contents |
|---|---|
| 10 | catalog |
| 20 | helpers: error raising, name rules, chains, `search_path` parsing and building (C) |
| 30 | editions and sessions (C) |
| 40 | dictionary basics (`sys_context` in C) |
| 50 | editioned objects, markers, actualize, dependency rules, privileges (C) |
| 60 | dependent rebinding (C) |
| 70 | triggers and dispatch (C) |
| 80 | editioning views and crossedition triggers (C) |
| 85 | object dictionary views |
| 90 | event triggers (C) |
| 95 | packaging and restore (C) |
| 96 | row-level security for registry writes (C helpers) |
| 97 | lint, uninstall, helpers for the hooks (C) |

**Test first.** Every behaviour starts as a failing pg_regress test, written from the capability it covers and, where one exists, from the Oracle rule it copies. The test helpers are:
- `ebr_test.eq(actual, expected, label)`;
- `ebr_test.err(statement, sqlstate, label, message fragment)`, which also checks the message so a test cannot pass on the wrong error.

A result becomes an expected output only through `scripts/accept.sh`, after review.

**Capability IDs in test headers:**

| Prefix | Area |
|---|---|
| ED | editions |
| OBJ | editioned objects |
| DEP | dependents |
| TRG | triggers |
| EV | editioning views |
| XT | crossedition triggers |
| DICT | dictionary |
| NFR-02 | dump, restore, uninstall |
| NFR-03 | performance (dispatch cache) |
| NFR-04 | Oracle conformance |

**Conformance.** Oracle's classic upgrade example (splitting a phone number while the old application runs) is replayed step by step in `50_e12_upgrade`:
- two concurrent sessions, through dblink, write in different editions;
- every result is compared with the rows Oracle printed for the same steps.

The only differences are outside EBR itself:
- Oracle treats `''` as NULL;
- standalone routine overloading (L-08);
- the final column drop needs `CASCADE` (L-11).
