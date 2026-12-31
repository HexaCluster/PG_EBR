/*
 * pg_ebr.c: the C part of pg_ebr (Oracle Edition-Based Redefinition for PostgreSQL).
 * No PostgreSQL core changes and no new hooks: only existing extension APIs and hooks.
 *
 * 1. ebr.trigger_fires(version_id): the WHEN condition of every editioned trigger version.
 *    Computed from a per-backend in-memory copy of the trigger registry and edition tree.
 *    - Registry and edition tree are reloaded after a relcache invalidation of ebr.registry_gen.
 *      Every statement that changes ebr.edition, ebr.layer, ebr.enabled_schema, ebr.setting,
 *      ebr.use_grant, ebr.role_default or ebr.trigger_version touches that table (statement trigger in 95_packaging.sql), and
 *      PostgreSQL delivers the invalidation to every backend.
 *    - The session edition is recomputed when search_path, the current or the outer user, a role
 *      membership or the registry changes.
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
 * 3. Row triggers on editioning views (R-21): created on the base table running the wrapper
 *    ebr._ev_trigger, which fires only for DML through the editioning view (tracked by the
 *    ExecutorStart / ExecutorFinish hooks) and converts rows to the view's columns and back.
 *
 * 4. post_parse_analyze hook (same switch): references to editioned functions, procedures and
 *    views that resolved to the root version in a base schema (schema-qualified names) are
 *    swapped for the version the session's edition sees (R-10). A version with a different shape
 *    (columns, result type) is refused.
 *
 * Decisions are made by SQL helpers in the install script; this file only routes. Load the
 * library in every session with shared_preload_libraries (or session_preload_libraries) so that
 * the hooks are active from the first statement.
 */
#include "postgres.h"

#include "access/genam.h"
#include "access/relation.h"
#include "catalog/indexing.h"
#include "catalog/namespace.h"
#include "catalog/objectaddress.h"
#include "catalog/pg_aggregate.h"
#include "catalog/pg_class.h"
#include "catalog/pg_trigger.h"
#include "catalog/pg_namespace.h"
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
#include "funcapi.h"
#include "storage/lmgr.h"
#include "utils/acl.h"
#include "rewrite/prs2lock.h"
#include "access/heapam.h"
#include "executor/executor.h"
#include "access/xact.h"
#include "access/htup_details.h"
#include "parser/parse_func.h"
#include "parser/parse_type.h"
#include "parser/parsetree.h"
#include "tcop/utility.h"
#include "utils/array.h"
#include "utils/builtins.h"
#include "utils/fmgroids.h"
#include "utils/guc.h"
#include "utils/inval.h"
#include "utils/lsyscache.h"
#include "utils/memutils.h"

#include "ebr_common.h"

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
	char	   *ev_name;		/* editioning view of a row trigger declared on it, or NULL */
	char	   *name;			/* logical trigger name */
	Oid			trigger_oid;	/* physical trigger */
	int8		memo;			/* regular-version dispatch memo: -1 unknown */
} Version;

static MemoryContext cache_cxt = NULL;
static bool loaded = false;
static bool cache_loading = false;
static int cache_spi_depth = 0;
static uint64 cache_generation = 0;
static bool callback_registered = false;
static Oid	gen_relid = InvalidOid;

static int	n_editions = 0;
static char **ed_names = NULL;
static int *ed_parent = NULL;

static int	n_versions = 0;
static Version *versions = NULL;
static Version **by_id = NULL;		/* sorted by version id, for binary search */
static int *group_start = NULL;
static int *group_len = NULL;

/* crossedition trigger functions: oid -> (kind, edition); XFUNC_AMBIGUOUS marks a function that is
 * registered in more than one context */
#define XFUNC_AMBIGUOUS '!'
static int	n_xfuncs = 0;
static Oid *xfunc_oid = NULL;
static char *xfunc_kind = NULL;
static int *xfunc_ed = NULL;

/* context stack, pushed by the fmgr hook while a crossedition body runs */
#define MAX_XT_DEPTH 64
static int	xt_depth = 0;
static char xt_kind[MAX_XT_DEPTH];
static char xt_edition[MAX_XT_DEPTH][NAMEDATALEN];	/* a name: indexes change when the cache is loaded again */

/* apply mode: the version being applied by ebr._apply_forward(), or -1 */
static int32 apply_version = -1;

/* editioning views: view oid -> (table oid, name) */
static int	n_evs = 0;
static Oid *ev_view_oid = NULL;
static Oid *ev_table_oid = NULL;
static char **ev_view_name = NULL;

static int		sess_ed = -1;
static uint64	sess_generation = 0;
static bool		sess_valid = false;

/* What sess_ed was computed from. Anything else it depends on (USE grants, default editions, the
 * edition tree) is in the registry, so a change bumps cache_generation; role memberships and
 * attributes bump sess_auth_generation. */
static char    *sess_path = NULL;
static Oid		sess_user = InvalidOid;
static Oid		sess_outer_user = InvalidOid;
static uint64	sess_auth_seen = 0;
static uint64	sess_auth_generation = 0;

static void
auth_inval_callback(Datum arg, int cacheid, uint32 hashvalue)
{
	sess_auth_generation++;
}

static void
inval_callback(Datum arg, Oid relid)
{
	if (relid == InvalidOid || relid == gen_relid)
	{
		loaded = false;
		cache_generation++;
	}
}

static int
ed_index(const char *name)
{
	for (int i = 0; i < n_editions; i++)
		if (strcmp(ed_names[i], name) == 0)
			return i;
	return -1;
}

static int
version_ptr_cmp(const void *a, const void *b)
{
	Version *const *va = (Version *const *) a;
	Version *const *vb = (Version *const *) b;

	if ((*va)->id < (*vb)->id)
		return -1;
	if ((*va)->id > (*vb)->id)
		return 1;
	return 0;
}

/* IDs are registry data, not array offsets.  Keep them out of allocation
 * sizes and look them up in the sorted pointer array instead. */
static Version *
find_version(int32 id)
{
	int			lo = 0,
				hi = n_versions - 1;

	if (id <= 0 || by_id == NULL)
		return NULL;
	while (lo <= hi)
	{
		int			mid = lo + (hi - lo) / 2;
		Version    *v = by_id[mid];

		if (v->id == id)
			return v;
		if (v->id < id)
			lo = mid + 1;
		else
			hi = mid - 1;
	}
	return NULL;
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
	uint64		generation;
	int			path_level;

	if (!callback_registered)
	{
		CacheRegisterRelcacheCallback(inval_callback, (Datum) 0);
		callback_registered = true;
	}
	if (cache_cxt == NULL)
		cache_cxt = AllocSetContextCreate(TopMemoryContext, "pg_ebr cache", ALLOCSET_SMALL_SIZES);
	else
		MemoryContextReset(cache_cxt);
	sess_valid = false;
	sess_ed = -1;
	n_xfuncs = 0;
	n_evs = 0;

	/* Do not publish a partially loaded cache.  An invalidation arriving
	 * during loading is handled by the callback and forces another reload. */
	generation = cache_generation;
	loaded = false;
	gen_relid = get_relname_relid("registry_gen", get_namespace_oid("ebr", false));

	/* As for a catalog, read what is committed now. The active snapshot can be older than the change
	 * that made this load necessary (REPEATABLE READ, or a statement that waited for a lock): the
	 * cache would then stay wrong until the next change. */
	PushActiveSnapshot(GetCatalogSnapshot(gen_relid));
	path_level = ebr_safe_path_begin();
	if (SPI_connect() != SPI_OK_CONNECT)
		elog(ERROR, "pg_ebr: SPI_connect failed");

	ret = SPI_execute("SELECT edition_name, parent_name FROM ebr.edition", true, 0);
	if (ret != SPI_OK_SELECT)
		elog(ERROR, "pg_ebr: cannot read ebr.edition");
	if (SPI_processed > INT_MAX)
		elog(ERROR, "pg_ebr: too many editions to cache");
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

	ret = SPI_execute("SELECT version_id, table_oid::oid, trigger_name::text, edition_name, kind, nonexistent, ev_view_name::text, trigger_oid "
					  "FROM ebr.trigger_version ORDER BY table_oid::oid, trigger_name", true, 0);
	if (ret != SPI_OK_SELECT)
		elog(ERROR, "pg_ebr: cannot read ebr.trigger_version");
	if (SPI_processed > INT_MAX)
		elog(ERROR, "pg_ebr: too many trigger versions to cache");
	n_versions = (int) SPI_processed;
	versions = MemoryContextAllocZero(cache_cxt, sizeof(Version) * Max(n_versions, 1));
	group_start = MemoryContextAllocZero(cache_cxt, sizeof(int) * Max(n_versions, 1));
	group_len = MemoryContextAllocZero(cache_cxt, sizeof(int) * Max(n_versions, 1));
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
			if (v->id <= 0)
				ereport(ERROR,
						(errcode(ERRCODE_DATA_CORRUPTED),
						 errmsg("pg_ebr: invalid trigger version id %d", v->id)));
			v->memo = -1;
			v->table = DatumGetObjectId(SPI_getbinval(tup, desc, 2, &isnull));
			v->edition = ed_index(ed);
			v->kind = strcmp(kind, "regular") == 0 ? 'r' : (strcmp(kind, "forward") == 0 ? 'f' : 'v');
			v->nonexistent = DatumGetBool(SPI_getbinval(tup, desc, 6, &isnull));
			v->ev_name = spi_text(tup, desc, 7);
			v->name = name;
			v->trigger_oid = DatumGetObjectId(SPI_getbinval(tup, desc, 8, &isnull));
			if (isnull)
				v->trigger_oid = InvalidOid;
			if (i == 0 || v->table != prev_table || strcmp(name, prev_name) != 0)
			{
				group_start[n_groups] = i;
				n_groups++;
			}
			v->group = n_groups - 1;
			group_len[n_groups - 1]++;
			prev_table = v->table;
			prev_name = name;
		}
	}
	ret = SPI_execute("SELECT view_oid::oid, table_oid::oid, view_name::text FROM ebr.editioning_view", true, 0);
	if (ret != SPI_OK_SELECT)
		elog(ERROR, "pg_ebr: cannot read ebr.editioning_view");
	n_evs = (int) SPI_processed;
	ev_view_oid = MemoryContextAllocZero(cache_cxt, sizeof(Oid) * Max(n_evs, 1));
	ev_table_oid = MemoryContextAllocZero(cache_cxt, sizeof(Oid) * Max(n_evs, 1));
	ev_view_name = MemoryContextAllocZero(cache_cxt, sizeof(char *) * Max(n_evs, 1));
	for (int i = 0; i < n_evs; i++)
	{
		bool		isnull;

		ev_view_oid[i] = DatumGetObjectId(SPI_getbinval(SPI_tuptable->vals[i], SPI_tuptable->tupdesc, 1, &isnull));
		ev_table_oid[i] = DatumGetObjectId(SPI_getbinval(SPI_tuptable->vals[i], SPI_tuptable->tupdesc, 2, &isnull));
		ev_view_name[i] = spi_text(SPI_tuptable->vals[i], SPI_tuptable->tupdesc, 3);
	}

	ret = SPI_execute("SELECT tg.tgfoid, tv.kind, tv.edition_name "
					  "FROM ebr.trigger_version tv JOIN pg_catalog.pg_trigger tg ON tg.oid = tv.trigger_oid "
					  "WHERE tv.kind <> 'regular' AND NOT tv.nonexistent ORDER BY tg.tgfoid, tv.version_id", true, 0);
	if (ret != SPI_OK_SELECT)
		elog(ERROR, "pg_ebr: cannot read crossedition functions");
	if (SPI_processed > INT_MAX)
		elog(ERROR, "pg_ebr: too many crossedition functions to cache");
	{
		int			n_rows = (int) SPI_processed;

		n_xfuncs = 0;
		xfunc_oid = MemoryContextAllocZero(cache_cxt, sizeof(Oid) * Max(n_rows, 1));
		xfunc_kind = MemoryContextAllocZero(cache_cxt, sizeof(char) * Max(n_rows, 1));
		xfunc_ed = MemoryContextAllocZero(cache_cxt, sizeof(int) * Max(n_rows, 1));
		for (int i = 0; i < n_rows; i++)
		{
			bool		isnull;
			Oid			fn = DatumGetObjectId(SPI_getbinval(SPI_tuptable->vals[i], SPI_tuptable->tupdesc, 1, &isnull));
			char	   *kind = SPI_getvalue(SPI_tuptable->vals[i], SPI_tuptable->tupdesc, 2);
			char	   *ed = SPI_getvalue(SPI_tuptable->vals[i], SPI_tuptable->tupdesc, 3);
			char		k = strcmp(kind, "forward") == 0 ? 'f' : 'v';
			int			e = ed_index(ed);
			int			j;

			for (j = 0; j < n_xfuncs; j++)
				if (xfunc_oid[j] == fn)
					break;
			if (j < n_xfuncs)
			{
				/* One fmgr invocation has only a function OID: a function used in
				 * two contexts is ambiguous.  Only that function is refused, when
				 * it is called; an error here would fail every query. */
				if (xfunc_kind[j] != k || xfunc_ed[j] != e)
					xfunc_kind[j] = XFUNC_AMBIGUOUS;
				continue;
			}
			xfunc_oid[n_xfuncs] = fn;
			xfunc_kind[n_xfuncs] = k;
			xfunc_ed[n_xfuncs] = e;
			n_xfuncs++;
		}
	}

	/* A regular trigger sharing a function with a crossedition trigger is
	 * ambiguous too: the fmgr hook only receives the function OID. */
	ret = SPI_execute("SELECT DISTINCT tg.tgfoid FROM ebr.trigger_version tv"
					  " JOIN pg_catalog.pg_trigger tg ON tg.oid = tv.trigger_oid"
					  " WHERE NOT tv.nonexistent AND tv.kind <> 'regular'"
					  "   AND EXISTS (SELECT 1 FROM ebr.trigger_version rt"
					  "               JOIN pg_catalog.pg_trigger rgt ON rgt.oid = rt.trigger_oid"
					  "               WHERE rgt.tgfoid = tg.tgfoid AND rt.kind = 'regular' AND NOT rt.nonexistent)", true, 0);
	if (ret != SPI_OK_SELECT)
		elog(ERROR, "pg_ebr: cannot read trigger function contexts");
	for (uint64 i = 0; i < SPI_processed; i++)
	{
		bool		isnull;
		Oid			fn = DatumGetObjectId(SPI_getbinval(SPI_tuptable->vals[i], SPI_tuptable->tupdesc, 1, &isnull));

		for (int j = 0; j < n_xfuncs; j++)
			if (xfunc_oid[j] == fn)
				xfunc_kind[j] = XFUNC_AMBIGUOUS;
	}

	by_id = MemoryContextAllocZero(cache_cxt, sizeof(Version *) * Max(n_versions, 1));
	for (int i = 0; i < n_versions; i++)
		by_id[i] = &versions[i];
	qsort(by_id, n_versions, sizeof(Version *), version_ptr_cmp);

	SPI_finish();
	ebr_safe_path_end(path_level);
	PopActiveSnapshot();
	loaded = (generation == cache_generation);
}

/*
 * Load the registry if it may have changed. An invalidation can arrive while SPI is loading it:
 * what was loaded is complete and was committed when the load began, so it is used, as PostgreSQL
 * does for its own caches, but "loaded" stays false and the next call loads it again. The arrays
 * are only valid until the next query: look things up again after running one.
 */
static void
ensure_cache(void)
{
	if (loaded)
		return;
	if (cache_loading)
		elog(ERROR, "pg_ebr: recursive registry cache load");
	cache_loading = true;
	PG_TRY();
	{
		load_cache();
	}
	PG_FINALLY();
	{
		cache_loading = false;
	}
	PG_END_TRY();
}

/* The session edition, derived exactly as the PL/pgSQL version does (ebr.current_edition()). */
static void
refresh_session(void)
{
	uint64		generation;
	uint64		auth_seen;
	char	   *volatile edition = NULL;

	/* Called for every row and trigger version: compare what the answer depends on, and ask
	 * ebr_current_edition() only when it changed. That runs queries, which can run fmgr hooks; the
	 * depth guard prevents a nested hook from resetting the cache underneath this call. */
	if (sess_valid && loaded && sess_generation == cache_generation &&
		sess_auth_seen == sess_auth_generation &&
		sess_user == GetUserId() && sess_outer_user == GetOuterUserId() &&
		sess_path != NULL && namespace_search_path != NULL && strcmp(sess_path, namespace_search_path) == 0)
		return;

	/* taken first: a change that arrives from here on makes the next call start again */
	generation = cache_generation;
	auth_seen = sess_auth_generation;
	cache_spi_depth++;
	PG_TRY();
	{
		edition = ebr_current_edition();
	}
	PG_FINALLY();
	{
		cache_spi_depth--;
	}
	PG_END_TRY();

	/* no query from here on, so the cache stays the same for the caller */
	ensure_cache();
	sess_ed = ed_index(edition);
	if (sess_ed < 0)
		elog(ERROR, "pg_ebr: edition %s is not in the registry", edition);
	for (int i = 0; i < n_versions; i++)
		versions[i].memo = -1;
	if (sess_path == NULL || strcmp(sess_path, namespace_search_path) != 0)
	{
		char	   *copy = MemoryContextStrdup(TopMemoryContext, namespace_search_path);

		if (sess_path != NULL)
			pfree(sess_path);
		sess_path = copy;
	}
	sess_user = GetUserId();
	sess_outer_user = GetOuterUserId();
	sess_auth_seen = auth_seen;
	sess_generation = generation;
	sess_valid = true;
}

static Oid	dml_via_view(Oid table, const char *ev_name);
static Oid	root_trigger(Oid trigger, Oid *table);

PG_FUNCTION_INFO_V1(ebr_trigger_fires);

Datum
ebr_trigger_fires(PG_FUNCTION_ARGS)
{
	int32		id = PG_GETARG_INT32(0);
	Version    *v;

	ensure_cache();
	v = find_version(id);
	if (v == NULL || v->nonexistent)
		PG_RETURN_BOOL(false);

	/* R-29: apply mode has priority over the surrounding trigger context.
	 * Nested apply is rejected by ebr_apply_forward(), so this is deterministic. */
	if (apply_version >= 0)
		PG_RETURN_BOOL(apply_version == id);

	/* R-28: DML issued from a crossedition trigger body (context from the fmgr hook) */
	if (xt_depth > 0)
	{
		char		kind = xt_kind[xt_depth - 1];
		int			ctx_ed = ed_index(xt_edition[xt_depth - 1]);

		if (v->kind == 'r' || v->kind != kind || ctx_ed < 0)
			PG_RETURN_BOOL(false);
		if (kind == 'f')		/* forward triggers of editions below the body's edition */
			PG_RETURN_BOOL(v->edition != ctx_ed && chain_pos(ctx_ed, v->edition) >= 0);
		/* reverse triggers of editions above it */
		PG_RETURN_BOOL(v->edition != ctx_ed && chain_pos(v->edition, ctx_ed) >= 0);
	}

	/* refresh_session() can load the cache again: the Version found above is not valid any more */
	refresh_session();
	v = find_version(id);
	if (v == NULL || v->nonexistent)
		PG_RETURN_BOOL(false);
	if (v->kind == 'f')			/* R-25 */
		PG_RETURN_BOOL(v->edition != sess_ed && chain_pos(sess_ed, v->edition) >= 0);
	if (v->kind == 'v')
		PG_RETURN_BOOL(chain_pos(v->edition, sess_ed) >= 0);

	/* R-19: the nearest regular version of this logical trigger in the session chain */
	if (v->memo < 0)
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
		v->memo = (best_id == id) ? 1 : 0;
	}
	if (v->memo != 1)
		PG_RETURN_BOOL(false);
	/* R-21: a row trigger declared on an editioning view fires only for DML through it */
	if (v->ev_name != NULL)
	{
		Oid			via = dml_via_view(v->table, v->ev_name);

		PG_RETURN_BOOL(OidIsValid(via) && strcmp(get_rel_name(via), v->ev_name) == 0);
	}
	PG_RETURN_BOOL(true);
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

/*
 * Make every backend re-plan cached plans that used an object version (C, pg_ebr.c; L-21).
 * Recorded here, sent by _flush_plan_invalidations at the end of pg_ebr's processing.
 */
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

/*
 * Can the registry be read? Not while an extension script runs, and not during pg_upgrade: it
 * creates the extension without its members, then adds them one by one, and restores the schema
 * without running any trigger.
 */
static bool
registry_available(void)
{
	return !IsBinaryUpgrade && IsTransactionState() && !creating_extension &&
		OidIsValid(get_extension_oid("pg_ebr", true));
}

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
	if (!registry_available())
		return false;
	/* A registry invalidation may have unloaded the cache since the previous
	 * call.  Load it here rather than failing open and losing the context,
	 * except while another cache/SPI operation is already in progress. */
	if (cache_loading || cache_spi_depth > 0)
		return false;
	ensure_cache();
	return xfunc_index(fn) >= 0;
}

static void
ebr_fmgr_hook(FmgrHookEventType event, FmgrInfo *flinfo, Datum *private)
{
	int			i;

	if (event == FHET_START)
	{
		*private = Int32GetDatum(0);
		if (!cache_loading && cache_spi_depth == 0 && registry_available())
		{
			ensure_cache();
			i = xfunc_index(flinfo->fn_oid);
			if (i >= 0)
			{
				/* Fail closed, for this function only: every other query keeps
				 * working, including the DROP TRIGGER that repairs it. */
				if (xfunc_kind[i] == XFUNC_AMBIGUOUS)
					ereport(ERROR,
							(errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
							 errmsg("trigger function %s is used in more than one trigger context", format_procedure(flinfo->fn_oid)),
							 errhint("Drop one of its triggers, or give each edition and direction its own function.")));
				if (xt_depth >= MAX_XT_DEPTH)
					elog(ERROR, "pg_ebr: too many nested crossedition trigger calls");
				xt_kind[xt_depth] = xfunc_kind[i];
				strlcpy(xt_edition[xt_depth], xfunc_ed[i] >= 0 ? ed_names[xfunc_ed[i]] : "", NAMEDATALEN);
				xt_depth++;
				*private = Int32GetDatum(1);
			}
		}
	}
	else if (event == FHET_END || event == FHET_ABORT)
	{
		/* Pop based on this invocation's private flag, not on the current
		 * cache: invalidation during the body must not leak xt_depth. */
		if (DatumGetInt32(*private) == 1 && xt_depth > 0)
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
 * library only while it runs. Returns {last key, rows}: the last key of the batch, NULL when there
 * was no row left, and the rows updated. Without batch_size the whole table is updated.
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
	StringInfoData set;
	Oid			trigger_oid;
	char	   *trigger_name;
	char	   *pk = NULL;
	char	   *pktype = NULL;
	char	   *edition_name = NULL;
	char	   *sql;
	char	   *last = NULL;
	char	   *count = NULL;
	Datum		elems[2];
	MemoryContext caller = CurrentMemoryContext;
	int32		previous_apply = apply_version;

	if (apply_version >= 0)
		ereport(ERROR,
				(errcode(ERRCODE_ACTIVE_SQL_TRANSACTION),
				 errmsg("nested crossedition trigger apply is not supported")));
	if (!PG_ARGISNULL(1) && batch <= 0)
		ereport(ERROR,
				(errcode(ERRCODE_INVALID_PARAMETER_VALUE),
				 errmsg("batch_size must be greater than zero")));
	ensure_cache();
	v = find_version(version);
	if (v == NULL || v->kind != 'f' || v->nonexistent)
		ereport(ERROR, (errcode(ERRCODE_UNDEFINED_OBJECT), errmsg("trigger version %d is not a forward crossedition trigger", version)));
	relid = v->table;
	/* copied: the cache can be reloaded by the queries below */
	trigger_oid = v->trigger_oid;
	trigger_name = MemoryContextStrdup(caller, v->name);
	initStringInfo(&set);
	if (v->edition >= 0)
		edition_name = MemoryContextStrdup(caller, ed_names[v->edition]);
	if (v->edition < 0 ||
		!ebr_qbool("SELECT $1 = ANY (ebr._descendants($2))", 2,
				   edition_name, ebr_current_edition()))
		ereport(ERROR,
				(errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
				 errmsg("permission denied to apply this crossedition trigger version")));
	if (pg_class_aclcheck(relid, GetUserId(), ACL_UPDATE) != ACLCHECK_OK)
		ereport(ERROR,
				(errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
				 errmsg("permission denied to update table %s", get_rel_name(relid))));
	rel = quote_qualified_identifier(get_namespace_name(get_rel_namespace(relid)), get_rel_name(relid));

	if (SPI_connect() != SPI_OK_CONNECT)
		elog(ERROR, "pg_ebr: SPI_connect failed");
	{
		Oid			types[1] = {OIDOID};
		Datum		values[1] = {ObjectIdGetDatum(relid)};
		int			path_level = ebr_safe_path_begin();

		Oid			ttypes[2] = {OIDOID, OIDOID};
		Datum		tvalues[2] = {ObjectIdGetDatum(relid), ObjectIdGetDatum(trigger_oid)};

		/* the trigger must fire on UPDATE, or nothing would be applied */
		SPI_execute_with_args("SELECT 1 FROM pg_catalog.pg_trigger WHERE tgrelid = $1 AND oid = $2 AND (tgtype & 16) <> 0",
							  2, ttypes, tvalues, NULL, true, 1);
		if (SPI_processed != 1)
			ereport(ERROR,
					(errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
					 errmsg("crossedition trigger %s does not fire on UPDATE and cannot be applied to existing rows", trigger_name),
					 errhint("Create it with INSERT OR UPDATE.")));

		/*
		 * The columns to assign to themselves. PostgreSQL fires UPDATE OF triggers for the
		 * columns named in SET only: take the trigger's columns, all the updatable ones when one
		 * of them cannot be assigned (a generated column is updated through its base columns),
		 * and the first updatable column for a trigger without a column list.
		 */
		SPI_execute_with_args("WITH cols AS ("
							  "  SELECT a.attname, a.attnum, a.attgenerated = '' AND a.attidentity <> 'a' AS updatable,"
							  "         a.attnum = ANY (tg.tgattr::pg_catalog.int2[]) AS listed, tg.tgattr::text <> '' AS has_list"
							  "  FROM pg_catalog.pg_trigger tg JOIN pg_catalog.pg_attribute a ON a.attrelid = tg.tgrelid"
							  "  WHERE tg.tgrelid = $1 AND tg.oid = $2 AND a.attnum > 0 AND NOT a.attisdropped)"
							  " SELECT attname::text FROM cols"
							  " WHERE updatable AND CASE"
							  "   WHEN NOT has_list THEN attnum = (SELECT min(attnum) FROM cols WHERE updatable)"
							  "   WHEN EXISTS (SELECT 1 FROM cols WHERE listed AND NOT updatable) THEN true"
							  "   ELSE listed END"
							  " ORDER BY attnum", 2, ttypes, tvalues, NULL, true, 0);
		if (SPI_processed == 0)
			elog(ERROR, "pg_ebr: no updatable column");
		for (uint64 i = 0; i < SPI_processed; i++)
		{
			const char *c = quote_identifier(SPI_getvalue(SPI_tuptable->vals[i], SPI_tuptable->tupdesc, 1));

			appendStringInfo(&set, "%s%s = t.%s", i > 0 ? ", " : "", c, c);
		}
		if (batch > 0)
		{
			SPI_execute_with_args("SELECT a.attname::text, format_type(a.atttypid, a.atttypmod) FROM pg_catalog.pg_index i "
								  "JOIN pg_catalog.pg_attribute a ON a.attrelid = i.indrelid AND a.attnum = i.indkey[0] "
								  "WHERE i.indrelid = $1 AND i.indisprimary AND i.indnatts = 1",
								  1, types, values, NULL, true, 1);
			if (SPI_processed != 1)
				ereport(ERROR, (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
								errmsg("batched apply needs a single-column primary key on %s", rel)));
			pk = MemoryContextStrdup(caller, SPI_getvalue(SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 1));
			pktype = MemoryContextStrdup(caller, SPI_getvalue(SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 2));
		}
		ebr_safe_path_end(path_level);
	}
	if (batch > 0)
		/* The last key comes from the batch, not from the updated rows: the trigger, or a
		 * concurrent DELETE, can skip some of them, even all. It is NULL when no row is left. */
		sql = psprintf("WITH b AS MATERIALIZED (SELECT %s AS k FROM %s WHERE %s ORDER BY 1 LIMIT %d), "
					   "u AS (UPDATE %s t SET %s FROM b WHERE t.%s = b.k RETURNING 1) "
					   "SELECT (SELECT k::text FROM b ORDER BY k DESC LIMIT 1), (SELECT pg_catalog.count(*) FROM u)::text",
					   quote_identifier(pk), rel,
					   after ? psprintf("%s > %s::%s", quote_identifier(pk), quote_literal_cstr(after), pktype) : "true",
					   batch, rel, set.data, quote_identifier(pk));
	else
		sql = psprintf("WITH u AS (UPDATE %s t SET %s RETURNING 1) SELECT NULL::text, pg_catalog.count(*)::text FROM u",
					   rel, set.data);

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
		apply_version = previous_apply;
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

/* Call the SQL-entry C routine without going through an executable SQL function.
 * fcinfo->args[].isnull is set explicitly because batch and after are nullable. */
Datum
ebr_apply_forward_call(int32 version, int32 batch, bool batch_given, const char *after)
{
	FmgrInfo	flinfo;
	LOCAL_FCINFO(fcinfo, 3);

	memset(&flinfo, 0, sizeof(flinfo));
	InitFunctionCallInfoData(*fcinfo, &flinfo, 3, InvalidOid, NULL, NULL);
	fcinfo->args[0].value = Int32GetDatum(version);
	fcinfo->args[1].value = Int32GetDatum(batch);
	fcinfo->args[2].value = after != NULL ? CStringGetTextDatum(after) : (Datum) 0;
	fcinfo->args[0].isnull = false;
	fcinfo->args[1].isnull = !batch_given;
	fcinfo->args[2].isnull = after == NULL;
	return ebr_apply_forward(fcinfo);
}

/* -------------------------------------------------------------------------------------------
 * Row triggers on editioning views (R-21)
 *
 * One statement can write several tables, directly or through editioning views: the main statement
 * and each WITH clause are ModifyTable nodes of one plan. The view a node writes through is found
 * when the executor starts, and ev_context follows the node being executed: row triggers fire, and
 * the WHEN condition of AFTER triggers is evaluated, while the node runs. The functions of AFTER
 * triggers run at the end of the statement (ExecutorFinish).
 *
 * The planner keeps the range table entry of an auto-updatable view, with INSERT, UPDATE or DELETE
 * permission (a view merely read in FROM only needs SELECT), before the entry of the table it was
 * replaced by, and the entries of one (sub)query stay together. So the view a node writes through
 * is found by walking back from the node's target, up to the previous target on the same table.
 * -----------------------------------------------------------------------------------------*/

static ExecutorStart_hook_type prev_ExecutorStart = NULL;
static ExecutorFinish_hook_type prev_ExecutorFinish = NULL;

/* A ModifyTable node of a running statement. */
typedef struct EvTarget
{
	PlanState  *node;
	Oid			table;
	Oid			view;			/* the editioning view it writes through, or InvalidOid */
	ExecProcNodeMtd run;		/* the node's own function */
} EvTarget;

/* A running statement whose nodes are followed; allocated in, and forgotten with, its
 * es_query_cxt. */
typedef struct EvStatement
{
	EState	   *estate;
	int			ntargets;
	EvTarget   *targets;
	struct EvStatement *next;
	MemoryContextCallback callback;
} EvStatement;

static EvStatement *ev_statements = NULL;	/* most recent first */

/* What is running now: one node, or the AFTER triggers of a statement, or nothing. */
typedef struct EvContext
{
	EvTarget   *target;
	EvStatement *finishing;
} EvContext;

static EvContext ev_context = {NULL, NULL};

static int
ev_index(Oid view)
{
	for (int i = 0; i < n_evs; i++)
		if (ev_view_oid[i] == view)
			return i;
	return -1;
}

/*
 * The editioning view that the DML being executed on table goes through, or InvalidOid. When the
 * AFTER triggers of a statement that wrote the table through several views run, ev_name tells
 * which view the trigger belongs to.
 */
static Oid
dml_via_view(Oid table, const char *ev_name)
{
	Oid			view = InvalidOid;

	if (ev_context.target != NULL)
		return ev_context.target->table == table ? ev_context.target->view : InvalidOid;
	if (ev_context.finishing == NULL)
		return InvalidOid;
	for (int i = 0; i < ev_context.finishing->ntargets; i++)
	{
		EvTarget   *t = &ev_context.finishing->targets[i];
		char	   *name;

		if (t->table != table || !OidIsValid(t->view))
			continue;
		name = get_rel_name(t->view);
		if (ev_name != NULL && name != NULL && strcmp(name, ev_name) == 0)
			return t->view;
		if (!OidIsValid(view))
			view = t->view;
	}
	return view;
}

/* Runs instead of a followed ModifyTable node's own function. */
static TupleTableSlot *
ev_exec_modify_table(PlanState *pstate)
{
	EvContext	saved = ev_context;
	EvTarget   *volatile target = NULL;
	TupleTableSlot *slot;

	for (EvStatement *st = ev_statements; st != NULL && target == NULL; st = st->next)
		if (st->estate == pstate->state)
			for (int i = 0; i < st->ntargets; i++)
				if (st->targets[i].node == pstate)
					target = &st->targets[i];
	if (target == NULL)
		elog(ERROR, "pg_ebr: ModifyTable node not found");
	ev_context.target = target;
	ev_context.finishing = NULL;
	PG_TRY();
	{
		slot = target->run(pstate);
	}
	PG_FINALLY();
	{
		ev_context = saved;
	}
	PG_END_TRY();
	return slot;
}

static void
ev_forget_statement(void *arg)
{
	for (EvStatement **p = &ev_statements; *p != NULL; p = &(*p)->next)
		if (*p == (EvStatement *) arg)
		{
			*p = (*p)->next;
			break;
		}
}

/* The editioning view that the ModifyTable node with target range table index rti writes through. */
static Oid
ev_view_of_target(PlannedStmt *ps, Bitmapset *targets, Index rti)
{
	Oid			table = rt_fetch(rti, ps->rtable)->relid;

	for (Index i = rti - 1; i > 0; i--)
	{
		RangeTblEntry *rte = rt_fetch(i, ps->rtable);

		if (rte->rtekind != RTE_RELATION)
			continue;
		if (rte->relid == table && bms_is_member(i, targets))
			break;
		if (rte->relkind == RELKIND_VIEW && rte->perminfoindex != 0)
		{
			RTEPermissionInfo *pi = list_nth_node(RTEPermissionInfo, ps->permInfos, rte->perminfoindex - 1);
			int			ev;

			if ((pi->requiredPerms & (ACL_INSERT | ACL_UPDATE | ACL_DELETE)) == 0)
				continue;
			ev = ev_index(rte->relid);
			if (ev >= 0 && ev_table_oid[ev] == table)
				return rte->relid;
		}
	}
	return InvalidOid;
}

/* Does the statement write through a view? */
static bool
writes_through_view(PlannedStmt *ps)
{
	ListCell   *lc;

	foreach(lc, ps->rtable)
	{
		RangeTblEntry *rte = (RangeTblEntry *) lfirst(lc);

		if (rte->rtekind == RTE_RELATION && rte->relkind == RELKIND_VIEW && rte->perminfoindex != 0 &&
			(list_nth_node(RTEPermissionInfo, ps->permInfos, rte->perminfoindex - 1)->requiredPerms &
			 (ACL_INSERT | ACL_UPDATE | ACL_DELETE)) != 0)
			return true;
	}
	return false;
}

/* Follow the ModifyTable nodes of a statement that has just been started. */
static void
ev_follow_statement(QueryDesc *qd)
{
	EState	   *estate = qd->estate;
	List	   *nodes = NIL;
	Bitmapset  *targets = NULL;
	EvStatement *st;
	ListCell   *lc;
	MemoryContext old;

	/* a WITH clause that writes is a subplan of its own, never deeper in the tree */
	if (qd->planstate != NULL && IsA(qd->planstate, ModifyTableState))
		nodes = lappend(nodes, qd->planstate);
	foreach(lc, estate->es_subplanstates)
	{
		PlanState  *sub = (PlanState *) lfirst(lc);

		if (sub != NULL && IsA(sub, ModifyTableState))
			nodes = lappend(nodes, sub);
	}
	if (nodes == NIL)
		return;
	ensure_cache();
	foreach(lc, nodes)
		targets = bms_add_member(targets, ((ModifyTable *) ((PlanState *) lfirst(lc))->plan)->nominalRelation);

	old = MemoryContextSwitchTo(estate->es_query_cxt);
	st = palloc0(sizeof(EvStatement));
	st->estate = estate;
	st->targets = palloc0(sizeof(EvTarget) * list_length(nodes));
	foreach(lc, nodes)
	{
		PlanState  *node = (PlanState *) lfirst(lc);
		EvTarget   *t = &st->targets[st->ntargets++];
		Index		rti = ((ModifyTable *) node->plan)->nominalRelation;

		t->node = node;
		t->table = rt_fetch(rti, qd->plannedstmt->rtable)->relid;
		t->view = ev_view_of_target(qd->plannedstmt, targets, rti);
		/* the node runs through ExecProcNodeReal, instrumented or not */
		t->run = node->ExecProcNodeReal;
	}
	st->callback.func = ev_forget_statement;
	st->callback.arg = st;
	MemoryContextRegisterResetCallback(estate->es_query_cxt, &st->callback);
	st->next = ev_statements;
	ev_statements = st;
	for (int i = 0; i < st->ntargets; i++)
		st->targets[i].node->ExecProcNodeReal = ev_exec_modify_table;
	MemoryContextSwitchTo(old);
}

static void
ebr_ExecutorStart(QueryDesc *qd, int eflags)
{
	PlannedStmt *ps = qd->plannedstmt;

	if (prev_ExecutorStart)
		prev_ExecutorStart(qd, eflags);
	else
		standard_ExecutorStart(qd, eflags);
	/* A statement run by a trigger of a followed one is followed too, so that its own DML is not
	 * taken for DML through the view. */
	if ((ps->commandType == CMD_INSERT || ps->commandType == CMD_UPDATE || ps->commandType == CMD_DELETE ||
		 ps->commandType == CMD_MERGE || ps->hasModifyingCTE) &&
		(ev_context.target != NULL || ev_context.finishing != NULL || writes_through_view(ps)) &&
		registry_available())
		ev_follow_statement(qd);
}

static void
ebr_ExecutorFinish(QueryDesc *qd)
{
	EvContext	saved = ev_context;
	EvStatement *st = ev_statements;

	while (st != NULL && st->estate != qd->estate)
		st = st->next;
	if (st == NULL)
	{
		if (prev_ExecutorFinish)
			prev_ExecutorFinish(qd);
		else
			standard_ExecutorFinish(qd);
		return;
	}
	ev_context.target = NULL;
	ev_context.finishing = st;
	PG_TRY();
	{
		if (prev_ExecutorFinish)
			prev_ExecutorFinish(qd);
		else
			standard_ExecutorFinish(qd);
	}
	PG_FINALLY();
	{
		ev_context = saved;
	}
	PG_END_TRY();
}

/* View column i (1-based) -> base table attnum, from the view's _RETURN rule. */
static int *
ev_map(Relation vrel)
{
	int			natts = RelationGetDescr(vrel)->natts;
	int		   *map = palloc0(sizeof(int) * (natts + 1));
	RuleLock   *rules = vrel->rd_rules;

	for (int r = 0; rules != NULL && r < rules->numLocks; r++)
	{
		RewriteRule *rule = rules->rules[r];
		Query	   *q;
		ListCell   *lc;
		int			i = 0;

		if (rule->event != CMD_SELECT || list_length(rule->actions) != 1)
			continue;
		q = linitial_node(Query, rule->actions);
		foreach(lc, q->targetList)
		{
			TargetEntry *te = (TargetEntry *) lfirst(lc);

			if (te->resjunk)
				continue;
			i++;
			if (i <= natts && IsA(te->expr, Var))
				map[i] = ((Var *) te->expr)->varattno;
		}
	}
	return map;
}

PG_FUNCTION_INFO_V1(ebr_ev_column_map);

Datum
ebr_ev_column_map(PG_FUNCTION_ARGS)
{
	Relation	vrel = relation_open(PG_GETARG_OID(0), AccessShareLock);
	int			natts = RelationGetDescr(vrel)->natts;
	int		   *map = ev_map(vrel);
	Datum	   *elems = palloc(sizeof(Datum) * Max(natts, 1));

	for (int i = 1; i <= natts; i++)
		elems[i - 1] = Int32GetDatum(map[i]);
	relation_close(vrel, AccessShareLock);
	PG_RETURN_ARRAYTYPE_P(construct_array_builtin(elems, natts, INT4OID));
}

/* Table-shaped tuple -> view-shaped tuple. */
static HeapTuple
to_view_tuple(HeapTuple t, TupleDesc tdesc, TupleDesc vdesc, int *map)
{
	Datum	   *tv = palloc(sizeof(Datum) * tdesc->natts);
	bool	   *tn = palloc(sizeof(bool) * tdesc->natts);
	Datum	   *vv = palloc(sizeof(Datum) * vdesc->natts);
	bool	   *vn = palloc(sizeof(bool) * vdesc->natts);

	heap_deform_tuple(t, tdesc, tv, tn);
	for (int i = 0; i < vdesc->natts; i++)
	{
		int			a = map[i + 1];

		vv[i] = a > 0 ? tv[a - 1] : (Datum) 0;
		vn[i] = a > 0 ? tn[a - 1] : true;
	}
	return heap_form_tuple(vdesc, vv, vn);
}

/* Changes made to a view-shaped tuple, written back over a table-shaped one. */
static HeapTuple
to_table_tuple(HeapTuple base, HeapTuple vt, TupleDesc tdesc, TupleDesc vdesc, int *map)
{
	Datum	   *tv = palloc(sizeof(Datum) * tdesc->natts);
	bool	   *tn = palloc(sizeof(bool) * tdesc->natts);
	Datum	   *vv = palloc(sizeof(Datum) * vdesc->natts);
	bool	   *vn = palloc(sizeof(bool) * vdesc->natts);

	heap_deform_tuple(base, tdesc, tv, tn);
	heap_deform_tuple(vt, vdesc, vv, vn);
	for (int i = 0; i < vdesc->natts; i++)
	{
		int			a = map[i + 1];

		if (a > 0)
		{
			tv[a - 1] = vv[i];
			tn[a - 1] = vn[i];
		}
	}
	return heap_form_tuple(tdesc, tv, tn);
}

/* The trigger that a trigger of a partition was cloned from (itself otherwise), and its table. */
static Oid
root_trigger(Oid trigger, Oid *table)
{
	Relation	rel = table_open(TriggerRelationId, AccessShareLock);

	for (;;)
	{
		ScanKeyData key;
		SysScanDesc scan;
		HeapTuple	tup;
		Oid			parent = InvalidOid;

		ScanKeyInit(&key, Anum_pg_trigger_oid, BTEqualStrategyNumber, F_OIDEQ, ObjectIdGetDatum(trigger));
		scan = systable_beginscan(rel, TriggerOidIndexId, true, NULL, 1, &key);
		tup = systable_getnext(scan);
		if (HeapTupleIsValid(tup))
		{
			parent = ((Form_pg_trigger) GETSTRUCT(tup))->tgparentid;
			if (table != NULL)
				*table = ((Form_pg_trigger) GETSTRUCT(tup))->tgrelid;
		}
		systable_endscan(scan);
		if (!OidIsValid(parent))
			break;
		trigger = parent;
	}
	table_close(rel, AccessShareLock);
	return trigger;
}

/* Kept in fn_extra by ebr._ev_trigger while a statement runs. */
typedef struct EvTriggerState
{
	Oid			trigger;
	Oid			root;			/* the trigger created on the base table of the view */
	Oid			table;			/* that base table */
	AttrNumber *columns;		/* its columns -> those of the partition; NULL when not a partition */
} EvTriggerState;

static EvTriggerState *
ev_trigger_state(FmgrInfo *flinfo, Trigger *tg, Relation rel)
{
	EvTriggerState *st = (EvTriggerState *) flinfo->fn_extra;

	if (st != NULL && st->trigger == tg->tgoid)
		return st;
	st = MemoryContextAllocZero(flinfo->fn_mcxt, sizeof(EvTriggerState));
	st->root = tg->tgoid;
	st->table = RelationGetRelid(rel);
	if (rel->rd_rel->relispartition)
		st->root = root_trigger(tg->tgoid, &st->table);
	if (st->table != RelationGetRelid(rel))
	{
		HeapTuple	tup = SearchSysCache1(RELOID, ObjectIdGetDatum(st->table));
		int			natts;

		if (!HeapTupleIsValid(tup))
			elog(ERROR, "cache lookup failed for relation %u", st->table);
		natts = ((Form_pg_class) GETSTRUCT(tup))->relnatts;
		ReleaseSysCache(tup);
		/* the columns of a partition have the same names, not always the same positions */
		st->columns = MemoryContextAllocZero(flinfo->fn_mcxt, sizeof(AttrNumber) * (natts + 1));
		for (int i = 1; i <= natts; i++)
		{
			char	   *name = get_attname(st->table, i, true);

			if (name != NULL)
				st->columns[i] = get_attnum(RelationGetRelid(rel), name);
		}
	}
	st->trigger = tg->tgoid;
	flinfo->fn_extra = st;
	return st;
}

/*
 * ebr._ev_trigger(): wrapper on the base table for a row trigger declared on an editioning view.
 * tgargs[0] is the user's trigger function (regprocedure text), the rest are the user's
 * arguments. The user's function sees the view as TG_TABLE_NAME, the view's columns in NEW / OLD
 * and the logical trigger name in TG_NAME.
 */
PG_FUNCTION_INFO_V1(ebr_ev_trigger);

Datum
ebr_ev_trigger(PG_FUNCTION_ARGS)
{
	TriggerData *td = (TriggerData *) fcinfo->context;
	Trigger    *tg;
	EvTriggerState *st;
	Oid			view;
	Relation	vrel;
	TupleDesc	tdesc;
	TupleDesc	vdesc;
	int		   *map;
	TriggerData vtd;
	Trigger		vtg;
	Oid			fn;
	FmgrInfo	flinfo;
	Datum		result;
	HeapTuple	rt;
	MemoryContext caller = CurrentMemoryContext;
	bool		registered_ev = false;
	char	   *ev_name = NULL;

	if (!CALLED_AS_TRIGGER(fcinfo) || !TRIGGER_FIRED_FOR_ROW(td->tg_event))
		elog(ERROR, "ebr._ev_trigger: not called as a row trigger");
	tg = td->tg_trigger;
	st = ev_trigger_state(fcinfo->flinfo, tg, td->tg_relation);

	/* the logical trigger name, from the registry (physical names carry the edition) */
	vtg = *tg;
	ensure_cache();
	for (int i = 0; i < n_versions; i++)
		if (versions[i].trigger_oid == st->root)
		{
			if (versions[i].ev_name != NULL && !versions[i].nonexistent)
			{
				registered_ev = true;
				ev_name = pstrdup(versions[i].ev_name);
			}
			/* The cache can be reset by nested DDL in the user function.
			 * Give TG_NAME storage owned by the caller, not by cache_cxt. */
			vtg.tgname = MemoryContextStrdup(caller, versions[i].name);
			break;
		}
	view = dml_via_view(st->table, ev_name);
	if (!OidIsValid(view) || tg->tgnargs < 1)
		elog(ERROR, "ebr._ev_trigger: not fired through an editioning view");

	vrel = relation_open(view, AccessShareLock);
	tdesc = RelationGetDescr(td->tg_relation);
	vdesc = RelationGetDescr(vrel);
	map = ev_map(vrel);
	if (st->columns != NULL)
		for (int i = 1; i <= vdesc->natts; i++)
			map[i] = map[i] > 0 ? st->columns[map[i]] : 0;

	vtd = *td;
	vtd.tg_relation = vrel;
	vtd.tg_trigtuple = td->tg_trigtuple ? to_view_tuple(td->tg_trigtuple, tdesc, vdesc, map) : NULL;
	vtd.tg_newtuple = td->tg_newtuple ? to_view_tuple(td->tg_newtuple, tdesc, vdesc, map) : NULL;
	vtd.tg_trigslot = NULL;
	vtd.tg_newslot = NULL;
	vtd.tg_updatedcols = NULL;

	vtg.tgnargs = tg->tgnargs - 1;
	vtg.tgargs = tg->tgargs + 1;
	fn = DatumGetObjectId(DirectFunctionCall1(regprocedurein, CStringGetDatum(tg->tgargs[0])));
	/*
	 * The function to run comes from a trigger argument, and any table owner can attach this
	 * wrapper to a table with a plain CREATE TRIGGER (ebr._ev_trigger is executable by PUBLIC).
	 * Invoking a function that does not return trigger reads its result as a HeapTuple pointer -- a
	 * wild dereference that crashes the backend. Refuse it.
	 */
	if (get_func_rettype(fn) != TRIGGEROID)
		ereport(ERROR,
				(errcode(ERRCODE_DATATYPE_MISMATCH),
				 errmsg("function %s does not return trigger", tg->tgargs[0])));
	/*
	 * It is called below with the row and the relation of the view, which a function written in C
	 * does not expect for a BEFORE or AFTER row event.  The check made when the trigger is created
	 * is repeated here for a wrapper attached by hand and for a function replaced since.
	 */
	if (!ebr_ev_trigger_function_ok(fn))
		ereport(ERROR,
				(errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
				 errmsg("function %s is written in C and cannot be used for a row trigger on an editioning view",
						tg->tgargs[0])));
	/* Registered wrappers were authorized when their trigger was created;
	 * keep native trigger semantics if EXECUTE is revoked later.  A wrapper
	 * attached directly to a table has no such registration and must fail
	 * closed instead of bypassing the function's ACL. */
	if (!registered_ev &&
		object_aclcheck(ProcedureRelationId, fn, GetUserId(), ACL_EXECUTE) != ACLCHECK_OK)
		ereport(ERROR,
				(errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
				 errmsg("permission denied for function %s", tg->tgargs[0])));
	vtg.tgfoid = fn;
	vtd.tg_trigger = &vtg;

	fmgr_info(fn, &flinfo);
	{
		LOCAL_FCINFO(ufc, 0);

		InitFunctionCallInfoData(*ufc, &flinfo, 0, InvalidOid, (Node *) &vtd, NULL);
		result = FunctionCallInvoke(ufc);
	}
	rt = (HeapTuple) DatumGetPointer(result);

	if (TRIGGER_FIRED_AFTER(td->tg_event))
	{
		relation_close(vrel, AccessShareLock);
		return PointerGetDatum(NULL);
	}
	if (rt == NULL)
	{
		relation_close(vrel, AccessShareLock);
		return PointerGetDatum(NULL);	/* skip the row */
	}
	if (TRIGGER_FIRED_BY_DELETE(td->tg_event))
	{
		relation_close(vrel, AccessShareLock);
		return PointerGetDatum(td->tg_trigtuple);
	}
	rt = to_table_tuple(TRIGGER_FIRED_BY_UPDATE(td->tg_event) ? td->tg_newtuple : td->tg_trigtuple,
						rt, tdesc, vdesc, map);
	relation_close(vrel, AccessShareLock);
	return PointerGetDatum(rt);
}

/* -------------------------------------------------------------------------------------------
 * ProcessUtility hook
 * -----------------------------------------------------------------------------------------*/

static ProcessUtility_hook_type prev_ProcessUtility = NULL;
static bool hooks_enabled = true;

static bool
hooks_active(void)
{
	/* never while an extension script runs (pg_ebr's own install or update included) or in
	 * pg_upgrade */
	if (!hooks_enabled || !registry_available())
		return false;
	/* pg_ebr's own DDL is never routed */
	if (ebr_in_internal())
		return false;
	return true;
}

/*
 * Oracle R-12: ALTER / COMMENT / GRANT / OWNER TO on an inherited object first gives the current
 * edition its own copy. Returns true when a copy was made.
 */
static void
actualize_if_inherited(Oid classid, Oid objid)
{
	if (OidIsValid(objid))
		(void) DirectFunctionCall2(ebr_actualize_if_inherited,
								   ObjectIdGetDatum(classid), ObjectIdGetDatum(objid));
}

/*
 * A schema-qualified GRANT / REVOKE names one particular version; refuse it when that version
 * belongs to another edition than the session's (the change would leak into that edition).
 */
static void
guard_qualified_change(Oid classid, Oid objid)
{
	if (OidIsValid(objid))
		(void) DirectFunctionCall2(ebr_guard_qualified_change,
								   ObjectIdGetDatum(classid), ObjectIdGetDatum(objid));
}

static bool
registered_trigger(Oid relid, const char *name)
{
	return ebr_qbool("SELECT ebr._is_registered_trigger($1::oid::regclass, $2::name)", 2, psprintf("%u", relid), name);
}

/* The base table of an editioning view, or InvalidOid. */
static Oid
ev_base_table(Oid relid)
{
	char	   *base = ebr_qtext("SELECT ebr._ev_base_table($1::oid)", 1, psprintf("%u", relid));

	return base != NULL ? (Oid) strtoul(base, NULL, 10) : InvalidOid;
}

/* For DROP TRIGGER name ON <editioning view>: the base table carries the trigger versions. */
static Oid
ev_base_or_self(Oid relid)
{
	Oid			base;

	if (!OidIsValid(relid) || get_rel_relkind(relid) != RELKIND_VIEW)
		return relid;
	base = ev_base_table(relid);
	return OidIsValid(base) ? base : relid;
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
		Oid			relid = ev_base_or_self(RangeVarGetRelid(rv, NoLock, true));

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
		Oid			relid = ev_base_or_self(RangeVarGetRelid(rv, NoLock, stmt->missing_ok));
		Name		trigger_name;

		if (!OidIsValid(relid))
		{
			ereport(NOTICE, (errmsg("relation \"%s\" does not exist, skipping", rv->relname)));
			continue;
		}
		if (OidIsValid(get_trigger_oid(relid, trig, true)))
		{
			/* a physical trigger name: drop it as PostgreSQL would (the event triggers apply) */
			ebr_exec(psprintf("DROP TRIGGER %s ON %s", quote_identifier(trig),
									  quote_qualified_identifier(get_namespace_name(get_rel_namespace(relid)), get_rel_name(relid))), 0);
			continue;
		}
		if (!ebr_trigger_visible_here(relid, trig))
		{
			if (stmt->missing_ok)
				ereport(NOTICE, (errmsg("trigger \"%s\" for relation \"%s\" does not exist, skipping", trig, get_rel_name(relid))));
			else
				ereport(ERROR, (errcode(ERRCODE_UNDEFINED_OBJECT),
								errmsg("trigger \"%s\" for table \"%s\" does not exist in this edition", trig, get_rel_name(relid))));
			continue;
		}
		trigger_name = (Name) palloc0(NAMEDATALEN);
		namestrcpy(trigger_name, trig);
		(void) DirectFunctionCall2(ebr_drop_trigger, NameGetDatum(trigger_name), ObjectIdGetDatum(relid));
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

		if (cmd->subtype == AT_EnableTrigAll || cmd->subtype == AT_DisableTrigAll ||
			cmd->subtype == AT_EnableTrigUser || cmd->subtype == AT_DisableTrigUser)
		{
			bool		registered = ebr_qbool("SELECT EXISTS (SELECT 1 FROM ebr.trigger_version"
											   " WHERE table_oid IN (SELECT $1::oid UNION ALL SELECT relid FROM pg_catalog.pg_partition_ancestors($1::oid))"
											   " AND trigger_oid IS NOT NULL)",
											   1, psprintf("%u", relid));

			/* ALL and USER would cross physical edition boundaries without a
			 * logical trigger name to route.  Refuse them on registered tables. */
			if (registered && !superuser())
				ebr_raise("55000", NULL, "Enable or disable each logical trigger by name instead.",
						  "cannot use TRIGGER ALL or USER on a table with editioned trigger versions");
			continue;
		}
		if ((cmd->subtype == AT_EnableTrig || cmd->subtype == AT_EnableAlwaysTrig ||
			 cmd->subtype == AT_EnableReplicaTrig || cmd->subtype == AT_DisableTrig) &&
			cmd->name != NULL)
		{
			Oid			trigger_oid = get_trigger_oid(relid, cmd->name, true);

			if (OidIsValid(trigger_oid))
			{
				/* A physical name is not a logical-name request.  It may be
				 * altered natively only when it belongs to the session edition;
				 * otherwise force the per-edition logical API. */
				char	   *owner = ebr_qtext("SELECT edition_name FROM ebr.trigger_version WHERE trigger_oid = $1::oid LIMIT 1",
											 1, psprintf("%u", root_trigger(trigger_oid, NULL)));

				if (owner != NULL)
				{
					char	   *cur = ebr_current_edition();

					if (strcmp(owner, cur) != 0)
						ebr_raise("55000", NULL,
								  psprintf("Use the logical trigger name in edition %s.", cur),
								  "cannot alter trigger version %s from edition %s: it belongs to edition %s",
								  cmd->name, cur, owner);
				}
			}
			else
			{
				Name		trigger_name = (Name) palloc0(NAMEDATALEN);
				Datum		result;

				namestrcpy(trigger_name, cmd->name);
				result = DirectFunctionCall2(ebr_trigger_for_alter,
											 ObjectIdGetDatum(relid), NameGetDatum(trigger_name));
				if (result != (Datum) 0)
				{
					Name		physical = DatumGetName(result);

					cmd->name = pstrdup(NameStr(*physical));
				}
			}
		}
	}
}

/* CREATE TRIGGER ... ON <editioning view> FOR EACH ROW (BEFORE / AFTER): R-21. */
static bool
handle_create_ev_trigger(CreateTrigStmt *stmt)
{
	Oid			relid = RangeVarGetRelid(stmt->relation, NoLock, true);
	Oid			fn;
	ArrayBuildState *cols = NULL;
	ArrayBuildState *args = NULL;
	ArrayType  *column_array = NULL;
	ArrayType  *arg_array = NULL;
	ListCell   *lc;

	if (!OidIsValid(relid) || get_rel_relkind(relid) != RELKIND_VIEW || !stmt->row ||
		(stmt->timing & TRIGGER_TYPE_INSTEAD) != 0)
		return false;
	if (!OidIsValid(ev_base_table(relid)))
		return false;
	if (stmt->whenClause != NULL || stmt->isconstraint || stmt->transitionRels != NIL)
		ereport(ERROR, (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
						errmsg("WHEN conditions, constraint triggers and transition tables are not supported on row triggers of editioning views"),
						errhint("Test the condition inside the trigger function.")));
	fn = LookupFuncName(stmt->funcname, 0, NULL, false);
	foreach(lc, stmt->columns)
		cols = accumArrayResult(cols, CStringGetTextDatum(strVal(lfirst(lc))), false, TEXTOID, CurrentMemoryContext);
	foreach(lc, stmt->args)
		args = accumArrayResult(args, CStringGetTextDatum(strVal(lfirst(lc))), false, TEXTOID, CurrentMemoryContext);
	if (cols != NULL)
		column_array = DatumGetArrayTypeP(makeArrayResult(cols, CurrentMemoryContext));
	if (args != NULL)
		arg_array = DatumGetArrayTypeP(makeArrayResult(args, CurrentMemoryContext));
	(void) ebr_create_ev_trigger_call(relid, stmt->trigname,
									  (stmt->timing & TRIGGER_TYPE_BEFORE) != 0, stmt->events,
									  column_array, fn, arg_array, stmt->replace);
	return true;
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

static bool
alter_function_changes_search_path(AlterFunctionStmt *stmt)
{
	ListCell   *lc;

	foreach(lc, stmt->actions)
	{
		DefElem    *action = (DefElem *) lfirst(lc);
		VariableSetStmt *set;

		if (action == NULL || strcmp(action->defname, "set") != 0 || action->arg == NULL ||
			!IsA(action->arg, VariableSetStmt))
			continue;
		set = (VariableSetStmt *) action->arg;
		if (set->kind == VAR_RESET_ALL ||
			(set->name != NULL && pg_strcasecmp(set->name, "search_path") == 0))
			return true;
	}
	return false;
}

/* Return the function OID when it is registered for a crossedition trigger. */
static Oid
crossedition_function_reference(ObjectType objtype, Node *object)
{
	Relation	rel = NULL;
	ObjectAddress addr;

	if (object == NULL || (objtype != OBJECT_FUNCTION && objtype != OBJECT_PROCEDURE &&
						   objtype != OBJECT_ROUTINE))
		return InvalidOid;
	addr = get_object_address(objtype, object, &rel, AccessShareLock, true);
	if (rel != NULL)
		relation_close(rel, NoLock);
	if (!OidIsValid(addr.objectId))
		return InvalidOid;
	if (!ebr_qbool("SELECT EXISTS (SELECT 1 FROM ebr.trigger_version tv"
				   " JOIN pg_catalog.pg_trigger tg ON tg.oid = tv.trigger_oid"
				   " WHERE tg.tgfoid = $1::oid AND tv.kind <> 'regular' AND NOT tv.nonexistent)",
				   1, psprintf("%u", addr.objectId)))
		return InvalidOid;
	return addr.objectId;
}

/* An object that GRANT ... ON ALL ... IN SCHEMA reaches in the current edition. */
#define GRANT_LAYERS_SQL \
	"WITH l AS (SELECT l.layer_schema, c.i FROM ebr.layer l" \
	"            JOIN unnest(ebr._chain($2)) WITH ORDINALITY c(ed, i) ON c.ed = l.edition_name WHERE l.schema_name = $1::name" \
	"           UNION ALL" \
	"           SELECT $1::name, 1 WHERE NOT EXISTS (SELECT 1 FROM ebr.enabled_schema WHERE schema_name = $1::name))"
#define GRANT_ROUTINES_SQL \
	GRANT_LAYERS_SQL \
	" SELECT oid::text FROM (" \
	"  SELECT DISTINCT ON (p.proname, ebr._argtypes(p.oid)) p.oid, p.prokind, p.proname" \
	"  FROM l JOIN pg_catalog.pg_namespace n ON n.nspname = l.layer_schema JOIN pg_catalog.pg_proc p ON p.pronamespace = n.oid" \
	"  ORDER BY p.proname, ebr._argtypes(p.oid), l.i) x" \
	" WHERE CASE $3 WHEN 'procedure' THEN prokind = 'p' WHEN 'function' THEN prokind <> 'p' ELSE true END" \
	"   AND NOT ebr._is_marker('pg_proc'::regclass, oid) ORDER BY oid"
#define GRANT_RELATIONS_SQL \
	GRANT_LAYERS_SQL \
	" SELECT oid::text FROM (" \
	"  SELECT DISTINCT ON (c.relname) c.oid" \
	"  FROM l JOIN pg_catalog.pg_namespace n ON n.nspname = l.layer_schema JOIN pg_catalog.pg_class c ON c.relnamespace = n.oid" \
	"  WHERE c.relkind IN ('r', 'v', 'm', 'f', 'p') ORDER BY c.relname, l.i) x" \
	" WHERE NOT ebr._is_marker('pg_class'::regclass, oid) ORDER BY oid"

/*
 * Would the statement change the privileges of an object? Only asked for an inherited object, that
 * would have to be copied first: the grants that are already there are no reason for a copy.
 */
static bool
grant_changes_object(GrantStmt *stmt, Oid classid, Oid objid)
{
	List	   *privs = NIL;
	List	   *grantees = NIL;
	ListCell   *lc;

	foreach(lc, stmt->privileges)
	{
		AccessPriv *p = (AccessPriv *) lfirst(lc);

		if (p->cols != NIL || p->priv_name == NULL)
			return true;
		privs = lappend(privs, upper_ascii(p->priv_name));
	}
	foreach(lc, stmt->grantees)
	{
		RoleSpec   *role = (RoleSpec *) lfirst(lc);

		grantees = lappend(grantees, psprintf("%u", role->roletype == ROLESPEC_PUBLIC ? ACL_ID_PUBLIC : get_rolespec_oid(role, false)));
	}
	return ebr_qbool("WITH o AS (SELECT coalesce(proacl, acldefault('f', proowner)) AS acl, acldefault('f', proowner) AS def, proowner AS owner"
					 "            FROM pg_catalog.pg_proc WHERE $1::oid = 'pg_proc'::regclass AND oid = $2::oid"
					 "           UNION ALL"
					 "           SELECT coalesce(relacl, acldefault('r', relowner)), acldefault('r', relowner), relowner"
					 "            FROM pg_catalog.pg_class WHERE $1::oid = 'pg_class'::regclass AND oid = $2::oid),"
					 " p AS (SELECT DISTINCT x.privilege_type AS priv FROM o, aclexplode(o.def) x"
					 "        WHERE x.grantee = o.owner AND ($3 IS NULL OR x.privilege_type = ANY (" EBR_SPLIT("$3") ")))"
					 " SELECT EXISTS (SELECT 1 FROM p, o, unnest(" EBR_SPLIT("$4") ") g"
					 "  WHERE $5::boolean <> EXISTS (SELECT 1 FROM aclexplode(o.acl) x"
					 "         WHERE x.grantee = g::oid AND x.privilege_type = p.priv AND (x.is_grantable OR NOT $6::boolean)))",
					 6, psprintf("%u", classid), psprintf("%u", objid), privs != NIL ? ebr_array_arg(privs) : NULL,
					 ebr_array_arg(grantees), stmt->is_grant ? "true" : "false", stmt->grant_option ? "true" : "false");
}

/*
 * GRANT / REVOKE ... ON ALL TABLES | FUNCTIONS | PROCEDURES | ROUTINES IN SCHEMA app. PostgreSQL only
 * looks in that schema, where the versions of the root edition are. Replace it with the list of the
 * objects that the current edition sees; as for a GRANT on one object, an inherited version is
 * copied into the edition first. Returns false when there is nothing to do.
 */
static bool
route_grant_all(GrantStmt *stmt)
{
	bool		relations = stmt->objtype == OBJECT_TABLE;
	Oid			classid = relations ? RelationRelationId : ProcedureRelationId;
	char	   *cur;
	List	   *objects = NIL;
	ListCell   *lc;
	bool		expand = false;

	if (!relations && stmt->objtype != OBJECT_FUNCTION && stmt->objtype != OBJECT_PROCEDURE && stmt->objtype != OBJECT_ROUTINE)
		return true;			/* sequences are shared */
	cur = ebr_current_edition();
	foreach(lc, stmt->objects)
	{
		char	   *layer = ebr_layer_of(strVal(lfirst(lc)), cur);

		(void) get_namespace_oid(strVal(lfirst(lc)), false);
		if (layer != NULL && strcmp(layer, strVal(lfirst(lc))) != 0 &&
			ebr_qbool("SELECT EXISTS (SELECT 1 FROM ebr.enabled_schema WHERE schema_name = $1::name)", 1, strVal(lfirst(lc))))
			expand = true;
	}
	if (!expand)
		return true;			/* the root edition, or schemas without editions */
	foreach(lc, stmt->objects)
	{
		char	   *schema = strVal(lfirst(lc));
		List	   *oids = relations ? ebr_qlist(GRANT_RELATIONS_SQL, 2, schema, cur) :
			ebr_qlist(GRANT_ROUTINES_SQL, 3, schema, cur,
					  stmt->objtype == OBJECT_PROCEDURE ? "procedure" : stmt->objtype == OBJECT_FUNCTION ? "function" : "routine");
		ListCell   *lo;

		foreach(lo, oids)
		{
			Oid			objid = (Oid) strtoul((char *) lfirst(lo), NULL, 10);

			if (ebr_is_editioned(classid, objid))
			{
				char	   *target = ebr_layer_of(schema, cur);
				const char *cls;
				char	   *name;
				char	   *args;

				if (strcmp(ebr_obj_namespace(classid, objid), target) != 0)
				{
					Oid			copy;

					/* the copy of another object can already have brought this one along */
					ebr_identity(classid, objid, &cls, &name, &args);
					copy = ebr_find_in_layer(target, cls, name, args);
					if (!OidIsValid(copy))
					{
						if (!grant_changes_object(stmt, classid, objid))
							continue;
						actualize_if_inherited(classid, objid);
						copy = ebr_find_in_layer(target, cls, name, args);
						if (!OidIsValid(copy))
							elog(ERROR, "pg_ebr: no copy of object %u in %s", objid, target);
					}
					objid = copy;
				}
			}
			if (relations)
				objects = lappend(objects, makeRangeVar(get_namespace_name(get_rel_namespace(objid)), get_rel_name(objid), -1));
			else
			{
				ObjectWithArgs *owa = makeNode(ObjectWithArgs);
				Oid		   *argtypes;
				int			nargs;

				(void) get_func_signature(objid, &argtypes, &nargs);
				owa->objname = list_make2(makeString(get_namespace_name(get_func_namespace(objid))), makeString(get_func_name(objid)));
				for (int i = 0; i < nargs; i++)
					owa->objargs = lappend(owa->objargs, makeTypeNameFromOid(argtypes[i], -1));
				objects = lappend(objects, owa);
			}
		}
	}
	stmt->targtype = ACL_TARGET_OBJECT;
	stmt->objects = objects;
	return objects != NIL;
}

/* Returns false when the statement has nothing to change. */
static bool
route_grant(GrantStmt *stmt)
{
	ListCell   *lc;

	if (stmt->targtype == ACL_TARGET_ALL_IN_SCHEMA)
		return route_grant_all(stmt);
	if (stmt->targtype != ACL_TARGET_OBJECT)
		return true;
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
				return true;
		}
		if (!OidIsValid(objid))
			continue;
		if (qualified)
			guard_qualified_change(classid, objid);
		else
			actualize_if_inherited(classid, objid);
	}
	return true;
}

static void
guard_extension_drop(DropStmt *stmt)
{
	ListCell   *lc;
	bool		drops_ebr = false;

	if (stmt->removeType != OBJECT_EXTENSION)
		return;
	foreach(lc, stmt->objects)
	{
		Node	   *obj = (Node *) lfirst(lc);

		if (IsA(obj, String) && strcmp(strVal(obj), "pg_ebr") == 0)
		{
			drops_ebr = true;
			break;
		}
	}
	if (!drops_ebr)
		return;
	if (ebr_in_internal())
		return;
	if (ebr_uninstall_prepared())
	{
		/* The token is one-shot, even if the subsequent DROP fails. */
		ebr_set_uninstall_prepared(false);
		return;
	}
	ebr_raise("2BP01", NULL, "Call ebr.prepare_uninstall() first.",
			  "DROP EXTENSION pg_ebr requires an explicit uninstall preparation");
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
				guard_extension_drop((DropStmt *) parsetree);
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
					Oid			function;

					if (alter_function_changes_search_path(s))
					{
						function = crossedition_function_reference(s->objtype, (Node *) s->func);
						if (OidIsValid(function) && !superuser())
							ebr_raise("55000", NULL,
									  "Recreate the crossedition trigger to change its edition.",
									  "cannot change search_path of crossedition trigger function %s",
									  format_procedure(function));
					}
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
				if (!route_grant((GrantStmt *) parsetree))
				{
					if (qc)
						SetQueryCompletion(qc, ((GrantStmt *) parsetree)->is_grant ? CMDTAG_GRANT : CMDTAG_REVOKE, 0);
					return;
				}
				break;
			case T_CreateTrigStmt:
				if (handle_create_ev_trigger((CreateTrigStmt *) parsetree))
				{
					if (qc)
						SetQueryCompletion(qc, CMDTAG_CREATE_TRIGGER, 0);
					return;
				}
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
static Oid	resolve_outer_user = InvalidOid;
static uint64 resolve_auth_seen = 0;

/* The enabled schemas and their layers. */
typedef struct LayerEntry
{
	Oid			nsp;			/* hash key */
	bool		is_base;		/* an enabled schema, where the root versions are */
	bool		has_edition;
	bool		in_chain;		/* set by layer_chain_load() */
	char		edition[NAMEDATALEN];
} LayerEntry;

static HTAB *layer_cache = NULL;
static bool layer_chain_loaded = false;

/* Set by the invalidation callbacks. They can run at any point of a statement's analysis (each
 * lock taken reads the invalidation queue), so they never touch the cache itself: the statement
 * being analysed keeps a usable cache, looks objects up again instead of trusting it, and the
 * next statement rebuilds it. */
static bool resolve_stale = false;

/* What a REPEATABLE READ transaction read with its own, old, snapshot is not true after it. */
static void
snapshot_xact_callback(XactEvent event, void *arg)
{
	if (IsolationUsesXactSnapshot())
	{
		resolve_stale = true;
		sess_valid = false;
	}
}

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
	if (layer_cache != NULL)
	{
		hash_destroy(layer_cache);
		layer_cache = NULL;
	}
	layer_chain_loaded = false;
}

static void
resolve_inval_syscache(Datum arg, int cacheid, uint32 hashvalue)
{
	resolve_stale = true;
}

static void
resolve_inval_relcache(Datum arg, Oid relid)
{
	resolve_stale = true;
}

/* Called once per statement, before anything is resolved. */
static void
resolve_prepare(void)
{
	const char *path = namespace_search_path ? namespace_search_path : "";
	HASHCTL		ctl;
	List	   *layers;
	ListCell   *lc;

	if (!resolve_stale && resolve_cache != NULL && layer_cache != NULL && resolve_path != NULL &&
		resolve_user == GetUserId() && resolve_outer_user == GetOuterUserId() &&
		resolve_auth_seen == sess_auth_generation && strcmp(path, resolve_path) == 0)
		return;
	resolve_reset();
	/* cleared before reading: an invalidation that arrives meanwhile sets it again */
	resolve_stale = false;
	resolve_auth_seen = sess_auth_generation;
	/* an error here leaves no cache */
	layers = ebr_qrows("SELECT n.oid, s.schema_name, l.edition_name FROM pg_catalog.pg_namespace n"
					   " LEFT JOIN ebr.enabled_schema s ON s.schema_name = n.nspname"
					   " LEFT JOIN ebr.layer l ON l.layer_schema = n.nspname"
					   " WHERE s.schema_name IS NOT NULL OR l.layer_schema IS NOT NULL", 0);
	memset(&ctl, 0, sizeof(ctl));
	ctl.keysize = sizeof(Oid) * 2;
	ctl.entrysize = sizeof(ResolveEntry);
	ctl.hcxt = TopMemoryContext;
	resolve_cache = hash_create("pg_ebr resolve", 64, &ctl, HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
	resolve_path = MemoryContextStrdup(TopMemoryContext, path);
	resolve_user = GetUserId();
	resolve_outer_user = GetOuterUserId();
	ctl.keysize = sizeof(Oid);
	ctl.entrysize = sizeof(LayerEntry);
	layer_cache = hash_create("pg_ebr layers", 64, &ctl, HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
	foreach(lc, layers)
	{
		char	  **row = (char **) lfirst(lc);
		Oid			nsp = (Oid) strtoul(row[0], NULL, 10);
		LayerEntry *layer = hash_search(layer_cache, &nsp, HASH_ENTER, NULL);

		layer->is_base = row[1] != NULL;
		layer->has_edition = row[2] != NULL;
		layer->in_chain = false;
		strlcpy(layer->edition, row[2] != NULL ? row[2] : "", NAMEDATALEN);
	}
}

/* Which layers belong to the current edition or its ancestors. Only done when a statement refers to
 * a layer: with an inconsistent search_path ebr_current_edition() fails, but SELECT 1 must not. */
static void
layer_chain_load(void)
{
	List	   *chain = ebr_chain(ebr_current_edition());
	HASH_SEQ_STATUS scan;
	LayerEntry *layer;

	hash_seq_init(&scan, layer_cache);
	while ((layer = hash_seq_search(&scan)) != NULL)
		layer->in_chain = layer->has_edition && ebr_list_has(chain, layer->edition);
	layer_chain_loaded = true;
}

/*
 * Is nsp an enabled schema, where a reference must be resolved to the version of the current
 * edition? The name of a layer can only be used from its edition and from the descendants of it,
 * which see its objects too.
 */
static bool
reference_to_resolve(Oid nsp)
{
	LayerEntry *layer;

	if (nsp == PG_CATALOG_NAMESPACE)
		return false;
	layer = hash_search(layer_cache, &nsp, HASH_FIND, NULL);
	if (layer == NULL)
		return false;
	if (layer->has_edition)
	{
		if (!layer_chain_loaded || resolve_stale)
			layer_chain_load();
		if (!layer->in_chain)
			ebr_raise("42501", "ORA-38802",
					  "Use an unqualified name or switch to that edition with ebr.set_edition.",
					  "cannot access edition %s from edition %s", layer->edition, ebr_current_edition());
	}
	return layer->is_base;
}

/* The visible version for (classid, objid); InvalidOid when it does not exist in this edition. */
static Oid
visible_version(Oid classid, Oid objid)
{
	Oid			key[2] = {classid, objid};
	ResolveEntry *e;
	Oid			visible;

	if (!resolve_stale)
	{
		e = hash_search(resolve_cache, key, HASH_FIND, NULL);
		if (e != NULL)
			return e->visible;
	}
	if (!ebr_lookup_visible_version(classid, objid, &visible))
		visible = InvalidOid;
	e = hash_search(resolve_cache, key, HASH_ENTER, NULL);
	e->visible = visible;
	return visible;
}

/* Can a call of b, already analysed, call a instead? Aggregates and window functions have their own
 * syntax, and so do ordered-set aggregates. */
static bool
same_function_kind(Oid a, Oid b)
{
	char		kind = get_func_prokind(a);
	HeapTuple	ta;
	HeapTuple	tb;
	bool		same;

	if (kind != get_func_prokind(b))
		return false;
	if (kind != PROKIND_AGGREGATE)
		return true;
	ta = SearchSysCache1(AGGFNOID, ObjectIdGetDatum(a));
	tb = SearchSysCache1(AGGFNOID, ObjectIdGetDatum(b));
	same = HeapTupleIsValid(ta) && HeapTupleIsValid(tb) &&
		((Form_pg_aggregate) GETSTRUCT(ta))->aggkind == ((Form_pg_aggregate) GETSTRUCT(tb))->aggkind &&
		((Form_pg_aggregate) GETSTRUCT(ta))->aggnumdirectargs == ((Form_pg_aggregate) GETSTRUCT(tb))->aggnumdirectargs;
	if (HeapTupleIsValid(ta))
		ReleaseSysCache(ta);
	if (HeapTupleIsValid(tb))
		ReleaseSysCache(tb);
	return same;
}

static Oid
swap_function(Oid funcid)
{
	Oid			vis;

	if (!reference_to_resolve(get_func_namespace(funcid)))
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
	if (!same_function_kind(vis, funcid))
		ereport(ERROR, (errcode(ERRCODE_INVALID_OBJECT_DEFINITION),
						errmsg("the version of %s in this edition is not of the same kind (function or aggregate)", format_procedure(funcid)),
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

		if (rte->rtekind != RTE_RELATION || rte->relkind != RELKIND_VIEW)
			continue;
		if (!reference_to_resolve(get_rel_namespace(rte->relid)))
			continue;
		/*
		 * The parser locked the relation this reference first resolved to (the root version);
		 * nothing holds a lock on the edition's version we are swapping in. Take the statement's
		 * lock on it before planning and execution open it, or an assertion-enabled server trips
		 * CheckRelationLockedByMe (and, in general, the substituted relation could be dropped from
		 * under the statement). Waiting for that lock can let another session replace the version:
		 * look it up again until it is stable, as RangeVarGetRelid does.
		 */
		vis = visible_version(RelationRelationId, rte->relid);
		while (OidIsValid(vis) && vis != rte->relid)
		{
			Oid			again;

			LockRelationOid(vis, rte->rellockmode);
			if (!resolve_stale)
				break;
			again = visible_version(RelationRelationId, rte->relid);
			if (again == vis)
				break;
			UnlockRelationOid(vis, rte->rellockmode);
			vis = again;
		}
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
	else if (IsA(node, Aggref))
	{
		Aggref	   *a = (Aggref *) node;

		a->aggfnoid = swap_function(a->aggfnoid);
	}
	else if (IsA(node, WindowFunc))
	{
		WindowFunc *w = (WindowFunc *) node;

		w->winfnoid = swap_function(w->winfnoid);
	}
	return expression_tree_walker(node, resolve_walker, context);
}

/* PostgreSQL 19 made the JumbleState argument of post_parse_analyze_hook const */
#if PG_VERSION_NUM >= 190000
#define EBR_JUMBLE_CONST const
#else
#define EBR_JUMBLE_CONST
#endif

static void
ebr_post_parse_analyze(ParseState *pstate, Query *query, EBR_JUMBLE_CONST JumbleState *jstate)
{
	volatile bool pushed = false;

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
		if (hash_get_num_entries(layer_cache) > 0)
			resolve_query(query);
	}
	PG_FINALLY();
	{
		if (pushed)
			PopActiveSnapshot();
		analyze_depth--;
	}
	PG_END_TRY();
}

void
_PG_init(void)
{
	ebr_internal_init();
	ebr_session_init();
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
	prev_ExecutorStart = ExecutorStart_hook;
	ExecutorStart_hook = ebr_ExecutorStart;
	prev_ExecutorFinish = ExecutorFinish_hook;
	ExecutorFinish_hook = ebr_ExecutorFinish;
	prev_post_parse_analyze = post_parse_analyze_hook;
	post_parse_analyze_hook = ebr_post_parse_analyze;
	CacheRegisterSyscacheCallback(PROCOID, resolve_inval_syscache, (Datum) 0);
	CacheRegisterSyscacheCallback(AUTHOID, auth_inval_callback, (Datum) 0);
	CacheRegisterSyscacheCallback(AUTHMEMROLEMEM, auth_inval_callback, (Datum) 0);
	CacheRegisterRelcacheCallback(resolve_inval_relcache, (Datum) 0);
	RegisterXactCallback(snapshot_xact_callback, NULL);
}
