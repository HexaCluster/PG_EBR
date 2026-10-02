/*
 * pg_ebr.c: the C part of pg_ebr (Oracle Edition-Based Redefinition for PostgreSQL).
 * No PostgreSQL core changes and no new hooks: only existing extension APIs and hooks.
 *
 * 1. ebr.trigger_fires(version_id): the WHEN condition of every editioned trigger version.
 *    Computed from a per-backend in-memory copy of the trigger registry and edition tree.
 *    - Registry and edition tree are reloaded after a relcache invalidation of ebr.registry_gen.
 *      Every statement that changes ebr.edition, ebr.layer, ebr.enabled_schema, ebr.setting or
 *      ebr.trigger_version touches that table (statement trigger in 95_packaging.sql), and
 *      PostgreSQL delivers the invalidation to every backend.
 *    - The session edition is recomputed when search_path or the current user changes.
 *    - The crossedition context (R-28) and apply mode (R-29) are held in this library, never in
 *      session settings, so a session cannot fake them: crossedition trigger bodies are tracked
 *      with the fmgr hook, and apply mode is held by ebr._apply_forward() while it runs its own
 *      UPDATE.
 *
 * 2. ProcessUtility hook (active while ebr.hooks = on, the default):
 *    - DROP TRIGGER name ON table and ALTER TABLE ... ENABLE / DISABLE TRIGGER name accept the
 *      logical trigger name and act on the current edition's version (Oracle E06);
 *    - ALTER FUNCTION / PROCEDURE, ALTER VIEW, COMMENT ON, ALTER ... OWNER TO and GRANT / REVOKE
 *      on an inherited editioned object first give the current edition its own copy (R-12); a
 *      schema-qualified GRANT / REVOKE on another edition's version is refused.
 *
 * 3. post_parse_analyze hook (same switch): references to editioned functions, procedures and
 *    views that resolved to the root version in a base schema (schema-qualified names) are
 *    swapped for the version the session's edition sees (R-10). A version with a different shape
 *    (columns, result type) is refused.
 *
 * Decisions are made by SQL helpers in the install script; this file only routes. Load the
 * library in every session with shared_preload_libraries (or session_preload_libraries) so that
 * the hooks are active from the first statement.
 */
#include "postgres.h"

#include "access/relation.h"
#include "catalog/namespace.h"
#include "catalog/objectaddress.h"
#include "catalog/pg_class.h"
#include "catalog/pg_proc.h"
#include "catalog/pg_type.h"
#include "commands/extension.h"
#include "commands/trigger.h"
#include "executor/spi.h"
#include "fmgr.h"
#include "miscadmin.h"
#include "nodes/makefuncs.h"
#include "nodes/nodeFuncs.h"
#include "parser/analyze.h"
#include "parser/parse_relation.h"
#include "utils/regproc.h"
#include "utils/snapmgr.h"
#include "utils/syscache.h"
#include "access/table.h"
#include "access/xact.h"
#include "access/htup_details.h"
#include "parser/parse_func.h"
#include "parser/parse_type.h"
#include "tcop/utility.h"
#include "utils/array.h"
#include "utils/builtins.h"
#include "utils/guc.h"
#include "utils/inval.h"
#include "utils/lsyscache.h"
#include "utils/memutils.h"

PG_MODULE_MAGIC;

void		_PG_init(void);

typedef struct Version
{
	int32		id;
	Oid			table;
	int			edition;		/* index into ed_names */
	char		kind;			/* 'r' regular, 'f' forward, 'v' reverse */
	bool		nonexistent;
	int			group;			/* (table, logical name) group */
} Version;

static MemoryContext cache_cxt = NULL;
static bool loaded = false;
static bool callback_registered = false;
static Oid	gen_relid = InvalidOid;

static int	n_editions = 0;
static char **ed_names = NULL;
static int *ed_parent = NULL;

static int	n_versions = 0;
static Version *versions = NULL;
static int32 max_id = -1;
static Version **by_id = NULL;
static int *group_start = NULL;
static int *group_len = NULL;

/* crossedition trigger functions: oid -> (kind, edition) */
static int	n_xfuncs = 0;
static Oid *xfunc_oid = NULL;
static char *xfunc_kind = NULL;
static int *xfunc_ed = NULL;

/* context stack, pushed by the fmgr hook while a crossedition body runs */
#define MAX_XT_DEPTH 64
static int	xt_depth = 0;
static char xt_kind[MAX_XT_DEPTH];
static int	xt_ed[MAX_XT_DEPTH];

/* apply mode: the version being applied by ebr._apply_forward(), or -1 */
static int32 apply_version = -1;

static char *sess_path = NULL;
static Oid	sess_user = InvalidOid;
static int	sess_ed = -1;
static int8 *memo = NULL;		/* regular versions, for the current session edition: -1 unknown */

static void
inval_callback(Datum arg, Oid relid)
{
	if (relid == InvalidOid || relid == gen_relid)
		loaded = false;
}

static int
ed_index(const char *name)
{
	for (int i = 0; i < n_editions; i++)
		if (strcmp(ed_names[i], name) == 0)
			return i;
	return -1;
}

/* position of edition x in the chain of edition y (0 = y itself), or -1 */
static int
chain_pos(int x, int y)
{
	int			pos = 0;

	for (int e = y; e >= 0; e = ed_parent[e], pos++)
		if (e == x)
			return pos;
	return -1;
}

static char *
spi_text(HeapTuple tup, TupleDesc desc, int col)
{
	char	   *v = SPI_getvalue(tup, desc, col);

	return v ? MemoryContextStrdup(cache_cxt, v) : NULL;
}

static void
load_cache(void)
{
	char	  **parent_names;
	int			ret;
	int			n_groups = 0;

	if (!callback_registered)
	{
		CacheRegisterRelcacheCallback(inval_callback, (Datum) 0);
		callback_registered = true;
	}
	if (cache_cxt == NULL)
		cache_cxt = AllocSetContextCreate(TopMemoryContext, "pg_ebr cache", ALLOCSET_SMALL_SIZES);
	else
		MemoryContextReset(cache_cxt);
	sess_path = NULL;
	sess_ed = -1;
	memo = NULL;
	n_xfuncs = 0;

	/* an invalidation arriving while we load clears this again, forcing a reload */
	loaded = true;
	gen_relid = get_relname_relid("registry_gen", get_namespace_oid("ebr", false));

	if (SPI_connect() != SPI_OK_CONNECT)
		elog(ERROR, "pg_ebr: SPI_connect failed");

	ret = SPI_execute("SELECT edition_name, parent_name FROM ebr.edition", true, 0);
	if (ret != SPI_OK_SELECT)
		elog(ERROR, "pg_ebr: cannot read ebr.edition");
	n_editions = (int) SPI_processed;
	ed_names = MemoryContextAllocZero(cache_cxt, sizeof(char *) * Max(n_editions, 1));
	ed_parent = MemoryContextAllocZero(cache_cxt, sizeof(int) * Max(n_editions, 1));
	parent_names = MemoryContextAllocZero(cache_cxt, sizeof(char *) * Max(n_editions, 1));
	for (int i = 0; i < n_editions; i++)
	{
		ed_names[i] = spi_text(SPI_tuptable->vals[i], SPI_tuptable->tupdesc, 1);
		parent_names[i] = spi_text(SPI_tuptable->vals[i], SPI_tuptable->tupdesc, 2);
	}
	for (int i = 0; i < n_editions; i++)
		ed_parent[i] = parent_names[i] ? ed_index(parent_names[i]) : -1;

	ret = SPI_execute("SELECT version_id, table_oid::oid, trigger_name::text, edition_name, kind, nonexistent "
					  "FROM ebr.trigger_version ORDER BY table_oid::oid, trigger_name", true, 0);
	if (ret != SPI_OK_SELECT)
		elog(ERROR, "pg_ebr: cannot read ebr.trigger_version");
	n_versions = (int) SPI_processed;
	versions = MemoryContextAllocZero(cache_cxt, sizeof(Version) * Max(n_versions, 1));
	group_start = MemoryContextAllocZero(cache_cxt, sizeof(int) * Max(n_versions, 1));
	group_len = MemoryContextAllocZero(cache_cxt, sizeof(int) * Max(n_versions, 1));
	max_id = -1;
	{
		Oid			prev_table = InvalidOid;
		char	   *prev_name = NULL;

		for (int i = 0; i < n_versions; i++)
		{
			HeapTuple	tup = SPI_tuptable->vals[i];
			TupleDesc	desc = SPI_tuptable->tupdesc;
			bool		isnull;
			Version    *v = &versions[i];
			char	   *name = spi_text(tup, desc, 3);
			char	   *ed = spi_text(tup, desc, 4);
			char	   *kind = spi_text(tup, desc, 5);

			v->id = DatumGetInt32(SPI_getbinval(tup, desc, 1, &isnull));
			v->table = DatumGetObjectId(SPI_getbinval(tup, desc, 2, &isnull));
			v->edition = ed_index(ed);
			v->kind = strcmp(kind, "regular") == 0 ? 'r' : (strcmp(kind, "forward") == 0 ? 'f' : 'v');
			v->nonexistent = DatumGetBool(SPI_getbinval(tup, desc, 6, &isnull));
			if (i == 0 || v->table != prev_table || strcmp(name, prev_name) != 0)
			{
				group_start[n_groups] = i;
				n_groups++;
			}
			v->group = n_groups - 1;
			group_len[n_groups - 1]++;
			prev_table = v->table;
			prev_name = name;
			if (v->id > max_id)
				max_id = v->id;
		}
	}
	ret = SPI_execute("SELECT DISTINCT ON (tg.tgfoid) tg.tgfoid, tv.kind, tv.edition_name "
					  "FROM ebr.trigger_version tv JOIN pg_trigger tg ON tg.oid = tv.trigger_oid "
					  "WHERE tv.kind <> 'regular' AND NOT tv.nonexistent ORDER BY tg.tgfoid, tv.version_id", true, 0);
	if (ret != SPI_OK_SELECT)
		elog(ERROR, "pg_ebr: cannot read crossedition functions");
	n_xfuncs = (int) SPI_processed;
	xfunc_oid = MemoryContextAllocZero(cache_cxt, sizeof(Oid) * Max(n_xfuncs, 1));
	xfunc_kind = MemoryContextAllocZero(cache_cxt, sizeof(char) * Max(n_xfuncs, 1));
	xfunc_ed = MemoryContextAllocZero(cache_cxt, sizeof(int) * Max(n_xfuncs, 1));
	for (int i = 0; i < n_xfuncs; i++)
	{
		bool		isnull;
		char	   *kind = SPI_getvalue(SPI_tuptable->vals[i], SPI_tuptable->tupdesc, 2);
		char	   *ed = SPI_getvalue(SPI_tuptable->vals[i], SPI_tuptable->tupdesc, 3);

		xfunc_oid[i] = DatumGetObjectId(SPI_getbinval(SPI_tuptable->vals[i], SPI_tuptable->tupdesc, 1, &isnull));
		xfunc_kind[i] = strcmp(kind, "forward") == 0 ? 'f' : 'v';
		xfunc_ed[i] = ed_index(ed);
	}

	by_id = MemoryContextAllocZero(cache_cxt, sizeof(Version *) * (max_id + 1 > 0 ? max_id + 1 : 1));
	for (int i = 0; i < n_versions; i++)
		by_id[versions[i].id] = &versions[i];
	memo = MemoryContextAlloc(cache_cxt, sizeof(int8) * (max_id + 1 > 0 ? max_id + 1 : 1));
	memset(memo, -1, sizeof(int8) * (max_id + 1 > 0 ? max_id + 1 : 1));

	SPI_finish();
}

/* The session edition, derived exactly as the PL/pgSQL version does (ebr.current_edition()). */
static void
refresh_session(void)
{
	const char *path = namespace_search_path ? namespace_search_path : "";
	Oid			user = GetUserId();
	char	   *name;

	if (sess_path != NULL && user == sess_user && strcmp(path, sess_path) == 0)
		return;
	if (SPI_connect() != SPI_OK_CONNECT)
		elog(ERROR, "pg_ebr: SPI_connect failed");
	if (SPI_execute("SELECT ebr.current_edition()", true, 1) != SPI_OK_SELECT)
		elog(ERROR, "pg_ebr: cannot evaluate ebr.current_edition()");
	name = SPI_processed == 1 ? SPI_getvalue(SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 1) : NULL;
	sess_ed = name ? ed_index(name) : -1;
	SPI_finish();
	sess_path = MemoryContextStrdup(cache_cxt, path);
	sess_user = user;
	memset(memo, -1, sizeof(int8) * (max_id + 1 > 0 ? max_id + 1 : 1));
}

PG_FUNCTION_INFO_V1(ebr_trigger_fires);

Datum
ebr_trigger_fires(PG_FUNCTION_ARGS)
{
	int32		id = PG_GETARG_INT32(0);
	Version    *v;

	if (!loaded)
		load_cache();
	v = (id >= 0 && id <= max_id) ? by_id[id] : NULL;
	if (v == NULL || v->nonexistent)
		PG_RETURN_BOOL(false);

	/* R-28: DML issued from a crossedition trigger body (context from the fmgr hook) */
	if (xt_depth > 0)
	{
		char		kind = xt_kind[xt_depth - 1];
		int			ctx_ed = xt_ed[xt_depth - 1];

		if (v->kind == 'r' || v->kind != kind || ctx_ed < 0)
			PG_RETURN_BOOL(false);
		if (kind == 'f')		/* forward triggers of editions below the body's edition */
			PG_RETURN_BOOL(v->edition != ctx_ed && chain_pos(ctx_ed, v->edition) >= 0);
		/* reverse triggers of editions above it */
		PG_RETURN_BOOL(v->edition != ctx_ed && chain_pos(v->edition, ctx_ed) >= 0);
	}

	/* R-29: while ebr._apply_forward() runs, only the applied trigger fires */
	if (apply_version >= 0)
		PG_RETURN_BOOL(apply_version == id);

	refresh_session();
	if (sess_ed < 0)
		PG_RETURN_BOOL(false);
	if (v->kind == 'f')			/* R-25 */
		PG_RETURN_BOOL(v->edition != sess_ed && chain_pos(sess_ed, v->edition) >= 0);
	if (v->kind == 'v')
		PG_RETURN_BOOL(chain_pos(v->edition, sess_ed) >= 0);

	/* R-19: the nearest regular version of this logical trigger in the session chain */
	if (memo[id] < 0)
	{
		int			best_pos = INT_MAX;
		int32		best_id = -1;

		for (int i = group_start[v->group]; i < group_start[v->group] + group_len[v->group]; i++)
		{
			int			pos;

			if (versions[i].kind != 'r')
				continue;
			pos = chain_pos(versions[i].edition, sess_ed);
			if (pos >= 0 && pos < best_pos)
			{
				best_pos = pos;
				best_id = versions[i].id;
			}
		}
		memo[id] = (best_id == id) ? 1 : 0;
	}
	PG_RETURN_BOOL(memo[id] == 1);
}


/* -------------------------------------------------------------------------------------------
 * Plan invalidation (L-21). ebr._invalidate_plans(classid, objid) records an object version that
 * a newer version (or a marker) now covers in an edition; ebr._flush_plan_invalidations() sends
 * the invalidation PostgreSQL itself sends when an object changes, so every backend re-plans the
 * cached plans that used it. Sending is deferred to the end of pg_ebr's processing because
 * PostgreSQL refuses to start a subtransaction while invalidations are pending, and re-binding
 * dependents uses subtransactions.
 * -----------------------------------------------------------------------------------------*/
#define MAX_PENDING_INVAL 256
static int	n_pending_inval = 0;
static Oid	pending_classid[MAX_PENDING_INVAL];
static Oid	pending_objid[MAX_PENDING_INVAL];

PG_FUNCTION_INFO_V1(ebr_invalidate_plans);

Datum
ebr_invalidate_plans(PG_FUNCTION_ARGS)
{
	if (n_pending_inval < MAX_PENDING_INVAL)
	{
		pending_classid[n_pending_inval] = PG_GETARG_OID(0);
		pending_objid[n_pending_inval] = PG_GETARG_OID(1);
		n_pending_inval++;
	}
	else
		CacheInvalidateRelcacheAll();	/* too many: re-plan everything */
	PG_RETURN_VOID();
}

PG_FUNCTION_INFO_V1(ebr_flush_plan_invalidations);

Datum
ebr_flush_plan_invalidations(PG_FUNCTION_ARGS)
{
	int			n = n_pending_inval;

	n_pending_inval = 0;
	for (int i = 0; i < n; i++)
	{
		Oid			classid = pending_classid[i];
		Oid			objid = pending_objid[i];

		if (classid == RelationRelationId)
		{
			if (get_rel_name(objid) != NULL)
				CacheInvalidateRelcacheByRelid(objid);
		}
		else if (classid == ProcedureRelationId || classid == TypeRelationId)
		{
			HeapTuple	tup = SearchSysCache1(classid == ProcedureRelationId ? PROCOID : TYPEOID, ObjectIdGetDatum(objid));

			if (HeapTupleIsValid(tup))
			{
				Relation	rel = table_open(classid, AccessShareLock);

				CacheInvalidateHeapTuple(rel, tup, NULL);
				table_close(rel, AccessShareLock);
				ReleaseSysCache(tup);
			}
		}
	}
	PG_RETURN_VOID();
}

/* -------------------------------------------------------------------------------------------
 * fmgr hook: track crossedition trigger bodies (R-28, D-026)
 * -----------------------------------------------------------------------------------------*/

static needs_fmgr_hook_type prev_needs_fmgr_hook = NULL;
static fmgr_hook_type prev_fmgr_hook = NULL;

static int
xfunc_index(Oid fn)
{
	for (int i = 0; i < n_xfuncs; i++)
		if (xfunc_oid[i] == fn)
			return i;
	return -1;
}

static bool
ebr_needs_fmgr_hook(Oid fn)
{
	if (prev_needs_fmgr_hook && prev_needs_fmgr_hook(fn))
		return true;
	/* fail safe: without a loaded cache no context is pushed, so regular triggers still fire */
	return loaded && xfunc_index(fn) >= 0;
}

static void
ebr_fmgr_hook(FmgrHookEventType event, FmgrInfo *flinfo, Datum *private)
{
	int			i = loaded ? xfunc_index(flinfo->fn_oid) : -1;

	if (i >= 0)
	{
		if (event == FHET_START && xt_depth < MAX_XT_DEPTH)
		{
			xt_kind[xt_depth] = xfunc_kind[i];
			xt_ed[xt_depth] = xfunc_ed[i];
			xt_depth++;
			*private = Int32GetDatum(1);
		}
		else if ((event == FHET_END || event == FHET_ABORT) && DatumGetInt32(*private) == 1 && xt_depth > 0)
		{
			xt_depth--;
			*private = Int32GetDatum(0);
		}
	}
	if (prev_fmgr_hook)
		(*prev_fmgr_hook) (event, flinfo, private);
}

/*
 * ebr._apply_forward(version_id, batch_size, after): apply a forward crossedition trigger to the
 * rows of its table (R-29). The UPDATE is built here from the registry and the catalogs, never
 * taken from the caller, and runs with the caller's privileges; apply mode is held in this
 * library only while it runs. Returns {last key, rows}; without batch_size the whole table.
 */
PG_FUNCTION_INFO_V1(ebr_apply_forward);

Datum
ebr_apply_forward(PG_FUNCTION_ARGS)
{
	int32		version = PG_GETARG_INT32(0);
	int32		batch = PG_ARGISNULL(1) ? 0 : PG_GETARG_INT32(1);
	char	   *after = PG_ARGISNULL(2) ? NULL : text_to_cstring(PG_GETARG_TEXT_PP(2));
	Version    *v;
	Oid			relid;
	char	   *rel;
	char	   *col;
	char	   *pk = NULL;
	char	   *pktype = NULL;
	char	   *sql;
	char	   *last = NULL;
	char	   *count = NULL;
	Datum		elems[2];
	MemoryContext caller = CurrentMemoryContext;

	if (!loaded)
		load_cache();
	v = (version >= 0 && version <= max_id) ? by_id[version] : NULL;
	if (v == NULL || v->kind != 'f' || v->nonexistent)
		ereport(ERROR, (errcode(ERRCODE_UNDEFINED_OBJECT), errmsg("trigger version %d is not a forward crossedition trigger", version)));
	relid = v->table;
	rel = quote_qualified_identifier(get_namespace_name(get_rel_namespace(relid)), get_rel_name(relid));

	if (SPI_connect() != SPI_OK_CONNECT)
		elog(ERROR, "pg_ebr: SPI_connect failed");
	{
		Oid			types[1] = {OIDOID};
		Datum		values[1] = {ObjectIdGetDatum(relid)};

		SPI_execute_with_args("SELECT attname::text FROM pg_attribute WHERE attrelid = $1 AND attnum > 0 "
							  "AND NOT attisdropped AND attgenerated = '' AND attidentity <> 'a' ORDER BY attnum LIMIT 1",
							  1, types, values, NULL, true, 1);
		if (SPI_processed != 1)
			elog(ERROR, "pg_ebr: no updatable column");
		col = MemoryContextStrdup(caller, SPI_getvalue(SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 1));
		if (batch > 0)
		{
			SPI_execute_with_args("SELECT a.attname::text, format_type(a.atttypid, a.atttypmod) FROM pg_index i "
								  "JOIN pg_attribute a ON a.attrelid = i.indrelid AND a.attnum = i.indkey[0] "
								  "WHERE i.indrelid = $1 AND i.indisprimary AND i.indnatts = 1",
								  1, types, values, NULL, true, 1);
			if (SPI_processed != 1)
				ereport(ERROR, (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
								errmsg("batched apply needs a single-column primary key on %s", rel)));
			pk = MemoryContextStrdup(caller, SPI_getvalue(SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 1));
			pktype = MemoryContextStrdup(caller, SPI_getvalue(SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 2));
		}
	}
	if (batch > 0)
		sql = psprintf("WITH b AS (SELECT %s AS k FROM %s WHERE %s ORDER BY 1 LIMIT %d), "
					   "u AS (UPDATE %s t SET %s = t.%s FROM b WHERE t.%s = b.k RETURNING t.%s AS k) "
					   "SELECT max(k)::text, count(*)::text FROM u",
					   quote_identifier(pk), rel,
					   after ? psprintf("%s > %s::%s", quote_identifier(pk), quote_literal_cstr(after), pktype) : "true",
					   batch, rel, quote_identifier(col), quote_identifier(col), quote_identifier(pk), quote_identifier(pk));
	else
		sql = psprintf("WITH u AS (UPDATE %s SET %s = %s RETURNING 1) SELECT NULL::text, count(*)::text FROM u",
					   rel, quote_identifier(col), quote_identifier(col));

	apply_version = version;
	PG_TRY();
	{
		if (SPI_execute(sql, false, 0) != SPI_OK_SELECT)
			elog(ERROR, "pg_ebr: apply failed");
		last = SPI_getvalue(SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 1);
		count = SPI_getvalue(SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 2);
		last = last ? MemoryContextStrdup(caller, last) : NULL;
		count = MemoryContextStrdup(caller, count ? count : "0");
	}
	PG_FINALLY();
	{
		apply_version = -1;
	}
	PG_END_TRY();
	SPI_finish();

	elems[0] = last ? CStringGetTextDatum(last) : (Datum) 0;
	elems[1] = CStringGetTextDatum(count);
	{
		bool		nulls[2] = {last == NULL, false};
		int			dims[1] = {2};
		int			lbs[1] = {1};

		PG_RETURN_ARRAYTYPE_P(construct_md_array(elems, nulls, 1, dims, lbs, TEXTOID, -1, false, TYPALIGN_INT));
	}
}

/* -------------------------------------------------------------------------------------------
 * ProcessUtility hook
 * -----------------------------------------------------------------------------------------*/

static ProcessUtility_hook_type prev_ProcessUtility = NULL;
static bool hooks_enabled = true;

static bool
hooks_active(void)
{
	const char *internal;

	/* never while an extension script runs (pg_ebr's own install or update included) */
	if (!hooks_enabled || !IsTransactionState() || creating_extension)
		return false;
	if (!OidIsValid(get_extension_oid("pg_ebr", true)))
		return false;
	/* pg_ebr's own DDL is never routed */
	internal = GetConfigOption("ebr.internal", true, false);
	if (internal != NULL && strcmp(internal, "on") == 0)
		return false;
	return true;
}

/* Run one SQL statement with up to two arguments; returns the first column of the first row as
 * a string allocated in the caller's memory context, or NULL. */
static char *
spi_value(const char *sql, int nargs, Oid *types, Datum *values)
{
	MemoryContext caller = CurrentMemoryContext;
	char	   *result = NULL;

	if (SPI_connect() != SPI_OK_CONNECT)
		elog(ERROR, "pg_ebr: SPI_connect failed");
	if (SPI_execute_with_args(sql, nargs, types, values, NULL, false, 1) < 0)
		elog(ERROR, "pg_ebr: SPI failed: %s", sql);
	if (SPI_processed > 0 && SPI_tuptable != NULL)
	{
		char	   *v = SPI_getvalue(SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 1);

		if (v != NULL)
			result = MemoryContextStrdup(caller, v);
	}
	SPI_finish();
	return result;
}

static void
actualize_if_inherited(Oid classid, Oid objid)
{
	Oid			types[2] = {OIDOID, OIDOID};
	Datum		values[2] = {ObjectIdGetDatum(classid), ObjectIdGetDatum(objid)};

	if (OidIsValid(objid))
		(void) spi_value("SELECT ebr._actualize_if_inherited($1, $2)", 2, types, values);
}

static void
guard_qualified_change(Oid classid, Oid objid)
{
	Oid			types[2] = {OIDOID, OIDOID};
	Datum		values[2] = {ObjectIdGetDatum(classid), ObjectIdGetDatum(objid)};

	if (OidIsValid(objid))
		(void) spi_value("SELECT ebr._guard_qualified_change($1, $2)", 2, types, values);
}

static bool
registered_trigger(Oid relid, const char *name)
{
	Oid			types[2] = {OIDOID, NAMEOID};
	Datum		values[2] = {ObjectIdGetDatum(relid), CStringGetDatum(name)};
	char	   *r = spi_value("SELECT ebr._is_registered_trigger($1::regclass, $2)", 2, types, values);

	return r != NULL && strcmp(r, "t") == 0;
}

/* DROP TRIGGER name ON table [, ...] with logical names. Returns true when handled here. */
static bool
handle_drop_trigger(DropStmt *stmt)
{
	ListCell   *lc;
	bool		any_logical = false;

	foreach(lc, stmt->objects)
	{
		List	   *names = (List *) lfirst(lc);
		char	   *trig = strVal(llast(names));
		RangeVar   *rv = makeRangeVarFromNameList(list_copy_head(names, list_length(names) - 1));
		Oid			relid = RangeVarGetRelid(rv, NoLock, true);

		if (OidIsValid(relid) && !OidIsValid(get_trigger_oid(relid, trig, true)) && registered_trigger(relid, trig))
			any_logical = true;
	}
	if (!any_logical)
		return false;

	foreach(lc, stmt->objects)
	{
		List	   *names = (List *) lfirst(lc);
		char	   *trig = strVal(llast(names));
		RangeVar   *rv = makeRangeVarFromNameList(list_copy_head(names, list_length(names) - 1));
		Oid			relid = RangeVarGetRelid(rv, NoLock, stmt->missing_ok);
		Oid			types[2] = {OIDOID, NAMEOID};
		Datum		values[2];
		char	   *visible;

		if (!OidIsValid(relid))
		{
			ereport(NOTICE, (errmsg("relation \"%s\" does not exist, skipping", rv->relname)));
			continue;
		}
		values[0] = ObjectIdGetDatum(relid);
		values[1] = CStringGetDatum(trig);
		if (OidIsValid(get_trigger_oid(relid, trig, true)))
		{
			/* a physical trigger name: drop it as PostgreSQL would (the event triggers apply) */
			(void) spi_value(psprintf("DROP TRIGGER %s ON %s", quote_identifier(trig),
									  quote_qualified_identifier(get_namespace_name(get_rel_namespace(relid)), get_rel_name(relid))),
							 0, NULL, NULL);
			continue;
		}
		visible = spi_value("SELECT (ebr._visible_trigger($1::regclass, $2)).version_id "
							"WHERE NOT coalesce((ebr._visible_trigger($1::regclass, $2)).nonexistent, true)",
							2, types, values);
		if (visible == NULL)
		{
			if (stmt->missing_ok)
				ereport(NOTICE, (errmsg("trigger \"%s\" for relation \"%s\" does not exist, skipping", trig, get_rel_name(relid))));
			else
				ereport(ERROR, (errcode(ERRCODE_UNDEFINED_OBJECT),
								errmsg("trigger \"%s\" for table \"%s\" does not exist in this edition", trig, get_rel_name(relid))));
			continue;
		}
		(void) spi_value("CALL ebr.drop_trigger($2, $1::regclass)", 2, types, values);
	}
	return true;
}

/* ALTER TABLE ... ENABLE / DISABLE TRIGGER name: translate a logical name. Modifies stmt. */
static void
route_alter_table(AlterTableStmt *stmt)
{
	ListCell   *lc;
	Oid			relid = RangeVarGetRelid(stmt->relation, NoLock, true);

	if (!OidIsValid(relid))
		return;
	if (get_rel_relkind(relid) == RELKIND_VIEW)
	{
		actualize_if_inherited(RelationRelationId, relid);
		return;
	}
	foreach(lc, stmt->cmds)
	{
		AlterTableCmd *cmd = (AlterTableCmd *) lfirst(lc);

		if ((cmd->subtype == AT_EnableTrig || cmd->subtype == AT_EnableAlwaysTrig ||
			 cmd->subtype == AT_EnableReplicaTrig || cmd->subtype == AT_DisableTrig) &&
			cmd->name != NULL && !OidIsValid(get_trigger_oid(relid, cmd->name, true)))
		{
			Oid			types[2] = {OIDOID, NAMEOID};
			Datum		values[2] = {ObjectIdGetDatum(relid), CStringGetDatum(cmd->name)};
			char	   *phys = spi_value("SELECT ebr._trigger_for_alter($1::regclass, $2)", 2, types, values);

			if (phys != NULL)
				cmd->name = phys;
		}
	}
}

static bool
editionable_object_type(ObjectType t)
{
	return t == OBJECT_FUNCTION || t == OBJECT_PROCEDURE || t == OBJECT_ROUTINE || t == OBJECT_AGGREGATE ||
		t == OBJECT_VIEW || t == OBJECT_TYPE || t == OBJECT_DOMAIN;
}

static void
actualize_object_reference(ObjectType objtype, Node *object)
{
	Relation	rel = NULL;
	ObjectAddress addr;

	if (!editionable_object_type(objtype) || object == NULL)
		return;
	addr = get_object_address(objtype, object, &rel, AccessShareLock, true);
	if (rel != NULL)
		relation_close(rel, NoLock);
	actualize_if_inherited(addr.classId, addr.objectId);
}

static void
route_grant(GrantStmt *stmt)
{
	ListCell   *lc;

	if (stmt->targtype != ACL_TARGET_OBJECT)
		return;
	foreach(lc, stmt->objects)
	{
		Node	   *obj = (Node *) lfirst(lc);
		Oid			classid = InvalidOid;
		Oid			objid = InvalidOid;
		bool		qualified = false;

		switch (stmt->objtype)
		{
			case OBJECT_FUNCTION:
			case OBJECT_PROCEDURE:
			case OBJECT_ROUTINE:
				{
					ObjectWithArgs *owa = (ObjectWithArgs *) obj;

					classid = ProcedureRelationId;
					objid = LookupFuncWithArgs(stmt->objtype, owa, true);
					qualified = list_length(owa->objname) > 1;
					break;
				}
			case OBJECT_TABLE:
				{
					RangeVar   *rv = (RangeVar *) obj;

					classid = RelationRelationId;
					objid = RangeVarGetRelid(rv, NoLock, true);
					if (OidIsValid(objid) && get_rel_relkind(objid) != RELKIND_VIEW)
						objid = InvalidOid;
					qualified = rv->schemaname != NULL;
					break;
				}
			case OBJECT_TYPE:
			case OBJECT_DOMAIN:
				{
					List	   *names = (List *) obj;

					classid = TypeRelationId;
					objid = LookupTypeNameOid(NULL, makeTypeNameFromNameList(names), true);
					qualified = list_length(names) > 1;
					break;
				}
			default:
				return;
		}
		if (!OidIsValid(objid))
			continue;
		if (qualified)
			guard_qualified_change(classid, objid);
		else
			actualize_if_inherited(classid, objid);
	}
}

static void
ebr_ProcessUtility(PlannedStmt *pstmt, const char *queryString, bool readOnlyTree,
				   ProcessUtilityContext context, ParamListInfo params,
				   QueryEnvironment *queryEnv, DestReceiver *dest, QueryCompletion *qc)
{
	if (hooks_active())
	{
		Node	   *parsetree;

		if (readOnlyTree)
		{
			pstmt = copyObject(pstmt);
			readOnlyTree = false;
		}
		parsetree = pstmt->utilityStmt;
		switch (nodeTag(parsetree))
		{
			case T_DropStmt:
				if (((DropStmt *) parsetree)->removeType == OBJECT_TRIGGER &&
					handle_drop_trigger((DropStmt *) parsetree))
				{
					if (qc)
						SetQueryCompletion(qc, CMDTAG_DROP_TRIGGER, 0);
					return;
				}
				break;
			case T_AlterTableStmt:
				route_alter_table((AlterTableStmt *) parsetree);
				break;
			case T_AlterFunctionStmt:
				{
					AlterFunctionStmt *s = (AlterFunctionStmt *) parsetree;

					actualize_object_reference(s->objtype, (Node *) s->func);
					break;
				}
			case T_CommentStmt:
				{
					CommentStmt *s = (CommentStmt *) parsetree;

					actualize_object_reference(s->objtype, s->object);
					break;
				}
			case T_AlterOwnerStmt:
				{
					AlterOwnerStmt *s = (AlterOwnerStmt *) parsetree;

					actualize_object_reference(s->objectType, s->object);
					break;
				}
			case T_GrantStmt:
				route_grant((GrantStmt *) parsetree);
				break;
			default:
				break;
		}
	}
	if (prev_ProcessUtility)
		prev_ProcessUtility(pstmt, queryString, readOnlyTree, context, params, queryEnv, dest, qc);
	else
		standard_ProcessUtility(pstmt, queryString, readOnlyTree, context, params, queryEnv, dest, qc);
}

/* -------------------------------------------------------------------------------------------
 * post_parse_analyze hook: schema-qualified references follow the edition
 * -----------------------------------------------------------------------------------------*/

static post_parse_analyze_hook_type prev_post_parse_analyze = NULL;
static int	analyze_depth = 0;

typedef struct ResolveEntry
{
	Oid			key[2];			/* classid, objid */
	Oid			visible;
} ResolveEntry;

static HTAB *resolve_cache = NULL;
static char *resolve_path = NULL;
static Oid	resolve_user = InvalidOid;
static Oid *base_schemas = NULL;
static int	n_base_schemas = -1;

static void
resolve_reset(void)
{
	if (resolve_cache != NULL)
	{
		hash_destroy(resolve_cache);
		resolve_cache = NULL;
	}
	if (resolve_path != NULL)
	{
		pfree(resolve_path);
		resolve_path = NULL;
	}
	n_base_schemas = -1;
}

static void
resolve_inval_syscache(Datum arg, int cacheid, uint32 hashvalue)
{
	resolve_reset();
}

static void
resolve_inval_relcache(Datum arg, Oid relid)
{
	resolve_reset();
}

static void
resolve_prepare(void)
{
	const char *path = namespace_search_path ? namespace_search_path : "";

	if (resolve_cache != NULL && resolve_path != NULL && resolve_user == GetUserId() && strcmp(path, resolve_path) == 0)
		return;
	resolve_reset();
	{
		HASHCTL		ctl;

		memset(&ctl, 0, sizeof(ctl));
		ctl.keysize = sizeof(Oid) * 2;
		ctl.entrysize = sizeof(ResolveEntry);
		ctl.hcxt = TopMemoryContext;
		resolve_cache = hash_create("pg_ebr resolve", 64, &ctl, HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
	}
	resolve_path = MemoryContextStrdup(TopMemoryContext, path);
	resolve_user = GetUserId();
	{
		char	   *arr = spi_value("SELECT array_to_string(ebr._base_schema_oids(), ',')", 0, NULL, NULL);
		char	   *tok;
		char	   *save = NULL;

		if (base_schemas == NULL)
			base_schemas = MemoryContextAlloc(TopMemoryContext, sizeof(Oid) * 64);
		n_base_schemas = 0;
		if (arr != NULL)
			for (tok = strtok_r(arr, ",", &save); tok != NULL && n_base_schemas < 64; tok = strtok_r(NULL, ",", &save))
				base_schemas[n_base_schemas++] = (Oid) strtoul(tok, NULL, 10);
	}
}

static bool
in_base_schema(Oid nsp)
{
	for (int i = 0; i < n_base_schemas; i++)
		if (base_schemas[i] == nsp)
			return true;
	return false;
}

/* The visible version for (classid, objid); InvalidOid when it does not exist in this edition. */
static Oid
visible_version(Oid classid, Oid objid)
{
	Oid			key[2] = {classid, objid};
	bool		found;
	ResolveEntry *e = hash_search(resolve_cache, key, HASH_ENTER, &found);

	if (!found)
	{
		Oid			types[2] = {OIDOID, OIDOID};
		Datum		values[2] = {ObjectIdGetDatum(classid), ObjectIdGetDatum(objid)};
		char	   *r;

		e->visible = objid;		/* in case the lookup fails */
		r = spi_value("SELECT ebr._visible_version_oid($1, $2)", 2, types, values);
		/* the SPI call may have reset the cache through an invalidation */
		if (resolve_cache == NULL)
			return r == NULL ? InvalidOid : (Oid) strtoul(r, NULL, 10);
		e = hash_search(resolve_cache, key, HASH_ENTER, &found);
		e->visible = r == NULL ? InvalidOid : (Oid) strtoul(r, NULL, 10);
	}
	return e->visible;
}

static Oid
swap_function(Oid funcid)
{
	Oid			nsp = get_func_namespace(funcid);
	Oid			vis;

	if (!in_base_schema(nsp))
		return funcid;
	vis = visible_version(ProcedureRelationId, funcid);
	if (vis == funcid)
		return funcid;
	if (!OidIsValid(vis))
		ereport(ERROR, (errcode(ERRCODE_UNDEFINED_FUNCTION),
						errmsg("function %s does not exist in this edition", format_procedure(funcid)),
						errdetail("It was dropped in the current edition. Oracle equivalent: ORA-00904")));
	if (get_func_rettype(vis) != get_func_rettype(funcid) || get_func_retset(vis) != get_func_retset(funcid))
		ereport(ERROR, (errcode(ERRCODE_INVALID_OBJECT_DEFINITION),
						errmsg("the version of %s in this edition has a different result type", format_procedure(funcid)),
						errhint("Refer to it without the schema name.")));
	return vis;
}

static bool
same_shape(Oid a, Oid b)
{
	Relation	ra = relation_open(a, AccessShareLock);
	Relation	rb = relation_open(b, AccessShareLock);
	TupleDesc	da = RelationGetDescr(ra);
	TupleDesc	db = RelationGetDescr(rb);
	bool		same = da->natts == db->natts;

	for (int i = 0; same && i < da->natts; i++)
	{
		Form_pg_attribute x = TupleDescAttr(da, i);
		Form_pg_attribute y = TupleDescAttr(db, i);

		same = x->attisdropped == y->attisdropped && x->atttypid == y->atttypid &&
			strcmp(NameStr(x->attname), NameStr(y->attname)) == 0;
	}
	relation_close(rb, AccessShareLock);
	relation_close(ra, AccessShareLock);
	return same;
}

static bool resolve_walker(Node *node, void *context);

static void
resolve_query(Query *query)
{
	ListCell   *lc;

	foreach(lc, query->rtable)
	{
		RangeTblEntry *rte = (RangeTblEntry *) lfirst(lc);
		Oid			vis;

		if (rte->rtekind != RTE_RELATION || rte->relkind != RELKIND_VIEW || !in_base_schema(get_rel_namespace(rte->relid)))
			continue;
		vis = visible_version(RelationRelationId, rte->relid);
		if (vis == rte->relid)
			continue;
		if (!OidIsValid(vis))
			ereport(ERROR, (errcode(ERRCODE_UNDEFINED_TABLE),
							errmsg("relation \"%s.%s\" does not exist in this edition",
								   get_namespace_name(get_rel_namespace(rte->relid)), get_rel_name(rte->relid)),
							errdetail("It was dropped in the current edition. Oracle equivalent: ORA-00942")));
		if (!same_shape(rte->relid, vis))
			ereport(ERROR, (errcode(ERRCODE_INVALID_OBJECT_DEFINITION),
							errmsg("the version of view %s.%s in this edition has different columns",
								   get_namespace_name(get_rel_namespace(rte->relid)), get_rel_name(rte->relid)),
							errhint("Refer to it without the schema name.")));
		if (rte->perminfoindex != 0)
			getRTEPermissionInfo(query->rteperminfos, rte)->relid = vis;
		rte->relid = vis;
	}
	if (query->commandType == CMD_UTILITY && query->utilityStmt != NULL && IsA(query->utilityStmt, CallStmt))
		(void) resolve_walker((Node *) ((CallStmt *) query->utilityStmt)->funcexpr, NULL);
	(void) query_tree_walker(query, resolve_walker, NULL, 0);
}

static bool
resolve_walker(Node *node, void *context)
{
	if (node == NULL)
		return false;
	if (IsA(node, Query))
	{
		resolve_query((Query *) node);
		return false;
	}
	if (IsA(node, FuncExpr))
	{
		FuncExpr   *f = (FuncExpr *) node;

		f->funcid = swap_function(f->funcid);
	}
	return expression_tree_walker(node, resolve_walker, context);
}

static void
ebr_post_parse_analyze(ParseState *pstate, Query *query, JumbleState *jstate)
{
	bool		pushed = false;

	if (prev_post_parse_analyze)
		prev_post_parse_analyze(pstate, query, jstate);

	if (analyze_depth > 0 || !hooks_active())
		return;
	/* only statements that can name functions and views: DML, SELECT and CALL */
	if (query->commandType == CMD_UTILITY &&
		(query->utilityStmt == NULL || !IsA(query->utilityStmt, CallStmt)))
		return;
	analyze_depth++;
	PG_TRY();
	{
		/* parse analysis may run before the statement's snapshot exists */
		if (!ActiveSnapshotSet())
		{
			PushActiveSnapshot(GetTransactionSnapshot());
			pushed = true;
		}
		resolve_prepare();
		if (n_base_schemas > 0)
			resolve_query(query);
		if (pushed)
		{
			PopActiveSnapshot();
			pushed = false;
		}
	}
	PG_FINALLY();
	{
		analyze_depth--;
	}
	PG_END_TRY();
}

void
_PG_init(void)
{
	DefineCustomBoolVariable("ebr.hooks",
							 "pg_ebr DDL routing and edition-aware resolution of schema-qualified names.",
							 "Off: native DDL on inherited objects is refused by the event triggers instead of actualizing, and schema-qualified names mean the root edition.",
							 &hooks_enabled, true, PGC_SUSET, 0, NULL, NULL, NULL);
	prev_ProcessUtility = ProcessUtility_hook;
	ProcessUtility_hook = ebr_ProcessUtility;
	prev_needs_fmgr_hook = needs_fmgr_hook;
	needs_fmgr_hook = ebr_needs_fmgr_hook;
	prev_fmgr_hook = fmgr_hook;
	fmgr_hook = ebr_fmgr_hook;
	prev_post_parse_analyze = post_parse_analyze_hook;
	post_parse_analyze_hook = ebr_post_parse_analyze;
	CacheRegisterSyscacheCallback(PROCOID, resolve_inval_syscache, (Datum) 0);
	CacheRegisterRelcacheCallback(resolve_inval_relcache, (Datum) 0);
}
