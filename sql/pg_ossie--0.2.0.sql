-- ---------------------------------------------------------------------------
-- pg_ossie 0.2.0 (adapted fork) -- Ossie document storage for PostgreSQL
--
-- Differences from Snowflake-Labs/pg_ossie 0.1.0 are marked ADAPT.
-- ---------------------------------------------------------------------------

-- ---------------------------------------------------------------------------
-- ADAPT: one current pointer + append-only version history
-- ---------------------------------------------------------------------------
CREATE TABLE ossie.documents (
    schema_name         text        PRIMARY KEY,
    document            text        NOT NULL,
    spec_version        text        NOT NULL,
    document_sha256     text        NOT NULL,
    catalog_fingerprint text,
    validated           boolean     NOT NULL DEFAULT false,
    validator_version   text,
    created_at          timestamptz NOT NULL DEFAULT now(),
    updated_at          timestamptz NOT NULL DEFAULT now(),
    updated_by          text        NOT NULL DEFAULT current_user,
    claimed_by          text
);

COMMENT ON TABLE ossie.documents IS
    'Current Ossie document per schema, bound to the catalog fingerprint it was written against.';

CREATE TABLE ossie.document_versions (
    version_id          bigint      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    schema_name         text        NOT NULL,
    document            text        NOT NULL,
    spec_version        text        NOT NULL,
    document_sha256     text        NOT NULL,
    catalog_fingerprint text,
    validated           boolean     NOT NULL,
    validator_version   text,
    recorded_at         timestamptz NOT NULL DEFAULT now(),
    recorded_by         text        NOT NULL,
    claimed_by          text
);

CREATE INDEX document_versions_schema_idx
    ON ossie.document_versions (schema_name, version_id DESC);

COMMENT ON TABLE ossie.document_versions IS
    'Append-only history of every ossie.set(); never updated or deleted by the extension.';

CREATE OR REPLACE FUNCTION ossie.capture_version()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $fn$
BEGIN
    INSERT INTO ossie.document_versions (
        schema_name, document, spec_version, document_sha256,
        catalog_fingerprint, validated, validator_version,
        recorded_by, claimed_by)
    VALUES (
        NEW.schema_name, NEW.document, NEW.spec_version, NEW.document_sha256,
        NEW.catalog_fingerprint, NEW.validated, NEW.validator_version,
        NEW.updated_by, NEW.claimed_by);
    RETURN NULL;
END;
$fn$;

CREATE TRIGGER documents_capture_version
    AFTER INSERT OR UPDATE ON ossie.documents
    FOR EACH ROW EXECUTE FUNCTION ossie.capture_version();

-- ---------------------------------------------------------------------------
-- ADAPT: closed set of accepted spec versions
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION ossie.spec_versions()
RETURNS text[]
LANGUAGE sql IMMUTABLE PARALLEL SAFE
AS $fn$
    SELECT ARRAY['0.1.1', '0.3.0.dev0']::text[];
$fn$;

CREATE OR REPLACE FUNCTION ossie.version()
RETURNS text
LANGUAGE sql IMMUTABLE PARALLEL SAFE
AS $fn$
    SELECT '0.2.0-adapted';
$fn$;

-- ---------------------------------------------------------------------------
-- ADAPT: canonical catalog fingerprint (logical model, partitions folded in)
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION ossie.catalog_fingerprint(p_schema text)
RETURNS text
LANGUAGE sql STABLE
SET search_path = pg_catalog, pg_temp
AS $fn$
    WITH rel AS (
        SELECT c.oid, c.relname, c.relkind,
               obj_description(c.oid, 'pg_class') AS comment
        FROM pg_class c
        JOIN pg_namespace n ON n.oid = c.relnamespace
        WHERE n.nspname = p_schema
          AND c.relkind IN ('r', 'v', 'm', 'p', 'f')
          AND NOT c.relispartition
    ), lines AS (
        SELECT 'T|' || r.relname || '|' || r.relkind::text || '|' || coalesce(r.comment, '') AS line
        FROM rel r
        UNION ALL
        SELECT 'C|' || r.relname || '|' || a.attnum::text || '|' || a.attname || '|'
               || format_type(a.atttypid, a.atttypmod) || '|' || a.attnotnull::text || '|'
               || coalesce(col_description(a.attrelid, a.attnum), '')
        FROM pg_attribute a
        JOIN rel r ON r.oid = a.attrelid
        WHERE a.attnum > 0 AND NOT a.attisdropped
        UNION ALL
        SELECT 'K|' || r.relname || '|' || con.conname || '|' || con.contype::text || '|'
               || coalesce(array_to_string(con.conkey, ','), '')
        FROM pg_constraint con
        JOIN rel r ON r.oid = con.conrelid
        WHERE con.conparentid = 0
        UNION ALL
        SELECT 'I|' || r.relname || '|' || ic.relname || '|'
               || coalesce(array_to_string(i.indkey, ','), '')
        FROM pg_index i
        JOIN rel r ON r.oid = i.indrelid
        JOIN pg_class ic ON ic.oid = i.indexrelid
        WHERE i.indisunique AND i.indisvalid
    )
    SELECT encode(sha256(convert_to(coalesce(string_agg(line, E'\n' ORDER BY line), ''), 'UTF8')), 'hex')
    FROM lines;
$fn$;

COMMENT ON FUNCTION ossie.catalog_fingerprint(text) IS
    'Stable sha256 over the logical catalog shape of a schema (tables, columns, constraints, indexes; partitions folded into their root).';

-- ---------------------------------------------------------------------------
-- YAML helpers
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION ossie.yaml_quote(p_value text)
RETURNS text
LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE
AS $fn$
    -- ADAPT: also escape \b and \f; drop remaining C0 controls so the YAML stays parseable.
    SELECT '"' ||
        regexp_replace(
            replace(replace(replace(replace(replace(replace(replace(p_value,
                '\', '\\'),
                '"', '\"'),
                E'\n', '\n'),
                E'\r', '\r'),
                E'\t', '\t'),
                E'\b', '\b'),
                E'\f', '\f'),
            '[\x01-\x08\x0B\x0E-\x1F\x7F]', '', 'g')
        || '"';
$fn$;

CREATE OR REPLACE FUNCTION ossie.yaml_name(p_name text, p_upper boolean DEFAULT false)
RETURNS text
LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE
AS $fn$
    SELECT ossie.yaml_quote(CASE WHEN p_upper THEN upper(p_name) ELSE p_name END);
$fn$;

CREATE OR REPLACE FUNCTION ossie.yaml_name_list(p_names text[], p_upper boolean DEFAULT false)
RETURNS text
LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE
AS $fn$
    SELECT '[' || string_agg(ossie.yaml_name(n, p_upper), ', ' ORDER BY ord) || ']'
    FROM unnest(p_names) WITH ORDINALITY AS u(n, ord);
$fn$;

-- ---------------------------------------------------------------------------
-- ADAPT: logical DataType mapping for the 0.3.0.dev0 shape
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION ossie.datatype_for(p_typcategory "char", p_typname text)
RETURNS text
LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE
AS $fn$
    SELECT CASE
        WHEN p_typcategory = 'A' THEN 'Opaque'
        WHEN p_typname = 'bool' THEN 'Boolean'
        WHEN p_typname IN ('int2', 'int4', 'int8', 'oid') THEN 'Integer'
        WHEN p_typname IN ('numeric', 'money') THEN 'Decimal'
        WHEN p_typname IN ('float4', 'float8') THEN 'Float'
        WHEN p_typname = 'date' THEN 'Date'
        WHEN p_typname IN ('time', 'timetz') THEN 'Time'
        WHEN p_typname = 'timestamp' THEN 'DateTime'
        WHEN p_typname = 'timestamptz' THEN 'DateTimeTz'
        WHEN p_typcategory = 'S' THEN 'String'
        WHEN p_typcategory = 'E' THEN 'String'
        ELSE 'Opaque'
    END;
$fn$;

-- ---------------------------------------------------------------------------
-- ADAPT: privilege predicates used by the export
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION ossie.relation_visible(p_principal text, p_relid oid)
RETURNS boolean
LANGUAGE sql STABLE
SET search_path = pg_catalog, pg_temp
AS $fn$
    SELECT p_principal IS NULL
        OR has_table_privilege(p_principal, p_relid, 'SELECT')
        OR EXISTS (
            SELECT 1 FROM pg_attribute a
            WHERE a.attrelid = p_relid
              AND a.attnum > 0
              AND NOT a.attisdropped
              AND has_column_privilege(p_principal, p_relid, a.attnum, 'SELECT'));
$fn$;

CREATE OR REPLACE FUNCTION ossie.column_visible(p_principal text, p_relid oid, p_attnum smallint)
RETURNS boolean
LANGUAGE sql STABLE
SET search_path = pg_catalog, pg_temp
AS $fn$
    SELECT p_principal IS NULL
        OR has_column_privilege(p_principal, p_relid, p_attnum, 'SELECT');
$fn$;

-- ---------------------------------------------------------------------------
-- export_comments
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION ossie.export_comments(
    p_schema            text    DEFAULT 'public',
    p_source_prefix     text    DEFAULT NULL,
    p_upper_names       boolean DEFAULT false,
    p_spec_version      text    DEFAULT '0.1.1',
    p_principal         text    DEFAULT NULL,
    p_include_partitions boolean DEFAULT false
)
RETURNS text
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $fn$
DECLARE
    v_lines        text[] := ARRAY[]::text[];
    v_flat         boolean;
    v_ds_item      text;
    v_ds_body      text;
    v_fld_item     text;
    v_fld_body     text;
    v_rel_head     text;
    v_rel_item     text;
    v_model_desc   text;
    v_source_prefix text;
    v_tables       text[];
    v_first_rel    boolean := true;
    v_first_uq     boolean;
    v_cols         text[];
    v_uq_seen      text[] := ARRAY[]::text[];
    rec_table      record;
    rec_col        record;
    rec_uq         record;
    rec_fk         record;
BEGIN
    IF p_spec_version IS NULL OR p_spec_version <> ALL (ossie.spec_versions()) THEN
        RAISE EXCEPTION 'unsupported Ossie spec version %, supported: %',
            coalesce(p_spec_version, '<null>'), array_to_string(ossie.spec_versions(), ', ')
            USING ERRCODE = 'invalid_parameter_value';
    END IF;

    IF p_principal IS NOT NULL
       AND NOT EXISTS (SELECT 1 FROM pg_roles r WHERE r.rolname = p_principal) THEN
        RAISE EXCEPTION 'principal role % does not exist', p_principal
            USING ERRCODE = 'invalid_parameter_value';
    END IF;

    v_flat := p_spec_version = '0.3.0.dev0';
    IF v_flat THEN
        v_ds_item  := '  ';
        v_ds_body  := '    ';
        v_fld_item := '      ';
        v_fld_body := '        ';
        v_rel_head := '';
        v_rel_item := '  ';
    ELSE
        v_ds_item  := '      ';
        v_ds_body  := '        ';
        v_fld_item := '          ';
        v_fld_body := '            ';
        v_rel_head := '    ';
        v_rel_item := '      ';
    END IF;

    SELECT obj_description(n.oid, 'pg_namespace')
    INTO v_model_desc
    FROM pg_namespace n
    WHERE n.nspname = p_schema;

    v_source_prefix := coalesce(p_source_prefix, current_database() || '.' || p_schema);
    IF p_upper_names THEN
        v_source_prefix := upper(v_source_prefix);
    END IF;

    v_lines := array_append(v_lines, '# Generated by pg_ossie ' || ossie.version()
        || '; validate with the Ossie validator before ossie.set().');
    v_lines := array_append(v_lines, '# Run SELECT ossie.validation_info() for the exact commands.');
    v_lines := array_append(v_lines, '');
    v_lines := array_append(v_lines, 'version: ' || ossie.yaml_quote(p_spec_version));
    v_lines := array_append(v_lines, '');

    IF v_flat THEN
        v_lines := array_append(v_lines, 'name: ' || ossie.yaml_name(p_schema, p_upper_names));
        IF v_model_desc IS NOT NULL THEN
            v_lines := array_append(v_lines, 'description: ' || ossie.yaml_quote(v_model_desc));
        END IF;
        v_lines := array_append(v_lines, '');
        v_lines := array_append(v_lines, 'datasets:');
    ELSE
        v_lines := array_append(v_lines, 'semantic_model:');
        v_lines := array_append(v_lines, '  - name: ' || ossie.yaml_name(p_schema, p_upper_names));
        IF v_model_desc IS NOT NULL THEN
            v_lines := array_append(v_lines, '    description: ' || ossie.yaml_quote(v_model_desc));
        END IF;
        v_lines := array_append(v_lines, '    datasets:');
    END IF;

    -- ADAPT: logical relations only; partitions folded into their root.
    SELECT array_agg(c.relname::text ORDER BY c.relname)
    INTO v_tables
    FROM pg_class c
    JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE n.nspname = p_schema
      AND c.relkind IN ('r', 'v', 'm', 'p', 'f')
      AND (p_include_partitions OR NOT c.relispartition)
      AND (p_principal IS NULL OR ossie.relation_visible(p_principal, c.oid));

    -- ADAPT: fail closed; an empty model must not look like "nothing to see".
    IF v_tables IS NULL THEN
        RAISE EXCEPTION 'no visible relations in schema % for principal %',
            p_schema, coalesce(p_principal, '<all>')
            USING ERRCODE = 'insufficient_privilege';
    END IF;

    FOR rec_table IN
        SELECT c.oid, c.relname, obj_description(c.oid, 'pg_class') AS comment
        FROM pg_class c
        JOIN pg_namespace n ON n.oid = c.relnamespace
        WHERE n.nspname = p_schema
          AND c.relkind IN ('r', 'v', 'm', 'p', 'f')
          AND (p_include_partitions OR NOT c.relispartition)
          AND (p_principal IS NULL OR ossie.relation_visible(p_principal, c.oid))
        ORDER BY c.relname
    LOOP
        v_lines := array_append(v_lines, v_ds_item || '- name: ' || ossie.yaml_name(rec_table.relname, p_upper_names));
        v_lines := array_append(v_lines, v_ds_body || 'source: ' || ossie.yaml_quote(
            v_source_prefix || '.' ||
            CASE WHEN p_upper_names THEN upper(rec_table.relname) ELSE rec_table.relname END));

        -- primary key
        v_cols := NULL;
        SELECT array_agg(a.attname ORDER BY array_position(con.conkey, a.attnum))
        INTO v_cols
        FROM pg_constraint con
        JOIN pg_attribute a ON a.attrelid = con.conrelid AND a.attnum = ANY (con.conkey)
        WHERE con.conrelid = rec_table.oid
          AND con.contype = 'p';

        IF v_cols IS NOT NULL THEN
            v_lines := array_append(v_lines, v_ds_body || 'primary_key: ' || ossie.yaml_name_list(v_cols, p_upper_names));
        END IF;

        -- unique constraints
        v_uq_seen := ARRAY[]::text[];
        v_first_uq := true;
        FOR rec_uq IN
            SELECT array_agg(a.attname ORDER BY array_position(con.conkey, a.attnum)) AS cols
            FROM pg_constraint con
            JOIN pg_attribute a ON a.attrelid = con.conrelid AND a.attnum = ANY (con.conkey)
            WHERE con.conrelid = rec_table.oid
              AND con.contype = 'u'
            GROUP BY con.oid
            ORDER BY con.oid
        LOOP
            IF v_first_uq THEN
                v_lines := array_append(v_lines, v_ds_body || 'unique_keys:');
                v_first_uq := false;
            END IF;
            v_lines := array_append(v_lines, v_ds_body || '  - ' || ossie.yaml_name_list(rec_uq.cols, p_upper_names));
            v_uq_seen := v_uq_seen || array_to_string(rec_uq.cols, ',');
        END LOOP;

        -- ADAPT: standalone unique indexes are unique keys too (very common in real schemas)
        FOR rec_uq IN
            SELECT array_agg(a.attname ORDER BY k.ord) AS cols
            FROM pg_index i
            CROSS JOIN LATERAL unnest(i.indkey) WITH ORDINALITY AS k(attnum, ord)
            JOIN pg_attribute a ON a.attrelid = i.indrelid AND a.attnum = k.attnum
            WHERE i.indrelid = rec_table.oid
              AND i.indisunique
              AND i.indisvalid
              AND NOT i.indisprimary
              AND i.indexprs IS NULL
              AND i.indpred IS NULL
              AND NOT EXISTS (SELECT 1 FROM pg_constraint con WHERE con.conindid = i.indexrelid)
            GROUP BY i.indexrelid
            ORDER BY i.indexrelid
        LOOP
            CONTINUE WHEN array_to_string(rec_uq.cols, ',') = ANY (v_uq_seen);
            IF v_first_uq THEN
                v_lines := array_append(v_lines, v_ds_body || 'unique_keys:');
                v_first_uq := false;
            END IF;
            v_lines := array_append(v_lines, v_ds_body || '  - ' || ossie.yaml_name_list(rec_uq.cols, p_upper_names));
            v_uq_seen := v_uq_seen || array_to_string(rec_uq.cols, ',');
        END LOOP;

        IF rec_table.comment IS NOT NULL THEN
            v_lines := array_append(v_lines, v_ds_body || 'description: ' || ossie.yaml_quote(rec_table.comment));
        END IF;

        v_lines := array_append(v_lines, v_ds_body || 'fields:');

        FOR rec_col IN
            SELECT a.attname,
                   a.attnum,
                   t.typcategory,
                   t.typname,
                   col_description(a.attrelid, a.attnum) AS comment
            FROM pg_attribute a
            JOIN pg_type t ON t.oid = a.atttypid
            WHERE a.attrelid = rec_table.oid
              AND a.attnum > 0
              AND NOT a.attisdropped
              AND (p_principal IS NULL OR ossie.column_visible(p_principal, a.attrelid, a.attnum))
            ORDER BY a.attnum
        LOOP
            v_lines := array_append(v_lines, v_fld_item || '- name: ' || ossie.yaml_name(rec_col.attname, p_upper_names));
            v_lines := array_append(v_lines, v_fld_body || 'expression:');
            IF v_flat THEN
                v_lines := array_append(v_lines, v_fld_body || '  sql: '
                    || ossie.yaml_name(rec_col.attname, p_upper_names));
                v_lines := array_append(v_lines, v_fld_body || 'datatype: '
                    || ossie.datatype_for(rec_col.typcategory, rec_col.typname));
            ELSE
                v_lines := array_append(v_lines, v_fld_body || '  dialects:');
                v_lines := array_append(v_lines, v_fld_body || '    - dialect: ANSI_SQL');
                v_lines := array_append(v_lines, v_fld_body || '      expression: '
                    || ossie.yaml_name(rec_col.attname, p_upper_names));
            END IF;

            IF rec_col.typcategory = 'D' THEN
                v_lines := array_append(v_lines, v_fld_body || 'dimension:');
                v_lines := array_append(v_lines, v_fld_body || '  is_time: true');
            ELSIF rec_col.typcategory <> 'N' THEN
                v_lines := array_append(v_lines, v_fld_body || 'dimension:');
                v_lines := array_append(v_lines, v_fld_body || '  is_time: false');
            END IF;

            IF rec_col.comment IS NOT NULL THEN
                v_lines := array_append(v_lines, v_fld_body || 'description: ' || ossie.yaml_quote(rec_col.comment));
            END IF;
        END LOOP;
    END LOOP;

    -- relationships: only parent constraints between visible relations
    FOR rec_fk IN
        SELECT con.conname,
               src.relname AS from_table,
               tgt.relname AS to_table,
               array_agg(sa.attname ORDER BY k.ord) AS from_cols,
               array_agg(ta.attname ORDER BY k.ord) AS to_cols
        FROM pg_constraint con
        JOIN pg_class src ON src.oid = con.conrelid
        JOIN pg_class tgt ON tgt.oid = con.confrelid
        JOIN pg_namespace n ON n.oid = src.relnamespace
        CROSS JOIN LATERAL unnest(con.conkey, con.confkey) WITH ORDINALITY AS k(sa_num, ta_num, ord)
        JOIN pg_attribute sa ON sa.attrelid = con.conrelid AND sa.attnum = k.sa_num
        JOIN pg_attribute ta ON ta.attrelid = con.confrelid AND ta.attnum = k.ta_num
        WHERE n.nspname = p_schema
          AND con.contype = 'f'
          AND con.conparentid = 0
          AND src.relname = ANY (v_tables)
          AND tgt.relname = ANY (v_tables)
        GROUP BY con.oid, con.conname, src.relname, tgt.relname
        ORDER BY src.relname, con.conname
    LOOP
        IF v_first_rel THEN
            v_lines := array_append(v_lines, v_rel_head || 'relationships:');
            v_first_rel := false;
        END IF;
        v_lines := array_append(v_lines, v_rel_item || '- name: '
            || ossie.yaml_name(rec_fk.from_table || '_' || rec_fk.conname, p_upper_names));
        v_lines := array_append(v_lines, v_rel_item || '  from: ' || ossie.yaml_name(rec_fk.from_table, p_upper_names));
        v_lines := array_append(v_lines, v_rel_item || '  to: ' || ossie.yaml_name(rec_fk.to_table, p_upper_names));
        v_lines := array_append(v_lines, v_rel_item || '  from_columns: '
            || ossie.yaml_name_list(rec_fk.from_cols, p_upper_names));
        v_lines := array_append(v_lines, v_rel_item || '  to_columns: '
            || ossie.yaml_name_list(rec_fk.to_cols, p_upper_names));
    END LOOP;

    RETURN array_to_string(v_lines, E'\n');
END;
$fn$;

-- ---------------------------------------------------------------------------
-- set / get / list / delete
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION ossie.set(
    p_schema            text,
    p_document          text,
    p_updated_by        text    DEFAULT NULL,
    p_validated         boolean DEFAULT false,
    p_spec_version      text    DEFAULT NULL,
    p_validator_version text    DEFAULT NULL
)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $fn$
DECLARE
    v_spec text := coalesce(p_spec_version, '0.1.1');
BEGIN
    IF p_schema IS NULL OR btrim(p_schema) = '' THEN
        RAISE EXCEPTION 'schema name must not be empty' USING ERRCODE = 'invalid_parameter_value';
    END IF;

    IF NOT EXISTS (SELECT 1 FROM pg_namespace n WHERE n.nspname = p_schema) THEN
        RAISE EXCEPTION 'schema % does not exist', p_schema USING ERRCODE = 'invalid_schema_name';
    END IF;

    IF p_document IS NULL OR btrim(p_document) = '' THEN
        RAISE EXCEPTION 'document must not be empty' USING ERRCODE = 'invalid_parameter_value';
    END IF;

    IF v_spec <> ALL (ossie.spec_versions()) THEN
        RAISE EXCEPTION 'unsupported Ossie spec version %, supported: %',
            v_spec, array_to_string(ossie.spec_versions(), ', ')
            USING ERRCODE = 'invalid_parameter_value';
    END IF;

    IF NOT p_validated
       AND coalesce(current_setting('ossie.warn_on_set', true), 'on') <> 'off' THEN
        RAISE WARNING 'ossie.set() does not validate YAML. Validate with the Ossie validator before storing; see ossie.validation_info().';
    END IF;

    INSERT INTO ossie.documents (
        schema_name, document, spec_version, document_sha256,
        catalog_fingerprint, validated, validator_version, updated_by, claimed_by)
    VALUES (
        p_schema, p_document, v_spec,
        encode(sha256(convert_to(p_document, 'UTF8')), 'hex'),
        ossie.catalog_fingerprint(p_schema),
        p_validated, p_validator_version, session_user, p_updated_by)
    ON CONFLICT (schema_name) DO UPDATE
        SET document            = EXCLUDED.document,
            spec_version        = EXCLUDED.spec_version,
            document_sha256     = EXCLUDED.document_sha256,
            catalog_fingerprint = EXCLUDED.catalog_fingerprint,
            validated           = EXCLUDED.validated,
            validator_version   = EXCLUDED.validator_version,
            updated_at          = now(),
            updated_by          = EXCLUDED.updated_by,
            claimed_by          = EXCLUDED.claimed_by;
END;
$fn$;

CREATE OR REPLACE FUNCTION ossie.get(p_schema text)
RETURNS text
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $fn$
    SELECT document FROM ossie.documents WHERE schema_name = p_schema;
$fn$;

CREATE OR REPLACE FUNCTION ossie.get_meta(p_schema text)
RETURNS TABLE (
    schema_name         text,
    spec_version        text,
    document_sha256     text,
    catalog_fingerprint text,
    validated           boolean,
    validator_version   text,
    created_at          timestamptz,
    updated_at          timestamptz,
    updated_by          text,
    claimed_by          text,
    is_stale            boolean
)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $fn$
    SELECT d.schema_name, d.spec_version, d.document_sha256, d.catalog_fingerprint,
           d.validated, d.validator_version, d.created_at, d.updated_at,
           d.updated_by, d.claimed_by,
           d.catalog_fingerprint IS DISTINCT FROM ossie.catalog_fingerprint(d.schema_name)
    FROM ossie.documents d
    WHERE d.schema_name = p_schema;
$fn$;

-- ADAPT: freshness gate for context packs / agent runs
CREATE OR REPLACE FUNCTION ossie.is_stale(p_schema text)
RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $fn$
    SELECT coalesce(
        (SELECT d.catalog_fingerprint IS DISTINCT FROM ossie.catalog_fingerprint(d.schema_name)
         FROM ossie.documents d
         WHERE d.schema_name = p_schema),
        false);
$fn$;

CREATE OR REPLACE FUNCTION ossie.delete(p_schema text)
RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $fn$
DECLARE
    rows_deleted integer;
BEGIN
    DELETE FROM ossie.documents WHERE schema_name = p_schema;
    GET DIAGNOSTICS rows_deleted = ROW_COUNT;
    RETURN rows_deleted > 0;
END;
$fn$;

CREATE OR REPLACE FUNCTION ossie.list()
RETURNS TABLE (
    schema_name         text,
    spec_version        text,
    document_sha256     text,
    catalog_fingerprint text,
    validated           boolean,
    updated_at          timestamptz,
    updated_by          text,
    is_stale            boolean
)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $fn$
    SELECT d.schema_name, d.spec_version, d.document_sha256, d.catalog_fingerprint,
           d.validated, d.updated_at, d.updated_by,
           d.catalog_fingerprint IS DISTINCT FROM ossie.catalog_fingerprint(d.schema_name)
    FROM ossie.documents d
    ORDER BY d.schema_name;
$fn$;

CREATE OR REPLACE FUNCTION ossie.history(p_schema text)
RETURNS TABLE (
    version_id          bigint,
    spec_version        text,
    document_sha256     text,
    catalog_fingerprint text,
    validated           boolean,
    recorded_at         timestamptz,
    recorded_by         text,
    claimed_by          text
)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $fn$
    SELECT v.version_id, v.spec_version, v.document_sha256, v.catalog_fingerprint,
           v.validated, v.recorded_at, v.recorded_by, v.claimed_by
    FROM ossie.document_versions v
    WHERE v.schema_name = p_schema
    ORDER BY v.version_id DESC;
$fn$;

-- ---------------------------------------------------------------------------
-- validation_info (unchanged content, refreshed wording)
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION ossie.validation_info()
RETURNS text
LANGUAGE sql IMMUTABLE PARALLEL SAFE
AS $fn$
    SELECT $info$
pg_ossie stores Ossie YAML but does not validate it. Before calling ossie.set(), validate your document with the official Ossie validator:

  git clone https://github.com/apache/ossie.git
  pip install pyyaml jsonschema sqlglot
  python ossie/validation/validate.py your_model.yaml

Validator: https://github.com/apache/ossie/tree/main/validation
Schema:    https://github.com/apache/ossie/blob/main/core-spec/ossie-schema.json

Pin the spec version you validated (0.1.1 or 0.3.0.dev0) in ossie.set(..., p_spec_version => ...).
To silence the ossie.set() reminder in this session: SET ossie.warn_on_set = off;
To skip the reminder for one write after validating: ossie.set(..., p_validated => true)
$info$;
$fn$;

-- ---------------------------------------------------------------------------
-- ADAPT: no implicit PUBLIC surface
-- ---------------------------------------------------------------------------
REVOKE ALL ON SCHEMA ossie FROM PUBLIC;
REVOKE EXECUTE ON ALL FUNCTIONS IN SCHEMA ossie FROM PUBLIC;

COMMENT ON SCHEMA ossie IS
    'Ossie semantic-model documents. No PUBLIC access: grant USAGE and EXECUTE to explicit reader/writer roles; no table grants are needed.';
