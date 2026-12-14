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
  # Document data never goes through argv: one argument is capped at 128 KiB (MAX_ARG_STRLEN).
  PARTS=()
  i=0
  for DB in ${DBS}; do
    echo "Backing up database: ${DB}"
    i=$((i + 1))
    curl -sf "${BASE_URL}/${DB}/_all_docs?${ALL_DOCS_QUERY}" -o "${TMP}/raw.json" ${COUCH_CURL_OPTS[@]+"${COUCH_CURL_OPTS[@]}"} || { echo "ERROR: Failed to dump ${DB}" >&2; exit 2; }
    # One part per database: `"<db>":<_all_docs body>`. The parts are concatenated into one object
    # below, so peak memory is one database (attachments make a database large), not all of them.
    { jq -cn --arg db "$DB" '$db' | tr -d '\n'; printf ':'; jq -c . "${TMP}/raw.json"; } > "${TMP}/${i}.part" || { echo "ERROR: Failed to dump ${DB}" >&2; exit 2; }
    rm -f "${TMP}/raw.json"
    PARTS+=("${TMP}/${i}.part")
  done
  {
    printf '{'
    sep=""
    for part in ${PARTS[@]+"${PARTS[@]}"}; do
      printf '%s' "$sep"
      cat "$part"
      sep=","
    done
    printf '}'
  } | gzip > "${DUMP_FILE}"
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
