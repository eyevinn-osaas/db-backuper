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
trap 'vt_couch_curl_cleanup' EXIT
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

# post_docs <db> <jq path to the rows array> <dump holds stubs: true|false> <all|stub|rest>
# Posts the selected documents (with _rev stripped) in one _bulk_docs request. A non-2xx answer ends
# the restore with exit status 5. A 2xx answer is read for per-document errors, which never change
# the exit status.
post_docs() {
  local DB="$1" ROWS="$2" STUBS="$3" MODE="$4" BODY RESP CODE RC=0 ERR REASON DETAIL N SEL
  local ISSTUB='((._attachments? // {}) | [.[]? | select(type == "object" and .stub == true)] | length > 0)'
  case "${MODE}" in
    stub) SEL="select(${ISSTUB}) | " ;;
    rest) SEL="select(${ISSTUB} | not) | " ;;
    *) SEL="" ;;
  esac

  # Extract docs and strip _rev for clean insert
  # The body goes through a file: one argument is capped at 128 KiB, so curl -d "$VAR" fails on large databases.
  BODY=$(mktemp)
  RESP=$(mktemp)
  jq -c --arg db "$DB" "{docs: [${ROWS}[].doc | ${SEL}del(._rev)]}" "${DUMP_FILE}" > "${BODY}"
  N=$(jq -r '.docs | length' "${BODY}")
  if [ "${MODE}" = "rest" ] && [ "${N}" = "0" ]; then
    rm -f "${BODY}" "${RESP}"
    return 0
  fi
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

# restore_database <db> <jq path to the rows array of that database in the dump>
restore_database() {
  local DB="$1" ROWS="$2" HAS_STUB INFO CODE DOC_COUNT

  # A dump taken before attachments were included holds stubs (no data). Read in an assignment, so a
  # dump that is not valid JSON reaches the error trap with jq's status.
  HAS_STUB=$(jq -r --arg db "$DB" "[${ROWS}[].doc._attachments? // {} | .[]? | select(type == \"object\" and .stub == true)] | length > 0" "${DUMP_FILE}")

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
    post_docs "$DB" "$ROWS" "${HAS_STUB}" stub
    post_docs "$DB" "$ROWS" "${HAS_STUB}" rest
  else
    post_docs "$DB" "$ROWS" "${HAS_STUB}" all
  fi
  report_database "$DB"
}

if [ -n "${DB_NAME:-}" ]; then
  # Single database restore
  echo "Restoring database: ${DB_NAME}"
  restore_database "${DB_NAME}" '.rows'
else
  # Multi-database restore
  # Read the list in an assignment: a failure inside a for-loop word list is ignored by set -e.
  DBS=$(jq -r 'if type == "object" then keys[] else error("not an object") end' "${DUMP_FILE}") || { echo "ERROR: Dump is not a valid multi-database CouchDB dump" >&2; exit 5; }
  # Every name is checked before the first write: a key outside the allowed characters ends the
  # restore, so no database is left out without a signal.
  while IFS= read -r DB; do
    [ -z "$DB" ] && continue
    vt_valid_db_name "$DB" || { echo "ERROR: a database name in the dump has characters CouchDB does not accept, restore stopped before any write" >&2; exit 5; }
  done <<<"${DBS}"
  # shellcheck disable=SC2086
  for DB in ${DBS}; do
    echo "Restoring database: ${DB}"
    restore_database "${DB}" '.[$db].rows'
  done
fi

rm -f "${DUMP_FILE}" "${ERRS_FILE}"
if [ "${SUMMARY_UNKNOWN}" -eq 1 ]; then
  echo "CouchDB restore summary: unknown documents rejected, unknown conflicts"
else
  echo "CouchDB restore summary: ${TOTAL_REJECTED} documents rejected, ${TOTAL_CONFLICTS} conflicts"
fi
echo "CouchDB restore completed successfully"
