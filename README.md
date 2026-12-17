# pg_ossie (adapted fork)

A PostgreSQL extension that stores [Apache Ossie](https://github.com/apache/ossie) semantic-model
documents, one YAML document per schema, and can project `pg_catalog` + `COMMENT ON` metadata into
a starter document any agent can read.

Experimental fork of [Snowflake-Labs/pg_ossie](https://github.com/Snowflake-Labs/pg_ossie) 0.1.0.
Not affiliated with Snowflake or the Apache Software Foundation.

---

## What this is

| Piece | Description |
|---|---|
| **Document store** | `ossie.documents`: one Ossie YAML document per PostgreSQL schema, plus `ossie.document_versions` (append-only history). |
| **Projector** | `ossie.export_comments('schema')` deterministically turns tables, views, columns, keys, foreign keys and `COMMENT ON` text into a starter Ossie document. No network, no shared library, no Python. |
| **Freshness gate** | `ossie.catalog_fingerprint('schema')` hashes the logical catalog; `ossie.is_stale('schema')` tells you whether the stored document still matches the database. |
| **Principal projection** | `export_comments(..., p_principal => 'role')` emits only the datasets and columns that role can actually `SELECT`. |
| **Two spec shapes** | `p_spec_version => '0.1.1'` (released shape) or `'0.3.0.dev0'` (flat document shape). |

## What this is not

- **Not an agent.** It does not plan, call tools, remember conversations, or execute SQL. It stores and serves a description.
- **Not a query engine / semantic layer runtime.** It does not answer "revenue by region"; downstream tools (or an agent) read the document and generate their own SQL.
- **Not a validator.** YAML/JSON-Schema validation stays outside the database; `ossie.set(..., p_validated => true)` only records that you claim to have validated.
- **Not an authorization system.** The export can project *for* a principal, but the real boundary is `GRANT` plus the reader/writer function split described below.

## Is this a "meta agent"?

No — but the intuition points at something real. The extension is the **substrate a meta agent reads**,
not the agent itself.

A useful analogy: an OpenAPI document describes an HTTP API to a client; `pg_ossie` describes a
database schema to an agent. It answers *what exists, what it means, and how it connects* — not
*what should I do next*.

The **workflow around it** is agentic, though:

```
agent / tool ──export_comments()──▶ starter YAML
     │                                  │
     │            enrich: business context, synonyms, metrics, AI hints
     │                                  ▼
     │                        external Ossie validator
     │                                  │
     └──────────ossie.set(validated)────┘
                                        │
                       any other agent ──┴──▶ ossie.get(schema)
```

So "meta" here means **metadata**, not meta-cognition. What it buys an agent system:

1. **Grounding** — join paths, primary keys, data types and column descriptions, without an
   `information_schema` fishing expedition.
2. **Shared vocabulary** — one document per schema that every agent and tool reads, so synonyms and
   metric definitions do not drift between prompts.
3. **Portability** — the same document is consumable by Snowflake / dbt / BI converters, because
   Ossie is the interchange format rather than a pg-specific dump.
4. **Auditability** — a document hash plus a catalog fingerprint bind "what the agent was told" to
   "what the database looked like".

## What changed from upstream 0.1.0

| Area | Upstream | This fork |
|---|---|---|
| Partitioned tables | Every partition exported as its own dataset; inherited FKs produce duplicate relationship names, so the official validator rejects the document | Partitions folded into the root; only parent constraints exported; relationship names unique |
| Unique indexes | Only `pg_constraint` unique constraints | Standalone unique indexes included too |
| Privileges | Export dumps every table/column regardless of the caller or target role | `p_principal` filters via `has_table_privilege` / `has_column_privilege`; fails closed when nothing is visible |
| Freshness | `updated_at` only (write time) | `catalog_fingerprint` bound at write time; `is_stale()` compares against the live catalog |
| Authorship | `p_updated_by` stored verbatim, spoofable | `updated_by = session_user`, caller claim kept in `claimed_by` |
| History | Upsert overwrites | Append-only `document_versions` (+ trigger); `delete()` keeps history |
| Spec versions | Hardcoded 0.1.1 shape | `p_spec_version` chooses 0.1.1 or 0.3.0.dev0 (`datasets` at root, `expression.sql`, `datatype`) |
| Privilege surface | No grants; PUBLIC execute on functions, no table grants | All functions `SECURITY DEFINER` + pinned `search_path`; `REVOKE ... FROM PUBLIC`; readers/writers need only `USAGE` + `EXECUTE` |
| YAML escaping | `\n \r \t` only | Also `\b \f`; other C0 controls stripped |

## Install

```bash
make install            # uses pg_config; PGXS
psql -d mydb -c 'CREATE EXTENSION pg_ossie'
```

For development without installing into the PostgreSQL tree, strip the `CREATE EXTENSION`
guard line that PostgreSQL prepends to extension scripts:

```bash
{ echo 'CREATE SCHEMA IF NOT EXISTS ossie;'; tail -n +2 sql/pg_ossie--0.2.0.sql; } \
  | psql -d mydb
```

Requires PostgreSQL 11+ (tested on 18.4). `CREATE EXTENSION` needs a superuser because the control
file is not `trusted`.

## Usage

```sql
-- 1. Project the catalog into a starter document
SELECT ossie.export_comments('public');

-- 2. Or project only what a role can see
SELECT ossie.export_comments('public', p_principal => 'reporting_reader');

-- 3. New flat shape (0.3.0.dev0)
SELECT ossie.export_comments('public', p_spec_version => '0.3.0.dev0');

-- 4. Store an enriched document (validate it outside the database first)
SELECT ossie.set('public', $ossie$ ... $ossie$,
                 p_validated => true,
                 p_spec_version => '0.1.1',
                 p_validator_version => 'ossie-0.1.1');

-- 5. Read it back
SELECT ossie.get('public');
SELECT * FROM ossie.list();
SELECT * FROM ossie.get_meta('public');
SELECT ossie.is_stale('public');

-- 6. History (append-only; survives delete)
SELECT * FROM ossie.history('public');

-- 7. Remove the current document, keep the audit trail
SELECT ossie.delete('public');
```

`export_comments` accepts:

| Parameter | Default | Meaning |
|---|---|---|
| `p_schema` | `'public'` | Schema to describe |
| `p_source_prefix` | `<database>.<schema>` | Rewrite dataset `source` prefixes for another engine |
| `p_upper_names` | `false` | Fold identifiers to uppercase (Snowflake-style) |
| `p_spec_version` | `'0.1.1'` | `0.1.1` or `0.3.0.dev0` |
| `p_principal` | `NULL` | Project as this role's privileges |
| `p_include_partitions` | `false` | Emit partition children as datasets (debugging only) |

## Grants

No table grants are needed; grant the API surface only.

```sql
-- reader
GRANT USAGE ON SCHEMA ossie TO ossie_reader;
GRANT EXECUTE ON FUNCTION ossie.get(text), ossie.list(), ossie.get_meta(text),
                            ossie.is_stale(text), ossie.history(text)
  TO ossie_reader;

-- writer
GRANT USAGE ON SCHEMA ossie TO ossie_writer;
GRANT EXECUTE ON FUNCTION ossie.set(text, text, text, boolean, text, text),
                            ossie.delete(text)
  TO ossie_writer;

-- exporter: trusted runtime only, not plugins or agents
GRANT EXECUTE ON FUNCTION ossie.export_comments(text, text, boolean, text, text, boolean),
                            ossie.catalog_fingerprint(text)
  TO ossie_runtime;
```

The `SECURITY DEFINER` owner should be a dedicated role, not a superuser.

## Data model

| Object | Purpose |
|---|---|
| `ossie.documents` | Current document per schema: text, `spec_version`, `document_sha256`, `catalog_fingerprint`, `validated`, `validator_version`, `updated_by`, `claimed_by` |
| `ossie.document_versions` | Append-only history written by a trigger; never updated by the extension |
| `ossie.spec_versions()` | Closed set of accepted spec versions |
| `ossie.catalog_fingerprint(text)` | sha256 over tables, columns, constraints and unique indexes (partitions folded) |
| `ossie.export_comments(...)` | Catalog → Ossie YAML projector |
| `ossie.set/get/delete/list` | Document lifecycle |
| `ossie.get_meta/history/is_stale` | Introspection and freshness |
| `ossie.yaml_quote/yaml_name/yaml_name_list/datatype_for` | Formatting helpers |
| `ossie.validation_info()` | Pointer at the external validator |

## Spec versions

- `0.1.1` (released): document has `version` + `semantic_model: [...]`; field expressions use
  `expression.dialects: [{dialect: ANSI_SQL, expression: ...}]`.
- `0.3.0.dev0` (main): one model at the root (`version`, `name`, `datasets`, `relationships`);
  expressions use `expression.sql`; fields may carry `datatype`.

Pin the version you validated. The extension rejects versions outside `ossie.spec_versions()`.

## Tests

```bash
make test                       # uses pg_config --bindir
PG_BINDIR=/usr/lib/postgresql/18/bin ./tests/run.sh
```

The harness starts a throwaway cluster, loads the SQL directly (no `make install`), applies a
fixture with partitioned tables, a standalone unique index and a composite FK, then runs behavioural
assertions plus reader/writer privilege checks:

- partitions folded, relationship names unique, unique index preserved
- both spec shapes, `datatype` mapping
- principal-filtered export and fail-closed behaviour
- fingerprint stability across partition creation, sensitivity to DDL
- set/get/history/staleness/delete semantics
- reader cannot `set`, read `documents`, or export; writer cannot bypass the API or forge history

## Limitations

- The database does not parse or validate YAML; validation is external by design.
- One document per schema; there is no multi-model or cross-database bundle.
- The fingerprint includes index names, so renaming an index marks a document stale.
- `p_principal` is a projection parameter, not authentication; callers must be trusted.
- Tested on PostgreSQL 18.4 only.

## License

Apache License 2.0. See [LICENSE](LICENSE) and [NOTICE](NOTICE).
