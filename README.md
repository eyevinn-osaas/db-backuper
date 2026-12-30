# db-backuper

Database backup and restore tool supporting PostgreSQL, MariaDB, Valkey/Redis, ClickHouse, and CouchDB with S3-compatible storage and optional AES-256 encryption.

Designed to run as a container job — reads configuration from environment variables, performs one backup or restore operation, then exits.

## Usage

```bash
docker run --rm \
  -e OPERATION=backup \
  -e DATABASE_URL=postgres://user:password@host:5432/mydb \
  -e S3_ENDPOINT=https://minio.example.com \
  -e S3_BUCKET=backups \
  -e S3_KEY=mydb/2026-03-12.dump \
  -e S3_ACCESS_KEY=minioadmin \
  -e S3_SECRET_KEY=minioadmin \
  ghcr.io/eyevinn/db-backuper:latest
```

## Environment Variables

| Variable | Required | Description |
|----------|----------|-------------|
| `OPERATION` | Yes | `backup` or `restore` |
| `DATABASE_URL` | Yes | Connection URL (see supported schemes below) |
| `S3_ENDPOINT` | Yes | S3-compatible storage endpoint |
| `S3_BUCKET` | Yes | S3 bucket name |
| `S3_KEY` | Yes | S3 object key (path within bucket) |
| `S3_ACCESS_KEY` | Yes | S3 access key |
| `S3_SECRET_KEY` | Yes | S3 secret key |
| `ENCRYPTION_KEY` | No | AES-256-CBC encryption key |
| `S3_READY_TIMEOUT_SECONDS` | No | Max seconds to wait for the S3 endpoint to answer before the transfer (default `300`). Skipped for `amazonaws.com` endpoints. On timeout the job proceeds and the transfer decides the outcome |
| `S3_READY_INTERVAL_SECONDS` | No | Seconds between readiness probes (default `5`) |

Before every backup/restore the job waits for the S3 endpoint, `mc cp` is retried up to 3 times (5 s, then 15 s back-off; credential errors and missing objects are not retried), and backups ensure the bucket exists.

## Running the tests

```bash
bash tests/run.sh
```

Requires bash, coreutils and gzip. Tools such as `mc`, `pg_dump` and `sleep` are stubbed.

`tests/restore-valkey.integration.sh` uses real servers and is skipped unless `VALKEY_BIN_DIR` points at a directory with `valkey-server` and `valkey-cli` (or they are on `PATH`). Build the pinned fork commit and run it with `VALKEY_BIN_DIR=/tmp/valkey-src/src bash tests/restore-valkey.integration.sh`, or run it inside the built image.

## Supported Database URL Schemes

The `DATABASE_URL` scheme determines which database client tool to use:

| Scheme | Database | Backup Tool | Default Port |
|--------|----------|-------------|-------------|
| `postgres://` or `postgresql://` | PostgreSQL | pg_dump, pg_dumpall / pg_restore, psql | 5432 |
| `mariadb://` or `mysql://` | MariaDB/MySQL | mysqldump / mysql | 3306 |
| `valkey://` or `redis://` | Valkey/Redis | redis-cli (backup), valkey-server + valkey-cli (restore) | 6379 |
| `clickhouse://` | ClickHouse | clickhouse-client | 9000 |
| `couchdb://` | CouchDB | HTTP API (curl) | 5984 |

### URL Format

```
scheme://[user:password@]host[:port][/database]
```

Examples:
- `postgres://admin:secret@db.example.com:5432/myapp`
- `mariadb://root:pass@10.0.0.5/orders`
- `valkey://redis.local:6379`
- `clickhouse://default:pass@ch.local:9000/analytics`
- `couchdb://admin:admin@couch.local:5984/documents`

## PostgreSQL restore and missing roles

This applies to single-database backups. A dump records which role owns each object. When the target does not have those roles (a new instance, or the temporary instance a backup verification restores into), `pg_restore` rejects the `OWNER TO`, `GRANT`, `REVOKE` and `ALTER DEFAULT PRIVILEGES` statements and exits non-zero after loading the data. The job treats that run as restored and prints a `WARNING:` line with the number of skipped statements and the missing role names. It does so only when every error is `role "..." does not exist` on one of those statements; any other error still ends the job with `ERROR: pg_restore failed`. Owners and grants for the missing roles are not applied, so create the roles first if you need them.

## CouchDB attachments

CouchDB backups include the bytes of each document's attachments (inline, base64), so a dump grows by about 4/3 of the attachment size. A backup taken before that change holds attachment stubs without their data. Restoring such a backup into a database that is missing or empty is refused before anything is written (exit 5, `ERROR: backup of database <db> holds attachment stubs without their data ...`), because CouchDB would answer 412 `missing_stub` after writing part of the documents. Over a populated database it runs as before; if CouchDB answers 412 `missing_stub`, the `ERROR:` line says the backup holds stubs. The attachments of such a backup cannot be recovered.

A failed `_bulk_docs` ends with exit 5 and one line `ERROR: _bulk_docs failed for <db>: HTTP <status> error=<error> reason=<reason>` (a transport failure says there was no HTTP status).

## PostgreSQL bundle backups (roles and all databases)

A PostgreSQL backup is a bundle: one tar file at `S3_KEY` (encrypted as a whole when `ENCRYPTION_KEY` is set). It is not a `pg_dump` file, whatever the object is called: to use it without this image, unpack it with `tar` and restore `roles.sql` and each file in `db/`. The restore job also reads the single `pg_dump -Fc` files that earlier backups wrote.

The bundle holds the password hashes of the roles. Without `ENCRYPTION_KEY` they are stored unencrypted, like the data.

- The connecting user must be able to read `pg_authid` (a superuser) and connect to every database. Otherwise the backup fails.
- Every database that is not a template is included. A database with `ALLOW_CONNECTIONS false` fails the backup. A database left over from an interrupted `DROP DATABASE` is skipped.
- Any error fails the job before the upload.
- Each database is dumped on its own, so the bundle is not one snapshot across databases.
- The job needs free disk of about twice the size of the dumps when `ENCRYPTION_KEY` is set.

| Member | Content |
|--------|---------|
| `db-backuper-manifest.json` | `{"format":"db-backuper-postgres","version":1,"mainDatabase":"app","databases":[{"name":"app","file":"db/0.dump"}]}` |
| `roles.sql` | Output of `pg_dumpall --roles-only`, with password hashes, without the connecting user |
| `db/<number>.dump` | One `pg_dump -Fc` file per database |

- Roles are created first, in one transaction. A role that already exists in the target is not altered and gets no new memberships, so the connecting user keeps its password. The connecting user of the backup is not in the bundle: a target must already have a role of that name if it owns objects or is named in grants or policies.
- The main database is restored into the database of the job. Other databases keep their names and are created when missing.
- Database settings and grants are restored too. They are skipped, with a `WARNING:` line, when the main database is restored under another name.
- Any error fails the job, a missing role included. The handling of missing roles described above applies to single-database backups only.
- Role errors are logged with string values masked.

## Valkey/Redis restore

Valkey/Redis restore loads the backup into a throwaway `valkey-server` inside the job pod and copies the keys to the target with `MIGRATE`. The loader is built from the fork commit pinned in the Dockerfile (`VALKEY_COMMIT`, `eyevinn-osaas/valkey`), because official images cannot read these backups. Every job prints `db-backuper: valkey loader <commit>` as its first line.

- **Supported backups**: files whose magic is `REDIS` with RDB version 1-12. That covers the OSC catalog `valkey-io-valkey` build (fork `unstable`, version 255.255.255, RDB 12) and Redis OSS up to 7.2 and Valkey 7.2-8.1 (RDB 11 or lower).
- **Supported targets**: servers that accept RDB-12 `DUMP` payloads, i.e. the OSC catalog fork build.
- **Refused, all with exit code 5 and the target untouched**: a `VALKEY` magic (Valkey 9 or later), RDB above 12, module types, an empty backup, a backup the loader cannot load, and a target that rejects the probe key (an official Valkey 7.2-8.1 or 9.x target, wrong credentials, a timeout).
- **In-place restore**: the target is flushed (`FLUSHALL SYNC`) and then filled from the backup. The flush happens only after the backup has been loaded, is non-empty and the target has accepted one probe key of every type in it.
- **Exit code 5 after the flush**: a partial transfer, a verification shortfall (the target holds fewer keys than the backup in some database) or a `MIGRATE` timeout. After a timeout it is unknown whether the batch arrived, so success is never reported.
- **Tunables**: `VALKEY_MIGRATE_TIMEOUT_MS` (I/O inactivity timeout per `MIGRATE` batch of 500 keys, default `60000`), `VALKEY_LOADER_WAIT_S` (max wait for the loader to load the file, default `3600`), `VALKEY_LOADER_PORT` (default `6390`).
- **Memory**: the loader holds the whole dataset in the job pod. An OOM kill while loading fails the job before the flush.

## Encryption

When `ENCRYPTION_KEY` is set, backups are encrypted with AES-256-CBC before uploading to S3, and decrypted after downloading during restore.

### ClickHouse

ClickHouse uses its native S3 backup engine, so `encrypt.sh` cannot be applied. With `ENCRYPTION_KEY` set, the job writes a password-protected `.zip` archive (`BACKUP DATABASE ... TO S3(...) SETTINGS password = '<derived>'`) and restore reads it the same way.

- **Derived password**: `HMAC-SHA256(ENCRYPTION_KEY, <archive object key>)` in hex. The tenant key is never sent to ClickHouse. The derived password opens only that one archive.
- **Residual**: ClickHouse does not mask the `password` setting, so the derived password for an archive is visible in that instance's own `system.query_log` and `system.text_log` (ADR-0006 amendment 2026-11-23).
- **S3 object shape**: one archive object, not a set of objects under a prefix. ClickHouse selects the format from the extension, so with the key set the object key is `S3_KEY` with `.zip` appended unless it already ends in `.zip`. `S3ObjectKey` for an encrypted backup is therefore `<S3_KEY>.zip`; restore applies the same rule, so it can be given either form. With the key unset nothing changes (a prefix of objects at `S3_KEY`).
- **Log line**: backup and restore print exactly `ClickHouse archive: password-protected` when the query carried the password, and never otherwise. The banner `Encryption:    enabled` only shows the key is set; assert this line to prove the archive is protected.
- **Failures**: a restore with a wrong or missing key exits 4 with `ERROR: Decryption failed` and restores nothing; other restore failures exit 5.

## Failure text

The console shows the last `ERROR:` line of the restore job log. Every restore failure path must therefore print one.

- **Explicit failures** print their own line (`ERROR: S3 download failed`, `ERROR: Decryption failed`, `ERROR: mysql restore failed`, `refuse()` in the Valkey restore, and so on).
- **Everything else** (a corrupt gzip, a failing `mv`, a `jq` parse error, `mc alias set`) is caught by `scripts/error-trap.sh`, which `entrypoint.sh` (restore only) and every `restore-*.sh` source. It prints exactly one `ERROR: restore failed during <step>` and exits with the failing command's own status. `<step>` is one of `download`, `decrypt`, `decompress`, `restore`, `configure S3`, set through `RESTORE_STEP` before each phase. The failing command line is never printed, because it can hold a database URL or key.
- **Missing variable and non-executable script**: `ERROR: missing required variable <NAME>` (exit 1) and `ERROR: Script is not executable: <path>` (exit 126).
- **Fixed-class text only, with one exception**: the Valkey line `backup could not be loaded (<last loader log line>), target not modified` keeps the last log line of the throwaway local loader. The loader never sees the target password or key data. Every other message is fixed text.
- **New failure paths** must print an `ERROR:` line before `exit <N>`; `tests/run.sh` lints for it. Exit statuses are part of the contract (see the table in `tests/restore-errors.test.sh`).

## Exit Codes

| Code | Meaning |
|------|---------|
| 0 | Success |
| 1 | Invalid arguments or unsupported database type |
| 2 | Database operation failed (dump/connect) |
| 3 | S3 operation failed (upload/download) |
| 4 | Encryption/decryption failed |
| 5 | Restore operation failed |

## OSC Integration

This project is designed to be used as an [Eyevinn Open Source Cloud](https://www.liivo.ai/) job service. When imported into the OSC catalog, the platform auto-generates an orchestrator that manages job creation, status tracking, and log retrieval via REST API.

## License

MIT
