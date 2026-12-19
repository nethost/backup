# Notes for agents

This repository builds `nethost/backup`, a container image that backs up
databases on a schedule. Read [README.md](README.md) for what a user sees.

## Layout

| Path                        | What it is                                               |
| --------------------------- | -------------------------------------------------------- |
| `3.0/backup`                | The whole program: one bash script                       |
| `3.0/Dockerfile`            | The image. Clients come from apt and one pinned archive  |
| `3.0/tests/run.sh`          | End-to-end tests against real servers in Docker          |
| `3.0/examples/compose.yml`  | The example a user copies                                |
| `3.0/build.sh`              | Builds both architectures and pushes to Docker Hub, ghcr and Aliyun. Publishes: ask first. `DRY_RUN=1` pushes nothing |

## Commands

Run the tests after every change to `3.0/backup` or `3.0/Dockerfile`. They build
the image, take about four minutes and need only Docker and bash:

```bash
3.0/tests/run.sh
```

Try a configuration by hand without backing anything up:

```bash
docker run --rm --tmpfs /tmp -e JOB01_TYPE=redis -e JOB01_HOST=db nethost/backup:3.0 check
```

`backup help` inside the image lists the commands and every setting.

## How the script is organized

- The `SETTINGS` table at the top is the single list of settings. Loading, the
  check for unknown variables and `backup help` all read it. Add a setting
  there, then validate it in `validate_job`, then document it in the README.
- `RENAMED` maps names that no longer exist to their replacement. A setting
  that is renamed gets an entry there, so the old name fails with a pointer.
- `run_job` runs one job in a subshell. `backup_one` is the pipeline for one
  backup: dump, compress, verify, encrypt, checksum, store.
- `run_and_record` writes `<job>.state` under `TEMP_PATH/state`. `backup health`
  and `backup status` only read those files.

## Rules that must keep holding

Each has a test in `3.0/tests/run.sh`. A change that breaks one is wrong even
when it looks like a simplification.

1. A backup is stored only when the dump, the compression, the encryption and
   the upload all succeeded. With encryption on, no unencrypted file is ever
   stored.
2. Old backups are removed only after a fully successful run, and a job removes
   only files named `job<nn>_<type>_<database>_<host>_<timestamp>.*` of its own.
3. No secret is passed as a process argument. Clients get passwords from a
   `0600` file in the job's work directory or from their own environment
   variable, and `run_job` unsets every job's secrets before it starts a client.
4. No setting is evaluated as shell code. Database names, also those a server
   returns, go through `safe_database_name`.
5. The configuration is checked at start. Unknown `JOBnn_` and `DEFAULT_`
   variables, invalid values and unwritable directories exit with status 64
   before any backup runs.
6. The container runs as user `10000` with a read-only root filesystem and no
   capabilities. Do not add anything that needs root or `sudo`.

## Conventions

- Bash, `set -uo pipefail`, four spaces. The host side of the tests must run on
  bash 3.2, which macOS ships.
- Log through `log LEVEL MESSAGE`. Start a job's message with `JOB${job}:`.
- Exit status: `0` success, `1` a backup failed, `64` invalid configuration or
  usage, `70` internal error.
- Setting names use whole words, carry their unit (`_MINUTES`), and end in
  `_PATH` when they hold a path. `_FILE` is reserved for reading a value from a
  file.
- Documentation, comments and commit messages are in English.
- Pin what the Dockerfile downloads by checksum. Do not add `curl | sh`.
