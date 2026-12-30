/*
 * ebr_ddl.c: the event trigger pipeline that gives native DDL its EBR behaviour, packaging
 * (restore, registry change notification), the row-level security helpers for registry writes,
 * lint, uninstall preparation and the helpers the hooks call. SQL-callable C functions declared in
 * src/90_event_triggers.sql, src/95_packaging.sql, src/96_security.sql and src/97_tools.sql.
 */
#include "postgres.h"

#include "access/htup_details.h"
#include "catalog/namespace.h"
#include "catalog/objectaddress.h"
#include "catalog/pg_class.h"
#include "catalog/pg_namespace.h"
#include "catalog/pg_proc.h"
#include "catalog/pg_trigger.h"
#include "catalog/pg_type.h"
#include "commands/event_trigger.h"
#include "commands/trigger.h"
#include "executor/spi.h"
#include "fmgr.h"
#include "funcapi.h"
#include "lib/stringinfo.h"
#include "miscadmin.h"
#include "parser/parse_type.h"
#include "nodes/parsenodes.h"
#include "tcop/cmdtag.h"
#include "utils/acl.h"
#include "utils/builtins.h"
#include "utils/fmgroids.h"
#include "utils/guc.h"
#include "utils/lsyscache.h"
#include "utils/syscache.h"
#include "utils/tuplestore.h"
#include "utils/rel.h"
#include "utils/regproc.h"

#include "ebr_common.h"

#define S(x) ((x) ? (x) : "")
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

static bool
streq(const char *a, const char *b)
{
	return a != NULL && b != NULL && strcmp(a, b) == 0;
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

static char *
regclass_text(Oid o)
{
	return OidIsValid(o) ? DatumGetCString(DirectFunctionCall1(regclassout, ObjectIdGetDatum(o))) : NULL;
}

static bool
pipeline_off(void)
{
	return IsBinaryUpgrade || ebr_in_internal() || !ebr_qbool("SELECT to_regclass('ebr.layer') IS NOT NULL", 0);
}

static List *
chain_tail(const char *edition)
{
	List	   *chain = edition ? ebr_chain(edition) : NIL;

	return list_length(chain) > 1 ? list_copy_tail(chain, 1) : NIL;
}

/* DROP statement for a marker row (object_class, object_kind, layer_schema, object_name, argtypes). */
static char *
marker_drop_sql(char **m)
{
	const char *what = streq(m[0], "rel") ? "VIEW" : streq(m[0], "type") ? "TYPE" : upper_ascii(m[1]);

	if (streq(m[0], "proc"))
		return psprintf("DROP %s %s.%s(%s)", what, qi(m[2]), qi(m[3]), S(m[4]));
	return psprintf("DROP %s %s.%s", what, qi(m[2]), qi(m[3]));
}

#define MARKER_COLS "object_class, object_kind, layer_schema, object_name, argtypes, marker_id::text"

/* -------------------------------------------------------------------------------------------
 * Event triggers
 * -----------------------------------------------------------------------------------------*/

#define LAYER_SNAPSHOT_SQL \
	"WITH ln AS (" \
	"  SELECT n.oid FROM ebr.layer l JOIN pg_catalog.pg_namespace n ON n.nspname = l.layer_schema" \
	"  WHERE l.layer_schema <> l.schema_name)" \
	" SELECT ',' || coalesce(string_agg(k, ','), '') || ','" \
	" FROM (" \
	"  SELECT 'p' || p.oid || '@' || p.pronamespace AS k FROM pg_catalog.pg_proc p WHERE p.pronamespace IN (SELECT oid FROM ln)" \
	"  UNION ALL SELECT 'c' || c.oid || '@' || c.relnamespace FROM pg_catalog.pg_class c WHERE c.relnamespace IN (SELECT oid FROM ln)" \
	"  UNION ALL SELECT 't' || t.oid || '@' || t.typnamespace FROM pg_catalog.pg_type t WHERE t.typnamespace IN (SELECT oid FROM ln)" \
	" ) s"

/* Snapshot of the objects in all child layers, as ",<class><oid>@<nspoid>," entries. */
PG_FUNCTION_INFO_V1(ebr_layer_snapshot);
Datum
ebr_layer_snapshot(PG_FUNCTION_ARGS)
{
	PG_RETURN_TEXT_P(cstring_to_text(S(ebr_qtext(LAYER_SNAPSHOT_SQL, 0))));
}

static const char *
class_letter(Oid classid)
{
	return classid == ProcedureRelationId ? "p" : classid == RelationRelationId ? "c" : classid == TypeRelationId ? "t" : "x";
}

PG_FUNCTION_INFO_V1(ebr_class_letter);
Datum
ebr_class_letter(PG_FUNCTION_ARGS)
{
	if (PG_ARGISNULL(0))
		PG_RETURN_TEXT_P(cstring_to_text("x"));
	PG_RETURN_TEXT_P(cstring_to_text(class_letter(PG_GETARG_OID(0))));
}

/* Remember which registry rows were genuine markers before a DROP removes
 * their comments and catalog entries.  The sql_drop fallback cannot read a
 * comment afterwards, so this snapshot is the missing proof of authenticity. */
static void
snapshot_drop_markers(void)
{
	StringInfoData ids;
	ListCell   *lc;

	initStringInfo(&ids);
	foreach(lc, ebr_qrows("SELECT object_class, objid::text FROM ebr.nonexistent WHERE objid IS NOT NULL", 0))
	{
		char	  **r = (char **) lfirst(lc);
		Oid			classid = strcmp(r[0], "proc") == 0 ? ProcedureRelationId :
			strcmp(r[0], "rel") == 0 ? RelationRelationId : TypeRelationId;
		Oid			objid = stroid(r[1]);

		if (OidIsValid(objid) && ebr_is_marker(classid, objid))
			appendStringInfo(&ids, "%s,", r[1]);
	}
	ebr_set_local("ebr._drop_markers", ids.data);
}

/* What a CREATE statement creates, as far as its name can collide with a marker. */
typedef struct CreatedObject
{
	bool		routine;		/* a function, procedure or aggregate; else a relation or a type */
	const char *schema;			/* as written, or NULL */
	const char *name;
	const char *args;			/* routines: argument types as in markers, or NULL when not known */
} CreatedObject;

static bool
created_name(CreatedObject *o, List *names)
{
	if (names == NIL)
		return false;
	o->name = strVal(llast(names));
	o->schema = list_length(names) > 1 ? strVal(list_nth(names, list_length(names) - 2)) : NULL;
	return true;
}

static bool
created_relation(CreatedObject *o, RangeVar *rv)
{
	if (rv == NULL)
		return false;
	o->name = rv->relname;
	o->schema = rv->schemaname;
	return true;
}

static bool
created_object(Node *stmt, CreatedObject *o)
{
	memset(o, 0, sizeof(*o));
	if (stmt == NULL)
		return false;
	switch (nodeTag(stmt))
	{
		case T_CreateFunctionStmt:
			{
				CreateFunctionStmt *f = (CreateFunctionStmt *) stmt;
				StringInfoData args;
				ListCell   *lc;
				bool		known = true;

				initStringInfo(&args);
				foreach(lc, f->parameters)
				{
					FunctionParameter *fp = (FunctionParameter *) lfirst(lc);
					Oid			type;

					if (fp->mode == FUNC_PARAM_OUT || fp->mode == FUNC_PARAM_TABLE)
						continue;
					type = LookupTypeNameOid(NULL, fp->argType, true);
					if (!OidIsValid(type))
						known = false;
					else
						appendStringInfo(&args, "%s%s", args.len > 0 ? ", " : "",
										 format_type_extended(type, -1, FORMAT_TYPE_ALLOW_INVALID | FORMAT_TYPE_FORCE_QUALIFY));
				}
				o->routine = true;
				o->args = known ? args.data : NULL;
				return created_name(o, f->funcname);
			}
		case T_DefineStmt:
			o->routine = ((DefineStmt *) stmt)->kind == OBJECT_AGGREGATE;
			return created_name(o, ((DefineStmt *) stmt)->defnames);
		case T_CompositeTypeStmt:
			return created_relation(o, ((CompositeTypeStmt *) stmt)->typevar);
		case T_CreateEnumStmt:
			return created_name(o, ((CreateEnumStmt *) stmt)->typeName);
		case T_CreateRangeStmt:
			return created_name(o, ((CreateRangeStmt *) stmt)->typeName);
		case T_CreateDomainStmt:
			return created_name(o, ((CreateDomainStmt *) stmt)->domainname);
		case T_ViewStmt:
			return created_relation(o, ((ViewStmt *) stmt)->view);
		case T_CreateStmt:
			return created_relation(o, ((CreateStmt *) stmt)->relation);
		case T_CreateForeignTableStmt:
			return created_relation(o, ((CreateForeignTableStmt *) stmt)->base.relation);
		case T_CreateTableAsStmt:
			return created_relation(o, ((CreateTableAsStmt *) stmt)->into->rel);
		case T_CreateSeqStmt:
			return created_relation(o, ((CreateSeqStmt *) stmt)->sequence);
		default:
			return false;
	}
}

/* Does the statement create an object that takes the place of this marker (MARKER_COLS)? */
static bool
replaces_marker(const CreatedObject *o, char **m)
{
	if (!streq(o->name, m[3]) || (o->schema != NULL && !streq(o->schema, m[2])))
		return false;
	if (streq(m[0], "proc"))
		return o->routine && (o->args == NULL || streq(o->args, m[4]));
	return !o->routine;
}

/*
 * A new view or SQL-standard routine that names an object dropped, or invalid, in the edition was
 * bound to the marker that covers it: the object does not exist here. Returns the marker row.
 */
static void
refuse_marker_dependency(Oid classid, Oid objid)
{
	char	  **m = ebr_qrow("WITH src(classid, objid) AS (SELECT $1::oid, $2::oid"
							 "  UNION ALL SELECT 'pg_rewrite'::regclass, oid FROM pg_catalog.pg_rewrite"
							 "   WHERE $1::oid = 'pg_class'::regclass AND ev_class = $2::oid)"
							 " SELECT m.object_class, m.object_kind, m.object_name, m.argtypes, m.edition_name, m.status"
							 " FROM src JOIN pg_catalog.pg_depend d ON d.classid = src.classid AND d.objid = src.objid AND d.deptype = 'n'"
							 " JOIN ebr.nonexistent m ON m.objid = d.refobjid AND ebr._class_oid(m.object_class) = d.refclassid"
							 " WHERE ebr._is_marker(d.refclassid, d.refobjid) ORDER BY m.marker_id LIMIT 1",
							 2, oidstr(classid), oidstr(objid));
	char	   *what;

	if (m == NULL)
		return;
	what = streq(m[0], "proc") ? psprintf("%s %s(%s)", m[1], m[2], S(m[3])) :
		psprintf("%s \"%s\"", streq(m[0], "rel") ? "relation" : "type", m[2]);
	if (streq(m[5], "invalid"))
		ebr_raise("55000", streq(m[0], "rel") ? "ORA-04063" : "PLS-00905", "Redefine it in this edition first.",
				  "%s is invalid in edition %s", what, m[4]);
	ebr_raise(streq(m[0], "rel") ? "42P01" : streq(m[0], "proc") ? "42883" : "42704",
			  streq(m[0], "rel") ? "ORA-00942" : "ORA-00904",
			  psprintf("It was dropped in edition %s.", m[4]), "%s does not exist", what);
}

void
ebr_refuse_marker_dependency(Oid classid, Oid objid)
{
	refuse_marker_dependency(classid, objid);
}

/*
 * ddl_command_start: remember the layer snapshot and, for CREATE, lift the current edition's
 * markers that the created object replaces (D-008); the ones the statement does not re-create are
 * put back at ddl_command_end. Other markers stay, so that a dropped object named in the statement
 * is not found in the parent edition instead.
 */
PG_FUNCTION_INFO_V1(ebr_on_ddl_start);
Datum
ebr_on_ddl_start(PG_FUNCTION_ARGS)
{
	EventTriggerData *trigdata;
	const char *tag;
	char	   *cur;
	CreatedObject created;
	StringInfoData lifted;
	ListCell   *lc;

	if (!CALLED_AS_EVENT_TRIGGER(fcinfo))
		elog(ERROR, "ebr._on_ddl_start: not called as an event trigger");
	trigdata = (EventTriggerData *) fcinfo->context;
	if (pipeline_off())
		PG_RETURN_NULL();
	ebr_set_local("ebr._snapshot", S(ebr_qtext(LAYER_SNAPSHOT_SQL, 0)));
	ebr_set_local("ebr._lifted", "");
	snapshot_drop_markers();
	tag = GetCommandTagName(trigdata->tag);
	if (strncmp(tag, "CREATE ", 7) != 0 || !created_object(trigdata->parsetree, &created))
		PG_RETURN_NULL();
	cur = ebr_current_edition();
	initStringInfo(&lifted);
	foreach(lc, ebr_qrows("SELECT " MARKER_COLS " FROM ebr.nonexistent WHERE edition_name = $1", 1, cur))
	{
		char	  **m = (char **) lfirst(lc);

		if (replaces_marker(&created, m))
		{
			ebr_set_internal(true);
			ebr_exec(marker_drop_sql(m), 0);
			ebr_set_internal(false);
			appendStringInfo(&lifted, "%s,", m[5]);
		}
	}
	ebr_set_local("ebr._lifted", lifted.data);
	PG_RETURN_NULL();
}

/* Put back lifted markers that the statement did not replace. */
static void
restore_lifted(void)
{
	const char *ids = ebr_private_get("ebr._lifted");
	char	   *list;
	ListCell   *lc;

	if (ids == NULL || ids[0] == '\0')
		return;
	list = pstrdup(ids);
	ebr_registry_write_on();
	ebr_set_local("ebr._lifted", "");
	foreach(lc, ebr_qrows("SELECT " MARKER_COLS " FROM ebr.nonexistent"
						  " WHERE marker_id::text = ANY (string_to_array(rtrim($1, ','), ','))", 1, list))
	{
		char	  **m = (char **) lfirst(lc);

		if (OidIsValid(ebr_find_in_layer(m[2], m[0], m[3], m[4])))
			ebr_qexec("DELETE FROM ebr.nonexistent WHERE marker_id = $1::integer", 1, m[5]);	/* re-created by the user */
		else
			ebr_create_marker(m[5]);
	}
	ebr_registry_write_off();
}

PG_FUNCTION_INFO_V1(ebr_restore_lifted);
Datum
ebr_restore_lifted(PG_FUNCTION_ARGS)
{
	restore_lifted();
	PG_RETURN_VOID();
}

/* Move a non-editioned object created in a child layer to its base schema (D-007). */
static void
relocate(Oid classid, Oid objid, const char *kind, const char *base)
{
	const char *what = NULL;
	char	   *name = NULL;
	char	   *stmt;

	if (streq(kind, "table") || streq(kind, "sequence") || streq(kind, "materialized view") ||
		streq(kind, "foreign table") || streq(kind, "view"))
	{
		what = streq(kind, "table") ? "TABLE" : streq(kind, "sequence") ? "SEQUENCE" :
			streq(kind, "materialized view") ? "MATERIALIZED VIEW" : streq(kind, "foreign table") ? "FOREIGN TABLE" : "VIEW";
		name = regclass_text(objid);
	}
	else if (streq(kind, "function") || streq(kind, "procedure") || streq(kind, "aggregate"))
	{
		what = streq(kind, "function") ? "FUNCTION" : streq(kind, "procedure") ? "PROCEDURE" : "AGGREGATE";
		name = DatumGetCString(DirectFunctionCall1(regprocedureout, ObjectIdGetDatum(objid)));
	}
	else if (streq(kind, "type"))
	{
		what = get_typtype(objid) == TYPTYPE_DOMAIN ? "DOMAIN" : "TYPE";
		name = DatumGetCString(DirectFunctionCall1(regtypeout, ObjectIdGetDatum(objid)));
	}
	stmt = what ? psprintf("ALTER %s %s SET SCHEMA %s", what, name, qi(base)) : NULL;
	(void) classid;
	ebr_set_internal(true);
	ebr_exec(stmt, 0);
	ebr_set_internal(false);
}

PG_FUNCTION_INFO_V1(ebr_relocate);
Datum
ebr_relocate(PG_FUNCTION_ARGS)
{
	relocate(OID_ARG(0), OID_ARG(1), PG_ARGISNULL(2) ? NULL : text_to_cstring(PG_GETARG_TEXT_PP(2)), NAME_ARG_OR_NULL(3));
	PG_RETURN_VOID();
}

static bool
kind_in(const char *kind, const char *const *list)
{
	for (; *list; list++)
		if (streq(kind, *list))
			return true;
	return false;
}

static const char *const EDITIONABLE_KINDS[] = {"view", "function", "procedure", "aggregate", "type", NULL};

/* ddl_command_end: place, police and register what the statement created or changed. */
PG_FUNCTION_INFO_V1(ebr_on_ddl_end);
Datum
ebr_on_ddl_end(PG_FUNCTION_ARGS)
{
	char	   *cur;
	char	   *snap;
	const char *s;
	const char *ne;
	bool		ne_on;
	ListCell   *lc;

	if (!CALLED_AS_EVENT_TRIGGER(fcinfo))
		elog(ERROR, "ebr._on_ddl_end: not called as an event trigger");
	if (pipeline_off())
		PG_RETURN_NULL();
	cur = ebr_current_edition();
	ne = ebr_private_get("ebr._noneditionable");
	ne_on = ne != NULL && strcmp(ne, "on") == 0;
	s = ebr_private_get("ebr._snapshot");
	snap = pstrdup(s ? s : ",");
	foreach(lc, ebr_qrows("SELECT classid::text, objid::text, command_tag, object_identity FROM pg_catalog.pg_event_trigger_ddl_commands()"
						  " WHERE NOT in_extension AND objid IS NOT NULL AND objid <> 0", 0))
	{
		char	  **r = (char **) lfirst(lc);
		Oid			classid = stroid(r[0]);
		Oid			objid = stroid(r[1]);
		const char *tag = r[2];
		const char *ident = r[3];
		const char *kind;
		char	   *nsp;
		char	   *key;
		bool		in_snap;
		bool		moved;
		bool		create;
		char	   *schema;
		char	   *edition;
		char	   *target;

		if (classid == TriggerRelationId)
		{
			(void) DirectFunctionCall2(ebr_on_trigger_ddl, CStringGetTextDatum(S(tag)), ObjectIdGetDatum(objid));
			continue;
		}
		kind = ebr_obj_kind(classid, objid);
		nsp = ebr_obj_namespace(classid, objid);
		if (tag != NULL && strncmp(tag, "CREATE ", 7) == 0 && classid != TypeRelationId)
			refuse_marker_dependency(classid, objid);
		/* ORA-38818 applies to non-editioned relations in any schema */
		if (streq(kind, "table") || streq(kind, "materialized view") || streq(kind, "foreign table") || streq(kind, "index"))
			(void) DirectFunctionCall1(ebr_check_noneditioned, ObjectIdGetDatum(objid));
		else if (streq(kind, "view") && !ebr_is_editioned(classid, objid))
			(void) DirectFunctionCall1(ebr_check_noneditioned, ObjectIdGetDatum(objid));	/* R-17: ORA-38818 */
		else if ((streq(kind, "function") || streq(kind, "procedure") || streq(kind, "aggregate")) && !ebr_is_editioned(classid, objid))
			(void) DirectFunctionCall1(ebr_check_noneditioned_proc, ObjectIdGetDatum(objid));	/* R-17: PLS-00754 */
		if (nsp == NULL)
			continue;
		key = psprintf("%s%u", class_letter(classid), objid);
		in_snap = strstr(snap, psprintf(",%s@", key)) != NULL;
		moved = in_snap && strstr(snap, psprintf(",%s@%u,", key, get_namespace_oid(nsp, true))) == NULL;
		create = tag != NULL && strncmp(tag, "CREATE ", 7) == 0;
		(void) ebr_layer_info(nsp, &schema, &edition);
		if (ne_on && create && kind_in(kind, EDITIONABLE_KINDS))
		{
			/* CREATE NONEDITIONABLE ... (R-09, D-033): register, keep in the base schema, apply the
			 * rules for non-editioned objects */
			const char *cls;
			char	   *name;
			char	   *args;

			ebr_identity(classid, objid, &cls, &name, &args);
			if (schema != NULL &&
				ebr_qbool("SELECT EXISTS (SELECT 1 FROM ebr.layer WHERE schema_name = $1::name AND layer_schema <> $2::name"
						  " AND ebr._find_in_layer(layer_schema, $3, $4::name, $5) IS NOT NULL)", 5, schema, nsp, cls, name, args))
				ebr_raise("42710", "ORA-00955", "Drop the editioned versions first, or use another name.",
						  "name \"%s\" is already used by an editioned %s", name, kind);
			ebr_registry_write_on();
			ebr_qexec("INSERT INTO ebr.noneditionable (schema_name, object_class, object_kind, object_name, argtypes)"
					  " VALUES ($1, $2, $3, $4, $5) ON CONFLICT DO NOTHING", 5,
					  schema ? schema : nsp, cls, upper_ascii(kind), name, args);
			ebr_registry_write_off();
			if (schema != NULL && strcmp(nsp, schema) != 0)
				relocate(classid, objid, kind, schema);
			if (streq(kind, "view"))
				(void) DirectFunctionCall1(ebr_check_noneditioned, ObjectIdGetDatum(objid));
			else if (streq(kind, "function") || streq(kind, "procedure") || streq(kind, "aggregate"))
				(void) DirectFunctionCall1(ebr_check_noneditioned_proc, ObjectIdGetDatum(objid));
			ebr_set_local("ebr._ne_done", "yes");
			continue;
		}
		if (moved)
			ebr_raise("55000", NULL, "Editioned objects stay in the edition where they were created.",
					  "cannot move %s out of its edition layer", S(ident));
		if (schema == NULL)
		{
			const char *ev = ebr_private_get("ebr.editioning_view");

			if (streq(kind, "view") && ev != NULL && strcmp(ev, "on") == 0)
				ebr_raise("42P17", "ORA-42314", NULL, "editioning view %s: schema is not enabled for editions", S(ident));
			continue;
		}
		target = ebr_layer_of(schema, cur);
		if (kind_in(kind, EDITIONABLE_KINDS) && ebr_editionable_has(schema, ebr_kind_type(kind)))
		{
			bool		is_new = strcmp(nsp, schema) != 0 && !in_snap;

			if (is_new)
			{
				const char *cls;
				char	   *name;
				char	   *args;

				/* a NONEDITIONABLE object is the same object in every edition (ORA-00955) */
				ebr_identity(classid, objid, &cls, &name, &args);
				if (ebr_is_noneditionable(schema, cls, name, args))
					ebr_raise("42710", "ORA-00955",
							  psprintf("It is the same object in every edition: replace it as %s.%s.", schema, name),
							  "name \"%s\" is already used by a NONEDITIONABLE %s", name, kind);
			}

			/* editioned object: only the current edition's layer may change (D-006) */
			if (target != NULL && strcmp(nsp, target) != 0)
				ebr_raise("55000", NULL,
						  ebr_list_has(ebr_chain(cur), edition)
						  ? psprintf("Use an unqualified name to create the %s in edition %s, or CALL ebr.actualize('%s', ...) first.", kind, cur, kind)
						  : "Switch to that edition with CALL ebr.set_edition(...).",
						  "cannot create or change %s %s from edition %s: it belongs to edition %s", kind, S(ident), cur, S(edition));
			if (is_new)
			{
				if (!create)
					ebr_raise("55000", NULL, NULL, "cannot move %s into edition %s", S(ident), cur);
				ebr_on_new_version(classid, objid);
			}
			if (streq(kind, "view"))
				(void) DirectFunctionCall2(ebr_on_view_ddl, ObjectIdGetDatum(objid), BoolGetDatum(create && !is_new));
			else if (streq(kind, "function") && create)
				(void) DirectFunctionCall1(ebr_repin_crossedition, ObjectIdGetDatum(objid));	/* CREATE OR REPLACE resets SET clauses */
		}
		else if (strcmp(nsp, schema) != 0)
		{
			static const char *const MOVABLE[] = {"table", "sequence", "materialized view", "foreign table", "view", "function",
			"procedure", "aggregate", "type", NULL};

			/* non-editioned object in a child layer: move it to the base schema (D-007) */
			if (streq(kind, "index") ||
				(streq(kind, "sequence") &&
				 ebr_qbool("SELECT EXISTS (SELECT 1 FROM pg_catalog.pg_depend WHERE classid = 'pg_class'::regclass AND objid = $1::oid"
						   " AND refclassid = 'pg_class'::regclass AND deptype IN ('a', 'i'))", 1, r[1])))
				continue;		/* moves with its table */
			else if (kind_in(kind, MOVABLE))
				relocate(classid, objid, kind, schema);
			else
				ebr_raise("0A000", NULL,
						  psprintf("Objects of this kind are not editioned; create it in the root edition or qualify it with schema %s.", schema),
						  "%s cannot be created in edition %s", S(ident), cur);
		}
	}
	restore_lifted();
	(void) DirectFunctionCall1(ebr_flush_plan_invalidations, (Datum) 0);
	PG_RETURN_NULL();
}

/* sql_drop: per-edition drop rules, NON-EXISTENT markers, registry clean-up. */
PG_FUNCTION_INFO_V1(ebr_on_sql_drop);
Datum
ebr_on_sql_drop(PG_FUNCTION_ARGS)
{
	char	   *cur;
	ListCell   *lc;

	if (!CALLED_AS_EVENT_TRIGGER(fcinfo))
		elog(ERROR, "ebr._on_sql_drop: not called as an event trigger");
	if (pipeline_off())
		PG_RETURN_NULL();
	if (ebr_qbool("SELECT EXISTS (SELECT 1 FROM pg_catalog.pg_event_trigger_dropped_objects() WHERE object_type = 'extension' AND object_name = 'pg_ebr')", 0))
		PG_RETURN_NULL();
	ebr_registry_write_on();
	cur = ebr_current_edition();
	/* A row trigger wrapper cannot survive unregistration of its view.  Drop
	 * those physical triggers before removing any registry rows they need. */
	foreach(lc, ebr_qlist("SELECT ev.view_oid::oid::text FROM ebr.editioning_view ev"
						  " JOIN pg_catalog.pg_event_trigger_dropped_objects() d"
						  " ON d.objid = ev.view_oid AND d.classid = 'pg_class'::regclass"
						  " WHERE d.object_type = 'view'", 0))
		ebr_drop_ev_triggers_for_view(stroid((char *) lfirst(lc)));
	/* cascaded drops of tables and trigger versions only clean the trigger registry */
	ebr_qexec("DELETE FROM ebr.trigger_version tv USING pg_catalog.pg_event_trigger_dropped_objects() d"
			  " WHERE (d.object_type = 'table' AND tv.table_oid = d.objid)"
			  "    OR (d.object_type = 'trigger' AND NOT d.original AND tv.trigger_oid = d.objid)", 0);
	/* views and markers removed by a cascade (for example ALTER TABLE ... DROP COLUMN ... CASCADE) */
	ebr_qexec("DELETE FROM ebr.editioning_view ev USING pg_catalog.pg_event_trigger_dropped_objects() d"
			  " WHERE d.object_type = 'view' AND ev.view_oid = d.objid", 0);
	ebr_qexec("DELETE FROM ebr.nonexistent m USING pg_catalog.pg_event_trigger_dropped_objects() d"
			  " WHERE NOT d.original AND m.objid = d.objid AND ebr._class_oid(m.object_class) = d.classid", 0);
	foreach(lc, ebr_qrows("SELECT classid::text, objid::text, object_type, schema_name, object_identity,"
						  " coalesce(object_name, address_names[array_length(address_names, 1)]),"
						  " CASE WHEN classid = 'pg_proc'::regclass"
						  "      THEN coalesce(array_to_string(ARRAY(SELECT ebr._format_type(x::regtype::oid) FROM unnest(address_args) x), ', '), '')"
						  "      ELSE '' END, object_name"
						  " FROM pg_catalog.pg_event_trigger_dropped_objects() WHERE original", 0))
	{
		char	  **r = (char **) lfirst(lc);
		Oid			classid = stroid(r[0]);
		Oid			objid = stroid(r[1]);
		const char *type = r[2];
		const char *ident = r[4];
		const char *kind;
		const char *cls;
		char	   *schema;
		char	   *edition;
		char	   *target;

		if (streq(type, "trigger"))
		{
			(void) DirectFunctionCall1(ebr_on_trigger_drop, ObjectIdGetDatum(objid));
			continue;
		}
		if (streq(type, "schema"))
		{
			if (ebr_qbool("SELECT EXISTS (SELECT 1 FROM ebr.layer WHERE layer_schema = $1::name AND layer_schema <> schema_name)", 1, r[7]))
				ebr_raise("55000", NULL, "Drop the edition instead: CALL ebr.drop_edition(...).", "schema %s is an edition layer", S(r[7]));
			ebr_qexec("DELETE FROM ebr.enabled_schema WHERE schema_name = $1::name", 1, r[7]);
			continue;
		}
		if (!(streq(type, "function") || streq(type, "procedure") || streq(type, "aggregate") || streq(type, "view") ||
			  streq(type, "type") || streq(type, "domain")))
			continue;
		cls = classid == ProcedureRelationId ? "proc" : classid == RelationRelationId ? "rel" : "type";
		if (ebr_is_noneditionable(r[3], cls, r[5], r[6]))
			continue;			/* one object for every edition: dropped from any edition */
		if (!ebr_layer_info(r[3], &schema, &edition))
			continue;
		kind = streq(type, "domain") ? "type" : type;
		if (!ebr_editionable_has(schema, ebr_kind_type(kind)))
			continue;
		if (ebr_is_dropped_marker(classid, objid))
			ebr_raise(streq(cls, "rel") ? "42P01" : streq(cls, "type") ? "42704" : "42883", "ORA-04043", NULL,
					  "%s %s does not exist", kind, S(ident));
		target = ebr_layer_of(schema, cur);
		if (streq(r[3], target))
		{
			if (strcmp(target, schema) != 0)
			{
				Oid			cv;
				char	   *cv_ed;

				if (ebr_visible_version(schema, cls, r[5], r[6], chain_tail(cur), &cv, &cv_ed))
					ebr_add_marker(schema, cur, classid, cv, "dropped", NULL);	/* Oracle E04: NON-EXISTENT */
			}
		}
		else if (ebr_list_has(ebr_chain(cur), edition))
			ebr_raise("55000", NULL, psprintf("To drop it in edition %s only: CALL ebr.drop_object('%s', ...).", cur, kind),
					  "cannot drop %s %s from edition %s: it is inherited from edition %s", kind, S(ident), cur, edition);
		else
			ebr_raise("55000", NULL, "Switch to that edition with CALL ebr.set_edition(...).",
					  "cannot drop %s %s from edition %s: it belongs to edition %s", kind, S(ident), cur, edition);
	}
	/*
	 * Objects dropped by CASCADE: the version of an ancestor must not show through in the edition
	 * they were dropped from either (R-14). From the root down, so that a marker also stands for
	 * the editions below. "normal" leaves out the row types that go with a view.
	 */
	foreach(lc, ebr_qrows("SELECT l.schema_name, l.edition_name, d.object_type,"
						  " CASE d.classid WHEN 'pg_proc'::regclass THEN 'proc' WHEN 'pg_class'::regclass THEN 'rel' ELSE 'type' END,"
						  " coalesce(d.object_name, d.address_names[array_length(d.address_names, 1)]),"
						  " CASE WHEN d.classid = 'pg_proc'::regclass"
						  "      THEN coalesce(array_to_string(ARRAY(SELECT ebr._format_type(x::regtype::oid) FROM unnest(d.address_args) x), ', '), '')"
						  "      ELSE '' END, d.classid::text"
						  " FROM pg_catalog.pg_event_trigger_dropped_objects() d JOIN ebr.layer l ON l.layer_schema = d.schema_name"
						  " WHERE NOT d.original AND d.normal AND l.layer_schema <> l.schema_name"
						  "   AND d.object_type IN ('function', 'procedure', 'aggregate', 'view', 'type', 'domain')"
						  " ORDER BY cardinality(ebr._chain(l.edition_name)), l.schema_name, 5, 6", 0))
	{
		char	  **r = (char **) lfirst(lc);
		const char *kind = streq(r[2], "domain") ? "type" : r[2];
		Oid			cv;
		char	   *cv_ed;

		if (ebr_editionable_has(r[0], ebr_kind_type(kind)) &&
			ebr_visible_version(r[0], r[3], r[4], r[5], chain_tail(r[1]), &cv, &cv_ed))
			ebr_add_marker(r[0], r[1], stroid(r[6]), cv, "dropped", NULL);
	}
	/* NONEDITIONABLE registry rows of dropped objects (directly or by cascade) */
	ebr_qexec("DELETE FROM ebr.noneditionable n USING pg_event_trigger_dropped_objects() d"
			  " WHERE (d.object_type = 'trigger' AND n.object_class = 'trigger' AND n.schema_name = d.address_names[1]"
			  "        AND n.table_name = d.address_names[2] AND n.object_name = d.address_names[3])"
			  "    OR (d.object_type IN ('function', 'procedure', 'aggregate') AND n.object_class = 'proc'"
			  "        AND n.schema_name = d.schema_name AND n.object_name = d.address_names[array_length(d.address_names, 1)]"
			  "        AND n.argtypes = coalesce(array_to_string(ARRAY(SELECT format_type(to_regtype(x), NULL) FROM unnest(d.address_args) x), ', '), ''))"
			  "    OR (d.object_type = 'view' AND n.object_class = 'rel' AND n.schema_name = d.schema_name AND n.object_name = d.object_name)"
			  "    OR (d.object_type IN ('type', 'domain') AND n.object_class = 'type' AND n.schema_name = d.schema_name AND n.object_name = d.object_name)"
			  "    OR (d.object_type = 'schema' AND n.schema_name = d.object_name)", 0);
	ebr_registry_write_off();
	(void) DirectFunctionCall1(ebr_flush_plan_invalidations, (Datum) 0);
	PG_RETURN_NULL();
}

/* -------------------------------------------------------------------------------------------
 * Packaging
 * -----------------------------------------------------------------------------------------*/

/* Recompute everything that is stored as an OID or derived from the registry. */
PG_FUNCTION_INFO_V1(ebr_after_restore);
Datum
ebr_after_restore(PG_FUNCTION_ARGS)
{
	char	  **c;
	ListCell   *lc;

	ebr_registry_write_on();
	ebr_qexec("UPDATE ebr.edition SET usable = false,"
			  " retired_at = (SELECT value::timestamptz FROM ebr.setting WHERE name = 'root_retired_at')"
			  " WHERE edition_name = 'ora$base' AND EXISTS (SELECT 1 FROM ebr.setting WHERE name = 'root_retired_at')", 0);
	ebr_qexec("UPDATE ebr.trigger_version tv SET trigger_oid = tg.oid"
			  " FROM pg_catalog.pg_trigger tg WHERE tg.tgrelid = tv.table_oid AND tg.tgname = tv.physical_name", 0);
	ebr_qexec("UPDATE ebr.trigger_version SET trigger_oid = NULL WHERE nonexistent", 0);
	foreach(lc, ebr_qrows("SELECT " MARKER_COLS " FROM ebr.nonexistent", 0))
	{
		char	  **m = (char **) lfirst(lc);

		ebr_qexec("UPDATE ebr.nonexistent SET objid = $1::oid WHERE marker_id = $2::integer", 2,
				  oidstr(ebr_find_in_layer(m[2], m[0], m[3], m[4])), m[5]);
	}
	(void) DirectFunctionCall1(ebr_apply_use_grants_sql, (Datum) 0);
	(void) DirectFunctionCall1(ebr_refresh_defaults_sql, (Datum) 0);
	ebr_registry_write_off();
	c = ebr_qrow("SELECT (SELECT count(*) FROM ebr.edition)::text, (SELECT count(*) FROM ebr.enabled_schema)::text,"
				 " (SELECT count(*) FROM ebr.trigger_version)::text, (SELECT count(*) FROM ebr.nonexistent)::text,"
				 " (SELECT count(*) FROM ebr.editioning_view)::text", 0);
	ereport(NOTICE, (errmsg_internal("pg_ebr: registry re-linked: %s editions, %s schemas, %s trigger versions, %s markers, %s editioning views",
									 c[0], c[1], c[2], c[3], c[4])));
	PG_RETURN_VOID();
}

/*
 * Every change to the tables the dispatch decision depends on touches ebr.registry_gen; the
 * resulting relcache invalidation reaches every backend, and the C cache reloads.
 */
PG_FUNCTION_INFO_V1(ebr_registry_changed);
Datum
ebr_registry_changed(PG_FUNCTION_ARGS)
{
	char	   *prev;
	TriggerData *td;
	Oid			registry;

	if (!CALLED_AS_TRIGGER(fcinfo))
		elog(ERROR, "ebr._registry_changed: not called as a trigger");
	td = (TriggerData *) fcinfo->context;
	registry = RelationGetRelid(td->tg_relation);
	{
		char	   *nsp = get_namespace_name(get_rel_namespace(registry));
		char	   *relname = get_rel_name(registry);
		bool		allowed = nsp != NULL && relname != NULL && strcmp(nsp, "ebr") == 0 &&
			(strcmp(relname, "edition") == 0 || strcmp(relname, "layer") == 0 ||
			 strcmp(relname, "enabled_schema") == 0 || strcmp(relname, "setting") == 0 ||
			 strcmp(relname, "use_grant") == 0 || strcmp(relname, "role_default") == 0 ||
			 strcmp(relname, "trigger_version") == 0 || strcmp(relname, "editioning_view") == 0 ||
			 strcmp(relname, "registry_gen") == 0);

		if (!allowed)
			ereport(ERROR,
					(errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
					 errmsg("ebr._registry_changed can only run on pg_ebr registry tables")));
	}
	prev = ebr_save_internal();
	ebr_set_internal(true);
	ebr_qexec("ALTER TABLE ebr.registry_gen SET (fillfactor = 100)", 0);
	ebr_restore_internal(prev);
	return PointerGetDatum(NULL);
}

/* -------------------------------------------------------------------------------------------
 * Row-level security helpers for registry writes (96_security.sql)
 * -----------------------------------------------------------------------------------------*/

PG_FUNCTION_INFO_V1(ebr_registry_write_trusted_sql);
Datum
ebr_registry_write_trusted_sql(PG_FUNCTION_ARGS)
{
	PG_RETURN_BOOL(ebr_registry_write_trusted());
}

PG_FUNCTION_INFO_V1(ebr_owns_relation);
Datum
ebr_owns_relation(PG_FUNCTION_ARGS)
{
	HeapTuple	tup;
	Oid			owner;

	if (PG_ARGISNULL(0))
		PG_RETURN_BOOL(false);
	tup = SearchSysCache1(RELOID, ObjectIdGetDatum(PG_GETARG_OID(0)));
	if (!HeapTupleIsValid(tup))
		PG_RETURN_BOOL(false);
	owner = ((Form_pg_class) GETSTRUCT(tup))->relowner;
	ReleaseSysCache(tup);
	PG_RETURN_BOOL(is_member_of_role(GetUserId(), owner));
}

PG_FUNCTION_INFO_V1(ebr_relation_gone);
Datum
ebr_relation_gone(PG_FUNCTION_ARGS)
{
	if (PG_ARGISNULL(0))
		PG_RETURN_BOOL(true);
	PG_RETURN_BOOL(!SearchSysCacheExists1(RELOID, ObjectIdGetDatum(PG_GETARG_OID(0))));
}

PG_FUNCTION_INFO_V1(ebr_can_create_in);
Datum
ebr_can_create_in(PG_FUNCTION_ARGS)
{
	Oid			nsp;

	if (PG_ARGISNULL(0))
		PG_RETURN_BOOL(false);
	nsp = get_namespace_oid(NameStr(*PG_GETARG_NAME(0)), true);
	if (!OidIsValid(nsp))
		PG_RETURN_BOOL(false);
	PG_RETURN_BOOL(object_aclcheck(NamespaceRelationId, nsp, GetUserId(), ACL_CREATE) == ACLCHECK_OK);
}

PG_FUNCTION_INFO_V1(ebr_schema_gone);
Datum
ebr_schema_gone(PG_FUNCTION_ARGS)
{
	if (PG_ARGISNULL(0))
		PG_RETURN_BOOL(true);
	PG_RETURN_BOOL(!OidIsValid(get_namespace_oid(NameStr(*PG_GETARG_NAME(0)), true)));
}

/* -------------------------------------------------------------------------------------------
 * Tools (97_tools.sql)
 * -----------------------------------------------------------------------------------------*/

/*
 * Code that silently bypasses editions: a late-bound body that names an editioned object with
 * its schema (L-01), or a function with its own search_path (R-02). Crossedition trigger
 * functions, which pg_ebr pins on purpose (R-27), are not reported.
 */
PG_FUNCTION_INFO_V1(ebr_lint);
Datum
ebr_lint(PG_FUNCTION_ARGS)
{
	ReturnSetInfo *rsinfo = (ReturnSetInfo *) fcinfo->resultinfo;
	ListCell   *lc;

	InitMaterializedSRF(fcinfo, 0);
	foreach(lc, ebr_qrows("WITH ed AS ("
						  "  SELECT DISTINCT owner, object_name FROM ebr.objects_ae"
						  "  WHERE edition_name IS NOT NULL AND object_type NOT IN ('TRIGGER', 'NON-EXISTENT')),"
						  " code AS ("
						  "  SELECT p.oid, p.oid::text AS object, p.prosrc, p.proconfig"
						  "  FROM pg_catalog.pg_proc p JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace JOIN pg_catalog.pg_language l ON l.oid = p.prolang"
						  "  WHERE n.nspname NOT IN ('pg_catalog', 'information_schema', 'ebr') AND l.lanname IN ('plpgsql', 'sql')"
						  "    AND p.prosqlbody IS NULL)"
						  " SELECT DISTINCT c.object, format('names %s.%s with its schema: that always resolves in the root edition layer (L-01)', e.owner, e.object_name)"
						  " FROM code c JOIN ed e ON c.prosrc ~* ($1 || e.owner || $2 || e.object_name || $3)"
						  " UNION"
						  " SELECT c.object, 'has its own search_path setting: it ignores the session edition (R-02)'"
						  " FROM code c"
						  " WHERE EXISTS (SELECT 1 FROM unnest(c.proconfig) x WHERE x LIKE 'search_path=%')"
						  "   AND NOT EXISTS (SELECT 1 FROM ebr.trigger_version tv JOIN pg_catalog.pg_trigger tg ON tg.oid = tv.trigger_oid"
						  "                   WHERE tv.kind <> 'regular' AND tg.tgfoid = c.oid)",
						  3, "(^|[^a-z0-9_$.\"])", "\\.", "($|[^a-z0-9_$])"))
	{
		char	  **r = (char **) lfirst(lc);
		Datum		values[2];
		bool		nulls[2] = {r[0] == NULL, r[1] == NULL};

		values[0] = r[0] ? CStringGetTextDatum(format_procedure(stroid(r[0]))) : (Datum) 0;
		values[1] = r[1] ? CStringGetTextDatum(r[1]) : (Datum) 0;
		tuplestore_putvalues(rsinfo->setResult, rsinfo->setDesc, values, nulls);
	}
	return (Datum) 0;
}

/*
 * Prepare DROP EXTENSION pg_ebr: keep the default edition's behaviour with plain PostgreSQL.
 * Each logical trigger visible in the default edition becomes a plain trigger under its own name;
 * other trigger versions, crossedition triggers, read-only guards and markers are removed.
 * Layer schemas, their objects and search_path defaults are kept.
 */
PG_FUNCTION_INFO_V1(ebr_prepare_uninstall);
Datum
ebr_prepare_uninstall(PG_FUNCTION_ARGS)
{
	char	   *def_ed = ebr_default_edition();
	char	   *chain = ebr_array_arg(ebr_chain(def_ed));
	ListCell   *lc;

	ebr_registry_write_on();
	ebr_set_internal(true);
	foreach(lc, ebr_qrows("SELECT table_oid::oid::text, trigger_name::text FROM (SELECT DISTINCT table_oid, trigger_name FROM ebr.trigger_version WHERE kind = 'regular') d", 0))
	{
		char	  **k = (char **) lfirst(lc);
		char	  **v = ebr_qrow("SELECT t.nonexistent::text, t.schema_name::text, t.trigger_oid::text, t.order_key FROM ebr.trigger_version t"
								 " JOIN unnest(" EBR_SPLIT("$3") ") WITH ORDINALITY c(ed, i) ON c.ed = t.edition_name"
								 " WHERE t.table_oid = $1::oid::regclass AND t.trigger_name = $2::name AND t.kind = 'regular'"
								 " ORDER BY c.i LIMIT 1", 3, k[0], k[1], chain);

		if (v != NULL && streq(v[0], "false"))
		{
			char	   *prev_path = ebr_push_path(def_ed, v[1]);
			/* an ordered trigger keeps its sort key as its name, so it keeps its firing order */
			char	   *def = ebr_qtext("SELECT regexp_replace(regexp_replace(ebr._versioned_triggerdef($1::oid, $2::name, 0), $3, ''), $4, '')",
										4, v[2], v[3] ? v[3] : k[1], " WHEN \\(ebr\\.trigger_fires\\(0\\)\\)", "ebr\\.trigger_fires\\(0\\) AND ");

			if (v[3] != NULL)
				ereport(NOTICE, (errmsg_internal("pg_ebr: trigger %s is kept as \"%s\" to keep its FOLLOWS / PRECEDES order", k[1], v[3])));

			ebr_exec(def, 0);
			ebr_pop_path(prev_path);
		}
	}
	foreach(lc, ebr_qrows("SELECT trigger_oid::text, physical_name::text, table_oid::oid::text, kind, trigger_name::text"
						  " FROM ebr.trigger_version WHERE NOT nonexistent", 0))
	{
		char	  **v = (char **) lfirst(lc);

		if (ebr_qbool("SELECT EXISTS (SELECT 1 FROM pg_catalog.pg_trigger WHERE oid = $1::oid)", 1, v[0]))
			ebr_exec(psprintf("DROP TRIGGER %s ON %s", qi(v[1]), regclass_text(stroid(v[2]))), 0);
		if (!streq(v[3], "regular"))
			ereport(NOTICE, (errmsg_internal("pg_ebr: %s crossedition trigger %s on %s removed", v[3], v[4], regclass_text(stroid(v[2])))));
	}
	foreach(lc, ebr_qlist("SELECT view_oid::oid::text FROM ebr.editioning_view WHERE read_only", 0))
	{
		Oid			view = (Oid) strtoul((char *) lfirst(lc), NULL, 10);

		(void) DirectFunctionCall2(ebr_set_read_only_trigger_sql,
								   ObjectIdGetDatum(view), BoolGetDatum(false));
	}
	foreach(lc, ebr_qrows("SELECT " MARKER_COLS " FROM ebr.nonexistent", 0))
	{
		char	  **m = (char **) lfirst(lc);

		if (OidIsValid(ebr_find_in_layer(m[2], m[0], m[3], m[4])))
			ebr_exec(marker_drop_sql(m), 0);
	}
	ebr_qexec("DELETE FROM ebr.trigger_version", 0);
	ebr_qexec("DELETE FROM ebr.nonexistent", 0);
	ebr_qexec("UPDATE ebr.editioning_view SET read_only = false", 0);
	ebr_registry_write_off();
	ebr_set_internal(false);
	ebr_set_uninstall_prepared(true);
	ereport(NOTICE, (errmsg_internal("pg_ebr: ready for DROP EXTENSION; the application keeps the behaviour of edition %s", def_ed)));
	PG_RETURN_VOID();
}

/* Oracle R-12: ALTER / COMMENT / GRANT / OWNER TO on an inherited object first gives the
 * current edition its own copy. Returns true when a copy was made. */
PG_FUNCTION_INFO_V1(ebr_actualize_if_inherited);
Datum
ebr_actualize_if_inherited(PG_FUNCTION_ARGS)
{
	Oid			classid = OID_ARG(0);
	Oid			objid = OID_ARG(1);
	char	   *cur = ebr_current_edition();
	char	   *schema;
	char	   *edition;
	char	   *nsp;
	char	   *target;

	if (!ebr_is_editioned(classid, objid) || ebr_is_marker(classid, objid))
		PG_RETURN_BOOL(false);
	nsp = ebr_obj_namespace(classid, objid);
	(void) ebr_layer_info(nsp, &schema, &edition);
	target = ebr_layer_of(schema, cur);
	if (streq(nsp, target) || !ebr_list_has(chain_tail(cur), edition))
		PG_RETURN_BOOL(false);
	/* The native statement runs after this hook and may already have lost its owner check on the
	 * inherited object.  Check before creating the copy, not after it has changed ownership. */
	ebr_check_object_command_owner(classid, objid);
	ebr_exec(ebr_definition_sql(classid, objid, target, edition, false), 0);
	ebr_reown_in_layer(classid, objid, target);
	PG_RETURN_BOOL(true);
}

/* A schema-qualified GRANT / REVOKE names one particular version; refuse it when that version
 * belongs to another edition than the session's. */
PG_FUNCTION_INFO_V1(ebr_guard_qualified_change);
Datum
ebr_guard_qualified_change(PG_FUNCTION_ARGS)
{
	Oid			classid = OID_ARG(0);
	Oid			objid = OID_ARG(1);
	char	   *cur = ebr_current_edition();
	char	   *schema;
	char	   *edition;

	if (!ebr_is_editioned(classid, objid))
		PG_RETURN_VOID();
	(void) ebr_layer_info(ebr_obj_namespace(classid, objid), &schema, &edition);
	if (!streq(edition, cur))
	{
		ObjectAddress addr;
		char	   *desc;

		ObjectAddressSet(addr, classid, objid);
		desc = getObjectDescription(&addr, true);
		ebr_raise("55000", NULL, "Name it without the schema to change the version of the current edition (it is actualized first).",
				  "cannot change privileges of %s from edition %s: it belongs to edition %s", S(desc), cur, S(edition));
	}
	PG_RETURN_VOID();
}

#define VISIBLE_TRIGGER_SQL \
	"SELECT t.* FROM ebr.trigger_version t" \
	" JOIN unnest(ebr._chain($3)) WITH ORDINALITY c(ed, i) ON c.ed = t.edition_name" \
	" WHERE t.table_oid = $1::oid::regclass AND t.trigger_name = $2::name AND (t.kind = 'regular' OR t.edition_name = $3)" \
	" ORDER BY c.i LIMIT 1"

/* The trigger version the current edition sees for (table, logical name), as a row of
 * ebr.trigger_version (NULL when there is none). */
PG_FUNCTION_INFO_V1(ebr_visible_trigger);
Datum
ebr_visible_trigger(PG_FUNCTION_ARGS)
{
	TupleDesc	tupdesc;
	char	  **row;
	int			ncols;

	if (PG_ARGISNULL(0) || PG_ARGISNULL(1))
		PG_RETURN_NULL();

	/* every column of the table, in table order, so the row follows the table's definition */
	row = ebr_qrow("SELECT v.*, (SELECT count(*) FROM pg_attribute WHERE attrelid = 'ebr.trigger_version'::regclass"
				   " AND attnum > 0 AND NOT attisdropped)::text FROM (" VISIBLE_TRIGGER_SQL ") v",
				   3, psprintf("%u", PG_GETARG_OID(0)), NameStr(*PG_GETARG_NAME(1)), ebr_current_edition());
	if (row == NULL)
		PG_RETURN_NULL();
	if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
		elog(ERROR, "pg_ebr: return type must be a row type");
	ncols = 0;
	for (int i = 0; i < tupdesc->natts; i++)
		if (!TupleDescAttr(tupdesc, i)->attisdropped)
			ncols++;
	if (row[ncols] == NULL || atoi(row[ncols]) != ncols)
		elog(ERROR, "pg_ebr: ebr._visible_trigger: %d result columns, ebr.trigger_version has %s", ncols, row[ncols] ? row[ncols] : "?");
	{
		/* values by attribute position: dropped columns take no value from the row */
		char	  **values = palloc0(sizeof(char *) * Max(tupdesc->natts, 1));

		for (int i = 0, k = 0; i < tupdesc->natts; i++)
			if (!TupleDescAttr(tupdesc, i)->attisdropped)
				values[i] = row[k++];
		PG_RETURN_DATUM(HeapTupleGetDatum(BuildTupleFromCStrings(TupleDescGetAttInMetadata(BlessTupleDesc(tupdesc)), values)));
	}
}

PG_FUNCTION_INFO_V1(ebr_is_registered_trigger);
Datum
ebr_is_registered_trigger(PG_FUNCTION_ARGS)
{
	if (PG_ARGISNULL(0) || PG_ARGISNULL(1))
		PG_RETURN_BOOL(false);
	PG_RETURN_BOOL(ebr_qbool("SELECT EXISTS (SELECT 1 FROM ebr.trigger_version WHERE table_oid = $1::oid::regclass AND trigger_name = $2::name)",
							 2, psprintf("%u", PG_GETARG_OID(0)), NameStr(*PG_GETARG_NAME(1))));
}

/* For ALTER TABLE ... ENABLE / DISABLE TRIGGER name: the physical trigger of the current edition,
 * actualizing an inherited regular version first (Oracle R-12, E06 6.5). */
PG_FUNCTION_INFO_V1(ebr_trigger_for_alter);
Datum
ebr_trigger_for_alter(PG_FUNCTION_ARGS)
{
	char	   *table;
	char	   *trigger;
	char	   *cur = ebr_current_edition();
	char	  **v;
	char	   *physical;
	Name		nm;

	if (PG_ARGISNULL(0) || PG_ARGISNULL(1))
		PG_RETURN_NULL();
	table = psprintf("%u", PG_GETARG_OID(0));
	trigger = pstrdup(NameStr(*PG_GETARG_NAME(1)));
	v = ebr_qrow("SELECT version_id::text, nonexistent::text, edition_name, physical_name::text FROM (" VISIBLE_TRIGGER_SQL ") v",
				 3, table, trigger, cur);
	if (v == NULL || v[0] == NULL || streq(v[1], "true"))
		PG_RETURN_NULL();
	physical = v[3];
	if (!streq(v[2], cur))
	{
		(void) DirectFunctionCall3(ebr_rebind_trigger_sql, Int32GetDatum(atoi(v[0])),
								   CStringGetTextDatum(cur), CStringGetTextDatum(v[2]));
		physical = ebr_qtext("SELECT physical_name::text FROM (" VISIBLE_TRIGGER_SQL ") v", 3, table, trigger, cur);
	}
	if (physical == NULL)
		PG_RETURN_NULL();
	nm = (Name) palloc0(NAMEDATALEN);
	namestrcpy(nm, physical);
	PG_RETURN_NAME(nm);
}

/*
 * For the post_parse_analyze hook: the version of an editioned object that the current edition
 * sees, for a reference that resolved to the root version in a base schema (Oracle R-10). The
 * same oid when nothing else applies; NULL when the object does not exist in the current edition.
 */
bool
ebr_lookup_visible_version(Oid classid, Oid objid, Oid *visible)
{
	char	   *nsp;
	char	   *schema;
	char	   *edition;
	const char *cls;
	char	   *name;
	char	   *args;
	Oid			vis;
	char	   *vis_ed;

	*visible = objid;
	if (!ebr_is_editioned(classid, objid))
		return true;
	nsp = ebr_obj_namespace(classid, objid);
	if (!ebr_layer_info(nsp, &schema, &edition) || !streq(nsp, schema))
		return true;			/* an explicit layer name is left alone */
	ebr_identity(classid, objid, &cls, &name, &args);
	if (!ebr_visible_version(schema, cls, name, args, ebr_chain(ebr_current_edition()), &vis, &vis_ed))
		return false;
	*visible = vis;
	return true;
}

PG_FUNCTION_INFO_V1(ebr_visible_version_oid);
Datum
ebr_visible_version_oid(PG_FUNCTION_ARGS)
{
	Oid			vis;

	if (PG_ARGISNULL(1) || !ebr_lookup_visible_version(OID_ARG(0), OID_ARG(1), &vis))
		PG_RETURN_NULL();
	PG_RETURN_OID(vis);
}

/* Does the current edition see trigger name on table (logical name, not dropped there)? */
bool
ebr_trigger_visible_here(Oid table, const char *trigger)
{
	return ebr_qbool("SELECT NOT v.nonexistent FROM (" VISIBLE_TRIGGER_SQL ") v",
					 3, psprintf("%u", table), trigger, ebr_current_edition());
}

/* Base schemas of editions-enabled schemas (where root versions live), for the hook's pre-check. */
PG_FUNCTION_INFO_V1(ebr_base_schema_oids);
Datum
ebr_base_schema_oids(PG_FUNCTION_ARGS)
{
	char	   *v = ebr_qtext("SELECT coalesce(array_agg(n.oid), '{}')::text FROM ebr.enabled_schema s"
							  " JOIN pg_catalog.pg_namespace n ON n.nspname = s.schema_name", 0);

	PG_RETURN_DATUM(OidInputFunctionCall(F_ARRAY_IN, v, OIDOID, -1));
}

/* CREATE NONEDITIONABLE FUNCTION | PROCEDURE | VIEW | TYPE | TRIGGER ... (R-09, D-033) */
PG_FUNCTION_INFO_V1(ebr_create_noneditionable);
Datum
ebr_create_noneditionable(PG_FUNCTION_ARGS)
{
	char	   *ddl = PG_ARGISNULL(0) ? NULL : text_to_cstring(PG_GETARG_TEXT_PP(0));
	const char *done;

	if (ddl == NULL || !ebr_qbool("SELECT $1 ~* $2", 2, ddl, "^\\s*create\\s"))
		ebr_raise("22023", NULL, NULL, "create_noneditionable expects a CREATE statement");
	ebr_set_local("ebr._noneditionable", "on");
	ebr_set_local("ebr._ne_done", "");
	ebr_exec(ddl, 0);
	ebr_set_local("ebr._noneditionable", "");
	done = ebr_private_get("ebr._ne_done");
	if (done == NULL || done[0] == '\0')
		ebr_raise("42809", NULL, "NONEDITIONABLE applies to functions, procedures, views, types and triggers.",
				  "the statement did not create a function, procedure, view, type or trigger");
	PG_RETURN_VOID();
}
