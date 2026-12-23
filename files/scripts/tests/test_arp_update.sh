#!/bin/bash

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT="${SCRIPT_DIR}/arp_update"
SOURCE_SCRIPT="$(mktemp)"
MISMATCH_LOOP_SCRIPT="$(mktemp)"
DB_CALL_LOG="$(mktemp)"
DB_KEY_LOG="$(mktemp)"
LOGGER_LOG="$(mktemp)"
PROBE_PID="$(mktemp)"
MARKER_FILE="/tmp/arp-update-test-marker"
rm -f "$MARKER_FILE"
trap 'rm -f "${SOURCE_SCRIPT}" "${MISMATCH_LOOP_SCRIPT}" "${DB_CALL_LOG}" "${DB_KEY_LOG}" "${LOGGER_LOG}" "${PROBE_PID}" "${MARKER_FILE}"' EXIT

# Load only the helper functions; the remainder of arp_update is an infinite loop.
sed '/^while \/bin\/true; do$/,$d' "$SCRIPT" > "$SOURCE_SCRIPT"
sed -n '/^  for neigh in \$KERNEL_NEIGH; do$/,/^  done$/p' "$SCRIPT" > "$MISMATCH_LOOP_SCRIPT"
# shellcheck source=/dev/null
source "$SOURCE_SCRIPT"

assert_eq() {
    local description="$1"
    local expected="$2"
    local actual="$3"
    if [[ "$expected" != "$actual" ]]; then
        echo "FAIL: ${description}: expected '${expected}', got '${actual}'" >&2
        exit 1
    fi
}

logger() {
    printf '%s\n' "$*" >> "$LOGGER_LOG"
}

timeout() {
    TIMEOUT_ARGS=("${@:1:3}")
    PROBE_ARGS=("${@:4}")
}

sonic-db-cli() {
    printf '%s\n' "$*" > "$DB_CALL_LOG"
    printf '%s\n' "$4" > "$DB_KEY_LOG"
    printf '%s' "${SONIC_DB_RESPONSE:-}"
}

ip() {
    IP_ARGS=("$@")
}

TIMEOUT_ARGS=()
run_ipv6_multicast_ping 0.2 "Ethernet 0"
assert_eq "multicast timeout" "--foreground --kill-after=1 0.2" "${TIMEOUT_ARGS[*]}"
assert_eq "multicast interface remains one argument" "Ethernet 0" "${PROBE_ARGS[2]}"

run_ipv6_multicast_ping 1 'Ethernet 0; touch /tmp/arp-update-test-marker'
assert_eq "VLAN multicast timeout" "--foreground --kill-after=1 1" "${TIMEOUT_ARGS[*]}"
assert_eq "multicast command preserves an untrusted interface" \
    'Ethernet 0; touch /tmp/arp-update-test-marker' "${PROBE_ARGS[2]}"

run_arping_with_retry 'Ethernet 0; touch /tmp/arp-update-test-marker' '192.0.2.1; touch /tmp/arp-update-test-marker'
assert_eq "arping timeout" "--foreground --kill-after=1 5" "${TIMEOUT_ARGS[*]}"
assert_eq "arping probe" "arping" "${PROBE_ARGS[0]}"
assert_eq "arping preserves the interface argument" \
    'Ethernet 0; touch /tmp/arp-update-test-marker' "${PROBE_ARGS[7]}"
assert_eq "arping preserves the address argument" \
    '192.0.2.1; touch /tmp/arp-update-test-marker' "${PROBE_ARGS[8]}"

run_ndisc6_with_retry 'Ethernet 0; touch /tmp/arp-update-test-marker' '2001:db8::1; touch /tmp/arp-update-test-marker'
assert_eq "ndisc6 timeout" "--foreground --kill-after=1 5" "${TIMEOUT_ARGS[*]}"
assert_eq "ndisc6 probe" "ndisc6" "${PROBE_ARGS[0]}"
assert_eq "ndisc6 preserves the address argument" \
    '2001:db8::1; touch /tmp/arp-update-test-marker' "${PROBE_ARGS[5]}"
assert_eq "ndisc6 preserves the interface argument" \
    'Ethernet 0; touch /tmp/arp-update-test-marker' "${PROBE_ARGS[6]}"

(
    unset -f timeout
    start=$SECONDS
    # shellcheck disable=SC2016  # The child shell must record its own PID.
    if run_with_retry_cmd "stalled probe" 1 bash -c \
        'trap "" TERM; echo "$$" > "$1"; exec sleep 10' _ "$PROBE_PID"; then
        echo "FAIL: stalled probe reported success" >&2
        exit 1
    fi
    if [[ ! -s "$PROBE_PID" || -e /proc/$(<"$PROBE_PID") || $((SECONDS - start)) -ge 10 ]]; then
        echo "FAIL: stalled probe was not terminated and reaped before its natural exit" >&2
        exit 1
    fi
)

IP_ARGS=()
flush_unsynced_neighbors "Vlan1000" "2001:db8::1 dev Vlan1000 FAILED"
assert_eq "APPL_DB neighbor lookup" \
    "-s APPL_DB hget NEIGH_TABLE:Vlan1000:2001:db8::1 neigh" "$(<"$DB_CALL_LOG")"
assert_eq "flush address remains one argument" "2001:db8::1" "${IP_ARGS[2]}"

IP_ARGS=()
flush_unsynced_neighbors \
    'Vlan1000;touch' \
    '2001:db8::1;touch dev Vlan1000 FAILED'
assert_eq "DB key preserves an untrusted VLAN argument" \
    'NEIGH_TABLE:Vlan1000;touch:2001:db8::1;touch' \
    "$(<"$DB_KEY_LOG")"
assert_eq "flush preserves an untrusted address argument" \
    '2001:db8::1;touch' "${IP_ARGS[2]}"

IP_ARGS=()
replace_failed_neighbors "2001:db8::2 dev Vlan1000 FAILED"
assert_eq "replace address remains one argument" "2001:db8::2" "${IP_ARGS[2]}"
assert_eq "replace interface remains one argument" "Vlan1000" "${IP_ARGS[4]}"

IP_ARGS=()
TIMEOUT_ARGS=()
SONIC_DB_RESPONSE="02:00:00:00:00:02"
SUBTYPE="dualtor"
KERNEL_NEIGH="169.254.1.1,Vlan1000,02:00:00:00:00:01"
: > "$DB_CALL_LOG"
: > "$LOGGER_LOG"
# shellcheck source=/dev/null
source "$MISMATCH_LOOP_SCRIPT"
assert_eq "DualToR IPv4 link-local neighbor skips APPL_DB lookup" "" "$(<"$DB_CALL_LOG")"
assert_eq "DualToR IPv4 link-local neighbor is not flushed" "0" "${#IP_ARGS[@]}"
assert_eq "DualToR IPv4 link-local mismatch is not logged" "" "$(<"$LOGGER_LOG")"

IP_ARGS=()
TIMEOUT_ARGS=()
SUBTYPE=""
: > "$LOGGER_LOG"
# shellcheck source=/dev/null
source "$MISMATCH_LOOP_SCRIPT"
assert_eq "non-DualToR IPv4 link-local neighbor is flushed" "169.254.1.1" "${IP_ARGS[2]}"
assert_eq "mismatch probe timeout" "--foreground --kill-after=1 0.2" "${TIMEOUT_ARGS[*]}"
assert_eq "non-DualToR IPv4 link-local mismatch is logged" \
    "-p warning MAC mismatch for 169.254.1.1 on Vlan1000 - kernel: 02:00:00:00:00:01, APPL_DB: 02:00:00:00:00:02" \
    "$(<"$LOGGER_LOG")"

ip() {
    printf '%s\n' \
        "192.0.2.10 dev Vlan1000 lladdr 02:00:00:00:00:10 REACHABLE" \
        "192.0.2.11 dev Vlan1000 lladdr 02:00:00:00:00:11 STALE" \
        "192.0.2.12 dev Vlan1000 lladdr 02:00:00:00:00:12 extern_learn NOARP" \
        "192.0.2.13 dev Vlan2000 lladdr 02:00:00:00:00:13 REACHABLE" \
        "fe80::1 dev Vlan1000 lladdr 02:00:00:00:00:14 router REACHABLE"
}

assert_eq "VLAN neighbors to refresh leave out NOARP entries" \
    $'192.0.2.10 Vlan1000\n192.0.2.11 Vlan1000' \
    "$(vlan_neighbors_to_refresh -4 Vlan1000)"

[[ ! -e "$MARKER_FILE" ]]

echo "arp_update helper tests passed"
