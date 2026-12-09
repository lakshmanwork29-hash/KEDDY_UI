#!/usr/bin/env bash
# ==============================================================================
# Automotive Ethernet LiDAR Loopback Validation (Safety System) - Auto Detect
#
# Flow:
#   1. Port A is always the Master, the connected partner is always the Slave.
#   2. Detect whether A is cabled to B or to C (B tried first, then C).
#      - Neither detected -> "No port detected" -> FAIL and exit.
#   3. Validate A <-> first detected partner (carrier, ping, iperf3).
#   4. Prompt: "Connect port A and port <the other one>", then validate it.
#   5. Any failing port is printed by name; script exits FAIL.
#
# Usage:
#   sudo -E ./lidar_loopback.sh
#       -> Run Safety LiDAR loopback validation test
#
#   sudo -E ./lidar_loopback.sh --lidar-backup
#       -> Recover all Safety LiDAR interfaces and cleanup namespaces
#
# Port Mapping:
#   A -> enP2s1 (CN2)
#   B -> enP2s2 (CN28)
#   C -> enP2s3 (CN29)
# ==============================================================================
 
source HEADER
 
# ------------------------------------------------------------------------------
# Logging & Validation Configuration
# ------------------------------------------------------------------------------
SCRIPT_NAME=$(basename "$0")
LOG_DIR="${LOG_DIR:-/tmp}"
mkdir -p "$LOG_DIR"
LOGFILE="$LOG_DIR/${SCRIPT_NAME}.log"
 
PORT_A="enP2s1"   # CN2  (always Master)
PORT_B="enP2s2"   # CN28
PORT_C="enP2s3"   # CN29
 
declare -A PORT_LABEL=(
    ["$PORT_A"]="$PORT_A (CN2)"
    ["$PORT_B"]="$PORT_B (CN28)"
    ["$PORT_C"]="$PORT_C (CN29)"
)
 
NS_SERVER="ns1"
NS_CLIENT="ns2"
 
IP_SERVER="192.168.10.2/24"
IP_CLIENT="192.168.10.1/24"
SERVER_IP_ADDR="192.168.10.2"
 
DETECT_TIMEOUT=10      # per-candidate link detection (phase 1)
CARRIER_TIMEOUT=15     # link wait after user connects the second cable
PING_TIMEOUT=30
TEST_DURATION=30
 
FAIL_FLAG=0
FAILED_PORTS=""
DETECTED_IFACE=""
 
echo "" > "$LOGFILE"
echo "$SCRIPT_NAME $(date)" >> "$LOGFILE"
echo "===== SAFETY AUTOMOTIVE LIDAR LOOPBACK VALIDATION (AUTO DETECT) =====" | tee -a "$LOGFILE"
 
# ------------------------------------------------------------------------------
# Root Privilege Check
# ------------------------------------------------------------------------------
if [ "$(id -u)" -ne 0 ]; then
    echo "ERROR: Root privileges required. Run with sudo -E" | tee -a "$LOGFILE"
    echo "$SCRIPT_NAME FAIL @@"
    exit 1
fi
 
# ------------------------------------------------------------------------------
# Helper Functions
# ------------------------------------------------------------------------------
iface_exists_in_namespace() {
    ip netns exec "$1" ip link show "$2" >/dev/null 2>&1
}
 
# Run a command, log its output, print an ERROR line on failure
run_step() {
    local DESC="$1"
    shift
    if ! "$@" >> "$LOGFILE" 2>&1; then
        echo "ERROR: $DESC" | tee -a "$LOGFILE"
        return 1
    fi
    return 0
}
 
# Record a failing port (by name) and set the fail flag
mark_failed() {
    local LABEL="${PORT_LABEL[$1]}"
    case " $FAILED_PORTS " in
        *" $LABEL "*) ;;
        *) FAILED_PORTS="${FAILED_PORTS:+$FAILED_PORTS, }$LABEL" ;;
    esac
    FAIL_FLAG=1
}
 
# wait_carrier <namespace> <iface> <timeout>  -> 0 if carrier=1 within timeout
wait_carrier() {
    local NS="$1" IFACE="$2" TIMEOUT="$3" elapsed=0
    while [ "$(ip netns exec "$NS" cat "/sys/class/net/$IFACE/carrier" 2>/dev/null)" != "1" ]; do
        if [ "$elapsed" -ge "$TIMEOUT" ]; then
            return 1
        fi
        sleep 1
        elapsed=$((elapsed + 1))
    done
    return 0
}
 
# set_phy_mode <namespace> <iface> <forced-master|forced-slave>
set_phy_mode() {
    local NS="$1" IFACE="$2" MODE="$3"
    if ip netns exec "$NS" ethtool -s "$IFACE" master-slave "$MODE" >> "$LOGFILE" 2>&1; then
        echo "PHY Mode       : $MODE applied on ${PORT_LABEL[$IFACE]}" | tee -a "$LOGFILE"
    elif ip netns exec "$NS" ethtool -s "$IFACE" autoneg on >> "$LOGFILE" 2>&1; then
        echo "PHY Mode       : autoneg on fallback applied on ${PORT_LABEL[$IFACE]}" | tee -a "$LOGFILE"
    else
        echo "ERROR: Both $MODE and autoneg configurations failed on ${PORT_LABEL[$IFACE]}" | tee -a "$LOGFILE"
        return 1
    fi
    return 0
}
 
# ------------------------------------------------------------------------------
# Namespace & Interface Restoration Routine
# Stops processes in ns1/ns2, moves all LiDAR interfaces back to the default
# namespace, deletes namespaces, and brings interfaces UP.
# ------------------------------------------------------------------------------
restore_namespaces_and_interfaces() {
    local NS IFACE
 
    for NS in "$NS_SERVER" "$NS_CLIENT"; do
        if ip netns list | awk '{print $1}' | grep -qx "$NS"; then
            ip netns pids "$NS" 2>/dev/null | xargs -r kill -9
            sleep 1
        fi
    done
 
    for IFACE in "$PORT_A" "$PORT_B" "$PORT_C"; do
        for NS in "$NS_SERVER" "$NS_CLIENT"; do
            if ip netns list | awk '{print $1}' | grep -qx "$NS"; then
                if iface_exists_in_namespace "$NS" "$IFACE"; then
                    if ! ip netns exec "$NS" ip link set "$IFACE" netns 1 >> "$LOGFILE" 2>&1; then
                        echo "ERROR: Failed to move ${PORT_LABEL[$IFACE]} from namespace $NS back to default namespace" | tee -a "$LOGFILE"
                        mark_failed "$IFACE"
                    fi
                fi
            fi
        done
 
        if ip link show "$IFACE" >/dev/null 2>&1; then
            if ! ip link set "$IFACE" up >> "$LOGFILE" 2>&1; then
                echo "ERROR: Failed to bring ${PORT_LABEL[$IFACE]} UP after restoration" | tee -a "$LOGFILE"
                mark_failed "$IFACE"
            fi
        else
            echo "ERROR: ${PORT_LABEL[$IFACE]} not present in default namespace during restoration" | tee -a "$LOGFILE"
            mark_failed "$IFACE"
        fi
    done
 
    for NS in "$NS_SERVER" "$NS_CLIENT"; do
        if ip netns list | awk '{print $1}' | grep -qx "$NS"; then
            if ! ip netns del "$NS" >> "$LOGFILE" 2>&1; then
                echo "ERROR: Failed to delete network namespace $NS" | tee -a "$LOGFILE"
                FAIL_FLAG=1
            fi
        fi
    done
}
 
# ------------------------------------------------------------------------------
# Final Result (restores everything, prints result, exits)
# ------------------------------------------------------------------------------
finish() {
    restore_namespaces_and_interfaces
 
    echo "===== FINAL RESULT =====" | tee -a "$LOGFILE"
    if [ "$FAIL_FLAG" -eq 0 ]; then
        echo "$SCRIPT_NAME SUCCESS @@" | tee -a "$LOGFILE"
        sync
        exit 0
    else
        if [ -n "$FAILED_PORTS" ]; then
            echo "FAILED PORT(S): $FAILED_PORTS" | tee -a "$LOGFILE"
        fi
        echo "$SCRIPT_NAME FAIL @@" | tee -a "$LOGFILE"
        sync
        exit 1
    fi
}
 
# ------------------------------------------------------------------------------
# LiDAR Backup / Recovery Mode (--lidar-backup)
# ------------------------------------------------------------------------------
lidar_backup() {
    echo "===== SAFETY LIDAR BACKUP / RECOVERY =====" | tee -a "$LOGFILE"
    restore_namespaces_and_interfaces
 
    local IFACE
    for IFACE in "$PORT_A" "$PORT_B" "$PORT_C"; do
        if ip link show "$IFACE" >/dev/null 2>&1; then
            echo "Recovery Check : PASS (${PORT_LABEL[$IFACE]} restored and UP)" | tee -a "$LOGFILE"
        else
            echo "ERROR: ${PORT_LABEL[$IFACE]} not visible in default namespace after recovery" | tee -a "$LOGFILE"
            mark_failed "$IFACE"
        fi
    done
 
    echo "===== FINAL RESULT =====" | tee -a "$LOGFILE"
    if [ "$FAIL_FLAG" -eq 0 ]; then
        echo "$SCRIPT_NAME SUCCESS @@" | tee -a "$LOGFILE"
        sync
        exit 0
    else
        [ -n "$FAILED_PORTS" ] && echo "FAILED PORT(S): $FAILED_PORTS" | tee -a "$LOGFILE"
        echo "$SCRIPT_NAME FAIL @@" | tee -a "$LOGFILE"
        sync
        exit 1
    fi
}
 
if [ "${1:-}" = "--lidar-backup" ]; then
    lidar_backup
fi
 
# ------------------------------------------------------------------------------
# Interrupt / Signal Handler (Ctrl+C / SIGTERM)
# ------------------------------------------------------------------------------
ctrl_c() {
    echo "" | tee -a "$LOGFILE"
    echo "ERROR: LiDAR loopback test interrupted by user (Ctrl+C)" | tee -a "$LOGFILE"
    FAIL_FLAG=1
    finish
}
trap ctrl_c INT TERM
 
# ------------------------------------------------------------------------------
# setup_pair <master_iface> <slave_iface>
# Creates ns1 (master) and ns2 (slave), moves ports in, assigns IPs, brings
# links up and applies forced-master / forced-slave PHY mode.
# ------------------------------------------------------------------------------
setup_pair() {
    local M="$1" S="$2"
 
    run_step "Failed to create namespace $NS_SERVER" ip netns add "$NS_SERVER" || return 1
    run_step "Failed to create namespace $NS_CLIENT" ip netns add "$NS_CLIENT" || return 1
 
    run_step "Failed to move ${PORT_LABEL[$M]} into $NS_SERVER" ip link set "$M" netns "$NS_SERVER" || return 1
    run_step "Failed to move ${PORT_LABEL[$S]} into $NS_CLIENT" ip link set "$S" netns "$NS_CLIENT" || return 1
 
    run_step "Failed to assign $IP_SERVER to ${PORT_LABEL[$M]}" \
        ip netns exec "$NS_SERVER" ip addr add "$IP_SERVER" dev "$M" || return 1
    run_step "Failed to assign $IP_CLIENT to ${PORT_LABEL[$S]}" \
        ip netns exec "$NS_CLIENT" ip addr add "$IP_CLIENT" dev "$S" || return 1
 
    run_step "Failed to bring up ${PORT_LABEL[$M]}" ip netns exec "$NS_SERVER" ip link set "$M" up || return 1
    run_step "Failed to bring up ${PORT_LABEL[$S]}" ip netns exec "$NS_CLIENT" ip link set "$S" up || return 1
    run_step "Failed to bring up lo in $NS_SERVER" ip netns exec "$NS_SERVER" ip link set lo up || return 1
    run_step "Failed to bring up lo in $NS_CLIENT" ip netns exec "$NS_CLIENT" ip link set lo up || return 1
 
    set_phy_mode "$NS_SERVER" "$M" forced-master || return 1
    set_phy_mode "$NS_CLIENT" "$S" forced-slave || return 1
    return 0
}
 
# ------------------------------------------------------------------------------
# detect_partner
# Tries B then C as the slave against A (master). Leaves the namespaces set up
# for the detected pair and stores the partner in DETECTED_IFACE.
# Returns: 0 = partner found, 1 = nothing detected, 2 = setup error
# ------------------------------------------------------------------------------
detect_partner() {
    local CAND
    for CAND in "$PORT_B" "$PORT_C"; do
        echo "Checking link ${PORT_LABEL[$PORT_A]} <-> ${PORT_LABEL[$CAND]} (Timeout: ${DETECT_TIMEOUT}s)..." | tee -a "$LOGFILE"
 
        if ! setup_pair "$PORT_A" "$CAND"; then
            return 2
        fi
 
        if wait_carrier "$NS_CLIENT" "$CAND" "$DETECT_TIMEOUT"; then
            echo "Port Detected  : ${PORT_LABEL[$PORT_A]} <-> ${PORT_LABEL[$CAND]}" | tee -a "$LOGFILE"
            DETECTED_IFACE="$CAND"
            return 0
        fi
 
        echo "No link on ${PORT_LABEL[$CAND]}" | tee -a "$LOGFILE"
        restore_namespaces_and_interfaces
        if [ "$FAIL_FLAG" -ne 0 ]; then
            return 2
        fi
    done
    return 1
}
 
# ------------------------------------------------------------------------------
# run_pair_test <master_iface> <slave_iface>
# Namespaces must already be set up. Checks carrier, ping and iperf3.
# Marks failing ports by name. Returns 0 on pass, 1 on fail.
# ------------------------------------------------------------------------------
run_pair_test() {
    local M="$1" S="$2" elapsed=0 rc
 
    echo "----- Testing ${PORT_LABEL[$M]} (Master) <-> ${PORT_LABEL[$S]} (Slave) -----" | tee -a "$LOGFILE"
 
    # Carrier on each side
    if ! wait_carrier "$NS_SERVER" "$M" 5; then
        echo "ERROR: No link carrier on ${PORT_LABEL[$M]}" | tee -a "$LOGFILE"
        mark_failed "$M"
        return 1
    fi
    if ! wait_carrier "$NS_CLIENT" "$S" 5; then
        echo "ERROR: No link carrier on ${PORT_LABEL[$S]}" | tee -a "$LOGFILE"
        mark_failed "$S"
        return 1
    fi
    echo "Link Carrier   : UP (${PORT_LABEL[$M]}, ${PORT_LABEL[$S]})" | tee -a "$LOGFILE"
 
    # iperf3 server on master side
    if ! ip netns exec "$NS_SERVER" iperf3 -s -D >> "$LOGFILE" 2>&1; then
        echo "ERROR: Failed to start iperf3 server on ${PORT_LABEL[$M]}" | tee -a "$LOGFILE"
        mark_failed "$M"
        return 1
    fi
    sleep 1
 
    # Ping reachability
    echo "Verifying route to $SERVER_IP_ADDR (Timeout: ${PING_TIMEOUT}s)..." | tee -a "$LOGFILE"
    until ip netns exec "$NS_CLIENT" ping -c 1 -W 1 "$SERVER_IP_ADDR" >/dev/null 2>&1; do
        if [ "$elapsed" -ge "$PING_TIMEOUT" ]; then
            echo "ERROR: Ping failed between ${PORT_LABEL[$M]} and ${PORT_LABEL[$S]}" | tee -a "$LOGFILE"
            mark_failed "$M"
            mark_failed "$S"
            return 1
        fi
        sleep 1
        elapsed=$((elapsed + 1))
    done
    echo "Peer Reachable : PASS ($SERVER_IP_ADDR)" | tee -a "$LOGFILE"
 
    # Throughput
    echo "Running iperf3 throughput test for ${TEST_DURATION}s..." | tee -a "$LOGFILE"
    ip netns exec "$NS_CLIENT" iperf3 -c "$SERVER_IP_ADDR" -t "$TEST_DURATION" -i 1 2>&1 | tee -a "$LOGFILE"
    rc=${PIPESTATUS[0]}
    if [ "$rc" -ne 0 ]; then
        echo "ERROR: iperf3 failed between ${PORT_LABEL[$M]} and ${PORT_LABEL[$S]} (exit code $rc)" | tee -a "$LOGFILE"
        mark_failed "$M"
        mark_failed "$S"
        return 1
    fi
 
    echo "Pair Result    : PASS (${PORT_LABEL[$M]} <-> ${PORT_LABEL[$S]})" | tee -a "$LOGFILE"
    return 0
}
 
# ==============================================================================
# MAIN
# ==============================================================================
echo "=================================================================="
echo "      Safety Automotive LiDAR Loopback Test (Auto Detect)"
echo "=================================================================="
echo "  Port A : ${PORT_LABEL[$PORT_A]}  (Master)"
echo "  Port B : ${PORT_LABEL[$PORT_B]}"
echo "  Port C : ${PORT_LABEL[$PORT_C]}"
echo "=================================================================="
echo "Connect port A to port B or port C, then the script will detect it."
echo ""
 
# Verify all ports exist before starting; clear any stale namespaces
restore_namespaces_and_interfaces
if [ "$FAIL_FLAG" -ne 0 ]; then
    echo "ERROR: Initial interface check failed" | tee -a "$LOGFILE"
    finish
fi
 
# ------------------------------------------------------------------------------
# PHASE 1: detect which partner is connected to A, then validate it
# ------------------------------------------------------------------------------
detect_partner
RC=$?
 
if [ "$RC" -eq 2 ]; then
    echo "ERROR: Failed to configure ports during detection" | tee -a "$LOGFILE"
    FAIL_FLAG=1
    finish
elif [ "$RC" -eq 1 ]; then
    echo "ERROR: No port detected. ${PORT_LABEL[$PORT_A]} is not connected to ${PORT_LABEL[$PORT_B]} or ${PORT_LABEL[$PORT_C]}" | tee -a "$LOGFILE"
    FAIL_FLAG=1
    finish
fi
 
FIRST_PARTNER="$DETECTED_IFACE"
if [ "$FIRST_PARTNER" = "$PORT_B" ]; then
    SECOND_PARTNER="$PORT_C"
else
    SECOND_PARTNER="$PORT_B"
fi
 
echo "===== TEST 1: ${PORT_LABEL[$PORT_A]} <-> ${PORT_LABEL[$FIRST_PARTNER]} =====" | tee -a "$LOGFILE"
run_pair_test "$PORT_A" "$FIRST_PARTNER"
 
restore_namespaces_and_interfaces
 
if [ "$FAIL_FLAG" -ne 0 ]; then
    finish
fi
 
# ------------------------------------------------------------------------------
# PHASE 2: prompt for the remaining port, detect it, then validate it
# ------------------------------------------------------------------------------
echo "" | tee -a "$LOGFILE"
echo "==================================================================" | tee -a "$LOGFILE"
echo " Test 1 PASS. Now CONNECT port ${PORT_LABEL[$PORT_A]}" | tee -a "$LOGFILE"
echo " and port ${PORT_LABEL[$SECOND_PARTNER]}" | tee -a "$LOGFILE"
echo "==================================================================" | tee -a "$LOGFILE"
read -rp "Press Enter once the cable is connected... " _
 
echo "===== TEST 2: ${PORT_LABEL[$PORT_A]} <-> ${PORT_LABEL[$SECOND_PARTNER]} =====" | tee -a "$LOGFILE"
echo "Checking link on ${PORT_LABEL[$SECOND_PARTNER]} (Timeout: ${CARRIER_TIMEOUT}s)..." | tee -a "$LOGFILE"
 
if ! setup_pair "$PORT_A" "$SECOND_PARTNER"; then
    echo "ERROR: Failed to configure ports for Test 2" | tee -a "$LOGFILE"
    FAIL_FLAG=1
    finish
fi
 
if ! wait_carrier "$NS_CLIENT" "$SECOND_PARTNER" "$CARRIER_TIMEOUT"; then
    echo "ERROR: No port detected on ${PORT_LABEL[$SECOND_PARTNER]} (not connected to ${PORT_LABEL[$PORT_A]})" | tee -a "$LOGFILE"
    mark_failed "$SECOND_PARTNER"
    finish
fi
echo "Port Detected  : ${PORT_LABEL[$PORT_A]} <-> ${PORT_LABEL[$SECOND_PARTNER]}" | tee -a "$LOGFILE"
 
run_pair_test "$PORT_A" "$SECOND_PARTNER"
 
# ------------------------------------------------------------------------------
# Cleanup and Final Result
# ------------------------------------------------------------------------------
echo "Restoring namespaces and interfaces to default namespace..." | tee -a "$LOGFILE"
finish
 