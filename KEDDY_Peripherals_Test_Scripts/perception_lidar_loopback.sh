#!/usr/bin/env bash
# ==============================================================================
# Unified Automotive Ethernet LiDAR Loopback Validation (Perception System - Kion)
#
# Usage:
#   sudo -E ./perception_lidar_loopback.sh
#       -> Run Perception LiDAR loopback validation test
#
#   sudo -E ./perception_lidar_loopback.sh --lidar-backup
#       -> Recover all Perception LiDAR interfaces and cleanup namespaces
#
# Port Mapping:
#   1 -> enP1p3s0   (CN2)
#   2 -> enP1p87s0  (CN3)
#   3 -> enP1p171s0 (CN4)
# ==============================================================================

source HEADER

# ------------------------------------------------------------------------------
# Logging & Validation Configuration
# ------------------------------------------------------------------------------
SCRIPT_NAME=$(basename "$0")
LOG_DIR="${LOG_DIR:-/tmp}"
mkdir -p "$LOG_DIR"
LOGFILE="$LOG_DIR/${SCRIPT_NAME}.log"

PORT1_IFACE="enP1p3s0"    # CN2
PORT2_IFACE="enP1p87s0"   # CN3
PORT3_IFACE="enP1p171s0"  # CN4

NS_SERVER="ns1"
NS_CLIENT="ns2"

IP_SERVER="192.168.10.2/24"
IP_CLIENT="192.168.10.1/24"
SERVER_IP_ADDR="192.168.10.2"

CARRIER_TIMEOUT=15
PING_TIMEOUT=30
TEST_DURATION=30

SERVER_IFACE=""
CLIENT_IFACE=""
FAIL_FLAG=0

echo "" > "$LOGFILE"
echo "$SCRIPT_NAME $(date)" >> "$LOGFILE"
echo "===== PERCEPTION AUTOMOTIVE LIDAR LOOPBACK VALIDATION (KION) =====" | tee -a "$LOGFILE"

# ------------------------------------------------------------------------------
# Root Privilege Check
# ------------------------------------------------------------------------------
if [ "$(id -u)" -ne 0 ]; then
    echo "ERROR: Root privileges required. Run with sudo -E" | tee -a "$LOGFILE"
    echo "$SCRIPT_NAME FAIL @@"
    exit 1
fi

# ------------------------------------------------------------------------------
# Port & Namespace Helper Functions
# ------------------------------------------------------------------------------
get_interface_info() {
    case "$1" in
        1) echo "$PORT1_IFACE (CN2)" ;;
        2) echo "$PORT2_IFACE (CN3)" ;;
        3) echo "$PORT3_IFACE (CN4)" ;;
        *) echo "" ;;
    esac
}

get_iface_name() {
    case "$1" in
        1) echo "$PORT1_IFACE" ;;
        2) echo "$PORT2_IFACE" ;;
        3) echo "$PORT3_IFACE" ;;
        *) echo "" ;;
    esac
}

iface_exists_in_namespace() {
    local NS="$1"
    local IFACE="$2"
    ip netns exec "$NS" ip link show "$IFACE" >/dev/null 2>&1
}

# ------------------------------------------------------------------------------
# Namespace & Interface Restoration Routine
# Stops processes in ns1/ns2/ns3/ns4, moves all Perception LiDAR interfaces back
# to default namespace (netns 1), deletes namespaces, and brings interfaces UP.
# Sets FAIL_FLAG=1 if any restoration or namespace deletion step fails.
# ------------------------------------------------------------------------------
restore_namespaces_and_interfaces() {
    # Stop any running processes inside namespaces
    for NS in "$NS_SERVER" "$NS_CLIENT" "ns3" "ns4"; do
        if ip netns list | awk '{print $1}' | grep -qx "$NS"; then
            ip netns pids "$NS" 2>/dev/null | xargs -r kill -9
            sleep 1
        fi
    done

    # Move all Perception LiDAR interfaces back to default namespace and bring UP
    for IFACE in "$PORT1_IFACE" "$PORT2_IFACE" "$PORT3_IFACE"; do
        for NS in "$NS_SERVER" "$NS_CLIENT" "ns3" "ns4"; do
            if ip netns list | awk '{print $1}' | grep -qx "$NS"; then
                if iface_exists_in_namespace "$NS" "$IFACE"; then
                    if ! ip netns exec "$NS" ip link set "$IFACE" netns 1 >> "$LOGFILE" 2>&1; then
                        echo "ERROR: Failed to move $IFACE from namespace $NS back to default namespace" | tee -a "$LOGFILE"
                        FAIL_FLAG=1
                    fi
                fi
            fi
        done

        if ip link show "$IFACE" >/dev/null 2>&1; then
            if ! ip link set "$IFACE" up >> "$LOGFILE" 2>&1; then
                echo "ERROR: Failed to bring interface $IFACE UP after restoration" | tee -a "$LOGFILE"
                FAIL_FLAG=1
            fi
        else
            echo "ERROR: Interface $IFACE not present in default namespace during restoration" | tee -a "$LOGFILE"
            FAIL_FLAG=1
        fi
    done

    # Delete isolated namespaces and flag any deletion failure
    for NS in "$NS_SERVER" "$NS_CLIENT" "ns3" "ns4"; do
        if ip netns list | awk '{print $1}' | grep -qx "$NS"; then
            if ! ip netns del "$NS" >> "$LOGFILE" 2>&1; then
                echo "ERROR: Failed to delete network namespace $NS" | tee -a "$LOGFILE"
                FAIL_FLAG=1
            fi
        fi
    done
}

# ------------------------------------------------------------------------------
# LiDAR Backup / Recovery Mode (--lidar-backup)
# ------------------------------------------------------------------------------
lidar_backup() {
    echo "===== PERCEPTION LIDAR BACKUP / RECOVERY =====" | tee -a "$LOGFILE"
    restore_namespaces_and_interfaces

    for IFACE in "$PORT1_IFACE" "$PORT2_IFACE" "$PORT3_IFACE"; do
        if ip link show "$IFACE" >/dev/null 2>&1; then
            echo "Recovery Check : PASS ($IFACE restored and UP)" | tee -a "$LOGFILE"
        else
            echo "ERROR: $IFACE not visible in default namespace after recovery" | tee -a "$LOGFILE"
            FAIL_FLAG=1
        fi
    done

    echo "===== FINAL RESULT =====" | tee -a "$LOGFILE"
    if [ "$FAIL_FLAG" -eq 0 ]; then
        echo "$SCRIPT_NAME SUCCESS @@" | tee -a "$LOGFILE"
        sync
        exit 0
    else
        echo "$SCRIPT_NAME FAIL @@" | tee -a "$LOGFILE"
        sync
        exit 1
    fi
}

# Handle --lidar-backup CLI argument
if [ "${1:-}" = "--lidar-backup" ]; then
    lidar_backup
fi

# ------------------------------------------------------------------------------
# Interrupt / Signal Handler (Ctrl+C / SIGTERM)
# ------------------------------------------------------------------------------
ctrl_c() {
    echo "" | tee -a "$LOGFILE"
    echo "ERROR: LiDAR loopback test interrupted by user (Ctrl+C)" | tee -a "$LOGFILE"
    restore_namespaces_and_interfaces
    echo "===== FINAL RESULT =====" | tee -a "$LOGFILE"
    echo "$SCRIPT_NAME FAIL @@" | tee -a "$LOGFILE"
    sync
    exit 1
}
trap ctrl_c INT TERM

# ------------------------------------------------------------------------------
# Port Selection Prompts (Single-Pass Validation)
# ------------------------------------------------------------------------------
echo "=================================================================="
echo "        Perception Automotive LiDAR Loopback Test (Kion)"
echo "=================================================================="
echo "Available Ports:"
echo "  [1] Lidar Port 1 - $PORT1_IFACE (CN2)"
echo "  [2] Lidar Port 2 - $PORT2_IFACE (CN3)"
echo "  [3] Lidar Port 3 - $PORT3_IFACE (CN4)"
echo "=================================================================="
echo ""

# 1. Select Server (Master) Port
read -rp "Select SERVER port (Master) [1, 2, or 3]: " S_CHOICE
SERVER_IFACE=$(get_iface_name "$S_CHOICE")
if [ -z "$SERVER_IFACE" ]; then
    echo "ERROR: Invalid SERVER port selection '$S_CHOICE' (expected 1, 2, or 3)" | tee -a "$LOGFILE"
    echo "$SCRIPT_NAME FAIL @@" | tee -a "$LOGFILE"
    exit 1
fi

# 2. Select Client (Slave) Port
read -rp "Select CLIENT port (Slave)  [1, 2, or 3]: " C_CHOICE
CLIENT_IFACE=$(get_iface_name "$C_CHOICE")
if [ -z "$CLIENT_IFACE" ]; then
    echo "ERROR: Invalid CLIENT port selection '$C_CHOICE' (expected 1, 2, or 3)" | tee -a "$LOGFILE"
    echo "$SCRIPT_NAME FAIL @@" | tee -a "$LOGFILE"
    exit 1
elif [ "$SERVER_IFACE" = "$CLIENT_IFACE" ]; then
    echo "ERROR: Server and Client cannot use the same physical port ($SERVER_IFACE)" | tee -a "$LOGFILE"
    echo "$SCRIPT_NAME FAIL @@" | tee -a "$LOGFILE"
    exit 1
fi

echo "Server (Master) : $SERVER_IFACE ($(get_interface_info "$S_CHOICE")) -> $IP_SERVER" | tee -a "$LOGFILE"
echo "Client (Slave)  : $CLIENT_IFACE ($(get_interface_info "$C_CHOICE")) -> $IP_CLIENT" | tee -a "$LOGFILE"

# Verify both interfaces exist in default namespace before creating namespaces
if ! ip link show "$SERVER_IFACE" >/dev/null 2>&1; then
    echo "ERROR: Server interface $SERVER_IFACE does not exist in default namespace" | tee -a "$LOGFILE"
    FAIL_FLAG=1
fi

if ! ip link show "$CLIENT_IFACE" >/dev/null 2>&1; then
    echo "ERROR: Client interface $CLIENT_IFACE does not exist in default namespace" | tee -a "$LOGFILE"
    FAIL_FLAG=1
fi

# ------------------------------------------------------------------------------
# Configure Server (Automotive Master Mode in ns1)
# ------------------------------------------------------------------------------
if [ "$FAIL_FLAG" -eq 0 ]; then
    echo "Configuring SERVER on $SERVER_IFACE (Master Mode in $NS_SERVER)..." | tee -a "$LOGFILE"

    if ip netns list | awk '{print $1}' | grep -qx "$NS_SERVER"; then
        if ! ip netns del "$NS_SERVER" >> "$LOGFILE" 2>&1; then
            echo "ERROR: Failed to delete existing stale namespace $NS_SERVER" | tee -a "$LOGFILE"
            FAIL_FLAG=1
        fi
    fi

    if [ "$FAIL_FLAG" -eq 0 ]; then
        if ! ip netns add "$NS_SERVER" >> "$LOGFILE" 2>&1; then
            echo "ERROR: Failed to create server namespace $NS_SERVER" | tee -a "$LOGFILE"
            FAIL_FLAG=1
        fi
    fi

    if [ "$FAIL_FLAG" -eq 0 ]; then
        if ! ip link set "$SERVER_IFACE" netns "$NS_SERVER" >> "$LOGFILE" 2>&1; then
            echo "ERROR: Failed to move server interface $SERVER_IFACE into namespace $NS_SERVER" | tee -a "$LOGFILE"
            FAIL_FLAG=1
        fi
    fi

    if [ "$FAIL_FLAG" -eq 0 ]; then
        if ! ip netns exec "$NS_SERVER" ip addr add "$IP_SERVER" dev "$SERVER_IFACE" >> "$LOGFILE" 2>&1; then
            echo "ERROR: Failed to assign IP $IP_SERVER to $SERVER_IFACE in $NS_SERVER" | tee -a "$LOGFILE"
            FAIL_FLAG=1
        fi
    fi

    if [ "$FAIL_FLAG" -eq 0 ]; then
        if ! ip netns exec "$NS_SERVER" ip link set "$SERVER_IFACE" up >> "$LOGFILE" 2>&1; then
            echo "ERROR: Failed to bring up server interface $SERVER_IFACE in $NS_SERVER" | tee -a "$LOGFILE"
            FAIL_FLAG=1
        fi
    fi

    if [ "$FAIL_FLAG" -eq 0 ]; then
        if ! ip netns exec "$NS_SERVER" ip link set lo up >> "$LOGFILE" 2>&1; then
            echo "ERROR: Failed to bring up loopback interface lo in $NS_SERVER" | tee -a "$LOGFILE"
            FAIL_FLAG=1
        fi
    fi

    # Configure 100/1000BASE-T1 Forced Master Clock (or fallback to autoneg; fail if both fail)
    if [ "$FAIL_FLAG" -eq 0 ]; then
        if ip netns exec "$NS_SERVER" ethtool -s "$SERVER_IFACE" master-slave forced-master >> "$LOGFILE" 2>&1; then
            echo "Server PHY Mode: forced-master applied on $SERVER_IFACE" | tee -a "$LOGFILE"
        elif ip netns exec "$NS_SERVER" ethtool -s "$SERVER_IFACE" autoneg on >> "$LOGFILE" 2>&1; then
            echo "Server PHY Mode: autoneg on fallback applied on $SERVER_IFACE" | tee -a "$LOGFILE"
        else
            echo "ERROR: Both forced-master and autoneg Ethernet configurations failed on $SERVER_IFACE" | tee -a "$LOGFILE"
            FAIL_FLAG=1
        fi
    fi

    # Start iperf3 server daemon inside ns1
    if [ "$FAIL_FLAG" -eq 0 ]; then
        if ! ip netns exec "$NS_SERVER" iperf3 -s -D >> "$LOGFILE" 2>&1; then
            echo "ERROR: Failed to start iperf3 server daemon in $NS_SERVER" | tee -a "$LOGFILE"
            FAIL_FLAG=1
        else
            echo "Server Setup   : PASS (iperf3 daemon running in $NS_SERVER)" | tee -a "$LOGFILE"
        fi
    fi
fi

# ------------------------------------------------------------------------------
# Configure Client (Automotive Slave Mode in ns2)
# ------------------------------------------------------------------------------
if [ "$FAIL_FLAG" -eq 0 ]; then
    echo "Configuring CLIENT on $CLIENT_IFACE (Slave Mode in $NS_CLIENT)..." | tee -a "$LOGFILE"

    if ip netns list | awk '{print $1}' | grep -qx "$NS_CLIENT"; then
        if ! ip netns del "$NS_CLIENT" >> "$LOGFILE" 2>&1; then
            echo "ERROR: Failed to delete existing stale namespace $NS_CLIENT" | tee -a "$LOGFILE"
            FAIL_FLAG=1
        fi
    fi

    if [ "$FAIL_FLAG" -eq 0 ]; then
        if ! ip netns add "$NS_CLIENT" >> "$LOGFILE" 2>&1; then
            echo "ERROR: Failed to create client namespace $NS_CLIENT" | tee -a "$LOGFILE"
            FAIL_FLAG=1
        fi
    fi

    if [ "$FAIL_FLAG" -eq 0 ]; then
        if ! ip link set "$CLIENT_IFACE" netns "$NS_CLIENT" >> "$LOGFILE" 2>&1; then
            echo "ERROR: Failed to move client interface $CLIENT_IFACE into namespace $NS_CLIENT" | tee -a "$LOGFILE"
            FAIL_FLAG=1
        fi
    fi

    if [ "$FAIL_FLAG" -eq 0 ]; then
        if ! ip netns exec "$NS_CLIENT" ip addr add "$IP_CLIENT" dev "$CLIENT_IFACE" >> "$LOGFILE" 2>&1; then
            echo "ERROR: Failed to assign IP $IP_CLIENT to $CLIENT_IFACE in $NS_CLIENT" | tee -a "$LOGFILE"
            FAIL_FLAG=1
        fi
    fi

    if [ "$FAIL_FLAG" -eq 0 ]; then
        if ! ip netns exec "$NS_CLIENT" ip link set "$CLIENT_IFACE" up >> "$LOGFILE" 2>&1; then
            echo "ERROR: Failed to bring up client interface $CLIENT_IFACE in $NS_CLIENT" | tee -a "$LOGFILE"
            FAIL_FLAG=1
        fi
    fi

    if [ "$FAIL_FLAG" -eq 0 ]; then
        if ! ip netns exec "$NS_CLIENT" ip link set lo up >> "$LOGFILE" 2>&1; then
            echo "ERROR: Failed to bring up loopback interface lo in $NS_CLIENT" | tee -a "$LOGFILE"
            FAIL_FLAG=1
        fi
    fi

    # Configure 100/1000BASE-T1 Forced Slave Clock (or fallback to autoneg; fail if both fail)
    if [ "$FAIL_FLAG" -eq 0 ]; then
        if ip netns exec "$NS_CLIENT" ethtool -s "$CLIENT_IFACE" master-slave forced-slave >> "$LOGFILE" 2>&1; then
            echo "Client PHY Mode: forced-slave applied on $CLIENT_IFACE" | tee -a "$LOGFILE"
        elif ip netns exec "$NS_CLIENT" ethtool -s "$CLIENT_IFACE" autoneg on >> "$LOGFILE" 2>&1; then
            echo "Client PHY Mode: autoneg on fallback applied on $CLIENT_IFACE" | tee -a "$LOGFILE"
        else
            echo "ERROR: Both forced-slave and autoneg Ethernet configurations failed on $CLIENT_IFACE" | tee -a "$LOGFILE"
            FAIL_FLAG=1
        fi
    fi

    # Wait for physical link carrier synchronization with Master (bounded timeout)
    if [ "$FAIL_FLAG" -eq 0 ]; then
        echo "Checking physical link carrier on $CLIENT_IFACE (Timeout: ${CARRIER_TIMEOUT}s)..." | tee -a "$LOGFILE"
        elapsed=0
        while [ "$(ip netns exec "$NS_CLIENT" cat "/sys/class/net/$CLIENT_IFACE/carrier" 2>/dev/null)" != "1" ]; do
            if [ "$elapsed" -ge "$CARRIER_TIMEOUT" ]; then
                echo "ERROR: Timeout waiting for physical link carrier on $CLIENT_IFACE after ${CARRIER_TIMEOUT}s" | tee -a "$LOGFILE"
                FAIL_FLAG=1
                break
            fi
            sleep 1
            elapsed=$((elapsed + 1))
        done
    fi
fi

# ------------------------------------------------------------------------------
# Network Reachability & Throughput Test
# ------------------------------------------------------------------------------
if [ "$FAIL_FLAG" -eq 0 ]; then
    echo "Link Carrier   : UP ($CLIENT_IFACE)" | tee -a "$LOGFILE"
    echo "Verifying route to $SERVER_IP_ADDR (Timeout: ${PING_TIMEOUT}s)..." | tee -a "$LOGFILE"

    elapsed=0
    until ip netns exec "$NS_CLIENT" ping -c 1 -W 1 "$SERVER_IP_ADDR" >/dev/null 2>&1; do
        if [ "$elapsed" -ge "$PING_TIMEOUT" ]; then
            echo "ERROR: Timeout waiting for $SERVER_IP_ADDR to respond to ping after ${PING_TIMEOUT}s" | tee -a "$LOGFILE"
            FAIL_FLAG=1
            break
        fi
        sleep 1
        elapsed=$((elapsed + 1))
    done
fi

if [ "$FAIL_FLAG" -eq 0 ]; then
    echo "Peer Reachable : PASS ($SERVER_IP_ADDR)" | tee -a "$LOGFILE"
    echo "Running iperf3 throughput test for ${TEST_DURATION}s..." | tee -a "$LOGFILE"

    ip netns exec "$NS_CLIENT" iperf3 -c "$SERVER_IP_ADDR" -t "$TEST_DURATION" -i 1 2>&1 | tee -a "$LOGFILE"
    if [ "${PIPESTATUS[0]}" -ne 0 ]; then
        echo "ERROR: iperf3 client test failed (exit code ${PIPESTATUS[0]})" | tee -a "$LOGFILE"
        FAIL_FLAG=1
    fi
fi

# ------------------------------------------------------------------------------
# Cleanup & Interface Restoration Verification
# ------------------------------------------------------------------------------
echo "Restoring namespaces and interfaces to default namespace..." | tee -a "$LOGFILE"
restore_namespaces_and_interfaces

for IFACE in "$PORT1_IFACE" "$PORT2_IFACE" "$PORT3_IFACE"; do
    if ! ip link show "$IFACE" >/dev/null 2>&1; then
        echo "ERROR: Failed to restore $IFACE to default namespace" | tee -a "$LOGFILE"
        FAIL_FLAG=1
    fi
done

# ------------------------------------------------------------------------------
# Final Validation Result
# ------------------------------------------------------------------------------
echo "===== FINAL RESULT =====" | tee -a "$LOGFILE"
if [ "$FAIL_FLAG" -eq 0 ]; then
    echo "$SCRIPT_NAME SUCCESS @@" | tee -a "$LOGFILE"
    sync
    exit 0
else
    echo "$SCRIPT_NAME FAIL @@" | tee -a "$LOGFILE"
    sync
    exit 1
fi