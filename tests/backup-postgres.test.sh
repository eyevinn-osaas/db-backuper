#!/bin/bash
# backup-postgres.sh: the bundle it uploads, and that any failure ends the job before the upload.
# psql, pg_dump, pg_dumpall, pg_restore and mc are stubbed; tar (GNU), jq, awk and openssl are real.
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PASS=0
FAILN=0
ok() { PASS=$((PASS + 1)); echo "  ok   $1"; }
bad() { FAILN=$((FAILN + 1)); echo "  FAIL $1"; }
expect() {
  local d="$1"
  shift
  if "$@"; then ok "$d"; else bad "$d"; fi
}

HASH='SCRAM-SHA-256$4096:c2FsdA==$c3RvcmVk:c2VydmVy'

new_env() {
  WORK=$(mktemp -d)
  STUBS="$WORK/bin"
  SCRIPTS="$WORK/scripts"
  mkdir -p "$STUBS"
  cp -R "$ROOT/scripts" "$SCRIPTS"
  chmod +x "$SCRIPTS"/*.sh
  export STORE="$WORK/store" STUB_LOG="$WORK/log" ROLES="$WORK/roles.sql"
  : >"$STUB_LOG"
  cat >"$ROLES" <<SQL
--
-- Roles
--
\restrict abc123
SET default_transaction_read_only = off;
CREATE ROLE anon;
ALTER ROLE anon WITH NOSUPERUSER NOLOGIN;
CREATE ROLE app;
ALTER ROLE app WITH SUPERUSER LOGIN PASSWORD '$HASH-app';
CREATE ROLE web;
ALTER ROLE web WITH LOGIN PASSWORD '$HASH';
ALTER ROLE app SET work_mem TO '8MB';
GRANT anon TO app GRANTED BY app;
GRANT anon TO web GRANTED BY app;
\unrestrict abc123
SQL
  cat >"$STUBS/mc" <<'STUB'
#!/bin/bash
case "$1" in
  cp)
    case "$2" in
      backup/*) cp "$STORE" "$3" ;;
      *)
        if [ -n "${UPLOAD_FAIL:-}" ]; then echo "Access Denied" >&2; exit 1; fi
        echo upload >>"$STUB_LOG"
        cp "$2" "$STORE"
        ;;
    esac
    ;;
esac
exit 0
STUB
  # psql: the three queries of the backup (NUL-terminated rows), and the lookups of the restore.
  cat >"$STUBS/psql" <<'STUB'
#!/bin/bash
cmd=""; file=""
while [ $# -gt 0 ]; do
  case "$1" in
    -c) cmd="$2"; shift ;;
    -f) file="$2"; shift ;;
  esac
  shift
done
[ -n "${PSQL_FAIL:-}" ] && exit 2
case "$cmd" in
  "SELECT current_database()") printf 'app\0' ;;
  "SELECT session_user") printf 'app\0' ;;
  "SELECT datname"*)
    if [ -n "${DB_LIST:-}" ]; then printf '%b' "$DB_LIST"; else printf 'app\0key cloak\0postgres\0'; fi
    ;;
  "SELECT rolname"*) printf 'postgres\napp\n' ;;
  *) if [ -z "$file" ]; then cat >/dev/null; echo 1; fi ;;
esac
exit 0
STUB
  cat >"$STUBS/pg_dumpall" <<'STUB'
#!/bin/bash
[ -n "${DUMPALL_FAIL:-}" ] && { echo "pg_dumpall: error: permission denied for table pg_authid" >&2; exit 1; }
while [ $# -gt 0 ]; do
  [ "$1" = "-f" ] && cp "$ROLES" "$2"
  shift
done
STUB
  cat >"$STUBS/pg_dump" <<'STUB'
#!/bin/bash
db=""; out=""
while [ $# -gt 0 ]; do
  case "$1" in
    -d) db="$2"; shift ;;
    -f) out="$2"; shift ;;
  esac
  shift
done
if [ -n "${DUMP_FAIL_DB:-}" ] && [ "$db" = "dbname='${DUMP_FAIL_DB}'" ]; then exit 1; fi
printf 'PGDMP %s\n' "$db" >"$out"
STUB
  cat >"$STUBS/pg_restore" <<'STUB'
#!/bin/bash
for a in "$@"; do [ "$a" = "-l" ] && exit 0; done
echo "restore ${*: -1}" >>"$STUB_LOG"
STUB
  chmod +x "$STUBS"/*
}

run() {
  local script="$1"
  OUT=$(PATH="$STUBS:$PATH" DB_HOST=h DB_PORT=5432 DB_USER=app DB_PASSWORD=pw DB_NAME=app \
    S3_BUCKET=b S3_KEY=k.dump MC_FIXTURE="$STORE" "$SCRIPTS/$script" 2>&1)
  RC=$?
}

said() { printf '%s\n' "$OUT" | grep -qF -- "$1"; }
no_hash() { ! printf '%s\n' "$OUT" | grep -qF 'SCRAM-SHA-256'; }
not_uploaded() { [ ! -e "$STORE" ] && ! grep -q upload "$STUB_LOG"; }
no_leftovers() { ! compgen -G '/tmp/pg_backup.*' >/dev/null; }

echo "== bundle backup"
rm -rf /tmp/pg_backup.* /tmp/download.* /tmp/restore.*
new_env
run backup-postgres.sh
expect "succeeds" [ "$RC" -eq 0 ]
expect "says so" said "PostgreSQL backup completed successfully"
expect "no hash in the log" no_hash
expect "removes its work directory" no_leftovers
mkdir "$WORK/out" && tar -xf "$STORE" -C "$WORK/out"
M="$WORK/out/db-backuper-manifest.json"
expect "manifest format" bash -c 'jq -e "$1" "$2" >/dev/null' _ \
  '.format == "db-backuper-postgres" and .version == 1 and .mainDatabase == "app"' "$M"
expect "every database is listed" [ "$(jq -r '[.databases[].name] | join(",")' "$M")" = "app,key cloak,postgres" ]
expect "one dump per database" grep -qF "dbname='key cloak'" "$WORK/out/$(jq -r '.databases[1].file' "$M")"
R="$WORK/out/roles.sql"
expect "other roles keep their hash" grep -qF "ALTER ROLE web WITH LOGIN PASSWORD '$HASH';" "$R"
expect "memberships of other roles are kept" grep -qF "GRANT anon TO web;" "$R"
expect "connecting user is left out" bash -c '! grep -Eq "(ROLE|TO) app([ ;]|$)" "$1"' _ "$R"

echo "== the restore job reads the bundle"
run restore-postgres.sh
expect "restores" [ "$RC" -eq 0 ]
expect "as a bundle" said "Bundle backup: roles and 3 database(s)"
expect "creates the two roles" said "Roles restored: 2 created"

echo "== encrypted"
new_env
export ENCRYPTION_KEY=k3y
run backup-postgres.sh
expect "succeeds" [ "$RC" -eq 0 ]
expect "uploads ciphertext" [ "$(head -c 8 "$STORE")" = "Salted__" ]
run restore-postgres.sh
expect "round trip" said "Bundle backup: roles and 3 database(s)"
unset ENCRYPTION_KEY

# fails <description> <exit code> <ERROR text> [VAR=value]
fails() {
  local d="$1" code="$2" text="$3" setting="$4"
  echo "== $d"
  new_env
  [ -n "$setting" ] && export "${setting?}"
  if [ "$d" = "a role statement the restore would refuse" ]; then
    echo "DROP ROLE web;" >>"$ROLES"
  fi
  run backup-postgres.sh
  [ -n "$setting" ] && unset "${setting%%=*}"
  expect "exit $code" [ "$RC" -eq "$code" ]
  expect "ERROR line" said "ERROR: $text"
  expect "nothing uploaded" not_uploaded
  expect "no hash in the log" no_hash
  expect "removes its work directory" no_leftovers
}

fails "cannot connect" 2 "could not connect to the database" PSQL_FAIL=1
fails "roles cannot be read" 2 "pg_dumpall of roles failed" DUMPALL_FAIL=1
fails "a role statement the restore would refuse" 2 "could not prepare the roles for the backup" ""
fails "one of the databases fails" 2 "pg_dump of database key cloak failed" "DUMP_FAIL_DB=key cloak"
fails "database name with a line break" 2 "a database name with a line break is not supported" 'DB_LIST=app\0two\nlines\0'
fails "upload fails" 3 "S3 upload failed" UPLOAD_FAIL=1

echo "PASS=$PASS FAIL=$FAILN"
[ "$FAILN" -eq 0 ]
