#!/bin/bash
# Shim tests for the per-document results of a 2xx _bulk_docs answer (WARNING line, summary line) and the
# stub-first write of restore-couchdb.sh, single and multi-database branch. s3-download.sh and curl are shims; jq is the real one.
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
FIXDIR="$(cd "$(dirname "$0")" && pwd)/fixtures"
SECRET="s3cr3t-pw-value"
PASS=0
FAILN=0
ok() { PASS=$((PASS + 1)); echo "  ok   $1"; }
bad() { FAILN=$((FAILN + 1)); echo "  FAIL $1"; }
expect() {
  local d="$1"
  shift
  if "$@"; then ok "$d"; else bad "$d"; fi
}

STUB_DUMP=$(cat "$FIXDIR/couchdb-stub-dump.json")
INLINE_DUMP=$(cat "$FIXDIR/couchdb-inline-dump.json")
PLAIN_DUMP='{"total_rows":1,"offset":0,"rows":[{"id":"p","key":"p","value":{"rev":"1-x"},"doc":{"_id":"p","_rev":"1-x","n":1}}]}'

multi() { # name dump -> {"name": dump}
  jq -c -n --arg n "$1" --argjson d "$2" '{($n): $d}'
}

# new_env <dump content>. The curl shim answers from these variables:
#   GET_CODE (HTTP status of GET /<db>, "fail" = transport failure), GET_BODY
#   BULK_CODE (status of _bulk_docs, "fail" = transport failure), BULK_BODY
new_env() {
  WORK=$(mktemp -d)
  STUBS="$WORK/bin"
  mkdir -p "$STUBS" "$WORK/scripts"
  export STUB_LOG="$WORK/log"
  : >"$STUB_LOG"; : >"$STUB_LOG.bodies"
  printf '%s' "$1" | gzip -c >"$WORK/fixture.json.gz"
  export FIXTURE="$WORK/fixture.json.gz"
  cp "$ROOT/scripts/restore-couchdb.sh" "$ROOT/scripts/validate-target.sh" "$ROOT/scripts/error-trap.sh" "$WORK/scripts/"
  cat >"$WORK/scripts/s3-download.sh" <<'STUB'
#!/bin/bash
cp "$FIXTURE" "$3"
STUB
  cat >"$STUBS/curl" <<'STUB'
#!/bin/bash
# Understands: -o FILE, -w FMT, -X METHOD, --data-binary @FILE, and the URL (the argument starting with http).
out=""; method="GET"; url=""; want_code=0
while [ $# -gt 0 ]; do
  case "$1" in
    -o) out="$2"; shift ;;
    -w) want_code=1; shift ;;
    -X) method="$2"; shift ;;
    -H) shift ;;
    --data-binary) jq -c "[.docs[]._id]" "${2#@}" >>"$STUB_LOG.bodies"; shift ;;
    http*) url="$1" ;;
  esac
  shift
done
echo "$method $url" >>"$STUB_LOG"
case "$method" in
  PUT) exit 0 ;;
  POST) code="${BULK_CODE-201}"; body="${BULK_BODY-}"
    if [ "$(grep -c "^POST " "$STUB_LOG")" -eq 1 ] && [ -n "${FIRST_CODE-}" ]; then code="$FIRST_CODE"; body="${FIRST_BODY-}"; fi ;;
  GET) code="${GET_CODE-404}"; body="${GET_BODY-}" ;;
esac
[ "$code" = "fail" ] && exit 7
[ -n "$out" ] && printf '%s' "$body" >"$out"
[ "$want_code" = 1 ] && printf '%s' "$code"
exit 0
STUB
  chmod +x "$STUBS"/* "$WORK/scripts"/*
  export PATH="$STUBS:$PATH"
  export S3_BUCKET=backups S3_KEY=couchdb/x.json.gz DB_HOST=10.9.9.9 DB_PORT=5984 DB_USER=admin DB_PASSWORD="$SECRET"
  unset DB_NAME ENCRYPTION_KEY GET_CODE GET_BODY BULK_CODE BULK_BODY FIRST_CODE FIRST_BODY
}

run_restore() {
  OUT=$(bash "$WORK/scripts/restore-couchdb.sh" 2>&1)
  RC=$?
  printf '%s\n' "$OUT" | sed 's/^/    | /'
}

rc_is() { [ "$RC" -eq "$1" ]; }
says() { printf '%s' "$OUT" | grep -qF -- "$1"; }
not_says() { ! printf '%s' "$OUT" | grep -qF -- "$1"; }
one_error_line() { [ "$(printf '%s\n' "$OUT" | grep -c '^ERROR:')" -eq 1 ]; }
count_is() { [ "$(grep -c -- "$1" "$STUB_LOG")" -eq "$2" ]; }
# The ERROR line must not carry the base URL, the user or the password (the start line prints host and port, as before).
no_secret_or_host() { ! printf '%s\n' "$OUT" | grep '^ERROR:' | grep -qE -- "${SECRET}|10\\.9\\.9\\.9|admin"; }
says_err() { printf '%s' "$OUT" | grep '^WARNING:' | grep -qF -- "$1"; }
warn_count() { [ "$(printf '%s\n' "$OUT" | grep -c '^WARNING:')" -eq "$1" ]; }
last_line_is() { [ "$(printf '%s\n' "$OUT" | tail -n 1)" = "$1" ]; }
bodies_are() { [ "$(tr '\n' ' ' <"$STUB_LOG.bodies")" = "$1 " ]; }
STUB_NOTE="holds attachment stubs without their data"
SUCCESS="CouchDB restore completed successfully"
MIXDUMP='{"rows":[{"doc":{"_id":"x1"}},{"doc":{"_id":"x2"}},{"doc":{"_id":"x3"}}]}'
MIXED='[{"id":"secretdoc1","error":"conflict","reason":"Document update conflict."},{"id":"secretdoc2","error":"forbidden","reason":"hidden reason text"},{"ok":true,"id":"p","rev":"1-x"}]'
ALLCONFLICT='[{"id":"a","error":"conflict","reason":"r"},{"id":"b","error":"conflict","reason":"r"}]'
NOERR='[{"ok":true,"id":"p","rev":"1-x"}]'
no_leak() { ! printf '%s' "$OUT" | grep -qE 'secretdoc|hidden reason|Document update conflict'; }

# env_for <single|multi> <dump>: single uses database "solo", multi wraps the dump as database "a".
env_for() {
  if [ "$1" = single ]; then
    new_env "$2"
    export DB_NAME=solo
  else
    new_env "$(multi a "$2")"
  fi
}

check_mixed() {
  expect "exit 0" rc_is 0
  expect "one WARNING line" warn_count 1
  expect "WARNING names the database and the count out of posted" says_err "2 of 3 documents were rejected in database $1"
  expect "WARNING carries the conflict count" says_err "conflict=1"
  expect "WARNING carries the forbidden count" says_err "forbidden=1"
  expect "summary: total 2, conflicts 1" says "CouchDB restore summary: 2 documents rejected, 1 conflicts"
  expect "success line last" last_line_is "$SUCCESS"
  expect "no document id or reason text in output" no_leak
  expect "no credential in output" not_says "$SECRET"
}

echo "(a) 201 with conflict and forbidden entries"
for br in single multi; do
  env_for "$br" "$MIXDUMP"
  export BULK_CODE=201 BULK_BODY="$MIXED"
  run_restore
  if [ "$br" = single ]; then check_mixed solo; else check_mixed a; fi
done

echo "(a2) every entry a conflict (a retry into the same database)"
for br in single multi; do
  env_for "$br" "$PLAIN_DUMP"
  export BULK_CODE=201 BULK_BODY="$ALLCONFLICT"
  run_restore
  expect "$br: exit 0" rc_is 0
  expect "$br: R equals C" says "CouchDB restore summary: 2 documents rejected, 2 conflicts"
  expect "$br: success line last" last_line_is "$SUCCESS"
done

echo "(b) 201 without error entries"
for br in single multi; do
  env_for "$br" "$PLAIN_DUMP"
  export BULK_CODE=201 BULK_BODY="$NOERR"
  run_restore
  expect "$br: exit 0" rc_is 0
  expect "$br: no WARNING line" warn_count 0
  expect "$br: zero summary" says "CouchDB restore summary: 0 documents rejected, 0 conflicts"
  expect "$br: success line last" last_line_is "$SUCCESS"
done

echo "multi-database: totals are summed over the databases"
new_env "$(jq -c -n --argjson p "$PLAIN_DUMP" '{a: $p, b: $p}')"
export BULK_CODE=201 BULK_BODY="$MIXED"
run_restore
expect "exit 0" rc_is 0
expect "two WARNING lines" warn_count 2
expect "summary sums both databases" says "CouchDB restore summary: 4 documents rejected, 2 conflicts"

echo "(c) 2xx body that is not a JSON array"
for body in "" "<html>Bad Gateway</html>" '{"ok":true}' '[{"error":"conflict"'; do
  for br in single multi; do
    env_for "$br" "$PLAIN_DUMP"
    export BULK_CODE=201 BULK_BODY="$body"
    run_restore
    expect "$br body '${body:0:12}': exit 0" rc_is 0
    expect "$br body '${body:0:12}': WARNING says the results could not be read" says_err "per-document results of the _bulk_docs answer for database"
    expect "$br body '${body:0:12}': unknown summary" says "CouchDB restore summary: unknown documents rejected, unknown conflicts"
    expect "$br body '${body:0:12}': success line last" last_line_is "$SUCCESS"
  done
done

echo "(d) stub-first, populated target, stub request answered 201 with conflicts"
for br in single multi; do
  env_for "$br" "$STUB_DUMP"
  export GET_CODE=200 GET_BODY='{"doc_count":2}' FIRST_CODE=201 FIRST_BODY='[{"id":"attdoc","error":"conflict","reason":"r"}]' BULK_CODE=201 BULK_BODY="$NOERR"
  run_restore
  expect "$br: exit 0" rc_is 0
  expect "$br: two _bulk_docs calls" count_is '^POST ' 2
  expect "$br: first holds only the stub document, second the rest" bodies_are '["attdoc"] ["plain1"]'
  expect "$br: summary counts the stub request's conflict" says "CouchDB restore summary: 1 documents rejected, 1 conflicts"
  expect "$br: one WARNING line for the database" warn_count 1
  expect "$br: success line last" last_line_is "$SUCCESS"
done

echo "(d) stub-first, unreadable GET answer"
new_env "$STUB_DUMP"
export DB_NAME=solo GET_CODE=fail FIRST_CODE=201 FIRST_BODY='[]' BULK_CODE=201 BULK_BODY='[]'
run_restore
expect "exit 0" rc_is 0
expect "two _bulk_docs calls" count_is '^POST ' 2

echo "(d) a part holding only stubs makes one request"
ONLYSTUB=$(jq -c '.rows |= map(select(.id == "attdoc"))' "$FIXDIR/couchdb-stub-dump.json")
new_env "$ONLYSTUB"
export DB_NAME=solo GET_CODE=200 GET_BODY='{"doc_count":1}' BULK_CODE=201 BULK_BODY='[]'
run_restore
expect "exit 0" rc_is 0
expect "one _bulk_docs call" count_is '^POST ' 1

echo "(e) stub-first, stub request answered 412 missing_stub"
for br in single multi; do
  env_for "$br" "$STUB_DUMP"
  export GET_CODE=200 GET_BODY='{"doc_count":2}' FIRST_CODE=412 FIRST_BODY='{"error":"missing_stub","reason":"Invalid attachment stub in attdoc"}' BULK_CODE=201 BULK_BODY='[]'
  run_restore
  expect "$br: exit 5" rc_is 5
  expect "$br: exactly one ERROR line" one_error_line
  expect "$br: stub wording" says "HTTP 412 error=missing_stub reason=Invalid attachment stub in attdoc; the backup ${STUB_NOTE}"
  expect "$br: one _bulk_docs call" count_is '^POST ' 1
  expect "$br: that call held only the stub document" bodies_are '["attdoc"]'
  expect "$br: no summary line" not_says "restore summary"
done

echo "(f) a part without stubs makes one request"
for br in single multi; do
  env_for "$br" "$PLAIN_DUMP"
  export BULK_CODE=201 BULK_BODY="$NOERR"
  run_restore
  expect "$br: one _bulk_docs call" count_is '^POST ' 1
  expect "$br: no GET" count_is '^GET ' 0
done

echo
echo "passed: $PASS, failed: $FAILN"
[ "$FAILN" -eq 0 ]
