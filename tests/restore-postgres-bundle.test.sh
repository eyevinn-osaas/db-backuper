#!/bin/bash
# restore-postgres.sh with a bundle backup (roles plus every database). psql and pg_restore are
# stubbed; tar, jq and awk are real.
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
  B="$WORK/bundle"
  mkdir -p "$STUBS" "$B/db" "$WORK/sql"
  cp -R "$ROOT/scripts" "$SCRIPTS"
  chmod +x "$SCRIPTS"/*.sh
  rm -f /tmp/download.* /tmp/restore.*
  export STUB_LOG="$WORK/log"
  : >"$STUB_LOG"
  cat >"$STUBS/mc" <<'STUB'
#!/bin/bash
case "$1" in
  cp) cp "$MC_FIXTURE" "$3" ;;
esac
exit 0
STUB
  # psql: answers the two lookups, and keeps a copy of every applied SQL file.
  cat >"$STUBS/psql" <<'STUB'
#!/bin/bash
db=""; file=""; cmd=""; n=""
while [ $# -gt 0 ]; do
  case "$1" in
    -d) db="$2"; shift ;;
    -f) file="$2"; shift ;;
    -c) cmd="$2"; shift ;;
    n=*) n="${1#n=}" ;;
  esac
  shift
done
if [ -n "$cmd" ]; then printf 'postgres\nold_role\n'; exit 0; fi
if [ -n "$file" ]; then
  count=$(ls "$SQL_DIR" | wc -l | tr -d ' ')
  cp "$file" "$SQL_DIR/$count.sql"
  echo "apply $db" >>"$STUB_LOG"
  if [ -n "${PSQL_STDERR:-}" ]; then printf '%s\n' "$PSQL_STDERR" >&2; exit 3; fi
  exit 0
fi
cat >/dev/null
case " ${EXISTING_DBS:-app} " in *" $n "*) echo 1 ;; esac
STUB
  # pg_restore: -l lists, -f writes the database properties, anything else is a restore.
  cat >"$STUBS/pg_restore" <<'STUB'
#!/bin/bash
list=0; create=0; out=""; db=""; sel=""; file=""
while [ $# -gt 0 ]; do
  case "$1" in
    -l) list=1 ;;
    -L) sel="$2"; shift ;;
    -f) out="$2"; shift ;;
    -d) db="$2"; shift ;;
    -h | -p | -U) shift ;;
    --create) create=1 ;;
    --clean | --if-exists) ;;
    *) file="$1" ;;
  esac
  shift
done
if [ "$list" = 1 ]; then
  grep -q CORRUPT "$file" && exit 1
  [ "$create" = 1 ] && printf '3360; 1262 1 DATABASE - app postgres\n3361; 0 0 ACL - DATABASE app postgres\n3362; 0 0 DATABASE PROPERTIES - app postgres\n'
  exit 0
fi
if [ -n "$out" ]; then
  cat "$PROPS" >"$out"
  exit 0
fi
echo "restore $(basename "$file") into $db create=$create" >>"$STUB_LOG"
printf '%b' "${PG_STDERR:-}" >&2
exit "${PG_RC:-0}"
STUB
  chmod +x "$STUBS"/*

  cat >"$B/db-backuper-manifest.json" <<'JSON'
{"format":"db-backuper-postgres","version":1,"mainDatabase":"app",
 "databases":[{"name":"app","file":"db/0.dump"},{"name":"keycloak","file":"db/1.dump"}]}
JSON
  cat >"$B/roles.sql" <<SQL
--
-- PostgreSQL database cluster dump
--

\restrict abc

SET client_encoding = 'UTF8';
SET standard_conforming_strings = on;

CREATE ROLE "Weird Role-1";
ALTER ROLE "Weird Role-1" WITH LOGIN PASSWORD '${HASH}';
CREATE ROLE old_role;
ALTER ROLE old_role WITH LOGIN PASSWORD '${HASH}old';
CREATE ROLE postgres;
ALTER ROLE postgres WITH SUPERUSER PASSWORD '${HASH}admin';
COMMENT ON ROLE "Weird Role-1" IS 'multi
line; ''quoted''
ALTER ROLE postgres PASSWORD ''x'';';
ALTER ROLE "Weird Role-1" SET application_name TO E'a;\'b';
ALTER ROLE old_role SET work_mem TO '1MB';
GRANT old_role TO "Weird Role-1" WITH ADMIN OPTION, INHERIT TRUE GRANTED BY postgres;
GRANT "Weird Role-1" TO old_role WITH INHERIT TRUE GRANTED BY postgres;

\unrestrict abc
SQL
  cat >"$WORK/props.sql" <<'SQL'
SET client_min_messages = warning;
SELECT pg_catalog.set_config('search_path', '', false);
CREATE DATABASE app WITH TEMPLATE = template0;
ALTER DATABASE app OWNER TO postgres;
\connect app
ALTER DATABASE app SET statement_timeout TO '5s';
ALTER ROLE "Weird Role-1" IN DATABASE app SET work_mem TO '8MB';
ALTER ROLE old_role IN DATABASE app SET work_mem TO '9MB';
REVOKE CONNECT,TEMPORARY ON DATABASE app FROM PUBLIC;
GRANT CONNECT ON DATABASE app TO "Weird Role-1";
SQL
  printf 'PGDMP-app' >"$B/db/0.dump"
  printf 'PGDMP-keycloak' >"$B/db/1.dump"
}

# Packs the bundle (all files, or the ones named) and runs the restore.
run_script() {
  local members=(db-backuper-manifest.json roles.sql db)
  if [ -n "${MEMBERS:-}" ]; then read -r -a members <<<"$MEMBERS"; fi
  tar -cf "$WORK/fixture" -C "$B" "${members[@]}"
  OUT=$(env PATH="$STUBS:$PATH" MC_FIXTURE="$WORK/fixture" SQL_DIR="$WORK/sql" PROPS="$WORK/props.sql" \
    DB_HOST=10.9.9.9 DB_PORT=1234 DB_USER=postgres DB_PASSWORD=pw DB_NAME="${TARGET_DB:-app}" \
    S3_ENDPOINT=http://10.9.9.9:9 S3_ACCESS_KEY=ak S3_SECRET_KEY=sk S3_BUCKET=b S3_KEY=k \
    "$@" bash "$SCRIPTS/restore-postgres.sh" 2>&1)
  RC=$?
  printf '%s\n' "$OUT" | sed 's/^/    | /'
}

rc_is() { [ "$RC" -eq "$1" ]; }
has() { printf '%s\n' "$OUT" | grep -qF -- "$1"; }
lacks() { ! printf '%s\n' "$OUT" | grep -qF -- "$1"; }
applied() { grep -qF -- "$2" "$WORK/sql/$1.sql"; }
not_applied() { ! grep -qF -- "$2" "$WORK/sql/$1.sql"; }
untouched() { [ ! -s "$STUB_LOG" ]; }
failed_as() {
  expect "exit 5" rc_is 5
  expect "names the reason" has "ERROR: $1"
  expect "no success line" lacks "restore completed successfully"
}

echo "bundle restore into a new instance"
new_env
run_script
expect "exit 0" rc_is 0
expect "success line" has "PostgreSQL restore completed successfully"
expect "one role created" has "Roles restored: 1 created"
expect "roles first, then the databases" diff <(printf '%s\n' \
  "apply dbname='app'" \
  "restore 0.dump into dbname='app' create=0" \
  "apply dbname='app'" \
  "restore 1.dump into dbname='app' create=1") "$STUB_LOG"
expect "new role created" applied 0 'CREATE ROLE "Weird Role-1";'
expect "new role gets its hash" applied 0 "ALTER ROLE \"Weird Role-1\" WITH LOGIN PASSWORD '${HASH}';"
expect "multi-line comment kept whole" applied 0 "ALTER ROLE postgres PASSWORD ''x'';';"
expect "E string kept" applied 0 "SET application_name TO E'a;\\'b';"
expect "existing role not created" not_applied 0 "CREATE ROLE old_role"
expect "existing role not altered" not_applied 0 "ALTER ROLE old_role"
expect "connecting user not altered" not_applied 0 "ALTER ROLE postgres WITH"
expect "membership for the new role, without GRANTED BY" applied 0 \
  'GRANT old_role TO "Weird Role-1" WITH ADMIN OPTION, INHERIT TRUE;'
expect "no membership for an existing role" not_applied 0 'GRANT "Weird Role-1" TO old_role'
expect "server statement logging off" applied 0 "SET log_min_error_statement = 'panic';"
expect "database setting applied" applied 1 "ALTER DATABASE app SET statement_timeout"
expect "database grant applied" applied 1 'GRANT CONNECT ON DATABASE app TO "Weird Role-1";'
expect "per-database setting of the new role" applied 1 'ALTER ROLE "Weird Role-1" IN DATABASE app'
expect "not of an existing role" not_applied 1 "ALTER ROLE old_role"
expect "database not re-created" not_applied 1 "CREATE DATABASE"
expect "no hash in the job log" lacks "SCRAM"
expect "no work directory left" bash -c '! ls -d /tmp/pg_bundle.* >/dev/null 2>&1'

echo "all databases already exist"
new_env
run_script EXISTING_DBS="app keycloak"
expect "exit 0" rc_is 0
expect "keycloak restored in place" grep -qF "restore 1.dump into dbname='keycloak' create=0" "$STUB_LOG"

echo "main database restored under the target's name"
new_env
TARGET_DB=other run_script EXISTING_DBS=other
expect "exit 0" rc_is 0
expect "main goes to the target" grep -qF "restore 0.dump into dbname='other' create=0" "$STUB_LOG"
expect "warns about database settings" has "WARNING: settings and grants of the database app"

echo "target name collides with another database in the backup"
new_env
TARGET_DB=keycloak run_script
failed_as "the backup already has another database called keycloak"
expect "target untouched" untouched

echo "a missing role is a failure, also on an ownership statement"
new_env
run_script PG_RC=1 PG_STDERR='pg_restore: error: could not execute query: ERROR:  role "x" does not exist\nCommand was: GRANT ALL ON TABLE public.t TO x;\n'
failed_as "pg_restore of database app failed"

echo "role step fails: hash and literals are masked"
new_env
run_script PSQL_STDERR="psql:apply.sql:9: ERROR:  syntax error at or near \"${HASH}\"
psql:apply.sql:9: ERROR:  bad value 'topsecret'
DETAIL:  ${HASH}"
failed_as "restore of roles failed"
expect "error line shown" has "syntax error at or near"
expect "no hash" lacks "c3RvcmVk"
expect "no literal" lacks "topsecret"
expect "no database restored" bash -c "! grep -q '^restore ' '$STUB_LOG'"

echo "unknown statement in the roles file"
new_env
echo "DROP ROLE old_role;" >>"$B/roles.sql"
run_script
failed_as "restore of roles failed"
expect "nothing applied" untouched

echo "psql command in the roles file"
new_env
echo '\! id' >>"$B/roles.sql"
run_script
failed_as "restore of roles failed"
expect "nothing applied" untouched

echo "unknown statement in the database properties"
new_env
echo "DROP DATABASE app;" >>"$WORK/props.sql"
run_script
failed_as "restore of the settings of database app failed"

echo "unsupported version"
new_env
sed -i 's/"version":1/"version":2/' "$B/db-backuper-manifest.json"
run_script
failed_as "unsupported backup format or version"
expect "target untouched" untouched

echo "dump path outside db/"
new_env
sed -i 's#db/1.dump#../1.dump#' "$B/db-backuper-manifest.json"
run_script
failed_as "the backup is not valid: bad manifest"
expect "target untouched" untouched

echo "a database dump is missing"
new_env
rm "$B/db/1.dump"
run_script
failed_as "the backup is incomplete: db/1.dump is missing"
expect "target untouched" untouched

echo "the roles file is missing"
new_env
MEMBERS="db-backuper-manifest.json db" run_script
failed_as "the backup is incomplete: roles.sql is missing"
expect "target untouched" untouched

echo "a database dump cannot be read"
new_env
echo CORRUPT >"$B/db/1.dump"
run_script
failed_as "the backup is not valid: db/1.dump cannot be read"
expect "target untouched" untouched

echo "a tar file without a manifest is left to pg_restore"
new_env
MEMBERS="roles.sql" run_script
expect "exit 0" rc_is 0
expect "plain restore" grep -qF "restore restore.dump into app create=0" "$STUB_LOG"
expect "no bundle line" lacks "Bundle backup"

echo "$PASS passed, $FAILN failed"
[ "$FAILN" -eq 0 ]
