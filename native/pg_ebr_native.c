/*
 * pg_ebr_native: C implementation of ebr.trigger_fires(version_id), the WHEN condition of every
 * editioned trigger version. Same decision as the PL/pgSQL version (extension/src/70_triggers.sql),
 * computed from a per-backend in-memory copy of the trigger registry and edition tree.
 *
 * Cache validity:
 *   - registry and edition tree: reloaded after a relcache invalidation of ebr.registry_gen. Every
 *     statement that changes ebr.edition, ebr.layer, ebr.enabled_schema, ebr.setting or
 *     ebr.trigger_version touches that table (statement trigger in 95_packaging.sql), and
 *     PostgreSQL delivers the invalidation to every backend, including this one at the next
 *     command. CacheRegisterRelcacheCallback is an existing extension API, not a new hook.
 *   - session edition: recomputed when search_path or the current user changes (the PL/pgSQL
 *     version derives it from current_schemas(), which depends on both).
 *   - ebr.xt_context and ebr.apply_trigger are read on every call (cheap GUC lookups).
 */
#include "postgres.h"

#include "catalog/namespace.h"
#include "executor/spi.h"
#include "fmgr.h"
#include "miscadmin.h"
#include "utils/builtins.h"
#include "utils/guc.h"
#include "utils/inval.h"
#include "utils/lsyscache.h"
#include "utils/memutils.h"

PG_MODULE_MAGIC;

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
		cache_cxt = AllocSetContextCreate(TopMemoryContext, "pg_ebr_native cache", ALLOCSET_SMALL_SIZES);
	else
		MemoryContextReset(cache_cxt);
	sess_path = NULL;
	sess_ed = -1;
	memo = NULL;

	/* an invalidation arriving while we load clears this again, forcing a reload */
	loaded = true;
	gen_relid = get_relname_relid("registry_gen", get_namespace_oid("ebr", false));

	if (SPI_connect() != SPI_OK_CONNECT)
		elog(ERROR, "pg_ebr_native: SPI_connect failed");

	ret = SPI_execute("SELECT edition_name, parent_name FROM ebr.edition", true, 0);
	if (ret != SPI_OK_SELECT)
		elog(ERROR, "pg_ebr_native: cannot read ebr.edition");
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
		elog(ERROR, "pg_ebr_native: cannot read ebr.trigger_version");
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
		elog(ERROR, "pg_ebr_native: SPI_connect failed");
	if (SPI_execute("SELECT ebr.current_edition()", true, 1) != SPI_OK_SELECT)
		elog(ERROR, "pg_ebr_native: cannot evaluate ebr.current_edition()");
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
	const char *ctx;
	const char *apply;

	if (!loaded)
		load_cache();
	v = (id >= 0 && id <= max_id) ? by_id[id] : NULL;
	if (v == NULL || v->nonexistent)
		PG_RETURN_BOOL(false);

	/* R-28: DML issued from a crossedition trigger body */
	ctx = GetConfigOption("ebr.xt_context", true, false);
	if (ctx != NULL && ctx[0] != '\0')
	{
		const char *colon = strchr(ctx, ':');
		char		kind = (strncmp(ctx, "forward", 7) == 0) ? 'f' : 'v';
		int			ctx_ed = colon ? ed_index(colon + 1) : -1;

		if (v->kind == 'r' || v->kind != kind || ctx_ed < 0)
			PG_RETURN_BOOL(false);
		if (kind == 'f')		/* forward triggers of editions below the body's edition */
			PG_RETURN_BOOL(v->edition != ctx_ed && chain_pos(ctx_ed, v->edition) >= 0);
		/* reverse triggers of editions above it */
		PG_RETURN_BOOL(v->edition != ctx_ed && chain_pos(v->edition, ctx_ed) >= 0);
	}

	/* R-29: while a forward trigger is being applied, only it fires */
	apply = GetConfigOption("ebr.apply_trigger", true, false);
	if (apply != NULL && apply[0] != '\0')
		PG_RETURN_BOOL(pg_strtoint32(apply) == id);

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
