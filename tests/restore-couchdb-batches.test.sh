#!/bin/bash
# Shim tests: restore-couchdb.sh streams the dump and posts each database in _bulk_docs bodies of at
# most RESTORE_BATCH_BYTES (here forced small). s3-download.sh and curl are shims; jq is the real one.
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

new_env() { # fixture content (written as one gzip member per argument)
  WORK=$(mktemp -d)
  mkdir -p "$WORK/bin" "$WORK/scripts" "$WORK/bodies"
  export STUB_LOG="$WORK/log" BODIES="$WORK/bodies" POSTN="$WORK/postn"
  : >"$STUB_LOG"
  echo 0 >"$POSTN"
  : >"$WORK/fixture.json.gz"
  local part
  for part in "$@"; do printf '%s' "$part" | gzip -c >>"$WORK/fixture.json.gz"; done
  export FIXTURE="$WORK/fixture.json.gz"
  cp "$ROOT/scripts/restore-couchdb.sh" "$ROOT/scripts/validate-target.sh" "$ROOT/scripts/error-trap.sh" "$WORK/scripts/"
  cat >"$WORK/scripts/s3-download.sh" <<'STUB'
#!/bin/bash
cp "$FIXTURE" "$3"
STUB
  # Logs "POST <db>" / "PUT <db>" / "GET <db>"; POST bodies are kept in $BODIES (named by number).
  # FAIL_POST=n answers 500 to the nth POST; REJECT=1 answers every document with a forbidden error.
  cat >"$WORK/bin/curl" <<'STUB'
#!/bin/bash
out=""; file=""; url=""; method=GET; prev=""
for a in "$@"; do
  case "$prev" in -o) out="$a" ;; -X) method="$a" ;; esac
  case "$a" in @*) file="${a#@}" ;; http://*) url="$a" ;; esac
  prev="$a"
done
db="${url#http://*/}"; db="${db%%/*}"
echo "$method $db" >>"$STUB_LOG"
code=200
if [ -n "$file" ]; then
  n=$(($(cat "$POSTN") + 1)); echo "$n" >"$POSTN"
  cp "$file" "$BODIES/$(printf '%04d' "$n").$db.json"
  code=201
  if [ "${FAIL_POST:-0}" = "$n" ]; then
    code=500; [ -n "$out" ] && echo '{"error":"boom","reason":"x"}' >"$out"
  elif [ "${REJECT:-0}" = "1" ]; then
    [ -n "$out" ] && jq -c '[.docs[] | {id: ._id, error: "forbidden", reason: "no"}]' "$file" >"$out"
  else
    [ -n "$out" ] && echo '[]' >"$out"
  fi
elif [ "$method" = "GET" ] && [ -n "$out" ]; then
  echo '{"doc_count":5}' >"$out"
fi
case "$*" in *'%{http_code}'*) printf '%s' "$code" ;; esac
exit 0
STUB
  chmod +x "$WORK/bin"/* "$WORK/scripts"/*
  export PATH="$WORK/bin:$PATH"
  export S3_BUCKET=backups S3_KEY=couchdb/x.json.gz DB_HOST=10.9.9.9 DB_PORT=8080
  unset DB_NAME ENCRYPTION_KEY DB_USER DB_PASSWORD FAIL_POST REJECT
  export RESTORE_BATCH_BYTES=2000
}

run_restore() {
  OUT=$(bash "$WORK/scripts/restore-couchdb.sh" 2>&1)
  RC=$?
  export OUT
  printf '%s\n' "$OUT" | sed 's/^/    | /' | tail -8
}

rc_is() { [ "$RC" -eq "$1" ]; }
says() { printf '%s' "$OUT" | grep -qF -- "$1"; }
count_says() { [ "$(printf '%s\n' "$OUT" | grep -cF -- "$1")" -eq "$2" ]; }
bodies() { ls "$BODIES" | wc -l | tr -d ' '; }
posts_to() { [ "$(grep -c "^POST $1\$" "$STUB_LOG")" -eq "$2" ]; }
total_docs() { cat "$BODIES"/*."$1".json 2>/dev/null | jq -s '[.[].docs | length] | add // 0'; }
unique_ids() { cat "$BODIES"/*."$1".json | jq -s '[.[].docs[]._id] | unique | length'; }
no_rev() { ! grep -q '_rev' "$BODIES"/*.json; }
max_body() { local m=0 f s; for f in "$BODIES"/*.json; do s=$(wc -c <"$f"); [ "$s" -gt "$m" ] && m=$s; done; echo "$m"; }
no_writes() { ! grep -qE '^(PUT|POST) ' "$STUB_LOG"; }
export -f bodies posts_to total_docs unique_ids max_body

# docs <prefix> <count> <pad> -> JSON rows array (one row per document, _id = <prefix><n>)
rows() {
  jq -c -n --arg p "$1" --argjson n "$2" --argjson pad "$3" \
    '[range($n) | {id: "\($p)\(.)", key: "\($p)\(.)", value: {rev: "1-x"}, doc: {_id: "\($p)\(.)", _rev: "1-x", pad: ("x" * $pad)}}]'
}
db_json() { printf '{"total_rows":%s,"offset":0,"rows":%s}' "$2" "$1"; }

A=$(rows a 40 100)
B=$(rows b 40 100)

echo "all databases, single-line layout, cap 2000 bytes"
new_env "{\"a\":$(db_json "$A" 40),\"b\":$(db_json "$B" 40)}"
run_restore
expect "exit 0 and completed line" rc_is 0
expect "completed line" says "CouchDB restore completed successfully"
expect "database a posted in several bodies" bash -c '[ "$(grep -c "^POST a$" "$1")" -ge 3 ]' _ "$STUB_LOG"
expect "all 40 documents of a posted" bash -c '[ "$(total_docs a)" = 40 ]'
expect "each document of a posted once" bash -c '[ "$(unique_ids a)" = 40 ]'
expect "all 40 documents of b posted" bash -c '[ "$(total_docs b)" = 40 ]'
expect "_rev stripped" no_rev
expect "no body over the cap" bash -c '[ "$(max_body)" -le 2000 ]'
expect "a before b" bash -c '[ "$(grep -n "^POST" "$1" | head -1 | grep -c " a$")" = 1 ]' _ "$STUB_LOG"
expect "summary line" says "CouchDB restore summary: 0 documents rejected, 0 conflicts"
echo "   max body: $(max_body)"

echo "all databases, raw layout (rows on separate lines, gzip members)"
RAW_A=$(jq -r 'map(tostring) | join(",\n")' <<<"$A")
RAW_B=$(jq -r 'map(tostring) | join(",\n")' <<<"$B")
new_env '{' '"a":' "{\"total_rows\":40,\"offset\":0,\"rows\":[
${RAW_A}
]}" ',"b":' "{\"total_rows\":40,\"offset\":0,\"rows\":[
${RAW_B}
]}" '}'
run_restore
expect "exit 0" rc_is 0
expect "all documents of a posted once" bash -c '[ "$(total_docs a)" = 40 ] && [ "$(unique_ids a)" = 40 ]'
expect "all documents of b posted once" bash -c '[ "$(total_docs b)" = 40 ] && [ "$(unique_ids b)" = 40 ]'
expect "_rev stripped" no_rev

echo "single database dump (DB_NAME), raw layout"
new_env "{\"total_rows\":40,\"offset\":0,\"rows\":[
${RAW_A}
]}"
export DB_NAME=solo
run_restore
expect "exit 0" rc_is 0
expect "all documents posted once to solo" bash -c '[ "$(total_docs solo)" = 40 ] && [ "$(unique_ids solo)" = 40 ]'
expect "several bodies" bash -c '[ "$(bodies)" -ge 3 ]'
unset DB_NAME

echo "a document larger than the cap goes alone"
BIGROWS=$(jq -c -n --argjson a "$(rows s 3 10)" --argjson b "$(rows huge 1 5000)" --argjson c "$(rows t 3 10)" '$a + $b + $c')
new_env "{\"a\":$(db_json "$BIGROWS" 7)}"
export RESTORE_BATCH_BYTES=1000
run_restore
expect "exit 0" rc_is 0
expect "all 7 documents posted" bash -c '[ "$(total_docs a)" = 7 ]'
expect "the big document is alone in its body" bash -c '[ "$(grep -l "huge0" "$BODIES"/*.json | xargs jq ".docs | length")" = 1 ]'

echo "an empty database still makes its one request"
new_env '{"e":{"total_rows":0,"offset":0,"rows":[]}}'
run_restore
expect "exit 0" rc_is 0
expect "one POST with no documents" bash -c 'posts_to e 1 && [ "$(total_docs e)" = 0 ]'

echo "stub documents first, across batches"
STUBROWS=$(jq -c -n '[range(30) | {id: "x\(.)", doc: ({_id: "x\(.)", _rev: "1-x", pad: ("x" * 100)} + (if . % 3 == 0 then {_attachments: {"f.txt": {stub: true, length: 3}}} else {} end))}]')
new_env "{\"a\":$(db_json "$STUBROWS" 30)}"
run_restore
expect "exit 0" rc_is 0
expect "all 30 documents posted once" bash -c '[ "$(total_docs a)" = 30 ] && [ "$(unique_ids a)" = 30 ]'
expect "every body of stub documents precedes every other body" bash -c '
  seen_plain=0
  for f in $(ls "$BODIES" | sort); do
    s=$(jq "[.docs[] | select(has(\"_attachments\"))] | length" "$BODIES/$f"); t=$(jq ".docs | length" "$BODIES/$f")
    if [ "$s" -gt 0 ] && [ "$s" -ne "$t" ]; then exit 1; fi
    if [ "$s" -eq 0 ]; then seen_plain=1; elif [ "$seen_plain" -eq 1 ]; then exit 1; fi
  done
  [ "$seen_plain" -eq 1 ]'

echo "rejections are aggregated per database over its batches"
new_env "{\"a\":$(db_json "$A" 40),\"b\":$(db_json "$B" 40)}"
export REJECT=1
run_restore
expect "exit 0" rc_is 0
expect "one WARNING for a" count_says "WARNING: 40 of 40 documents were rejected in database a (forbidden=40)" 1
expect "one WARNING for b" count_says "WARNING: 40 of 40 documents were rejected in database b (forbidden=40)" 1
expect "summary totals add up" says "CouchDB restore summary: 80 documents rejected, 0 conflicts"
unset REJECT

echo "a non-2xx on a later batch ends the restore with one ERROR line"
new_env "{\"a\":$(db_json "$A" 40)}"
export FAIL_POST=3
run_restore
expect "exit 5" rc_is 5
expect "one _bulk_docs ERROR line" count_says "ERROR: _bulk_docs failed for a: HTTP 500 error=boom reason=x" 1
expect "no posts after the failed one" bash -c '[ "$(bodies)" = 3 ]'
expect "the ERROR line carries no URL" bash -c '! printf "%s" "$OUT" | grep "ERROR:" | grep -q "http://"'
unset FAIL_POST

echo "dumps that are empty, truncated, not JSON or not an object write nothing"
check_refused() {
  run_restore
  expect "$1: exit 5" rc_is 5
  expect "$1: ERROR line" says "ERROR: Dump is not a valid multi-database CouchDB dump"
  expect "$1: no PUT and no POST" no_writes
}
new_env ''
check_refused "empty dump"
new_env "{\"a\":$(db_json "$A" 40),\"b\":$(db_json "$B" 40)}"
TRUNC=$(printf '{"a":%s,"b":{"total_rows":40,"offset":0,"rows":[%s' "$(db_json "$A" 40)" "$(jq -c '.[0:10]' <<<"$B" | sed 's/^\[//; s/\]$//')")
new_env "$TRUNC"
check_refused "dump cut in the middle of the second database"
new_env 'this is {not json'
check_refused "not JSON"
new_env '[1,2,3]'
check_refused "an array"
new_env '"text"'
check_refused "a string"

echo "database names are validated before the first write"
new_env "{\"a\":$(db_json "$A" 4),\"B ad\":$(db_json "$B" 4)}"
run_restore
expect "exit 5" rc_is 5
expect "name ERROR line" says "ERROR: a database name in the dump has characters CouchDB does not accept"
expect "no PUT and no POST" no_writes

echo "databases are restored in sorted order"
new_env "{\"zeta\":$(db_json "$B" 4),\"alpha\":$(db_json "$A" 4)}"
run_restore
expect "alpha before zeta" bash -c '[ "$(grep "^POST" "$1" | uniq | tr "\n" " ")" = "POST alpha POST zeta " ]' _ "$STUB_LOG"

echo
echo "passed: $PASS, failed: $FAILN"
[ "$FAILN" -eq 0 ]
