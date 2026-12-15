#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
DUMP_FILE="/tmp/backup.json.gz"

# shellcheck source=validate-target.sh
. "${SCRIPT_DIR}/validate-target.sh"
# Credentials go to curl through a config file, never into the URL (a user or password with @ / #
# would move the request to another host). Host and port are checked by entrypoint.sh (which also
# exports DB_RESOLVE); the database name is checked again here.
if [ -n "${DB_NAME:-}" ] && ! vt_valid_db_name "$DB_NAME"; then
  echo "ERROR: DATABASE_URL database name has characters CouchDB does not accept" >&2
  exit 2
fi
vt_couch_curl_init
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"; vt_couch_curl_cleanup' EXIT
BASE_URL="http://${DB_HOST}:${DB_PORT}"

# attachments=true inlines each attachment's bytes (base64) in its document, so the dump holds no
# attachment stub. A stub dump cannot be restored into an empty database (412 missing_stub).
ALL_DOCS_QUERY="include_docs=true&attachments=true"

echo "Starting CouchDB backup: ${DB_HOST}:${DB_PORT}/${DB_NAME:-<all>}"

if [ -n "${DB_NAME:-}" ]; then
  # Single database backup
  curl -sf "${BASE_URL}/${DB_NAME}/_all_docs?${ALL_DOCS_QUERY}" ${COUCH_CURL_OPTS[@]+"${COUCH_CURL_OPTS[@]}"} \
    | gzip > "${DUMP_FILE}" || { echo "ERROR: CouchDB dump failed" >&2; exit 2; }
else
  # All databases backup
  DBS=$(curl -sf "${BASE_URL}/_all_dbs" ${COUCH_CURL_OPTS[@]+"${COUCH_CURL_OPTS[@]}"} | jq -r '.[] | select(startswith("_") | not)') || { echo "ERROR: Failed to list databases" >&2; exit 2; }
  # Every name is checked before the first dump: a name outside the allowed characters ends the
  # job, so no database is left out of the dump without a signal.
  while IFS= read -r DB; do
    [ -z "$DB" ] && continue
    vt_valid_db_name "$DB" || { echo "ERROR: a database name returned by _all_dbs has characters CouchDB does not accept, backup stopped" >&2; exit 2; }
  done <<<"${DBS}"
  # Document data never goes through argv (one argument is capped at 128 KiB, MAX_ARG_STRLEN) and
  # never sits in memory: each _all_docs body streams from curl into gzip. The dump is a series of
  # gzip members (`{`, `"<db>":`, the body, `,`, ... `}`) that gunzip reads as one stream, so the
  # format is the same object keyed by database name as before.
  printf '{' | gzip > "${DUMP_FILE}"
  sep=""
  for DB in ${DBS}; do
    echo "Backing up database: ${DB}"
    PART="${TMP}/part.json.gz"
    # pipefail: a transfer that ends early (curl non-zero) fails the pipeline.
    curl -sf "${BASE_URL}/${DB}/_all_docs?${ALL_DOCS_QUERY}" ${COUCH_CURL_OPTS[@]+"${COUCH_CURL_OPTS[@]}"} \
      | gzip > "${PART}" || { echo "ERROR: Failed to dump ${DB}" >&2; exit 2; }
    # Validity check in constant memory (jq --stream emits events, never the whole value). An empty
    # body gives zero events and exits 0 under `inputs | empty`, so the events are counted.
    gunzip -c "${PART}" | jq -n --stream 'reduce inputs as $e (0; . + 1) | if . == 0 then error("empty body") else empty end' >/dev/null 2>&1 \
      || { echo "ERROR: Failed to dump ${DB}" >&2; exit 2; }
    { printf '%s' "$sep"; jq -cn --arg db "$DB" '$db' | tr -d '\n'; printf ':'; } | gzip >> "${DUMP_FILE}"
    cat "${PART}" >> "${DUMP_FILE}"
    rm -f "${PART}"
    sep=","
  done
  printf '}' | gzip >> "${DUMP_FILE}"
fi

DUMP_SIZE=$(stat -c%s "${DUMP_FILE}" 2>/dev/null || stat -f%z "${DUMP_FILE}")
echo "Dump completed: ${DUMP_SIZE} bytes (compressed)"

UPLOAD_FILE="${DUMP_FILE}"
if [ -n "${ENCRYPTION_KEY:-}" ]; then
  ENCRYPTED_FILE="/tmp/backup.json.gz.enc"
  "${SCRIPT_DIR}/encrypt.sh" "${DUMP_FILE}" "${ENCRYPTED_FILE}"
  UPLOAD_FILE="${ENCRYPTED_FILE}"
fi

"${SCRIPT_DIR}/s3-upload.sh" "${UPLOAD_FILE}" "${S3_BUCKET}" "${S3_KEY}" || { echo "ERROR: S3 upload failed" >&2; exit 3; }

rm -f /tmp/backup.json.gz /tmp/backup.json.gz.enc
echo "CouchDB backup completed successfully"
