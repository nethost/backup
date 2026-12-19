#!/usr/bin/env bash
#
# End-to-end tests. They build the image, start real database servers and an
# S3 stand-in in Docker, run backups and restore them.
#
#   tests/run.sh              build the image and run every test
#   IMAGE=name tests/run.sh   test an image that is already built
#
# Needs only Docker and bash on the host. Takes about four minutes.

set -uo pipefail
cd "$(dirname "$0")/.."

IMAGE=${IMAGE:-}
MONGO_IMAGE=${MONGO_IMAGE:-mongo:8}
ID="backup-test-$$"
WORK=$(mktemp -d "${TMPDIR:-/tmp}/backup-test.XXXXXX")
MARIA_PASSWORD='r"o\ot p:w'
MONGO_PASSWORD="m'o ng\$pw"
PGSQL_PASSWORD='p:g\pw'
passed=0
failed=0

cleanup() {
    local containers
    containers=$(docker ps -aq --filter "name=${ID}")
    # shellcheck disable=SC2086
    if [ -n "${containers}" ] ; then docker rm -f ${containers} > /dev/null 2>&1 ; fi
    docker network rm "${ID}" > /dev/null 2>&1
    docker volume rm "${ID}-tmp" > /dev/null 2>&1
    rm -rf "${WORK}"
}
trap cleanup EXIT

section() { printf '\n== %s\n' "$1" ; : > "${WORK}/log"; }

## expect NAME EXPRESSION: the expression is bash, evaluated here
expect() {
    if eval "$2" > /dev/null 2>&1 ; then
        passed=$((passed + 1)) ; printf 'PASS %s\n' "$1"
    else
        failed=$((failed + 1)) ; printf 'FAIL %s\n' "$1"
        if [ -s "${WORK}/log" ] ; then sed 's/^/     | /' "${WORK}/log" | tail -n 8 ; fi
    fi
}

## backup DOCKER_OPTION... -- ARGUMENT...
## Runs the image locked down the way the README recommends. Output goes to
## $WORK/log, the exit status to $status.
backup() {
    local options=()
    while [ "$1" != "--" ] ; do options+=("$1") ; shift ; done
    shift
    docker run --rm --network "${ID}" --read-only --tmpfs /tmp:uid=10000 --cap-drop ALL \
        --security-opt no-new-privileges ${options[@]+"${options[@]}"} "${IMAGE}" "$@" > "${WORK}/log" 2>&1
    status=$?
}

## in_image COMMAND: runs a shell command in the image, with $WORK at /work
in_image() {
    docker run --rm -i --network "${ID}" --tmpfs /tmp:uid=10000 -v "${WORK}:/work" --entrypoint bash "${IMAGE}" -c "$1"
}

## Empties the directory instead of replacing it: a container that mounts a
## directory recreated a moment ago can see a stale one on Docker Desktop.
new_dir() { mkdir -p "${WORK}/$1" ; chmod 777 "${WORK}/$1" ; find "${WORK:?}/$1" -mindepth 1 -delete ; }

wait_for() {
    local tries=60
    until "$@" > /dev/null 2>&1 ; do
        tries=$((tries - 1))
        if [ "${tries}" = 0 ] ; then echo "timed out waiting for: $*" >&2 ; exit 2 ; fi
        sleep 2
    done
}

maria() { docker exec -i "${ID}-maria" mariadb -uroot -p"${MARIA_PASSWORD}" "$@"; }
mysql() { docker exec -i "${ID}-mysql" mysql -uroot -prootpw "$@" 2> /dev/null; }
pgsql() { docker exec -i "${ID}-pgsql" psql -q -U postgres "$@"; }
mongo() { docker exec -i "${ID}-mongo" mongosh --quiet -u root -p "${MONGO_PASSWORD}" --eval "$1"; }
s3()    { in_image "export AWS_ACCESS_KEY_ID=k AWS_SECRET_ACCESS_KEY=s AWS_DEFAULT_REGION=us-east-1 HOME=/tmp; aws --endpoint-url http://${ID}-s3:9090 s3 $1"; }

## ----------------------------------------------------------------------- setup

if [ -z "${IMAGE}" ] ; then
    IMAGE="${ID}:image"
    echo "Building ${IMAGE}"
    docker build -q -t "${IMAGE}" --target latest . > /dev/null || exit 2
    trap 'cleanup ; docker rmi -f "${IMAGE}" > /dev/null 2>&1' EXIT
fi

echo "Starting servers"
docker network create "${ID}" > /dev/null || exit 2
docker run -d --name "${ID}-maria" --network "${ID}" -e MARIADB_ROOT_PASSWORD="${MARIA_PASSWORD}" -e MARIADB_DATABASE=app mariadb:11 > /dev/null || exit 2
docker run -d --name "${ID}-mysql" --network "${ID}" -e MYSQL_ROOT_PASSWORD=rootpw -e MYSQL_DATABASE=app mysql:8.4 > /dev/null || exit 2
docker run -d --name "${ID}-pgsql" --network "${ID}" -e POSTGRES_PASSWORD="${PGSQL_PASSWORD}" postgres:18 > /dev/null || exit 2
docker run -d --name "${ID}-redis" --network "${ID}" redis:8 redis-server --requirepass redispw > /dev/null || exit 2
docker run -d --name "${ID}-mongo" --network "${ID}" -e MONGO_INITDB_ROOT_USERNAME=root -e MONGO_INITDB_ROOT_PASSWORD="${MONGO_PASSWORD}" "${MONGO_IMAGE}" > /dev/null || exit 2
docker run -d --name "${ID}-s3" --network "${ID}" adobe/s3mock > /dev/null || exit 2

wait_for maria -e 'select 1'
wait_for mysql -e 'select 1'
wait_for pgsql -c 'select 1'
wait_for mongo 'db.runCommand({ping: 1}).ok'
wait_for s3 'mb s3://backup-test'

maria -e "create table app.t (v varchar(20)); insert into app.t values ('maria-row'); create database other; create table other.o (x int)"
mysql -e "create table app.t (v varchar(20)); insert into app.t values ('mysql-row')"
pgsql -c 'create database app' > /dev/null
pgsql -d app -c "create table t (v text)" -c "insert into t values ('pgsql-row')"
docker exec "${ID}-redis" redis-cli -a redispw --no-auth-warning set key redis-value > /dev/null
mongo 'db.getSiblingDB("app").c.insertOne({v: "mongo-doc"})' > /dev/null
new_dir sqlite
in_image "sqlite3 /work/sqlite/app.db \"create table t (v text); insert into t values ('sqlite-row')\"; chmod 644 /work/sqlite/app.db"

ALL_JOBS=(
    -e TZ=Asia/Shanghai
    -e JOB01_TYPE=mariadb -e JOB01_HOST="${ID}-maria" -e JOB01_DATABASES=ALL -e JOB01_USER=root -e JOB01_PASSWORD="${MARIA_PASSWORD}"
    -e JOB02_TYPE=mysql -e JOB02_HOST="${ID}-mysql" -e JOB02_DATABASES=app -e JOB02_USER=root -e JOB02_PASSWORD=rootpw -e JOB02_COMPRESSION=GZ
    -e JOB03_TYPE=pgsql -e JOB03_HOST="${ID}-pgsql" -e JOB03_DATABASES=ALL -e JOB03_USER=postgres -e JOB03_PASSWORD="${PGSQL_PASSWORD}" -e JOB03_PGSQL_DUMP_GLOBALS=TRUE -e JOB03_COMPRESSION=XZ
    -e JOB04_TYPE=mongo -e JOB04_HOST="${ID}-mongo" -e JOB04_USER=root -e JOB04_PASSWORD="${MONGO_PASSWORD}" -e JOB04_MONGO_AUTH_DATABASE=admin
    -e JOB05_TYPE=redis -e JOB05_HOST="${ID}-redis" -e JOB05_PASSWORD=redispw -e JOB05_COMPRESSION=NONE
    -e JOB06_TYPE=sqlite3 -e JOB06_SQLITE_PATH=/data/app.db -e JOB06_COMPRESSION=BZ
    -v "${WORK}/sqlite:/data:ro"
)
MARIA_JOB=(-e JOB01_TYPE=mariadb -e JOB01_HOST="${ID}-maria" -e JOB01_DATABASES=app -e JOB01_USER=root -e JOB01_PASSWORD="${MARIA_PASSWORD}")
PGSQL_JOB=(-e JOB01_TYPE=pgsql -e JOB01_HOST="${ID}-pgsql" -e JOB01_DATABASES=app -e JOB01_USER=postgres -e JOB01_PASSWORD="${PGSQL_PASSWORD}")
S3_STORAGE=(-e DEFAULT_STORAGE=S3 -e DEFAULT_S3_BUCKET=backup-test -e DEFAULT_S3_PREFIX=/daily/ -e DEFAULT_S3_ENDPOINT_URL="http://${ID}-s3:9090"
            -e DEFAULT_S3_REGION=us-east-1 -e DEFAULT_S3_ACCESS_KEY_ID=k -e DEFAULT_S3_SECRET_ACCESS_KEY=s)

## ----------------------------------------------------------------------- tests

section "Every database type backs up and restores"
new_dir out
backup "${ALL_JOBS[@]}" -v "${WORK}/out:/backup" -- now
expect "six jobs succeed" '[ "${status}" = 0 ]'
expect "every checksum verifies" 'in_image "cd /work/out && sha256sum -c --quiet *.sha256"'
expect "no file is readable by others" '[ -z "$(in_image "find /work/out -type f -perm /077")" ]'
maria -e 'create database restored' ; mysql -e 'create database restored' ; pgsql -c 'create database restored'
in_image 'zstd -dc /work/out/job01_mariadb_app_*.zst' | maria restored
expect "MariaDB restores" '[ "$(maria -N -e "select v from restored.t")" = maria-row ]'
in_image 'gzip -dc /work/out/job02_mysql_app_*.gz' | mysql restored
expect "MySQL restores with its own client" '[ "$(mysql -N -e "select v from restored.t")" = mysql-row ]'
in_image 'xz -dc /work/out/job03_pgsql_app_*.xz' | pgsql -d restored > /dev/null
expect "PostgreSQL restores" '[ "$(pgsql -d restored -At -c "select v from t")" = pgsql-row ]'
expect "PostgreSQL globals are dumped" 'in_image "xz -dc /work/out/job03_pgsql_globals_*.xz" | grep -q "ROLE postgres"'
in_image 'zstd -dc /work/out/job04_mongo_all_*.zst' | docker exec -i "${ID}-mongo" mongorestore --quiet -u root -p "${MONGO_PASSWORD}" --archive --nsInclude 'app.*' --nsFrom 'app.*' --nsTo 'restored.*'
expect "MongoDB restores" '[ "$(mongo "db.getSiblingDB(\"restored\").c.findOne().v")" = mongo-doc ]'
expect "Redis dump is an RDB file" '[ "$(in_image "head -c 5 /work/out/job05_redis_all_*.rdb")" = REDIS ]'
expect "SQLite restores" '[ "$(in_image "bzip2 -dc /work/out/job06_sqlite3_app_local_*.bz2 > /tmp/r.db && sqlite3 /tmp/r.db \"select v from t\"")" = sqlite-row ]'

section "A failed backup stores nothing and keeps old backups"
new_dir out
printf '#!/bin/sh\necho "called job=$1 type=$2 host=$3 databases=$4 secrets=$(env | grep -cE "PASSWORD|SECRET")"\n' > "${WORK}/on-failure.sh"
chmod 755 "${WORK}/on-failure.sh"
in_image 'touch -d "2 days ago" /work/out/job01_mariadb_app_'"${ID}"'-maria_20200101-000000.sql.zst'
backup "${MARIA_JOB[@]}" -e JOB01_PASSWORD=wrong -e JOB01_RETENTION_MINUTES=1 -e ON_FAILURE_SCRIPT=/on-failure.sh \
    -v "${WORK}/on-failure.sh:/on-failure.sh:ro" -v "${WORK}/out:/backup" -- now
expect "wrong password fails the job" '[ "${status}" = 1 ]'
expect "nothing new is stored and the old backup stays" '[ "$(ls "${WORK}/out" | wc -l)" -eq 1 ]'
expect "the failure script runs without secrets" 'grep -q "called job=01 type=mariadb host=.* databases=app secrets=0" "${WORK}/log"'
backup "${PGSQL_JOB[@]}" -e JOB01_HOST=no-such-host -v "${WORK}/out:/backup" -- now
expect "unreachable host fails the job" '[ "${status}" = 1 ]'
backup -e JOB01_TYPE=sqlite3 -e JOB01_SQLITE_PATH=/backup/typo.db -v "${WORK}/out:/backup" -- now
expect "missing SQLite file fails and is not created" '[ "${status}" = 1 ] && [ ! -e "${WORK}/out/typo.db" ]'

section "Retention"
in_image 'touch -d "2 days ago" /work/out/job01_mariadb_app_'"${ID}"'-maria_other_20200101-000000.sql.zst'
backup "${MARIA_JOB[@]}" -e JOB01_RETENTION_MINUTES=1 -e JOB01_CHECKSUM=NONE -v "${WORK}/out:/backup" -- now
expect "a successful run removes the expired backup" '[ "${status}" = 0 ] && ! ls "${WORK}"/out/*_20200101-000000.sql.zst | grep -qv other'
expect "a file of a similarly named job survives" 'ls "${WORK}"/out/*_other_20200101-000000.sql.zst'

section "Invalid configuration is rejected before any backup"
new_dir out
backup -e JOB01_TYPE=mssql -v "${WORK}/out:/backup" -- now
expect "unsupported type" '[ "${status}" = 64 ]'
backup "${MARIA_JOB[@]}" -e JOB01_PASWORD=x -v "${WORK}/out:/backup" -- now
expect "mistyped variable name" '[ "${status}" = 64 ] && grep -q "JOB01_PASWORD is not a setting" "${WORK}/log"'
backup -e DB01_TYPE=mysql -e DB01_PASS=x -v "${WORK}/out:/backup" -- now
expect "old names point to the new ones" '[ "${status}" = 64 ] && grep -q "Use JOB01_PASSWORD" "${WORK}/log"'
backup -e DB01_TYPE=mysql -e DB01_ENCRYPT_PASSPHRASE_FILE=/run/secrets/p -v "${WORK}/out:/backup" -- now
expect "the _FILE form of an old name points to the new _FILE form" 'grep -q "Use JOB01_ENCRYPTION_PASSPHRASE_FILE" "${WORK}/log"'
backup "${MARIA_JOB[@]}" -e DB01_PORT=tcp://10.0.0.1:3306 -e DB01_SERVICE_HOST=10.0.0.1 -v "${WORK}/out:/backup" -- check
expect "DB<nn>_ variables of other software are left alone" '[ "${status}" = 0 ]'
backup "${MARIA_JOB[@]}" -e DEFAULT_ENCRYPTION=PASSPHRASE -e DEFAULT_ENCRYPTION_PASSPHRASE=x -e JOB01_ENCRYPTION=NONE \
    -e JOB01_ENCRYPTION_PASSPHRASE= -v "${WORK}/out:/backup" -- check
expect "an empty job value clears a default" '[ "${status}" = 0 ] && grep -q "encryption: none" "${WORK}/log"'
backup -e JOB01_TYPE=mongo -e JOB01_MONGO_URI=mongodb://h/app -e JOB01_DATABASES=app -v "${WORK}/out:/backup" -- now
expect "DATABASES together with MONGO_URI" '[ "${status}" = 64 ]'
backup "${MARIA_JOB[@]}" -e JOB01_MYSQL_TLS=enable -v "${WORK}/out:/backup" -- now
expect "switch that is neither TRUE nor FALSE" '[ "${status}" = 64 ]'
backup "${MARIA_JOB[@]}" -e JOB01_ENCRYPTION_PASSPHRASE=x -v "${WORK}/out:/backup" -- now
expect "encryption key without ENCRYPTION" '[ "${status}" = 64 ]'
backup "${MARIA_JOB[@]}" -e JOB02_HOST=h -v "${WORK}/out:/backup" -- now
expect "settings of a job that has no type" '[ "${status}" = 64 ]'
backup "${MARIA_JOB[@]}" -- now
expect "backup directory that is not writable" '[ "${status}" = 64 ] && grep -q "not writable by user 10000" "${WORK}/log"'
backup "${MARIA_JOB[@]}" -v "${WORK}/out:/backup" -- now 7
expect "job number that does not exist" '[ "${status}" = 64 ]'
expect "nothing was stored by any of them" '[ -z "$(ls -A "${WORK}/out")" ]'

section "Encryption"
new_dir out ; new_dir keys
in_image 'export GNUPGHOME=/work/keys/home; mkdir -m 700 $GNUPGHOME; gpg --batch --quiet --passphrase "" --quick-generate-key test@example.invalid default default never 2> /dev/null; gpg --armor --export test@example.invalid > /work/keys/public.asc; chmod 644 /work/keys/public.asc; echo "not a key" > /work/keys/broken.asc; chmod 644 /work/keys/broken.asc'
printf '%s\n' "${PGSQL_PASSWORD}" > "${WORK}/keys/password" ; chmod 644 "${WORK}/keys/password"
backup "${PGSQL_JOB[@]}" -e JOB01_PASSWORD= -e JOB01_PASSWORD_FILE=/keys/password -e JOB01_ENCRYPTION=PUBLIC_KEY \
    -e JOB01_ENCRYPTION_PUBLIC_KEY_PATH=/keys/public.asc -v "${WORK}/keys:/keys:ro" -v "${WORK}/out:/backup" -- now
expect "public key: backup succeeds with the password from a file" '[ "${status}" = 0 ] && ls "${WORK}"/out/*.zst.gpg'
expect "public key: the private key decrypts it" 'in_image "GNUPGHOME=/work/keys/home gpg --batch --quiet -d /work/out/*.gpg 2> /dev/null | zstd -dc" | grep -q pgsql-row'
new_dir out
backup "${PGSQL_JOB[@]}" -e JOB01_ENCRYPTION=PASSPHRASE -e 'JOB01_ENCRYPTION_PASSPHRASE=s3cr et"x' -v "${WORK}/out:/backup" -- now
expect "passphrase: the passphrase decrypts it" 'in_image "export GNUPGHOME=/tmp/g; mkdir -m 700 /tmp/g; printf %s \"s3cr et\\\"x\" | gpg --batch --quiet --pinentry-mode loopback --passphrase-fd 0 -d /work/out/*.gpg 2> /dev/null | zstd -dc" | grep -q pgsql-row'
new_dir out
backup "${PGSQL_JOB[@]}" -e JOB01_ENCRYPTION=PUBLIC_KEY -e JOB01_ENCRYPTION_PUBLIC_KEY_PATH=/keys/broken.asc \
    -v "${WORK}/keys:/keys:ro" -v "${WORK}/out:/backup" -- now
expect "broken key: the job fails and nothing is stored" '[ "${status}" = 1 ] && [ -z "$(ls -A "${WORK}/out")" ]'

section "A database name is never read as an option"
new_dir out
pgsql -c 'create database "--file=/backup/pwned"'
backup "${PGSQL_JOB[@]}" -e JOB01_DATABASES=ALL -e JOB01_CHECKSUM=NONE -v "${WORK}/out:/backup" -- now
expect "the name is refused and the job fails" '[ "${status}" = 1 ] && grep -q "refusing database name" "${WORK}/log"'
expect "no file was written through it" '! ls "${WORK}/out" | grep -q pwned'
expect "the other databases were still stored" 'ls "${WORK}"/out/job01_pgsql_app_*'
pgsql -c 'drop database "--file=/backup/pwned"'

section "S3"
backup "${S3_STORAGE[@]}" "${MARIA_JOB[@]}" -- now
expect "upload succeeds" '[ "${status}" = 0 ]'
expect "the object holds the data" 's3 "cp s3://backup-test/daily/\$(aws --endpoint-url http://'"${ID}"'-s3:9090 s3 ls s3://backup-test/daily/ | grep -o \"job01.*zst\$\") -" | in_image "zstd -dc" | grep -q maria-row'
s3 "cp /etc/hostname s3://backup-test/daily/job01_mariadb_app_${ID}-maria_other_20200101-000000.sql.zst" > /dev/null
first=$(s3 'ls s3://backup-test/daily/' | grep -o 'job01_mariadb_app_[^ ]*[0-9]\.sql\.zst$' | grep -v other)
sleep 61
backup "${S3_STORAGE[@]}" "${MARIA_JOB[@]}" -e JOB01_RETENTION_MINUTES=1 -e JOB01_CHECKSUM=NONE \
    -e 'JOB01_S3_UPLOAD_EXTRA_ARGS=--storage-class STANDARD' -- now
listing=$(s3 'ls s3://backup-test/daily/')
expect "retention removes the expired object" '[ "${status}" = 0 ] && ! grep -q "${first}" <<< "${listing}"'
expect "an object of a similarly named job survives" 'grep -q "_other_20200101-000000" <<< "${listing}"'
backup "${S3_STORAGE[@]}" "${MARIA_JOB[@]}" -e JOB01_S3_BUCKET=no-such-bucket -- now
expect "a failed upload fails the job" '[ "${status}" = 1 ]'

section "Commands"
new_dir out
backup -- help
expect "help lists the commands and every setting" '[ "${status}" = 0 ] && grep -q "status \[--json\]" "${WORK}/log" && grep -q RETENTION_MINUTES "${WORK}/log"'
backup "${ALL_JOBS[@]}" -v "${WORK}/out:/backup" -- check
expect "check passes, describes each job and stores nothing" '[ "${status}" = 0 ] && [ "$(grep -c "^JOB0" "${WORK}/log")" = 6 ] && [ -z "$(ls -A "${WORK}/out")" ]'
expect "check prints no secret" '! grep -qF -e "${MARIA_PASSWORD}" -e redispw "${WORK}/log"'
backup -- frobnicate
expect "unknown command is a usage error" '[ "${status}" = 64 ]'

section "Schedule, status and stop"
docker volume create "${ID}-tmp" > /dev/null
docker run --rm -u 0 -v "${ID}-tmp:/tmp" --entrypoint chmod "${IMAGE}" 1777 /tmp
docker run -d --name "${ID}-run" --network "${ID}" --read-only -v "${ID}-tmp:/tmp" --cap-drop ALL -v "${WORK}/out:/backup" \
    -e JOB01_TYPE=redis -e JOB01_HOST="${ID}-redis" -e JOB01_PASSWORD=redispw -e JOB01_SCHEDULE_INTERVAL_MINUTES=1 \
    -e JOB02_TYPE=redis -e JOB02_HOST=no-such-host -e JOB02_SCHEDULE_START=+08 "${IMAGE}" > /dev/null
sleep 2
expect "a work directory exists while a dump runs" '[ "$(docker exec "${ID}-run" sh -c "ls /tmp/backup | grep -c job")" = 1 ]'
expect "no password is in a process argument" '! docker top "${ID}-run" -o args | grep -q redispw'
expect "a second run of the same job is refused" '! docker exec "${ID}-run" backup now 01 2> "${WORK}/log" && grep -q "already running" "${WORK}/log"'
sleep 10
docker exec "${ID}-run" backup status --json > "${WORK}/status.json"
expect "status --json is valid JSON" 'in_image "python3 -m json.tool /work/status.json"'
expect "status reports the finished job and its file" 'grep -q "\"job\":\"01\".*\"result\":\"ok\".*\"name\":\"job01_redis_all" "${WORK}/status.json"'
expect "status reports a job that has not run yet" 'grep -q "\"job\":\"02\".*\"result\":\"never\".*\"next_run\":\"20" "${WORK}/status.json"'
expect "health passes after a good run" 'docker exec "${ID}-run" backup health'
docker exec "${ID}-run" backup now 02 > /dev/null 2>&1
expect "health fails after a failed run" '! docker exec "${ID}-run" backup health'
expect "status shows the error to a person" 'docker exec "${ID}-run" backup status | grep -q "error: JOB02"'
docker exec "${ID}-run" backup status --json > "${WORK}/status.json"
expect "status --json with an error is valid JSON" 'in_image "python3 -m json.tool /work/status.json" && grep -q "\"result\":\"failed\".*\"error\":\"JOB02" "${WORK}/status.json"'
expect "status rejects an unknown option" '! docker exec "${ID}-run" backup status --bogus'
sleep 60
expect "the job runs again after its interval" '[ "$(docker logs "${ID}-run" 2>&1 | grep -c "JOB01: backup finished")" -ge 2 ]'
sleep 2
started=$(date +%s)
docker stop -t 20 "${ID}-run" > /dev/null
expect "stop is handled within five seconds" '[ $(( $(date +%s) - started )) -le 5 ] && [ "$(docker inspect "${ID}-run" --format "{{.State.ExitCode}}")" = 0 ]'
expect "no work directory is left behind" '[ "$(docker run --rm -v "${ID}-tmp:/tmp" --entrypoint sh "${IMAGE}" -c "ls /tmp/backup | grep -c job")" = 0 ]'

printf '\n%s passed, %s failed\n' "${passed}" "${failed}"
[ "${failed}" = 0 ]
