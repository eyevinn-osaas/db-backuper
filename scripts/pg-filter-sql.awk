# Splits the SQL that pg_dumpall / pg_restore print into statements and prints only the ones a
# restore may run. Used by restore-postgres.sh for bundle backups.
#
#   awk -v mode=roles   -v existing=<file> -v created=<file> -f pg-filter-sql.awk roles.sql
#   awk -v mode=dbprops                    -v created=<file> -f pg-filter-sql.awk props.sql
#
# roles:   a role that is in <existing> (one name per line) is never created, altered or given a
#          membership. The connecting user always exists, so its password is never replayed.
#          Roles that this run creates are written to <created>.
# dbprops: database settings and grants. Per-database role settings only for roles in <created>.
#
# An unrecognized statement exits 3: a restore must not silently drop part of a backup. Nothing
# from the input is printed to stderr, because it can hold password hashes.

BEGIN {
  if (mode == "roles") {
    while ((r = (getline line < existing)) > 0) exists[line] = 1
    if (r < 0) die("cannot read the list of existing roles")
    close(existing)
    printf "" > created
  } else {
    while ((getline line < created) > 0) isnew[line] = 1
    close(created)
  }
}

{ sql = sql $0 "\n" }

function die(msg) {
  print "ERROR: could not read the backup's SQL: " msg > "/dev/stderr"
  failed = 1
  exit 3
}

# Token i as an upper-case keyword; "" for quoted identifiers and strings.
function kw(i) { return (i <= n && type[i] == "w") ? toupper(tok[i]) : "" }

# Token i as a role or database name.
function name(i) {
  if (i > n || (type[i] != "w" && type[i] != "q")) die("expected a name")
  return tok[i]
}

function emit(s) { print s }

function handle(stmt, last,   a, b, i, r, s) {
  a = kw(1); b = kw(2)
  if (a == "SET" && b == "SESSION" && kw(3) == "AUTHORIZATION") return
  if (a == "RESET") return
  if (a == "SET") { emit(stmt); return }

  if (mode == "roles") {
    if (a == "CREATE" && b == "ROLE") {
      r = name(3)
      if (!(r in exists)) { isnew[r] = 1; print r > created; emit(stmt) }
      return
    }
    if (a == "ALTER" && b == "ROLE") { if (name(3) in isnew) emit(stmt); return }
    if (a == "COMMENT" && b == "ON" && kw(3) == "ROLE") { if (name(4) in isnew) emit(stmt); return }
    if (a == "SECURITY" && b == "LABEL") {
      for (i = 3; i < n; i++)
        if (kw(i) == "ON" && kw(i + 1) == "ROLE") { if (name(i + 2) in isnew) emit(stmt); return }
      die("unexpected SECURITY LABEL statement")
    }
    if (a == "GRANT") {
      # The member is the name after TO. GRANTED BY is dropped: the grantor of the source
      # instance may not be allowed to grant in the target.
      for (i = 3; i < n; i++) if (kw(i) == "TO") break
      if (i >= n) die("unexpected GRANT statement")
      if (!(name(i + 1) in isnew)) return
      for (s = i + 2; s < n; s++)
        if (kw(s) == "GRANTED" && kw(s + 1) == "BY") {
          stmt = substr(stmt, 1, at[s] - 1)
          sub(/[ \t\r\n]+$/, "", stmt)
          emit(stmt ";")
          return
        }
      emit(stmt)
      return
    }
    die("unexpected statement in the roles file")
  }

  if (a == "SELECT") { if (index(stmt, "pg_catalog.set_config(")) { emit(stmt); return } }
  if (a == "CREATE" && b == "DATABASE") return
  if (a == "ALTER" && b == "DATABASE") {
    if (!(kw(4) == "OWNER" && kw(5) == "TO")) emit(stmt)
    return
  }
  if (a == "ALTER" && b == "ROLE" && kw(4) == "IN" && kw(5) == "DATABASE") {
    if (name(3) in isnew) emit(stmt)
    return
  }
  if (a == "GRANT" || a == "REVOKE") {
    for (i = 2; i < n; i++) if (kw(i) == "ON" && kw(i + 1) == "DATABASE") { emit(stmt); return }
  }
  die("unexpected statement in the database properties")
}

# Lexer: comments, psql meta lines, quoted identifiers, plain and E'' strings, words.
END {
  if (failed) exit 3
  len = length(sql)
  i = 1
  n = 0
  start = 0
  while (i <= len) {
    c = substr(sql, i, 1)
    if (c == " " || c == "\n" || c == "\t" || c == "\r") { i++; continue }
    if (substr(sql, i, 2) == "--") {
      while (i <= len && substr(sql, i, 1) != "\n") i++
      continue
    }
    if (c == "\\") {
      if (n > 0) die("backslash outside a string")
      j = i
      while (j <= len && substr(sql, j, 1) != "\n") j++
      if (substr(sql, i, j - i) !~ /^\\(restrict|unrestrict|connect)([ \t]|$)/) die("unexpected psql command")
      i = j
      continue
    }
    if (n == 0) start = i
    if (c == ";") {
      if (n > 0) handle(substr(sql, start, i - start + 1), i)
      n = 0
      i++
      continue
    }
    if (c == "$" || substr(sql, i, 2) == "/*") die("unsupported SQL syntax")
    n++
    at[n] = i - start + 1
    if (c == "\"" || c == "'" || ((c == "E" || c == "e") && substr(sql, i + 1, 1) == "'")) {
      escapes = (c == "E" || c == "e")
      if (escapes) i++
      quote = substr(sql, i, 1)
      value = ""
      i++
      for (;;) {
        if (i > len) die("unterminated quote")
        c = substr(sql, i, 1)
        if (escapes && c == "\\") { value = value substr(sql, i, 2); i += 2; continue }
        if (c == quote) {
          if (substr(sql, i + 1, 1) == quote) { value = value quote; i += 2; continue }
          i++
          break
        }
        value = value c
        i++
      }
      type[n] = (quote == "\"") ? "q" : "s"
      tok[n] = value
      if (quote == "\"" && index(value, "\n")) die("a name with a line break is not supported")
      continue
    }
    if (c ~ /[A-Za-z0-9_]/) {
      j = i
      while (j <= len && substr(sql, j, 1) ~ /[A-Za-z0-9_]/) j++
      type[n] = "w"
      tok[n] = substr(sql, i, j - i)
      i = j
      continue
    }
    type[n] = "p"
    tok[n] = c
    i++
  }
  if (n > 0) die("unterminated statement")
}
