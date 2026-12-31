/*
 * ebr_triggers.c: editioned triggers (versions, physical names, dispatch conditions, per-edition
 * drop and enable, re-binding), crossedition trigger commands, and editioning views (validation,
 * registration, read-only mode, row triggers declared on them). SQL-callable C functions and
 * procedures declared in src/70_triggers.sql and src/80_editioning.sql.
 */
#include "postgres.h"

#include <ctype.h>

#include "access/htup_details.h"
#include "catalog/partition.h"
#include "catalog/pg_collation.h"
#include "catalog/pg_proc.h"
#include "commands/trigger.h"
#include "executor/spi.h"
#include "fmgr.h"
#include "lib/stringinfo.h"
#include "miscadmin.h"
#include "nodes/parsenodes.h"
#include "tcop/pquery.h"
#include "storage/lmgr.h"
#include "utils/acl.h"
#include "utils/array.h"
#include "utils/builtins.h"
#include "utils/fmgrprotos.h"
#include "utils/fmgroids.h"
#include "utils/formatting.h"
#include "utils/guc.h"
#include "utils/lsyscache.h"
#include "utils/rel.h"
#include "utils/regproc.h"

#include "ebr_common.h"


/* Regular expressions passed as parameters, so that SQL quoting does not get in the way. */
#define RE_CREATE_VIEW		"^\\s*create\\s+(or\\s+replace\\s+)?view\\s"
#define RE_CREATE_TRIGGER	"^\\s*create\\s+(or\\s+replace\\s+)?(constraint\\s+)?trigger\\s"

static char *
function_identity(Oid function)
{
	char	   *args = ebr_qtext("SELECT pg_get_function_identity_arguments($1::oid)", 1, oidstr(function));
	char	   *name = quote_qualified_identifier(get_namespace_name(get_func_namespace(function)),
											get_func_name(function));

	return psprintf("%s(%s)", name, S(args));
}

static void
internal_on(void)
{
	ebr_set_internal(true);
}

/* -------------------------------------------------------------------------------------------
 * Physical names and versioned definitions
 * -----------------------------------------------------------------------------------------*/

/* lpad(n::text, 4, '0'): pads, or keeps the first four characters */
static char *
lpad4(int n)
{
	char	   *s = psprintf("%d", n);
	int			len = strlen(s);

	if (len >= 4)
		return pnstrdup(s, 4);
	return psprintf("%.*s%s", 4 - len, "0000", s);
}

static char *
physical_trigger_name(const char *name, const char *edition, const char *kind)
{
	char	   *v;

	if (name == NULL || edition == NULL)
		return NULL;
	if (streq(kind, "regular"))
		v = psprintf("%s$%s", name, edition);
	else
	{
		char	   *id = ebr_qtext("SELECT edition_id::text FROM ebr.edition WHERE edition_name = $1", 1, edition);

		if (id == NULL)
			return NULL;
		if (streq(kind, "forward"))
			v = psprintf("~xf%s_%s$%s", lpad4(atoi(id)), name, edition);
		else
			v = psprintf("~xr%s_%s$%s", lpad4(9999 - atoi(id)), name, edition);
	}
	if (strlen(v) > 63)
		ebr_raise("42622", NULL, "Use a shorter trigger or edition name.", "trigger version name \"%s\" would exceed 63 bytes", v);
	return v;
}

/*
 * 1-based position of the first needle in s that is outside string constants, quoted identifiers
 * and parentheses, 0 when there is none.  The text comes from pg_get_triggerdef(): constants and
 * identifiers double their quote character, and the WHEN condition is the only parenthesized part
 * before EXECUTE FUNCTION.  A keyword of the definition that only appears in a name, in a constant
 * or inside the WHEN condition is therefore never taken for the keyword itself.
 */
static int
top_pos(const char *s, const char *needle)
{
	size_t		n = strlen(needle);
	int			depth = 0;

	for (const char *p = s; *p != '\0'; p++)
	{
		if (*p == '\'' || *p == '"')
		{
			char		q = *p;

			for (p++; *p != '\0'; p++)
			{
				if (*p != q)
					continue;
				if (p[1] != q)
					break;
				p++;
			}
			if (*p == '\0')
				return 0;
			continue;
		}
		if (depth == 0 && strncmp(p, needle, n) == 0)
			return (int) (p - s) + 1;
		if (*p == '(')
			depth++;
		else if (*p == ')' && depth > 0)
			depth--;
	}
	return 0;
}

/* Length of "ebr.trigger_fires(<digits>)" at s, or 0. */
static int
dispatch_call_len(const char *s)
{
	const char *p = s;

	if (strncmp(p, "ebr.trigger_fires(", 18) != 0)
		return 0;
	p += 18;
	if (!isdigit((unsigned char) *p))
		return 0;
	while (isdigit((unsigned char) *p))
		p++;
	if (*p != ')')
		return 0;
	return (int) (p - s) + 1;
}

/*
 * Turn the definition of physical trigger p_trigger into the definition of version p_version:
 * new physical name, dispatch condition added in front of any user WHEN condition.
 */
static char *
versioned_triggerdef(Oid trigger, const char *physical, const char *version)
{
	char	  **r = ebr_qrow("SELECT NULL, tg.tgname FROM pg_catalog.pg_trigger tg WHERE tg.oid = $1::oid", 1, oidstr(trigger));
	char	   *def, *name, *prefix, *rest, *tail;
	const char *head;
	int			each, exec, when;
	StringInfoData out;

	if (r == NULL || r[1] == NULL || physical == NULL)
		return NULL;
	def = ebr_render_trigger(trigger);
	if (def == NULL)
		return NULL;
	name = r[1];
	head = strncmp(def, "CREATE CONSTRAINT TRIGGER ", 26) == 0 ? "CREATE CONSTRAINT TRIGGER " : "CREATE TRIGGER ";
	prefix = psprintf("%s%s ", head, quote_identifier(name));
	if (strncmp(def, prefix, strlen(prefix)) != 0)
		ebr_raise("XX000", NULL, NULL, "unexpected trigger definition: %s", def);
	rest = def + strlen(prefix);
	each = top_pos(rest, " FOR EACH ");
	if (each == 0)
		ebr_raise("XX000", NULL, NULL, "unexpected trigger definition: %s", def);
	tail = pstrdup(rest + each - 1);
	exec = top_pos(tail, " EXECUTE FUNCTION ");
	when = top_pos(tail, " WHEN (");
	/*
	 * Drop any dispatch condition carried over from the version this one is copied from
	 * (pg_get_triggerdef prints the combined condition with an extra pair of parentheses, so the
	 * dispatch call is removed by itself rather than by matching the whole clause).
	 */
	if (when > 0 && when < exec && strstr(pnstrdup(tail + when - 1, exec - when), "ebr.trigger_fires(") != NULL)
	{
		const char *w = tail + when - 1;
		int			n = strncmp(w, " WHEN (", 7) == 0 ? dispatch_call_len(w + 7) : 0;

		if (n > 0 && strncmp(w + 7 + n, ") EXECUTE FUNCTION ", 19) == 0)
			/* ' WHEN (ebr.trigger_fires(N))' alone: remove the clause */
			tail = psprintf("%.*s%s", when - 1, tail, w + 7 + n + 1);
		else
		{
			/* first 'ebr.trigger_fires(N) AND ' */
			for (const char *p = strstr(tail, "ebr.trigger_fires("); p != NULL; p = strstr(p + 1, "ebr.trigger_fires("))
			{
				int			k = dispatch_call_len(p);

				if (k > 0 && strncmp(p + k, " AND ", 5) == 0)
				{
					tail = psprintf("%.*s%s", (int) (p - tail), tail, p + k + 5);
					break;
				}
			}
		}
		exec = top_pos(tail, " EXECUTE FUNCTION ");
		when = top_pos(tail, " WHEN (");
	}
	if (exec == 0)
		ebr_raise("XX000", NULL, NULL, "unexpected trigger definition: %s", def);
	initStringInfo(&out);
	appendStringInfo(&out, "%s%s %.*s", head, quote_identifier(physical), each - 1, rest);
	if (when > 0 && when < exec)
		appendStringInfo(&out, "%.*s WHEN (ebr.trigger_fires(%s) AND (%.*s))%s",
						 when - 1, tail, S(version), exec - when - 8, tail + when + 6, tail + exec - 1);
	else
		appendStringInfo(&out, "%.*s WHEN (ebr.trigger_fires(%s))%s", exec - 1, tail, S(version), tail + exec - 1);
	return out.data;
}

/* -------------------------------------------------------------------------------------------
 * Trigger versions
 * -----------------------------------------------------------------------------------------*/

/* Pin a crossedition trigger function to its edition.  The SQL entry point is
 * revoked; internal callers invoke the C routine directly with the caller's
 * privileges, so no definer-rights escalation is needed. */
static void
pin_crossedition_function(Oid function, const char *edition, const char *kind, const char *schema)
{
	Name		schema_name = (Name) palloc0(NAMEDATALEN);

	namestrcpy(schema_name, schema);
	(void) DirectFunctionCall4(ebr_pin_crossedition_function,
							   ObjectIdGetDatum(function), CStringGetTextDatum(edition),
							   CStringGetTextDatum(kind), NameGetDatum(schema_name));
}

/* The fmgr hook identifies a function, not a physical trigger.  A function
 * shared by different contexts would therefore get an ambiguous dispatch
 * context; reject that reuse when the new version is registered. */
static void
check_crossedition_function_context(Oid function, const char *edition, const char *kind, const char *schema,
									Oid table, const char *logical)
{
	/* Two sessions may attach the same function at the same time.  Wait for the
	 * other one, then look at what it committed. */
	LockDatabaseObject(ProcedureRelationId, function, 0, ShareUpdateExclusiveLock);

	/* Regular triggers may share a function with other regular triggers, but
	 * not with a crossedition trigger: the fmgr hook keys its context by
	 * function OID.  Conversely, a crossedition trigger cannot reuse a function
	 * already attached to a regular trigger. */
	if (streq(kind, "regular"))
	{
		if (ebr_qbool_latest("SELECT EXISTS (SELECT 1 FROM ebr.trigger_version tv"
							 " JOIN pg_catalog.pg_trigger tg ON tg.oid = tv.trigger_oid"
							 " WHERE tg.tgfoid = $1::oid AND tv.kind <> 'regular' AND NOT tv.nonexistent)",
						  1, oidstr(function)))
			ebr_raise("42710", NULL, "Use a distinct trigger function for each edition, direction and schema.",
					  "crossedition trigger function %s is already used in another context", function_identity(function));
		return;
	}
	if (ebr_qbool_latest("SELECT EXISTS (SELECT 1 FROM ebr.trigger_version tv"
					 " JOIN pg_catalog.pg_trigger tg ON tg.oid = tv.trigger_oid"
					 " WHERE tg.tgfoid = $1::oid AND NOT tv.nonexistent"
					 "   AND (tv.kind <> $2 OR tv.edition_name <> $3 OR tv.schema_name <> $4::name)"
					 "   AND NOT (tv.table_oid = $5::oid AND tv.trigger_name = $6::name AND tv.edition_name = $3))",
					 6, oidstr(function), kind, edition, schema, oidstr(table), logical))
		ebr_raise("42710", NULL, "Use a distinct trigger function for each edition, direction and schema.",
				  "crossedition trigger function %s is already used in another context", function_identity(function));
}

/*
 * FOLLOWS / PRECEDES (R-26, D-032). PostgreSQL fires triggers of one timing in name order, and
 * pg_ebr owns the physical names, so the order is encoded in them: the sort key of a trigger is
 * its logical name; a trigger that FOLLOWS others gets the greatest of their keys + "~" + its
 * name, one that PRECEDES others the smallest + "!" + its name. "~" sorts after and "!" before
 * the "$" that ends every key in a physical name. The requested ordering comes from
 * ebr.create_trigger / ebr.create_crossedition_trigger through two transaction-local settings.
 */
typedef struct Ordering
{
	char	   *key;			/* NULL: no ordering, the key is the logical name */
	const char *type;			/* FOLLOWS or PRECEDES */
	List	   *refs;
} Ordering;

static Ordering
trigger_ordering(const char *table, const char *logical, const char *edition, const char *kind)
{
	const char *f = ebr_private_get("ebr._trigger_follows");
	const char *p = ebr_private_get("ebr._trigger_precedes");
	bool		follows = f != NULL && f[0] != '\0';
	bool		precedes = p != NULL && p[0] != '\0';
	Ordering	o = {NULL, NULL, NIL};
	char	   *chain;
	char	   *best = NULL;
	ListCell   *lc;

	if (!follows && !precedes)
		return o;
	if (follows && precedes)
		ebr_raise("42601", NULL, NULL, "a trigger cannot have both FOLLOWS and PRECEDES");
	if (precedes && !streq(kind, "reverse"))
		ebr_raise("42601", "ORA-25025", "PRECEDES applies to reverse crossedition triggers only.", "cannot specify PRECEDES clause");
	if (follows && streq(kind, "reverse"))
		ebr_raise("42601", "ORA-25024", "Use PRECEDES to order reverse crossedition triggers.",
				  "cannot specify FOLLOWS for a REVERSE CROSSEDITION trigger");
	o.type = follows ? "FOLLOWS" : "PRECEDES";
	chain = ebr_array_arg(ebr_chain(edition));
	foreach(lc, ebr_path_entries(follows ? f : p))
	{
		char	   *target = ebr_path_ident((char *) lfirst(lc));
		char	  **t = ebr_qrow("SELECT t.kind, coalesce(t.order_key, t.trigger_name::text), t.nonexistent::text"
								 " FROM ebr.trigger_version t"
								 " JOIN unnest(" EBR_SPLIT("$3") ") WITH ORDINALITY c(ed, i) ON c.ed = t.edition_name"
								 " WHERE t.table_oid = $1::oid::regclass AND t.trigger_name = $2::name"
								 " ORDER BY c.i LIMIT 1", 3, table, target, chain);

		if (t == NULL || streq(t[2], "true"))
			ebr_raise("42704", "ORA-04080", NULL, "trigger \"%s\" does not exist in edition %s", target, edition);
		if (!streq(t[0], kind))
			ebr_raise("42809", "ORA-25022", "FOLLOWS and PRECEDES must name a trigger of the same kind (regular, forward or reverse).",
					  "cannot reference a trigger of a different type: %s is %s, %s is %s", target, t[0], logical, kind);
		if (best == NULL || (follows ? strcmp(t[1], best) > 0 : strcmp(t[1], best) < 0))
			best = t[1];
		o.refs = lappend(o.refs, target);
	}
	o.key = psprintf("%s%s%s", best, follows ? "~" : "!", logical);
	return o;
}

/*
 * ENABLE / DISABLE state of a trigger and, on a partitioned table, of its clones on the partitions,
 * which can each have their own. The trigger itself comes first, then the levels in order.
 */
List *
ebr_trigger_states(Oid trigger)
{
	return ebr_qrows("WITH RECURSIVE t(oid, rel, state, depth) AS ("
					 "  SELECT oid, tgrelid, tgenabled, 0 FROM pg_catalog.pg_trigger WHERE oid = $1::oid"
					 "  UNION ALL"
					 "  SELECT c.oid, c.tgrelid, c.tgenabled, t.depth + 1 FROM pg_catalog.pg_trigger c JOIN t ON c.tgparentid = t.oid)"
					 " SELECT rel::text, state::text FROM t ORDER BY depth, rel", 1, oidstr(trigger));
}

/* Give the states saved from another version to trigger name, just created, and to its clones. */
void
ebr_restore_trigger_states(List *states, const char *name)
{
	const char *top = "O";
	ListCell   *lc;

	foreach(lc, states)
	{
		char	  **r = (char **) lfirst(lc);
		bool		first = lc == list_head(states);

		if (streq(r[1], top))
			continue;
		/* without ONLY, the partitions follow */
		ebr_exec(psprintf("ALTER TABLE %s%s %s TRIGGER %s", first ? "" : "ONLY ", regclass_text(stroid(r[0])),
						  streq(r[1], "O") ? "ENABLE" : streq(r[1], "D") ? "DISABLE" :
						  streq(r[1], "R") ? "ENABLE REPLICA" : "ENABLE ALWAYS", qi(name)), 0);
		if (first)
			top = r[1];
	}
}

/*
 * The table that carries the versions of logical trigger name for relid: relid itself or, when it
 * is a partition, the partitioned table above it that has the trigger. InvalidOid when none.
 */
Oid
ebr_trigger_table(Oid relid, const char *name)
{
	List	   *rels = list_make1_oid(relid);
	ListCell   *lc;

	if (OidIsValid(relid) && get_rel_relispartition(relid))
		rels = list_concat(rels, get_partition_ancestors(relid));
	foreach(lc, rels)
		if (ebr_qbool("SELECT EXISTS (SELECT 1 FROM ebr.trigger_version WHERE table_oid = $1::oid::regclass AND trigger_name = $2::name)",
					  2, oidstr(lfirst_oid(lc)), name))
			return lfirst_oid(lc);
	return InvalidOid;
}

/* Make physical trigger p_trigger the p_kind version of its logical trigger in p_edition. */
static char *
version_trigger(Oid trigger, const char *edition, const char *kind, bool replace, const char *logical_arg)
{
	char	   *prev = ebr_save_internal();
	char	  **t = ebr_qrow("SELECT tg.tgname, tg.tgrelid::text, c.relname, c.relkind::text, n.nspname, tg.tgfoid::text"
							 " FROM pg_catalog.pg_trigger tg JOIN pg_catalog.pg_class c ON c.oid = tg.tgrelid JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace"
							 " WHERE tg.oid = $1::oid", 1, oidstr(trigger));
	char	   *tgname, *tgrelid, *relname, *relkind, *nspname, *tgfoid;
	List	   *states;
	const char *logical;
	char	  **existing;
	char	   *physical;
	char	   *id;
	char	   *def;
	char	   *table;
	Ordering	ord;

	if (t == NULL)
		elog(ERROR, "pg_ebr: trigger %u not found", trigger);
	/* Check ownership before publishing a new registry row.  Otherwise an
	 * invalidation can load the not-yet-authorized row and mask the intended
	 * permission error (or expose an ambiguous dispatch context). */
	if (!streq(kind, "regular") && !superuser() &&
		!ebr_qbool("SELECT pg_has_role($1::oid, p.proowner, 'MEMBER') FROM pg_catalog.pg_proc p WHERE p.oid = $2::oid",
				   2, oidstr(GetUserId()), oidstr((Oid) strtoul(t[5], NULL, 10))))
		ebr_raise("42501", NULL, NULL, "permission denied to pin this crossedition trigger function");
	tgname = t[0];
	tgrelid = t[1];
	relname = t[2];
	relkind = t[3];
	nspname = t[4];
	tgfoid = t[5];
	states = ebr_trigger_states(trigger);
	logical = logical_arg ? logical_arg : tgname;
	table = regclass_text((Oid) strtoul(tgrelid, NULL, 10));
	if (!streq(kind, "regular") && !(streq(relkind, "r") || streq(relkind, "p")))
		ebr_raise("42809", "ORA-42306", NULL, "crossedition triggers can only be defined on tables");
	ebr_registry_write_on();
	existing = ebr_qrow("SELECT nonexistent::text, physical_name FROM ebr.trigger_version"
						" WHERE table_oid = $1::oid::regclass AND trigger_name = $2::name AND edition_name = $3",
						3, tgrelid, logical, edition);
	check_crossedition_function_context((Oid) strtoul(tgfoid, NULL, 10), edition, kind, nspname,
									(Oid) strtoul(tgrelid, NULL, 10), logical);
	if (existing != NULL && streq(existing[0], "false"))
	{
		if (!replace)
			ebr_raise("42710", "ORA-04081", "Use CREATE OR REPLACE TRIGGER to redefine it in this edition.",
					  "trigger \"%s\" for relation \"%s\" already exists in edition %s", logical, relname, S(edition));
		internal_on();
		ebr_exec(psprintf("DROP TRIGGER %s ON %s", qi(existing[1]), table), 0);
		ebr_restore_internal(prev);
	}
	ord = trigger_ordering(tgrelid, logical, edition, kind);
	physical = physical_trigger_name(ord.key ? ord.key : logical, edition, kind);
	id = ebr_qtext("INSERT INTO ebr.trigger_version (table_oid, schema_name, table_name, trigger_name, edition_name, kind, physical_name,"
				   "  order_key, ordering, referenced)"
				   " VALUES ($1::oid::regclass, $2, $3, $4, $5, $6, $7, $8, $9, " EBR_SPLIT("$10") "::name[])"
				   " ON CONFLICT (table_oid, trigger_name, edition_name)"
				   " DO UPDATE SET kind = excluded.kind, physical_name = excluded.physical_name, nonexistent = false, ev_view_name = NULL,"
				   "  order_key = excluded.order_key, ordering = excluded.ordering, referenced = excluded.referenced"
				   " RETURNING version_id", 10, tgrelid, nspname, relname, logical, edition, kind, physical,
				   ord.key, ord.type, ord.refs ? ebr_array_arg(ord.refs) : NULL);
	def = versioned_triggerdef(trigger, physical, id);
	internal_on();
	ebr_exec(psprintf("DROP TRIGGER %s ON %s", qi(tgname), table), 0);
	ebr_exec(def, 0);
	ebr_restore_trigger_states(states, physical);
	ebr_restore_internal(prev);
	ebr_qexec("UPDATE ebr.trigger_version SET trigger_oid = (SELECT oid FROM pg_catalog.pg_trigger WHERE tgrelid = $1::oid AND tgname = $2::name)"
			  " WHERE version_id = $3::integer", 3, tgrelid, physical, id);
	if (!streq(kind, "regular"))
	{
		pin_crossedition_function((Oid) strtoul(tgfoid, NULL, 10), edition, kind, nspname);
	}
	ebr_registry_write_off();
	ebr_set_local("ebr._last_version", id);
	return id;
}

/* Is this table's schema enabled with editioned triggers? */
static bool
table_has_editioned_triggers(Oid table)
{
	return ebr_qbool("SELECT EXISTS (SELECT 1 FROM pg_catalog.pg_class c JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace"
					 " JOIN ebr.enabled_schema s ON s.schema_name = n.nspname"
					 " WHERE c.oid = $1::oid AND c.relkind IN ('r', 'p', 'f') AND 'trigger' = ANY (s.editionable_types))",
					 1, oidstr(table));
}

/* Is there a regular version of (table, trigger) visible from the parent of p_edition? */
static bool
ancestor_trigger_visible(const char *table, const char *trigger, const char *edition)
{
	List	   *chain = edition ? ebr_chain(edition) : NIL;

	return ebr_qbool("SELECT coalesce((SELECT NOT t.nonexistent FROM ebr.trigger_version t"
					 "  JOIN unnest(" EBR_SPLIT("$3") ") WITH ORDINALITY c(ed, i) ON c.ed = t.edition_name"
					 "  WHERE t.table_oid = $1::oid::regclass AND t.trigger_name = $2::name AND t.kind = 'regular'"
					 "  ORDER BY c.i LIMIT 1), false)",
					 3, table, trigger, ebr_array_arg(list_length(chain) > 1 ? list_copy_tail(chain, 1) : NIL));
}

/* After the physical trigger of a version is gone: leave a NON-EXISTENT version when an ancestor
 * version would otherwise show through (R-14), else forget it. */
static void
forget_version(const char *version)
{
	char	  **v = ebr_qrow("SELECT kind, table_oid::oid::text, trigger_name, edition_name FROM ebr.trigger_version"
							 " WHERE version_id = $1::integer", 1, version);

	ebr_registry_write_on();
	/* crossedition triggers always leave a NON-EXISTENT row (E12 step 12) */
	if (v != NULL && (!streq(v[0], "regular") || ancestor_trigger_visible(v[1], v[2], v[3])))
		ebr_qexec("UPDATE ebr.trigger_version SET nonexistent = true, physical_name = NULL, trigger_oid = NULL"
				  " WHERE version_id = $1::integer", 1, version);
	else
		ebr_qexec("DELETE FROM ebr.trigger_version WHERE version_id = $1::integer", 1, version);
	ebr_registry_write_off();
}

/* Rebind a trigger version so that it runs the new version of its function.
 * Copy it when p_edition is an ancestor; rebind in place when it is the
 * version's own edition. */
static void
rebind_trigger(const char *version, const char *edition, const char *render_edition)
{
	char	   *prev = ebr_save_internal();
	char	  **v = ebr_qrow("SELECT version_id::text, edition_name, physical_name, trigger_name, schema_name, table_name,"
							 " table_oid::oid::text, trigger_oid::text, ev_view_name::text, kind, order_key, ordering, referenced::text"
							 " FROM ebr.trigger_version WHERE version_id = $1::integer",
							 1, version);
	char	   *prev_path;
	char	   *id;
	char	   *physical;
	char	   *def;
	List	   *states;
	char	   *ev_name;
	char	   *kind;
	bool		in_place;

	if (v == NULL)
		elog(ERROR, "pg_ebr: trigger version %s not found", S(version));
	ev_name = v[8];
	kind = v[9];
	states = ebr_trigger_states(stroid(v[7]));
	ebr_registry_write_on();
	in_place = streq(v[1], edition);
	prev_path = ebr_push_path(render_edition, v[4]);
	if (in_place)
	{
		id = v[0];
		physical = v[2];
	}
	else
	{
		/* the copy keeps its FOLLOWS ordering */
		physical = physical_trigger_name(v[10] ? v[10] : v[3], edition, kind);
		id = ebr_qtext("INSERT INTO ebr.trigger_version (table_oid, schema_name, table_name, trigger_name, edition_name, kind, physical_name, ev_view_name,"
					   "  order_key, ordering, referenced)"
					   " VALUES ($1::oid::regclass, $2, $3, $4, $5, $6, $7, $8::name, $9, $10, $11::name[])"
					   " ON CONFLICT (table_oid, trigger_name, edition_name)"
					   " DO UPDATE SET kind = excluded.kind, physical_name = excluded.physical_name, nonexistent = false, ev_view_name = excluded.ev_view_name,"
					   "  order_key = excluded.order_key, ordering = excluded.ordering, referenced = excluded.referenced"
					   " RETURNING version_id", 11, v[6], v[4], v[5], v[3], edition, kind, physical, ev_name, v[10], v[11], v[12]);
	}
	def = versioned_triggerdef((Oid) strtoul(S(v[7]), NULL, 10), physical, id);
	ebr_pop_path(prev_path);
	internal_on();
	if (in_place)
		ebr_exec(psprintf("DROP TRIGGER %s ON %s", qi(v[2]), regclass_text((Oid) strtoul(v[6], NULL, 10))), 0);
	prev_path = ebr_push_path(edition, v[4]);
	ebr_exec(def, 0);
	ebr_pop_path(prev_path);
	ebr_restore_trigger_states(states, physical);
	ebr_restore_internal(prev);
	ebr_qexec("UPDATE ebr.trigger_version SET trigger_oid = (SELECT oid FROM pg_catalog.pg_trigger WHERE tgrelid = $1::oid AND tgname = $2::name)"
			  " WHERE version_id = $3::integer", 3, v[6], physical, id);
	ebr_registry_write_off();
}

/* The version of (table, trigger) the current edition sees: version_id, edition, physical name,
 * nonexistent. */
static char **
nearest_version(Oid table, const char *trigger, const char *cur)
{
	return ebr_qrow("SELECT t.version_id::text, t.edition_name, t.physical_name, t.nonexistent::text FROM ebr.trigger_version t"
					" JOIN unnest(ebr._chain($3)) WITH ORDINALITY c(ed, i) ON c.ed = t.edition_name"
					" WHERE t.table_oid = $1::oid::regclass AND t.trigger_name = $2::name AND (t.kind = 'regular' OR t.edition_name = $3)"
					" ORDER BY c.i LIMIT 1", 3, oidstr(table), trigger, cur);
}

PG_FUNCTION_INFO_V1(ebr_versioned_triggerdef_sql);
Datum
ebr_versioned_triggerdef_sql(PG_FUNCTION_ARGS)
{
	char	   *v = versioned_triggerdef(OID_ARG(0), NAME_ARG_OR_NULL(1),
										 PG_ARGISNULL(2) ? NULL : psprintf("%d", PG_GETARG_INT32(2)));

	if (v == NULL)
		PG_RETURN_NULL();
	PG_RETURN_TEXT_P(cstring_to_text(v));
}

/* Crossedition trigger bodies run in the trigger's edition (R-27).
 * Only the function owner (or a superuser) may change its global settings. */
PG_FUNCTION_INFO_V1(ebr_pin_crossedition_function);
Datum
ebr_pin_crossedition_function(PG_FUNCTION_ARGS)
{
	Oid			function = OID_ARG(0);
	char	   *edition = TEXT_ARG_OR_NULL(1);
	char	   *kind = TEXT_ARG_OR_NULL(2);
	char	   *schema = NAME_ARG_OR_NULL(3);
	Oid			caller = GetUserId();
	char	   *prev = ebr_save_internal();
	char	   *function_name;

	if (!superuser() &&
		!ebr_qbool("SELECT pg_has_role($1::oid, p.proowner, 'MEMBER') FROM pg_catalog.pg_proc p WHERE p.oid = $2::oid",
				   2, oidstr(caller), oidstr(function)))
		ebr_raise("42501", NULL, NULL, "permission denied to pin this crossedition trigger function");
	if (!ebr_qbool("SELECT EXISTS (SELECT 1 FROM ebr.trigger_version tv"
				   " JOIN pg_catalog.pg_trigger tg ON tg.oid = tv.trigger_oid"
				   " JOIN pg_catalog.pg_class c ON c.oid = tg.tgrelid"
				   " JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace"
				   " JOIN pg_catalog.pg_proc p ON p.oid = tg.tgfoid"
				   " WHERE tg.tgfoid = $1::oid AND tv.kind = $2 AND tv.edition_name = $3"
				   "   AND tv.schema_name = $4::name AND NOT tv.nonexistent"
				   "   AND tv.table_oid = tg.tgrelid AND tv.physical_name = tg.tgname"
				   "   AND n.nspname = tv.schema_name)",
				   4, oidstr(function), kind, edition, schema))
		ebr_raise("42501", NULL, NULL, "permission denied to pin this crossedition trigger function");
	function_name = function_identity(function);
	internal_on();
	ebr_exec(psprintf("ALTER FUNCTION %s SET search_path TO %s",
					   function_name, ebr_build_path(edition, schema, ebr_path_tail())), 0);
	ebr_restore_internal(prev);
	PG_RETURN_VOID();
}

/* Re-apply the crossedition pinning after CREATE OR REPLACE of a crossedition trigger function. */
PG_FUNCTION_INFO_V1(ebr_repin_crossedition);
Datum
ebr_repin_crossedition(PG_FUNCTION_ARGS)
{
	Oid			function = OID_ARG(0);
	ListCell   *lc;

	if (ebr_qbool("SELECT count(DISTINCT (tv.kind, tv.edition_name, tv.schema_name)) > 1"
				  " FROM ebr.trigger_version tv JOIN pg_catalog.pg_trigger tg ON tg.oid = tv.trigger_oid"
				  " WHERE tg.tgfoid = $1::oid AND tv.kind <> 'regular' AND NOT tv.nonexistent", 1, oidstr(function)))
		ebr_raise("55000", NULL, "Use a distinct trigger function for each edition, direction and schema.",
				  "crossedition trigger function %s has conflicting trigger contexts", function_identity(function));
	if (ebr_qbool("SELECT EXISTS (SELECT 1 FROM ebr.trigger_version tv"
					  " JOIN pg_catalog.pg_trigger tg ON tg.oid = tv.trigger_oid"
					  " WHERE tg.tgfoid = $1::oid AND tv.kind <> 'regular' AND NOT tv.nonexistent"
					  "   AND EXISTS (SELECT 1 FROM ebr.trigger_version rt"
					  "               JOIN pg_catalog.pg_trigger rgt ON rgt.oid = rt.trigger_oid"
					  "               WHERE rgt.tgfoid = tg.tgfoid AND rt.kind = 'regular' AND NOT rt.nonexistent))",
				  1, oidstr(function)))
		ebr_raise("55000", NULL, "Use a distinct trigger function for each edition, direction and schema.",
				  "crossedition trigger function %s has mixed regular and crossedition contexts", function_identity(function));
	foreach(lc, ebr_qrows("SELECT DISTINCT tv.edition_name, tv.kind, tv.schema_name::text"
						  " FROM ebr.trigger_version tv JOIN pg_catalog.pg_trigger tg ON tg.oid = tv.trigger_oid"
						  " WHERE tg.tgfoid = $1::oid AND tv.kind <> 'regular'", 1, oidstr(function)))
	{
		char	  **v = (char **) lfirst(lc);

		pin_crossedition_function(function, v[0], v[1], v[2]);
	}
	PG_RETURN_VOID();
}

PG_FUNCTION_INFO_V1(ebr_on_trigger_ddl);
Datum
ebr_on_trigger_ddl(PG_FUNCTION_ARGS)
{
	char	   *tag = TEXT_ARG_OR_NULL(0);
	Oid			trigger = OID_ARG(1);
	const char *k = ebr_private_get("ebr.crossedition_kind");
	const char *kind = (k != NULL && k[0] != '\0') ? k : "regular";
	char	  **t = ebr_qrow("SELECT tgname, tgrelid::text, tgisinternal::text, tgtype::text FROM pg_catalog.pg_trigger WHERE oid = $1::oid",
							 1, oidstr(trigger));
	bool		replace;

	kind = pstrdup(kind);
	/* CREATE NONEDITIONABLE TRIGGER (R-09, D-033): one plain trigger for every edition */
	{
		const char *ne = ebr_private_get("ebr._noneditionable");

		if (t != NULL && ne != NULL && strcmp(ne, "on") == 0 && streq(tag, "CREATE TRIGGER"))
		{
			ebr_registry_write_on();
			ebr_qexec("INSERT INTO ebr.noneditionable (schema_name, object_class, object_kind, object_name, table_name)"
					  " SELECT n.nspname, 'trigger', 'TRIGGER', tg.tgname, c.relname"
					  " FROM pg_trigger tg JOIN pg_class c ON c.oid = tg.tgrelid JOIN pg_namespace n ON n.oid = c.relnamespace"
					  " WHERE tg.oid = $1::oid ON CONFLICT DO NOTHING", 1, oidstr(trigger));
			ebr_registry_write_off();
			ebr_set_local("ebr._ne_done", "yes");
			PG_RETURN_VOID();
		}
	}
	if (t != NULL && (atoi(t[3]) & 64) != 0 &&
		ebr_qbool("SELECT EXISTS (SELECT 1 FROM ebr.editioning_view WHERE view_oid = $1::oid::regclass)", 1, t[1]))
		ebr_raise("42809", "ORA-25001", NULL, "INSTEAD OF triggers cannot be created on an editioning view");
	if (t == NULL || streq(t[2], "true") || !table_has_editioned_triggers((Oid) strtoul(t[1], NULL, 10)))
		PG_RETURN_VOID();
	if (ebr_qbool("SELECT EXISTS (SELECT 1 FROM ebr.trigger_version WHERE trigger_oid = $1::oid)", 1, oidstr(trigger)))
	{
		if (streq(tag, "ALTER TRIGGER"))
			ebr_raise("0A000", NULL, "Create the trigger under the new name and drop the old one.",
					  "trigger version %s cannot be renamed",
					  S(ebr_qtext("SELECT physical_name FROM ebr.trigger_version WHERE trigger_oid = $1::oid", 1, oidstr(trigger))));
		PG_RETURN_VOID();
	}
	if (streq(tag, "CREATE TRIGGER"))
	{
		replace = ebr_qbool("SELECT current_query() ~* ($1 || regexp_replace($2, $3, $4, 'g') || $5)", 5,
							"create\\s+or\\s+replace\\s+(constraint\\s+)?trigger\\s+\"?", t[0],
							"([^a-zA-Z0-9_])", "\\\\\\1", "\"?(\\s|$)");
		(void) version_trigger(trigger, ebr_current_edition(), kind, replace, NULL);
	}
	PG_RETURN_VOID();
}

PG_FUNCTION_INFO_V1(ebr_on_trigger_drop);
Datum
ebr_on_trigger_drop(PG_FUNCTION_ARGS)
{
	char	  **v = ebr_qrow("SELECT version_id::text, edition_name, physical_name, trigger_name, table_name"
							 " FROM ebr.trigger_version WHERE trigger_oid = $1::oid", 1, oidstr(OID_ARG(0)));
	char	   *cur;

	if (v == NULL)
		PG_RETURN_VOID();
	cur = ebr_current_edition();
	if (!streq(v[1], cur))
		ebr_raise("55000", NULL,
				  psprintf("To drop trigger %s in edition %s only: CALL ebr.drop_trigger(%s, %s).", S(v[3]), cur,
						   quote_literal_cstr(S(v[3])), quote_literal_cstr(S(v[4]))),
				  "cannot drop trigger version %s from edition %s: it belongs to edition %s", S(v[2]), cur, S(v[1]));
	forget_version(v[0]);
	PG_RETURN_VOID();
}

/* DROP TRIGGER name ON table, per edition (E06 6.4). */
PG_FUNCTION_INFO_V1(ebr_drop_trigger);
Datum
ebr_drop_trigger(PG_FUNCTION_ARGS)
{
	char	   *cur = ebr_current_edition();
	char	   *trigger = NAME_ARG_OR_NULL(0);
	Oid			table = OID_ARG(1);
	char	   *prev = ebr_save_internal();
	char	  **v = nearest_version(table, trigger, cur);

	if (v == NULL || streq(v[3], "true"))
		ebr_raise("42704", "ORA-04080", NULL, "trigger \"%s\" for table \"%s\" does not exist in edition %s",
				  S(trigger), S(regclass_text(table)), cur);
	ebr_registry_write_on();
	if (streq(v[1], cur))
	{
		internal_on();
		ebr_exec(psprintf("DROP TRIGGER %s ON %s", qi(v[2]), regclass_text(table)), 0);
		ebr_restore_internal(prev);
		forget_version(v[0]);
	}
	else
		ebr_qexec("INSERT INTO ebr.trigger_version (table_oid, schema_name, table_name, trigger_name, edition_name, kind, nonexistent)"
				  " SELECT table_oid, schema_name, table_name, trigger_name, $2, 'regular', true"
				  " FROM ebr.trigger_version WHERE version_id = $1::integer", 2, v[0], cur);
	ebr_registry_write_off();
	PG_RETURN_VOID();
}

/* ALTER TRIGGER name ENABLE | DISABLE, for the version the current edition sees. An inherited
 * version is actualized first, as Oracle does (R-12). */
PG_FUNCTION_INFO_V1(ebr_set_trigger_enabled);
Datum
ebr_set_trigger_enabled(PG_FUNCTION_ARGS)
{
	char	   *cur = ebr_current_edition();
	char	   *trigger = NAME_ARG_OR_NULL(0);
	Oid			table = OID_ARG(1);
	bool		enabled = !PG_ARGISNULL(2) && PG_GETARG_BOOL(2);
	char	   *prev = ebr_save_internal();
	Oid			owner = trigger ? ebr_trigger_table(table, trigger) : InvalidOid;	/* a parent of a partition */
	char	  **v = nearest_version(owner, trigger, cur);
	char	   *physical;

	if (v == NULL || streq(v[3], "true"))
		ebr_raise("42704", "ORA-04080", NULL, "trigger \"%s\" for table \"%s\" does not exist in edition %s",
				  S(trigger), S(regclass_text(table)), cur);
	physical = v[2];
	if (!streq(v[1], cur))
	{
		/* Oracle R-12 / E06 6.5: enabling or disabling an inherited trigger actualizes it */
		rebind_trigger(v[0], cur, v[1]);
		physical = ebr_qtext("SELECT physical_name FROM ebr.trigger_version"
							 " WHERE table_oid = $1::oid::regclass AND trigger_name = $2::name AND edition_name = $3",
							 3, oidstr(owner), trigger, cur);
	}
	internal_on();
	ebr_exec(psprintf("ALTER TABLE %s %s TRIGGER %s", regclass_text(table), enabled ? "ENABLE" : "DISABLE", qi(physical)), 0);
	ebr_restore_internal(prev);
	PG_RETURN_VOID();
}

PG_FUNCTION_INFO_V1(ebr_rebind_trigger_sql);
Datum
ebr_rebind_trigger_sql(PG_FUNCTION_ARGS)
{
	rebind_trigger(PG_ARGISNULL(0) ? NULL : psprintf("%d", PG_GETARG_INT32(0)), TEXT_ARG_OR_NULL(1), TEXT_ARG_OR_NULL(2));
	PG_RETURN_VOID();
}

/* Existing triggers of a newly enabled schema become root versions. */
PG_FUNCTION_INFO_V1(ebr_after_enable);
Datum
ebr_after_enable(PG_FUNCTION_ARGS)
{
	char	   *schema = NAME_ARG_OR_NULL(0);
	char	   *root = ebr_qtext("SELECT edition_name FROM ebr.layer WHERE schema_name = $1::name AND layer_schema = $1::name", 1, schema);
	ListCell   *lc;

	if (!ebr_qbool("SELECT 'trigger' = ANY (editionable_types) FROM ebr.enabled_schema WHERE schema_name = $1::name", 1, schema))
		PG_RETURN_VOID();
	foreach(lc, ebr_qlist("SELECT tg.oid::text FROM pg_catalog.pg_trigger tg JOIN pg_catalog.pg_class c ON c.oid = tg.tgrelid"
						  " WHERE c.relnamespace = $1::text::regnamespace AND c.relkind IN ('r', 'p', 'f') AND NOT tg.tgisinternal"
						  "   AND tg.tgparentid = 0"	/* PostgreSQL clones the trigger of a partitioned table itself */
						  "   AND NOT EXISTS (SELECT 1 FROM ebr.noneditionable ne WHERE ne.object_class = 'trigger'"
						  "                   AND ne.schema_name = $1::name AND ne.table_name = c.relname AND ne.object_name = tg.tgname)"
						  " ORDER BY tg.oid", 1, schema))
		(void) version_trigger((Oid) strtoul((char *) lfirst(lc), NULL, 10), root, "regular", false, NULL);
	PG_RETURN_VOID();
}

PG_FUNCTION_INFO_V1(ebr_before_drop_edition);
Datum
ebr_before_drop_edition(PG_FUNCTION_ARGS)
{
	char	   *edition = TEXT_ARG_OR_NULL(0);
	char	   *prev = ebr_save_internal();
	ListCell   *lc;

	ebr_registry_write_on();
	internal_on();
	foreach(lc, ebr_qrows("SELECT tv.physical_name, tv.table_oid::text FROM ebr.trigger_version tv"
						  " JOIN pg_catalog.pg_trigger tg ON tg.oid = tv.trigger_oid WHERE tv.edition_name = $1", 1, edition))
	{
		char	  **v = (char **) lfirst(lc);

		ebr_exec(psprintf("DROP TRIGGER %s ON %s", qi(v[0]), v[1]), 0);
	}
	ebr_restore_internal(prev);
	ebr_qexec("DELETE FROM ebr.trigger_version WHERE edition_name = $1", 1, edition);
	ebr_registry_write_off();
	PG_RETURN_VOID();
}

/* -------------------------------------------------------------------------------------------
 * Editioning views
 * -----------------------------------------------------------------------------------------*/

/* Check that view p_view is a pure projection of one table of its own schema (E08 rules). */
static Oid
validate_editioning_view(Oid view)
{
	char	   *v = oidstr(view);
	char	   *rule = ebr_qtext("SELECT oid::text FROM pg_catalog.pg_rewrite WHERE ev_class = $1::oid AND rulename = '_RETURN'", 1, v);
	char	   *def = ebr_qtext("SELECT regexp_replace(pg_get_viewdef($1::oid), $2, ' ', 'g')", 2, v, "\\s+");
	char	   *name = regclass_text(view);
	char	   *schema;
	char	   *edition;
	List	   *tables;
	char	   *table;
	char	   *other;

	(void) ebr_layer_info(ebr_obj_namespace(RelationRelationId, view), &schema, &edition);
	if (schema == NULL)
		ebr_raise("42P17", "ORA-42314", NULL, "editioning view %s: schema is not enabled for editions", name);
	if (ebr_qbool("SELECT EXISTS (SELECT 1 FROM pg_catalog.pg_depend WHERE classid = 'pg_rewrite'::regclass AND objid = $1::oid"
				  " AND deptype = 'n' AND refclassid <> 'pg_class'::regclass)", 1, rule))
		ebr_raise("42P17", "ORA-42307", NULL, "editioning view %s: columns may only refer to base table columns", name);
	tables = ebr_qlist("SELECT DISTINCT refobjid::text FROM pg_catalog.pg_depend"
					   " WHERE classid = 'pg_rewrite'::regclass AND objid = $1::oid AND deptype = 'n'"
					   "   AND refclassid = 'pg_class'::regclass AND refobjid <> $2::oid", 2, rule, v);
	if (list_length(tables) != 1)
		ebr_raise("42P17", "ORA-42307", NULL, "editioning view %s must be a projection of exactly one table", name);
	table = (char *) linitial(tables);
	if (!ebr_qbool("SELECT relkind IN ('r', 'p') FROM pg_catalog.pg_class WHERE oid = $1::oid", 1, table))
		ebr_raise("42P17", "ORA-01702", NULL, "editioning view %s: %s must be a table", name,
				  regclass_text((Oid) strtoul(table, NULL, 10)));
	if (!ebr_qbool("SELECT relnamespace::regnamespace::name = $2::name FROM pg_catalog.pg_class WHERE oid = $1::oid", 2, table, schema))
		ebr_raise("42P17", "ORA-42304", NULL, "editioning view %s: base table and view must belong to the same schema", name);
	/* a projection: SELECT <columns> FROM <table> [alias], nothing else */
	if (ebr_qbool("SELECT d ~* $2 OR d ~* $3"
				  "  OR substr(d, length(d) - position(reverse(' FROM ') IN reverse(d)) - 4) !~ $4"
				  "  OR EXISTS (SELECT 1 FROM pg_catalog.pg_class WHERE oid = $5::oid AND array_to_string(reloptions, ',') LIKE '%check_option%')"
				  " FROM (SELECT $1 AS d) x", 5, def,
				  "(^| )(WHERE|GROUP BY|HAVING|ORDER BY|LIMIT|OFFSET|FETCH|UNION|INTERSECT|EXCEPT|WINDOW)( |$)",
				  "^ ?SELECT DISTINCT", "^ FROM [A-Za-z0-9_$.\"]+( [A-Za-z0-9_$\"]+)?;?$", v))
		ebr_raise("42P17", "ORA-03048", NULL,
				  "editioning view %s must be a plain projection of its table (no WHERE, DISTINCT, JOIN, grouping, set operation or CHECK OPTION)", name);
	if (ebr_qbool("SELECT EXISTS (SELECT 1 FROM pg_catalog.pg_attribute WHERE attrelid = $1::oid AND attnum > 0 AND NOT attisdropped"
				  " AND NOT pg_column_is_updatable($1::oid::regclass, attnum, false))", 1, v))
		ebr_raise("42P17", "ORA-42307", NULL, "editioning view %s: columns may only refer to base table columns", name);
	if (!ebr_qbool("SELECT (SELECT count(*) FROM pg_catalog.pg_attribute WHERE attrelid = $1::oid AND attnum > 0 AND NOT attisdropped)"
				   " = (SELECT count(DISTINCT refobjsubid) FROM pg_catalog.pg_depend"
				   "    WHERE classid = 'pg_rewrite'::regclass AND objid = $2::oid AND refobjid = $3::oid AND refobjsubid > 0)",
				   3, v, rule, table))
		ebr_raise("42P17", "ORA-42303", NULL, "editioning view %s: duplicate column reference", name);
	other = ebr_qtext("SELECT view_oid::oid::text FROM ebr.editioning_view"
					  " WHERE table_oid = $1::oid::regclass AND edition_name = $2 AND view_oid <> $3::oid::regclass",
					  3, table, edition, v);
	if (other != NULL)
		ebr_raise("42P17", "ORA-42300", NULL, "an editioning view (%s) is already defined on this table in edition %s",
				  regclass_text((Oid) strtoul(other, NULL, 10)), edition);
	return (Oid) strtoul(table, NULL, 10);
}

/* The read-only mode is an INSTEAD OF trigger that refuses DML (ORA-42399). */
static void
set_read_only_trigger(Oid view, bool on)
{
	char	   *prev = ebr_save_internal();
	char	   *name = regclass_text(view);

	internal_on();
	if (ebr_qbool("SELECT EXISTS (SELECT 1 FROM pg_catalog.pg_trigger WHERE tgrelid = $1::oid AND tgname = 'ebr_read_only')", 1, oidstr(view)))
		ebr_exec(psprintf("DROP TRIGGER ebr_read_only ON %s", name), 0);
	if (on)
		ebr_exec(psprintf("CREATE TRIGGER ebr_read_only INSTEAD OF INSERT OR UPDATE OR DELETE ON %s FOR EACH ROW EXECUTE FUNCTION ebr._read_only_view()", name), 0);
	ebr_restore_internal(prev);
}

static void
sync_ev_view_name(Oid view)
{
	/* Keep the name used by row-trigger dispatch in sync with the view's
	 * current identity, including ALTER VIEW ... RENAME. */
	ebr_qexec("WITH ev AS (UPDATE ebr.editioning_view"
			  " SET view_name = (SELECT relname FROM pg_catalog.pg_class WHERE oid = $1::oid)"
			  " WHERE view_oid = $1::oid RETURNING table_oid, edition_name, view_name)"
			  " UPDATE ebr.trigger_version tv SET ev_view_name = ev.view_name FROM ev"
			  " WHERE tv.table_oid = ev.table_oid AND tv.edition_name = ev.edition_name"
			  "   AND tv.ev_view_name IS NOT NULL", 1, oidstr(view));
}

/* Remove row triggers whose editioning view is being unregistered.  Their
 * wrapper cannot survive as an ordinary trigger: the view's column mapping and
 * TG metadata no longer exist.  Drop the physical triggers and their registry
 * rows explicitly instead of leaving a broken wrapper behind. */
void
ebr_drop_ev_triggers_for_view(Oid view)
{
	List	   *rows = ebr_qrows("SELECT tv.version_id::text, tv.physical_name, tv.table_oid::oid::text, tv.trigger_oid::text,"
								 " tv.trigger_name, ev.view_name"
								 " FROM ebr.trigger_version tv JOIN ebr.editioning_view ev"
								 " ON ev.table_oid = tv.table_oid AND ev.edition_name = tv.edition_name"
								 " WHERE ev.view_oid = $1::oid AND tv.ev_view_name IS NOT NULL", 1, oidstr(view));
	ListCell   *lc;
	char	   *prev = ebr_save_internal();

	ebr_registry_write_on();
	foreach(lc, rows)
	{
		char	  **r = (char **) lfirst(lc);
		Oid			table = (Oid) strtoul(r[2], NULL, 10);
		Oid			trigger = r[3] != NULL ? (Oid) strtoul(r[3], NULL, 10) : InvalidOid;
		char	   *nsp = OidIsValid(table) ? get_namespace_name(get_rel_namespace(table)) : NULL;
		char	   *relname = OidIsValid(table) ? get_rel_name(table) : NULL;

		if (nsp != NULL && relname != NULL && OidIsValid(trigger) &&
			ebr_qbool("SELECT EXISTS (SELECT 1 FROM pg_catalog.pg_trigger WHERE oid = $1::oid)", 1, oidstr(trigger)))
		{
			ebr_set_internal(true);
			ebr_exec(psprintf("DROP TRIGGER %s ON %s", qi(r[1]),
							  quote_qualified_identifier(nsp, relname)), 0);
			ebr_restore_internal(prev);
			ereport(NOTICE, (errmsg_internal("pg_ebr: row trigger %s on editioning view %s removed", S(r[4]), S(r[5]))));
		}
		ebr_qexec("DELETE FROM ebr.trigger_version WHERE version_id = $1::integer", 1, r[0]);
	}
	ebr_registry_write_off();
}

static void
register_editioning_view(Oid view, bool read_only)
{
	Oid			table = validate_editioning_view(view);
	char	   *schema;
	char	   *edition;

	(void) ebr_layer_info(ebr_obj_namespace(RelationRelationId, view), &schema, &edition);
	ebr_registry_write_on();
	ebr_qexec("INSERT INTO ebr.editioning_view (view_oid, schema_name, view_name, table_oid, edition_name, read_only)"
			  " VALUES ($1::oid::regclass, $2, (SELECT relname FROM pg_catalog.pg_class WHERE oid = $1::oid), $3::oid::regclass, $4, $5::boolean)"
			  " ON CONFLICT (view_oid) DO UPDATE SET table_oid = excluded.table_oid, view_name = excluded.view_name",
			  5, oidstr(view), schema, oidstr(table), edition, read_only ? "true" : "false");
	if (read_only)
		set_read_only_trigger(view, true);
	sync_ev_view_name(view);
	ebr_registry_write_off();
}

PG_FUNCTION_INFO_V1(ebr_register_editioning_view_sql);
Datum
ebr_register_editioning_view_sql(PG_FUNCTION_ARGS)
{
	register_editioning_view(OID_ARG(0), !PG_ARGISNULL(1) && PG_GETARG_BOOL(1));
	PG_RETURN_VOID();
}

/* CREATE [OR REPLACE] EDITIONING VIEW name AS SELECT ... FROM table */
PG_FUNCTION_INFO_V1(ebr_create_editioning_view);
Datum
ebr_create_editioning_view(PG_FUNCTION_ARGS)
{
	char	   *ddl = TEXT_ARG_OR_NULL(0);
	const char *done;

	if (ddl != NULL && !ebr_qbool("SELECT $1 ~* $2", 2, ddl, RE_CREATE_VIEW))
		ebr_raise("22023", NULL, NULL, "create_editioning_view expects a CREATE [OR REPLACE] VIEW statement");
	ebr_set_local("ebr.editioning_view", "on");
	ebr_set_local("ebr._ev_done", "");
	ebr_exec(ddl, 0);
	ebr_set_local("ebr.editioning_view", "");
	done = ebr_private_get("ebr._ev_done");
	if (done != NULL && done[0] == '\0')
		ebr_raise("42P17", "ORA-42314", NULL, "the statement did not create an editioning view in an edition layer");
	PG_RETURN_VOID();
}

PG_FUNCTION_INFO_V1(ebr_read_only_view);
Datum
ebr_read_only_view(PG_FUNCTION_ARGS)
{
	TriggerData *td = (TriggerData *) fcinfo->context;

	if (!CALLED_AS_TRIGGER(fcinfo))
		elog(ERROR, "ebr._read_only_view: not called as a trigger");
	ereport(ERROR,
			(errcode(ERRCODE_WRONG_OBJECT_TYPE),
			 errmsg_internal("cannot perform a DML operation on read-only editioning view %s", RelationGetRelationName(td->tg_relation)),
			 errdetail_internal("Oracle equivalent: ORA-42399")));
	PG_RETURN_NULL();
}

PG_FUNCTION_INFO_V1(ebr_set_read_only_trigger_sql);
Datum
ebr_set_read_only_trigger_sql(PG_FUNCTION_ARGS)
{
	set_read_only_trigger(OID_ARG(0), !PG_ARGISNULL(1) && PG_GETARG_BOOL(1));
	PG_RETURN_VOID();
}

/* ALTER VIEW name READ ONLY | READ WRITE (editioning views only, per edition) */
PG_FUNCTION_INFO_V1(ebr_set_editioning_view_read_only);
Datum
ebr_set_editioning_view_read_only(PG_FUNCTION_ARGS)
{
	char	   *view = TEXT_ARG_OR_NULL(0);
	bool		read_only = !PG_ARGISNULL(1) && PG_GETARG_BOOL(1);
	char	   *oid = oidstr(ebr_resolve_name(to_regclass, view));
	char	   *edition = oid ? ebr_qtext("SELECT edition_name FROM ebr.editioning_view WHERE view_oid = $1::oid::regclass", 1, oid) : NULL;
	char	   *cur;

	if (edition == NULL)
		ebr_raise("42809", "ORA-42310", NULL, "%s: read only is only permitted on editioning views", S(view));
	cur = ebr_current_edition();
	if (!streq(edition, cur))
		ebr_raise("55000", NULL, psprintf("Actualize it first: CALL ebr.actualize('view', %s).", quote_literal_cstr(S(view))),
				  "editioning view %s is inherited from edition %s", S(view), edition);
	ebr_registry_write_on();
	set_read_only_trigger((Oid) strtoul(oid, NULL, 10), read_only);
	ebr_qexec("UPDATE ebr.editioning_view SET read_only = $2::boolean WHERE view_oid = $1::oid::regclass", 2, oid,
			  read_only ? "true" : "false");
	ebr_registry_write_off();
	PG_RETURN_VOID();
}

/* Called from the DDL event trigger for every view statement in a layer. p_replaced: a CREATE
 * [OR REPLACE] of a view that existed before the statement. */
PG_FUNCTION_INFO_V1(ebr_on_view_ddl);
Datum
ebr_on_view_ddl(PG_FUNCTION_ARGS)
{
	Oid			view = OID_ARG(0);
	bool		replaced = !PG_ARGISNULL(1) && PG_GETARG_BOOL(1);
	const char *flag = ebr_private_get("ebr.editioning_view");

	ebr_registry_write_on();
	if (flag != NULL && strcmp(flag, "on") == 0)
	{
		register_editioning_view(view, ebr_qbool("SELECT coalesce((SELECT read_only FROM ebr.editioning_view"
												 " WHERE view_oid = $1::oid::regclass), false)", 1, oidstr(view)));
		ebr_set_local("ebr._ev_done", "yes");
	}
	else if (ebr_qbool("SELECT EXISTS (SELECT 1 FROM ebr.editioning_view WHERE view_oid = $1::oid::regclass)",
					   1, oidstr(view)))
	{
		if (replaced)
		{
			/* an ordinary CREATE OR REPLACE VIEW turns an editioning view into an ordinary one (E08) */
			ebr_drop_ev_triggers_for_view(view);
			set_read_only_trigger(view, false);
			ebr_qexec("DELETE FROM ebr.editioning_view WHERE view_oid = $1::oid::regclass", 1, oidstr(view));
		}
		else
			sync_ev_view_name(view);
	}
	ebr_registry_write_off();
	PG_RETURN_VOID();
}

/* -------------------------------------------------------------------------------------------
 * Crossedition trigger commands
 * -----------------------------------------------------------------------------------------*/

/* CREATE TRIGGER ... FORWARD | REVERSE CROSSEDITION [DISABLE] */
PG_FUNCTION_INFO_V1(ebr_create_crossedition_trigger);
Datum
ebr_create_crossedition_trigger(PG_FUNCTION_ARGS)
{
	char	   *direction = TEXT_ARG_OR_NULL(0);
	char	   *ddl = TEXT_ARG_OR_NULL(1);
	bool		disabled = !PG_ARGISNULL(2) && PG_GETARG_BOOL(2);
	char	   *dir = direction ? str_tolower(direction, strlen(direction), DEFAULT_COLLATION_OID) : NULL;
	char	   *prev = ebr_save_internal();
	const char *id;

	if (dir == NULL || !(strcmp(dir, "forward") == 0 || strcmp(dir, "reverse") == 0))
		ebr_raise("22023", NULL, NULL, "crossedition direction must be forward or reverse, not \"%s\"", S(direction));
	if (ddl != NULL && !ebr_qbool("SELECT $1 ~* $2", 2, ddl, RE_CREATE_TRIGGER))
		ebr_raise("22023", NULL, NULL, "create_crossedition_trigger expects a CREATE [OR REPLACE] TRIGGER statement");
	ebr_set_local("ebr.crossedition_kind", dir);
	ebr_set_local("ebr._last_version", "");
	ebr_set_local("ebr._trigger_follows", PG_ARGISNULL(3) ? "" : text_to_cstring(PG_GETARG_TEXT_PP(3)));
	ebr_set_local("ebr._trigger_precedes", PG_ARGISNULL(4) ? "" : text_to_cstring(PG_GETARG_TEXT_PP(4)));
	ebr_exec(ddl, 0);
	ebr_set_local("ebr._trigger_follows", "");
	ebr_set_local("ebr._trigger_precedes", "");
	ebr_set_local("ebr.crossedition_kind", "");
	id = (char *) ebr_private_get("ebr._last_version");
	if (id == NULL || id[0] == '\0')
		ebr_raise("42809", "ORA-42306", NULL, "crossedition triggers can only be defined on tables of a schema enabled for editions");
	if (disabled)
	{
		char	  **v = ebr_qrow("SELECT table_oid::text, physical_name FROM ebr.trigger_version WHERE version_id = $1::integer", 1, id);

		internal_on();
		ebr_exec(psprintf("ALTER TABLE %s DISABLE TRIGGER %s", v[0], qi(v[1])), 0);
		ebr_restore_internal(prev);
	}
	PG_RETURN_VOID();
}

/* CREATE TRIGGER ... FOLLOWS t, ... for regular editioned triggers (R-26, D-032). */
PG_FUNCTION_INFO_V1(ebr_create_trigger);
Datum
ebr_create_trigger(PG_FUNCTION_ARGS)
{
	char	   *ddl = PG_ARGISNULL(0) ? NULL : text_to_cstring(PG_GETARG_TEXT_PP(0));
	char	   *follows = PG_ARGISNULL(1) ? "" : text_to_cstring(PG_GETARG_TEXT_PP(1));
	char	   *precedes = PG_ARGISNULL(2) ? "" : text_to_cstring(PG_GETARG_TEXT_PP(2));
	const char *id;

	if (ddl == NULL || !ebr_qbool("SELECT $1 ~* $2", 2, ddl, RE_CREATE_TRIGGER))
		ebr_raise("22023", NULL, NULL, "create_trigger expects a CREATE [OR REPLACE] TRIGGER statement");
	ebr_set_local("ebr.crossedition_kind", "");
	ebr_set_local("ebr._last_version", "");
	ebr_set_local("ebr._trigger_follows", follows);
	ebr_set_local("ebr._trigger_precedes", precedes);
	ebr_exec(ddl, 0);
	ebr_set_local("ebr._trigger_follows", "");
	ebr_set_local("ebr._trigger_precedes", "");
	id = (char *) ebr_private_get("ebr._last_version");
	if ((follows[0] != '\0' || precedes[0] != '\0') && (id == NULL || id[0] == '\0'))
		ebr_raise("42809", NULL, "Create it on a table of a schema enabled for editions with editioned triggers.",
				  "FOLLOWS and PRECEDES apply to editioned triggers only");
	PG_RETURN_VOID();
}

/*
 * DBMS_SQL.PARSE(..., apply_crossedition_trigger => ...): run a no-op update of every row with
 * only this forward trigger firing (R-29). With batch_size, commits after each batch (the
 * procedure must then be called outside an explicit transaction block).
 */
PG_FUNCTION_INFO_V1(ebr_apply_crossedition_trigger);
Datum
ebr_apply_crossedition_trigger(PG_FUNCTION_ARGS)
{
	bool		atomic = !(fcinfo->context && IsA(fcinfo->context, CallContext) && !castNode(CallContext, fcinfo->context)->atomic);
	Oid			table = OID_ARG(0);
	char	   *trigger = NAME_ARG_OR_NULL(1);
	int32		batch_size = PG_ARGISNULL(2) ? 0 : PG_GETARG_INT32(2);
	char	   *batch = NULL;
	char	   *cur = ebr_current_edition();
	char	   *version;
	char	   *last = NULL;
	int64		total = 0;
	MemoryContext caller = CurrentMemoryContext;

	if (!PG_ARGISNULL(2) && batch_size <= 0)
		ereport(ERROR,
				(errcode(ERRCODE_INVALID_PARAMETER_VALUE),
				 errmsg("batch_size must be greater than zero")));
	if (batch_size > 0)
		batch = psprintf("%d", batch_size);
	if (batch != NULL && atomic)
		ereport(ERROR,
				(errcode(ERRCODE_ACTIVE_SQL_TRANSACTION),
				 errmsg("batched crossedition apply requires a non-atomic CALL")));

	version = ebr_qtext("SELECT t.version_id::text FROM ebr.trigger_version t"
						" JOIN unnest(ebr._descendants($3)) WITH ORDINALITY d(ed, i) ON d.ed = t.edition_name"
						" WHERE t.table_oid = $1::oid::regclass AND t.trigger_name = $2::name AND t.kind = 'forward' AND NOT t.nonexistent"
						" ORDER BY d.i NULLS LAST LIMIT 1", 3, OidIsValid(table) ? psprintf("%u", table) : NULL, trigger, cur);
	if (version == NULL)
		ebr_raise("42704", "ORA-04080", NULL, "forward crossedition trigger \"%s\" for table %s does not exist",
				  S(trigger), S(regclass_text(table)));
	/* Copy the values used after the loop into the caller's context before
	 * connecting: pstrdup while connected would allocate in the SPI procedure
	 * context, which SPI_finish frees before the trailing NOTICE. */
	version = pstrdup(version);
	trigger = pstrdup(S(trigger));
	batch = batch ? pstrdup(batch) : NULL;
	/* apply mode is held by the C function while it runs its own UPDATE (R-29) */
	if (SPI_connect_ext(atomic ? 0 : SPI_OPT_NONATOMIC) != SPI_OK_CONNECT)
		elog(ERROR, "pg_ebr: SPI_connect failed");
	for (;;)
	{
		Datum		result = ebr_apply_forward_call(atoi(version), batch ? atoi(batch) : 0,
											 batch != NULL, last);
		ArrayType  *array = DatumGetArrayTypeP(result);
		Datum	   *values;
		bool	   *nulls;
		int			nvalues;
		int64		n;

		deconstruct_array_builtin(array, TEXTOID, &values, &nulls, &nvalues);
		if (nvalues != 2)
			elog(ERROR, "pg_ebr: unexpected apply_forward result");
		n = nulls[1] ? 0 : strtoll(text_to_cstring(DatumGetTextPP(values[1])), NULL, 10);
		last = nulls[0] ? NULL : MemoryContextStrdup(caller, text_to_cstring(DatumGetTextPP(values[0])));
		total += n;
		if (batch == NULL || last == NULL)
			break;
		SPI_commit();
		EnsurePortalSnapshotExists();
	}
	SPI_finish();
	ereport(NOTICE, (errmsg_internal("crossedition trigger %s applied to " INT64_FORMAT " rows of %s",
									 trigger, total, S(regclass_text(table)))));
	PG_RETURN_VOID();
}

/* -------------------------------------------------------------------------------------------
 * Row triggers on editioning views (R-21)
 * -----------------------------------------------------------------------------------------*/

PG_FUNCTION_INFO_V1(ebr_create_ev_trigger);
Datum
ebr_create_ev_trigger(PG_FUNCTION_ARGS)
{
	Oid			view = OID_ARG(0);
	char	   *name = NAME_ARG_OR_NULL(1);
	bool		before = !PG_ARGISNULL(2) && PG_GETARG_BOOL(2);
	int			events = PG_ARGISNULL(3) ? 0 : PG_GETARG_INT32(3);
	ArrayType  *columns = PG_ARGISNULL(4) ? NULL : PG_GETARG_ARRAYTYPE_P(4);
	Oid			function = OID_ARG(5);
	ArrayType  *args = PG_ARGISNULL(6) ? NULL : PG_GETARG_ARRAYTYPE_P(6);
	bool		replace = !PG_ARGISNULL(7) && PG_GETARG_BOOL(7);
	char	  **tbl = ebr_qrow("SELECT table_oid::oid::text, table_oid::text FROM ebr.editioning_view WHERE view_oid = $1::oid::regclass",
							   1, oidstr(view));
	StringInfoData ev;
	StringInfoData call;
	bool		any = false;

	if (tbl == NULL)
		ebr_raise("42809", NULL, NULL, "%s is not an editioning view", S(regclass_text(view)));
	if (!ebr_qbool("SELECT ebr._owns_relation($1::oid) AND ebr._owns_relation($2::oid)",
				   2, oidstr(view), tbl[0]))
		ebr_raise("42501", NULL, NULL, "permission denied to create a trigger on this editioning view");
	/* The wrapper hides the user's function behind a text argument, so the
	 * native CREATE TRIGGER check on ebr._ev_trigger alone is not enough. */
	if (!OidIsValid(function) ||
		object_aclcheck(ProcedureRelationId, function, GetUserId(), ACL_EXECUTE) != ACLCHECK_OK)
		ebr_raise("42501", NULL, NULL, "permission denied for function %s", S(get_func_name(function)));
	ebr_registry_write_on();
	initStringInfo(&ev);
	if (events & 4)
	{
		appendStringInfoString(&ev, "INSERT");
		any = true;
	}
	if (events & 16)
	{
		if (any)
			appendStringInfoString(&ev, " OR ");
		if (columns != NULL && ArrayGetNItems(ARR_NDIM(columns), ARR_DIMS(columns)) > 0)
		{
			/* UPDATE OF view columns becomes UPDATE OF the table columns they project */
			char	   *cols_arr = OidOutputFunctionCall(F_ARRAY_OUT, PointerGetDatum(columns));
			char	   *cols = ebr_qtext("SELECT string_agg(quote_ident(ta.attname), ', ' ORDER BY va.attnum)"
										 " FROM (SELECT ebr._ev_column_map($2::oid) AS map) m, pg_attribute va"
										 " JOIN pg_catalog.pg_attribute ta ON ta.attrelid = $1::oid"
										 " WHERE va.attrelid = $2::oid AND va.attname = ANY ($3::text[]) AND ta.attnum = m.map[va.attnum]",
										 3, tbl[0], oidstr(view), cols_arr);

			if (cols == NULL ||
				!ebr_qbool("SELECT cardinality($2::text[]) = (SELECT count(*) FROM pg_catalog.pg_attribute WHERE attrelid = $1::oid AND attname = ANY ($2::text[]))",
						   2, oidstr(view), cols_arr))
				ebr_raise("42703", NULL, NULL, "UPDATE OF names a column that is not in the editioning view");
			appendStringInfo(&ev, "UPDATE OF %s", cols);
		}
		else
			appendStringInfoString(&ev, "UPDATE");
		any = true;
	}
	if (events & 8)
	{
		if (any)
			appendStringInfoString(&ev, " OR ");
		appendStringInfoString(&ev, "DELETE");
		any = true;
	}
	if (!any)
		ebr_raise("0A000", NULL, NULL, "row triggers on editioning views support INSERT, UPDATE and DELETE");
	initStringInfo(&call);
	appendStringInfoString(&call, quote_literal_cstr(DatumGetCString(DirectFunctionCall1(regprocedureout, ObjectIdGetDatum(function)))));
	if (args != NULL)
	{
		Datum	   *elems;
		bool	   *nulls;
		int			n;

		deconstruct_array_builtin(args, TEXTOID, &elems, &nulls, &n);
		for (int i = 0; i < n; i++)
			if (!nulls[i])
				appendStringInfo(&call, ", %s", quote_literal_cstr(text_to_cstring(DatumGetTextPP(elems[i]))));
	}
	ebr_set_local("ebr._last_version", "");
	ebr_exec(psprintf("CREATE %sTRIGGER %s %s %s ON %s FOR EACH ROW EXECUTE FUNCTION ebr._ev_trigger(%s)",
					   replace ? "OR REPLACE " : "", qi(name), before ? "BEFORE" : "AFTER", ev.data, tbl[1], call.data), 0);
	{
		const char *last_version = ebr_private_get("ebr._last_version");
		char	   *version_id = NULL;

		if (last_version != NULL && last_version[0] != '\0')
			version_id = pstrdup(last_version);
		else if (replace)
			/* CREATE OR REPLACE can reuse an existing registry row instead of
			 * emitting a new _last_version.  Select that row only after the
			 * physical trigger has been replaced. */
			version_id = ebr_qtext("SELECT version_id::text FROM ebr.trigger_version"
								   " WHERE table_oid = $1::oid AND trigger_name = $2::name"
								   "   AND edition_name = $3 AND kind = 'regular' AND NOT nonexistent"
								   "   AND trigger_oid IS NOT NULL", 3, tbl[0], name, ebr_current_edition());
		if (version_id == NULL ||
			!ebr_qbool("SELECT EXISTS (SELECT 1 FROM ebr.trigger_version tv"
					   " JOIN pg_catalog.pg_trigger tg ON tg.oid = tv.trigger_oid"
					   " WHERE tv.version_id = $1::integer AND tv.table_oid = $2::oid"
					   "   AND pg_get_triggerdef(tg.oid) LIKE '%ebr.trigger_fires(%')", 2, version_id, tbl[0]))
			ebr_raise("42809", NULL, NULL, "editioning view trigger could not be registered with dispatch protection");
		ebr_qexec("UPDATE ebr.trigger_version SET ev_view_name = (SELECT relname FROM pg_catalog.pg_class WHERE oid = $1::oid)"
				  " WHERE version_id = $2::integer", 2, oidstr(view), version_id);
	}
	ebr_registry_write_off();
	PG_RETURN_VOID();
}

/* Internal C caller for the SQL-entry routine.  Null array arguments are
 * represented explicitly in fcinfo->args[].isnull. */
Datum
ebr_create_ev_trigger_call(Oid view, const char *name, bool before, int events,
						   ArrayType *columns, Oid function, ArrayType *args, bool replace)
{
	FmgrInfo	flinfo;
	Name		trigger_name = (Name) palloc0(NAMEDATALEN);
	LOCAL_FCINFO(fcinfo, 8);

	namestrcpy(trigger_name, name);
	memset(&flinfo, 0, sizeof(flinfo));
	InitFunctionCallInfoData(*fcinfo, &flinfo, 8, InvalidOid, NULL, NULL);
	fcinfo->args[0].value = ObjectIdGetDatum(view);
	fcinfo->args[1].value = NameGetDatum(trigger_name);
	fcinfo->args[2].value = BoolGetDatum(before);
	fcinfo->args[3].value = Int32GetDatum(events);
	fcinfo->args[4].value = columns != NULL ? PointerGetDatum(columns) : (Datum) 0;
	fcinfo->args[5].value = ObjectIdGetDatum(function);
	fcinfo->args[6].value = args != NULL ? PointerGetDatum(args) : (Datum) 0;
	fcinfo->args[7].value = BoolGetDatum(replace);
	for (int i = 0; i < 8; i++)
		fcinfo->args[i].isnull = (i == 4 && columns == NULL) || (i == 6 && args == NULL);
	return ebr_create_ev_trigger(fcinfo);
}

/* The base table of an editioning view (for DROP TRIGGER name ON view). */
PG_FUNCTION_INFO_V1(ebr_ev_base_table);
Datum
ebr_ev_base_table(PG_FUNCTION_ARGS)
{
	char	   *t = PG_ARGISNULL(0) ? NULL :
		ebr_qtext("SELECT table_oid::oid::text FROM ebr.editioning_view WHERE view_oid = $1::oid::regclass", 1, oidstr(PG_GETARG_OID(0)));

	if (t == NULL)
		PG_RETURN_NULL();
	PG_RETURN_OID((Oid) strtoul(t, NULL, 10));
}
