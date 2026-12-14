#!/bin/bash
# Sourced by entrypoint.sh, backup-couchdb.sh and restore-couchdb.sh. Not a job script: its name
# does not match {operation}-{type}.sh, so the entrypoint never dispatches to it.
#
# Checks the CouchDB target (host, port, database name) and the S3 endpoint before any request is
# made, and keeps credentials out of URLs. Every failing check prints one `ERROR:` line that names
# the variable (never its value, a URL carries the password) and returns 1.

# Characters CouchDB accepts in a database name. `..` is refused on top of that.
VT_DB_NAME_RE='^[A-Za-z0-9_$()+/-]+$'

# vt_valid_db_name <name>: 0 when the name is a plain CouchDB database name.
vt_valid_db_name() {
  [[ "$1" =~ $VT_DB_NAME_RE ]] && [[ "$1" != *..* ]]
}

# vt_valid_port <port>: digits only, 1-65535.
vt_valid_port() {
  [[ "$1" =~ ^[0-9]{1,5}$ ]] && [ "$((10#$1))" -ge 1 ] && [ "$((10#$1))" -le 65535 ]
}

# vt_canonical_ipv4 <s>: a dotted quad without leading zeros, each part 0-255.
vt_canonical_ipv4() {
  local p
  [[ "$1" =~ ^(0|[1-9][0-9]{0,2})(\.(0|[1-9][0-9]{0,2})){3}$ ]] || return 1
  local IFS=.
  for p in $1; do
    [ "$p" -le 255 ] || return 1
  done
  return 0
}

# vt_classify <address>: prints hard (loopback, link-local, unspecified, multicast/reserved),
# private (private, CGNAT, benchmark, unique-local) or ok.
vt_classify() {
  local a="${1,,}" o1 o2 o3 o4
  if [[ "$a" == *:* ]]; then
    if [[ "$a" =~ ^(::ffff:|0:0:0:0:0:ffff:)([0-9.]+)$ ]]; then
      a="${BASH_REMATCH[2]}"
    else
      case "$a" in
        ::|::1|0:0:0:0:0:0:0:0|0:0:0:0:0:0:0:1) echo hard ;;
        ::ffff:*|0:0:0:0:0:ffff:*) echo hard ;;
        fe[89ab]*) echo hard ;;
        ff*) echo hard ;;
        fe[c-f]*|fc*|fd*) echo private ;;
        *) echo ok ;;
      esac
      return 0
    fi
  fi
  IFS=. read -r o1 o2 o3 o4 <<<"$a"
  o1=$((10#${o1:-0})) o2=$((10#${o2:-0}))
  if [ "$o1" -eq 0 ] || [ "$o1" -eq 127 ] || [ "$o1" -ge 224 ] || { [ "$o1" -eq 169 ] && [ "$o2" -eq 254 ]; }; then
    echo hard
  elif [ "$o1" -eq 10 ] || { [ "$o1" -eq 172 ] && [ "$o2" -ge 16 ] && [ "$o2" -le 31 ]; } \
    || { [ "$o1" -eq 192 ] && [ "$o2" -eq 168 ]; } \
    || { [ "$o1" -eq 100 ] && [ "$o2" -ge 64 ] && [ "$o2" -le 127 ]; } \
    || { [ "$o1" -eq 198 ] && { [ "$o2" -eq 18 ] || [ "$o2" -eq 19 ]; }; }; then
    echo private
  else
    echo ok
  fi
}

# vt_resolve <host>: prints the distinct addresses of both families, one per line.
vt_resolve() {
  { getent ahosts "$1" 2>/dev/null || true; } | awk '{ print $1 }' | sort -u
}

# vt_check_host <variable name> <host> <block private: true|false> <allow in-cluster CouchDB name: true|false>
# Sets VT_ADDR to the checked address to connect to (empty for a literal IP address or an
# unresolved name that is accepted). Returns 1 after printing an ERROR line.
vt_check_host() {
  local var="$1" host="$2" private="$3" cluster="$4" last addrs a cls allow_private=false
  VT_ADDR=""
  if [ -z "$host" ] || ! [[ "$host" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]]; then
    echo "ERROR: ${var} host is not a plain hostname or IPv4 address" >&2
    return 1
  fi
  last="${host##*.}"
  if [[ "$last" =~ ^[0-9]+$ ]] || [[ "$last" == 0[xX]* ]] || [[ "$host" == 0[xX]* ]]; then
    # A numeric host must be a canonical dotted quad: integer, hex and octal spellings are refused.
    if ! vt_canonical_ipv4 "$host"; then
      echo "ERROR: ${var} host is a numeric address in a non-canonical spelling" >&2
      return 1
    fi
    cls=$(vt_classify "$host")
    if [ "$cls" = "hard" ] || { [ "$private" = "true" ] && [ "$cls" = "private" ]; }; then
      echo "ERROR: ${var} host is a loopback, link-local, private or reserved address" >&2
      return 1
    fi
    return 0
  fi
  if [ "$cluster" = "true" ] && [[ "$host" =~ ^[A-Za-z0-9-]+\.apache-couchdb\.svc\.cluster\.local$ ]]; then
    allow_private=true
  fi
  addrs=$(vt_resolve "$host")
  if [ -z "$addrs" ]; then
    if [ "$private" = "true" ]; then
      echo "ERROR: ${var} host does not resolve" >&2
      return 1
    fi
    return 0
  fi
  while IFS= read -r a; do
    cls=$(vt_classify "$a")
    if [ "$cls" = "hard" ] || { [ "$cls" = "private" ] && [ "$private" = "true" ] && [ "$allow_private" != "true" ]; }; then
      echo "ERROR: ${var} host resolves to a loopback, link-local, private or reserved address" >&2
      return 1
    fi
  done <<<"$addrs"
  VT_ADDR=$(printf '%s\n' "$addrs" | head -n 1)
  return 0
}

# vt_validate_couchdb: checks DB_HOST, DB_PORT and DB_NAME (set by entrypoint.sh) for a CouchDB
# job and exports DB_RESOLVE (host:port:address for curl --resolve) when the host is a name.
vt_validate_couchdb() {
  DB_RESOLVE=""
  if ! vt_valid_port "${DB_PORT:-}"; then
    echo "ERROR: DATABASE_URL port is not a number between 1 and 65535" >&2
    return 1
  fi
  if [ -n "${DB_NAME:-}" ] && ! vt_valid_db_name "$DB_NAME"; then
    echo "ERROR: DATABASE_URL database name has characters CouchDB does not accept" >&2
    return 1
  fi
  vt_check_host DATABASE_URL "${DB_HOST:-}" true true || return 1
  if [ -n "$VT_ADDR" ]; then
    if [[ "$VT_ADDR" == *:* ]]; then
      DB_RESOLVE="${DB_HOST}:${DB_PORT}:[${VT_ADDR}]"
    else
      DB_RESOLVE="${DB_HOST}:${DB_PORT}:${VT_ADDR}"
    fi
  fi
  export DB_RESOLVE
  return 0
}

# vt_validate_s3 <endpoint>: refuses a loopback or link-local S3 endpoint. Private and in-cluster
# endpoints stay accepted (the Silo and MinIO backup stores run in the cluster).
vt_validate_s3() {
  local rest host
  rest="${1#*://}"
  rest="${rest%%/*}"
  rest="${rest##*@}"
  if [[ "$rest" == \[* ]]; then
    host="${rest#\[}"
    host="${host%%\]*}"
    if [ "$(vt_classify "$host")" = "hard" ]; then
      echo "ERROR: S3_ENDPOINT is a loopback or link-local address" >&2
      return 1
    fi
    return 0
  fi
  host="${rest%%:*}"
  vt_check_host S3_ENDPOINT "$host" false false
}

# vt_couch_curl_init: writes the credentials to a private curl config file and sets COUCH_CURL_OPTS
# (the array to append to every curl call). Credentials never enter the URL or the command line.
# Cleans up through vt_couch_curl_cleanup, which the caller runs from its EXIT trap.
vt_couch_curl_init() {
  local u p
  COUCH_CURL_OPTS=()
  COUCH_CURL_DIR=$(mktemp -d)
  chmod 700 "$COUCH_CURL_DIR"
  if [ -n "${DB_USER:-}" ] && [ -n "${DB_PASSWORD:-}" ]; then
    u="${DB_USER}:${DB_PASSWORD}"
    u="${u//\\/\\\\}"
    u="${u//\"/\\\"}"
    u="${u//$'\n'/\\n}"
    u="${u//$'\r'/\\r}"
    u="${u//$'\t'/\\t}"
    p="${COUCH_CURL_DIR}/curl.conf"
    (umask 077 && printf 'user = "%s"\n' "$u" >"$p")
    COUCH_CURL_OPTS+=(--config "$p")
  fi
  if [ -n "${DB_RESOLVE:-}" ]; then
    COUCH_CURL_OPTS+=(--resolve "${DB_RESOLVE}")
  fi
}

vt_couch_curl_cleanup() {
  [ -n "${COUCH_CURL_DIR:-}" ] && rm -rf "$COUCH_CURL_DIR"
  return 0
}
