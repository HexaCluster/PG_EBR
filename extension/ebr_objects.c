/*
 * ebr_objects.c: editioned objects. Classification, identity and visible versions, non-existent
 * and invalid markers, rendering definitions, actualize and per-edition drop, the ORA-38818
 * dependency rules, privileges carried to new versions, and re-binding early-bound dependents
 * (D-009). SQL-callable C functions declared in src/50_objects.sql and src/60_dependents.sql.
 */
#include "postgres.h"

#include "access/htup_details.h"
#include "catalog/objectaddress.h"
#include "catalog/pg_collation.h"
#include "catalog/pg_class.h"
#include "catalog/pg_proc.h"
#include "catalog/pg_range.h"
#include "catalog/pg_trigger.h"
#include "catalog/pg_type.h"
#include "catalog/namespace.h"
#include "fmgr.h"
#include "funcapi.h"
#include "lib/stringinfo.h"
#include "miscadmin.h"
#include "utils/array.h"
#include "utils/builtins.h"
#include "utils/fmgrprotos.h"
#include "utils/catcache.h"
#include "utils/fmgroids.h"
#include "utils/formatting.h"
#include "utils/guc.h"
#include "utils/acl.h"
#include "utils/lsyscache.h"
#include "utils/regproc.h"
#include "utils/ruleutils.h"
#include "utils/syscache.h"
#include "utils/tuplestore.h"

#include "ebr_common.h"

#define S(x) ((x) ? (x) : "")
#define TEXT_ARG_OR_NULL(n) (PG_ARGISNULL(n) ? NULL : text_to_cstring(PG_GETARG_TEXT_PP(n)))
#define NAME_ARG_OR_NULL(n) (PG_ARGISNULL(n) ? NULL : pstrdup(NameStr(*PG_GETARG_NAME(n))))
#define OID_ARG(n) (PG_ARGISNULL(n) ? InvalidOid : PG_GETARG_OID(n))

static char *
oidstr(Oid o)
{
	return OidIsValid(o) ? psprintf("%u", o) : NULL;
}

static Oid
stroid(const char *s)
{
	return s ? (Oid) strtoul(s, NULL, 10) : InvalidOid;
}

/* format('%L', x) */
static char *
lit(const char *s)
{
	return s ? quote_literal_cstr(s) : pstrdup("NULL");
}

static char *
qi(const char *s)
{
	return pstrdup(quote_identifier(S(s)));
}

static char *
upper_ascii(const char *s)
{
	char	   *r = pstrdup(S(s));

	for (char *p = r; *p; p++)
		*p = pg_toupper((unsigned char) *p);
	return r;
}

/* pg_describe_object(classid, objid, 0); NULL when the object is gone */
static char *
describe(Oid classid, Oid objid)
{
	ObjectAddress addr;

	ObjectAddressSet(addr, classid, objid);
	return getObjectDescription(&addr, true);
}

/* A row type result built from text values (NULL pointers are NULLs). */
static Datum
row_result(FunctionCallInfo fcinfo, char **values)
{
	TupleDesc	tupdesc;

	if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
		elog(ERROR, "pg_ebr: return type must be a row type");
	return HeapTupleGetDatum(BuildTupleFromCStrings(TupleDescGetAttInMetadata(BlessTupleDesc(tupdesc)), values));
}

static List *
text_array_list(ArrayType *arr)
{
	Datum	   *elems;
	bool	   *nulls;
	int			n;
	List	   *l = NIL;

	deconstruct_array_builtin(arr, TEXTOID, &elems, &nulls, &n);
	for (int i = 0; i < n; i++)
		l = lappend(l, nulls[i] ? NULL : text_to_cstring(DatumGetTextPP(elems[i])));
	return l;
}

/* -------------------------------------------------------------------------------------------
 * Classification
 * -----------------------------------------------------------------------------------------*/

/* view, table, sequence, materialized view, foreign table, index, function, procedure,
 * aggregate, type, trigger or other; NULL when a relation or routine does not exist */
const char *
ebr_obj_kind(Oid classid, Oid objid)
{
	if (classid == RelationRelationId)
	{
		switch (get_rel_relkind(objid))
		{
			case '\0':
				return NULL;
			case RELKIND_VIEW:
				return "view";
			case RELKIND_RELATION:
			case RELKIND_PARTITIONED_TABLE:
				return "table";
			case RELKIND_SEQUENCE:
				return "sequence";
			case RELKIND_MATVIEW:
				return "materialized view";
			case RELKIND_FOREIGN_TABLE:
				return "foreign table";
			case RELKIND_INDEX:
			case RELKIND_PARTITIONED_INDEX:
				return "index";
			case RELKIND_COMPOSITE_TYPE:
				return "type";
			default:
				return "other";
		}
	}
	if (classid == ProcedureRelationId)
	{
		HeapTuple	tup = SearchSysCache1(PROCOID, ObjectIdGetDatum(objid));
		char		prokind;

		if (!HeapTupleIsValid(tup))
			return NULL;
		prokind = ((Form_pg_proc) GETSTRUCT(tup))->prokind;
		ReleaseSysCache(tup);
		return prokind == PROKIND_PROCEDURE ? "procedure" : prokind == PROKIND_AGGREGATE ? "aggregate" : "function";
	}
	if (classid == TypeRelationId)
		return "type";
	if (classid == TriggerRelationId)
		return "trigger";
	return "other";
}

/* The editionable-type name a kind belongs to (aggregates are functions). */
static const char *
kind_type(const char *kind)
{
	return (kind && strcmp(kind, "aggregate") == 0) ? "function" : kind;
}

char *
ebr_obj_namespace(Oid classid, Oid objid)
{
	Oid			nsp = InvalidOid;

	if (classid == RelationRelationId)
		nsp = get_rel_namespace(objid);
	else if (classid == ProcedureRelationId)
		nsp = get_func_namespace(objid);
	else if (classid == TypeRelationId)
	{
		HeapTuple	tup = SearchSysCache1(TYPEOID, ObjectIdGetDatum(objid));

		if (!HeapTupleIsValid(tup))
			return NULL;
		nsp = ((Form_pg_type) GETSTRUCT(tup))->typnamespace;
		ReleaseSysCache(tup);
	}
	else
		return ebr_qtext("SELECT n.nspname::text FROM pg_catalog.pg_namespace n WHERE n.oid = CASE $1::oid"
						 " WHEN 'pg_statistic_ext'::regclass THEN (SELECT stxnamespace FROM pg_catalog.pg_statistic_ext WHERE oid = $2::oid)"
						 " WHEN 'pg_ts_config'::regclass THEN (SELECT cfgnamespace FROM pg_catalog.pg_ts_config WHERE oid = $2::oid)"
						 " WHEN 'pg_ts_dict'::regclass THEN (SELECT dictnamespace FROM pg_catalog.pg_ts_dict WHERE oid = $2::oid)"
						 " WHEN 'pg_ts_parser'::regclass THEN (SELECT prsnamespace FROM pg_catalog.pg_ts_parser WHERE oid = $2::oid)"
						 " WHEN 'pg_ts_template'::regclass THEN (SELECT tmplnamespace FROM pg_catalog.pg_ts_template WHERE oid = $2::oid)"
						 " WHEN 'pg_operator'::regclass THEN (SELECT oprnamespace FROM pg_catalog.pg_operator WHERE oid = $2::oid)"
						 " WHEN 'pg_opclass'::regclass THEN (SELECT opcnamespace FROM pg_catalog.pg_opclass WHERE oid = $2::oid)"
						 " WHEN 'pg_opfamily'::regclass THEN (SELECT opfnamespace FROM pg_catalog.pg_opfamily WHERE oid = $2::oid)"
						 " WHEN 'pg_collation'::regclass THEN (SELECT collnamespace FROM pg_catalog.pg_collation WHERE oid = $2::oid)"
						 " WHEN 'pg_conversion'::regclass THEN (SELECT connamespace FROM pg_catalog.pg_conversion WHERE oid = $2::oid)"
						 " END", 2, oidstr(classid), oidstr(objid));
	if (!OidIsValid(nsp))
		return NULL;
	return get_namespace_name(nsp);
}

static bool
editionable_has(const char *schema, const char *type)
{
	return ebr_qbool("SELECT $2 = ANY (editionable_types) FROM ebr.enabled_schema WHERE schema_name = $1::name",
					 2, schema, type);
}

typedef struct Identity
{
	const char *cls;
	char	   *name;
	char	   *args;
} Identity;

/* NONEDITIONABLE (R-09, D-033): registered by name in the base schema. */
bool
ebr_is_noneditionable(const char *schema, const char *cls, const char *name, const char *args)
{
	if (schema == NULL || cls == NULL || name == NULL)
		return false;
	return ebr_qbool("SELECT EXISTS (SELECT 1 FROM ebr.noneditionable WHERE schema_name = $1::name AND object_class = $2"
					 " AND object_name = $3::name AND argtypes = $4 AND table_name = '')", 4, schema, cls, name, args ? args : "");
}

static Identity identity(Oid classid, Oid objid);

/* Array types count as their element type; the row type of a relation counts as the relation. */
bool
ebr_is_editioned(Oid classid, Oid objid)
{
	const char *kind;
	char	   *schema;
	char	   *edition;

	if (classid == TypeRelationId)
	{
		HeapTuple	tup = SearchSysCache1(TYPEOID, ObjectIdGetDatum(objid));

		if (HeapTupleIsValid(tup))
		{
			Form_pg_type t = (Form_pg_type) GETSTRUCT(tup);
			Oid			elem = t->typelem;
			Oid			relid = t->typrelid;
			Oid			subscript = t->typsubscript;

			ReleaseSysCache(tup);
			if (elem != InvalidOid && subscript == F_ARRAY_SUBSCRIPT_HANDLER)
				return ebr_is_editioned(classid, elem);
			if (relid != InvalidOid)
			{
				char		rk = get_rel_relkind(relid);

				if (rk != '\0' && rk != RELKIND_COMPOSITE_TYPE)
					return ebr_is_editioned(RelationRelationId, relid);
			}
		}
	}
	kind = ebr_obj_kind(classid, objid);
	if (kind == NULL || !(strcmp(kind, "view") == 0 || strcmp(kind, "function") == 0 || strcmp(kind, "procedure") == 0 ||
						  strcmp(kind, "aggregate") == 0 || strcmp(kind, "type") == 0))
		return false;
	{
		char	   *nsp = ebr_obj_namespace(classid, objid);

		if (!ebr_layer_info(nsp, &schema, &edition))
			return false;
		if (!editionable_has(schema, kind_type(kind)))
			return false;
		/* a NONEDITIONABLE object lives in the base schema */
		if (strcmp(nsp, schema) == 0)
		{
			Identity	id = identity(classid, objid);

			if (ebr_is_noneditionable(schema, id.cls, id.name, id.args))
				return false;
		}
		return true;
	}
}

/* -------------------------------------------------------------------------------------------
 * Identity within a layer, and the version visible in an edition
 * -----------------------------------------------------------------------------------------*/

/* format_type of each argument, comma separated ('' for none or a missing routine) */
static char *
argtypes(Oid proc)
{
	StringInfoData buf;
	HeapTuple	tup = SearchSysCache1(PROCOID, ObjectIdGetDatum(proc));

	initStringInfo(&buf);
	if (!HeapTupleIsValid(tup))
		return buf.data;
	{
		oidvector  *args = &((Form_pg_proc) GETSTRUCT(tup))->proargtypes;

		for (int i = 0; i < args->dim1; i++)
		{
			if (i > 0)
				appendStringInfoString(&buf, ", ");
			appendStringInfoString(&buf, format_type_extended(args->values[i], -1, FORMAT_TYPE_ALLOW_INVALID | FORMAT_TYPE_FORCE_QUALIFY));
		}
	}
	ReleaseSysCache(tup);
	return buf.data;
}

static Oid
class_oid(const char *cls)
{
	if (cls == NULL)
		return InvalidOid;
	if (strcmp(cls, "proc") == 0)
		return ProcedureRelationId;
	if (strcmp(cls, "rel") == 0)
		return RelationRelationId;
	if (strcmp(cls, "type") == 0)
		return TypeRelationId;
	return InvalidOid;
}

static const char *
class_name(Oid classid)
{
	return classid == ProcedureRelationId ? "proc" : classid == RelationRelationId ? "rel" :
		classid == TypeRelationId ? "type" : NULL;
}

/* The object with the given class, name and argument types in one layer schema. */
static Oid
find_in_layer(const char *layer, const char *cls, const char *name, const char *args)
{
	Oid			nsp;

	if (layer == NULL || cls == NULL || name == NULL)
		return InvalidOid;
	nsp = get_namespace_oid(layer, true);
	if (!OidIsValid(nsp))
		return InvalidOid;
	if (strcmp(cls, "proc") == 0)
	{
		CatCList   *list;
		Oid			found = InvalidOid;

		if (args == NULL)
			return InvalidOid;
		list = SearchSysCacheList1(PROCNAMEARGSNSP, CStringGetDatum(name));
		for (int i = 0; i < list->n_members; i++)
		{
			Form_pg_proc p = (Form_pg_proc) GETSTRUCT(&list->members[i]->tuple);

			if (p->pronamespace == nsp && strcmp(argtypes(p->oid), args) == 0)
			{
				found = p->oid;
				break;
			}
		}
		ReleaseSysCacheList(list);
		return found;
	}
	if (strcmp(cls, "rel") == 0)
	{
		Oid			rel = get_relname_relid(name, nsp);

		return (OidIsValid(rel) && get_rel_relkind(rel) == RELKIND_VIEW) ? rel : InvalidOid;
	}
	if (strcmp(cls, "type") == 0)
		return GetSysCacheOid2(TYPENAMENSP, Anum_pg_type_oid, CStringGetDatum(name), ObjectIdGetDatum(nsp));
	return InvalidOid;
}

static bool
is_marker(Oid classid, Oid objid, bool check_dropped)
{
	const char *cls = class_name(classid);
	const char *catalog = classid == ProcedureRelationId ? "pg_proc" :
		classid == RelationRelationId ? "pg_class" : "pg_type";
	bool		matched;
	bool		object_exists;
	const char *drop_markers;

	if (cls == NULL || !OidIsValid(objid))
		return false;
	/* objid identifies the marker object, not the covered ancestor.  Check
	 * its identity and pg_ebr comment so a forged registry row cannot turn an
	 * arbitrary user object into a marker. */
	matched = ebr_qbool("SELECT EXISTS (SELECT 1 FROM ebr.nonexistent m"
					 " JOIN ebr.layer l ON l.layer_schema = m.layer_schema"
					 "   AND l.schema_name = m.schema_name AND l.edition_name = m.edition_name"
					 " WHERE m.objid = $1::oid AND m.object_class = $2"
					 "   AND obj_description($1::oid, $3::name) IN"
					 "       ('pg_ebr: non-existent in edition ' || m.edition_name,"
					 "        'pg_ebr: invalid in edition ' || m.edition_name)"
					 "   AND ((m.object_class = 'proc' AND EXISTS ("
					 "         SELECT 1 FROM pg_catalog.pg_proc p JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace"
					 "         WHERE p.oid = $1::oid AND n.nspname = m.layer_schema"
					 "           AND p.proname = m.object_name AND ebr._argtypes(p.oid) = m.argtypes))"
					 "    OR (m.object_class = 'rel' AND EXISTS ("
					 "         SELECT 1 FROM pg_catalog.pg_class c JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace"
					 "         WHERE c.oid = $1::oid AND c.relkind = 'v' AND n.nspname = m.layer_schema"
					 "           AND c.relname = m.object_name AND m.argtypes = ''))"
					 "    OR (m.object_class = 'type' AND EXISTS ("
					 "         SELECT 1 FROM pg_catalog.pg_type t JOIN pg_catalog.pg_namespace n ON n.oid = t.typnamespace"
					 "         WHERE t.oid = $1::oid AND n.nspname = m.layer_schema"
					 "           AND t.typname = m.object_name AND m.argtypes = '')))"
					 ")",
					 3, oidstr(objid), cls, catalog);
	if (matched)
		return true;
	object_exists = classid == ProcedureRelationId ?
		SearchSysCacheExists1(PROCOID, ObjectIdGetDatum(objid)) :
		classid == RelationRelationId ?
		SearchSysCacheExists1(RELOID, ObjectIdGetDatum(objid)) :
		SearchSysCacheExists1(TYPEOID, ObjectIdGetDatum(objid));
	drop_markers = check_dropped ? ebr_private_get("ebr._drop_markers") : NULL;
	if (object_exists || !check_dropped || drop_markers == NULL || drop_markers[0] == '\0')
		return false;
	/* During sql_drop the marker has already disappeared from the catalogs.
	 * Validate the dropped-object address as well as the registry row: an OID
	 * alone can be stale or forged, and this function is also called outside
	 * an event trigger where pg_event_trigger_dropped_objects() is illegal.
	 * Registry writes remain protected by RLS and the backend-private trusted
	 * write flag; the pre-drop marker snapshot and dropped address prevent an
	 * old or forged row from matching an unrelated object with a reused OID. */
	return ebr_qbool("SELECT EXISTS ("
					 " SELECT 1 FROM ebr.nonexistent m"
					 " JOIN ebr.layer l ON l.layer_schema = m.layer_schema"
					 "   AND l.schema_name = m.schema_name AND l.edition_name = m.edition_name"
					 " JOIN pg_catalog.pg_event_trigger_dropped_objects() d"
					 "   ON d.objid = m.objid"
					 "  AND d.classid = CASE $2 WHEN 'proc' THEN 'pg_catalog.pg_proc'::regclass"
					 "                           WHEN 'rel' THEN 'pg_catalog.pg_class'::regclass"
					 "                           ELSE 'pg_catalog.pg_type'::regclass END"
					 "  AND d.schema_name = m.layer_schema AND d.original"
					 " WHERE m.objid = $1::oid AND m.object_class = $2"
					 "   AND m.objid::text = ANY (string_to_array(rtrim($3, ','), ','))"
					 "   AND d.address_names[array_length(d.address_names, 1)] = m.object_name"
					 "   AND ((m.object_class = 'proc' AND d.object_type = m.object_kind"
					 "         AND COALESCE((SELECT string_agg(ebr._format_type(x::regtype::oid), ', ' ORDER BY ord)"
					 "                       FROM unnest(d.address_args) WITH ORDINALITY u(x, ord)), '') = m.argtypes)"
					 "      OR (m.object_class = 'rel' AND d.object_type = 'view'"
					 "          AND COALESCE(array_length(d.address_args, 1), 0) = 0)"
					 "      OR (m.object_class = 'type' AND d.object_type IN ('type', 'domain')"
					 "          AND COALESCE(array_length(d.address_args, 1), 0) = 0)))",
					 3, oidstr(objid), cls, drop_markers);
}

/* Nearest version in the given editions (nearest first); false when none or a marker. */
static bool
visible_version(const char *schema, const char *cls, const char *name, const char *args, List *editions,
				Oid *objid, char **edition)
{
	ListCell   *lc;

	*objid = InvalidOid;
	*edition = NULL;
	foreach(lc, editions)
	{
		char	   *ed = (char *) lfirst(lc);
		Oid			o = find_in_layer(ebr_layer_of(schema, ed), cls, name, args);

		if (OidIsValid(o))
		{
			if (is_marker(class_oid(cls), o, false))
				return false;
			*objid = o;
			*edition = ed;
			return true;
		}
	}
	return false;
}

static Identity
identity(Oid classid, Oid objid)
{
	Identity	id;

	id.cls = classid == ProcedureRelationId ? "proc" : classid == RelationRelationId ? "rel" : "type";
	if (classid == ProcedureRelationId)
		id.name = get_func_name(objid);
	else if (classid == RelationRelationId)
		id.name = get_rel_name(objid);
	else
	{
		HeapTuple	tup = SearchSysCache1(TYPEOID, ObjectIdGetDatum(objid));

		id.name = NULL;
		if (HeapTupleIsValid(tup))
		{
			id.name = pstrdup(NameStr(((Form_pg_type) GETSTRUCT(tup))->typname));
			ReleaseSysCache(tup);
		}
	}
	id.args = classid == ProcedureRelationId ? argtypes(objid) : pstrdup("");
	return id;
}

/* The version a new object in a layer covers: the nearest visible version in the ancestors. */
static bool
covered_version(Oid classid, Oid objid, Oid *covered, char **edition)
{
	char	   *schema;
	char	   *layer_ed;
	Identity	id;
	List	   *chain;

	*covered = InvalidOid;
	*edition = NULL;
	if (!ebr_layer_info(ebr_obj_namespace(classid, objid), &schema, &layer_ed))
		return false;
	id = identity(classid, objid);
	chain = ebr_chain(layer_ed);
	return visible_version(schema, id.cls, id.name, id.args, list_length(chain) > 1 ? list_copy_tail(chain, 1) : NIL,
						   covered, edition);
}

/* -------------------------------------------------------------------------------------------
 * Non-existent and invalid markers
 * -----------------------------------------------------------------------------------------*/

/*
 * The marker object of a registry row. Marker bodies are generated PL/pgSQL on purpose: a marker
 * is a user object, and a dump must carry its message without the registry.
 */
static void
create_marker(const char *marker_id)
{
	char	  **m = ebr_qrow("SELECT object_class, status, object_kind, object_name, argtypes, edition_name, message,"
							 " layer_schema, result FROM ebr.nonexistent WHERE marker_id = $1::integer", 1, marker_id);
	const char *cls, *status, *kind, *name, *args, *ed, *message, *layer, *result;
	bool		invalid;
	char	   *saved = ebr_save_internal();
	char	   *target;
	Oid			oid;

	if (m == NULL)
		elog(ERROR, "pg_ebr: marker %s not found", marker_id);
	ebr_registry_write_on();
	cls = m[0];
	status = m[1];
	kind = m[2];
	name = m[3];
	args = m[4];
	ed = m[5];
	message = m[6];
	layer = m[7];
	result = m[8];
	invalid = status != NULL && strcmp(status, "invalid") == 0;
	ebr_set_internal(true);
	if (cls != NULL && strcmp(cls, "proc") == 0)
	{
		char	   *body;

		if (invalid)
			body = psprintf("BEGIN RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = %s, DETAIL = %s; END",
							lit(psprintf("%s %s(%s) is invalid in edition %s", S(kind), S(name), S(args), S(ed))),
							lit(psprintf("It could not be re-bound after a dependency changed: %s. Redefine it in this edition. Oracle equivalent: PLS-00905", S(message))));
		else
			body = psprintf("BEGIN RAISE EXCEPTION USING ERRCODE = '42883', MESSAGE = %s, DETAIL = %s; END",
							lit(psprintf("%s %s(%s) does not exist", S(kind), S(name), S(args))),
							lit(psprintf("It was dropped in edition %s. Oracle equivalent: ORA-00904", S(ed))));
		if (kind != NULL && strcmp(kind, "procedure") == 0)
			ebr_exec(psprintf("CREATE PROCEDURE %s.%s(%s) LANGUAGE plpgsql AS %s", qi(layer), qi(name), S(args), lit(body)), 0);
		else
			ebr_exec(psprintf("CREATE FUNCTION %s.%s(%s) RETURNS %s LANGUAGE plpgsql AS %s",
							   qi(layer), qi(name), S(args), S(result), lit(body)), 0);
		oid = find_in_layer(layer, "proc", name, args);
		target = psprintf("%s %s.%s(%s)", upper_ascii(kind), qi(layer), qi(name), S(args));
	}
	else if (cls != NULL && strcmp(cls, "rel") == 0)
	{
		if (invalid)
			ebr_exec(psprintf("CREATE VIEW %s.%s AS SELECT %s FROM ebr._invalid_relation(%s, %s, %s) AS n(invalid)",
							   qi(layer), qi(name), result ? result : "n.invalid", lit(name), lit(ed), lit(message)), 0);
		else
			ebr_exec(psprintf("CREATE VIEW %s.%s AS SELECT %s FROM ebr._nonexistent_relation(%s, %s) AS n(nonexistent)",
							   qi(layer), qi(name), result ? result : "n.nonexistent", lit(name), lit(ed)), 0);
		oid = find_in_layer(layer, "rel", name, "");
		target = psprintf("VIEW %s.%s", qi(layer), qi(name));
	}
	else
	{
		ebr_exec(psprintf("CREATE TYPE %s.%s", qi(layer), qi(name)), 0);
		oid = find_in_layer(layer, "type", name, "");
		target = psprintf("TYPE %s.%s", qi(layer), qi(name));
	}
	ebr_exec(psprintf("COMMENT ON %s IS %s", target,
					   lit(psprintf("pg_ebr: %s in edition %s", invalid ? "invalid" : "non-existent", S(ed)))), 0);
	ebr_qexec("UPDATE ebr.nonexistent SET objid = $1::oid WHERE marker_id = $2::integer", 2, oidstr(oid), marker_id);
	ebr_restore_internal(saved);
	ebr_registry_write_off();
}

/*
 * Register and create a marker covering (classid, objid) in an edition's layer of its schema.
 * objid is the covered (ancestor) version, used for the kind and the result type.
 */
static void
add_marker(const char *schema, const char *edition, Oid classid, Oid objid, const char *status, const char *message)
{
	Identity	id = identity(classid, objid);
	const char *kind = strcmp(id.cls, "proc") == 0 ? ebr_obj_kind(classid, objid) :
		strcmp(id.cls, "rel") == 0 ? "view" : "type";
	char	   *marker_id;

	ebr_registry_write_on();
	marker_id = ebr_qtext("INSERT INTO ebr.nonexistent (edition_name, schema_name, layer_schema, object_class, object_kind,"
						  " object_name, argtypes, result, status, message)"
						  " VALUES ($1, $2, $3, $4, $5, $6, $7,"
						  "  CASE WHEN $4 = 'proc' AND $5 <> 'procedure' THEN pg_get_function_result($8::oid)"
						  "       WHEN $4 = 'rel'"
						  "       THEN (SELECT string_agg(format('NULL::%s AS %I', format_type(a.atttypid, a.atttypmod), a.attname), ', ' ORDER BY a.attnum)"
						  "             FROM pg_catalog.pg_attribute a WHERE a.attrelid = $8::oid AND a.attnum > 0 AND NOT a.attisdropped) END,"
						  "  $9, $10)"
						  " RETURNING marker_id",
						  10, edition, schema, ebr_layer_of(schema, edition), id.cls, kind, id.name, id.args,
						  oidstr(objid), status, message);
	create_marker(marker_id);
	(void) DirectFunctionCall2(ebr_invalidate_plans, ObjectIdGetDatum(classid), ObjectIdGetDatum(objid));
	ebr_registry_write_off();
}

/* -------------------------------------------------------------------------------------------
 * Rendering definitions (actualization, re-binding dependents)
 * -----------------------------------------------------------------------------------------*/

/* Range options take a function name, not a regprocedure with an argument list. */
static char *
range_option_function(Oid funcid)
{
	List	   *names;
	List	   *args;

	format_procedure_parts(funcid, &names, &args, false);
	return quote_qualified_identifier((char *) linitial(names), (char *) lsecond(names));
}

/* CREATE [OR REPLACE] statement re-creating (classid, objid) in schema target, rendered as
 * seen from edition render_edition. */
static char *
definition_sql(Oid classid, Oid objid, const char *target, const char *render_edition, bool replace)
{
	const char *kind = ebr_obj_kind(classid, objid);
	char	   *home;
	char	   *home_ed;
	char	   *prev;
	char	   *sql = NULL;
	const char *orr = replace ? "OR REPLACE " : "";

	(void) ebr_layer_info(ebr_obj_namespace(classid, objid), &home, &home_ed);
	prev = ebr_push_path(render_edition, home);
	if (kind != NULL && strcmp(kind, "view") == 0)
	{
		char	  **r = ebr_qrow("SELECT c.relname, CASE WHEN c.reloptions IS NULL THEN '' ELSE ' WITH (' || array_to_string(c.reloptions, ', ') || ')' END,"
								 " NULL FROM pg_catalog.pg_class c WHERE c.oid = $1::oid", 1, oidstr(objid));
		char	   *def = ebr_render_view(objid);
		int			len = def ? strlen(def) : 0;

		while (len > 0 && strchr("; \n", def[len - 1]) != NULL)
			def[--len] = '\0';

		sql = psprintf("CREATE %sVIEW %s.%s%s AS %s", orr, qi(target), qi(r[0]), S(r[1]), S(def));
	}
	else if (kind != NULL && (strcmp(kind, "function") == 0 || strcmp(kind, "procedure") == 0))
	{
		char	  **r = ebr_qrow("SELECT p.proname, n.nspname FROM pg_catalog.pg_proc p"
								 " JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace WHERE p.oid = $1::oid", 1, oidstr(objid));
		char	   *def = ebr_render_function(objid);
		char	   *head = psprintf("CREATE OR REPLACE %s %s.%s(", upper_ascii(kind), qi(r[1]), qi(r[0]));

		if (def == NULL || strncmp(def, head, strlen(head)) != 0)
			ebr_raise("XX000", NULL, NULL, "unexpected function definition header for %s",
					  format_procedure(objid));
		sql = psprintf("CREATE %s%s %s.%s(%s", orr, upper_ascii(kind), qi(target), qi(r[0]), def + strlen(head));
	}
	else if (kind != NULL && strcmp(kind, "type") == 0)
	{
		HeapTuple	tup = SearchSysCache1(TYPEOID, ObjectIdGetDatum(objid));
		char		typtype = '\0';
		char	   *typname = NULL;
		Oid			typrelid = InvalidOid;

		if (HeapTupleIsValid(tup))
		{
			Form_pg_type t = (Form_pg_type) GETSTRUCT(tup);

			typtype = t->typtype;
			typname = pstrdup(NameStr(t->typname));
			typrelid = t->typrelid;
			ReleaseSysCache(tup);
		}
		if (typtype == TYPTYPE_COMPOSITE)
		{
			/* type names are printed under the caller's path, so they follow the edition */
			StringInfoData buf;
			ListCell   *lc;
			const char *sep = "";

			initStringInfo(&buf);
			appendStringInfo(&buf, "CREATE TYPE %s.%s AS (", qi(target), qi(typname));
			foreach(lc, ebr_qrows("SELECT a.attname, a.atttypid::text, a.atttypmod::text,"
								  " CASE WHEN a.attcollation <> 0 AND a.attcollation <> (SELECT typcollation FROM pg_catalog.pg_type WHERE oid = a.atttypid)"
								  "      THEN ' COLLATE ' || a.attcollation::regcollation::text END"
								  " FROM pg_catalog.pg_attribute a WHERE a.attrelid = $1::oid AND a.attnum > 0 AND NOT a.attisdropped"
								  " ORDER BY a.attnum", 1, oidstr(typrelid)))
			{
				char	  **c = (char **) lfirst(lc);

				appendStringInfo(&buf, "%s%s %s%s", sep, qi(c[0]), format_type_with_typemod(stroid(c[1]), atoi(c[2])), S(c[3]));
				sep = ", ";
			}
			appendStringInfoChar(&buf, ')');
			sql = buf.data;
		}
		else if (typtype == TYPTYPE_ENUM)
			sql = ebr_qtext("SELECT format('CREATE TYPE %I.%I AS ENUM (%s)', $1::name, $2::name,"
							" string_agg(quote_literal(enumlabel), ', ' ORDER BY enumsortorder))"
							" FROM pg_catalog.pg_enum WHERE enumtypid = $3::oid", 3, target, typname, oidstr(objid));
		else if (typtype == TYPTYPE_RANGE)
		{
			HeapTuple	rangetup = SearchSysCache1(RANGETYPE, ObjectIdGetDatum(objid));
			Form_pg_range range;
			StringInfoData buf;

			if (!HeapTupleIsValid(rangetup))
				elog(ERROR, "pg_ebr: range type %u not found", objid);
			range = (Form_pg_range) GETSTRUCT(rangetup);
			if (OidIsValid(range->rngcanonical))
			{
				/* A canonical function takes the range type itself and requires a shell type.
				 * Actualizing that safely needs a separate shell/function pipeline; do not emit
				 * a definition that PostgreSQL cannot execute. */
				ReleaseSysCache(rangetup);
				ebr_raise("0A000", NULL, "Recreate the range without a canonical function first.",
						  "actualizing range type %s with a canonical function is not supported",
						  format_type_be(objid));
			}
			initStringInfo(&buf);
			appendStringInfo(&buf, "CREATE TYPE %s.%s AS RANGE (SUBTYPE = %s",
							 qi(target), qi(typname), format_type_with_typemod(range->rngsubtype, -1));
			{
				char	   *multiname = ebr_qtext("SELECT typname::text FROM pg_catalog.pg_type WHERE oid = $1::oid",
												 1, oidstr(range->rngmultitypid));

				if (multiname == NULL)
					elog(ERROR, "pg_ebr: multirange type %u not found", range->rngmultitypid);
				appendStringInfo(&buf, ", MULTIRANGE_TYPE_NAME = %s.%s", qi(target), qi(multiname));
			}
			if (OidIsValid(range->rngcollation))
				appendStringInfo(&buf, ", COLLATION = %s", generate_collation_name(range->rngcollation));
			if (OidIsValid(range->rngsubopc))
				appendStringInfo(&buf, ", SUBTYPE_OPCLASS = %s", generate_opclass_name(range->rngsubopc));
			if (OidIsValid(range->rngcanonical))
				appendStringInfo(&buf, ", CANONICAL = %s", range_option_function(range->rngcanonical));
			if (OidIsValid(range->rngsubdiff))
				appendStringInfo(&buf, ", SUBTYPE_DIFF = %s", range_option_function(range->rngsubdiff));
			appendStringInfoChar(&buf, ')');
			sql = buf.data;
			ReleaseSysCache(rangetup);
		}
		else if (typtype == TYPTYPE_DOMAIN)
		{
			char	  **t = ebr_qrow("SELECT t.typname, t.typbasetype::text, t.typtypmod::text,"
									 " CASE WHEN t.typcollation <> 0 AND t.typcollation <> (SELECT typcollation FROM pg_catalog.pg_type WHERE oid = t.typbasetype)"
									 "      THEN ' COLLATE ' || t.typcollation::regcollation::text ELSE '' END,"
									 " CASE WHEN t.typdefault IS NOT NULL THEN ' DEFAULT ' || t.typdefault ELSE '' END"
									 "  || CASE WHEN t.typnotnull THEN ' NOT NULL' ELSE '' END"
									 " FROM pg_catalog.pg_type t WHERE t.oid = $1::oid", 1, oidstr(objid));
			StringInfoData buf;
			ListCell   *lc;

			initStringInfo(&buf);
			appendStringInfo(&buf, "CREATE DOMAIN %s.%s AS %s%s%s", qi(target), qi(t[0]),
							 format_type_with_typemod(stroid(t[1]), atoi(t[2])), S(t[3]), S(t[4]));
			foreach(lc, ebr_qrows("SELECT c.conname, c.oid::text FROM pg_catalog.pg_constraint c"
								  " WHERE c.contypid = $1::oid AND c.contype = 'c' ORDER BY c.conname", 1, oidstr(objid)))
			{
				char	  **c = (char **) lfirst(lc);

				appendStringInfo(&buf, " CONSTRAINT %s %s", qi(c[0]), S(ebr_render_constraint(stroid(c[1]))));
			}
			sql = buf.data;
		}
		else
			ebr_raise("0A000", NULL, NULL, "actualizing type %s (typtype %s) is not supported",
					  format_type_be(objid),
					  typtype ? psprintf("%c", typtype) : "");
	}
	else
		ebr_raise("0A000", NULL, NULL, "cannot re-create %s objects", S(kind));
	ebr_pop_path(prev);
	return sql;
}

/* Resolve (kind, name) under the session search_path. */
static void
resolve(const char *kind, const char *name, Oid *classid, Oid *objid)
{
	char	   *lk = kind ? str_tolower(kind, strlen(kind), DEFAULT_COLLATION_OID) : NULL;

	if (lk != NULL && strcmp(lk, "view") == 0)
	{
		*classid = RelationRelationId;
		*objid = ebr_resolve_name(to_regclass, name);
		if (!OidIsValid(*objid) || get_rel_relkind(*objid) != RELKIND_VIEW)
			ebr_raise("42P01", "ORA-00942", NULL, "view \"%s\" does not exist", S(name));
	}
	else if (lk != NULL && (strcmp(lk, "function") == 0 || strcmp(lk, "procedure") == 0))
	{
		const char *k;

		*classid = ProcedureRelationId;
		*objid = ebr_resolve_name(to_regprocedure, name);
		k = OidIsValid(*objid) ? ebr_obj_kind(*classid, *objid) : NULL;
		if (k == NULL || strcmp(k, lk) != 0)
			ebr_raise("42883", "ORA-04043", NULL, "%s %s does not exist", lk, S(name));
	}
	else if (lk != NULL && strcmp(lk, "type") == 0)
	{
		*classid = TypeRelationId;
		*objid = ebr_resolve_name(to_regtype, name);
		if (!OidIsValid(*objid))
			ebr_raise("42704", "ORA-04043", NULL, "type \"%s\" does not exist", S(name));
	}
	else
		ebr_raise("22023", NULL, NULL, "unknown object kind \"%s\" (view, function, procedure, type)", S(kind));
	if (is_marker(*classid, *objid, false))
		ebr_raise(strcmp(lk, "view") == 0 ? "42P01" : strcmp(lk, "type") == 0 ? "42704" : "42883",
				  "ORA-04043", NULL, "%s %s does not exist", lk, S(name));
}

/* -------------------------------------------------------------------------------------------
 * ORA-38818: non-editioned objects may not depend on editioned ones
 * -----------------------------------------------------------------------------------------*/

/* Return an editioned object depended on by classid/objid.  When schema is
 * non-NULL, only dependencies on objects of that base schema count.  The
 * source rows for relations include their defaults, constraints, indexes and
 * rewrite rules; routines have their own pg_depend row. */
static char *
editioned_dependency_for(Oid classid, Oid objid, const char *schema)
{
	char	  **r = ebr_qrow("WITH src(classid, objid) AS ("
					 "  SELECT $1::oid, $2::oid"
					 "  UNION ALL SELECT 'pg_attrdef'::regclass, oid FROM pg_catalog.pg_attrdef"
					 "   WHERE $1::oid = 'pg_class'::regclass AND adrelid = $2::oid"
					 "  UNION ALL SELECT 'pg_constraint'::regclass, oid FROM pg_catalog.pg_constraint"
					 "   WHERE $1::oid = 'pg_class'::regclass AND conrelid = $2::oid"
					 "  UNION ALL SELECT 'pg_class'::regclass, indexrelid FROM pg_catalog.pg_index"
					 "   WHERE $1::oid = 'pg_class'::regclass AND indrelid = $2::oid"
					 "  UNION ALL SELECT 'pg_rewrite'::regclass, oid FROM pg_catalog.pg_rewrite"
					 "   WHERE $1::oid = 'pg_class'::regclass AND ev_class = $2::oid)"
					 " SELECT d.refclassid::text, d.refobjid::text"
					 " FROM src JOIN pg_catalog.pg_depend d ON d.classid = src.classid AND d.objid = src.objid"
					 " WHERE d.deptype = 'n' AND NOT (d.refclassid = $1::oid AND d.refobjid = $2::oid)"
					 "   AND ebr._is_editioned(d.refclassid, d.refobjid)"
					 "   AND ($3::name IS NULL OR EXISTS ("
					 "       SELECT 1 FROM ebr.layer l"
					 "       WHERE l.layer_schema = ebr._obj_namespace(d.refclassid, d.refobjid)"
					 "         AND l.schema_name = $3::name))"
					 " LIMIT 1", 3, oidstr(classid), oidstr(objid), schema);

	return r ? describe(stroid(r[0]), stroid(r[1])) : NULL;
}

static char *
editioned_dependency(Oid relid)
{
	return editioned_dependency_for(RelationRelationId, relid, NULL);
}

char *
ebr_first_violation(const char *schema)
{
	ListCell   *lc;

	/* Only non-editioned objects are violations.  Look at relations (including
	 * views and sequences) and routines, and restrict the referenced object to
	 * the schema being enabled.  Dependencies on another enabled schema must
	 * not prevent this enable operation. */
	foreach(lc, ebr_qlist("SELECT c.oid::text FROM pg_catalog.pg_class c"
						  " WHERE c.relkind IN ('r', 'p', 'm', 'f', 'i', 'I', 'v', 'S')"
						  "   AND c.relnamespace NOT IN (SELECT oid FROM pg_catalog.pg_namespace WHERE nspname IN ('pg_catalog', 'information_schema', 'ebr', 'pg_toast'))"
						  "   AND NOT ebr._is_editioned('pg_class'::regclass, c.oid)"
						  " ORDER BY c.oid", 0))
	{
		Oid			oid = stroid((char *) lfirst(lc));
		char	   *dep = editioned_dependency_for(RelationRelationId, oid, schema);

		if (dep != NULL)
			return psprintf("%s depends on %s", S(describe(RelationRelationId, oid)), dep);
	}
	foreach(lc, ebr_qlist("SELECT p.oid::text FROM pg_catalog.pg_proc p"
						  " WHERE p.pronamespace NOT IN (SELECT oid FROM pg_catalog.pg_namespace WHERE nspname IN ('pg_catalog', 'information_schema', 'ebr', 'pg_toast'))"
						  "   AND NOT ebr._is_editioned('pg_proc'::regclass, p.oid)"
						  " ORDER BY p.oid", 0))
	{
		Oid			oid = stroid((char *) lfirst(lc));
		char	   *dep = editioned_dependency_for(ProcedureRelationId, oid, schema);

		if (dep != NULL)
			return psprintf("%s depends on %s", S(describe(ProcedureRelationId, oid)), dep);
	}
	return NULL;
}

/* -------------------------------------------------------------------------------------------
 * Privileges carried over to a new version (OBJ-07)
 * -----------------------------------------------------------------------------------------*/

static char *
acl_target(Oid classid, Oid objid)
{
	return ebr_qtext("SELECT CASE $1::oid"
					 " WHEN 'pg_proc'::regclass THEN (CASE WHEN ebr._obj_kind($1::oid, $2::oid) = 'procedure' THEN 'PROCEDURE ' ELSE 'FUNCTION ' END)"
					 "   || $2::oid::regprocedure::text"
					 " WHEN 'pg_class'::regclass THEN 'TABLE ' || $2::oid::regclass::text"
					 " ELSE 'TYPE ' || $2::oid::regtype::text END", 2, oidstr(classid), oidstr(objid));
}

static char *
acl_of(Oid classid, Oid objid)
{
	return ebr_qtext("SELECT (CASE $1::oid"
					 " WHEN 'pg_proc'::regclass THEN (SELECT proacl FROM pg_catalog.pg_proc WHERE oid = $2::oid)"
					 " WHEN 'pg_class'::regclass THEN (SELECT relacl FROM pg_catalog.pg_class WHERE oid = $2::oid)"
					 " ELSE (SELECT typacl FROM pg_catalog.pg_type WHERE oid = $2::oid) END)::text", 2, oidstr(classid), oidstr(objid));
}

static Oid
owner_of(Oid classid, Oid objid)
{
	HeapTuple	tup;
	Oid			owner = InvalidOid;

	if (classid == ProcedureRelationId)
	{
		tup = SearchSysCache1(PROCOID, ObjectIdGetDatum(objid));
		if (HeapTupleIsValid(tup))
			owner = ((Form_pg_proc) GETSTRUCT(tup))->proowner;
	}
	else if (classid == RelationRelationId)
	{
		tup = SearchSysCache1(RELOID, ObjectIdGetDatum(objid));
		if (HeapTupleIsValid(tup))
			owner = ((Form_pg_class) GETSTRUCT(tup))->relowner;
	}
	else
	{
		tup = SearchSysCache1(TYPEOID, ObjectIdGetDatum(objid));
		if (HeapTupleIsValid(tup))
			owner = ((Form_pg_type) GETSTRUCT(tup))->typowner;
	}
	if (HeapTupleIsValid(tup))
		ReleaseSysCache(tup);
	return owner;
}

/*
 * When an inherited object is actualized (copied) into another edition's layer, the copy is
 * created by whoever triggered the actualization -- an ALTER / COMMENT / GRANT may come from a DBA
 * or another role, not from the object's owner. The copy must keep the owner of the covered
 * version: otherwise a SECURITY DEFINER function is silently re-owned and starts running with the
 * actualizing role's rights.  The actualizing role must be a superuser or a member of that owner
 * role; otherwise fail the statement instead of leaving a caller-owned copy.  Run under the
 * internal marker so the ownership change is not itself routed by the event triggers.
 */
void
ebr_reown_in_layer(Oid classid, Oid src, const char *target_layer)
{
	Identity	id = identity(classid, src);
	Oid			owner = owner_of(classid, src);
	Oid			newoid;
	char	   *target;
	char	   *prev;

	if (!OidIsValid(owner) || target_layer == NULL)
		return;
	newoid = find_in_layer(target_layer, id.cls, id.name, id.args);
	if (!OidIsValid(newoid) || owner_of(classid, newoid) == owner)
		return;
	if (!superuser() && !is_member_of_role(GetUserId(), owner))
		ebr_raise("42501", "ORA-01031", NULL,
				  "permission denied to preserve the owner of %s", S(describe(classid, src)));
	target = acl_target(classid, newoid);
	if (target == NULL)
		return;
	prev = ebr_save_internal();
	ebr_set_internal(true);
	ebr_exec(psprintf("ALTER %s OWNER TO %s", target,
					  quote_identifier(GetUserNameFromId(owner, false))), 0);
	ebr_restore_internal(prev);
}

/* Column privileges live in pg_attribute.attacl, independently of the
 * relation's relacl.  Copy them even when the relation has no object ACL. */
static void
copy_column_acl(Oid from, Oid to, const char *target, const char *from_owner, const char *to_owner)
{
	ListCell   *lc;

	/* Remove the target's explicit column grants first, so a source column
	 * with no attacl also clears grants left on the target column. */
	foreach(lc, ebr_qlist("SELECT DISTINCT format('REVOKE ALL (%I) ON %s FROM %s', a.attname, $1,"
						  "  CASE WHEN x.grantee = 0 THEN 'PUBLIC' ELSE quote_ident(x.grantee::regrole::text) END)"
						  " FROM pg_catalog.pg_attribute a CROSS JOIN LATERAL aclexplode(a.attacl) x"
						  " WHERE a.attrelid = $2::oid AND a.attnum > 0 AND NOT a.attisdropped"
						  "   AND x.grantee <> $3::oid",
						  3, target, oidstr(to), to_owner))
		ebr_exec((char *) lfirst(lc), 0);

	/* Grant only columns which exist on the target as well. */
	foreach(lc, ebr_qlist("SELECT DISTINCT format('GRANT %s (%I) ON %s TO %s%s', x.privilege_type, a.attname, $1,"
						  "  CASE WHEN x.grantee = 0 THEN 'PUBLIC' ELSE quote_ident(x.grantee::regrole::text) END,"
						  "  CASE WHEN x.is_grantable THEN ' WITH GRANT OPTION' ELSE '' END)"
						  " FROM pg_catalog.pg_attribute a CROSS JOIN LATERAL aclexplode(a.attacl) x"
						  " WHERE a.attrelid = $2::oid AND a.attnum > 0 AND NOT a.attisdropped"
						  "   AND x.grantee <> $3::oid"
						  "   AND EXISTS (SELECT 1 FROM pg_catalog.pg_attribute ta"
						  "               WHERE ta.attrelid = $4::oid AND ta.attname = a.attname"
						  "                 AND ta.attnum > 0 AND NOT ta.attisdropped)",
						  4, target, oidstr(from), from_owner, oidstr(to)))
		ebr_exec((char *) lfirst(lc), 0);
}

/* Make the grants on p_to match the grants on p_from (owners' own entries excluded). */
static void
copy_acl(Oid classid, Oid from, Oid to)
{
	char	   *target = acl_target(classid, to);
	char	   *from_acl = acl_of(classid, from);
	char	   *from_owner = oidstr(owner_of(classid, from));
	char	   *to_owner = oidstr(owner_of(classid, to));
	ListCell   *lc;

	if (from_acl != NULL)
	{
		ebr_exec(psprintf("REVOKE ALL ON %s FROM PUBLIC", S(target)), 0);
		foreach(lc, ebr_qlist("SELECT DISTINCT format('REVOKE ALL ON %s FROM %I', $1, x.grantee::regrole::text)"
							  " FROM aclexplode($2::aclitem[]) x WHERE x.grantee <> $3::oid AND x.grantee <> 0",
							  3, target, acl_of(classid, to), to_owner))
			ebr_exec((char *) lfirst(lc), 0);
		foreach(lc, ebr_qlist("SELECT format('GRANT %s ON %s TO %s%s', x.privilege_type, $1,"
							  "  CASE WHEN x.grantee = 0 THEN 'PUBLIC' ELSE quote_ident(x.grantee::regrole::text) END,"
							  "  CASE WHEN x.is_grantable THEN ' WITH GRANT OPTION' ELSE '' END)"
							  " FROM aclexplode($2::aclitem[]) x WHERE x.grantee <> $3::oid",
							  3, target, from_acl, from_owner))
			ebr_exec((char *) lfirst(lc), 0);
	}
	if (classid == RelationRelationId)
		copy_column_acl(from, to, target, from_owner, to_owner);
}

/* -------------------------------------------------------------------------------------------
 * New versions and dependent re-binding (D-009)
 * -----------------------------------------------------------------------------------------*/

static void rebind_dependents(Oid classid, Oid old_oid, Oid new_oid);

/* A new object in a layer that covers an ancestor version. */
static void
on_new_version(Oid classid, Oid objid)
{
	Oid			cv;
	char	   *cv_ed;
	const char *evflag;

	if (!covered_version(classid, objid, &cv, &cv_ed))
		return;
	(void) DirectFunctionCall2(ebr_invalidate_plans, ObjectIdGetDatum(classid), ObjectIdGetDatum(cv));
	copy_acl(classid, cv, objid);
	/* an actualized editioning view is an editioning view (E08: USER_EDITIONING_VIEWS_AE) */
	evflag = ebr_private_get("ebr.editioning_view");
	if (classid == RelationRelationId && !(evflag != NULL && strcmp(evflag, "on") == 0) &&
		ebr_qbool("SELECT to_regclass('ebr.editioning_view') IS NOT NULL", 0) &&
		ebr_qbool("SELECT EXISTS (SELECT 1 FROM ebr.editioning_view WHERE view_oid = $1::oid)"
				  " AND NOT EXISTS (SELECT 1 FROM ebr.editioning_view WHERE view_oid = $2::oid)", 2, oidstr(cv), oidstr(objid)))
	{
		bool		read_only = ebr_qbool("SELECT read_only FROM ebr.editioning_view WHERE view_oid = $1::oid", 1, oidstr(cv));

		(void) DirectFunctionCall2(ebr_register_editioning_view_sql,
								   ObjectIdGetDatum(objid), BoolGetDatum(read_only));
	}
	rebind_dependents(classid, cv, objid);
}

#define EARLY_BOUND_SQL \
	"SELECT DISTINCT x.classid, x.objid FROM (" \
	"  SELECT 'pg_class'::regclass::oid AS classid, rw.ev_class AS objid" \
	"  FROM pg_catalog.pg_depend d JOIN pg_catalog.pg_rewrite rw ON d.classid = 'pg_rewrite'::regclass AND rw.oid = d.objid" \
	"  JOIN pg_catalog.pg_class c ON c.oid = rw.ev_class AND c.relkind = 'v'" \
	"  WHERE d.refclassid = $1::oid AND d.refobjid = $2::oid AND d.deptype = 'n'" \
	"    AND NOT ($1::oid = 'pg_class'::regclass AND rw.ev_class = $2::oid)" \
	"  UNION ALL" \
	"  SELECT 'pg_proc'::regclass, p.oid" \
	"  FROM pg_catalog.pg_depend d JOIN pg_catalog.pg_proc p ON d.classid = 'pg_proc'::regclass AND p.oid = d.objid" \
	"  WHERE d.refclassid = $1::oid AND d.refobjid = $2::oid AND d.deptype = 'n' AND p.prosqlbody IS NOT NULL" \
	") x" \
	" WHERE ebr._is_editioned(x.classid, x.objid) AND NOT ebr._is_marker(x.classid, x.objid)"

/* Run pg_ebr's own DDL under an edition's search_path, without event trigger processing. */
static void
exec_in_edition(const char *sql, const char *edition, const char *home)
{
	char	   *prev_path = ebr_push_path(edition, home);
	char	   *prev_int = ebr_save_internal();

	ebr_set_internal(true);
	ebr_exec(sql, 0);
	ebr_restore_internal(prev_int);
	ebr_pop_path(prev_path);
}

typedef struct RebindStep
{
	Oid			classid;
	Oid			objid;
	const char *target;			/* schema of the result */
	const char *render_edition;
	bool		replace;
	const char *exec_edition;
	const char *exec_home;
} RebindStep;

static void
rebind_step(void *arg)
{
	RebindStep *s = (RebindStep *) arg;

	exec_in_edition(definition_sql(s->classid, s->objid, s->target, s->render_edition, s->replace),
					s->exec_edition, s->exec_home);
	/* another object it uses may have been dropped in the edition: it is invalid there */
	{
		Identity	id = identity(s->classid, s->objid);

		ebr_refuse_marker_dependency(s->classid, find_in_layer(s->target, id.cls, id.name, id.args));
	}
	ebr_reown_in_layer(s->classid, s->objid, s->target);
}

static void
rebind_dependents(Oid classid, Oid old_oid, Oid new_oid)
{
	char	   *new_schema, *new_ed, *old_schema, *old_ed;
	List	   *chain;
	List	   *below;
	ListCell   *lc;

	(void) ebr_layer_info(ebr_obj_namespace(classid, new_oid), &new_schema, &new_ed);
	(void) ebr_layer_info(ebr_obj_namespace(classid, old_oid), &old_schema, &old_ed);
	chain = new_ed ? ebr_chain(new_ed) : NIL;
	below = new_ed ? ebr_descendants(new_ed) : NIL;

	foreach(lc, ebr_qrows(EARLY_BOUND_SQL, 2, oidstr(classid), oidstr(old_oid)))
	{
		char	  **d = (char **) lfirst(lc);
		Oid			dclass = stroid(d[0]);
		Oid			dobj = stroid(d[1]);
		char	   *dnsp = ebr_obj_namespace(dclass, dobj);
		char	   *dl_schema, *dl_ed;
		Identity	di;
		RebindStep	step;
		char	   *msg;

		(void) ebr_layer_info(dnsp, &dl_schema, &dl_ed);
		di = identity(dclass, dobj);
		if (dl_ed != NULL && ebr_list_has(below, dl_ed))
		{
			/* actual in the new version's edition or below: re-create in place */
			step = (RebindStep) {dclass, dobj, dnsp, old_ed, true, dl_ed, dl_schema};
			if (!ebr_try(rebind_step, &step, &msg))
			{
				char	   *desc = describe(dclass, dobj);

				ereport(NOTICE, (errmsg_internal("pg_ebr: %s in edition %s keeps its previous binding: %s",
												 desc ? desc : "<NULL>", dl_ed, S(msg))));
			}
		}
		else if (dl_ed != NULL && ebr_list_has(chain, dl_ed))
		{
			/* actual in an ancestor: actualize into the new version's edition if visible there */
			Oid			vis;
			char	   *vis_ed;
			char	   *target;

			(void) visible_version(dl_schema, di.cls, di.name, di.args, chain, &vis, &vis_ed);
			if (vis != dobj)
				continue;
			target = ebr_layer_of(dl_schema, new_ed);
			step = (RebindStep) {dclass, dobj, target, old_ed, false, new_ed, dl_schema};
			if (!ebr_try(rebind_step, &step, &msg))
			{
				char	   *desc;

				/* Oracle keeps the dependent INVALID in the edition until it is redefined (E12 step 04) */
				add_marker(dl_schema, new_ed, dclass, dobj, "invalid", msg);
				desc = describe(dclass, dobj);
				ereport(NOTICE, (errmsg_internal("pg_ebr: %s is invalid in edition %s until it is redefined there: %s",
												 desc ? desc : "<NULL>", new_ed, S(msg))));
				continue;
			}
			on_new_version(dclass, find_in_layer(target, di.cls, di.name, di.args));
		}
	}

	/*
	 * Regular trigger versions that execute the old function (a PostgreSQL trigger's body is its
	 * function, so a new function version is a new trigger version, as in Oracle E06 6.2).
	 */
	if (classid == ProcedureRelationId)
	{
		char	   *chain_arg = ebr_array_arg(chain);

		foreach(lc, ebr_qrows("SELECT tv.version_id::text, tv.edition_name, tv.table_oid::oid::text, tv.trigger_name::text"
							  " FROM ebr.trigger_version tv JOIN pg_catalog.pg_trigger tg ON tg.oid = tv.trigger_oid"
							  " WHERE tg.tgfoid = $1::oid AND tv.kind = 'regular' AND NOT tv.nonexistent",
							  1, oidstr(old_oid)))
		{
			char	  **t = (char **) lfirst(lc);

			if (t[1] != NULL && ebr_list_has(below, t[1]))
				(void) DirectFunctionCall3(ebr_rebind_trigger_sql, Int32GetDatum(atoi(t[0])),
										   CStringGetTextDatum(t[1]), CStringGetTextDatum(old_ed));
			else if (t[1] != NULL && ebr_list_has(chain, t[1]) &&
					 ebr_qbool("SELECT $1::integer = (SELECT t.version_id FROM ebr.trigger_version t"
							   "  JOIN unnest(" EBR_SPLIT("$2") ") WITH ORDINALITY c(ed, i) ON c.ed = t.edition_name"
							   "  WHERE t.table_oid = $3::oid AND t.trigger_name = $4::name AND t.kind = 'regular'"
							   "  ORDER BY c.i LIMIT 1)", 4, t[0], chain_arg, t[2], t[3]))
				(void) DirectFunctionCall3(ebr_rebind_trigger_sql, Int32GetDatum(atoi(t[0])),
										   CStringGetTextDatum(new_ed), CStringGetTextDatum(old_ed));
		}

		/* Crossedition triggers are not inherited like regular triggers.  If
		 * their own edition (or a descendant) gets a new function version,
		 * rebind the physical trigger in place instead of copying it into an
		 * ancestor's edition. */
		foreach(lc, ebr_qrows("SELECT tv.version_id::text, tv.edition_name"
							  " FROM ebr.trigger_version tv JOIN pg_catalog.pg_trigger tg ON tg.oid = tv.trigger_oid"
							  " WHERE tg.tgfoid = $1::oid AND tv.kind <> 'regular' AND NOT tv.nonexistent",
							  1, oidstr(old_oid)))
		{
			char	  **t = (char **) lfirst(lc);

			if (t[1] != NULL && ebr_list_has(below, t[1]))
				(void) DirectFunctionCall3(ebr_rebind_trigger_sql, Int32GetDatum(atoi(t[0])),
										   CStringGetTextDatum(t[1]), CStringGetTextDatum(old_ed));
		}
	}
}

/* -------------------------------------------------------------------------------------------
 * SQL-callable functions and procedures
 * -----------------------------------------------------------------------------------------*/

PG_FUNCTION_INFO_V1(ebr_obj_kind_sql);
Datum
ebr_obj_kind_sql(PG_FUNCTION_ARGS)
{
	const char *k;

	if (PG_ARGISNULL(0))
		PG_RETURN_TEXT_P(cstring_to_text("other"));
	k = PG_ARGISNULL(1) ? (PG_GETARG_OID(0) == TypeRelationId ? "type" : PG_GETARG_OID(0) == TriggerRelationId ? "trigger" :
						   (PG_GETARG_OID(0) == RelationRelationId || PG_GETARG_OID(0) == ProcedureRelationId) ? NULL : "other")
		: ebr_obj_kind(PG_GETARG_OID(0), PG_GETARG_OID(1));
	if (k == NULL)
		PG_RETURN_NULL();
	PG_RETURN_TEXT_P(cstring_to_text(k));
}

PG_FUNCTION_INFO_V1(ebr_kind_type_sql);
Datum
ebr_kind_type_sql(PG_FUNCTION_ARGS)
{
	const char *k = kind_type(TEXT_ARG_OR_NULL(0));

	if (k == NULL)
		PG_RETURN_NULL();
	PG_RETURN_TEXT_P(cstring_to_text(k));
}

static Datum
name_datum(const char *s)
{
	Name		nm = (Name) palloc0(NAMEDATALEN);

	namestrcpy(nm, s);
	return NameGetDatum(nm);
}

PG_FUNCTION_INFO_V1(ebr_obj_namespace_sql);
Datum
ebr_obj_namespace_sql(PG_FUNCTION_ARGS)
{
	char	   *n;

	if (PG_ARGISNULL(0) || PG_ARGISNULL(1))
		PG_RETURN_NULL();
	n = ebr_obj_namespace(PG_GETARG_OID(0), PG_GETARG_OID(1));
	if (n == NULL)
		PG_RETURN_NULL();
	PG_RETURN_DATUM(name_datum(n));
}

PG_FUNCTION_INFO_V1(ebr_editionable_types_sql);
Datum
ebr_editionable_types_sql(PG_FUNCTION_ARGS)
{
	char	   *v = PG_ARGISNULL(0) ? NULL :
		ebr_qtext("SELECT editionable_types::text FROM ebr.enabled_schema WHERE schema_name = $1::name", 1, NAME_ARG_OR_NULL(0));

	if (v == NULL)
		PG_RETURN_NULL();
	PG_RETURN_DATUM(OidInputFunctionCall(F_ARRAY_IN, v, TEXTOID, -1));
}

PG_FUNCTION_INFO_V1(ebr_is_editioned_sql);
Datum
ebr_is_editioned_sql(PG_FUNCTION_ARGS)
{
	if (PG_ARGISNULL(0) || PG_ARGISNULL(1))
		PG_RETURN_BOOL(false);
	PG_RETURN_BOOL(ebr_is_editioned(PG_GETARG_OID(0), PG_GETARG_OID(1)));
}

PG_FUNCTION_INFO_V1(ebr_argtypes_sql);
Datum
ebr_argtypes_sql(PG_FUNCTION_ARGS)
{
	PG_RETURN_TEXT_P(cstring_to_text(PG_ARGISNULL(0) ? "" : argtypes(PG_GETARG_OID(0))));
}

PG_FUNCTION_INFO_V1(ebr_format_type_sql);
Datum
ebr_format_type_sql(PG_FUNCTION_ARGS)
{
	if (PG_ARGISNULL(0))
		PG_RETURN_NULL();
	PG_RETURN_TEXT_P(cstring_to_text(format_type_extended(PG_GETARG_OID(0), -1,
									 FORMAT_TYPE_ALLOW_INVALID | FORMAT_TYPE_FORCE_QUALIFY)));
}

PG_FUNCTION_INFO_V1(ebr_find_in_layer_sql);
Datum
ebr_find_in_layer_sql(PG_FUNCTION_ARGS)
{
	Oid			o = find_in_layer(NAME_ARG_OR_NULL(0), TEXT_ARG_OR_NULL(1), NAME_ARG_OR_NULL(2), TEXT_ARG_OR_NULL(3));

	if (!OidIsValid(o))
		PG_RETURN_NULL();
	PG_RETURN_OID(o);
}

PG_FUNCTION_INFO_V1(ebr_class_oid_sql);
Datum
ebr_class_oid_sql(PG_FUNCTION_ARGS)
{
	Oid			o = class_oid(TEXT_ARG_OR_NULL(0));

	if (!OidIsValid(o))
		PG_RETURN_NULL();
	PG_RETURN_OID(o);
}

PG_FUNCTION_INFO_V1(ebr_is_marker_sql);
Datum
ebr_is_marker_sql(PG_FUNCTION_ARGS)
{
	if (PG_ARGISNULL(0) || PG_ARGISNULL(1))
		PG_RETURN_BOOL(false);
	PG_RETURN_BOOL(is_marker(PG_GETARG_OID(0), PG_GETARG_OID(1), false));
}

PG_FUNCTION_INFO_V1(ebr_visible_version_sql);
Datum
ebr_visible_version_sql(PG_FUNCTION_ARGS)
{
	Oid			o;
	char	   *ed;
	char	   *values[2] = {NULL, NULL};

	if (visible_version(NAME_ARG_OR_NULL(0), TEXT_ARG_OR_NULL(1), NAME_ARG_OR_NULL(2), TEXT_ARG_OR_NULL(3),
						PG_ARGISNULL(4) ? NIL : text_array_list(PG_GETARG_ARRAYTYPE_P(4)), &o, &ed))
	{
		values[0] = oidstr(o);
		values[1] = ed;
	}
	PG_RETURN_DATUM(row_result(fcinfo, values));
}

PG_FUNCTION_INFO_V1(ebr_identity_sql);
Datum
ebr_identity_sql(PG_FUNCTION_ARGS)
{
	Identity	id = identity(OID_ARG(0), OID_ARG(1));
	char	   *values[3] = {(char *) id.cls, id.name, id.args};

	PG_RETURN_DATUM(row_result(fcinfo, values));
}

PG_FUNCTION_INFO_V1(ebr_covered_version_sql);
Datum
ebr_covered_version_sql(PG_FUNCTION_ARGS)
{
	Oid			o;
	char	   *ed;
	char	   *values[2] = {NULL, NULL};

	if (covered_version(OID_ARG(0), OID_ARG(1), &o, &ed))
	{
		values[0] = oidstr(o);
		values[1] = ed;
	}
	PG_RETURN_DATUM(row_result(fcinfo, values));
}

PG_FUNCTION_INFO_V1(ebr_nonexistent_relation);
Datum
ebr_nonexistent_relation(PG_FUNCTION_ARGS)
{
	ereport(ERROR,
			(errcode(ERRCODE_UNDEFINED_TABLE),
			 errmsg_internal("relation \"%s\" does not exist", S(TEXT_ARG_OR_NULL(0))),
			 errdetail_internal("It was dropped in edition %s. Oracle equivalent: ORA-00942", S(TEXT_ARG_OR_NULL(1)))));
	PG_RETURN_NULL();
}

PG_FUNCTION_INFO_V1(ebr_invalid_relation);
Datum
ebr_invalid_relation(PG_FUNCTION_ARGS)
{
	ereport(ERROR,
			(errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
			 errmsg_internal("view \"%s\" is invalid in edition %s", S(TEXT_ARG_OR_NULL(0)), S(TEXT_ARG_OR_NULL(1))),
			 errdetail_internal("It could not be re-bound after a dependency changed: %s. Redefine it in this edition. Oracle equivalent: ORA-04063",
								S(TEXT_ARG_OR_NULL(2)))));
	PG_RETURN_NULL();
}

PG_FUNCTION_INFO_V1(ebr_create_marker_sql);
Datum
ebr_create_marker_sql(PG_FUNCTION_ARGS)
{
	create_marker(PG_ARGISNULL(0) ? NULL : psprintf("%d", PG_GETARG_INT32(0)));
	PG_RETURN_VOID();
}

PG_FUNCTION_INFO_V1(ebr_add_marker_sql);
Datum
ebr_add_marker_sql(PG_FUNCTION_ARGS)
{
	add_marker(NAME_ARG_OR_NULL(0), TEXT_ARG_OR_NULL(1), OID_ARG(2), OID_ARG(3), TEXT_ARG_OR_NULL(4), TEXT_ARG_OR_NULL(5));
	PG_RETURN_VOID();
}

PG_FUNCTION_INFO_V1(ebr_push_path_sql);
Datum
ebr_push_path_sql(PG_FUNCTION_ARGS)
{
	PG_RETURN_TEXT_P(cstring_to_text(ebr_push_path(TEXT_ARG_OR_NULL(0), NAME_ARG_OR_NULL(1))));
}

PG_FUNCTION_INFO_V1(ebr_pop_path_sql);
Datum
ebr_pop_path_sql(PG_FUNCTION_ARGS)
{
	ebr_pop_path(TEXT_ARG_OR_NULL(0));
	PG_RETURN_VOID();
}

PG_FUNCTION_INFO_V1(ebr_definition_sql_sql);
Datum
ebr_definition_sql_sql(PG_FUNCTION_ARGS)
{
	char	   *sql = definition_sql(OID_ARG(0), OID_ARG(1), NAME_ARG_OR_NULL(2), TEXT_ARG_OR_NULL(3),
									 !PG_ARGISNULL(4) && PG_GETARG_BOOL(4));

	if (sql == NULL)
		PG_RETURN_NULL();
	PG_RETURN_TEXT_P(cstring_to_text(sql));
}

PG_FUNCTION_INFO_V1(ebr_resolve_sql);
Datum
ebr_resolve_sql(PG_FUNCTION_ARGS)
{
	Oid			classid;
	Oid			objid;
	char	   *values[2];

	resolve(TEXT_ARG_OR_NULL(0), TEXT_ARG_OR_NULL(1), &classid, &objid);
	values[0] = oidstr(classid);
	values[1] = oidstr(objid);
	PG_RETURN_DATUM(row_result(fcinfo, values));
}

/* Public actualize/drop_object commands and implicit hook actualization cross the internal
 * pipeline.  Native DDL permission checks do not cover the inherited-marker path, so require
 * ownership of the source object before doing anything. */
void
ebr_check_object_command_owner(Oid classid, Oid objid)
{
	Oid			owner = owner_of(classid, objid);

	if (!OidIsValid(owner) || (!superuser() && !is_member_of_role(GetUserId(), owner)))
		ebr_raise("42501", "ORA-01031", NULL, "permission denied to change %s", S(describe(classid, objid)));
}

/* ALTER ... COMPILE in a child edition (actualize) and DROP of an inherited object. */
static void
object_command(const char *kind, const char *name, bool drop)
{
	char	   *cur = ebr_current_edition();
	Oid			classid;
	Oid			objid;
	char	   *nsp;
	char	   *schema;
	char	   *edition;
	char	   *target;

	resolve(kind, name, &classid, &objid);
	nsp = ebr_obj_namespace(classid, objid);
	if (!ebr_layer_info(nsp, &schema, &edition) || !ebr_is_editioned(classid, objid))
		ebr_raise("55000", NULL, NULL, "%s %s is not an editioned object", S(kind), S(name));
	ebr_check_object_command_owner(classid, objid);
	target = ebr_layer_of(schema, cur);
	if (!drop)
	{
		if (nsp != NULL && target != NULL && strcmp(nsp, target) == 0)
		{
			ereport(NOTICE, (errmsg_internal("%s %s is already actual in edition %s", kind, name, cur)));
			return;
		}
		ebr_exec(definition_sql(classid, objid, target, edition, false), 0);
		ebr_reown_in_layer(classid, objid, target);
		return;
	}
	if (nsp != NULL && target != NULL && strcmp(nsp, target) == 0)
		/* actual here: a native drop does it (and leaves a marker if an ancestor has it) */
		ebr_exec(ebr_qtext("SELECT 'DROP ' || upper($1) || ' ' || CASE $2::oid"
							" WHEN 'pg_proc'::regclass THEN $3::oid::regprocedure::text"
							" WHEN 'pg_class'::regclass THEN $3::oid::regclass::text"
							" ELSE $3::oid::regtype::text END", 3, kind, oidstr(classid), oidstr(objid)), 0);
	else
		add_marker(schema, cur, classid, objid, "dropped", NULL);
	(void) DirectFunctionCall1(ebr_flush_plan_invalidations, (Datum) 0);
}

PG_FUNCTION_INFO_V1(ebr_actualize);
Datum
ebr_actualize(PG_FUNCTION_ARGS)
{
	object_command(TEXT_ARG_OR_NULL(0), TEXT_ARG_OR_NULL(1), false);
	PG_RETURN_VOID();
}

PG_FUNCTION_INFO_V1(ebr_drop_object);
Datum
ebr_drop_object(PG_FUNCTION_ARGS)
{
	object_command(TEXT_ARG_OR_NULL(0), TEXT_ARG_OR_NULL(1), true);
	PG_RETURN_VOID();
}

PG_FUNCTION_INFO_V1(ebr_editioned_dependency_sql);
Datum
ebr_editioned_dependency_sql(PG_FUNCTION_ARGS)
{
	char	   *d = PG_ARGISNULL(0) ? NULL : editioned_dependency(PG_GETARG_OID(0));

	if (d == NULL)
		PG_RETURN_NULL();
	PG_RETURN_TEXT_P(cstring_to_text(d));
}

PG_FUNCTION_INFO_V1(ebr_check_noneditioned);
Datum
ebr_check_noneditioned(PG_FUNCTION_ARGS)
{
	Oid			relid = OID_ARG(0);
	char	   *dep = editioned_dependency(relid);

	if (dep != NULL)
		ebr_raise("42P17", "ORA-38818", "Non-editioned objects (tables, indexes, materialized views) cannot use editioned views, functions or types.",
				  "%s depends on editioned object %s", S(describe(RelationRelationId, relid)), dep);
	PG_RETURN_VOID();
}

/* R-17 / PLS-00754: a SQL-standard routine that is not editioned may not use editioned objects. */
PG_FUNCTION_INFO_V1(ebr_check_noneditioned_proc);
Datum
ebr_check_noneditioned_proc(PG_FUNCTION_ARGS)
{
	Oid			proc = OID_ARG(0);
	char	  **r = ebr_qrow("SELECT d.refclassid::text, d.refobjid::text FROM pg_catalog.pg_depend d"
								" WHERE d.classid = 'pg_proc'::regclass AND d.objid = $1::oid AND d.deptype = 'n'"
								"   AND ebr._is_editioned(d.refclassid, d.refobjid) LIMIT 1", 1, oidstr(proc));
	char	   *dep = r ? describe(stroid(r[0]), stroid(r[1])) : NULL;

	if (dep != NULL)
		ebr_raise("42P17", "PLS-00754", "Code that is not editioned cannot use editioned views, functions or types.",
				  "%s depends on editioned object %s", S(describe(ProcedureRelationId, proc)), dep);
	PG_RETURN_VOID();
}

PG_FUNCTION_INFO_V1(ebr_first_violation_sql);
Datum
ebr_first_violation_sql(PG_FUNCTION_ARGS)
{
	char	   *v = ebr_first_violation(NAME_ARG_OR_NULL(0));

	if (v == NULL)
		PG_RETURN_NULL();
	PG_RETURN_TEXT_P(cstring_to_text(v));
}

PG_FUNCTION_INFO_V1(ebr_acl_target_sql);
Datum
ebr_acl_target_sql(PG_FUNCTION_ARGS)
{
	char	   *v = acl_target(OID_ARG(0), OID_ARG(1));

	if (v == NULL)
		PG_RETURN_NULL();
	PG_RETURN_TEXT_P(cstring_to_text(v));
}

PG_FUNCTION_INFO_V1(ebr_acl_of_sql);
Datum
ebr_acl_of_sql(PG_FUNCTION_ARGS)
{
	char	   *v = acl_of(OID_ARG(0), OID_ARG(1));

	if (v == NULL)
		PG_RETURN_NULL();
	PG_RETURN_DATUM(OidInputFunctionCall(F_ARRAY_IN, v, ACLITEMOID, -1));
}

PG_FUNCTION_INFO_V1(ebr_owner_of_sql);
Datum
ebr_owner_of_sql(PG_FUNCTION_ARGS)
{
	Oid			o = owner_of(OID_ARG(0), OID_ARG(1));

	if (!OidIsValid(o))
		PG_RETURN_NULL();
	PG_RETURN_OID(o);
}

PG_FUNCTION_INFO_V1(ebr_copy_acl_sql);
Datum
ebr_copy_acl_sql(PG_FUNCTION_ARGS)
{
	copy_acl(OID_ARG(0), OID_ARG(1), OID_ARG(2));
	PG_RETURN_VOID();
}

PG_FUNCTION_INFO_V1(ebr_on_new_version_sql);
Datum
ebr_on_new_version_sql(PG_FUNCTION_ARGS)
{
	on_new_version(OID_ARG(0), OID_ARG(1));
	PG_RETURN_VOID();
}

PG_FUNCTION_INFO_V1(ebr_early_bound_dependents_sql);
Datum
ebr_early_bound_dependents_sql(PG_FUNCTION_ARGS)
{
	ReturnSetInfo *rsinfo = (ReturnSetInfo *) fcinfo->resultinfo;
	List	   *rows;
	ListCell   *lc;

	InitMaterializedSRF(fcinfo, 0);
	if (PG_ARGISNULL(0) || PG_ARGISNULL(1))
		return (Datum) 0;
	rows = ebr_qrows(EARLY_BOUND_SQL, 2, oidstr(PG_GETARG_OID(0)), oidstr(PG_GETARG_OID(1)));
	foreach(lc, rows)
	{
		char	  **r = (char **) lfirst(lc);
		Datum		values[2] = {ObjectIdGetDatum(stroid(r[0])), ObjectIdGetDatum(stroid(r[1]))};
		bool		nulls[2] = {false, false};

		tuplestore_putvalues(rsinfo->setResult, rsinfo->setDesc, values, nulls);
	}
	return (Datum) 0;
}

PG_FUNCTION_INFO_V1(ebr_exec_in_edition_sql);
Datum
ebr_exec_in_edition_sql(PG_FUNCTION_ARGS)
{
	exec_in_edition(TEXT_ARG_OR_NULL(0), TEXT_ARG_OR_NULL(1), NAME_ARG_OR_NULL(2));
	PG_RETURN_VOID();
}

PG_FUNCTION_INFO_V1(ebr_rebind_dependents_sql);
Datum
ebr_rebind_dependents_sql(PG_FUNCTION_ARGS)
{
	rebind_dependents(OID_ARG(0), OID_ARG(1), OID_ARG(2));
	PG_RETURN_VOID();
}

/* -------------------------------------------------------------------------------------------
 * Exported for the other C modules (ebr_common.h)
 * -----------------------------------------------------------------------------------------*/

Oid
ebr_find_in_layer(const char *layer, const char *cls, const char *name, const char *args)
{
	return find_in_layer(layer, cls, name, args);
}

bool
ebr_is_marker(Oid classid, Oid objid)
{
	return is_marker(classid, objid, false);
}

bool
ebr_is_dropped_marker(Oid classid, Oid objid)
{
	return is_marker(classid, objid, true);
}

bool
ebr_visible_version(const char *schema, const char *cls, const char *name, const char *args, List *editions,
					Oid *objid, char **edition)
{
	return visible_version(schema, cls, name, args, editions, objid, edition);
}

void
ebr_identity(Oid classid, Oid objid, const char **cls, char **name, char **args)
{
	Identity	id = identity(classid, objid);

	*cls = id.cls;
	*name = id.name;
	*args = id.args;
}

void
ebr_create_marker(const char *marker_id)
{
	create_marker(marker_id);
}

void
ebr_add_marker(const char *schema, const char *edition, Oid classid, Oid objid, const char *status, const char *message)
{
	add_marker(schema, edition, classid, objid, status, message);
}

char *
ebr_definition_sql(Oid classid, Oid objid, const char *target, const char *render_edition, bool replace)
{
	return definition_sql(classid, objid, target, render_edition, replace);
}

void
ebr_on_new_version(Oid classid, Oid objid)
{
	on_new_version(classid, objid);
}

bool
ebr_editionable_has(const char *schema, const char *type)
{
	return editionable_has(schema, type);
}

const char *
ebr_kind_type(const char *kind)
{
	return kind_type(kind);
}

/*
 * ALTER FUNCTION | PROCEDURE | VIEW | TYPE name EDITIONABLE | NONEDITIONABLE (R-09). Allowed only
 * while the object's schema is not enabled for editions (E02); ORA-38825 afterwards.
 */
PG_FUNCTION_INFO_V1(ebr_alter_editionable);
Datum
ebr_alter_editionable(PG_FUNCTION_ARGS)
{
	char	   *kind = TEXT_ARG_OR_NULL(0);
	char	   *name = TEXT_ARG_OR_NULL(1);
	bool		editionable = !PG_ARGISNULL(2) && PG_GETARG_BOOL(2);
	Oid			classid;
	Oid			objid;
	char	   *nsp;
	char	   *schema;
	char	   *edition;
	Identity	id;

	resolve(kind, name, &classid, &objid);
	nsp = ebr_obj_namespace(classid, objid);
	if (ebr_layer_info(nsp, &schema, &edition))
		ebr_raise("55000", "ORA-38825", NULL,
				  "the EDITIONABLE property of %s %s cannot be altered: schema %s is enabled for editions", S(kind), S(name), schema);
	ebr_check_object_command_owner(classid, objid);
	id = identity(classid, objid);
	ebr_registry_write_on();
	if (editionable)
		ebr_qexec("DELETE FROM ebr.noneditionable WHERE schema_name = $1::name AND object_class = $2 AND object_name = $3::name"
				  " AND argtypes = $4 AND table_name = ''", 4, nsp, id.cls, id.name, id.args);
	else
		ebr_qexec("INSERT INTO ebr.noneditionable (schema_name, object_class, object_kind, object_name, argtypes)"
				  " VALUES ($1, $2, $3, $4, $5) ON CONFLICT DO NOTHING", 5, nsp, id.cls,
				  upper_ascii(ebr_obj_kind(classid, objid)), id.name, id.args);
	ebr_registry_write_off();
	PG_RETURN_VOID();
}
