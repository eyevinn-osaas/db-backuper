#!/bin/bash
# Tests for scripts/validate-target.sh through entrypoint.sh: the CouchDB target (host, port,
# database name, credentials) and the S3 endpoint are checked before any request. mc, curl and
# getent are shims (curl counts its calls), s3-upload.sh and s3-download.sh are shims; jq is real.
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

PW='pw-secret-123'

new_env() {
  WORK=$(mktemp -d)
  STUBS="$WORK/bin"
  OPT="$WORK/opt"
  GETENT_FIX="$WORK/getent"
  FIX="$WORK/fix"
  mkdir -p "$STUBS" "$OPT" "$GETENT_FIX" "$FIX"
  STUB_LOG="$WORK/log"
  : >"$STUB_LOG"
  cp "$ROOT"/scripts/*.sh "$OPT/"
  cat >"$OPT/s3-upload.sh" <<'STUB'
#!/bin/bash
echo "upload $*" >>"$STUB_LOG"
STUB
  cat >"$OPT/s3-download.sh" <<'STUB'
#!/bin/bash
cp "$FIX/dump.json.gz" "$3"
STUB
  chmod +x "$OPT"/*.sh
  cat >"$STUBS/mc" <<'STUB'
#!/bin/bash
echo "mc $1 $2" >>"$STUB_LOG"
exit 0
STUB
  # curl: logs its arguments and, for a --config file, the file content (read while it exists).
  cat >"$STUBS/curl" <<'STUB'
#!/bin/bash
echo "curl $*" >>"$STUB_LOG"
args=("$@")
for ((i = 0; i < ${#args[@]}; i++)); do
  case "${args[$i]}" in
    --config) echo "config $(cat "${args[$((i + 1))]}")" >>"$STUB_LOG" ;;
  esac
done
out=""
for ((i = 0; i < ${#args[@]}; i++)); do [ "${args[$i]}" = "-o" ] && out="${args[$((i + 1))]}"; done
case "$*" in
  *'%{http_code}'*) printf 201; exit 0 ;;
  */_all_dbs*) cat "$FIX/_all_dbs"; exit 0 ;;
  *_all_docs*)
    if [ -n "$out" ]; then echo '{"total_rows":0,"rows":[]}' >"$out"; else echo '{"total_rows":0,"rows":[]}'; fi ;;
esac
exit 0
STUB
  # getent ahosts NAME: one address per line of $GETENT_FIX/NAME, exit 2 when there is no file.
  cat >"$STUBS/getent" <<'STUB'
#!/bin/bash
[ -f "$GETENT_FIX/$2" ] || exit 2
while read -r a; do echo "$a STREAM $2"; done <"$GETENT_FIX/$2"
STUB
  chmod +x "$STUBS"/*
  export STUB_LOG FIX GETENT_FIX
  echo '["a"]' >"$FIX/_all_dbs"
  printf '%s' '{"rows":[{"doc":{"_id":"1","_rev":"1-x"}}]}' | gzip -c >"$FIX/dump.json.gz"
}

# resolves <name> <addr...>
resolves() {
  local n="$1"
  shift
  printf '%s\n' "$@" >"$GETENT_FIX/$n"
}

# run <backup|restore> <database url> [S3_ENDPOINT]
run() {
  OUT=$(env -u ENCRYPTION_KEY PATH="$STUBS:$PATH" \
    S3_ENDPOINT="${3:-http://10.9.9.9:9}" S3_ACCESS_KEY=ak S3_SECRET_KEY=sk S3_BUCKET=b S3_KEY=k \
    S3_READY_TIMEOUT_SECONDS=1 OPERATION="$1" DATABASE_URL="$2" \
    bash "$OPT/entrypoint.sh" 2>&1)
  RC=$?
  printf '%s\n' "$OUT" | sed 's/^/    | /'
}

rc_is() { [ "$RC" -eq "$1" ]; }
rc_nonzero() { [ "$RC" -ne 0 ]; }
no_curl() { ! grep -q '^curl' "$STUB_LOG"; }
no_alias() { ! grep -q '^mc alias' "$STUB_LOG"; }
says() { printf '%s' "$OUT" | grep -qF -- "$1"; }
names_var() { printf '%s\n' "$OUT" | grep -q "^ERROR: $1 "; }
no_secret() { ! printf '%s' "$OUT" | grep -qF -- "$PW"; }
log_has() { grep -qF -- "$1" "$STUB_LOG"; }
log_lacks() { ! grep -qF -- "$1" "$STUB_LOG"; }
curl_lacks() { ! grep '^curl' "$STUB_LOG" | grep -qF -- "$1"; }

# refused <description> <op> <url> <variable named in the ERROR line> [S3_ENDPOINT]
refused() {
  echo "refused: $1 ($2)"
  run "$2" "$3" "${5:-}"
  expect "non-zero exit" rc_nonzero
  expect "ERROR line names $4" names_var "$4"
  expect "no request: curl never called" no_curl
  expect "no mc alias set" no_alias
  expect "no password in output" no_secret
}

for OP in backup restore; do
  U="couchdb://admin:${PW}@db.example.com:5984"

  # Database names outside the allowed characters
  for NAME in 'a%23b' 'a#b' 'a?x=1' 'a..b' 'a b' 'a%20b' 'a%5Cb' 'a;b'; do
    new_env
    resolves db.example.com 93.184.216.34
    refused "database name ${NAME}" "$OP" "${U}/${NAME}" DATABASE_URL
  done

  # Port that would change the request target
  for PORT in '80@169.254.169.254' '0' '65536' 'abc' '80:81'; do
    new_env
    resolves db.example.com 93.184.216.34
    refused "port ${PORT}" "$OP" "couchdb://admin:${PW}@db.example.com:${PORT}/d" DATABASE_URL
  done

  # Host literals: loopback, link-local, unspecified, private, CGNAT and the numeric spellings
  for HOST in 169.254.169.254 127.0.0.1 127.1 0.0.0.0 10.0.0.5 172.16.0.1 192.168.1.1 100.64.0.1 \
    2130706433 0x7f000001 0177.0.0.1 0x7f.0.0.1 '[::1]' 'a@b' 'a_b'; do
    new_env
    refused "host ${HOST}" "$OP" "couchdb://admin:${PW}@${HOST}:5984/d" DATABASE_URL
  done

  # Host names resolving to blocked addresses
  new_env
  resolves loop.example.com 127.0.0.1
  refused "name resolving to loopback" "$OP" "${U/db.example.com/loop.example.com}/d" DATABASE_URL
  new_env
  resolves meta.example.com 169.254.169.254
  refused "name resolving to link-local" "$OP" "${U/db.example.com/meta.example.com}/d" DATABASE_URL
  new_env
  resolves priv.example.com 10.4.4.4
  refused "name resolving to a private address" "$OP" "${U/db.example.com/priv.example.com}/d" DATABASE_URL
  new_env
  resolves cg.example.com 100.100.1.1
  refused "name resolving to CGNAT" "$OP" "${U/db.example.com/cg.example.com}/d" DATABASE_URL
  new_env
  resolves mixed.example.com 93.184.216.34 169.254.169.254 8.8.8.8
  refused "name with one blocked answer among several" "$OP" "${U/db.example.com/mixed.example.com}/d" DATABASE_URL
  new_env
  resolves v6.example.com ::1
  refused "name resolving to ::1" "$OP" "${U/db.example.com/v6.example.com}/d" DATABASE_URL
  new_env
  resolves v6m.example.com ::ffff:127.0.0.1
  refused "name resolving to a mapped loopback" "$OP" "${U/db.example.com/v6m.example.com}/d" DATABASE_URL
  new_env
  resolves v6l.example.com fe80::1
  refused "name resolving to an IPv6 link-local address" "$OP" "${U/db.example.com/v6l.example.com}/d" DATABASE_URL
  new_env
  resolves other.svc.cluster.local 10.4.4.4
  refused "cluster-internal name that is not an apache-couchdb instance" "$OP" "${U/db.example.com/other.svc.cluster.local}/d" DATABASE_URL
  new_env
  resolves sneaky.apache-couchdb.svc.cluster.local 127.0.0.1
  refused "apache-couchdb instance name resolving to loopback" "$OP" "${U/db.example.com/sneaky.apache-couchdb.svc.cluster.local}/d" DATABASE_URL
  new_env
  refused "name that does not resolve" "$OP" "${U/db.example.com/nope.example.com}/d" DATABASE_URL

  # S3 endpoint
  for EP in http://127.0.0.1:9 http://169.254.169.254/latest http://0.0.0.0:9 http://[::1]:9000 http://2130706433 http://0x7f000001:9000 http://localhost:9000 http://meta.example.com:9000; do
    new_env
    resolves db.example.com 93.184.216.34
    resolves localhost 127.0.0.1
    resolves meta.example.com 169.254.169.254
    refused "S3_ENDPOINT ${EP}" "$OP" "${U}/d" S3_ENDPOINT "$EP"
  done
done

# Credentials leave the URL (backup and restore, single database and all databases)
for OP in backup restore; do
  echo "credentials that decode to another host stay on the validated host ($OP)"
  new_env
  resolves db.example.com 93.184.216.34
  run "$OP" 'couchdb://x%40127.0.0.9%3A9%2Flatest%23:p%40127.0.0.9%3A9%2Flatest%23@db.example.com:5984/solo'
  expect "exit 0" rc_is 0
  expect "request goes to the validated host" log_has 'http://db.example.com:5984/solo'
  expect "no request to 127.0.0.9" curl_lacks '127.0.0.9'
  expect "no credentials in the curl command line" curl_lacks 'x@127.0.0.9'
  expect "connection pinned to the checked address" log_has '--resolve db.example.com:5984:93.184.216.34'
  expect "credentials sent as Basic auth through the config file" log_has 'config user = "x@127.0.0.9:9/latest#:p@127.0.0.9:9/latest#"'

  echo "password with @ / # ? : authenticates as Basic auth ($OP)"
  new_env
  resolves db.example.com 93.184.216.34
  run "$OP" 'couchdb://admin:p%40s%2Fs%23s%3Fs%3As@db.example.com:5984/solo'
  expect "exit 0" rc_is 0
  expect "config carries user and password" log_has 'config user = "admin:p@s/s#s?s:s"'
  expect "URL has no credentials" curl_lacks 'admin:p@s'
done

# Passing path: deploy-manager host shapes and a public name, single and all databases
for OP in backup restore; do
  for CASE in 't1-inst.apache-couchdb.svc.cluster.local:8080:10.43.1.2' 't1-inst.couchdb.auto.dev.osaas.io:443:93.184.216.34' 'couch.example.org:5984:8.8.4.4'; do
    HOSTNAME="${CASE%%:*}"
    REST="${CASE#*:}"
    PORT="${REST%%:*}"
    ADDR="${REST#*:}"
    for NAME in solo ''; do
      echo "passing: ${OP} ${HOSTNAME}:${PORT} database '${NAME:-<all>}'"
      new_env
      resolves "$HOSTNAME" "$ADDR"
      [ "$OP" = restore ] && [ -z "$NAME" ] && printf '%s' '{"a":{"rows":[{"doc":{"_id":"1"}}]}}' | gzip -c >"$FIX/dump.json.gz"
      run "$OP" "couchdb://admin:${PW}@${HOSTNAME}:${PORT}/${NAME}"
      expect "exit 0" rc_is 0
      expect "curl called with the host and port" log_has "http://${HOSTNAME}:${PORT}/"
      expect "connection pinned to the checked address" log_has "--resolve ${HOSTNAME}:${PORT}:${ADDR}"
      expect "no password in output" no_secret
    done
  done
done

echo "passing: default CouchDB port and a database name with the allowed punctuation"
new_env
resolves db.example.com 93.184.216.34
run backup "couchdb://admin:${PW}@db.example.com/db_1\$(x)+y-z"
expect "exit 0" rc_is 0
expect "port 5984 used" log_has 'http://db.example.com:5984/'

echo "passing: S3 endpoints that stay accepted"
for EP in http://10.9.9.9:9 http://minio.minio-minio.svc.cluster.local:9000 https://s3.eu-north-1.amazonaws.com https://tenant.minio-minio.auto.dev.osaas.io; do
  new_env
  resolves db.example.com 93.184.216.34
  resolves minio.minio-minio.svc.cluster.local 10.5.5.5
  run backup "couchdb://admin:${PW}@db.example.com:5984/solo" "$EP"
  expect "exit 0 with ${EP}" rc_is 0
  expect "mc alias set called" log_has 'mc alias set'
done

# Database names read from the server or the dump
echo "backup: a name from _all_dbs outside the allowed characters ends the job"
for BAD in 'b c' 'x#y' 'p..q' 'z?w'; do
  new_env
  resolves db.example.com 93.184.216.34
  printf '["a","%s"]\n' "$BAD" >"$FIX/_all_dbs"
  run backup "couchdb://admin:${PW}@db.example.com:5984"
  expect "exit 2 for ${BAD}" rc_is 2
  expect "ERROR line" says "ERROR: a database name returned by _all_dbs"
  expect "no database dumped" log_lacks '_all_docs'
  expect "nothing uploaded" log_lacks 'upload'
  expect "name not echoed" bash -c '! printf "%s" "$0" | grep -qF -- "$1"' "$OUT" "$BAD"
done

echo "backup: valid names from _all_dbs, system databases skipped"
new_env
resolves db.example.com 93.184.216.34
echo '["_users","a","b_2","c-d"]' >"$FIX/_all_dbs"
run backup "couchdb://admin:${PW}@db.example.com:5984"
expect "exit 0" rc_is 0
expect "three databases dumped" bash -c '[ "$(grep -c _all_docs "$0")" -eq 3 ]' "$STUB_LOG"

echo "restore: a dump key outside the allowed characters ends the job before any write"
for BAD in 'b#' 'x y' 'p..q'; do
  new_env
  resolves db.example.com 93.184.216.34
  jq -cn --arg k "$BAD" '{a: {rows: [{doc: {_id: "1"}}]}} + {($k): {rows: []}}' | gzip -c >"$FIX/dump.json.gz"
  run restore "couchdb://admin:${PW}@db.example.com:5984"
  expect "exit 5 for ${BAD}" rc_is 5
  expect "ERROR line" says "ERROR: a database name in the dump"
  expect "no _bulk_docs and no PUT" log_lacks '_bulk_docs'
  expect "no curl at all" no_curl
done

echo "restore: valid dump keys are written"
new_env
resolves db.example.com 93.184.216.34
printf '%s' '{"a":{"rows":[{"doc":{"_id":"1"}}]},"b_2":{"rows":[{"doc":{"_id":"2"}}]}}' | gzip -c >"$FIX/dump.json.gz"
run restore "couchdb://admin:${PW}@db.example.com:5984"
expect "exit 0" rc_is 0
expect "both databases posted" bash -c '[ "$(grep -c _bulk_docs "$0")" -eq 2 ]' "$STUB_LOG"

# Other engines keep their inputs: the host, port and name checks are for CouchDB only
for SCHEME in postgres:postgres mariadb:mariadb valkey:valkey clickhouse:clickhouse; do
  S="${SCHEME%%:*}"
  T="${SCHEME#*:}"
  echo "unaffected: ${S} URL with a host, port and name the CouchDB checks would refuse"
  new_env
  rm -f "$OPT/backup-${T}.sh"
  run backup "${S}://u:${PW}@10.0.0.5:99999/d%23x?y"
  expect "reaches the dispatch (Database type: ${T})" says "Database type: ${T}"
  expect "no target-check ERROR" bash -c '! printf "%s" "$0" | grep -q "^ERROR: DATABASE_URL"' "$OUT"
done

echo "S3 endpoint check applies to every database type"
new_env
run backup "postgres://u:${PW}@10.0.0.5:5432/d" http://127.0.0.1:9
expect "non-zero exit" rc_nonzero
expect "ERROR line names S3_ENDPOINT" names_var S3_ENDPOINT
expect "no mc alias set" no_alias

echo
echo "passed: $PASS, failed: $FAILN"
[ "$FAILN" -eq 0 ]
