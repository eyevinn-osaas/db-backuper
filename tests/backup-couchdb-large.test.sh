#!/bin/bash
# Memory test for backup-couchdb.sh, all-databases path. The curl shim generates an _all_docs body
# larger than 1 GiB on the fly (nothing is stored), the script runs, and the peak RSS (VmHWM in
# /proc/<pid>/status) of every process of the job must stay under RSS_BOUND_MIB, far below the
# smallest pod limit (512Mi, dev LimitRange default). Linux only (reads /proc).
# BODY_MIB overrides the body size (default 1100); RSS_BOUND_MIB the bound (default 128).
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BODY_MIB="${BODY_MIB:-1100}"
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
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/bin" "$WORK/scripts"
cp "$ROOT/scripts/backup-couchdb.sh" "$ROOT/scripts/validate-target.sh" "$WORK/scripts/"
cat >"$WORK/scripts/s3-upload.sh" <<'STUB'
#!/bin/bash
echo "upload $*" >>"$STUB_LOG"
ls -l "$1" >>"$STUB_LOG"
# The dump must be one valid JSON object keyed by database name (checked as a stream).
if gunzip -c "$1" | jq -n --stream 'reduce inputs as $e (0; . + 1) | if . == 0 then error("empty") else empty end' >/dev/null 2>&1; then
  echo "dump-valid" >>"$STUB_LOG"
fi
gunzip -c "$1" | head -c 21 >"$WORK_HEAD"
STUB
# Body: {"total_rows":N,"offset":0,"rows":[ROW,ROW,...,ROW]}, generated, never stored.
cat >"$WORK/bin/curl" <<'STUB'
#!/bin/bash
url="$2"
case "$url" in
  */_all_dbs) echo '["big"]'; exit 0 ;;
esac
body() {
  row='{"id":"d","key":"d","value":{"rev":"1-x"},"doc":{"_id":"d","_rev":"1-x","pad":"'$(head -c 1000 /dev/zero | tr '\0' x)'"}}'
  n=$(( BODY_MIB * 1048576 / (${#row} + 1) ))
  printf '{"total_rows":%s,"offset":0,"rows":[' "$n"
  yes "${row}," | head -n "$((n - 1))"
  printf '%s]}' "$row"
}
# An old-style call (-o FILE) writes the body to a file; the streamed call writes to stdout.
if [ "${3:-}" = "-o" ]; then body >"$4"; else body; fi
STUB
chmod +x "$WORK/bin/curl" "$WORK/scripts"/*
export PATH="$WORK/bin:$PATH"
export STUB_LOG="$WORK/log" BODY_MIB WORK_HEAD="$WORK/head"
export S3_BUCKET=backups S3_KEY=couchdb/x.json.gz DB_HOST=10.9.9.9 DB_PORT=8080
unset DB_NAME ENCRYPTION_KEY DB_USER DB_PASSWORD
: >"$STUB_LOG"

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

echo "all databases, one database with a ~${BODY_MIB} MiB _all_docs body, bound ${RSS_BOUND_MIB} MiB"
start=$(date +%s)
bash "$WORK/scripts/backup-couchdb.sh" >"$WORK/out" 2>&1 &
JOB=$!
PEAK_KB=0
PEAK_PROC=""
ABORTED=0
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
    pkill -KILL -P "$JOB" 2>/dev/null
    for pid in $(descendants "$JOB"); do kill -KILL "$pid" 2>/dev/null; done
    kill -KILL "$JOB" 2>/dev/null
    break
  fi
  sleep 0.2
done
wait "$JOB" 2>/dev/null
RC=$?
elapsed=$(( $(date +%s) - start ))
[ "$elapsed" -lt 1 ] && elapsed=1
echo "    peak VmHWM of any process: $((PEAK_KB / 1024)) MiB (${PEAK_PROC}); ${elapsed}s; $((BODY_MIB / elapsed)) MiB/s of body"
sed 's/^/    | /' "$WORK/out" | tail -5

if [ "$ABORTED" -eq 0 ] && [ "$RC" -eq 0 ]; then ok "job exits 0"; else bad "job exits 0 (rc=$RC, aborted=$ABORTED)"; fi
if [ "$PEAK_KB" -le $((RSS_BOUND_MIB * 1024)) ] && [ "$PEAK_KB" -gt 0 ]; then ok "peak RSS under ${RSS_BOUND_MIB} MiB"; else bad "peak RSS under ${RSS_BOUND_MIB} MiB"; fi
if grep -q '^upload' "$STUB_LOG"; then ok "dump uploaded"; else bad "dump uploaded"; fi
if grep -q '^dump-valid' "$STUB_LOG"; then ok "dump is valid JSON"; else bad "dump is valid JSON"; fi
if [ "$(cat "$WORK/head" 2>/dev/null)" = '{"big":{"total_rows":' ]; then ok "dump starts with the database key"; else bad "dump starts with the database key"; fi

echo
echo "passed: $PASS, failed: $FAILN"
rm -f /tmp/backup.json.gz /tmp/backup.json.gz.enc
[ "$FAILN" -eq 0 ]
