# pg_ebr_native: optional C implementation of ebr.trigger_fires (no hooks into PostgreSQL core).
# Enable after installing with:  CALL ebr.set_native_dispatch(true);
MODULES = pg_ebr_native
PG_CONFIG ?= pg_config
PGXS := $(shell $(PG_CONFIG) --pgxs)
include $(PGXS)
