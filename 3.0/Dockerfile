# syntax=docker/dockerfile:1

ARG BASE_IMAGE=nethost/debian:13-slim

FROM ${BASE_IMAGE} AS build

ARG TARGETARCH
ARG POSTGRES_CLIENT_VERSION=19
ARG MONGO_TOOLS_VERSION=100.20.1
ARG MONGO_TOOLS_SHA256_AMD64=20f43dcaa37f5a4841ac5a91da685a488a5ebbd81113c018e25a6b544cc350ea
ARG MONGO_TOOLS_SHA256_ARM64=7644e12e351bceea542921e60769e3ed658fc770dc09eed07bc5cc2a1ca2ca41

RUN set -eux; \
    export DEBIAN_FRONTEND=noninteractive; \
    apt-get update; \
    apt-get install -y --no-install-recommends ca-certificates curl postgresql-common; \
    \
    # The PostgreSQL project's own repository carries clients newer than Debian's,
    # and a newer pg_dump can still dump older servers. Its signing key ships in
    # Debian's postgresql-common package, so it is trusted through Debian's archive.
    echo "deb [signed-by=/usr/share/postgresql-common/pgdg/apt.postgresql.org.asc] https://apt.postgresql.org/pub/repos/apt trixie-pgdg main" \
        > /etc/apt/sources.list.d/pgdg.list; \
    apt-get update; \
    apt-get install -y --no-install-recommends \
        awscli \
        bzip2 \
        gpg \
        gpg-agent \
        libgssapi-krb5-2 \
        mariadb-client \
        "postgresql-client-${POSTGRES_CLIENT_VERSION}" \
        redis-tools \
        sqlite3 \
        tzdata \
        xz-utils \
        zstd; \
    \
    # MongoDB publishes no Debian arm64 packages, so both architectures use the
    # official tools archive, pinned by checksum.
    case "${TARGETARCH}" in \
        amd64) mongo_arch=x86_64; mongo_sha256="${MONGO_TOOLS_SHA256_AMD64}" ;; \
        arm64) mongo_arch=arm64;  mongo_sha256="${MONGO_TOOLS_SHA256_ARM64}" ;; \
        *) echo "unsupported architecture: ${TARGETARCH}" >&2; exit 1 ;; \
    esac; \
    mongo_name="mongodb-database-tools-ubuntu2404-${mongo_arch}-${MONGO_TOOLS_VERSION}"; \
    curl -fsSL -o /tmp/mongo-tools.tgz "https://fastdl.mongodb.org/tools/db/${mongo_name}.tgz"; \
    echo "${mongo_sha256}  /tmp/mongo-tools.tgz" | sha256sum -c -; \
    tar -xzf /tmp/mongo-tools.tgz -C /usr/local/bin --strip-components=2 \
        "${mongo_name}/bin/mongodump" "${mongo_name}/bin/mongorestore"; \
    \
    # Compilers and download tools have no place in the running image
    apt-get purge -y build-essential curl; \
    apt-get autoremove --purge -y; \
    rm -rf /var/lib/apt/lists/* /var/cache/apt/* /var/log/* /tmp/*; \
    \
    # Nothing in this image needs to gain privileges
    find / -xdev -type f -perm /6000 -exec chmod a-s {} +; \
    \
    groupadd --gid 10000 dbbackup; \
    useradd --uid 10000 --gid 10000 --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin dbbackup; \
    install -d -o 10000 -g 10000 -m 700 /backup

COPY --chmod=755 backup /usr/local/bin/backup

# One flat layer, so the files purged above are not carried in the image
FROM scratch AS latest

LABEL maintainer="Billgo (https://billgo.me)"

COPY --from=build / /

USER 10000:10000

ENTRYPOINT ["/usr/bin/tini", "--", "/usr/local/bin/backup"]

HEALTHCHECK --interval=5m --timeout=10s --start-period=1m CMD ["/usr/local/bin/backup", "health"]
