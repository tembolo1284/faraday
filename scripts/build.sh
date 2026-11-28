#!/usr/bin/env bash

set -Eeuo pipefail

# ============================================================
# Faraday application image builder
# ============================================================

ROOT_DIR="$(
    cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." &&
    pwd
)"
readonly ROOT_DIR

readonly VERSIONS_FILE="${ROOT_DIR}/versions.env"
readonly SOURCES_DIR="${ROOT_DIR}/sources"

log() {
    printf '[faraday:build] %s\n' "$*"
}

die() {
    printf '[faraday:build] ERROR: %s\n' "$*" >&2
    exit 1
}

require_command() {
    command -v "$1" >/dev/null 2>&1 ||
        die "Required command not found: $1"
}

build_image() {
    local name="$1"
    local repository="$2"
    local revision="$3"
    local image="$4"

    local source_dir="${SOURCES_DIR}/${name}"
    local actual_revision
    local image_id

    [[ "${revision}" =~ ^[0-9a-fA-F]{40}$ ]] ||
        die "Invalid revision for ${name}"

    [[ -d "${source_dir}/.git" ]] ||
        die "Missing ${name} checkout; run scripts/bootstrap.sh"

    [[ -f "${source_dir}/Dockerfile" ]] ||
        die "Missing Dockerfile for ${name}"

    actual_revision="$(
        git -C "${source_dir}" rev-parse HEAD
    )"

    [[ "${actual_revision}" == "${revision,,}" ]] ||
        die "Unexpected revision for ${name}"

    if [[ -n "$(
        git -C "${source_dir}" status \
            --porcelain \
            --untracked-files=all
    )" ]]; then
        die "${name} contains uncommitted changes"
    fi

    log "Building ${image}"
    log "Source:   ${source_dir}"
    log "Revision: ${actual_revision}"
    log "Platform: ${TARGET_PLATFORM}"

    docker build \
        --platform "${TARGET_PLATFORM}" \
        --label "org.opencontainers.image.title=${name}" \
        --label "org.opencontainers.image.source=${repository}" \
        --label "org.opencontainers.image.revision=${actual_revision}" \
        --tag "${image}" \
        --file "${source_dir}/Dockerfile" \
        "${source_dir}"

    image_id="$(
        docker image inspect \
            --format '{{.Id}}' \
            "${image}"
    )"

    log "Built ${image}"
    log "Image ID: ${image_id}"
}

main() {
    require_command git
    require_command docker

    docker info >/dev/null 2>&1 ||
        die "Docker daemon is unavailable"

    [[ -f "${VERSIONS_FILE}" ]] ||
        die "Missing version manifest: ${VERSIONS_FILE}"

    # shellcheck source=/dev/null
    source "${VERSIONS_FILE}"

    : "${PLANCK_REPOSITORY:?PLANCK_REPOSITORY is required}"
    : "${MAXWELL_REPOSITORY:?MAXWELL_REPOSITORY is required}"

    : "${PLANCK_REVISION:?PLANCK_REVISION is required}"
    : "${MAXWELL_REVISION:?MAXWELL_REVISION is required}"

    : "${PLANCK_IMAGE:?PLANCK_IMAGE is required}"
    : "${MAXWELL_IMAGE:?MAXWELL_IMAGE is required}"

    : "${TARGET_PLATFORM:?TARGET_PLATFORM is required}"

    build_image \
        "planck" \
        "${PLANCK_REPOSITORY}" \
        "${PLANCK_REVISION}" \
        "${PLANCK_IMAGE}"

    build_image \
        "maxwell" \
        "${MAXWELL_REPOSITORY}" \
        "${MAXWELL_REVISION}" \
        "${MAXWELL_IMAGE}"

    log "All application images built successfully"

    docker image ls "${PLANCK_IMAGE}"
    docker image ls "${MAXWELL_IMAGE}"
}

main "$@"
