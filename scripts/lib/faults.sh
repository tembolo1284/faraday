#!/usr/bin/env bash
#
# Faraday network fault injection library.
#
# Applies selective Linux traffic-control rules inside the
# Planck container network namespace.
#
# Dependencies:
#   docker
#   sudo
#   nsenter
#   tc
#   ip
#
# Shared configuration is provided by lib/common.sh.
# Container helpers are provided by lib/compose.sh.
#
# shellcheck disable=SC2154

FAULT_ACTIVE=0
FAULT_INITIALIZED=0

FAULT_CONTAINER_ID=""
FAULT_NAMESPACE_PID=""
FAULT_INTERFACE=""

FAULT_TARGET_IP=""
FAULT_TARGET_PORT=""

FAULT_PROFILE="none"

# ============================================================
# Namespace execution
# ============================================================

fault_exec() {
    [[ -n "${FAULT_NAMESPACE_PID}" ]] || return 1

    timeout 15s sudo -n nsenter \
        --target "${FAULT_NAMESPACE_PID}" \
        --net \
        -- "$@"
}

fault_tc() {
    fault_exec tc "$@"
}

# ============================================================
# Configuration validation
# ============================================================

fault_validate_ipv4() {
    local address="$1"
    local octet

    local -a octets=()

    [[ "${address}" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] ||
        die "Invalid IPv4 address: ${address}"

    IFS='.' read -r -a octets <<<"${address}"

    for octet in "${octets[@]}"; do
        ((10#${octet} <= 255)) ||
            die "Invalid IPv4 address: ${address}"
    done
}

fault_validate_port() {
    local port="$1"

    require_positive_integer "Fault target port" "${port}"

    ((port <= 65535)) ||
        die "Invalid UDP port: ${port}"
}

# ============================================================
# Event recording
# ============================================================

fault_record() {
    local action="$1"
    local profile="$2"

    printf '%s,%s,%s\n' \
        "$(date -u '+%Y-%m-%dT%H:%M:%S.%NZ')" \
        "${action}" \
        "${profile}" \
        >>"${FAULT_EVENT_LOG}"
}

# ============================================================
# Initialization
# ============================================================

fault_initialize() {
    ((FAULT_INITIALIZED == 0)) ||
        die "Fault injection is already initialized"

    ((STACK_OWNED == 1)) ||
        die "Fault injection requires an owned Compose stack"

    require_command docker
    require_command sudo
    require_command nsenter
    require_command tc
    require_command ip
    require_command timeout

    ensure_running planck

    # Validate sudo credentials before modifying anything.
    sudo -v ||
        die "Unable to obtain network administration privileges"

    FAULT_TARGET_IP="$(
        compose_env MAXWELL_IP 172.28.0.20
    )"

    FAULT_TARGET_PORT="$(
        compose_env MAXWELL_FEED_PORT 9100
    )"

    fault_validate_ipv4 "${FAULT_TARGET_IP}"
    fault_validate_port "${FAULT_TARGET_PORT}"

    FAULT_CONTAINER_ID="$(container_id planck)"

    [[ -n "${FAULT_CONTAINER_ID}" ]] ||
        die "Cannot locate Planck container"

    FAULT_NAMESPACE_PID="$(
        docker inspect \
            --format '{{.State.Pid}}' \
            "${FAULT_CONTAINER_ID}"
    )"

    require_positive_integer \
        "Planck namespace PID" \
        "${FAULT_NAMESPACE_PID}"

    local route

    route="$(
        fault_exec ip -4 route get "${FAULT_TARGET_IP}"
    )" || die "Cannot resolve route inside Planck namespace"

    FAULT_INTERFACE="$(
        awk '
            {
                for (i = 1; i < NF; ++i) {
                    if ($i == "dev") {
                        print $(i + 1)
                        exit
                    }
                }
            }
        ' <<<"${route}"
    )"

    [[ -n "${FAULT_INTERFACE}" ]] ||
        die "Cannot determine market data interface"

    [[ "${FAULT_INTERFACE}" != "lo" ]] ||
        die "Refusing to configure loopback interface"

    FAULT_EVENT_LOG="${ARTIFACT_DIR}/fault-events.csv"
    FAULT_STATS_LOG="${ARTIFACT_DIR}/fault-stats.log"

    printf 'timestamp,action,profile\n' \
        >"${FAULT_EVENT_LOG}"

    : >"${FAULT_STATS_LOG}"

    FAULT_INITIALIZED=1

    log "Fault injection initialized"
    log "Planck container: ${FAULT_CONTAINER_ID}"
    log "Namespace PID: ${FAULT_NAMESPACE_PID}"
    log "Network interface: ${FAULT_INTERFACE}"
    log "Target address: ${FAULT_TARGET_IP}"
    log "Target UDP port: ${FAULT_TARGET_PORT}"

    fault_record initialized none
}

# ============================================================
# Namespace identity verification
# ============================================================

fault_verify_namespace() {
    ((FAULT_INITIALIZED == 1)) || return 1

    local current_id
    local current_pid

    current_id="$(container_id planck)" || return 1

    [[ "${current_id}" == "${FAULT_CONTAINER_ID}" ]] ||
        return 1

    current_pid="$(
        docker inspect \
            --format '{{.State.Pid}}' \
            "${current_id}"
    )" || return 1

    [[ "${current_pid}" == "${FAULT_NAMESPACE_PID}" ]] ||
        return 1

    [[ "${current_pid}" != "0" ]]
}

# ============================================================
# Fault profile definitions
# ============================================================

fault_profile_arguments() {
    local profile="$1"

    FAULT_ARGUMENTS=()

    case "${profile}" in
        light-loss)
            FAULT_ARGUMENTS=(
                loss 0.1%
            )
            ;;

        moderate-loss)
            FAULT_ARGUMENTS=(
                loss 1%
            )
            ;;

        heavy-loss)
            FAULT_ARGUMENTS=(
                loss 5%
            )
            ;;

        duplication)
            FAULT_ARGUMENTS=(
                duplicate 1%
            )
            ;;

        delay)
            FAULT_ARGUMENTS=(
                delay 10ms
            )
            ;;

        jitter)
            FAULT_ARGUMENTS=(
                delay 10ms 2ms
            )
            ;;

        reordering)
            FAULT_ARGUMENTS=(
                delay 10ms
                reorder 5% 50%
            )
            ;;

        combined)
            FAULT_ARGUMENTS=(
                delay 10ms 2ms
                loss 1%
                duplicate 0.5%
                reorder 5% 50%
            )
            ;;

        interruption)
            FAULT_ARGUMENTS=(
                loss 100%
            )
            ;;

        *)
            die "Unknown fault profile: ${profile}"
            ;;
    esac
}

# ============================================================
# Traffic-control statistics
# ============================================================

fault_collect_stats() {
    fault_verify_namespace || return 1

    {
        printf '\n=== %s ===\n' \
            "$(date -u '+%Y-%m-%dT%H:%M:%S.%NZ')"

        printf 'Profile: %s\n' "${FAULT_PROFILE}"

        fault_tc -s qdisc show \
            dev "${FAULT_INTERFACE}" || return 1

        fault_tc -s filter show \
            dev "${FAULT_INTERFACE}" \
            parent 1: || return 1

    } >>"${FAULT_STATS_LOG}" 2>&1
}

fault_show() {
    fault_verify_namespace ||
        die "Planck network namespace is unavailable"

    fault_tc -s qdisc show \
        dev "${FAULT_INTERFACE}"

    fault_tc -s filter show \
        dev "${FAULT_INTERFACE}" \
        parent 1:
}

# ============================================================
# Fault removal
# ============================================================

fault_clear() {
    ((FAULT_ACTIVE == 1)) || return 0

    log "Removing network fault: ${FAULT_PROFILE}"

    if ! fault_verify_namespace; then
        log "Original Planck namespace no longer available"

        fault_record namespace-unavailable "${FAULT_PROFILE}"

        return 1
    fi

    if ! fault_collect_stats; then
        log "WARNING: Unable to collect final fault statistics"
    fi

    if ! fault_tc qdisc del \
        dev "${FAULT_INTERFACE}" \
        root handle 1:; then

        log "WARNING: Unable to remove fault qdisc"

        return 1
    fi

    fault_record removed "${FAULT_PROFILE}"

    FAULT_ACTIVE=0
    FAULT_PROFILE="none"

    log "Network fault removed"
}

# ============================================================
# Selective traffic-control installation
# ============================================================

fault_install_classifier() {
    local current_qdisc

    current_qdisc="$(
        fault_tc qdisc show dev "${FAULT_INTERFACE}"
    )" || die "Cannot inspect existing qdisc"

    # Do not overwrite an existing custom root discipline.
    if ! grep -Eq \
        '^qdisc noqueue 0: root([[:space:]]|$)' \
        <<<"${current_qdisc}"; then

        die "Unexpected root qdisc; refusing to overwrite it"
    fi

    # All ordinary traffic goes to band 1.
    # Only explicitly classified market data goes to band 3.
    fault_tc qdisc add \
        dev "${FAULT_INTERFACE}" \
        root handle 1: prio bands 3 \
        priomap 0 0 0 0 0 0 0 0 \
                0 0 0 0 0 0 0 0 ||
        die "Cannot install root priority qdisc"

    # Record ownership immediately so partial installations
    # can be cleaned up by the caller's exit handler.
    FAULT_ACTIVE=1

    fault_tc qdisc add \
        dev "${FAULT_INTERFACE}" \
        parent 1:3 handle 30: netem \
        limit 10000 \
        "${FAULT_ARGUMENTS[@]}" ||
        return 1

    # Match IPv4 UDP packets addressed to Maxwell's feed port.
    # TCP order entry and unrelated traffic remain in band 1.
    fault_tc filter add \
        dev "${FAULT_INTERFACE}" \
        protocol ip \
        parent 1: \
        prio 10 \
        u32 \
        match ip protocol 17 0xff \
        match ip dst "${FAULT_TARGET_IP}/32" \
        match ip dport "${FAULT_TARGET_PORT}" 0xffff \
        flowid 1:3 ||
        return 1
}

# ============================================================
# Fault application
# ============================================================

fault_apply() {
    local profile="$1"

    fault_verify_namespace ||
        die "Planck network namespace has changed"

    fault_profile_arguments "${profile}"

    if ((FAULT_ACTIVE == 1)); then
        fault_clear ||
            die "Cannot remove previous fault profile"
    fi

    FAULT_PROFILE="${profile}"

    log "Applying network fault: ${profile}"
    log "Netem arguments: ${FAULT_ARGUMENTS[*]}"

    if ! fault_install_classifier; then
        fault_clear || true

        die "Unable to install network fault: ${profile}"
    fi

    fault_record applied "${profile}"

    fault_collect_stats ||
        die "Cannot inspect installed fault configuration"

    log "Network fault active: ${profile}"
}

# ============================================================
# Cleanup
# ============================================================

fault_cleanup() {
    if ((FAULT_ACTIVE == 1)); then
        fault_clear || return 1
    fi

    FAULT_INITIALIZED=0

    FAULT_CONTAINER_ID=""
    FAULT_NAMESPACE_PID=""
    FAULT_INTERFACE=""

    FAULT_TARGET_IP=""
    FAULT_TARGET_PORT=""

    FAULT_PROFILE="none"

    return 0
}
