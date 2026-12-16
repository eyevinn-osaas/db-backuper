#!/bin/bash
# Memory test for restore-couchdb.sh. The fixture dump (gzip, a few MB: rows compress about 1000 to 1)
# is generated on the fly; the script writes it uncompressed (BODY_MIB MiB of rows) to /tmp/restore.json,
# restores it through a curl shim that counts bytes and documents per _bulk_docs body and deletes the
# body, and the peak RSS (VmHWM in /proc/<pid>/status) of every process of the job must stay under
# RSS_BOUND_MIB, far below the smallest pod limit (512Mi, dev LimitRange default). Both layouts are
# covered: the all-databases dump in the raw CouchDB layout (rows on separate lines, a series of gzip
# members) and the single-database dump (DB_NAME set). Linux only (reads /proc).
# BODY_MIB overrides the size of the big database (default 600); RSS_BOUND_MIB the bound (default 128);
# SCRIPTS_DIR the directory holding restore-couchdb.sh, validate-target.sh and error-trap.sh.
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPTS_DIR="${SCRIPTS_DIR:-$ROOT/scripts}"
BODY_MIB="${BODY_MIB:-600}"
RSS_BOUND_MIB="${RSS_BOUND_MIB:-128}"
PASS=0
FAILN=0
ok() { PASS=$((PASS + 1)); echo "  ok   $1"; }
bad() { FAILN=$((FAILN + 1)); echo "  FAIL $1"; }

if [ ! -r /proc/self/status ]; then
  echo "SKIP: /proc not available (Linux only)"
  exit 0
fi

WORK=$(mktemp -d)
trap 'rm -rf "$WORK" /tmp/restore.json /tmp/download.json.gz' EXIT
mkdir -p "$WORK/bin" "$WORK/scripts"
cp "$SCRIPTS_DIR/restore-couchdb.sh" "$SCRIPTS_DIR/validate-target.sh" "$SCRIPTS_DIR/error-trap.sh" "$WORK/scripts/"
cat >"$WORK/scripts/s3-download.sh" <<'STUB'
#!/bin/bash
cp "$FIXTURE" "$3"
STUB
# Every POST is logged as "post <db> <bytes> <documents> <documents with _rev>"; the body is deleted.
cat >"$WORK/bin/curl" <<'STUB'
#!/bin/bash
out=""
file=""
url=""
prev=""
for a in "$@"; do
  case "$prev" in -o) out="$a" ;; esac
  case "$a" in @*) file="${a#@}" ;; http://*) url="$a" ;; esac
  prev="$a"
done
if [ -n "$file" ]; then
  db="${url#http://*/}"
  db="${db%%/*}"
  echo "post $db $(stat -c%s "$file") $(grep -o '"_id":"d"' "$file" | wc -l) $(grep -o '_rev' "$file" | wc -l)" >>"$STUB_LOG"
  rm -f "$file"
  [ -n "$out" ] && echo '[]' >"$out"
fi
case "$*" in *'%{http_code}'*) printf 201 ;; esac
exit 0
STUB
chmod +x "$WORK/bin/curl" "$WORK/scripts"/*
export PATH="$WORK/bin:$PATH"
export STUB_LOG="$WORK/log" FIXTURE="$WORK/fixture.json.gz"
export S3_BUCKET=backups S3_KEY=couchdb/x.json.gz DB_HOST=10.9.9.9 DB_PORT=8080
unset DB_NAME ENCRYPTION_KEY DB_USER DB_PASSWORD

# rows_body <MiB>: {"total_rows":N,"offset":0,"rows":[ROW,\nROW,\n...ROW]} in the raw CouchDB layout.
rows_body() {
  local row n
  row='{"id":"d","key":"d","value":{"rev":"1-x"},"doc":{"_id":"d","_rev":"1-x","pad":"'$(head -c 1000 /dev/zero | tr '\0' x)'"}}'
  n=$(($1 * 1048576 / (${#row} + 1)))
  printf '{"total_rows":%s,"offset":0,"rows":[\n' "$n"
  yes "${row}," | head -n "$((n - 1))"
  printf '%s]}' "$row"
  echo "$n" >"$WORK/rows.$1"
}
# member <text>: one gzip member, the layout the backup writes.
member() { printf '%s' "$1" | gzip; }
all_dbs_fixture() {
  {
    member '{'
    member '"big":'
    rows_body "$BODY_MIB" | gzip
    member ',"small":'
    rows_body 2 | gzip
    member '}'
  } >"$FIXTURE"
}
single_fixture() { rows_body "$BODY_MIB" | gzip >"$FIXTURE"; }

# All descendants of $1 (pids), one per line.
descendants() {
  awk -v root="$1" '
    { pid = FILENAME; sub(/^\/proc\//, "", pid); sub(/\/stat$/, "", pid)
      line = $0; sub(/^.*\) /, "", line); split(line, f, " "); par[pid] = f[2] }
    END {
      n = 1; q[1] = root; seen[root] = 1
      for (i = 1; i <= n; i++) for (p in par) if (par[p] == q[i] && !(p in seen)) { seen[p] = 1; q[++n] = p; print p }
    }' /proc/[0-9]*/stat 2>/dev/null
}

# run_case <label> <expected documents>
run_case() {
  local label="$1" expect_docs="$2" start elapsed JOB PEAK_KB=0 PEAK_PROC="" ABORTED=0 RC hwm pid
  : >"$STUB_LOG"
  echo "$label, ~${BODY_MIB} MiB database, bound ${RSS_BOUND_MIB} MiB"
  start=$(date +%s)
  bash "$WORK/scripts/restore-couchdb.sh" >"$WORK/out" 2>&1 &
  JOB=$!
  while kill -0 "$JOB" 2>/dev/null; do
    for pid in $JOB $(descendants "$JOB"); do
      hwm=$(awk '/^VmHWM:/ { print $2 }' "/proc/$pid/status" 2>/dev/null) || continue
      if [ -n "$hwm" ] && [ "$hwm" -gt "$PEAK_KB" ]; then
        PEAK_KB=$hwm
        PEAK_PROC=$(tr '\0' ' ' <"/proc/$pid/cmdline" 2>/dev/null | cut -c1-60)
      fi
    done
    if [ "$PEAK_KB" -gt $((RSS_BOUND_MIB * 1024)) ]; then
      ABORTED=1
      for pid in $(descendants "$JOB"); do kill -KILL "$pid" 2>/dev/null; done
      kill -KILL "$JOB" 2>/dev/null
      break
    fi
    sleep 0.2
  done
  wait "$JOB" 2>/dev/null
  RC=$?
  elapsed=$(($(date +%s) - start))
  [ "$elapsed" -lt 1 ] && elapsed=1
  echo "    peak VmHWM of any process: $((PEAK_KB / 1024)) MiB (${PEAK_PROC}); ${elapsed}s; $((BODY_MIB / elapsed)) MiB/s of rows"
  sed 's/^/    | /' "$WORK/out" | tail -4

  if [ "$ABORTED" -eq 0 ] && [ "$RC" -eq 0 ] && grep -q 'CouchDB restore completed successfully' "$WORK/out"; then ok "$label: restore completes"; else bad "$label: restore completes (rc=$RC, aborted=$ABORTED)"; fi
  if [ "$PEAK_KB" -le $((RSS_BOUND_MIB * 1024)) ] && [ "$PEAK_KB" -gt 0 ]; then ok "$label: peak RSS under ${RSS_BOUND_MIB} MiB"; else bad "$label: peak RSS under ${RSS_BOUND_MIB} MiB"; fi
  if [ "$ABORTED" -eq 0 ]; then
    local posted revs maxb
    posted=$(awk '$1 == "post" { n += $4 } END { print n + 0 }' "$STUB_LOG")
    revs=$(awk '$1 == "post" { n += $5 } END { print n + 0 }' "$STUB_LOG")
    maxb=$(awk '$1 == "post" && $3 > m { m = $3 } END { print m + 0 }' "$STUB_LOG")
    echo "    posts: $(grep -c '^post' "$STUB_LOG"), largest body ${maxb} bytes, documents ${posted}"
    if [ "$posted" -eq "$expect_docs" ]; then ok "$label: every document posted exactly once"; else bad "$label: every document posted exactly once (${posted} of ${expect_docs})"; fi
    if [ "$revs" -eq 0 ]; then ok "$label: _rev stripped"; else bad "$label: _rev stripped"; fi
    if [ "$maxb" -le 33554432 ] && [ "$maxb" -gt 0 ]; then ok "$label: bodies stay at or under the cap"; else bad "$label: bodies stay at or under the cap (${maxb})"; fi
  fi
}

all_dbs_fixture
BIG=$(cat "$WORK/rows.$BODY_MIB")
SMALL=$(cat "$WORK/rows.2")
run_case "all databases (raw layout, gzip members)" $((BIG + SMALL))

single_fixture
export DB_NAME=big
run_case "single database (DB_NAME set)" "$BIG"

echo
echo "passed: $PASS, failed: $FAILN"
[ "$FAILN" -eq 0 ]
