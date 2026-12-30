/*
 * ebr_editions.c: editions, the session and default edition, USE privilege, retiring and
 * dropping editions, enabling schemas, and SYS_CONTEXT. SQL-callable C functions and
 * procedures (declared in src/20_util.sql, src/30_editions.sql, src/40_dictionary.sql).
 */
#include "postgres.h"

#include "access/htup_details.h"
#include "access/xact.h"
#include "catalog/pg_type.h"
#include "catalog/namespace.h"
#include "fmgr.h"
#include "funcapi.h"
#include "lib/stringinfo.h"
#include "miscadmin.h"
#include "utils/array.h"
#include "commands/dbcommands.h"
#include "utils/builtins.h"
#include "utils/fmgroids.h"
#include "utils/guc.h"
#include "utils/lsyscache.h"
#include "utils/memutils.h"

#include "ebr_common.h"

#define TEXT_ARG_OR_NULL(n) (PG_ARGISNULL(n) ? NULL : text_to_cstring(PG_GETARG_TEXT_PP(n)))
#define NAME_ARG_OR_NULL(n) (PG_ARGISNULL(n) ? NULL : pstrdup(NameStr(*PG_GETARG_NAME(n))))

static char *session_edition = NULL;
static char *session_edition_guc = NULL;
static Oid session_edition_user = InvalidOid;
static bool session_init_done = false;

#define EBR_SESSION_MAX_LEVEL 64
static char *session_saved[EBR_SESSION_MAX_LEVEL];
static Oid session_user_saved[EBR_SESSION_MAX_LEVEL];
static char *session_top_saved = NULL;
static Oid session_top_user_saved = InvalidOid;
static bool session_top_saved_valid = false;

static bool can_use_edition(const char *ed);

static void
session_xact_callback(XactEvent event, void *arg)
{
	bool		abort = event == XACT_EVENT_ABORT || event == XACT_EVENT_PARALLEL_ABORT ||
		event == XACT_EVENT_PREPARE;
	bool		end = abort || event == XACT_EVENT_COMMIT || event == XACT_EVENT_PARALLEL_COMMIT;

	if (!end)
		return;
	if (abort)
	{
		if (session_top_saved_valid)
		{
			if (session_edition != NULL)
				pfree(session_edition);
			session_edition = session_top_saved;
			session_edition_user = session_top_user_saved;
			session_top_saved = NULL;
		}
	}
	else if (session_top_saved_valid)
	{
		if (session_top_saved != NULL)
			pfree(session_top_saved);
		session_top_saved = NULL;
	}
	session_top_saved_valid = false;
}

static void
session_subxact_callback(SubXactEvent event, SubTransactionId mySubid,
						 SubTransactionId parentSubid, void *arg)
{
	int			level = GetCurrentTransactionNestLevel();

	if (level <= 0 || level >= EBR_SESSION_MAX_LEVEL)
		return;
	if (event == SUBXACT_EVENT_START_SUB)
	{
		session_saved[level] = session_edition != NULL ? MemoryContextStrdup(TopMemoryContext, session_edition) : NULL;
		session_user_saved[level] = session_edition_user;
	}
	else if (event == SUBXACT_EVENT_COMMIT_SUB || event == SUBXACT_EVENT_ABORT_SUB)
	{
		if (event == SUBXACT_EVENT_ABORT_SUB)
		{
			if (session_edition != NULL)
				pfree(session_edition);
			session_edition = session_saved[level];
			session_edition_user = session_user_saved[level];
			session_saved[level] = NULL;
		}
		else if (session_saved[level] != NULL)
			pfree(session_saved[level]);
		session_saved[level] = NULL;
	}
}

void
ebr_session_init(void)
{
	if (session_init_done)
		return;
	/* Keep the old name reserved, but never trust it as session state. */
	DefineCustomStringVariable("ebr.session_edition",
							   "Reserved pg_ebr session edition setting (superuser only).",
							   "The authoritative session edition is held by the backend.",
							   &session_edition_guc, NULL, PGC_SUSET, 0, NULL, NULL, NULL);
	RegisterXactCallback(session_xact_callback, NULL);
	RegisterSubXactCallback(session_subxact_callback, NULL);
	session_init_done = true;
}

void
ebr_set_session_edition(const char *edition)
{
	char	   *copy;

	if (edition == NULL)
		return;
	/* Remember the value from before the top-level transaction so ROLLBACK
	 * restores both search_path and the private session edition. */
	if (!session_top_saved_valid)
	{
		session_top_saved = session_edition != NULL ? MemoryContextStrdup(TopMemoryContext, session_edition) : NULL;
		session_top_user_saved = session_edition_user;
		session_top_saved_valid = true;
	}
	copy = MemoryContextStrdup(TopMemoryContext, edition);
	if (session_edition != NULL)
		pfree(session_edition);
	session_edition = copy;
	session_edition_user = GetUserId();
}

static Datum
text_array_datum(List *items)
{
	int			n = list_length(items);
	Datum	   *elems = palloc(sizeof(Datum) * Max(n, 1));
	ListCell   *lc;

	foreach(lc, items)
		elems[foreach_current_index(lc)] = CStringGetTextDatum((char *) lfirst(lc));
	return PointerGetDatum(construct_array_builtin(elems, n, TEXTOID));
}

static Datum
name_array_datum(List *items)
{
	int			n = list_length(items);
	Datum	   *elems = palloc(sizeof(Datum) * Max(n, 1));
	ListCell   *lc;

	foreach(lc, items)
	{
		Name		nm = (Name) palloc0(NAMEDATALEN);

		namestrcpy(nm, (char *) lfirst(lc));
		elems[foreach_current_index(lc)] = NameGetDatum(nm);
	}
	return PointerGetDatum(construct_array_builtin(elems, n, NAMEOID));
}

static Datum
name_datum(const char *s)
{
	Name		nm = (Name) palloc0(NAMEDATALEN);

	namestrcpy(nm, s);
	return NameGetDatum(nm);
}

/* -------------------------------------------------------------------------------------------
 * SQL-callable helpers (used by the SQL and PL/pgSQL parts that are not ported yet)
 * -----------------------------------------------------------------------------------------*/

PG_FUNCTION_INFO_V1(ebr_raise_sql);
Datum
ebr_raise_sql(PG_FUNCTION_ARGS)
{
	char	   *state = TEXT_ARG_OR_NULL(0);
	char	   *msg = TEXT_ARG_OR_NULL(1);
	char	   *oracle = TEXT_ARG_OR_NULL(2);
	char	   *hint = TEXT_ARG_OR_NULL(3);

	if (hint != NULL && hint[0] == '\0')
		hint = NULL;
	ebr_raise(state ? state : "P0001", oracle, hint, "%s", msg ? msg : "");
	PG_RETURN_VOID();
}

PG_FUNCTION_INFO_V1(ebr_norm_edition_sql);
Datum
ebr_norm_edition_sql(PG_FUNCTION_ARGS)
{
	PG_RETURN_TEXT_P(cstring_to_text(ebr_norm_edition(TEXT_ARG_OR_NULL(0))));
}

PG_FUNCTION_INFO_V1(ebr_edition_sql);
Datum
ebr_edition_sql(PG_FUNCTION_ARGS)
{
	PG_RETURN_TEXT_P(cstring_to_text(ebr_edition(TEXT_ARG_OR_NULL(0))));
}

PG_FUNCTION_INFO_V1(ebr_chain_sql);
Datum
ebr_chain_sql(PG_FUNCTION_ARGS)
{
	List	   *chain = PG_ARGISNULL(0) ? NIL : ebr_chain(TEXT_ARG_OR_NULL(0));

	if (chain == NIL)
		PG_RETURN_NULL();
	PG_RETURN_DATUM(text_array_datum(chain));
}

PG_FUNCTION_INFO_V1(ebr_descendants_sql);
Datum
ebr_descendants_sql(PG_FUNCTION_ARGS)
{
	List	   *d = PG_ARGISNULL(0) ? NIL : ebr_descendants(TEXT_ARG_OR_NULL(0));

	if (d == NIL)
		PG_RETURN_NULL();
	PG_RETURN_DATUM(text_array_datum(d));
}

PG_FUNCTION_INFO_V1(ebr_leaf_sql);
Datum
ebr_leaf_sql(PG_FUNCTION_ARGS)
{
	char	   *v = ebr_qtext("SELECT e.edition_name FROM ebr.edition e "
							  "WHERE NOT EXISTS (SELECT 1 FROM ebr.edition c WHERE c.parent_name = e.edition_name)", 0);

	if (v == NULL)
		PG_RETURN_NULL();
	PG_RETURN_TEXT_P(cstring_to_text(v));
}

PG_FUNCTION_INFO_V1(ebr_is_effective_root_sql);
Datum
ebr_is_effective_root_sql(PG_FUNCTION_ARGS)
{
	PG_RETURN_BOOL(ebr_is_effective_root(TEXT_ARG_OR_NULL(0)));
}

/* (schema_name name, edition_name text) of a layer schema; NULL when not managed. */
PG_FUNCTION_INFO_V1(ebr_layer_info_sql);
Datum
ebr_layer_info_sql(PG_FUNCTION_ARGS)
{
	char	   *layer = NAME_ARG_OR_NULL(0);
	char	   *schema;
	char	   *edition;
	TupleDesc	tupdesc;
	Datum		values[2];
	bool		nulls[2] = {false, false};

	if (layer == NULL)
		PG_RETURN_NULL();
	schema = ebr_qtext("SELECT schema_name FROM ebr.layer WHERE layer_schema = $1::name", 1, layer);
	if (schema == NULL)
		PG_RETURN_NULL();
	edition = ebr_qtext("SELECT edition_name FROM ebr.layer WHERE layer_schema = $1::name", 1, layer);
	if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
		elog(ERROR, "ebr._layer_info: return type must be a row type");
	tupdesc = BlessTupleDesc(tupdesc);
	values[0] = name_datum(schema);
	values[1] = CStringGetTextDatum(edition);
	PG_RETURN_DATUM(HeapTupleGetDatum(heap_form_tuple(tupdesc, values, nulls)));
}

PG_FUNCTION_INFO_V1(ebr_layer_of_sql);
Datum
ebr_layer_of_sql(PG_FUNCTION_ARGS)
{
	char	   *v;

	if (PG_ARGISNULL(0) || PG_ARGISNULL(1))
		PG_RETURN_NULL();
	v = ebr_qtext("SELECT layer_schema FROM ebr.layer WHERE schema_name = $1::name AND edition_name = $2",
				  2, NAME_ARG_OR_NULL(0), TEXT_ARG_OR_NULL(1));
	if (v == NULL)
		PG_RETURN_NULL();
	PG_RETURN_DATUM(name_datum(v));
}

PG_FUNCTION_INFO_V1(ebr_is_managed_schema_sql);
Datum
ebr_is_managed_schema_sql(PG_FUNCTION_ARGS)
{
	if (PG_ARGISNULL(0))
		PG_RETURN_BOOL(false);
	PG_RETURN_BOOL(ebr_qbool("SELECT EXISTS (SELECT 1 FROM ebr.layer WHERE layer_schema = $1::name)", 1, NAME_ARG_OR_NULL(0)));
}

PG_FUNCTION_INFO_V1(ebr_path_entries_sql);
Datum
ebr_path_entries_sql(PG_FUNCTION_ARGS)
{
	PG_RETURN_DATUM(text_array_datum(ebr_path_entries(TEXT_ARG_OR_NULL(0))));
}

PG_FUNCTION_INFO_V1(ebr_path_ident_sql);
Datum
ebr_path_ident_sql(PG_FUNCTION_ARGS)
{
	if (PG_ARGISNULL(0))
		PG_RETURN_NULL();
	PG_RETURN_TEXT_P(cstring_to_text(ebr_path_ident(TEXT_ARG_OR_NULL(0))));
}

PG_FUNCTION_INFO_V1(ebr_chain_layers_sql);
Datum
ebr_chain_layers_sql(PG_FUNCTION_ARGS)
{
	PG_RETURN_DATUM(name_array_datum(ebr_chain_layers(TEXT_ARG_OR_NULL(0), NAME_ARG_OR_NULL(1))));
}

PG_FUNCTION_INFO_V1(ebr_build_path_sql);
Datum
ebr_build_path_sql(PG_FUNCTION_ARGS)
{
	PG_RETURN_TEXT_P(cstring_to_text(ebr_build_path(TEXT_ARG_OR_NULL(0), NAME_ARG_OR_NULL(1), TEXT_ARG_OR_NULL(2))));
}

PG_FUNCTION_INFO_V1(ebr_path_tail_sql);
Datum
ebr_path_tail_sql(PG_FUNCTION_ARGS)
{
	PG_RETURN_TEXT_P(cstring_to_text(ebr_path_tail()));
}

PG_FUNCTION_INFO_V1(ebr_internal_sql);
Datum
ebr_internal_sql(PG_FUNCTION_ARGS)
{
	ebr_set_internal(!PG_ARGISNULL(0) && PG_GETARG_BOOL(0));
	PG_RETURN_VOID();
}

PG_FUNCTION_INFO_V1(ebr_in_internal_sql);
Datum
ebr_in_internal_sql(PG_FUNCTION_ARGS)
{
	PG_RETURN_BOOL(ebr_in_internal());
}

/* -------------------------------------------------------------------------------------------
 * Current, session and default edition
 * -----------------------------------------------------------------------------------------*/

/* The same authorization predicate is used by set_edition, search_path_for and
 * current_edition.  In particular, USE on a child does not authorize its parent. */
bool
ebr_can_use_edition(Oid user, const char *ed)
{
	char	   *u = psprintf("%u", user);

	if (ed == NULL)
		return false;
	if (!ebr_qbool("SELECT usable FROM ebr.edition WHERE edition_name = $1", 1, ed))
		return false;
	if (superuser_arg(user))
		return true;
	if (strcmp(ed, ebr_default_edition()) == 0)
		return true;
	if (ebr_qbool("SELECT EXISTS (SELECT 1 FROM ebr.role_default d JOIN pg_catalog.pg_roles r ON r.rolname = d.role_name "
				  "WHERE d.edition_name = $1 AND pg_catalog.pg_has_role($2::oid, r.oid, 'MEMBER'))", 2, ed, u))
		return true;
	if (ebr_qbool("SELECT EXISTS (SELECT 1 FROM ebr.use_grant g LEFT JOIN pg_catalog.pg_roles r ON r.rolname = g.grantee "
				  "WHERE g.edition_name = $1 AND (g.grantee = 'public' OR pg_catalog.pg_has_role($2::oid, r.oid, 'MEMBER')))", 2, ed, u))
		return true;
	return false;
}

static bool
can_use_edition(const char *ed)
{
	return ebr_can_use_edition(GetUserId(), ed);
}

PG_FUNCTION_INFO_V1(ebr_can_use_edition_sql);
Datum
ebr_can_use_edition_sql(PG_FUNCTION_ARGS)
{
	PG_RETURN_BOOL(can_use_edition(TEXT_ARG_OR_NULL(0)));
}

PG_FUNCTION_INFO_V1(ebr_current_edition_sql);
Datum
ebr_current_edition_sql(PG_FUNCTION_ARGS)
{
	PG_RETURN_TEXT_P(cstring_to_text(ebr_current_edition()));
}

char *
ebr_session_edition(void)
{
	if (session_edition != NULL && session_edition[0] != '\0' &&
		session_edition_user == GetUserId() && can_use_edition(session_edition))
		return pstrdup(session_edition);
	return ebr_current_edition();
}

PG_FUNCTION_INFO_V1(ebr_session_edition_sql);
Datum
ebr_session_edition_sql(PG_FUNCTION_ARGS)
{
	PG_RETURN_TEXT_P(cstring_to_text(ebr_session_edition()));
}

PG_FUNCTION_INFO_V1(ebr_default_edition_sql);
Datum
ebr_default_edition_sql(PG_FUNCTION_ARGS)
{
	PG_RETURN_TEXT_P(cstring_to_text(ebr_default_edition()));
}

PG_FUNCTION_INFO_V1(ebr_search_path_for_sql);
Datum
ebr_search_path_for_sql(PG_FUNCTION_ARGS)
{
	char	   *ed = ebr_edition(TEXT_ARG_OR_NULL(0));

	if (!can_use_edition(ed))
		ebr_raise("42501", "ORA-38802", "GRANT USE: CALL ebr.grant_use(edition, role).",
				  "permission denied to use edition \"%s\"", ed);
	PG_RETURN_TEXT_P(cstring_to_text(ebr_build_path(ed, NAME_ARG_OR_NULL(1), ebr_path_tail())));
}

/* -------------------------------------------------------------------------------------------
 * USE grants, layers, defaults
 * -----------------------------------------------------------------------------------------*/

static char *
role_sql(const char *g)
{
	return strcmp(g, "public") == 0 ? pstrdup("PUBLIC") : pstrdup(quote_identifier(g));
}

/*
 * Grant USAGE on each non-root layer to exactly the roles that hold USE on its edition or on a
 * descendant, PUBLIC on the default edition's chain, and each role on its role default's chain
 * (R-04). Layer USAGE is owned by pg_ebr.
 */
static void
apply_use_grants(void)
{
	List	   *layers = ebr_qlist("SELECT l.layer_schema FROM ebr.layer l JOIN pg_catalog.pg_namespace n ON n.nspname = l.layer_schema "
								   "WHERE l.layer_schema <> l.schema_name ORDER BY 1", 0);
	ListCell   *lc;
	List	   *default_chain = ebr_chain(ebr_default_edition());

	foreach(lc, layers)
	{
		char	   *layer = (char *) lfirst(lc);
		char	   *edition = ebr_qtext("SELECT edition_name FROM ebr.layer WHERE layer_schema = $1::name", 1, layer);
		List	   *want;
		List	   *have;
		ListCell   *g;

		want = ebr_qlist("SELECT DISTINCT g2::name FROM ("
						 "  SELECT u.grantee::text AS g2 FROM ebr.use_grant u"
						 "  WHERE u.edition_name = ANY (" EBR_SPLIT("$1") ")"
						 "    AND (u.grantee = 'public' OR EXISTS (SELECT 1 FROM pg_catalog.pg_roles WHERE rolname = u.grantee))"
						 "  UNION ALL SELECT 'public' WHERE $2::boolean"
						 "  UNION ALL SELECT d.role_name::text FROM ebr.role_default d"
						 "  WHERE EXISTS (SELECT 1 FROM pg_catalog.pg_roles WHERE rolname = d.role_name)"
						 "    AND $3 = ANY (ebr._chain(d.edition_name))) x ORDER BY 1",
						 3, ebr_array_arg(ebr_descendants(edition)),
						 ebr_list_has(default_chain, edition) ? "true" : "false", edition);
		have = ebr_qlist("SELECT DISTINCT CASE WHEN a.grantee = 0 THEN 'public' ELSE a.grantee::regrole::name END "
						 "FROM pg_catalog.pg_namespace n, aclexplode(n.nspacl) a "
						 "WHERE n.nspname = $1::name AND a.privilege_type = 'USAGE' "
						 "  AND (a.grantee = 0 OR a.grantee <> n.nspowner) ORDER BY 1", 1, layer);
		foreach(g, want)
			if (!ebr_list_has(have, (char *) lfirst(g)))
				ebr_exec(psprintf("GRANT USAGE ON SCHEMA %s TO %s", quote_identifier(layer), role_sql((char *) lfirst(g))), 0);
		foreach(g, have)
			if (!ebr_list_has(want, (char *) lfirst(g)))
				ebr_exec(psprintf("REVOKE USAGE ON SCHEMA %s FROM %s", quote_identifier(layer), role_sql((char *) lfirst(g))), 0);
	}
}

PG_FUNCTION_INFO_V1(ebr_apply_use_grants_sql);
Datum
ebr_apply_use_grants_sql(PG_FUNCTION_ARGS)
{
	apply_use_grants();
	PG_RETURN_VOID();
}

/* The layer schema of (schema, edition): owned by the schema's owner, CREATE copied from it. */
static char *
create_layer(const char *schema, const char *edition)
{
	char	   *layer = psprintf("%s$%s", schema, edition);
	char	   *owner;
	ListCell   *lc;

	if (strlen(layer) > 63)
		ebr_raise("42602", NULL, NULL, "layer schema name \"%s$%s\" would exceed 63 bytes", schema, edition);
	if (ebr_qbool("SELECT EXISTS (SELECT 1 FROM pg_catalog.pg_namespace WHERE nspname = $1::name)", 1, layer))
		ebr_raise("42P06", NULL, NULL, "schema \"%s\" already exists and is not a pg_ebr layer", layer);
	owner = ebr_qtext("SELECT nspowner::regrole::name FROM pg_catalog.pg_namespace WHERE nspname = $1::name", 1, schema);
	ebr_set_internal(true);
	ebr_exec(psprintf("CREATE SCHEMA %s AUTHORIZATION %s", quote_identifier(layer), quote_identifier(owner)), 0);
	foreach(lc, ebr_qlist("SELECT DISTINCT CASE WHEN x.grantee = 0 THEN 'PUBLIC' ELSE quote_ident(x.grantee::regrole::text) END "
						  "FROM pg_catalog.pg_namespace n, aclexplode(n.nspacl) x "
						  "WHERE n.nspname = $1::name AND x.privilege_type = 'CREATE' AND x.grantee <> n.nspowner", 1, schema))
		ebr_exec(psprintf("GRANT CREATE ON SCHEMA %s TO %s", quote_identifier(layer), (char *) lfirst(lc)), 0);
	ebr_exec(psprintf("COMMENT ON SCHEMA %s IS %s", quote_identifier(layer),
					   quote_literal_cstr(psprintf("pg_ebr layer of schema %s for edition %s", schema, edition))), 0);
	ebr_set_internal(false);
	ebr_qexec("INSERT INTO ebr.layer VALUES ($1, $2::name, $3::name)", 3, edition, schema, layer);
	return layer;
}

PG_FUNCTION_INFO_V1(ebr_create_layer_sql);
Datum
ebr_create_layer_sql(PG_FUNCTION_ARGS)
{
	PG_RETURN_DATUM(name_datum(create_layer(NAME_ARG_OR_NULL(0), TEXT_ARG_OR_NULL(1))));
}

/* Re-apply stored default editions (database and roles). */
static void
refresh_defaults(void)
{
	char	   *tail = ebr_path_tail();
	ListCell   *lc;

	if (ebr_qbool("SELECT EXISTS (SELECT 1 FROM ebr.enabled_schema)", 0))
		ebr_exec(psprintf("ALTER DATABASE %s SET search_path TO %s", quote_identifier(get_database_name(MyDatabaseId)),
						   ebr_build_path(ebr_default_edition(), NULL, tail)), 0);
	foreach(lc, ebr_qlist("SELECT role_name FROM ebr.role_default ORDER BY 1", 0))
	{
		char	   *role = (char *) lfirst(lc);
		char	   *ed;

		if (!ebr_qbool("SELECT EXISTS (SELECT 1 FROM pg_catalog.pg_roles WHERE rolname = $1::name)", 1, role))
			continue;
		ed = ebr_qtext("SELECT edition_name FROM ebr.role_default WHERE role_name = $1::name", 1, role);
		ebr_exec(psprintf("ALTER ROLE %s IN DATABASE %s SET search_path TO %s", quote_identifier(role),
						   quote_identifier(get_database_name(MyDatabaseId)), ebr_build_path(ed, NULL, tail)), 0);
	}
}

PG_FUNCTION_INFO_V1(ebr_refresh_defaults_sql);
Datum
ebr_refresh_defaults_sql(PG_FUNCTION_ARGS)
{
	refresh_defaults();
	PG_RETURN_VOID();
}

/* -------------------------------------------------------------------------------------------
 * Procedures
 * -----------------------------------------------------------------------------------------*/

/* CREATE EDITION name [AS CHILD OF parent] */
PG_FUNCTION_INFO_V1(ebr_create_edition);
Datum
ebr_create_edition(PG_FUNCTION_ARGS)
{
	char	   *name = ebr_norm_edition(TEXT_ARG_OR_NULL(0));
	char	   *parent;
	ListCell   *lc;

	if (ebr_qbool("SELECT EXISTS (SELECT 1 FROM ebr.edition WHERE edition_name = $1)", 1, name))
		ebr_raise("42710", "ORA-00955", NULL, "edition \"%s\" already exists", name);
	if (PG_ARGISNULL(1))
		parent = ebr_qtext("SELECT e.edition_name FROM ebr.edition e "
						   "WHERE NOT EXISTS (SELECT 1 FROM ebr.edition c WHERE c.parent_name = e.edition_name)", 0);
	else
		parent = ebr_edition(TEXT_ARG_OR_NULL(1));
	if (!ebr_qbool("SELECT usable FROM ebr.edition WHERE edition_name = $1", 1, parent))
		ebr_raise("55000", "ORA-38803", NULL, "edition \"%s\" is unusable (retired) and cannot have a new child", parent);
	if (ebr_qbool("SELECT EXISTS (SELECT 1 FROM ebr.edition WHERE parent_name = $1)", 1, parent))
		ebr_raise("55000", "ORA-38807", "An edition can have only one child.", "edition \"%s\" already has a child", parent);
	ebr_qexec("INSERT INTO ebr.edition (edition_name, parent_name) VALUES ($1, $2)", 2, name, parent);
	foreach(lc, ebr_qlist("SELECT schema_name FROM ebr.enabled_schema ORDER BY position", 0))
		(void) create_layer((char *) lfirst(lc), name);
	apply_use_grants();
	PG_RETURN_VOID();
}

/* ALTER USER schema ENABLE EDITIONS [FOR types] [FORCE] */
PG_FUNCTION_INFO_V1(ebr_enable_editions);
Datum
ebr_enable_editions(PG_FUNCTION_ARGS)
{
	char	   *schema;
	char	   *types;
	bool		force = !PG_ARGISNULL(2) && PG_GETARG_BOOL(2);
	ListCell   *lc;
	char	   *bad;

	if (PG_ARGISNULL(1))
		types = pstrdup("{view,function,procedure,type,trigger}");
	else
	{
		char	   *given = OidOutputFunctionCall(F_ARRAY_OUT, PG_GETARG_DATUM(1));

		types = ebr_qtext("SELECT ARRAY(SELECT lower(x) FROM unnest($1::text[]) x)::text", 1, given);
		if (!ebr_qbool("SELECT $1::text[] <@ '{view,function,procedure,type,trigger}'::text[]", 1, types))
			ebr_raise("22023", NULL, NULL, "editionable types must be among view, function, procedure, type, trigger; got %s", given);
	}
	if (PG_ARGISNULL(0))
		ebr_raise("22004", NULL, NULL, "schema name must not be null");
	schema = ebr_qtext("SELECT lower($1)", 1, NAME_ARG_OR_NULL(0));
	if (!ebr_qbool("SELECT EXISTS (SELECT 1 FROM pg_catalog.pg_namespace WHERE nspname = $1::name)", 1, schema))
		ebr_raise("3F000", "ORA-01918", NULL, "schema \"%s\" does not exist", schema);
	if (ebr_qbool("SELECT $1 IN ('pg_catalog', 'information_schema', 'pg_toast', 'ebr') OR $1 LIKE 'pg\\_temp%' "
				  "OR $1 LIKE 'pg\\_toast%' OR $1 IN (SELECT layer_schema FROM ebr.layer WHERE layer_schema <> schema_name) "
				  "OR $1 LIKE '%$%'", 1, schema))
		ebr_raise("42501", NULL, NULL, "schema \"%s\" cannot be enabled for editions", schema);
	if (ebr_qbool("SELECT EXISTS (SELECT 1 FROM ebr.enabled_schema WHERE schema_name = $1::name)", 1, schema))
		ebr_raise("42710", NULL, NULL, "schema \"%s\" is already enabled for editions", schema);
	ebr_qexec("INSERT INTO ebr.enabled_schema (schema_name, editionable_types) VALUES ($1::name, $2::text[])",
			  2, schema, types);
	foreach(lc, ebr_qlist("SELECT edition_name FROM ebr.edition ORDER BY edition_id", 0))
	{
		char	   *ed = (char *) lfirst(lc);

		if (ebr_qtext("SELECT parent_name FROM ebr.edition WHERE edition_name = $1", 1, ed) == NULL)
			ebr_qexec("INSERT INTO ebr.layer VALUES ($1, $2::name, $2::name)", 2, ed, schema);
		else
			(void) create_layer(schema, ed);
	}
	/* ORA-38819: existing non-editioned objects must not depend on now editioned ones */
	bad = ebr_first_violation(schema);
	if (bad != NULL && !force)
		ebr_raise("42P17", "ORA-38819", "Remove the dependency, exclude that object type with types => ..., or use force => true.",
				  "cannot enable editions for schema \"%s\": %s", schema, bad);
	apply_use_grants();
	(void) DirectFunctionCall1(ebr_after_enable, name_datum(schema));
	refresh_defaults();
	PG_RETURN_VOID();
}

/* ALTER SESSION SET EDITION = name */
PG_FUNCTION_INFO_V1(ebr_set_edition);
Datum
ebr_set_edition(PG_FUNCTION_ARGS)
{
	char	   *ed = ebr_edition(TEXT_ARG_OR_NULL(0));
	char	   *home = PG_ARGISNULL(1) ? NULL : ebr_qtext("SELECT lower($1)", 1, NAME_ARG_OR_NULL(1));

	if (!ebr_qbool("SELECT usable FROM ebr.edition WHERE edition_name = $1", 1, ed))
		ebr_raise("55000", "ORA-38803", NULL, "edition \"%s\" is unusable (retired)", ed);
	if (FullTransactionIdIsValid(GetTopFullTransactionIdIfAny()))
		ebr_raise("25001", "ORA-38814", "Switch editions at the start of a transaction.",
				  "cannot change the edition after the transaction has written data");
	/* R-04: USE on this very edition, except the default edition and the role's own default */
	if (!can_use_edition(ed))
		ebr_raise("42501", "ORA-38802", "GRANT USE: CALL ebr.grant_use(edition, role).",
				  "permission denied to use edition \"%s\"", ed);
	if (home == NULL)
		home = ebr_qtext("SELECT l.schema_name FROM unnest(" EBR_SPLIT("$1") ") WITH ORDINALITY p(n, o) "
						 "JOIN ebr.layer l ON l.layer_schema = p.n::name ORDER BY o LIMIT 1", 1, ebr_array_arg(ebr_path_schemas()));
	else if (!ebr_qbool("SELECT EXISTS (SELECT 1 FROM ebr.enabled_schema WHERE schema_name = $1::name)", 1, home))
		ebr_raise("3F000", NULL, NULL, "schema \"%s\" is not enabled for editions", home);
	SetConfigOption("search_path", ebr_build_path(ed, home, GetConfigOption("search_path", false, false)),
					superuser() ? PGC_SUSET : PGC_USERSET, PGC_S_SESSION);
	ebr_set_session_edition(ed);
	PG_RETURN_VOID();
}

/* ALTER DATABASE DEFAULT EDITION = name; with role: that role's default edition. */
PG_FUNCTION_INFO_V1(ebr_set_default_edition);
Datum
ebr_set_default_edition(PG_FUNCTION_ARGS)
{
	char	   *ed = ebr_edition(TEXT_ARG_OR_NULL(0));
	char	   *role = NAME_ARG_OR_NULL(1);

	if (!ebr_qbool("SELECT usable FROM ebr.edition WHERE edition_name = $1", 1, ed))
		ebr_raise("55000", "ORA-38803", NULL, "edition \"%s\" is unusable (retired)", ed);
	if (role == NULL)
		ebr_qexec("INSERT INTO ebr.setting VALUES ('default_edition', $1) "
				  "ON CONFLICT (name) DO UPDATE SET value = excluded.value", 1, ed);
	else
	{
		if (!ebr_qbool("SELECT EXISTS (SELECT 1 FROM pg_catalog.pg_roles WHERE rolname = $1::name)", 1, role))
			ebr_raise("42704", "ORA-01918", NULL, "role \"%s\" does not exist", role);
		ebr_qexec("INSERT INTO ebr.role_default VALUES ($1::name, $2) "
				  "ON CONFLICT (role_name) DO UPDATE SET edition_name = excluded.edition_name", 2, role, ed);
	}
	apply_use_grants();
	refresh_defaults();
	PG_RETURN_VOID();
}

/* GRANT / REVOKE USE ON EDITION */
PG_FUNCTION_INFO_V1(ebr_grant_use);
Datum
ebr_grant_use(PG_FUNCTION_ARGS)
{
	char	   *ed = ebr_edition(TEXT_ARG_OR_NULL(0));
	char	   *grantee = NAME_ARG_OR_NULL(1);

	if (grantee != NULL && pg_strcasecmp(grantee, "public") == 0)
		grantee = pstrdup("public");
	else if (grantee == NULL || !ebr_qbool("SELECT EXISTS (SELECT 1 FROM pg_catalog.pg_roles WHERE rolname = $1::name)", 1, grantee))
		ebr_raise("42704", "ORA-01917", NULL, "role \"%s\" does not exist", grantee ? grantee : "");
	ebr_qexec("INSERT INTO ebr.use_grant VALUES ($1, $2::name) ON CONFLICT DO NOTHING", 2, ed, grantee);
	apply_use_grants();
	PG_RETURN_VOID();
}

PG_FUNCTION_INFO_V1(ebr_revoke_use);
Datum
ebr_revoke_use(PG_FUNCTION_ARGS)
{
	char	   *ed = ebr_edition(TEXT_ARG_OR_NULL(0));
	char	   *grantee = NAME_ARG_OR_NULL(1);

	if (grantee != NULL && pg_strcasecmp(grantee, "public") == 0)
		grantee = pstrdup("public");
	ebr_qexec("DELETE FROM ebr.use_grant WHERE edition_name = $1 AND grantee = $2::name", 2, ed, grantee);
	apply_use_grants();
	PG_RETURN_VOID();
}

/* R-31: own objects count, non-existent markers do not. */
static bool
edition_has_objects(const char *ed)
{
	return ebr_qbool("SELECT EXISTS ("
					 "  SELECT 1 FROM ebr.layer l JOIN pg_catalog.pg_namespace n ON n.nspname = l.layer_schema"
					 "  JOIN pg_catalog.pg_depend d ON d.refclassid = 'pg_namespace'::regclass AND d.refobjid = n.oid"
					 "  WHERE l.edition_name = $1 AND l.layer_schema <> l.schema_name"
					 "    AND NOT (d.classid IN ('pg_proc'::regclass, 'pg_class'::regclass, 'pg_type'::regclass)"
					 "             AND ebr._is_marker(d.classid, d.objid))"
					 "    AND NOT (d.classid = 'pg_type'::regclass AND EXISTS ("
					 "             SELECT 1 FROM pg_catalog.pg_type t WHERE t.oid = d.objid AND (t.typrelid <> 0 OR t.typelem <> 0))))"
					 " OR EXISTS (SELECT 1 FROM ebr.trigger_version WHERE edition_name = $1 AND NOT nonexistent)", 1, ed);
}

PG_FUNCTION_INFO_V1(ebr_edition_has_objects_sql);
Datum
ebr_edition_has_objects_sql(PG_FUNCTION_ARGS)
{
	PG_RETURN_BOOL(edition_has_objects(TEXT_ARG_OR_NULL(0)));
}

/*
 * DROP EDITION name [CASCADE]: the public procedure is SECURITY DEFINER.  It uses the caller's
 * search_path only for the in-use check, then switches to a fixed safe path for the implementation
 * and restores it.  Calling C directly avoids requiring EXECUTE on the hidden SQL helper.
 */
extern Datum ebr_drop_edition_impl(PG_FUNCTION_ARGS);
PG_FUNCTION_INFO_V1(ebr_drop_edition);
Datum
ebr_drop_edition(PG_FUNCTION_ARGS)
{
	char	   *ed = ebr_edition(TEXT_ARG_OR_NULL(0));
	bool		cascade = !PG_ARGISNULL(1) && PG_GETARG_BOOL(1);
	char	   *saved_path = pstrdup(namespace_search_path ? namespace_search_path : "");

	if (strcmp(ed, ebr_current_edition()) == 0 && !ebr_is_effective_root(ed))
		ebr_raise("55006", "ORA-38805", NULL, "edition \"%s\" is in use by this session", ed);
	/* The caller's path was needed only for the in-use check.  Do not run the
	 * definer-rights implementation with that untrusted path; restore it even
	 * when the implementation fails. */
	PG_TRY();
	{
		SetConfigOption("search_path", "pg_catalog, pg_temp", PGC_SUSET, PGC_S_SESSION);
		(void) DirectFunctionCall2(ebr_drop_edition_impl, CStringGetTextDatum(ed), BoolGetDatum(cascade));
	}
	PG_FINALLY();
	{
		SetConfigOption("search_path", saved_path, PGC_SUSET, PGC_S_SESSION);
	}
	PG_END_TRY();
	PG_RETURN_VOID();
}

PG_FUNCTION_INFO_V1(ebr_drop_edition_impl);
Datum
ebr_drop_edition_impl(PG_FUNCTION_ARGS)
{
	char	   *ed = TEXT_ARG_OR_NULL(0);
	bool		cascade = !PG_ARGISNULL(1) && PG_GETARG_BOOL(1);
	bool		has_child = ebr_qbool("SELECT EXISTS (SELECT 1 FROM ebr.edition WHERE parent_name = $1)", 1, ed);
	bool		is_default = strcmp(ed, ebr_default_edition()) == 0 ||
		ebr_qbool("SELECT EXISTS (SELECT 1 FROM ebr.role_default WHERE edition_name = $1)", 1, ed);
	ListCell   *lc;

	if (ebr_is_effective_root(ed))
	{
		if (!has_child)
			ebr_raise("55000", "ORA-38810", NULL, "root edition \"%s\" can only be retired once it has a child", ed);
		if (!ebr_qbool("SELECT usable FROM ebr.edition WHERE edition_name = $1", 1, ed))
			ebr_raise("55000", NULL, NULL, "edition \"%s\" is already retired", ed);
		if (is_default)
			ebr_raise("55006", "ORA-38805", "Make another edition the default first: CALL ebr.set_default_edition(...).",
					  "edition \"%s\" is the default edition", ed);
		/* retire: objects stay in the layers and remain visible to descendants */
		ebr_qexec("UPDATE ebr.edition SET usable = false, retired_at = now() WHERE edition_name = $1", 1, ed);
		if (strcmp(ed, "ora$base") == 0)
			ebr_qexec("INSERT INTO ebr.setting VALUES ('root_retired_at', now()::text) ON CONFLICT (name) DO NOTHING", 0);
		ebr_qexec("DELETE FROM ebr.use_grant WHERE edition_name = $1", 1, ed);
		PG_RETURN_VOID();
	}
	if (is_default)
		ebr_raise("55006", "ORA-38805", "Make another edition the default first: CALL ebr.set_default_edition(...).",
				  "edition \"%s\" is the default edition", ed);
	if (has_child)
		ebr_raise("2BP01", "ORA-38810", "Drop the child edition first.", "edition \"%s\" has a child edition", ed);
	if (!cascade && edition_has_objects(ed))
		ebr_raise("2BP01", "ORA-38811", "Use cascade => true to drop the edition and its objects.", "edition \"%s\" has objects", ed);
	(void) DirectFunctionCall1(ebr_before_drop_edition, CStringGetTextDatum(ed));
	ebr_set_internal(true);
	foreach(lc, ebr_qlist("SELECT layer_schema FROM ebr.layer WHERE edition_name = $1 AND layer_schema <> schema_name", 1, ed))
		ebr_exec(psprintf("DROP SCHEMA %s CASCADE", quote_identifier((char *) lfirst(lc))), 0);
	ebr_set_internal(false);
	ebr_qexec("DELETE FROM ebr.edition WHERE edition_name = $1", 1, ed);
	apply_use_grants();
	PG_RETURN_VOID();
}

/* Clean up retired leaf editions conservatively.  Editions with descendants,
 * effective roots, defaults and the current session's edition are kept: dropping
 * one of those could change the objects visible to another edition. */
PG_FUNCTION_INFO_V1(ebr_clean_unusable_editions);
Datum
ebr_clean_unusable_editions(PG_FUNCTION_ARGS)
{
	char	   *saved_path = pstrdup(namespace_search_path ? namespace_search_path : "");
	char	   *current = ebr_current_edition();
	char	   *prev_int = ebr_save_internal();
	ListCell   *lc;

	if (current == NULL)
		current = pstrdup("");
	PG_TRY();
	{
		SetConfigOption("search_path", "pg_catalog, pg_temp", PGC_SUSET, PGC_S_SESSION);
		foreach(lc, ebr_qlist("SELECT edition_name FROM ebr.edition WHERE NOT usable ORDER BY edition_name", 0))
		{
			char	   *ed = (char *) lfirst(lc);
			bool		has_child = ebr_qbool("SELECT EXISTS (SELECT 1 FROM ebr.edition WHERE parent_name = $1)", 1, ed);
			bool		is_default = strcmp(ed, ebr_default_edition()) == 0 ||
				ebr_qbool("SELECT EXISTS (SELECT 1 FROM ebr.role_default WHERE edition_name = $1)", 1, ed);

			if (ebr_is_effective_root(ed) || has_child || is_default || strcmp(ed, current) == 0)
			{
				ereport(NOTICE, (errmsg_internal("pg_ebr: keeping unusable edition %s because it is a root, has descendants, is default, or is in use", ed)));
				continue;
			}
			(void) DirectFunctionCall2(ebr_drop_edition_impl, CStringGetTextDatum(ed), BoolGetDatum(true));
		}
	}
	PG_FINALLY();
	{
		ebr_restore_internal(prev_int);
		SetConfigOption("search_path", saved_path, PGC_SUSET, PGC_S_SESSION);
	}
	PG_END_TRY();
	PG_RETURN_VOID();
}

/* CREATE / DROP ANY EDITION and ALTER DATABASE: EXECUTE on every administrative procedure. */
PG_FUNCTION_INFO_V1(ebr_grant_admin);
Datum
ebr_grant_admin(PG_FUNCTION_ARGS)
{
	if (PG_ARGISNULL(0))
		ebr_raise("22004", NULL, NULL, "role name must not be null");
	ebr_exec(psprintf("GRANT EXECUTE ON PROCEDURE ebr.create_edition(text, text), ebr.drop_edition(text, boolean), "
					   "ebr._drop_edition(text, boolean), ebr.clean_unusable_editions(), ebr.enable_editions(name, text[], boolean), "
					   "ebr.set_default_edition(text, name), ebr.grant_use(text, name), ebr.revoke_use(text, name) TO %s",
					   quote_identifier(NAME_ARG_OR_NULL(0))), 0);
	PG_RETURN_VOID();
}

/* SYS_CONTEXT('USERENV', ...): edition names in upper case, as Oracle does. */
PG_FUNCTION_INFO_V1(ebr_sys_context);
Datum
ebr_sys_context(PG_FUNCTION_ARGS)
{
	char	   *ns = TEXT_ARG_OR_NULL(0);
	char	   *param = TEXT_ARG_OR_NULL(1);
	char	   *v = NULL;

	if (ns != NULL && pg_strcasecmp(ns, "USERENV") != 0)
		PG_RETURN_NULL();
	if (param != NULL && pg_strcasecmp(param, "CURRENT_EDITION_NAME") == 0)
		v = ebr_qtext("SELECT upper($1)", 1, ebr_current_edition());
	else if (param != NULL && pg_strcasecmp(param, "SESSION_EDITION_NAME") == 0)
		v = ebr_qtext("SELECT upper($1)", 1, ebr_session_edition());
	else if (param != NULL && pg_strcasecmp(param, "CURRENT_EDITION_ID") == 0)
		v = ebr_qtext("SELECT edition_id::text FROM ebr.edition WHERE edition_name = $1", 1, ebr_current_edition());
	else if (param != NULL && pg_strcasecmp(param, "SESSION_EDITION_ID") == 0)
		v = ebr_qtext("SELECT edition_id::text FROM ebr.edition WHERE edition_name = $1", 1, ebr_session_edition());
	else if (param != NULL && pg_strcasecmp(param, "CURRENT_SCHEMA") == 0)
	{
		List	   *schemas = ebr_path_schemas();

		v = ebr_qtext("SELECT coalesce((SELECT schema_name::text FROM ebr.layer WHERE layer_schema = $1::name), $1)", 1,
					  schemas != NIL ? (char *) linitial(schemas) : NULL);
	}
	else
		ebr_raise("22023", "ORA-02003", NULL, "unsupported USERENV parameter \"%s\"", param ? param : "");
	if (v == NULL)
		PG_RETURN_NULL();
	PG_RETURN_TEXT_P(cstring_to_text(v));
}
