# pg_ebr: SQL-only extension built with PGXS.
# The install script is assembled from src/*.sql in file-name order, so each concern has its own file.
EXTENSION = pg_ebr
EXTVERSION = 0.1.0
DATA_built = sql/$(EXTENSION)--$(EXTVERSION).sql

TESTS = $(sort $(wildcard test/sql/[0-9]*.sql))
REGRESS = $(patsubst test/sql/%.sql,%,$(TESTS))
REGRESS_OPTS = --inputdir=test --outputdir=test/out

PG_CONFIG ?= pg_config
PGXS := $(shell $(PG_CONFIG) --pgxs)
include $(PGXS)

sql/$(EXTENSION)--$(EXTVERSION).sql: $(sort $(wildcard src/*.sql))
	@mkdir -p sql
	cat $^ > $@

EXTRA_CLEAN = test/out
