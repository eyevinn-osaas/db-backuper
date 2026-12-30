#!/bin/bash
# Restores a "bundle" PostgreSQL backup: roles plus every database, in one tar file.
# Called by restore-postgres.sh with the path of the (decrypted) bundle. Format: see README.md.
#
# Any error fails the job. A missing role is not tolerated here, because the backup carries the
# roles. Output of the roles step is never printed as it is: it can hold password hashes.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=error-trap.sh
. "${SCRIPT_DIR}/error-trap.sh"
RESTORE_STEP="restore"

BUNDLE="${1:?Usage: restore-postgres-bundle.sh <bundle>}"
export PGPASSWORD="${DB_PASSWORD}"

WORK="$(mktemp -d /tmp/pg_bundle.XXXXXX)"
trap 'rm -rf "${WORK}"' EXIT
MANIFEST="${WORK}/db-backuper-manifest.json"

refuse() {
  echo "ERROR: $1" >&2
  exit 5
}

extract() {
  tar -xf "${BUNDLE}" -C "${WORK}" -- "$1" 2>/dev/null || refuse "the backup is incomplete: $1 is missing"
  [ -f "${WORK}/$1" ] && [ ! -L "${WORK}/$1" ] || refuse "the backup is not valid: $1 is not a file"
}

# A libpq connection string, so a database name is never read as options or a URL.
conninfo() {
  local v="${1//\\/\\\\}"
  printf "dbname='%s'" "${v//\'/\\\'}"
}

# psql on one database, with the SQL on stdin.
run_psql() {
  local db="$1"
  shift
  psql -X -q -At -h "${DB_HOST}" -p "${DB_PORT}" -U "${DB_USER}" -d "$(conninfo "${db}")" \
    -v ON_ERROR_STOP=1 -v VERBOSITY=terse "$@"
}

# Applies a SQL file in one transaction. Only the ERROR lines are shown, with string literals
# and password hashes masked.
apply_sql() {
  local db="$1" file="$2" what="$3"
  {
    # Keep the statements, which can hold password hashes, out of the server log.
    echo "SET log_statement = 'none';"
    echo "SET log_min_duration_statement = -1;"
    echo "SET log_min_error_statement = 'panic';"
    cat "${file}"
  } >"${WORK}/apply.sql"
  if ! run_psql "${db}" -1 -f "${WORK}/apply.sql" >/dev/null 2>"${WORK}/apply.err"; then
    grep -E 'ERROR:|FATAL:' "${WORK}/apply.err" \
      | sed -E -e "s/'.*'/'[REDACTED]'/g" -e 's/(SCRAM-SHA-256|md5[0-9a-f]{32})[^ "]*/[REDACTED]/g' \
      | sed 's/^/psql: /' >&2 || true
    refuse "restore of ${what} failed"
  fi
}

# Check the whole bundle before the target is changed.
extract db-backuper-manifest.json
jq -e '.format == "db-backuper-postgres" and .version == 1' "${MANIFEST}" >/dev/null 2>&1 \
  || refuse "unsupported backup format or version"
jq -e '(.mainDatabase | type == "string" and length > 0)
  and (.databases | type == "array" and length > 0)
  and all(.databases[];
    (.name | type == "string" and length > 0 and (test("[\n\r\u0000]") | not))
    and (.file | type == "string" and test("^db/[0-9]+\\.dump$")))
  and ([.databases[].name] | length == (unique | length))
  and ([.databases[].name] | index([$m]) != null)' \
  --arg m "$(jq -r '.mainDatabase' "${MANIFEST}")" "${MANIFEST}" >/dev/null 2>&1 \
  || refuse "the backup is not valid: bad manifest"

MAIN_DB="$(jq -r '.mainDatabase' "${MANIFEST}")"
TARGET_MAIN="${DB_NAME:-${MAIN_DB}}"
# The main database is restored into the database of this job, whatever it was called.
if [ "${TARGET_MAIN}" != "${MAIN_DB}" ] \
  && jq -e --arg t "${TARGET_MAIN}" 'any(.databases[]; .name == $t)' "${MANIFEST}" >/dev/null; then
  refuse "the backup already has another database called ${TARGET_MAIN}"
fi

extract roles.sql
DB_COUNT="$(jq '.databases | length' "${MANIFEST}")"
for ((i = 0; i < DB_COUNT; i++)); do
  file="$(jq -r ".databases[$i].file" "${MANIFEST}")"
  extract "${file}"
  pg_restore -l "${WORK}/${file}" >/dev/null 2>&1 || refuse "the backup is not valid: ${file} cannot be read"
done
rm -f "${BUNDLE}"

echo "Bundle backup: roles and ${DB_COUNT} database(s)"

# Roles first: policies, owners and grants in the databases refer to them.
run_psql "${TARGET_MAIN}" -c 'SELECT rolname FROM pg_roles' >"${WORK}/existing-roles" \
  || refuse "could not list the roles of the target"
awk -v mode=roles -v existing="${WORK}/existing-roles" -v created="${WORK}/new-roles" \
  -f "${SCRIPT_DIR}/pg-filter-sql.awk" "${WORK}/roles.sql" >"${WORK}/roles.filtered.sql" \
  || refuse "restore of roles failed"
apply_sql "${TARGET_MAIN}" "${WORK}/roles.filtered.sql" "roles"
echo "Roles restored: $(wc -l <"${WORK}/new-roles" | tr -d ' ') created, existing roles left unchanged"

for ((i = 0; i < DB_COUNT; i++)); do
  name="$(jq -r ".databases[$i].name" "${MANIFEST}")"
  file="${WORK}/$(jq -r ".databases[$i].file" "${MANIFEST}")"
  target="${name}"
  if [ "${name}" = "${MAIN_DB}" ]; then target="${TARGET_MAIN}"; fi

  found="$(echo "SELECT 1 FROM pg_database WHERE datname = :'n'" | run_psql "${TARGET_MAIN}" -v n="${target}")" \
    || refuse "could not list the databases of the target"

  if [ -z "${found}" ]; then
    if [ "${target}" != "${name}" ]; then
      refuse "the database ${target} does not exist in the target"
    fi
    echo "Restoring database ${target} (new)"
    # --create also restores the owner, settings and grants of the database itself.
    pg_restore -h "${DB_HOST}" -p "${DB_PORT}" -U "${DB_USER}" -d "$(conninfo "${TARGET_MAIN}")" \
      --create "${file}" || refuse "pg_restore of database ${target} failed"
    continue
  fi

  echo "Restoring database ${target} (existing)"
  pg_restore -h "${DB_HOST}" -p "${DB_PORT}" -U "${DB_USER}" -d "$(conninfo "${target}")" \
    --clean --if-exists "${file}" || refuse "pg_restore of database ${target} failed"

  if [ "${target}" != "${name}" ]; then
    echo "WARNING: settings and grants of the database ${name} itself were not applied, because it was restored as ${target}" >&2
    continue
  fi
  # pg_restore leaves out the settings and grants of a database that already exists.
  pg_restore --create -l "${file}" >"${WORK}/toc"
  grep -E '^[0-9]+; [0-9]+ [0-9]+ (DATABASE PROPERTIES|ACL) - ' "${WORK}/toc" \
    | grep -E ' (DATABASE PROPERTIES - |ACL - DATABASE )' >"${WORK}/props.list" || continue
  pg_restore --create -L "${WORK}/props.list" -f "${WORK}/props.sql" "${file}" \
    || refuse "could not read the settings of database ${target}"
  awk -v mode=dbprops -v created="${WORK}/new-roles" \
    -f "${SCRIPT_DIR}/pg-filter-sql.awk" "${WORK}/props.sql" >"${WORK}/props.filtered.sql" \
    || refuse "restore of the settings of database ${target} failed"
  apply_sql "${target}" "${WORK}/props.filtered.sql" "the settings of database ${target}"
done
