# pg_ebr: Oracle Edition-Based Redefinition for PostgreSQL. C library pg_ebr.so (trigger dispatch,
# hooks) plus an install script assembled from src/*.sql in file-name order. Built with PGXS.
EXTENSION = pg_ebr
EXTVERSION = 1.0.0
MODULE_big = pg_ebr
OBJS = pg_ebr.o ebr_common.o ebr_editions.o ebr_objects.o ebr_triggers.o ebr_ddl.o
DATA_built = sql/$(EXTENSION)--$(EXTVERSION).sql
SQL_SOURCES := $(sort $(wildcard src/*.sql))

TESTS = $(sort $(wildcard test/sql/[0-9]*.sql))
REGRESS = $(patsubst test/sql/%.sql,%,$(TESTS))
REGRESS_OPTS = --inputdir=test --outputdir=test/out

PG_CONFIG ?= pg_config
PGXS := $(shell $(PG_CONFIG) --pgxs)
include $(PGXS)

.PHONY: FORCE
FORCE:

sql/$(EXTENSION)--$(EXTVERSION).sql: $(SQL_SOURCES) FORCE
	@mkdir -p sql
	@cat $(SQL_SOURCES) > $@.tmp
	@mv $@.tmp $@

EXTRA_CLEAN = test/out sql/*.tmp
