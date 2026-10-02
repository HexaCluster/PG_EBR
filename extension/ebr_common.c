/*
 * ebr_common.c: helpers shared by the C modules of pg_ebr: error raising, SPI access to the
 * registry, the edition graph and search_path building.
 */
#include "postgres.h"

#include <stdarg.h>

#include "catalog/pg_collation.h"
#include "catalog/pg_type.h"
#include "access/xact.h"
#include "executor/spi.h"
#include "miscadmin.h"
#include "utils/resowner.h"
#include "fmgr.h"
#include "lib/stringinfo.h"
#include "utils/builtins.h"
#include "utils/formatting.h"
#include "utils/guc.h"
#include "utils/hsearch.h"
#include "utils/memutils.h"

#include "mb/pg_wchar.h"

#include "ebr_common.h"

void
ebr_raise(const char *sqlstate, const char *oracle, const char *hint, const char *fmt,...)
{
	StringInfoData msg;
	va_list		ap;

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

static void *
qrun(QMode mode, const char *sql, bool cache, int nargs, va_list ap)
{
	MemoryContext caller = CurrentMemoryContext;
	Oid		   *types = nargs > 0 ? palloc(sizeof(Oid) * nargs) : NULL;
	Datum	   *values = nargs > 0 ? palloc(sizeof(Datum) * nargs) : NULL;
	char	   *nulls = nargs > 0 ? palloc(sizeof(char) * nargs) : NULL;
	void	   *result = NULL;
	int			rc;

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
	if (cache)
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

void
ebr_set_internal(bool on)
{
	(void) set_config_option("ebr.internal", on ? "on" : "off", PGC_USERSET, PGC_S_SESSION,
							 GUC_ACTION_LOCAL, true, 0, false);
}

bool
ebr_in_internal(void)
{
	const char *v = GetConfigOption("ebr.internal", true, false);

	return v != NULL && strcmp(v, "on") == 0;
}

char *
ebr_save_internal(void)
{
	const char *v = GetConfigOption("ebr.internal", true, false);

	return pstrdup(v ? v : "off");
}

void
ebr_restore_internal(const char *saved)
{
	(void) set_config_option("ebr.internal", (saved && saved[0]) ? saved : "off", PGC_USERSET, PGC_S_SESSION,
							 GUC_ACTION_LOCAL, true, 0, false);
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

/* Derived from search_path every time (D-003). */
char *
ebr_current_edition(void)
{
	char	   *v = ebr_qtext("SELECT l.edition_name FROM unnest(current_schemas(false)) WITH ORDINALITY p(n, i) "
							  "JOIN ebr.layer l ON l.layer_schema = p.n ORDER BY p.i LIMIT 1", 0);

	return v ? v : ebr_default_edition();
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
	(void) set_config_option(name, value, superuser() ? PGC_SUSET : PGC_USERSET, PGC_S_SESSION,
							 GUC_ACTION_LOCAL, true, 0, false);
}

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
