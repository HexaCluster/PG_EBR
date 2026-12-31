/*
 * ebr_common.h: helpers shared by the C modules of pg_ebr.
 */
#ifndef EBR_COMMON_H
#define EBR_COMMON_H

#include "postgres.h"
#include "fmgr.h"
#include "nodes/pg_list.h"
#include "utils/array.h"

/* PostgreSQL 18 marks functions that do not return with a prefix; older versions do not have it. */
#ifndef pg_noreturn
#define pg_noreturn
#endif

/* Raise with the closest SQLSTATE and the Oracle code in the detail (D-013). */
pg_noreturn extern void ebr_raise(const char *sqlstate, const char *oracle, const char *hint, const char *fmt,...)
			pg_attribute_printf(4, 5);

/*
 * SPI helpers. Every argument is passed as text (NULL for SQL NULL) and cast in the statement
 * ($1::name, $2::text[] built with ebr_array_arg). Each call connects and finishes SPI itself.
 * The query must be a string literal: its plan is prepared once per call site and kept.
 * They run under a fixed search_path (ebr_safe_path_begin), except ebr_exec, which runs DDL
 * under the caller's.
 */
extern int	ebr_safe_path_begin(void);
extern void ebr_safe_path_end(int level);
extern char *ebr_qtext(const char *sql, int nargs,...);	/* first column of the first row */
extern bool ebr_qbool(const char *sql, int nargs,...);	/* first column of the first row = true */
extern bool ebr_qbool_latest(const char *sql, int nargs,...);	/* same, with a snapshot taken now */
extern List *ebr_qlist(const char *sql, int nargs,...);	/* first column of every row */
extern void ebr_qexec(const char *sql, int nargs,...);	/* run a statement */
extern void ebr_exec(const char *sql, int nargs,...);	/* run a statement built at run time (not cached) */
extern char **ebr_qrow(const char *sql, int nargs,...);	/* every column of the first row, or NULL */
extern List *ebr_qrows(const char *sql, int nargs,...);	/* every row (char **) */

/* A text array argument: elements joined with the unit separator, split with EBR_SPLIT($n). */
extern char *ebr_array_arg(List *items);
#define EBR_SPLIT(n) "string_to_array(" n ", chr(31))"

/* pg_ebr's own DDL marker (event triggers and hooks stand aside). */
extern void ebr_internal_init(void);
extern void ebr_set_internal(bool on);
extern bool ebr_in_internal(void);
extern bool ebr_ev_trigger_function_ok(Oid function);
extern char *ebr_save_internal(void);
extern void ebr_restore_internal(const char *saved);

/* Backend-private, transaction-scoped values used by the DDL pipeline.
 * They deliberately do not have same-named user-settable GUCs. */
extern void ebr_private_set(const char *name, const char *value);
extern const char *ebr_private_get(const char *name);

/* Backend-private capability for registry writes performed by C code. */
extern void ebr_registry_write_on(void);
extern void ebr_registry_write_off(void);
extern bool ebr_registry_write_trusted(void);

/* One-shot backend token for the explicit extension uninstall workflow.
 * Setting it to false consumes/disarms it irreversibly for this transaction;
 * setting it to true explicitly requests a fresh preparation. */
extern void ebr_set_uninstall_prepared(bool prepared);
extern bool ebr_uninstall_prepared(void);

/* Editions. */
extern char *ebr_norm_edition(const char *raw);
extern char *ebr_edition(const char *raw);
extern List *ebr_chain(const char *edition);
extern List *ebr_descendants(const char *edition);
extern bool ebr_list_has(List *list, const char *s);
extern bool ebr_is_effective_root(const char *edition);
extern char *ebr_default_edition(void);
extern char *ebr_current_edition(void);
extern char *ebr_session_edition(void);
extern bool ebr_can_use_edition(Oid user, const char *edition);
extern List *ebr_path_schemas(void);
extern void ebr_session_init(void);
extern void ebr_set_session_edition(const char *edition);
extern char *ebr_path_tail(void);
extern List *ebr_path_entries(const char *path);
extern char *ebr_path_ident(const char *entry);
extern List *ebr_chain_layers(const char *edition, const char *home);
extern char *ebr_build_path(const char *edition, const char *home, const char *tail);

/* Layers, local settings, subtransactions. */
extern List *ebr_trigger_states(Oid trigger);
extern void ebr_restore_trigger_states(List *states, const char *name);
extern Oid	ebr_trigger_table(Oid relid, const char *name);
extern bool ebr_layer_info(const char *nsp, char **schema, char **edition);
extern char *ebr_layer_of(const char *schema, const char *edition);
extern void ebr_set_local(const char *name, const char *value);
extern char *ebr_push_path(const char *edition, const char *home);
extern void ebr_pop_path(const char *prev);
extern bool ebr_try(void (*fn) (void *), void *arg, char **message);

/* Definitions printed, and names resolved, under the caller's search_path. */
extern char *ebr_render_view(Oid view);
extern char *ebr_render_function(Oid function);
extern char *ebr_render_trigger(Oid trigger);
extern char *ebr_render_constraint(Oid constraint);
extern Oid	ebr_resolve_name(PGFunction fn, const char *name);

/* Objects (ebr_objects.c). */
extern const char *ebr_obj_kind(Oid classid, Oid objid);
extern char *ebr_obj_namespace(Oid classid, Oid objid);
extern bool ebr_is_editioned(Oid classid, Oid objid);
extern bool ebr_is_noneditionable(const char *schema, const char *cls, const char *name, const char *args);
extern char *ebr_first_violation(const char *schema);
extern Oid	ebr_find_in_layer(const char *layer, const char *cls, const char *name, const char *args);
extern bool ebr_is_marker(Oid classid, Oid objid);
extern bool ebr_is_dropped_marker(Oid classid, Oid objid);
extern void ebr_reown_in_layer(Oid classid, Oid src, const char *target_layer);
extern void ebr_check_object_command_owner(Oid classid, Oid objid);
extern bool ebr_visible_version(const char *schema, const char *cls, const char *name, const char *args,
								List *editions, Oid *objid, char **edition);
extern void ebr_identity(Oid classid, Oid objid, const char **cls, char **name, char **args);
extern void ebr_create_marker(const char *marker_id);
extern void ebr_add_marker(const char *schema, const char *edition, Oid classid, Oid objid,
						   const char *status, const char *message);
extern char *ebr_definition_sql(Oid classid, Oid objid, const char *target, const char *render_edition, bool replace);
extern void ebr_on_new_version(Oid classid, Oid objid);
extern bool ebr_editionable_has(const char *schema, const char *type);
extern const char *ebr_kind_type(const char *kind);
extern Datum ebr_check_noneditioned(PG_FUNCTION_ARGS);
extern Datum ebr_check_noneditioned_proc(PG_FUNCTION_ARGS);

/* Triggers and editioning views (ebr_triggers.c). */
extern Datum ebr_on_trigger_ddl(PG_FUNCTION_ARGS);
extern Datum ebr_on_trigger_drop(PG_FUNCTION_ARGS);
extern Datum ebr_on_view_ddl(PG_FUNCTION_ARGS);
extern void ebr_drop_ev_triggers_for_view(Oid view);
extern Datum ebr_repin_crossedition(PG_FUNCTION_ARGS);
extern Datum ebr_pin_crossedition_function(PG_FUNCTION_ARGS);
extern Datum ebr_actualize_if_inherited(PG_FUNCTION_ARGS);
extern Datum ebr_guard_qualified_change(PG_FUNCTION_ARGS);
extern Datum ebr_set_read_only_trigger_sql(PG_FUNCTION_ARGS);
extern Datum ebr_register_editioning_view_sql(PG_FUNCTION_ARGS);
extern Datum ebr_rebind_trigger_sql(PG_FUNCTION_ARGS);
extern Datum ebr_after_enable(PG_FUNCTION_ARGS);
extern Datum ebr_before_drop_edition(PG_FUNCTION_ARGS);
extern Datum ebr_trigger_for_alter(PG_FUNCTION_ARGS);
extern Datum ebr_drop_trigger(PG_FUNCTION_ARGS);
extern bool ebr_lookup_visible_version(Oid classid, Oid objid, Oid *visible);
extern void ebr_refuse_marker_dependency(Oid classid, Oid objid);
extern bool ebr_trigger_visible_here(Oid table, const char *trigger);
extern Datum ebr_apply_use_grants_sql(PG_FUNCTION_ARGS);
extern Datum ebr_refresh_defaults_sql(PG_FUNCTION_ARGS);

/* Plan invalidation (pg_ebr.c). */
extern Datum ebr_invalidate_plans(PG_FUNCTION_ARGS);
extern Datum ebr_flush_plan_invalidations(PG_FUNCTION_ARGS);
extern Datum ebr_apply_forward_call(int32 version, int32 batch, bool batch_given, const char *after);
extern Datum ebr_create_ev_trigger_call(Oid view, const char *name, bool before, int events,
										ArrayType *columns, Oid function, ArrayType *args, bool replace);

/* Arguments of the SQL functions, NULL or InvalidOid when they are NULL */
#define TEXT_ARG_OR_NULL(n) (PG_ARGISNULL(n) ? NULL : text_to_cstring(PG_GETARG_TEXT_PP(n)))
#define NAME_ARG_OR_NULL(n) (PG_ARGISNULL(n) ? NULL : pstrdup(NameStr(*PG_GETARG_NAME(n))))
#define OID_ARG(n) (PG_ARGISNULL(n) ? InvalidOid : PG_GETARG_OID(n))

/* Small helpers for the text values that the registry queries take and return. NULL is accepted. */
#define S(x) ((x) ? (x) : "")

static inline char *
oidstr(Oid o)
{
	return OidIsValid(o) ? psprintf("%u", o) : NULL;
}

static inline Oid
stroid(const char *s)
{
	return s ? (Oid) strtoul(s, NULL, 10) : InvalidOid;
}

static inline bool
streq(const char *a, const char *b)
{
	return a != NULL && b != NULL && strcmp(a, b) == 0;
}

static inline char *
qi(const char *s)
{
	return pstrdup(quote_identifier(S(s)));
}

static inline char *
upper_ascii(const char *s)
{
	char	   *r = pstrdup(S(s));

	for (char *p = r; *p; p++)
		*p = pg_toupper((unsigned char) *p);
	return r;
}

/* o::regclass::text */
static inline char *
regclass_text(Oid o)
{
	return OidIsValid(o) ? DatumGetCString(DirectFunctionCall1(regclassout, ObjectIdGetDatum(o))) : NULL;
}

static inline Datum
name_datum(const char *s)
{
	Name		nm = (Name) palloc0(NAMEDATALEN);

	namestrcpy(nm, s);
	return NameGetDatum(nm);
}

#endif
