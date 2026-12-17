EXTENSION = pg_ossie
DATA = sql/pg_ossie--0.2.0.sql

PG_CONFIG ?= pg_config
PGXS := $(shell $(PG_CONFIG) --pgxs)
include $(PGXS)

# Self-contained tests: starts a throwaway cluster, loads the SQL directly,
# runs fixture + assertions + privilege checks. No `make install` required.
test:
	./tests/run.sh

.PHONY: test
