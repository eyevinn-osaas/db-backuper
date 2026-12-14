#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
DUMP_FILE="/tmp/backup.json.gz"

AUTH=""
if [ -n "${DB_USER:-}" ] && [ -n "${DB_PASSWORD:-}" ]; then
  AUTH="${DB_USER}:${DB_PASSWORD}@"
fi
BASE_URL="http://${AUTH}${DB_HOST}:${DB_PORT}"

# attachments=true inlines each attachment's bytes (base64) in its document, so the dump holds no
# attachment stub. A stub dump cannot be restored into an empty database (412 missing_stub).
ALL_DOCS_QUERY="include_docs=true&attachments=true"

echo "Starting CouchDB backup: ${DB_HOST}:${DB_PORT}/${DB_NAME:-<all>}"

if [ -n "${DB_NAME:-}" ]; then
  # Single database backup
  curl -sf "${BASE_URL}/${DB_NAME}/_all_docs?${ALL_DOCS_QUERY}" \
    | gzip > "${DUMP_FILE}" || { echo "ERROR: CouchDB dump failed" >&2; exit 2; }
else
  # All databases backup
  DBS=$(curl -sf "${BASE_URL}/_all_dbs" | jq -r '.[] | select(startswith("_") | not)') || { echo "ERROR: Failed to list databases" >&2; exit 2; }
  # Document data never goes through argv: one argument is capped at 128 KiB (MAX_ARG_STRLEN).
  TMP=$(mktemp -d)
  trap 'rm -rf "$TMP"' EXIT
  PARTS=()
  i=0
  for DB in ${DBS}; do
    echo "Backing up database: ${DB}"
    i=$((i + 1))
    curl -sf "${BASE_URL}/${DB}/_all_docs?${ALL_DOCS_QUERY}" -o "${TMP}/raw.json" || { echo "ERROR: Failed to dump ${DB}" >&2; exit 2; }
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
