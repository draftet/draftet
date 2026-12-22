#!/usr/bin/env bash
# Runs the apps load test (`apps_load_test.exs`) on a Postgres of its own, with
# pg_stat_statements and auto_explain loaded, in a fresh copy of the seeded apps each run. Its
# container and the seeded templates stay for the next run. Arguments go to `mix test`;
# `LOAD_*` variables set the sizes.
set -euo pipefail
cd "$(dirname "$0")/../.."

container=${LOAD_PG_CONTAINER:-apps-load-postgres-$(pwd | md5sum | cut -c1-8)}

if ! docker container inspect "$container" >/dev/null 2>&1; then
  docker run -d --name "$container" --shm-size=1g \
    -e POSTGRES_USER=postgres -e POSTGRES_PASSWORD=postgres -p 127.0.0.1::5432 \
    postgres:17-alpine \
    -c shared_preload_libraries=pg_stat_statements,auto_explain \
    -c pg_stat_statements.max=10000 -c pg_stat_statements.track=all \
    -c track_io_timing=on -c max_connections=200 \
    -c shared_buffers=1GB -c effective_cache_size=3GB -c work_mem=16MB \
    -c auto_explain.log_min_duration=50ms -c auto_explain.log_analyze=on \
    -c auto_explain.log_timing=off -c auto_explain.log_buffers=on \
    -c auto_explain.log_nested_statements=on >/dev/null
fi

docker start "$container" >/dev/null
until docker exec "$container" pg_isready -U postgres -q; do sleep 0.5; done
psql() { docker exec -i "$container" psql -U postgres -qAt "$@"; }

export LOAD_PG_CONTAINER=$container
export LOAD_PG_PORT=$(docker port "$container" 5432/tcp | head -1 | sed 's/.*://')
export LOAD_POOL_SIZE=${LOAD_POOL_SIZE:-20}
export MIX_TEST_PARTITION=_apps_load
export MIX_ENV=test

# The seeded apps, per sizes, migrations and seeding code: a template each run copies.
seed=apps_load_seed_$({
  env | grep -E '^LOAD_(SMALL|BIG)_(APPS|ROWS|PEOPLE)=' | sort
  ls priv/repo/migrations
  sed -n '/# --- seeding/,/# --- measuring/p' test/load/apps_load_test.exs
} | md5sum | cut -c1-12)

mix compile >/dev/null
drop() { psql -c "DROP DATABASE IF EXISTS backend_test_apps_load WITH (FORCE)"; }
drop

if [ -z "$(psql -c "SELECT 1 FROM pg_database WHERE datname = '$seed'")" ]; then
  LOAD_MODE=seed mix test test/load/apps_load_test.exs --only load
  psql -c "CREATE DATABASE $seed TEMPLATE backend_test_apps_load"
  drop
fi

psql -c "CREATE DATABASE backend_test_apps_load TEMPLATE $seed"
LOAD_MODE=${LOAD_MODE:-run} exec mix test test/load/apps_load_test.exs --only load "$@"
