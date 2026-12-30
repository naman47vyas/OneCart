# Shared by seed.sh and demo.sh.

die() { echo "error: $*" >&2; exit 1; }

need() {
  local tool
  for tool in "$@"; do command -v "$tool" >/dev/null || die "$tool is not installed"; done
}

# Runs SQL from stdin against DATABASE_URL. Without a local psql it borrows one from
# Docker, which Supabase needs anyway.
run_sql() {
  local psql=(psql)
  command -v psql >/dev/null || need docker
  command -v psql >/dev/null || psql=(docker run --quiet --rm -i --network host postgres:17-alpine psql)
  "${psql[@]}" "$DATABASE_URL" -v ON_ERROR_STOP=1 -qtA
}
