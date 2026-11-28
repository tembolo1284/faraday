#!/usr/bin/env bash

set -Eeuo pipefail

# ============================================================
# Faraday application source bootstrap
# ============================================================

ROOT_DIR="$(
    cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." &&
    pwd
)"
readonly ROOT_DIR

readonly VERSIONS_FILE="${ROOT_DIR}/versions.env"
readonly SOURCES_DIR="${ROOT_DIR}/sources"

log() {
    printf '[faraday:bootstrap] %s\n' "$*"
}

die() {
    printf '[faraday:bootstrap] ERROR: %s\n' "$*" >&2
    exit 1
}

require_command() {
    command -v "$1" >/dev/null 2>&1 ||
        die "Required command not found: $1"
}

validate_revision() {
    local name="$1"
    local revision="$2"

    [[ "${revision}" =~ ^[0-9a-fA-F]{40}$ ]] ||
        die "${name} revision must be a full 40-character Git commit hash"
}

checkout_repository() {
    local name="$1"
    local repository="$2"
    local revision="$3"

    local destination="${SOURCES_DIR}/${name}"
    local actual_revision
    local actual_remote

    log "Preparing ${name}"
    log "Repository: ${repository}"
    log "Revision:   ${revision}"

    if [[ ! -e "${destination}" ]]; then
        log "Cloning ${name}"

        git clone \
            "${repository}" \
            "${destination}"
    fi

    [[ -d "${destination}/.git" ]] ||
        die "${destination} is not a Git checkout"

    actual_remote="$(
        git -C "${destination}" remote get-url origin
    )"

    [[ "${actual_remote}" == "${repository}" ]] ||
        die "Unexpected origin for ${name}: ${actual_remote}"

    if [[ -n "$(
        git -C "${destination}" status \
            --porcelain \
            --untracked-files=all
    )" ]]; then
        die "${name} contains uncommitted changes"
    fi

    if ! git -C "${destination}" cat-file \
        -e "${revision}^{commit}" 2>/dev/null; then

        log "Fetching revision for ${name}"

        git -C "${destination}" fetch \
            --no-tags \
            origin \
            "${revision}"
    fi

    log "Checking out ${name}"

    git -C "${destination}" checkout \
        --detach \
        "${revision}"

    actual_revision="$(
        git -C "${destination}" rev-parse HEAD
    )"

    [[ "${actual_revision}" == "${revision,,}" ]] ||
        die "${name} revision verification failed"

    [[ -f "${destination}/Dockerfile" ]] ||
        die "${name} does not contain a Dockerfile"

    log "${name} ready at ${actual_revision}"
}

main() {
    require_command git

    [[ -f "${VERSIONS_FILE}" ]] ||
        die "Missing version manifest: ${VERSIONS_FILE}"

    # shellcheck source=/dev/null
    source "${VERSIONS_FILE}"

    : "${PLANCK_REPOSITORY:?PLANCK_REPOSITORY is required}"
    : "${MAXWELL_REPOSITORY:?MAXWELL_REPOSITORY is required}"

    validate_revision "Planck" "${PLANCK_REVISION:-}"
    validate_revision "Maxwell" "${MAXWELL_REVISION:-}"

    mkdir -p "${SOURCES_DIR}"

    checkout_repository \
        "planck" \
        "${PLANCK_REPOSITORY}" \
        "${PLANCK_REVISION}"

    checkout_repository \
        "maxwell" \
        "${MAXWELL_REPOSITORY}" \
        "${MAXWELL_REVISION}"

    log "Application bootstrap completed successfully"
}

main "$@"
