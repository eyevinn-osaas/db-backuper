#!/bin/bash
# Shim tests for the attachment handling of restore-couchdb.sh, single and multi-database branch,
# and for the error line of a failed _bulk_docs. s3-download.sh and curl are shims; jq is the real one.
#
# fixtures/couchdb-stub-dump.json is the output of the pre-change backup call (_all_docs with
# include_docs=true and no attachments=true) against a real CouchDB 3.4.2 (the OSC apache-couchdb
# image) holding one plain document and one document with a 5000 byte attachment.
# fixtures/couchdb-inline-dump.json is the output of the changed backup call against the same data.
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
  : >"$STUB_LOG"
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
    -H|--data-binary) shift ;;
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
STUB_NOTE="holds attachment stubs without their data"

refused_case() { # description db
  echo "$1"
  expect "exit 5" rc_is 5
  expect "exactly one ERROR line" one_error_line
  expect "line says the backup holds stubs without data, the db was not written" says "ERROR: backup of database $2 holds attachment stubs without their data (it was taken before attachments were included), cannot restore the attachments, database was not written"
  expect "no PUT" count_is '^PUT ' 0
  expect "no _bulk_docs POST" count_is '^POST ' 0
  expect "no success line" not_says "completed successfully"
  expect "no credential or host in output" no_secret_or_host
}

# --- criterion 3a: stub dump into a missing or an empty database -------------------------------
new_env "$STUB_DUMP"
export DB_NAME=solo GET_CODE=404
run_restore
refused_case "stub dump, single database, target missing (GET 404)" solo

new_env "$STUB_DUMP"
export DB_NAME=solo GET_CODE=200 GET_BODY='{"db_name":"solo","doc_count":0,"doc_del_count":3}'
run_restore
refused_case "stub dump, single database, target empty (doc_count 0)" solo

new_env "$(multi a "$STUB_DUMP")"
export GET_CODE=404
run_restore
refused_case "stub dump, multi-database, target missing (GET 404)" a

new_env "$(multi a "$STUB_DUMP")"
export GET_CODE=200 GET_BODY='{"db_name":"a","doc_count":0}'
run_restore
refused_case "stub dump, multi-database, target empty (doc_count 0)" a

echo "multi-database: a database before the refused one is written as today"
new_env "$(jq -c -n --argjson p "$PLAIN_DUMP" --argjson s "$STUB_DUMP" '{a: $p, b: $s}')"
export GET_CODE=404
run_restore
expect "exit 5" rc_is 5
expect "line names b" says "ERROR: backup of database b holds attachment stubs"
expect "a was written: one PUT" count_is '^PUT ' 1
expect "a was written: one _bulk_docs POST" count_is '^POST ' 1
expect "the check made one GET (for b only)" count_is '^GET ' 1

# --- criterion 3: passing paths ------------------------------------------------------------------
echo "inline attachment data: no GET for the check, posted as today"
new_env "$INLINE_DUMP"
export DB_NAME=solo GET_CODE=404
run_restore
expect "exit 0" rc_is 0
expect "success line" says "CouchDB restore completed successfully"
expect "no GET" count_is '^GET ' 0
expect "one PUT" count_is '^PUT ' 1
expect "one _bulk_docs POST" count_is '^POST ' 1

echo "inline attachment data, multi-database"
new_env "$(multi a "$INLINE_DUMP")"
export GET_CODE=404
run_restore
expect "exit 0" rc_is 0
expect "no GET" count_is '^GET ' 0
expect "one PUT, one POST" bash -c 'grep -c "^PUT " "$1" | grep -qx 1 && grep -c "^POST " "$1" | grep -qx 1' _ "$STUB_LOG"

echo "stub dump, populated target, 201 with a per-document conflict (exits 0 today)"
new_env "$STUB_DUMP"
export DB_NAME=solo GET_CODE=200 GET_BODY='{"db_name":"solo","doc_count":2}' BULK_CODE=201 BULK_BODY='[{"id":"attdoc","error":"conflict","reason":"Document update conflict."},{"id":"plain1","error":"conflict","reason":"Document update conflict."}]'
run_restore
expect "exit 0" rc_is 0
expect "success line" says "CouchDB restore completed successfully"
expect "one GET" count_is '^GET ' 1
expect "one PUT" count_is '^PUT ' 1
expect "two _bulk_docs POST (stub documents first, then the rest)" count_is '^POST ' 2
expect "GET comes before PUT" bash -c 'grep -n "^GET \|^PUT " "$1" | head -1 | grep -q GET' _ "$STUB_LOG"

echo "stub dump, populated target, multi-database, 201"
new_env "$(multi a "$STUB_DUMP")"
export GET_CODE=200 GET_BODY='{"db_name":"a","doc_count":5}' BULK_CODE=201 BULK_BODY='[]'
run_restore
expect "exit 0" rc_is 0
expect "success line" says "CouchDB restore completed successfully"

echo "stub dump, populated target, 412 missing_stub"
new_env "$STUB_DUMP"
export DB_NAME=solo GET_CODE=200 GET_BODY='{"db_name":"solo","doc_count":1}' BULK_CODE=412 BULK_BODY='{"error":"missing_stub","reason":"Invalid attachment stub in attdoc for photo.bin"}'
run_restore
expect "exit 5" rc_is 5
expect "exactly one ERROR line" one_error_line
expect "line keeps the prefix and names status and error" says "ERROR: _bulk_docs failed for solo: HTTP 412 error=missing_stub reason=Invalid attachment stub in attdoc for photo.bin"
expect "line adds that the backup holds stubs without data" says "${STUB_NOTE} (it was taken before attachments were included)"
expect "PUT then POST were made, as today" bash -c 'grep -c "^PUT " "$1" | grep -qx 1 && grep -c "^POST " "$1" | grep -qx 1' _ "$STUB_LOG"
expect "no credential or host in output" no_secret_or_host

echo "stub dump, unreadable GET answers keep today's PUT and _bulk_docs"
for case_ in "fail||transport failure" "500||status 500" "200|{\"db_name\":\"solo\"}|no doc_count" "200|not json|body not JSON" "200|{\"doc_count\":\"3\"}|doc_count not a number"; do
  code="${case_%%|*}"
  rest="${case_#*|}"
  body="${rest%%|*}"
  label="${rest#*|}"
  new_env "$STUB_DUMP"
  export DB_NAME=solo GET_CODE="$code" GET_BODY="$body" BULK_CODE=201 BULK_BODY='[]'
  run_restore
  expect "$label: exit 0" rc_is 0
  expect "$label: one PUT" count_is '^PUT ' 1
  expect "$label: two _bulk_docs POST" count_is '^POST ' 2
done

echo "stub dump, unreadable GET, _bulk_docs fails: the failure is reported by criterion 4's line"
new_env "$STUB_DUMP"
export DB_NAME=solo GET_CODE=fail BULK_CODE=412 BULK_BODY='{"error":"missing_stub","reason":"r"}'
run_restore
expect "exit 5" rc_is 5
expect "exactly one ERROR line" one_error_line
expect "HTTP 412 and the stub note" says "HTTP 412 error=missing_stub reason=r; the backup ${STUB_NOTE}"

# --- criterion 4: the _bulk_docs error line -----------------------------------------------------
bulk_fail_case() { # description, code, body, expected substring
  echo "$1"
  new_env "$PLAIN_DUMP"
  export DB_NAME=solo BULK_CODE="$2" BULK_BODY="$3"
  run_restore
  expect "exit 5" rc_is 5
  expect "exactly one ERROR line" one_error_line
  expect "line: $4" says "ERROR: _bulk_docs failed for solo: $4"
  expect "no stub sentence for a dump without stubs" not_says "$STUB_NOTE"
  expect "no GET (dump holds no stub)" count_is '^GET ' 0
  expect "no credential or host in output" no_secret_or_host
  expect "no success line" not_says "completed successfully"
}

bulk_fail_case "_bulk_docs 412" 412 '{"error":"missing_stub","reason":"Invalid attachment stub"}' "HTTP 412 error=missing_stub reason=Invalid attachment stub"
bulk_fail_case "_bulk_docs 400" 400 '{"error":"bad_request","reason":"Missing JSON list of '"'"'docs'"'"'"}' "HTTP 400 error=bad_request reason=Missing JSON list of 'docs'"
bulk_fail_case "_bulk_docs 401" 401 '{"error":"unauthorized","reason":"Name or password is incorrect."}' "HTTP 401 error=unauthorized reason=Name or password is incorrect."
bulk_fail_case "_bulk_docs answered by a proxy with an HTML page" 502 '<html><body>Bad Gateway</body></html>' "HTTP 502 (response body is not JSON)"
bulk_fail_case "_bulk_docs JSON body that is not an object" 500 '["x"]' "HTTP 500 (response body is not JSON)"
bulk_fail_case "_bulk_docs JSON body without error and reason" 500 '{}' "HTTP 500 error=none reason=none"
bulk_fail_case "_bulk_docs transport failure (no HTTP status)" fail "" "no HTTP status (the request did not complete)"

echo "_bulk_docs reason is bounded and held to one line"
new_env "$PLAIN_DUMP"
export DB_NAME=solo BULK_CODE=500 BULK_BODY="$(jq -c -n '{error: "e", reason: ("line1\nline2 " + ("x" * 5000))}')"
run_restore
expect "exit 5" rc_is 5
expect "exactly one ERROR line" one_error_line
expect "line is bounded" bash -c '[ "$(printf "%s\n" "$1" | grep "^ERROR:" | wc -c)" -lt 400 ]' _ "$OUT"

echo "multi-database: _bulk_docs line names the database"
new_env "$(multi othr "$PLAIN_DUMP")"
export BULK_CODE=412 BULK_BODY='{"error":"missing_stub","reason":"r"}'
run_restore
expect "exit 5" rc_is 5
expect "line names the database" says "ERROR: _bulk_docs failed for othr: HTTP 412 error=missing_stub reason=r"
expect "exactly one ERROR line" one_error_line

echo
echo "passed: $PASS, failed: $FAILN"
[ "$FAILN" -eq 0 ]
