#!/bin/bash
# Writes a "bundle" PostgreSQL backup: roles plus every database, in one tar file (see README.md).
# Any error ends the job before the upload, so a partial backup is never stored.
#
# roles.sql holds password hashes. It is only ever written to files in WORK, never to the log.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
WORK="$(mktemp -d /tmp/pg_backup.XXXXXX)"
trap 'rm -rf "${WORK}"' EXIT
BUNDLE="${WORK}/backup.dump"

echo "Starting PostgreSQL backup: ${DB_HOST}:${DB_PORT}/${DB_NAME:-<all>}"

export PGPASSWORD="${DB_PASSWORD}"

fail() {
  echo "ERROR: $1" >&2
  exit "${2:-2}"
}

# A libpq connection string, so a database name is never read as options or a URL.
# An empty name means the default database of the user.
conninfo() {
  local v="${1//\\/\\\\}"
  printf "dbname='%s'" "${v//\'/\\\'}"
}

# A query on the database of this job, one NUL-terminated row per result.
query() {
  psql -X -q -At -0 -h "${DB_HOST}" -p "${DB_PORT}" -U "${DB_USER}" \
    -d "$(conninfo "${DB_NAME:-}")" -v ON_ERROR_STOP=1 -c "$1"
}

query 'SELECT current_database()' >"${WORK}/main-db" || fail "could not connect to the database"
query 'SELECT session_user' >"${WORK}/user" || fail "could not read the connecting user"
IFS= read -r -d '' MAIN_DB <"${WORK}/main-db" || fail "could not read the database name"
IFS= read -r -d '' CONNECTING_USER <"${WORK}/user" || fail "could not read the connecting user"

# Every database that is not a template. datconnlimit -2 marks a database left over from an
# interrupted DROP DATABASE, which cannot be connected to by anyone.
query "SELECT datname FROM pg_database WHERE (NOT datistemplate AND datconnlimit <> -2) OR datname = current_database() ORDER BY datname" \
  >"${WORK}/databases" || fail "could not list the databases"
mapfile -d '' -t DATABASES <"${WORK}/databases"
[ "${#DATABASES[@]}" -gt 0 ] || fail "could not list the databases"

# Roles, without the connecting user: every instance has its own, with its own password. The
# filter is the one the restore runs, so a statement the restore would refuse fails here.
pg_dumpall -h "${DB_HOST}" -p "${DB_PORT}" -U "${DB_USER}" -l "${MAIN_DB}" \
  --roles-only -f "${WORK}/roles.all.sql" || fail "pg_dumpall of roles failed"
printf '%s\n' "${CONNECTING_USER}" >"${WORK}/connecting-user"
awk -v mode=roles -v existing="${WORK}/connecting-user" -v created="${WORK}/role-names" \
  -f "${SCRIPT_DIR}/pg-filter-sql.awk" "${WORK}/roles.all.sql" >"${WORK}/roles.sql" \
  || fail "could not prepare the roles for the backup"
rm -f "${WORK}/roles.all.sql"

mkdir "${WORK}/db"
: >"${WORK}/entries"
for i in "${!DATABASES[@]}"; do
  name="${DATABASES[$i]}"
  case "${name}" in
    *$'\n'* | *$'\r'*) fail "a database name with a line break is not supported" ;;
  esac
  echo "Dumping database ${name}"
  pg_dump \
    -h "${DB_HOST}" \
    -p "${DB_PORT}" \
    -U "${DB_USER}" \
    -d "$(conninfo "${name}")" \
    -Fc \
    -f "${WORK}/db/${i}.dump" || fail "pg_dump of database ${name} failed"
  jq -nc --arg name "${name}" --arg file "db/${i}.dump" '{name: $name, file: $file}' >>"${WORK}/entries" \
    || fail "could not write the backup manifest"
done

jq -n --arg main "${MAIN_DB}" --slurpfile databases "${WORK}/entries" \
  '{format: "db-backuper-postgres", version: 1, mainDatabase: $main, databases: $databases}' \
  >"${WORK}/db-backuper-manifest.json" || fail "could not write the backup manifest"

# --remove-files keeps the disk use close to the size of the dumps.
tar -C "${WORK}" --remove-files -cf "${BUNDLE}" db-backuper-manifest.json roles.sql db \
  || fail "could not write the backup file"

DUMP_SIZE=$(stat -c%s "${BUNDLE}" 2>/dev/null || stat -f%z "${BUNDLE}")
echo "Backed up roles and ${#DATABASES[@]} database(s)"
echo "Dump completed: ${DUMP_SIZE} bytes"

UPLOAD_FILE="${BUNDLE}"
if [ -n "${ENCRYPTION_KEY:-}" ]; then
  UPLOAD_FILE="${BUNDLE}.enc"
  "${SCRIPT_DIR}/encrypt.sh" "${BUNDLE}" "${UPLOAD_FILE}" || fail "Encryption failed" 4
  rm -f "${BUNDLE}"
fi

"${SCRIPT_DIR}/s3-upload.sh" "${UPLOAD_FILE}" "${S3_BUCKET}" "${S3_KEY}" || fail "S3 upload failed" 3

echo "PostgreSQL backup completed successfully"
