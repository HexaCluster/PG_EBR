/*
 * ebr_common.c: helpers shared by the C modules of pg_ebr: error raising, SPI access to the
 * registry, the edition graph and search_path building.
 */
#include "postgres.h"

#include <stdarg.h>

#include "access/htup_details.h"
#include "catalog/namespace.h"
#include "catalog/pg_language.h"
#include "catalog/pg_proc.h"
#include "catalog/pg_collation.h"
#include "catalog/pg_type.h"
#include "access/xact.h"
#include "executor/spi.h"
#include "miscadmin.h"
#include "utils/resowner.h"
#include "utils/varlena.h"
#include "fmgr.h"
#include "lib/stringinfo.h"
#include "utils/builtins.h"
#include "utils/fmgrprotos.h"
#include "utils/formatting.h"
#include "utils/guc.h"
#include "utils/hsearch.h"
#include "utils/lsyscache.h"
#include "utils/syscache.h"
#include "utils/memutils.h"
#include "utils/snapmgr.h"

#include "mb/pg_wchar.h"

#include "ebr_common.h"

/* Raise with the closest SQLSTATE and the Oracle code in DETAIL (D-013). */
void
ebr_raise(const char *sqlstate, const char *oracle, const char *hint, const char *fmt,...)
{
	StringInfoData msg;
	va_list		ap;

	/* SQLSTATE is always five uppercase alphanumeric characters.  Never read
	 * past a caller-supplied short string while constructing the error. */
	if (sqlstate == NULL || strlen(sqlstate) != 5)
		sqlstate = "XX000";
	else
		for (int i = 0; i < 5; i++)
			if (!((sqlstate[i] >= '0' && sqlstate[i] <= '9') ||
				  (sqlstate[i] >= 'A' && sqlstate[i] <= 'Z')))
			{
				sqlstate = "XX000";
				break;
			}

	initStringInfo(&msg);
	for (;;)
	{
		int			needed;

		va_start(ap, fmt);
		needed = appendStringInfoVA(&msg, fmt, ap);
		va_end(ap);
		if (needed == 0)
			break;
		enlargeStringInfo(&msg, needed);
	}
	ereport(ERROR,
			(errcode(MAKE_SQLSTATE(sqlstate[0], sqlstate[1], sqlstate[2], sqlstate[3], sqlstate[4])),
			 errmsg_internal("%s", msg.data),
			 oracle ? errdetail_internal("Oracle equivalent: %s", oracle) : 0,
			 hint ? errhint("%s", hint) : 0));
	pg_unreachable();
}

/* -------------------------------------------------------------------------------------------
 * SPI helpers
 * -----------------------------------------------------------------------------------------*/

/*
 * Prepared plans for the fixed queries, one per call site. Queries are string literals, so the
 * literal's address identifies the call site; the text is compared too, so a reused address
 * can never run the wrong plan. Dynamic statements (DDL built at run time) go through ebr_exec
 * and are never cached. Saved plans are re-planned by PostgreSQL when the objects they use or
 * search_path change, as PL/pgSQL's are.
 */
typedef struct PlanEntry
{
	const char *key;			/* hash key: address of the query text */
	char	   *text;
	int			nargs;
	SPIPlanPtr	plan;
} PlanEntry;

static HTAB *plan_cache = NULL;

static SPIPlanPtr
cached_plan(const char *sql, int nargs)
{
	PlanEntry  *e;
	bool		found;

	if (plan_cache == NULL)
	{
		HASHCTL		ctl;

		ctl.keysize = sizeof(const char *);
		ctl.entrysize = sizeof(PlanEntry);
		ctl.hcxt = TopMemoryContext;
		plan_cache = hash_create("pg_ebr query plans", 256, &ctl, HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
	}
	e = (PlanEntry *) hash_search(plan_cache, &sql, HASH_ENTER, &found);
	if (found && e->plan != NULL && e->nargs == nargs && strcmp(e->text, sql) == 0)
		return e->plan;
	if (found && e->plan != NULL)
	{
		SPI_freeplan(e->plan);
		pfree(e->text);
	}
	e->plan = NULL;
	e->text = MemoryContextStrdup(TopMemoryContext, sql);
	e->nargs = nargs;
	{
		Oid		   *types = nargs > 0 ? palloc(sizeof(Oid) * nargs) : NULL;
		SPIPlanPtr	plan;

		for (int i = 0; i < nargs; i++)
			types[i] = TEXTOID;
		plan = SPI_prepare(sql, nargs, types);
		if (plan == NULL)
			elog(ERROR, "pg_ebr: SPI_prepare failed (%d): %s", SPI_result, sql);
		if (SPI_keepplan(plan) != 0)
			elog(ERROR, "pg_ebr: SPI_keepplan failed: %s", sql);
		e->plan = plan;
	}
	return e->plan;
}

typedef enum
{
	Q_TEXT,
	Q_BOOL,
	Q_BOOL_LATEST,				/* Q_BOOL with a snapshot taken now, whatever the isolation level */
	Q_LIST,
	Q_EXEC,
	Q_ROW,
	Q_ROWS
} QMode;

/* Every column of one row, copied into the caller's context. */
static char **
copy_row(HeapTuple tup, TupleDesc desc, MemoryContext caller)
{
	char	  **row = MemoryContextAllocZero(caller, sizeof(char *) * Max(desc->natts, 1));

	for (int c = 0; c < desc->natts; c++)
	{
		char	   *v = SPI_getvalue(tup, desc, c + 1);

		row[c] = v ? MemoryContextStrdup(caller, v) : NULL;
	}
	return row;
}

/*
 * The registry queries run with a fixed search_path, whoever calls and whatever path is set: under
 * the caller's path, a function such as unnest(name[]) or an operator created in one of its
 * schemas would be chosen instead of PostgreSQL's, and would run with the rights of the extension
 * owner (SECURITY DEFINER procedures) or of a superuser working in an edition. What depends on the
 * caller's path is read in C before the query (ebr_path_schemas, ebr_render_*, ebr_resolve_*).
 * The setting is undone by ebr_safe_path_end, or by the (sub)transaction abort after an error.
 */
#define EBR_SAFE_PATH "pg_catalog, pg_temp"

int
ebr_safe_path_begin(void)
{
	int			level;

	if (namespace_search_path != NULL && strcmp(namespace_search_path, EBR_SAFE_PATH) == 0)
		return -1;
	level = NewGUCNestLevel();
	(void) set_config_option("search_path", EBR_SAFE_PATH, PGC_USERSET, PGC_S_SESSION, GUC_ACTION_SAVE, true, 0, false);
	return level;
}

void
ebr_safe_path_end(int level)
{
	if (level >= 0)
		AtEOXact_GUC(true, level);
}

static void *
qrun(QMode mode, const char *sql, bool cache, int nargs, va_list ap)
{
	MemoryContext caller = CurrentMemoryContext;
	Oid		   *types = nargs > 0 ? palloc(sizeof(Oid) * nargs) : NULL;
	Datum	   *values = nargs > 0 ? palloc(sizeof(Datum) * nargs) : NULL;
	char	   *nulls = nargs > 0 ? palloc(sizeof(char) * nargs) : NULL;
	void	   *result = NULL;
	int			rc;
	int			path_level = -1;

	if (sql == NULL)
		ereport(ERROR,
				(errcode(ERRCODE_NULL_VALUE_NOT_ALLOWED),
				 errmsg("query string argument of EXECUTE is null")));
	for (int i = 0; i < nargs; i++)
	{
		const char *a = va_arg(ap, const char *);

		types[i] = TEXTOID;
		values[i] = a ? CStringGetTextDatum(a) : (Datum) 0;
		nulls[i] = a ? ' ' : 'n';
	}
	if (SPI_connect() != SPI_OK_CONNECT)
		elog(ERROR, "pg_ebr: SPI_connect failed");
	/* run-time statements are the user's DDL: they keep the caller's path */
	if (cache)
		path_level = ebr_safe_path_begin();
	if (mode == Q_BOOL_LATEST)
		rc = SPI_execute_snapshot(cached_plan(sql, nargs), values, nulls, GetLatestSnapshot(), InvalidSnapshot,
								  true, false, 1);
	else if (cache)
		rc = SPI_execute_plan(cached_plan(sql, nargs), values, nulls, false,
							  (mode == Q_TEXT || mode == Q_BOOL || mode == Q_ROW) ? 1 : 0);
	else
		rc = SPI_execute_with_args(sql, nargs, types, values, nulls, false, 0);
	if (rc < 0)
		elog(ERROR, "pg_ebr: SPI failed (%d): %s", rc, sql);
	if (mode != Q_EXEC && SPI_tuptable != NULL)
	{
		if (mode == Q_ROWS)
		{
			List	   *rows = NIL;

			for (uint64 i = 0; i < SPI_processed; i++)
			{
				char	  **row = copy_row(SPI_tuptable->vals[i], SPI_tuptable->tupdesc, caller);
				MemoryContext old = MemoryContextSwitchTo(caller);

				rows = lappend(rows, row);
				MemoryContextSwitchTo(old);
			}
			result = rows;
		}
		else if (mode == Q_ROW)
		{
			if (SPI_processed > 0)
				result = copy_row(SPI_tuptable->vals[0], SPI_tuptable->tupdesc, caller);
		}
		else if (mode == Q_LIST)
		{
			List	   *list = NIL;

			for (uint64 i = 0; i < SPI_processed; i++)
			{
				char	   *v = SPI_getvalue(SPI_tuptable->vals[i], SPI_tuptable->tupdesc, 1);

				if (v != NULL)
				{
					MemoryContext old = MemoryContextSwitchTo(caller);

					list = lappend(list, pstrdup(v));
					MemoryContextSwitchTo(old);
				}
			}
			result = list;
		}
		else if (SPI_processed > 0)
		{
			char	   *v = SPI_getvalue(SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 1);

			if (v != NULL)
				result = MemoryContextStrdup(caller, v);
		}
	}
	SPI_finish();
	ebr_safe_path_end(path_level);
	return result;
}

char *
ebr_qtext(const char *sql, int nargs,...)
{
	va_list		ap;
	char	   *r;

	va_start(ap, nargs);
	r = qrun(Q_TEXT, sql, true, nargs, ap);
	va_end(ap);
	return r;
}

bool
ebr_qbool(const char *sql, int nargs,...)
{
	va_list		ap;
	char	   *r;

	va_start(ap, nargs);
	r = qrun(Q_BOOL, sql, true, nargs, ap);
	va_end(ap);
	return r != NULL && strcmp(r, "t") == 0;
}

/* ebr_qbool seeing everything committed until now, also under REPEATABLE READ: for a check made
 * after waiting for a lock. */
bool
ebr_qbool_latest(const char *sql, int nargs,...)
{
	va_list		ap;
	char	   *r;

	va_start(ap, nargs);
	r = qrun(Q_BOOL_LATEST, sql, true, nargs, ap);
	va_end(ap);
	return r != NULL && strcmp(r, "t") == 0;
}

List *
ebr_qlist(const char *sql, int nargs,...)
{
	va_list		ap;
	List	   *r;

	va_start(ap, nargs);
	r = qrun(Q_LIST, sql, true, nargs, ap);
	va_end(ap);
	return r;
}

void
ebr_qexec(const char *sql, int nargs,...)
{
	va_list		ap;

	va_start(ap, nargs);
	(void) qrun(Q_EXEC, sql, true, nargs, ap);
	va_end(ap);
}

/* A statement built at run time (DDL): planned once, never cached. */
void
ebr_exec(const char *sql, int nargs,...)
{
	va_list		ap;

	va_start(ap, nargs);
	(void) qrun(Q_EXEC, sql, false, nargs, ap);
	va_end(ap);
}

char **
ebr_qrow(const char *sql, int nargs,...)
{
	va_list		ap;
	char	  **r;

	va_start(ap, nargs);
	r = qrun(Q_ROW, sql, true, nargs, ap);
	va_end(ap);
	return r;
}

List *
ebr_qrows(const char *sql, int nargs,...)
{
	va_list		ap;
	List	   *r;

	va_start(ap, nargs);
	r = qrun(Q_ROWS, sql, true, nargs, ap);
	va_end(ap);
	return r;
}

char *
ebr_array_arg(List *items)
{
	StringInfoData buf;
	ListCell   *lc;

	initStringInfo(&buf);
	foreach(lc, items)
	{
		if (buf.len > 0 || foreach_current_index(lc) > 0)
			appendStringInfoChar(&buf, 31);
		appendStringInfoString(&buf, (char *) lfirst(lc));
	}
	return buf.data;
}

/* -------------------------------------------------------------------------------------------
 * pg_ebr's own DDL marker
 * -----------------------------------------------------------------------------------------*/

/*
 * The internal DDL marker is backend-private state.  The same-named GUC is only a
 * superuser-controlled restore switch; an ordinary session must never be able
 * to disable the event triggers by setting it.
 */
static bool internal_active = false;
static bool internal_restore_guc = false;
static bool internal_init_done = false;

#define EBR_INTERNAL_MAX_LEVEL 64
static bool internal_subxact_saved[EBR_INTERNAL_MAX_LEVEL];
static int registry_write_depth = 0;
static int registry_write_saved[EBR_INTERNAL_MAX_LEVEL];

/* Values used to communicate inside the extension's own DDL pipeline.  Keep them
 * out of the GUC namespace: a placeholder such as ebr.crossedition_kind is
 * otherwise writable by any SQL user.  The small fixed set also makes it
 * possible to save and restore the complete pipeline state at subxact boundaries. */
static const char *const private_names[] = {
	"ebr._snapshot",
	"ebr._lifted",
	"ebr.editioning_view",
	"ebr._ev_done",
	"ebr._last_version",
	"ebr.crossedition_kind",
	"ebr._drop_markers",
	"ebr._noneditionable",
	"ebr._ne_done",
	"ebr._trigger_follows",
	"ebr._trigger_precedes"
};
#define EBR_PRIVATE_COUNT ((int) (sizeof(private_names) / sizeof(private_names[0])))
static char *private_values[EBR_PRIVATE_COUNT];
static char *private_saved[EBR_INTERNAL_MAX_LEVEL][EBR_PRIVATE_COUNT];

static int
private_index(const char *name)
{
	for (int i = 0; i < EBR_PRIVATE_COUNT; i++)
		if (strcmp(private_names[i], name) == 0)
			return i;
	return -1;
}

static void
private_clear_values(char **values)
{
	for (int i = 0; i < EBR_PRIVATE_COUNT; i++)
	{
		if (values[i] != NULL)
			pfree(values[i]);
		values[i] = NULL;
	}
}

static void
private_save_values(int level)
{
	for (int i = 0; i < EBR_PRIVATE_COUNT; i++)
		private_saved[level][i] = private_values[i] != NULL ?
			MemoryContextStrdup(TopMemoryContext, private_values[i]) : NULL;
}

static void
private_discard_saved(int level)
{
	private_clear_values(private_saved[level]);
}

static void
private_restore_saved(int level)
{
	private_clear_values(private_values);
	for (int i = 0; i < EBR_PRIVATE_COUNT; i++)
	{
		private_values[i] = private_saved[level][i];
		private_saved[level][i] = NULL;
	}
}

static void
private_clear_all(void)
{
	private_clear_values(private_values);
	for (int level = 0; level < EBR_INTERNAL_MAX_LEVEL; level++)
		private_clear_values(private_saved[level]);
}

void
ebr_private_set(const char *name, const char *value)
{
	int			i = private_index(name);
	char	   *copy;

	if (i < 0)
		elog(ERROR, "pg_ebr: unknown backend-private value %s", name);
	copy = value != NULL ? MemoryContextStrdup(TopMemoryContext, value) : NULL;
	if (private_values[i] != NULL)
		pfree(private_values[i]);
	private_values[i] = copy;
}

const char *
ebr_private_get(const char *name)
{
	int			i = private_index(name);

	if (i < 0)
		elog(ERROR, "pg_ebr: unknown backend-private value %s", name);
	return private_values[i];
}

static bool uninstall_prepared = false;
static bool uninstall_saved[EBR_INTERNAL_MAX_LEVEL];
/* Consumption is deliberately not transactional: a failed DROP must not
 * re-arm the one-shot token when its subtransaction is rolled back. */
static uint64 uninstall_consumed_seq = 0;
static uint64 uninstall_consumed_saved[EBR_INTERNAL_MAX_LEVEL];

static void
backend_state_fail_closed(void)
{
	/* Excessive nesting must not leave a privileged pipeline switch armed. */
	internal_active = false;
	registry_write_depth = 0;
	ebr_set_uninstall_prepared(false);
	private_clear_all();
}

static void
internal_xact_callback(XactEvent event, void *arg)
{
	if (event == XACT_EVENT_COMMIT || event == XACT_EVENT_ABORT ||
		event == XACT_EVENT_PARALLEL_COMMIT || event == XACT_EVENT_PARALLEL_ABORT ||
		event == XACT_EVENT_PREPARE)
	{
		internal_active = false;
		registry_write_depth = 0;
		private_clear_all();
		/* A prepared statement may be followed by DROP in a new transaction.
		 * An abort, on the other hand, must disarm the one-shot token. */
		if (event == XACT_EVENT_ABORT || event == XACT_EVENT_PARALLEL_ABORT ||
			event == XACT_EVENT_PREPARE)
			ebr_set_uninstall_prepared(false);
	}
}

static void
internal_subxact_callback(SubXactEvent event, SubTransactionId mySubid,
						  SubTransactionId parentSubid, void *arg)
{
	int			level = GetCurrentTransactionNestLevel();

	if (level <= 0 || level >= EBR_INTERNAL_MAX_LEVEL)
	{
		/* A start at the limit must fail closed too: otherwise the next
		 * nested operation can inherit an armed privileged state. */
		if (event != SUBXACT_EVENT_START_SUB || level >= EBR_INTERNAL_MAX_LEVEL)
			backend_state_fail_closed();
		return;
	}
	if (event == SUBXACT_EVENT_START_SUB)
	{
		internal_subxact_saved[level] = internal_active;
		registry_write_saved[level] = registry_write_depth;
		uninstall_saved[level] = uninstall_prepared;
		uninstall_consumed_saved[level] = uninstall_consumed_seq;
		private_save_values(level);
	}
	else if (event == SUBXACT_EVENT_COMMIT_SUB || event == SUBXACT_EVENT_ABORT_SUB)
	{
		internal_active = internal_subxact_saved[level];
		registry_write_depth = registry_write_saved[level];
		if (event == SUBXACT_EVENT_ABORT_SUB)
		{
			private_restore_saved(level);
			/* Restore the token from before this subtransaction only when no
			 * consumption happened here.  A preparation made inside the aborted
			 * block stays disarmed; an unrelated rollback preserves an earlier
			 * valid preparation.  Consumption and fail-closed disarmament are
			 * irreversible, even if a later statement in the block prepared a
			 * new token before the abort. */
			if (uninstall_consumed_seq != uninstall_consumed_saved[level])
				uninstall_prepared = false;
			else
				uninstall_prepared = uninstall_saved[level];
		}
		else
			private_discard_saved(level);
	}
}

void
ebr_internal_init(void)
{
	if (internal_init_done)
		return;
	DefineCustomBoolVariable("ebr.internal",
							 "pg_ebr internal DDL/restore switch (superuser only).",
							 "Internal operations use backend-private state; this GUC is for pg_restore.",
							 &internal_restore_guc, false, PGC_SUSET, 0, NULL, NULL, NULL);
	RegisterXactCallback(internal_xact_callback, NULL);
	RegisterSubXactCallback(internal_subxact_callback, NULL);
	internal_init_done = true;
}

void
ebr_set_internal(bool on)
{
	internal_active = on;
}

bool
ebr_in_internal(void)
{
	return internal_active || internal_restore_guc;
}

char *
ebr_save_internal(void)
{
	/* Save only the backend-private marker.  The restore GUC is independent
	 * and must not turn into a sticky internal_active flag. */
	return pstrdup(internal_active ? "on" : "off");
}

void
ebr_restore_internal(const char *saved)
{
	internal_active = saved != NULL && strcmp(saved, "on") == 0;
}

void
ebr_registry_write_on(void)
{
	registry_write_depth++;
}

void
ebr_registry_write_off(void)
{
	if (registry_write_depth > 0)
		registry_write_depth--;
}

bool
ebr_registry_write_trusted(void)
{
	return registry_write_depth > 0;
}

void
ebr_set_uninstall_prepared(bool prepared)
{
	if (prepared)
		uninstall_prepared = true;
	else
	{
		uninstall_prepared = false;
		/* This sequence is intentionally not restored by subtransaction
		 * callbacks.  It makes consumption and fail-closed disarmament
		 * survive every abort in the current transaction. */
		uninstall_consumed_seq++;
	}
}

bool
ebr_uninstall_prepared(void)
{
	return uninstall_prepared;
}

/* -------------------------------------------------------------------------------------------
 * Editions
 * -----------------------------------------------------------------------------------------*/

/* Lower case, unquoted identifier rules, 30 characters; ora$ prefix reserved. */
char *
ebr_norm_edition(const char *raw)
{
	char	   *n;
	size_t		len;
	int			start = 0;

	if (raw == NULL)
		ebr_raise("22004", NULL, NULL, "edition name must not be null");
	/* btrim (spaces) and lower */
	len = strlen(raw);
	while (start < (int) len && raw[start] == ' ')
		start++;
	while (len > (size_t) start && raw[len - 1] == ' ')
		len--;
	n = str_tolower(raw + start, len - start, DEFAULT_COLLATION_OID);

	if (strncmp(n, "ora$", 4) == 0 && strcmp(n, "ora$base") != 0)
		ebr_raise("42602", "ORA-38804", NULL, "edition name \"%s\" is reserved (ora$ prefix)", raw);
	{
		bool		ok = n[0] != '\0' && ((n[0] >= 'a' && n[0] <= 'z') || n[0] == '_');

		for (const char *p = n + 1; ok && *p; p++)
			ok = (*p >= 'a' && *p <= 'z') || (*p >= '0' && *p <= '9') || *p == '_' || *p == '$';
		if (!ok)
			ebr_raise("42602", "ORA-00931", "Use letters, digits, underscore and dollar sign, starting with a letter or underscore.",
					  "invalid edition name \"%s\"", raw);
	}
	if (pg_mbstrlen(n) > 30)
		ebr_raise("42602", "ORA-00972", NULL, "edition name \"%s\" is longer than 30 characters", raw);
	return n;
}

/* Resolve an existing edition name. */
char *
ebr_edition(const char *raw)
{
	char	   *n = ebr_norm_edition(raw);

	if (!ebr_qbool("SELECT EXISTS (SELECT 1 FROM ebr.edition WHERE edition_name = $1)", 1, n))
		ebr_raise("42704", "ORA-38802", NULL, "edition \"%s\" does not exist", raw);
	return n;
}

bool
ebr_list_has(List *list, const char *s)
{
	ListCell   *lc;

	if (s == NULL)
		return false;
	foreach(lc, list)
		if (strcmp((char *) lfirst(lc), s) == 0)
			return true;
	return false;
}

/* The edition and its ancestors, nearest first (NIL when the edition does not exist). */
List *
ebr_chain(const char *edition)
{
	List	   *chain = NIL;
	const char *cur = edition;
	int			guard = 0;

	while (cur != NULL && guard++ < 10000)
	{
		char	   *parent;

		if (!ebr_qbool("SELECT EXISTS (SELECT 1 FROM ebr.edition WHERE edition_name = $1)", 1, cur))
			break;
		chain = lappend(chain, pstrdup(cur));
		parent = ebr_qtext("SELECT parent_name FROM ebr.edition WHERE edition_name = $1", 1, cur);
		cur = parent;
	}
	return chain;
}

/* The edition and its descendants, nearest first (NIL when the edition does not exist). */
List *
ebr_descendants(const char *edition)
{
	List	   *out = NIL;
	const char *cur = edition;
	int			guard = 0;

	if (edition == NULL || !ebr_qbool("SELECT EXISTS (SELECT 1 FROM ebr.edition WHERE edition_name = $1)", 1, edition))
		return NIL;
	while (cur != NULL && guard++ < 10000)
	{
		out = lappend(out, pstrdup(cur));
		cur = ebr_qtext("SELECT edition_name FROM ebr.edition WHERE parent_name = $1", 1, cur);
	}
	return out;
}

/* No usable ancestor: the root, or the child of a retired root. */
bool
ebr_is_effective_root(const char *edition)
{
	List	   *chain = ebr_chain(edition);
	ListCell   *lc;

	foreach(lc, chain)
	{
		if (foreach_current_index(lc) == 0)
			continue;
		if (ebr_qbool("SELECT usable FROM ebr.edition WHERE edition_name = $1", 1, (char *) lfirst(lc)))
			return false;
	}
	return true;
}

char *
ebr_default_edition(void)
{
	char	   *v = ebr_qtext("SELECT value FROM ebr.setting WHERE name = 'default_edition'", 0);

	return v ? v : pstrdup("ora$base");
}

/* Names of the schemas of the session's search_path, first one first (current_schemas(false)). */
List *
ebr_path_schemas(void)
{
	List	   *names = NIL;
	ListCell   *lc;

	foreach(lc, fetch_search_path(false))
	{
		char	   *nsp = get_namespace_name(lfirst_oid(lc));

		if (nsp != NULL)
			names = lappend(names, nsp);
	}
	return names;
}

/* The entries of search_path as written, "$user" replaced: unlike ebr_path_schemas, schemas the
 * current user may not use are kept. */
static List *
raw_path_schemas(void)
{
	char	   *raw = pstrdup(namespace_search_path ? namespace_search_path : "");
	List	   *names = NIL;
	List	   *out = NIL;
	ListCell   *lc;

	if (!SplitIdentifierString(raw, ',', &names))
		return NIL;
	foreach(lc, names)
	{
		char	   *name = (char *) lfirst(lc);

		if (strcmp(name, "$user") == 0)
			name = GetUserNameFromId(GetUserId(), true);
		if (name != NULL)
			out = lappend(out, name);
	}
	return out;
}

static bool
path_edition_authorized(Oid current, Oid outer, const char *edition)
{
	return ebr_can_use_edition(current, edition) ||
		(outer != current && ebr_can_use_edition(outer, edition));
}

/* A managed layer outside the selected edition's ancestor chain makes name resolution ambiguous:
 * PostgreSQL would resolve a later layer before an ancestor of the reported edition.  Refuse that
 * path instead of allowing the reported edition and the executed object to disagree.  Layers the
 * role may not use are ignored: PostgreSQL removes them from its effective path and the historical
 * manual-path fallback to the default edition must keep working.  An ancestor before the selected
 * layer is also ambiguous when it can shadow the selected edition. */
static void
check_path_edition(const char *edition, Oid current, Oid outer)
{
	List	   *schemas = raw_path_schemas();
	List	   *chain;
	ListCell   *lc;
	int			index = 0;
	int			selected = -1;

	/* Find the same first authorized layer as ebr_current_edition(). */
	foreach(lc, schemas)
	{
		char	   *nsp = (char *) lfirst(lc);
		char	   *schema;
		char	   *layer_edition;

		if (ebr_layer_info(nsp, &schema, &layer_edition) && layer_edition != NULL &&
			path_edition_authorized(current, outer, layer_edition))
		{
			selected = index;
			break;
		}
		index++;
	}
	if (selected < 0)
		return;
	chain = ebr_chain(edition);
	index = 0;
	foreach(lc, schemas)
	{
		char	   *nsp = (char *) lfirst(lc);
		char	   *schema;
		char	   *layer_edition;
		bool		in_chain;
		bool		authorized;

		if (!ebr_layer_info(nsp, &schema, &layer_edition) || layer_edition == NULL)
		{
			index++;
			continue;
		}
		in_chain = ebr_list_has(chain, layer_edition);
		authorized = path_edition_authorized(current, outer, layer_edition);
		if (index < selected && in_chain && strcmp(layer_edition, edition) != 0)
			ebr_raise("42501", "ORA-38802",
					  "Use ebr.set_edition to build a consistent search_path.",
					  "search_path layer %s precedes edition %s and can shadow it",
					  nsp, edition);
		if (index > selected && !in_chain && authorized)
			ebr_raise("42501", "ORA-38802",
					  "Use ebr.set_edition to build a consistent search_path.",
					  "search_path layer %s belongs to edition %s, outside edition %s and its ancestors",
					  nsp, layer_edition, edition);
		index++;
	}
}

/*
 * Derived from search_path every time (D-003): the edition of the first layer the session may use.
 * PostgreSQL changes the current user while a SECURITY DEFINER function or a referential action
 * runs, but that does not change the session's edition (Oracle R-06). So an edition is accepted
 * when the current user or the user who issued the statement (the role set by SET ROLE) may use
 * it, and the path is read as written: PostgreSQL drops from it the schemas that the function's or
 * the table's owner has no USAGE on.
 */
char *
ebr_current_edition(void)
{
	Oid			current = GetUserId();
	Oid			outer = GetOuterUserId();
	ListCell   *lc;

	foreach(lc, ebr_qlist("SELECT l.edition_name FROM unnest(" EBR_SPLIT("$1") ") WITH ORDINALITY p(n, i) "
						  "JOIN ebr.layer l ON l.layer_schema = p.n::name "
						  "JOIN ebr.edition e ON e.edition_name = l.edition_name "
						  "WHERE e.usable GROUP BY l.edition_name ORDER BY min(p.i)", 1, ebr_array_arg(raw_path_schemas())))
	{
		char	   *ed = (char *) lfirst(lc);

		if (ebr_can_use_edition(current, ed) || (outer != current && ebr_can_use_edition(outer, ed)))
		{
			check_path_edition(ed, current, outer);
			return ed;
		}
	}
	return ebr_default_edition();
}

char *
ebr_path_tail(void)
{
	char	   *v = ebr_qtext("SELECT value FROM ebr.setting WHERE name = 'path_tail'", 0);

	return v ? v : pstrdup("\"$user\", public");
}

/* Split a search_path value into its raw entries (quotes kept, spaces trimmed). */
List *
ebr_path_entries(const char *path)
{
	List	   *out = NIL;
	const char *p = path ? path : "";

	while (*p)
	{
		StringInfoData cur;
		bool		inq = false;
		int			s;
		int			e;

		initStringInfo(&cur);
		while (*p && (inq || *p != ','))
		{
			if (*p == '"')
				inq = !inq;
			appendStringInfoChar(&cur, *p);
			p++;
		}
		if (*p == ',')
			p++;
		s = 0;
		e = cur.len;
		while (s < e && cur.data[s] == ' ')
			s++;
		while (e > s && cur.data[e - 1] == ' ')
			e--;
		if (e > s)
			out = lappend(out, pnstrdup(cur.data + s, e - s));
	}
	return out;
}

/* The identifier an entry names (quotes removed, unquoted part folded to lower case). */
char *
ebr_path_ident(const char *entry)
{
	size_t		len = strlen(entry);

	if (len >= 2 && entry[0] == '"' && entry[len - 1] == '"')
	{
		StringInfoData buf;

		initStringInfo(&buf);
		for (size_t i = 1; i + 1 < len; i++)
		{
			appendStringInfoChar(&buf, entry[i]);
			if (entry[i] == '"' && i + 2 < len && entry[i + 1] == '"')
				i++;
		}
		return buf.data;
	}
	return str_tolower(entry, len, DEFAULT_COLLATION_OID);
}

/* The layer schemas of an edition's chain for every enabled schema, home schema first. */
List *
ebr_chain_layers(const char *edition, const char *home)
{
	return ebr_qlist("SELECT l.layer_schema FROM ebr.enabled_schema s "
					 "CROSS JOIN unnest(" EBR_SPLIT("$1") ") WITH ORDINALITY c(ed, i) "
					 "JOIN ebr.layer l ON l.schema_name = s.schema_name AND l.edition_name = c.ed "
					 "ORDER BY (s.schema_name = $2::name) DESC, s.position, c.i",
					 2, ebr_array_arg(ebr_chain(edition)), home);
}

/* search_path text: the chain's layers, then the entries of tail that pg_ebr does not manage. */
char *
ebr_build_path(const char *edition, const char *home, const char *tail)
{
	StringInfoData buf;
	List	   *layers = ebr_chain_layers(edition, home);
	List	   *managed = ebr_qlist("SELECT layer_schema FROM ebr.layer", 0);
	ListCell   *lc;

	initStringInfo(&buf);
	foreach(lc, layers)
	{
		if (buf.len > 0)
			appendStringInfoString(&buf, ", ");
		appendStringInfoString(&buf, quote_identifier((char *) lfirst(lc)));
	}
	foreach(lc, ebr_path_entries(tail))
	{
		char	   *entry = (char *) lfirst(lc);

		if (ebr_list_has(managed, ebr_path_ident(entry)))
			continue;
		if (buf.len > 0)
			appendStringInfoString(&buf, ", ");
		appendStringInfoString(&buf, entry);
	}
	return buf.data;
}

/* -------------------------------------------------------------------------------------------
 * Layers, local settings, subtransactions
 * -----------------------------------------------------------------------------------------*/

bool
ebr_layer_info(const char *nsp, char **schema, char **edition)
{
	char	  **row;

	*schema = *edition = NULL;
	if (nsp == NULL)
		return false;
	row = ebr_qrow("SELECT schema_name, edition_name FROM ebr.layer WHERE layer_schema = $1::name", 1, nsp);
	if (row == NULL)
		return false;
	*schema = row[0];
	*edition = row[1];
	return true;
}

/* Layer schema of (schema, edition). */
char *
ebr_layer_of(const char *schema, const char *edition)
{
	if (schema == NULL || edition == NULL)
		return NULL;
	return ebr_qtext("SELECT layer_schema FROM ebr.layer WHERE schema_name = $1::name AND edition_name = $2",
					 2, schema, edition);
}

/* set_config(name, value, true) */
void
ebr_set_local(const char *name, const char *value)
{
	if (strncmp(name, "ebr.", 4) == 0)
	{
		ebr_private_set(name, value);
		return;
	}
	(void) set_config_option(name, value, superuser() ? PGC_SUSET : PGC_USERSET, PGC_S_SESSION,
							 GUC_ACTION_LOCAL, true, 0, false);
}

/*
 * Evaluate a definition under the search_path of an edition, so that names that resolve the
 * same way print unqualified. Returns the previous search_path so the caller can restore it.
 */
char *
ebr_push_path(const char *edition, const char *home)
{
	char	   *prev = pstrdup(GetConfigOption("search_path", false, false));

	ebr_set_local("search_path", ebr_build_path(edition, home, prev));
	return prev;
}

void
ebr_pop_path(const char *prev)
{
	ebr_set_local("search_path", prev);
}

/*
 * Run fn(arg) in a subtransaction, as a PL/pgSQL EXCEPTION WHEN OTHERS block does. On error the
 * subtransaction is rolled back (settings changed inside it too) and the message is returned.
 */
bool
ebr_try(void (*fn) (void *), void *arg, char **message)
{
	MemoryContext oldcxt = CurrentMemoryContext;
	ResourceOwner oldowner = CurrentResourceOwner;
	volatile bool ok = true;

	*message = NULL;
	BeginInternalSubTransaction(NULL);
	MemoryContextSwitchTo(oldcxt);
	PG_TRY();
	{
		fn(arg);
		ReleaseCurrentSubTransaction();
		MemoryContextSwitchTo(oldcxt);
		CurrentResourceOwner = oldowner;
	}
	PG_CATCH();
	{
		ErrorData  *edata;

		MemoryContextSwitchTo(oldcxt);
		edata = CopyErrorData();
		FlushErrorState();
		RollbackAndReleaseCurrentSubTransaction();
		MemoryContextSwitchTo(oldcxt);
		CurrentResourceOwner = oldowner;
		*message = edata->message;
		ok = false;
	}
	PG_END_TRY();
	return ok;
}

/* -------------------------------------------------------------------------------------------
 * What depends on the caller's search_path: PostgreSQL's own C functions, called directly. No
 * name is looked up to find them, so the path only decides how they print or resolve names.
 * -----------------------------------------------------------------------------------------*/

static char *
call_text(PGFunction fn, Oid arg)
{
	LOCAL_FCINFO(fcinfo, 1);
	Datum		d;

	InitFunctionCallInfoData(*fcinfo, NULL, 1, DEFAULT_COLLATION_OID, NULL, NULL);
	fcinfo->args[0].value = ObjectIdGetDatum(arg);
	fcinfo->args[0].isnull = false;
	d = fn(fcinfo);
	return fcinfo->isnull ? NULL : text_to_cstring(DatumGetTextPP(d));
}

char *
ebr_render_view(Oid view)
{
	return call_text(pg_get_viewdef, view);
}

char *
ebr_render_function(Oid function)
{
	return call_text(pg_get_functiondef, function);
}

/*
 * Can this function be called for a row trigger on an editioning view?
 *
 * ebr._ev_trigger() calls it with the row and the relation of the view, for a BEFORE or AFTER row
 * event.  The trigger manager never does that: for these events the relation is a table and the
 * tuple slots are set.  A procedural language only reads the tuples and the row type, but a
 * function written in C is free to rely on the rest, as unique_key_recheck() does when it reads
 * the tuple slot and then fetches the row from the relation.  Functions written in C, the built-in
 * ones included, are therefore refused.
 */
bool
ebr_ev_trigger_function_ok(Oid function)
{
	HeapTuple	tp = SearchSysCache1(PROCOID, ObjectIdGetDatum(function));
	Oid			lang;

	if (!HeapTupleIsValid(tp))
		return false;
	lang = ((Form_pg_proc) GETSTRUCT(tp))->prolang;
	ReleaseSysCache(tp);
	return lang != INTERNALlanguageId && lang != ClanguageId;
}

char *
ebr_render_trigger(Oid trigger)
{
	return call_text(pg_get_triggerdef, trigger);
}

char *
ebr_render_constraint(Oid constraint)
{
	return call_text(pg_get_constraintdef, constraint);
}

/* to_regclass, to_regprocedure, to_regtype: InvalidOid when the name does not exist. */
Oid
ebr_resolve_name(PGFunction fn, const char *name)
{
	LOCAL_FCINFO(fcinfo, 1);
	Datum		d;

	if (name == NULL)
		return InvalidOid;
	InitFunctionCallInfoData(*fcinfo, NULL, 1, DEFAULT_COLLATION_OID, NULL, NULL);
	fcinfo->args[0].value = CStringGetTextDatum(name);
	fcinfo->args[0].isnull = false;
	d = fn(fcinfo);
	return fcinfo->isnull ? InvalidOid : DatumGetObjectId(d);
}
