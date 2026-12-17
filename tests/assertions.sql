-- Behavioural assertions for the adapted exporter/storage.
-- Run against a database that already has the fixture loaded.
\set ON_ERROR_STOP on
SET client_min_messages = warning;

CREATE OR REPLACE FUNCTION pg_temp.occ(haystack text, needle text)
RETURNS integer
LANGUAGE sql IMMUTABLE
AS $f$
    SELECT CASE WHEN length(needle) = 0 THEN 0
                ELSE (length(haystack) - length(replace(haystack, needle, ''))) / length(needle) END;
$f$;

CREATE OR REPLACE FUNCTION pg_temp.assert_eq(p_actual anyelement, p_expected anyelement, p_msg text)
RETURNS void
LANGUAGE plpgsql
AS $f$
BEGIN
    IF p_actual IS DISTINCT FROM p_expected THEN
        RAISE EXCEPTION 'assertion failed: % (actual=%, expected=%)',
            p_msg, p_actual, p_expected;
    END IF;
END;
$f$;

-- ---------------------------------------------------------------------------
-- 0.1.1 shape: partitions folded, unique index kept, relationship names unique
-- ---------------------------------------------------------------------------
DO $t$
DECLARE
    y text := ossie.export_comments('demo', p_source_prefix => 'demo.public');
BEGIN
    PERFORM pg_temp.assert_eq(position('version: "0.1.1"' in y) > 0, true, '0.1.1 version line');
    PERFORM pg_temp.assert_eq(position('semantic_model:' in y) > 0, true, '0.1.1 wrapper');
    PERFORM pg_temp.assert_eq(pg_temp.occ(y, 'source: "demo.public.'), 4,
        'four logical datasets (partitions folded)');
    PERFORM pg_temp.assert_eq(pg_temp.occ(y, 'from_columns:'), 2, 'two parent FKs');
    PERFORM pg_temp.assert_eq(pg_temp.occ(y, 'unique_keys:'), 1, 'standalone unique index kept');
    PERFORM pg_temp.assert_eq(position('orders_2025' in y), 0, 'partition child not exported');
    PERFORM pg_temp.assert_eq(pg_temp.occ(y, 'orders_orders_customer_id_fkey'), 1,
        'relationship name is unique');
    PERFORM pg_temp.assert_eq(position('datatype:' in y), 0, '0.1.1 has no datatype');
END
$t$;

-- ---------------------------------------------------------------------------
-- 0.3.0.dev0 shape
-- ---------------------------------------------------------------------------
DO $t$
DECLARE
    y text := ossie.export_comments('demo', p_source_prefix => 'demo.public',
                                    p_spec_version => '0.3.0.dev0');
BEGIN
    PERFORM pg_temp.assert_eq(position('version: "0.3.0.dev0"' in y) > 0, true, 'flat version line');
    PERFORM pg_temp.assert_eq(pg_temp.occ(y, 'semantic_model:'), 0, 'no legacy wrapper');
    PERFORM pg_temp.assert_eq(position(E'\ndatasets:' in y) > 0, true, 'root-level datasets');
    PERFORM pg_temp.assert_eq(position('name: "demo"' in y) > 0, true, 'root-level name');
    PERFORM pg_temp.assert_eq(position('sql: "id"' in y) > 0, true, 'expression.sql');
    PERFORM pg_temp.assert_eq(position('datatype: Integer' in y) > 0, true, 'Integer mapping');
    PERFORM pg_temp.assert_eq(position('datatype: DateTimeTz' in y) > 0, true, 'DateTimeTz mapping');
    PERFORM pg_temp.assert_eq(position('datatype: Opaque' in y) > 0, true, 'array maps to Opaque');
END
$t$;

-- ---------------------------------------------------------------------------
-- Principal-filtered export
-- ---------------------------------------------------------------------------
DROP ROLE IF EXISTS ossie_test_reader;
CREATE ROLE ossie_test_reader LOGIN;
GRANT USAGE ON SCHEMA demo TO ossie_test_reader;
GRANT SELECT (id, email) ON demo.customers TO ossie_test_reader;
GRANT USAGE ON SCHEMA ossie TO ossie_test_reader;
GRANT EXECUTE ON FUNCTION ossie.get(text), ossie.list(), ossie.get_meta(text),
                            ossie.is_stale(text), ossie.history(text)
    TO ossie_test_reader;

DO $t$
DECLARE
    y text := ossie.export_comments('demo', p_source_prefix => 'demo.public',
                                    p_principal => 'ossie_test_reader');
BEGIN
    PERFORM pg_temp.assert_eq(pg_temp.occ(y, 'source: "demo.public.'), 1, 'one visible dataset');
    PERFORM pg_temp.assert_eq(position('order_lines' in y), 0, 'invisible dataset filtered');
    PERFORM pg_temp.assert_eq(pg_temp.occ(y, 'from_columns:'), 0, 'no relationships to invisible datasets');
    PERFORM pg_temp.assert_eq(position('Full Name' in y), 0, 'unprivileged column filtered');
    PERFORM pg_temp.assert_eq(position('email' in y) > 0, true, 'privileged column kept');
END
$t$;

DROP ROLE IF EXISTS ossie_test_nogrant;
CREATE ROLE ossie_test_nogrant;
GRANT USAGE ON SCHEMA demo TO ossie_test_nogrant;

DO $t$
BEGIN
    BEGIN
        PERFORM ossie.export_comments('demo', p_principal => 'ossie_test_nogrant');
        RAISE EXCEPTION 'expected insufficient_privilege for a principal with no table grants';
    EXCEPTION WHEN insufficient_privilege THEN NULL;
    END;
END
$t$;

-- ---------------------------------------------------------------------------
-- YAML quoting
-- ---------------------------------------------------------------------------
DO $t$
BEGIN
    PERFORM pg_temp.assert_eq(ossie.yaml_quote('a"b\c'), '"a\"b\\c"', 'quotes and backslashes escaped');
    PERFORM pg_temp.assert_eq(position(chr(1) in ossie.yaml_quote('a' || chr(1) || 'b')), 0,
        'C0 controls stripped');
END
$t$;

-- ---------------------------------------------------------------------------
-- Catalog fingerprint: deterministic, partition-insensitive, DDL-sensitive
-- ---------------------------------------------------------------------------
CREATE TEMP TABLE fp AS SELECT ossie.catalog_fingerprint('demo') AS before;

DO $t$
BEGIN
    PERFORM pg_temp.assert_eq(length((SELECT before FROM fp)), 64, 'sha256 hex length');
    PERFORM pg_temp.assert_eq(ossie.catalog_fingerprint('demo') = (SELECT before FROM fp), true,
        'fingerprint is deterministic');
END
$t$;

CREATE TABLE demo.orders_2027 PARTITION OF demo.orders
    FOR VALUES FROM ('2027-01-01') TO ('2028-01-01');

DO $t$
BEGIN
    PERFORM pg_temp.assert_eq(ossie.catalog_fingerprint('demo') = (SELECT before FROM fp), true,
        'adding a partition does not change the fingerprint');
END
$t$;

DROP TABLE demo.orders_2027 CASCADE;

ALTER TABLE demo.customers ADD COLUMN loyalty_tier text;

DO $t$
BEGIN
    PERFORM pg_temp.assert_eq(ossie.catalog_fingerprint('demo') <> (SELECT before FROM fp), true,
        'adding a column changes the fingerprint');
END
$t$;

-- ---------------------------------------------------------------------------
-- Storage lifecycle
-- ---------------------------------------------------------------------------
DO $t$
DECLARE
    y text := ossie.export_comments('demo', p_source_prefix => 'demo.public');
    m record;
BEGIN
    PERFORM ossie.set('demo', y, p_validated => true);
    PERFORM pg_temp.assert_eq(ossie.get('demo'), y, 'set/get roundtrip');
    SELECT * INTO m FROM ossie.get_meta('demo');
    PERFORM pg_temp.assert_eq(m.document_sha256 ~ '^[0-9a-f]{64}$', true, 'document hash stored');
    PERFORM pg_temp.assert_eq(m.validated, true, 'validated flag');
    PERFORM pg_temp.assert_eq(m.is_stale, false, 'fresh right after set');
    PERFORM pg_temp.assert_eq(ossie.is_stale('demo'), false, 'is_stale false');
END
$t$;

ALTER TABLE demo.customers ADD COLUMN last_seen timestamptz;

DO $t$
BEGIN
    PERFORM pg_temp.assert_eq(ossie.is_stale('demo'), true, 'stale after DDL');
END
$t$;

DO $t$
DECLARE
    y text := ossie.export_comments('demo', p_source_prefix => 'demo.public');
BEGIN
    PERFORM ossie.set('demo', y, p_validated => true);
    PERFORM pg_temp.assert_eq(ossie.is_stale('demo'), false, 'fresh after re-set');
    PERFORM pg_temp.assert_eq((SELECT count(*) FROM ossie.history('demo')), 2::bigint,
        'append-only history has two versions');
END
$t$;

-- ---------------------------------------------------------------------------
-- Delete removes the pointer but keeps history
-- ---------------------------------------------------------------------------
DO $t$
BEGIN
    PERFORM pg_temp.assert_eq(ossie.delete('demo'), true, 'delete returns true');
    PERFORM pg_temp.assert_eq(ossie.get('demo') IS NULL, true, 'document removed');
    PERFORM pg_temp.assert_eq((SELECT count(*) FROM ossie.history('demo')), 2::bigint,
        'history retained after delete');
END
$t$;

-- ---------------------------------------------------------------------------
-- Rejections
-- ---------------------------------------------------------------------------
DO $t$
BEGIN
    BEGIN
        PERFORM ossie.set('demo', 'x', p_spec_version => '9.9.9');
        RAISE EXCEPTION 'expected invalid_parameter_value for an unknown spec version';
    EXCEPTION WHEN invalid_parameter_value THEN NULL;
    END;

    BEGIN
        PERFORM ossie.set('no_such_schema', 'x');
        RAISE EXCEPTION 'expected invalid_schema_name';
    EXCEPTION WHEN invalid_schema_name THEN NULL;
    END;

    BEGIN
        PERFORM ossie.set('demo', '   ');
        RAISE EXCEPTION 'expected invalid_parameter_value for an empty document';
    EXCEPTION WHEN invalid_parameter_value THEN NULL;
    END;
END
$t$;
