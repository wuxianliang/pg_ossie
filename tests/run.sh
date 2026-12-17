#!/usr/bin/env bash
# Self-contained test run: throwaway cluster, direct SQL load, assertions,
# and privilege checks. Requires PostgreSQL 11+ binaries (PG_BINDIR or pg_config).
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo="$(cd "$here/.." && pwd)"
bindir="${PG_BINDIR:-$(pg_config --bindir)}"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/pg_ossie.XXXXXX")"
port="${PGTEST_PORT:-$(( 20000 + RANDOM % 20000 ))}"
failures=0

cleanup() {
    if [ -f "$tmp/data/postmaster.pid" ]; then
        "$bindir/pg_ctl" -D "$tmp/data" -m immediate stop >/dev/null 2>&1 || true
    fi
    rm -rf "$tmp"
}
trap cleanup EXIT

fail() { echo "FAIL: $*" >&2; failures=$((failures + 1)); }

"$bindir/initdb" -D "$tmp/data" -U postgres -A trust --no-locale -E UTF8 >/dev/null
"$bindir/pg_ctl" -D "$tmp/data" -l "$tmp/server.log" \
    -o "-p $port -k $tmp -c listen_addresses=''" -w start >/dev/null

export PGHOST="$tmp" PGPORT="$port" PGUSER=postgres
psql="$bindir/psql -X -q -v ON_ERROR_STOP=1 -d ossie_test"

"$bindir/createdb" ossie_test
$psql -c "CREATE SCHEMA ossie;"
tail -n +2 "$repo/sql/pg_ossie--0.2.0.sql" | $psql

$psql -f "$here/fixture.sql"
$psql -f "$here/assertions.sql"

# ---- privilege checks -------------------------------------------------------
$psql -c "SELECT ossie.set('demo', 'seed-doc', p_validated => true);" >/dev/null

value() { $psql -At -c "$1" | tail -n 1; }
expect_value() {
    local got expected desc="$1"
    got="$(value "$2")"
    expected="$3"
    [ "$got" = "$expected" ] || fail "$desc (got '$got', want '$expected')"
}
expect_denied() {
    local desc="$1" sql="$2"
    if $psql -At -c "$sql" >/dev/null 2>&1; then
        fail "$desc (expected permission denied)"
    fi
}

expect_value "reader can read through ossie.get" \
    "SET ROLE ossie_test_reader; SELECT ossie.get('demo');" "seed-doc"
expect_value "reader sees list() rows" \
    "SET ROLE ossie_test_reader; SELECT count(*) FROM ossie.list();" "1"
expect_value "reader sees is_stale" \
    "SET ROLE ossie_test_reader; SELECT ossie.is_stale('demo');" "f"
expect_denied "reader cannot call ossie.set" \
    "SET ROLE ossie_test_reader; SELECT ossie.set('demo', 'x');"
expect_denied "reader cannot read ossie.documents directly" \
    "SET ROLE ossie_test_reader; SELECT count(*) FROM ossie.documents;"
expect_denied "reader cannot call the exporter" \
    "SET ROLE ossie_test_reader; SELECT ossie.export_comments('demo');"

$psql -c "SET client_min_messages = warning; DROP OWNED BY ossie_test_writer;" >/dev/null 2>&1 || true
$psql -c "SET client_min_messages = warning; DROP ROLE IF EXISTS ossie_test_writer;" >/dev/null
$psql -c "CREATE ROLE ossie_test_writer;" >/dev/null
$psql -c "GRANT USAGE ON SCHEMA ossie TO ossie_test_writer;" >/dev/null
$psql -c "GRANT EXECUTE ON FUNCTION ossie.set(text, text, text, boolean, text, text), ossie.delete(text) TO ossie_test_writer;" >/dev/null

$psql -At -c "SET ROLE ossie_test_writer; SELECT ossie.set('demo', 'writer-doc', p_updated_by => 'claimed-by-agent', p_validated => true);" >/dev/null
expect_value "writer can write through the API" \
    "SELECT document FROM ossie.documents WHERE schema_name = 'demo';" "writer-doc"
expect_value "updated_by is the login identity" \
    "SELECT updated_by FROM ossie.documents WHERE schema_name = 'demo';" "postgres"
expect_value "caller claim is kept separately" \
    "SELECT claimed_by FROM ossie.documents WHERE schema_name = 'demo';" "claimed-by-agent"

expect_denied "writer cannot bypass the API with direct DML" \
    "SET ROLE ossie_test_writer; INSERT INTO ossie.documents (schema_name, document, spec_version, document_sha256) VALUES ('x', 'y', '0.1.1', 'z');"
expect_denied "writer cannot forge history" \
    "SET ROLE ossie_test_writer; INSERT INTO ossie.document_versions (schema_name, document, spec_version, document_sha256, validated, recorded_by) VALUES ('x', 'y', '0.1.1', 'z', true, 'me');"

versions="$(value "SELECT count(*) FROM ossie.history('demo');")"
[ "$versions" -ge 4 ] || fail "history should keep every write (got $versions)"

$psql -c "DROP OWNED BY ossie_test_writer;" >/dev/null
$psql -c "DROP ROLE ossie_test_writer;" >/dev/null

if [ "$failures" -ne 0 ]; then
    echo "$failures check(s) failed" >&2
    exit 1
fi
echo "all checks passed"
