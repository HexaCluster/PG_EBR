/*
 * ebr_common.h: helpers shared by the C modules of pg_ebr.
 */
#ifndef EBR_COMMON_H
#define EBR_COMMON_H

#include "postgres.h"
#include "nodes/pg_list.h"

/* Raise with the closest SQLSTATE and the Oracle code in the detail (D-013). */
#ifndef pg_noreturn
#define pg_noreturn
#endif
pg_noreturn extern void ebr_raise(const char *sqlstate, const char *oracle, const char *hint, const char *fmt,...)
			pg_attribute_printf(4, 5);

/*
 * SPI helpers. Every argument is passed as text (NULL for SQL NULL) and cast in the statement
 * ($1::name, $2::text[] built with ebr_array_arg). Each call connects and finishes SPI itself.
 */
extern char *ebr_qtext(const char *sql, int nargs,...);	/* first column of the first row */
extern bool ebr_qbool(const char *sql, int nargs,...);	/* first column of the first row = true */
extern List *ebr_qlist(const char *sql, int nargs,...);	/* first column of every row */
extern void ebr_qexec(const char *sql, int nargs,...);	/* run a statement */

/* A text array argument: elements joined with the unit separator, split with ebr_split($n). */
extern char *ebr_array_arg(List *items);
#define EBR_SPLIT(n) "string_to_array(" n ", chr(31))"

/* pg_ebr's own DDL marker (event triggers and hooks stand aside). */
extern void ebr_set_internal(bool on);
extern bool ebr_in_internal(void);
extern char *ebr_save_internal(void);
extern void ebr_restore_internal(const char *saved);

/* Editions. */
extern char *ebr_norm_edition(const char *raw);
extern char *ebr_edition(const char *raw);
extern List *ebr_chain(const char *edition);
extern List *ebr_descendants(const char *edition);
extern bool ebr_list_has(List *list, const char *s);
extern bool ebr_is_effective_root(const char *edition);
extern char *ebr_default_edition(void);
extern char *ebr_current_edition(void);
extern char *ebr_path_tail(void);
extern List *ebr_path_entries(const char *path);
extern char *ebr_path_ident(const char *entry);
extern List *ebr_chain_layers(const char *edition, const char *home);
extern char *ebr_build_path(const char *edition, const char *home, const char *tail);

#endif
