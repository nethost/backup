#!/usr/bin/env bash
#
# Builds the image for linux/amd64 and linux/arm64 and pushes it to Docker Hub,
# GitHub Container Registry and Aliyun Container Registry.
#
#   ./build.sh                 build and push 3.0 everywhere
#   TAG=3.1 ./build.sh         push another tag
#   REGISTRIES=docker.io ./build.sh   push to some registries only
#   DRY_RUN=1 ./build.sh       print the commands, push nothing
#
# Log in to each registry with "docker login" first.
#
# Docker Hub and ghcr get one OCI image index with build provenance. Aliyun
# rejects both OCI indexes and attestation manifests, so it gets the same layers
# from the build cache under Docker v2 media types. Its digest therefore differs
# from the other two, while the image content is the same.

set -euo pipefail
cd "$(dirname "$0")"

TAG=${TAG:-3.0}
PLATFORMS=${PLATFORMS:-linux/amd64,linux/arm64}
REGISTRIES=${REGISTRIES:-"docker.io ghcr.io registry.cn-shanghai.aliyuncs.com"}
REPOSITORY=nethost/backup
RETRIES=5

run() {
    printf '+ %s\n' "$*"
    if [ -z "${DRY_RUN:-}" ] ; then "$@" ; fi
}

## Aliyun's token service times out often, so its push is retried
retry() {
    local attempt
    for attempt in $(seq 1 "${RETRIES}") ; do
        if run "$@" ; then return 0 ; fi
        if [ "${attempt}" -lt "${RETRIES}" ] ; then
            echo "Attempt ${attempt} of ${RETRIES} failed. Retrying in 15 seconds" >&2
            sleep 15
        fi
    done
    echo "Giving up after ${RETRIES} attempts" >&2
    return 1
}

oci_tags=()
aliyun=""
for registry in ${REGISTRIES} ; do
    case "${registry}" in
        docker.io | ghcr.io ) oci_tags+=(--tag "${registry}/${REPOSITORY}:${TAG}") ;;
        *.aliyuncs.com )      aliyun="${registry}/${REPOSITORY}:${TAG}" ;;
        * ) echo "Unknown registry '${registry}'. Use docker.io, ghcr.io or registry.cn-shanghai.aliyuncs.com" >&2 ; exit 64 ;;
    esac
done

if [ "${#oci_tags[@]}" -gt 0 ] ; then
    run docker buildx build --platform "${PLATFORMS}" --target latest "${oci_tags[@]}" --push .
fi

if [ -n "${aliyun}" ] ; then
    retry docker buildx build --platform "${PLATFORMS}" --target latest --provenance=false --sbom=false \
        --output "type=image,name=${aliyun},push=true,oci-mediatypes=false" .
fi

echo "Done. Check each registry with: docker buildx imagetools inspect <registry>/${REPOSITORY}:${TAG}"
