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

## Registries

The same image is published to three registries, for `linux/amd64` and
`linux/arm64`. Pull from whichever is closest.

| Registry                  | Image                                                  |
| ------------------------- | ------------------------------------------------------ |
| Docker Hub                | `nethost/backup:3.0`                                   |
| GitHub Container Registry | `ghcr.io/nethost/backup:3.0`                           |
| Aliyun, Shanghai          | `registry.cn-shanghai.aliyuncs.com/nethost/backup:3.0` |

```bash
docker pull ghcr.io/nethost/backup:3.0
```

The Aliyun copy has the same layers under Docker v2 media types, so its digest
differs from the other two. Pulling it needs `docker login
registry.cn-shanghai.aliyuncs.com` while the repository is private.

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
      JOB01_TYPE: mariadb
      JOB01_HOST: db
      JOB01_USER: backup
      JOB01_PASSWORD_FILE: /run/secrets/db_password
      JOB01_DATABASES: app
      JOB01_SCHEDULE_START: "0300"
      JOB01_RETENTION_MINUTES: 10080
    secrets:
      - db_password
```

Check the configuration before you rely on it. This prints one line for each
job and backs up nothing:

```bash
docker compose run --rm backup check
```

See [3.0/examples/compose.yml](3.0/examples/compose.yml) for a complete file.

### Storage and permissions

The container runs as user `10000:10000`. The backup directory, `/backup` by
default, must be writable by that user. A named volume works without any setup.
For a host directory, change its owner first:

```bash
sudo chown 10000:10000 /srv/backups
```

Working files are written to `/tmp/backup`. Mount `/tmp` as a `tmpfs`,
or as a volume when the dumps are larger than the memory you can
spare. It needs room for one compressed dump at a time.

## Commands

| Command                | Description                                                              |
| ---------------------- | ------------------------------------------------------------------------ |
| `backup`               | Runs every job on its schedule until the container stops. The default    |
| `backup now`           | Runs every job once and exits                                            |
| `backup now 02`        | Runs job `02` once and exits                                             |
| `backup check`         | Checks the configuration, prints one line for each job, backs up nothing |
| `backup status`        | Shows the last and the next run of each job                              |
| `backup status --json` | The same as JSON, for programs                                           |
| `backup health`        | Exits with status 1 when the last run of any job failed                  |
| `backup help`          | Lists the commands and every setting                                     |

| Exit status | Meaning                        |
| ----------- | ------------------------------ |
| `0`         | Success                        |
| `1`         | A backup failed                |
| `64`        | Invalid configuration or usage |
| `70`        | Internal error                 |

`backup now` works under an external scheduler such as cron or a Kubernetes
`CronJob`:

```bash
docker run --rm --env-file backup.env -v backups:/backup nethost/backup:3.0 now
```

In a running container, start a job at once or ask how the jobs are doing:

```bash
docker exec backup backup now 01
```

```bash
docker exec backup backup status
```

`backup status --json` prints one object with a `jobs` array. Each job has
`job`, `type`, `host`, `database`, `result` (`ok`, `failed` or `never`),
`started`, `finished`, `next_run`, `error` and `files`, a list of `name` and
`bytes`. Times are ISO 8601. A value that does not exist yet is `null`.

The image defines a Docker health check that runs `backup health`.

## Configuration

Each job is a group of variables that share a number: `JOB01_TYPE`,
`JOB01_HOST`, `JOB02_TYPE` and so on. A job exists when its `JOBnn_TYPE` is set.
The number is text: `JOB1_` and `JOB01_` are two different jobs.

A value is looked up as `JOBnn_<KEY>`, then as `DEFAULT_<KEY>`, then the
default below is used. So `DEFAULT_COMPRESSION=GZ` applies to every job that
does not set `JOBnn_COMPRESSION`. A `JOBnn_` variable that is set but empty
clears the `DEFAULT_` value for that job.

Every variable also has a `_FILE` form that holds the path of a file with the
value, such as `JOB01_PASSWORD_FILE=/run/secrets/db_password`. Use it for
secrets.

The configuration is checked when the container starts. An invalid value, or a
`JOBnn_` or `DEFAULT_` variable that is not a setting, stops the container with
exit status 64 before any backup runs. A mistyped name is therefore reported,
not ignored.

A switch takes `TRUE` or `FALSE`.

### Database

| Variable                  | Description                                                       | Default            |
| ------------------------- | ----------------------------------------------------------------- | ------------------ |
| `JOBnn_TYPE`              | `mysql`, `mariadb`, `pgsql`, `mongo`, `redis` or `sqlite3`        |                    |
| `JOBnn_HOST`              | Server host name                                                  |                    |
| `JOBnn_PORT`              | Server port                                                       | The type's default |
| `JOBnn_USER`              | User name                                                         |                    |
| `JOBnn_PASSWORD`          | Password                                                          |                    |
| `JOBnn_DATABASES`         | Database name, a comma separated list, or `ALL`                   |                    |
| `JOBnn_DATABASES_EXCLUDE` | Comma separated databases to skip when `JOBnn_DATABASES` is `ALL` |                    |
| `JOBnn_DUMP_EXTRA_ARGS`   | Extra arguments for the dump command, separated by spaces         |                    |

Passwords are handed to the database clients through files that only the
backup user can read, or through the client's own environment variable. They
never appear in a process argument list.

#### MySQL and MariaDB

Both types are dumped with `mariadb-dump`. For type `mysql`, the MariaDB-only
first line of the dump is removed so that the `mysql` client can load it.

`ALL` skips `information_schema`, `performance_schema` and `sys`.

| Variable                            | Description                                                   | Default |
| ----------------------------------- | ------------------------------------------------------------- | ------- |
| `JOBnn_MYSQL_ONE_FILE_PER_DATABASE` | `TRUE` writes one file per database, `FALSE` one file for all | `TRUE`  |
| `JOBnn_MYSQL_SINGLE_TRANSACTION`    | Dump inside one transaction                                   | `TRUE`  |
| `JOBnn_MYSQL_ROUTINES`              | Include stored procedures and functions                       | `TRUE`  |
| `JOBnn_MYSQL_EVENTS`                | Include events                                                | `TRUE`  |
| `JOBnn_MYSQL_MAX_ALLOWED_PACKET`    | Maximum packet size                                           | `512M`  |
| `JOBnn_MYSQL_TLS`                   | Connect with TLS 1.2 or newer                                 | `FALSE` |
| `JOBnn_MYSQL_TLS_VERIFY`            | Verify the server certificate when `JOBnn_MYSQL_TLS` is on    | `TRUE`  |
| `JOBnn_MYSQL_TLS_CA_PATH`           | Path of the CA certificate used to verify the server          |         |

Turn `JOBnn_MYSQL_TLS` on whenever the database is reached over a network you
do not control.

#### PostgreSQL

Each database is dumped to its own file with `pg_dump`.

| Variable                       | Description                                                 | Default    |
| ------------------------------ | ----------------------------------------------------------- | ---------- |
| `JOBnn_PGSQL_DUMP_GLOBALS`     | Also dump roles and tablespaces with `pg_dumpall -g`        | `FALSE`    |
| `JOBnn_PGSQL_CONNECT_DATABASE` | Database to connect to when listing the databases for `ALL` | `postgres` |

#### MongoDB

The dump is one `mongodump` archive. Without `JOBnn_DATABASES`, or with `ALL`,
every database is included. `JOBnn_DATABASES` takes one name.

| Variable                    | Description                                                                     |
| --------------------------- | ------------------------------------------------------------------------------- |
| `JOBnn_MONGO_AUTH_DATABASE` | Database that holds the user, usually `admin`                                   |
| `JOBnn_MONGO_URI`           | A full connection URI. It replaces host, port, user, password, databases and auth database |

#### Redis

The dump is an RDB file fetched with `redis-cli --rdb`. `JOBnn_USER` is optional
and selects an ACL user.

#### SQLite

| Variable            | Description                                    |
| ------------------- | ---------------------------------------------- |
| `JOBnn_SQLITE_PATH` | Path of the database file inside the container |

Mount the file read-only where user `10000` can read it. The copy is made with
SQLite's online backup, so the database may be in use.

### Schedule

| Variable                          | Description                                                                  | Default |
| --------------------------------- | ---------------------------------------------------------------------------- | ------- |
| `JOBnn_SCHEDULE_START`            | First run: `+10` for ten minutes after start, or `0300` for 03:00 local time | `+0`    |
| `JOBnn_SCHEDULE_INTERVAL_MINUTES` | Minutes between runs                                                         | `1440`  |
| `TZ`                              | Time zone, such as `Asia/Shanghai`                                           | UTC     |

The schedule runs one job at a time. A job that is due while another runs starts
when that one ends. A job never runs twice at once: `backup now` for a job that
is running is refused. Runs keep to the clock: a job that starts at `0300` with an interval
of 1440 runs at 03:00 every day, however long each backup takes.

### Compression and checksum

| Variable                  | Description                        | Default  |
| ------------------------- | ---------------------------------- | -------- |
| `JOBnn_COMPRESSION`       | `ZSTD`, `GZ`, `XZ`, `BZ` or `NONE` | `ZSTD`   |
| `JOBnn_COMPRESSION_LEVEL` | Compression level                  | `3`      |
| `JOBnn_CHECKSUM`          | `SHA256`, `SHA1`, `MD5` or `NONE`  | `SHA256` |

Each compressed file is test-read before it is stored. The checksum is stored
next to the backup as `<file>.sha256`.

### Encryption

| Variable                           | Description                                     | Default |
| ---------------------------------- | ----------------------------------------------- | ------- |
| `JOBnn_ENCRYPTION`                 | `NONE`, `PASSPHRASE` or `PUBLIC_KEY`            | `NONE`  |
| `JOBnn_ENCRYPTION_PASSPHRASE`      | Passphrase, for `PASSPHRASE`. AES-256           |         |
| `JOBnn_ENCRYPTION_PUBLIC_KEY_PATH` | Path of a GPG public key file, for `PUBLIC_KEY` |         |

Prefer `PUBLIC_KEY`: the container then holds nothing that can decrypt a
backup, and the private key stays wherever you keep it.

A passphrase or key that does not match `JOBnn_ENCRYPTION` is rejected at
start, so a backup is never stored unencrypted by mistake.

### Storage

| Variable                  | Description                                                                    | Default      |
| ------------------------- | ------------------------------------------------------------------------------ | ------------ |
| `JOBnn_STORAGE`           | `FILESYSTEM` or `S3`                                                           | `FILESYSTEM` |
| `JOBnn_STORAGE_PATH`      | Directory for `FILESYSTEM`                                                     | `/backup`    |
| `JOBnn_RETENTION_MINUTES` | Remove this job's backups older than this many minutes. Unset keeps everything |              |

Old backups are removed only after a run in which every backup of the job
succeeded, and a job removes only its own files. A removal that fails marks the
job as failed.

Files are named `job<nn>_<type>_<database>_<host>_<YYYYMMDD-HHMMSS>.<extension>`.

#### S3

| Variable                     | Description                                                                          | Default |
| ---------------------------- | ------------------------------------------------------------------------------------ | ------- |
| `JOBnn_S3_BUCKET`            | Bucket name                                                                          |         |
| `JOBnn_S3_PREFIX`            | Key prefix inside the bucket                                                         |         |
| `JOBnn_S3_REGION`            | Region                                                                               |         |
| `JOBnn_S3_ENDPOINT_URL`      | URL of an S3 compatible service, such as `https://minio.example.com`. Unset uses AWS |         |
| `JOBnn_S3_ACCESS_KEY_ID`     | Access key ID                                                                        |         |
| `JOBnn_S3_SECRET_ACCESS_KEY` | Secret access key                                                                    |         |
| `JOBnn_S3_CA_PATH`           | Path of a CA bundle used to verify the service                                       |         |
| `JOBnn_S3_TLS_VERIFY`        | Verify the certificate of the service. Leave this on outside of tests                | `TRUE`  |
| `JOBnn_S3_UPLOAD_EXTRA_ARGS` | Extra arguments for `aws s3 cp`, separated by spaces                                 |         |

Without `JOBnn_S3_ACCESS_KEY_ID`, the AWS CLI looks for credentials on its own,
such as an instance or task role.

For backups that an attacker with the container's credentials cannot destroy,
give the access key permission to write objects only, turn on bucket versioning
or object lock, expire old backups with a bucket lifecycle rule, and leave
`JOBnn_RETENTION_MINUTES` unset.

### Other variables

| Variable            | Description                                        | Default       |
| ------------------- | -------------------------------------------------- | ------------- |
| `ON_FAILURE_SCRIPT` | Path of an executable that is run when a job fails |               |
| `TEMP_PATH`         | Working directory                                  | `/tmp/backup` |

The failure script receives four arguments: the job number, the database type,
the host and the databases setting. It is executed directly, not through a
shell, and it does not see the secrets of any job.

Under Kubernetes, set `enableServiceLinks: false` on the pod. A Service whose
name starts with `default-` or `job01-` would otherwise inject variables that
look like settings.

## Restore

Verify the checksum, then decrypt and decompress into the database client.

```bash
sha256sum -c job01_mariadb_app_db_20261219-030000.sql.zst.sha256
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

## Build and test

The image is based on `nethost/debian:13-slim`.

```bash
cd 3.0
```

```bash
docker build -t nethost/backup:3.0 .
```

`build.sh` builds the image for `linux/amd64` and `linux/arm64` and pushes it
to Docker Hub, GitHub Container Registry and Aliyun Container Registry. Log in
to each with `docker login` first. Print the commands without pushing:

```bash
DRY_RUN=1 ./build.sh
```

`TAG` sets the tag and `REGISTRIES` limits the registries, such as
`REGISTRIES=docker.io`. Aliyun accepts neither OCI image indexes nor build
provenance, so it gets the same layers under Docker v2 media types, and its
digest differs from the other two.

| Build argument            | Description                                      | Default                  |
| ------------------------- | ------------------------------------------------ | ------------------------ |
| `BASE_IMAGE`              | Base image. It must provide `apt-get` and `tini` | `nethost/debian:13-slim` |
| `POSTGRES_CLIENT_VERSION` | Major version of `pg_dump` to install            | `19`                     |
| `MONGO_TOOLS_VERSION`     | Version of the MongoDB database tools            | `100.20.1`               |

When you change `MONGO_TOOLS_VERSION`, also change `MONGO_TOOLS_SHA256_AMD64`
and `MONGO_TOOLS_SHA256_ARM64` to the checksums of the new archives.

A `pg_dump` can dump servers of its own major version and older. Raise
`POSTGRES_CLIENT_VERSION` before you upgrade a server past it.

The tests build the image, start real database servers in Docker, run backups
and restore them. They need only Docker and bash, and take about four minutes:

```bash
3.0/tests/run.sh
```

## Upgrading

### From the first Debian based 3.0 image

The settings were renamed to say what they are. A variable under an old name
stops the container at start with a message that names the new one, such as
`DB01_PASS: the DB<nn>_ prefix was renamed to JOB<nn>_. Use JOB01_PASSWORD`.
Run `backup check` and follow the messages.

| Old                          | New                                               |
| ---------------------------- | ------------------------------------------------- |
| `DBnn_` prefix               | `JOBnn_`                                          |
| `NAME`, `NAME_EXCLUDE`       | `DATABASES`, `DATABASES_EXCLUDE`                  |
| `PASS`                       | `PASSWORD`                                        |
| `AUTH`                       | `MONGO_AUTH_DATABASE` or `PGSQL_CONNECT_DATABASE` |
| `HOST` for SQLite            | `SQLITE_PATH`                                     |
| `EXTRA_OPTS`                 | `DUMP_EXTRA_ARGS`                                 |
| `SPLIT_DB`                   | `MYSQL_ONE_FILE_PER_DATABASE`                     |
| `MONGO_CUSTOM_URI`           | `MONGO_URI`                                       |
| `MYSQL_ENABLE_TLS`           | `MYSQL_TLS`                                       |
| `MYSQL_TLS_CA_FILE`          | `MYSQL_TLS_CA_PATH`                               |
| `MYSQL_STORED_PROCEDURES`    | `MYSQL_ROUTINES`                                  |
| `BACKUP_PGSQL_GLOBALS`       | `PGSQL_DUMP_GLOBALS`                              |
| `BACKUP_BEGIN`               | `SCHEDULE_START`                                  |
| `BACKUP_INTERVAL`            | `SCHEDULE_INTERVAL_MINUTES`                       |
| `CLEANUP_TIME`               | `RETENTION_MINUTES`                               |
| `BACKUP_LOCATION`            | `STORAGE`                                         |
| `FILESYSTEM_PATH`            | `STORAGE_PATH`                                    |
| `S3_PATH`                    | `S3_PREFIX`                                       |
| `S3_HOST` and `S3_PROTOCOL`  | `S3_ENDPOINT_URL`, a full URL                     |
| `S3_KEY_ID`, `S3_KEY_SECRET` | `S3_ACCESS_KEY_ID`, `S3_SECRET_ACCESS_KEY`        |
| `S3_CERT_CA_FILE`            | `S3_CA_PATH`                                      |
| `S3_CERT_SKIP_VERIFY`        | `S3_TLS_VERIFY`, with the opposite meaning        |
| `S3_EXTRA_OPTS`              | `S3_UPLOAD_EXTRA_ARGS`                            |
| `ENCRYPT`                    | `ENCRYPTION`, set to `PASSPHRASE` or `PUBLIC_KEY` |
| `ENCRYPT_PASSPHRASE`         | `ENCRYPTION_PASSPHRASE`                           |
| `ENCRYPT_PUBLIC_KEY`         | `ENCRYPTION_PUBLIC_KEY_PATH`                      |
| `NOTIFICATION_SCRIPT`        | `ON_FAILURE_SCRIPT`                               |

Backup files now start with `job<nn>_` where they started with `db<nn>_`.

### From the image built on the earlier framework

Check these points before you replace it.

- Use only the variables in this document. Types `influx`, `mssql` and `couch`,
  the `blobxfer` location, cron expressions for the schedule, pre and post
  scripts and the built-in mail and chat notifications are gone.
- Make the backup directory writable by user `10000`, as described under
  [Storage and permissions](#storage-and-permissions).
- Checksum files are now `.sha256`. Set `DEFAULT_CHECKSUM=MD5` to keep `.md5`.
- S3 certificates are now verified. For a service with a private CA, set
  `JOBnn_S3_CA_PATH`.

### Backups under old file names

The cleanup removes only files that start with `job<nn>_`. Remove older files
yourself once the new backups cover the period you need. List what would go
first:

```bash
find /srv/backups -maxdepth 1 \( -type f -o -type l \) ! -name 'job[0-9]*_*' -mtime +7 -print
```

Then run the same command with `-delete` in place of `-print`. The earliest
image also kept an `archive` directory and `latest-*` links there, which you can
remove in the same way.

## License

MIT. See [LICENSE](LICENSE) for more details.
