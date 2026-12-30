#!/usr/bin/env bash
# Applies the migrations that are not applied yet, each in one transaction together with
# its entry in the list. Same table as the Supabase CLI, so either can continue.
set -euo pipefail
sql() { psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -qtA "$@"; }

sql -c "set client_min_messages = warning;
  create schema if not exists supabase_migrations;
  create table if not exists supabase_migrations.schema_migrations (version text primary key, statements text[], name text)"
applied=0
for file in supabase/migrations/*.sql; do
  base=$(basename "$file" .sql)
  version=${base%%_*}
  [ -z "$(sql -c "select 1 from supabase_migrations.schema_migrations where version = '$version'")" ] || continue
  sql -1 -f "$file" -c "insert into supabase_migrations.schema_migrations (version, name) values ('$version', '${base#*_}')"
  applied=$((applied + 1))
done
# The API learns about new tables and functions from this.
sql -c "notify pgrst, 'reload schema'"
echo "$applied migrations applied, $(sql -c 'select count(*) from supabase_migrations.schema_migrations') in total"
