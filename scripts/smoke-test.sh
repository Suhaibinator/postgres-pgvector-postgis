#!/usr/bin/env bash
# Starts an image built from postgres/Dockerfile and checks that PostgreSQL and
# every bundled extension are the versions the Dockerfile pins and work.
#
# Usage: scripts/smoke-test.sh <image>
set -euo pipefail

image="${1:?usage: $0 <image>}"
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
dockerfile="$root/postgres/Dockerfile"
container="pg-smoke-test-$$"

pinned() {
    sed -n "s/^ARG $1=//p" "$dockerfile"
}

pg_major="$(pinned PG_MAJOR)"
pgvector_version="$(pinned PGVECTOR_VERSION)"
pg_search_version="$(pinned PG_SEARCH_VERSION)"
postgis_version="$(pinned POSTGIS_DEB_VERSION | sed 's/+.*//')"

cleanup() {
    docker rm -f "$container" >/dev/null 2>&1 || true
}
trap cleanup EXIT

docker run -d --name "$container" -e POSTGRES_PASSWORD=smoke-test "$image" >/dev/null

# The entrypoint runs a temporary server for init scripts and restarts it, so
# wait for the init log line before trusting pg_isready.
for _ in $(seq 1 90); do
    if docker logs "$container" 2>&1 | grep -q "PostgreSQL init process complete" &&
        docker exec "$container" pg_isready -U postgres -q; then
        break
    fi
    sleep 2
done
docker exec "$container" pg_isready -U postgres -q || {
    docker logs "$container"
    echo "smoke test: server did not become ready" >&2
    exit 1
}

psql() {
    docker exec -i "$container" psql -U postgres -v ON_ERROR_STOP=1 -Atq "$@"
}

fail=0
expect() {
    local what="$1" want="$2" got="$3"
    if [[ "$got" == "$want" ]]; then
        echo "ok   $what = $got"
    else
        echo "FAIL $what: want $want, got $got" >&2
        fail=1
    fi
}

expect "postgres major" "$pg_major" "$(psql -c 'SHOW server_version_num' | cut -c1-2)"
expect "shared_preload_libraries" "pg_search" "$(psql -c 'SHOW shared_preload_libraries')"
expect "vector" "$pgvector_version" "$(psql -c "SELECT extversion FROM pg_extension WHERE extname = 'vector'")"
expect "postgis" "$postgis_version" "$(psql -c "SELECT extversion FROM pg_extension WHERE extname = 'postgis'")"
expect "pg_search" "$pg_search_version" "$(psql -c "SELECT extversion FROM pg_extension WHERE extname = 'pg_search'")"

# Exercise each extension: an HNSW nearest-neighbour query, a BM25 search and
# a PostGIS function.
psql <<'SQL'
CREATE TABLE smoke (
    id serial PRIMARY KEY,
    body text NOT NULL,
    embedding vector(3) NOT NULL,
    location geometry(Point, 4326) NOT NULL
);
INSERT INTO smoke (body, embedding, location) VALUES
    ('hello world', '[1,2,3]', ST_SetSRID(ST_MakePoint(1, 2), 4326)),
    ('goodbye', '[3,2,1]', ST_SetSRID(ST_MakePoint(3, 4), 4326));
CREATE INDEX smoke_embedding ON smoke USING hnsw (embedding vector_l2_ops);
CREATE INDEX smoke_bm25 ON smoke USING bm25 (id, body);
SQL

expect "hnsw nearest neighbour" "1" "$(psql -c "SET enable_seqscan = off; SELECT id FROM smoke ORDER BY embedding <-> '[1,2,2]' LIMIT 1")"
expect "bm25 search" "1" "$(psql -c "SELECT id FROM smoke WHERE body @@@ 'hello'")"
expect "postgis" "POINT(3 4)" "$(psql -c "SELECT ST_AsText(location) FROM smoke WHERE id = 2")"

exit "$fail"
