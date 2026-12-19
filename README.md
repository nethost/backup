# docker-backup

A small container image that backs up databases on a schedule.

- Backs up MySQL, MariaDB, PostgreSQL, MongoDB and Redis servers, and SQLite files.
- Stores backups in a local directory or an S3 compatible bucket.
- Runs several backup jobs from one container, one after another.
- Compresses with zstd, gzip, xz or bzip2, and writes a checksum file.
- Encrypts with a GPG passphrase or a GPG public key.
- Removes backups older than a set age.
- Runs as one process under a non-root user. It needs no capabilities and no writable root filesystem.

A backup is stored only when every step succeeded. If a dump, the compression,
the encryption or the upload fails, nothing is stored, the job is reported as
failed, and old backups are left alone.

## Build

The image is based on `nethost/debian:13-slim`.

```bash
cd 3.0
```

```bash
docker build -t nethost/backup:3.0 .
```

`build.sh` builds and pushes the image for `linux/amd64` and `linux/arm64`.

| Build argument            | Description                                    | Default                  |
| ------------------------- | ---------------------------------------------- | ------------------------ |
| `BASE_IMAGE`              | Base image. It must provide `apt-get` and `tini` | `nethost/debian:13-slim` |
| `POSTGRES_CLIENT_VERSION` | Major version of `pg_dump` to install          | `19`                     |
| `MONGO_TOOLS_VERSION`     | Version of the MongoDB database tools          | `100.20.1`               |

When you change `MONGO_TOOLS_VERSION`, also change `MONGO_TOOLS_SHA256_AMD64`
and `MONGO_TOOLS_SHA256_ARM64` to the checksums of the new archives.

A `pg_dump` can dump servers of its own major version and older. Raise
`POSTGRES_CLIENT_VERSION` before you upgrade a server past it.

## Quick start

```yaml
services:
  backup:
    image: nethost/backup:3.0
    restart: always
    read_only: true
    cap_drop: [ALL]
    security_opt: [no-new-privileges:true]
    tmpfs: [/tmp]
    volumes:
      - backups:/backup
    environment:
      TZ: Asia/Shanghai
      DB01_TYPE: mariadb
      DB01_HOST: db
      DB01_NAME: app
      DB01_USER: backup
      DB01_PASS_FILE: /run/secrets/db_password
      DB01_BACKUP_BEGIN: "0300"
      DB01_CLEANUP_TIME: 10080
    secrets:
      - db_password
```

See [3.0/examples/compose.yml](3.0/examples/compose.yml) for a complete file.

### Storage and permissions

The container runs as user `10000:10000`. The backup directory, `/backup` by
default, must be writable by that user. A named volume works without any setup.
For a host directory, change its owner first:

```bash
sudo chown 10000:10000 /srv/backups
```

Working files are written to `/tmp/backup`. Mount `/tmp` as a `tmpfs`, or as a
volume when the dumps are larger than the memory you can spare. It needs room
for one compressed dump at a time.

## Commands

| Command          | Description                                              |
| ---------------- | -------------------------------------------------------- |
| `backup`         | Runs the schedule until the container stops. The default |
| `backup now`     | Runs every job once and exits                            |
| `backup now 02`  | Runs job `02` once and exits                             |
| `backup health`  | Exits with status 1 when the last run of any job failed  |

`backup now` exits with a non-zero status when a job fails, so it also works
under an external scheduler such as cron or a Kubernetes `CronJob`:

```bash
docker run --rm --env-file backup.env -v backups:/backup nethost/backup:3.0 now
```

To run a job at once in a running container:

```bash
docker exec backup backup now 01
```

The image defines a Docker health check that runs `backup health`.

## Configuration

Each job is a group of variables that share a number: `DB01_TYPE`, `DB01_HOST`,
`DB02_TYPE` and so on. A job exists when its `DBnn_TYPE` is set.

A value is looked up as `DBnn_<NAME>`, then as `DEFAULT_<NAME>`, then the
default below is used. So `DEFAULT_COMPRESSION=GZ` applies to every job that
does not set `DBnn_COMPRESSION`.

Every variable also has a `_FILE` form that holds the path of a file with the
value, such as `DB01_PASS_FILE=/run/secrets/db_password`. Use it for secrets.

The configuration of every job is checked when the container starts. An invalid
value stops the container with exit status 64 before any backup runs.

### Database

| Variable            | Description                                                                 | Default            |
| ------------------- | --------------------------------------------------------------------------- | ------------------ |
| `DBnn_TYPE`         | `mysql`, `mariadb`, `pgsql`, `mongo`, `redis` or `sqlite3`                    |                    |
| `DBnn_HOST`         | Server host name. For `sqlite3`, the path of the database file              |                    |
| `DBnn_PORT`         | Server port                                                                 | The type's default |
| `DBnn_NAME`         | Database name, a comma separated list, or `ALL`                             |                    |
| `DBnn_NAME_EXCLUDE` | Comma separated databases to skip when `DBnn_NAME` is `ALL`                 |                    |
| `DBnn_USER`         | User name                                                                   |                    |
| `DBnn_PASS`         | Password                                                                    |                    |
| `DBnn_AUTH`         | MongoDB: authentication database. PostgreSQL: database to connect to when listing databases | `postgres` for PostgreSQL |
| `DBnn_EXTRA_OPTS`   | Extra arguments for the dump command, separated by spaces                   |                    |

Passwords are handed to the database clients through files that only the
backup user can read, or through the client's own environment variable. They
never appear in a process argument list.

#### MySQL and MariaDB

Both types are dumped with `mariadb-dump`. For type `mysql`, the MariaDB-only
first line of the dump is removed so that the `mysql` client can load it.

`ALL` skips `information_schema`, `performance_schema` and `sys`.

| Variable                        | Description                                                    | Default |
| ------------------------------- | -------------------------------------------------------------- | ------- |
| `DBnn_SPLIT_DB`                 | `TRUE` writes one file per database, `FALSE` one file for all  | `TRUE`  |
| `DBnn_MYSQL_SINGLE_TRANSACTION` | Dump inside one transaction                                    | `TRUE`  |
| `DBnn_MYSQL_STORED_PROCEDURES`  | Include stored procedures and functions                        | `TRUE`  |
| `DBnn_MYSQL_EVENTS`             | Include events                                                 | `TRUE`  |
| `DBnn_MYSQL_MAX_ALLOWED_PACKET` | Maximum packet size                                            | `512M`  |
| `DBnn_MYSQL_ENABLE_TLS`         | Connect with TLS 1.2 or newer                                  | `FALSE` |
| `DBnn_MYSQL_TLS_VERIFY`         | Verify the server certificate when TLS is on                   | `TRUE`  |
| `DBnn_MYSQL_TLS_CA_FILE`        | CA certificate file used to verify the server                  |         |

Turn `DBnn_MYSQL_ENABLE_TLS` on whenever the database is reached over a network
you do not control.

#### PostgreSQL

Each database is dumped to its own file with `pg_dump`.

| Variable                    | Description                                         | Default |
| --------------------------- | --------------------------------------------------- | ------- |
| `DBnn_BACKUP_PGSQL_GLOBALS` | Also dump roles and tablespaces with `pg_dumpall -g` | `FALSE` |

#### MongoDB

The dump is one `mongodump` archive. Without `DBnn_NAME`, or with `ALL`, every
database is included.

| Variable                | Description                                                                  | Default |
| ----------------------- | ---------------------------------------------------------------------------- | ------- |
| `DBnn_MONGO_CUSTOM_URI` | A full connection URI. It replaces host, port, user, password and auth database |         |

#### Redis

The dump is an RDB file fetched with `redis-cli --rdb`. `DBnn_USER` is optional
and selects an ACL user.

#### SQLite

`DBnn_HOST` is the path of the database file inside the container. Mount it
read-only where user `10000` can read it. The copy is made with SQLite's online
backup, so the database may be in use.

### Schedule

| Variable               | Description                                                                 | Default |
| ---------------------- | --------------------------------------------------------------------------- | ------- |
| `DBnn_BACKUP_BEGIN`    | First run: `+10` for ten minutes after start, or `0300` for 03:00 local time | `+0`    |
| `DBnn_BACKUP_INTERVAL` | Minutes between runs                                                        | `1440`  |
| `TZ`                   | Time zone, such as `Asia/Shanghai`                                          | UTC     |

Jobs run one at a time. A job that is due while another runs starts when that
one ends. Runs keep to the clock: a job with `BACKUP_BEGIN=0300` and an interval
of 1440 runs at 03:00 every day, however long each backup takes.

### Compression and checksum

| Variable                 | Description                           | Default  |
| ------------------------ | ------------------------------------- | -------- |
| `DBnn_COMPRESSION`       | `ZSTD`, `GZ`, `XZ`, `BZ` or `NONE`    | `ZSTD`   |
| `DBnn_COMPRESSION_LEVEL` | Compression level                     | `3`      |
| `DBnn_CHECKSUM`          | `SHA256`, `SHA1`, `MD5` or `NONE`     | `SHA256` |

Each compressed file is test-read before it is stored. The checksum is stored
next to the backup as `<file>.sha256`.

### Encryption

| Variable                  | Description                                    | Default |
| ------------------------- | ---------------------------------------------- | ------- |
| `DBnn_ENCRYPT`            | Encrypt each backup with GPG                   | `FALSE` |
| `DBnn_ENCRYPT_PASSPHRASE` | Passphrase for symmetric AES-256 encryption    |         |
| `DBnn_ENCRYPT_PUBLIC_KEY` | Path of an ASCII-armored or binary public key file |         |

Set the passphrase or the public key, not both. A key that is set while
`DBnn_ENCRYPT` is off is rejected at start, as is any switch whose value is not
`TRUE` or `FALSE`. Prefer the public key: the
container then holds nothing that can decrypt a backup, and the private key
stays wherever you keep it.

### Storage

| Variable               | Description                    | Default      |
| ---------------------- | ------------------------------ | ------------ |
| `DBnn_BACKUP_LOCATION` | `FILESYSTEM` or `S3`           | `FILESYSTEM` |
| `DBnn_FILESYSTEM_PATH` | Directory for `FILESYSTEM`     | `/backup`    |
| `DBnn_CLEANUP_TIME`    | Remove this job's backups older than this many minutes. Unset keeps everything |  |

Cleanup runs only after a run in which every backup of the job succeeded, and a
job removes only its own files. A cleanup that fails marks the job as failed.

Files are named `db<nn>_<type>_<database>_<host>_<YYYYMMDD-HHMMSS>.<extension>`.

#### S3

| Variable                   | Description                                                  | Default |
| -------------------------- | ------------------------------------------------------------ | ------- |
| `DBnn_S3_BUCKET`           | Bucket name                                                  |         |
| `DBnn_S3_PATH`             | Key prefix inside the bucket                                 |         |
| `DBnn_S3_REGION`           | Region                                                       |         |
| `DBnn_S3_HOST`             | Host name of an S3 compatible service. Unset uses AWS        |         |
| `DBnn_S3_PROTOCOL`         | `https` or `http`, used with `DBnn_S3_HOST`                  | `https` |
| `DBnn_S3_KEY_ID`           | Access key ID                                                |         |
| `DBnn_S3_KEY_SECRET`       | Secret access key                                            |         |
| `DBnn_S3_CERT_CA_FILE`     | CA bundle file used to verify the service                    |         |
| `DBnn_S3_CERT_SKIP_VERIFY` | Skip certificate verification. Leave this off outside of tests | `FALSE` |
| `DBnn_S3_EXTRA_OPTS`       | Extra arguments for `aws s3 cp`, separated by spaces         |         |

Without `DBnn_S3_KEY_ID`, the AWS CLI looks for credentials on its own, such as
an instance or task role.

For backups that an attacker with the container's credentials cannot destroy,
give the access key permission to write objects only, turn on bucket versioning
or object lock, expire old backups with a bucket lifecycle rule, and leave
`DBnn_CLEANUP_TIME` unset.

### Notification

| Variable              | Description                                             |
| --------------------- | ------------------------------------------------------- |
| `NOTIFICATION_SCRIPT` | Path of an executable that is run when a job fails      |

The script receives four arguments: the job number, the database type, the
host and the database name. It is executed directly, not through a shell.

## Restore

Verify the checksum, then decrypt and decompress into the database client.

```bash
sha256sum -c db01_mariadb_app_db_20261219-030000.sql.zst.sha256
```

Decrypt a `.gpg` file first, with the private key or the passphrase:

```bash
gpg --output backup.sql.zst --decrypt backup.sql.zst.gpg
```

| Type            | Command                                                             |
| --------------- | ------------------------------------------------------------------- |
| MySQL, MariaDB  | `zstd -dc backup.sql.zst \| mariadb -h HOST -u USER -p DATABASE`    |
| PostgreSQL      | `zstd -dc backup.sql.zst \| psql -h HOST -U USER -d DATABASE`       |
| MongoDB         | `zstd -dc backup.archive.zst \| mongorestore --uri URI --archive`   |
| Redis           | Stop the server, replace its `dump.rdb` with the decompressed file, start it |
| SQLite          | `zstd -d backup.sqlite3.zst`, then put the file in place            |

The image contains every client used above, so a restore can run from it:

```bash
docker run --rm -it --entrypoint bash -v backups:/backup:ro nethost/backup:3.0
```

Restore a backup into a scratch database from time to time. A backup that has
never been restored is not yet known to work.

## Upgrading from the earlier image

The earlier `nethost/backup:3.0` image was built on a different framework. Check
these points before you replace it.

- Use only the variables in this document. The earlier image accepted many
  more, and this one ignores a variable it does not know. Types `influx`,
  `mssql` and `couch`, the `blobxfer` location, cron expressions in
  `BACKUP_BEGIN`, pre and post scripts and the built-in mail and chat
  notifications are gone.
- Make the backup directory writable by user `10000`, as described under
  [Storage and permissions](#storage-and-permissions).
- Checksum files are now `.sha256`. Set `DEFAULT_CHECKSUM=MD5` to keep `.md5`.
- S3 certificates are now verified. For a service with a private CA, set
  `DBnn_S3_CERT_CA_FILE`.

Backups written by the earlier image have no `db<nn>_` at the start of their
name, so the new cleanup never removes them. Remove them yourself once the new
backups cover the period you need. List what would go first:

```bash
find /srv/backups -maxdepth 1 \( -type f -o -type l \) ! -name 'db[0-9]*_*' -mtime +7 -print
```

Then run the same command with `-delete` in place of `-print`. The earlier
image also kept an `archive` directory and `latest-*` links there, which you can
remove in the same way.

## License

MIT. See [LICENSE](LICENSE) for more details.
