#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=error-trap.sh
. "${SCRIPT_DIR}/error-trap.sh"
DUMP_FILE="/tmp/restore.json"

# shellcheck source=validate-target.sh
. "${SCRIPT_DIR}/validate-target.sh"
# Credentials go to curl through a config file, never into the URL (a user or password with @ / #
# would move the request to another host). Host and port are checked by entrypoint.sh (which also
# exports DB_RESOLVE); the database name is checked again here.
if [ -n "${DB_NAME:-}" ] && ! vt_valid_db_name "$DB_NAME"; then
  echo "ERROR: DATABASE_URL database name has characters CouchDB does not accept" >&2
  exit 5
fi
vt_couch_curl_init
BATCH_DIR=$(mktemp -d)
trap 'vt_couch_curl_cleanup; rm -rf "${BATCH_DIR}"' EXIT
BASE_URL="http://${DB_HOST}:${DB_PORT}"

echo "Starting CouchDB restore: ${DB_HOST}:${DB_PORT}/${DB_NAME:-<all>}"

RESTORE_STEP="download"
"${SCRIPT_DIR}/s3-download.sh" "${S3_BUCKET}" "${S3_KEY}" "/tmp/download.json.gz" || { echo "ERROR: S3 download failed" >&2; exit 3; }

if [ -n "${ENCRYPTION_KEY:-}" ]; then
  RESTORE_STEP="decrypt"
  "${SCRIPT_DIR}/decrypt.sh" "/tmp/download.json.gz" "/tmp/decrypted.json.gz" || { echo "ERROR: Decryption failed" >&2; exit 4; }
  RESTORE_STEP="decompress"
  gunzip -c /tmp/decrypted.json.gz > "${DUMP_FILE}"
  rm -f /tmp/download.json.gz /tmp/decrypted.json.gz
else
  RESTORE_STEP="decompress"
  gunzip -c /tmp/download.json.gz > "${DUMP_FILE}"
  rm -f /tmp/download.json.gz
fi

RESTORE_STEP="restore"

# Per-document results of the _bulk_docs answers. Error values of the database being restored are
# collected one per line in ERRS_FILE; the totals feed the summary line.
ERRS_FILE=$(mktemp)
TOTAL_REJECTED=0
TOTAL_CONFLICTS=0
SUMMARY_UNKNOWN=0
DB_POSTED=0
DB_UNREADABLE=0

# Keeps a CouchDB error text on one line, free of control characters and bounded in length.
oneline() {
  tr -cd '[:print:]' | cut -c1-200
}

# Largest _bulk_docs body (bytes) the restore builds. The documents of a database are cut into bodies of
# at most this size (a single larger document goes alone): curl holds a --data-binary @FILE body in
# memory, so one request per database cannot stay under the job memory limit for a large database.
BATCH_BYTES="${RESTORE_BATCH_BYTES:-16777216}"
case "${BATCH_BYTES}" in
  '' | *[!0-9]*) BATCH_BYTES=16777216 ;;
esac
[ "${BATCH_BYTES}" -ge 1 ] || BATCH_BYTES=16777216

# post_batch <db> <body file> <document count> <dump holds stubs: true|false>
# Posts one _bulk_docs body. A non-2xx answer ends the restore with exit status 5. A 2xx answer is read
# for per-document errors, which never change the exit status.
post_batch() {
  local DB="$1" BODY="$2" N="$3" STUBS="$4" RESP CODE RC=0 ERR REASON DETAIL
  RESP=$(mktemp)
  # The body goes through a file: one argument is capped at 128 KiB, so curl -d "$VAR" fails on large databases.
  CODE=$(curl -s -o "${RESP}" -w '%{http_code}' -X POST "${BASE_URL}/${DB}/_bulk_docs" \
    -H "Content-Type: application/json" \
    ${COUCH_CURL_OPTS[@]+"${COUCH_CURL_OPTS[@]}"} \
    --data-binary @"${BODY}") || RC=$?
  rm -f "${BODY}"
  case "${CODE}" in
    2??)
      DB_POSTED=$((DB_POSTED + N))
      # Read in an if-condition, so a jq failure on an empty or non-JSON body does not reach the error trap.
      if [ "$(jq -r 'type' "${RESP}" 2>/dev/null)" = "array" ]; then
        jq -r '.[] | select(type == "object" and has("error")) | .error | tostring' "${RESP}" 2>/dev/null \
          | tr -cd '[:print:]\n' | cut -c1-40 >> "${ERRS_FILE}" || true
      else
        DB_UNREADABLE=1
      fi
      rm -f "${RESP}"
      ;;
    *)
      ERR=""
      REASON=""
      if [ "${RC}" -ne 0 ] || [ -z "${CODE}" ] || [ "${CODE}" = "000" ]; then
        DETAIL="no HTTP status (the request did not complete)"
      elif jq -e 'type == "object"' "${RESP}" > /dev/null 2>&1; then
        ERR=$(jq -r '(.error // "") | tostring' "${RESP}" | oneline) || ERR=""
        REASON=$(jq -r '(.reason // "") | tostring' "${RESP}" | oneline) || REASON=""
        DETAIL="HTTP ${CODE} error=${ERR:-none} reason=${REASON:-none}"
      else
        DETAIL="HTTP ${CODE} (response body is not JSON)"
      fi
      rm -f "${RESP}"
      if [ "${STUBS}" = "true" ] && [ "${ERR}" = "missing_stub" ]; then
        DETAIL="${DETAIL}; the backup holds attachment stubs without their data (it was taken before attachments were included)"
      fi
      echo "ERROR: _bulk_docs failed for ${DB}: ${DETAIL}" >&2
      exit 5
      ;;
  esac
}

# post_docs <db> <jq array: path of the database in the dump, [] or ["<db>"]> <dump holds stubs: true|false> <all|stub|rest>
# Streams the selected documents (with _rev stripped) out of the dump with jq --stream, one compact
# document per line, cuts them into bodies of at most BATCH_BYTES and posts each body as soon as it
# is complete. Memory holds one document, never the dump or a body.
post_docs() {
  local DB="$1" PRE="$2" STUBS="$3" MODE="$4" SEL EMPTY=1 FILE N
  local ISSTUB='((._attachments? // {}) | [.[]? | select(type == "object" and .stub == true)] | length > 0)'
  case "${MODE}" in
    stub) SEL="select(${ISSTUB}) | " ;;
    rest) SEL="select(${ISSTUB} | not) | " ;;
    *) SEL="" ;;
  esac
  if [ "${MODE}" = "rest" ]; then EMPTY=0; fi

  # The rows array is at .rows (single-database dump) or .[$db].rows (all-databases dump). Truncating
  # the stream by 2 + the prefix length turns each row into a top-level value that fromstream rebuilds
  # on its own. The output of awk is one "<body file><TAB><document count>" line per finished body.
  while IFS=$'\t' read -r FILE N; do
    post_batch "$DB" "$FILE" "$N" "$STUBS"
  done < <(
    jq -c -n --stream --argjson pre "${PRE}" \
      "fromstream((\$pre | length + 2) | truncate_stream(inputs | select(.[0][0:(\$pre | length)] == \$pre and .[0][\$pre | length] == \"rows\"))) | .doc | ${SEL}del(._rev)" "${DUMP_FILE}" \
      | LC_ALL=C awk -v dir="${BATCH_DIR}" -v cap="${BATCH_BYTES}" -v emit_empty="${EMPTY}" '
          function openb() { nb++; file = dir "/batch." nb; printf "{\"docs\":[" > file; bytes = 9; cnt = 0; isopen = 1 }
          function closeb() { printf "]}" > file; close(file); printf "%s\t%d\n", file, cnt; fflush(); isopen = 0 }
          { len = length($0) + 1
            if (isopen && cnt > 0 && bytes + len > cap) closeb()
            if (!isopen) openb()
            printf "%s%s", (cnt > 0 ? "," : ""), $0 > file
            bytes += len; cnt++ }
          END { if (isopen) closeb(); else if (emit_empty == 1) { openb(); closeb() } }'
  )
  # A producer that failed (jq or awk) ends the restore: the batches posted so far stay written.
  wait "$!" || { echo "ERROR: reading the documents of database ${DB} from the dump failed" >&2; exit 5; }
}

# report_database <db>: one WARNING line when documents were rejected or the results were unreadable,
# and the totals for the summary line. No document id, reason text, URL or credential is printed.
report_database() {
  local DB R C BREAKDOWN
  DB=$(printf '%s' "$1" | oneline)
  if [ "${DB_UNREADABLE}" -eq 1 ]; then
    SUMMARY_UNKNOWN=1
    echo "WARNING: the per-document results of the _bulk_docs answer for database ${DB} could not be read, rejected documents (if any) are not counted" >&2
    return 0
  fi
  R=$(wc -l < "${ERRS_FILE}" | tr -d ' ')
  C=$(awk '$0 == "conflict" { n++ } END { print n + 0 }' "${ERRS_FILE}")
  TOTAL_REJECTED=$((TOTAL_REJECTED + R))
  TOTAL_CONFLICTS=$((TOTAL_CONFLICTS + C))
  if [ "${R}" -gt 0 ]; then
    BREAKDOWN=$(sort "${ERRS_FILE}" | uniq -c | sort -k1,1nr | head -10 | awk '{ c = $1; $1 = ""; sub(/^ /, ""); printf "%s%s=%s", (NR > 1 ? ", " : ""), $0, c }' | oneline) || BREAKDOWN=""
    echo "WARNING: ${R} of ${DB_POSTED} documents were rejected in database ${DB} (${BREAKDOWN}), the restore exit status is unchanged" >&2
  fi
}

# dump_keys: validity pass over the whole dump, one jq --stream read in constant memory. Prints the top
# level keys one per line, sorted. Fails (before any write) on an empty, truncated or not-an-object dump.
dump_keys() {
  jq -n --stream -r '
    reduce inputs as $e (null;
      if ($e[0] | length) == 0 then (if ($e[1] | type) == "object" then (. // {}) else ("not an object\n" | halt_error(6)) end)
      elif ($e[0][0] | type) == "string" then ((. // {}) | .[$e[0][0]] = 1)
      else ("not an object\n" | halt_error(6)) end)
    | if . == null then error("empty") else keys[] end' "${DUMP_FILE}"
}

# restore_database <db> <jq array: path of the database in the dump, [] or ["<db>"]>
restore_database() {
  local DB="$1" PRE="$2" HAS_ROWS HAS_STUB INFO CODE DOC_COUNT

  # The database must hold a rows array, else the restore would post nothing and still report success.
  # Streaming: a non-empty array shows as rows/<index> paths, an empty one as a rows path with value [].
  HAS_ROWS=$(jq -n --stream -r --argjson pre "${PRE}" '
    ($pre | length) as $o
    | ([first(inputs | select(.[0][0:$o] == $pre and (.[0] | length) > $o and .[0][$o] == "rows"
        and (((.[0] | length) == $o + 1 and .[1] == []) or ((.[0] | length) > $o + 1 and (.[0][$o + 1] | type) == "number"))) | true)] | length) > 0' "${DUMP_FILE}") || exit 5
  if [ "${HAS_ROWS}" != "true" ]; then
    echo "ERROR: database ${DB} in the dump has no rows array, restore stopped" >&2
    exit 5
  fi

  # A dump taken before attachments were included holds stubs (no data). Read in an assignment, so a
  # dump that is not valid JSON reaches the error trap with jq's status.
  # The scan streams the dump and stops at the first stub (an attachment object with "stub": true, six
  # path elements below the rows array of the database).
  HAS_STUB=$(jq -n --stream -r --argjson pre "${PRE}" '
    ($pre | length) as $o
    | ([first(inputs | select(
        (.[0] | length) == $o + 6 and .[1] == true
        and .[0][0:$o] == $pre and .[0][$o] == "rows" and .[0][$o + 2] == "doc"
        and .[0][$o + 3] == "_attachments" and .[0][$o + 5] == "stub") | true)] | length) > 0' "${DUMP_FILE}")

  if [ "${HAS_STUB}" = "true" ]; then
    # Stubs only restore over documents that still exist. Into a missing or empty database every stub
    # document answers 412 missing_stub after other shards have been written: refuse before any write.
    INFO=$(mktemp)
    CODE=$(curl -s -o "${INFO}" -w '%{http_code}' "${BASE_URL}/${DB}" ${COUCH_CURL_OPTS[@]+"${COUCH_CURL_OPTS[@]}"}) || CODE=""
    DOC_COUNT=""
    if [ "${CODE}" = "200" ]; then
      DOC_COUNT=$(jq -r 'if type == "object" and (.doc_count | type) == "number" then .doc_count else "" end' "${INFO}" 2>/dev/null) || DOC_COUNT=""
    fi
    rm -f "${INFO}"
    if [ "${CODE}" = "404" ] || [ "${DOC_COUNT}" = "0" ]; then
      echo "ERROR: backup of database ${DB} holds attachment stubs without their data (it was taken before attachments were included), cannot restore the attachments, database was not written" >&2
      exit 5
    fi
  fi

  # Create database if it doesn't exist
  curl -sf -X PUT "${BASE_URL}/${DB}" ${COUCH_CURL_OPTS[@]+"${COUCH_CURL_OPTS[@]}"} 2>/dev/null || true

  DB_POSTED=0
  DB_UNREADABLE=0
  : > "${ERRS_FILE}"
  if [ "${HAS_STUB}" = "true" ]; then
    # Stub documents go first, in their own request. With _rev stripped a stub document is either a
    # conflict (its id is live) or a 412 missing_stub (it is not), so a failing request writes nothing
    # and the other documents of the part are not posted.
    post_docs "$DB" "$PRE" "${HAS_STUB}" stub
    post_docs "$DB" "$PRE" "${HAS_STUB}" rest
  else
    post_docs "$DB" "$PRE" "${HAS_STUB}" all
  fi
  report_database "$DB"
}

if [ -n "${DB_NAME:-}" ]; then
  # Single database restore
  # A dump that is not valid JSON ends with status 4, the status jq gives it (console and deploy-manager
  # read it); the error trap prints the ERROR: line.
  # A valid JSON dump that is not an object (jq status 6 from dump_keys) ends with 5, as before.
  dump_keys > /dev/null || { RC=$?; if [ "${RC}" -eq 6 ]; then (exit 5); else (exit 4); fi; }
  echo "Restoring database: ${DB_NAME}"
  restore_database "${DB_NAME}" '[]'
else
  # Multi-database restore
  # Read the list in an assignment: a failure inside a for-loop word list is ignored by set -e.
  DBS=$(dump_keys) || { echo "ERROR: Dump is not a valid multi-database CouchDB dump" >&2; exit 5; }
  # Every name is checked before the first write: a key outside the allowed characters ends the
  # restore, so no database is left out without a signal.
  while IFS= read -r DB; do
    [ -z "$DB" ] && continue
    vt_valid_db_name "$DB" || { echo "ERROR: a database name in the dump has characters CouchDB does not accept, restore stopped before any write" >&2; exit 5; }
  done <<<"${DBS}"
  # shellcheck disable=SC2086
  for DB in ${DBS}; do
    echo "Restoring database: ${DB}"
    restore_database "${DB}" "$(jq -cn --arg db "${DB}" '[$db]')"
  done
fi

rm -f "${DUMP_FILE}" "${ERRS_FILE}"
if [ "${SUMMARY_UNKNOWN}" -eq 1 ]; then
  echo "CouchDB restore summary: unknown documents rejected, unknown conflicts"
else
  echo "CouchDB restore summary: ${TOTAL_REJECTED} documents rejected, ${TOTAL_CONFLICTS} conflicts"
fi
echo "CouchDB restore completed successfully"
