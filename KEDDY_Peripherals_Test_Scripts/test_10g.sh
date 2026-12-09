#!/usr/bin/env bash

source HEADER

SCRIPT_NAME=$(basename "$0")
LOG_DIR="${LOG_DIR:-/tmp}"
mkdir -p "$LOG_DIR"
LOGFILE="$LOG_DIR/${SCRIPT_NAME}.log"

PORT=5201
BOARD="${1:-}"
FAIL_FLAG=0

CARRIER_TIMEOUT=15
SERVER_TIMEOUT=30          # server waits only this long for the client
CONNECT_TIMEOUT_MS=3000    # client tries to connect only this long

EXPECTED_LINK_SPEED="10000Mb/s"
MIN_THROUGHPUT_GBPS=9.0

IPERF_DURATION=30
IPERF_PARALLEL=4
HARD_LIMIT=$((IPERF_DURATION + 15))   # safety limit so nothing hangs

IPERF_JSON="/tmp/${SCRIPT_NAME}_iperf.json"
rm -f "$IPERF_JSON"

# --------------------------------------------------
# Logging
# --------------------------------------------------

exec > >(tee -a "$LOGFILE") 2>&1

echo "========================================"
echo "10G Ethernet Validation"
echo "========================================"

# --------------------------------------------------
# Helpers
# --------------------------------------------------

SERVER_PID=""

cleanup() {
    if [[ -n "$SERVER_PID" ]] && kill -0 "$SERVER_PID" 2>/dev/null; then
        kill "$SERVER_PID" 2>/dev/null
        wait "$SERVER_PID" 2>/dev/null
    fi
}
trap cleanup EXIT INT TERM

# Read received throughput (Gbps) from an iperf3 JSON file. Prints 0.00 on any problem.
get_gbps() {
    local bps
    bps=$(python3 - "$1" <<'PY'
import json, sys
try:
    with open(sys.argv[1]) as f:
        d = json.load(f)
    e = d.get("end", {})
    s = e.get("sum_received") or {}
    print(s.get("bits_per_second", 0))
except Exception:
    print(0)
PY
)
    awk -v b="$bps" 'BEGIN {printf "%.2f", b/1000000000}'
}

check_threshold() {
    local gbps="$1"
    echo "----------------------------------------"
    echo "Measured Throughput: $gbps Gbps"
    echo "Minimum Required   : $MIN_THROUGHPUT_GBPS Gbps"
    echo "----------------------------------------"

    if awk -v a="$gbps" -v m="$MIN_THROUGHPUT_GBPS" 'BEGIN {exit !(a>=m)}'; then
        echo "PASS @@ Throughput meets $MIN_THROUGHPUT_GBPS Gbps requirement"
    else
        echo "FAIL @@ Throughput is below $MIN_THROUGHPUT_GBPS Gbps"
        FAIL_FLAG=1
    fi
}

finish() {
    echo ""
    echo "========================================"
    if [[ "$FAIL_FLAG" -eq 0 ]]; then
        echo "SUCCESS @@ 10G Ethernet Validation Passed"
    else
        echo "FAIL @@ 10G Ethernet Validation Failed"
    fi
    echo "Log file: $LOGFILE"
    echo "========================================"
    exit "$FAIL_FLAG"
}

# --------------------------------------------------
# Board Configuration
# --------------------------------------------------

case "$BOARD" in
    safety)
        IFACE="mgbe0_0"
        LOCAL_IP="192.168.50.1"
        PEER_IP="192.168.50.2"
        echo "Board: Safety"
        ;;
    perception)
        IFACE="eno1"
        LOCAL_IP="192.168.50.2"
        PEER_IP="192.168.50.1"
        echo "Board: Perception"
        ;;
    *)
        echo "FAIL @@ Invalid board argument"
        echo "Usage: sudo ./test_10g.sh safety"
        echo "   or: sudo ./test_10g.sh perception"
        exit 1
        ;;
esac

# --------------------------------------------------
# Interface Check
# --------------------------------------------------

if [[ ! -d "/sys/class/net/$IFACE" ]]; then
    echo "FAIL @@ Interface $IFACE not found"
    exit 1
fi

echo "Interface: $IFACE"

# --------------------------------------------------
# Role Selection
# --------------------------------------------------

echo ""
echo "Select Test Role:"
echo "1. Server (Receiver)"
echo "2. Client (Transmitter)"
read -r -p "Enter choice [1/2]: " ROLE

if [[ "$ROLE" != "1" && "$ROLE" != "2" ]]; then
    echo "FAIL @@ Invalid role selection"
    exit 1
fi

# --------------------------------------------------
# Link Carrier Check
# --------------------------------------------------

echo ""
echo "Checking Ethernet link..."

CARRIER_FILE="/sys/class/net/$IFACE/carrier"
CARRIER_OK=0

for ((i=1; i<=CARRIER_TIMEOUT; i++)); do
    if [[ -r "$CARRIER_FILE" ]] && [[ "$(cat "$CARRIER_FILE" 2>/dev/null)" == "1" ]]; then
        CARRIER_OK=1
        break
    fi
    sleep 1
done

if [[ "$CARRIER_OK" -ne 1 ]]; then
    echo "FAIL @@ Ethernet link is not connected"
    exit 1
fi

echo "PASS @@ Ethernet carrier detected"

# --------------------------------------------------
# Ethernet Speed Check
# --------------------------------------------------

echo ""
echo "Checking Ethernet link speed..."

LINK_SPEED=$(ethtool "$IFACE" 2>/dev/null | awk -F': ' '/Speed:/ {print $2}')

echo "Detected Link Speed: $LINK_SPEED"
echo "Expected Link Speed: $EXPECTED_LINK_SPEED"

if [[ "$LINK_SPEED" != "$EXPECTED_LINK_SPEED" ]]; then
    echo "FAIL @@ Ethernet link is not running at 10 Gbps"
    exit 1
fi

echo "PASS @@ 10 Gbps link detected"

# --------------------------------------------------
# IP Configuration
# --------------------------------------------------

echo ""
echo "Configuring IP address..."

ip addr flush dev "$IFACE"

if ! ip addr add "$LOCAL_IP/24" dev "$IFACE"; then
    echo "FAIL @@ Unable to configure IP address"
    exit 1
fi

ip link set "$IFACE" up

echo "Local IP: $LOCAL_IP"
echo "Peer IP : $PEER_IP"

# --------------------------------------------------
# Server Mode: waits max 30 s for the client
# --------------------------------------------------

if [[ "$ROLE" == "1" ]]; then

    echo ""
    echo "========================================"
    echo "Starting iperf3 Server"
    echo "========================================"

    # Stop any old iperf3 listener on this port
    EXISTING_PID=$(fuser -n tcp "$PORT" 2>/dev/null || true)
    if [[ -n "$EXISTING_PID" ]]; then
        echo "Stopping existing listener..."
        kill $EXISTING_PID 2>/dev/null || true
        sleep 1
    fi

    # -1 : serve one client, then exit (stops when the client stops)
    taskset -c 4,5 iperf3 -s -p "$PORT" -1 -J > "$IPERF_JSON" &
    SERVER_PID=$!

    echo "Waiting up to $SERVER_TIMEOUT seconds for Client..."

    CLIENT_CONNECTED=0
    for ((i=1; i<=SERVER_TIMEOUT; i++)); do
        if ! kill -0 "$SERVER_PID" 2>/dev/null; then
            break
        fi
        if ss -Htn state established "( sport = :$PORT )" | grep -q .; then
            CLIENT_CONNECTED=1
            echo "PASS @@ Client connected"
            break
        fi
        echo "Waiting for Client... ($i/$SERVER_TIMEOUT)"
        sleep 1
    done

    if [[ "$CLIENT_CONNECTED" -ne 1 ]]; then
        echo "FAIL @@ No Client connected within $SERVER_TIMEOUT seconds"
        FAIL_FLAG=1
        finish
    fi

    echo "Running throughput test (about $IPERF_DURATION seconds)..."

    # Wait for the test to end. The client controls the time,
    # so both sides stop together. Hard limit protects from hanging.
    for ((i=1; i<=HARD_LIMIT; i++)); do
        kill -0 "$SERVER_PID" 2>/dev/null || break
        sleep 1
    done

    if kill -0 "$SERVER_PID" 2>/dev/null; then
        echo "FAIL @@ Test did not finish in $HARD_LIMIT seconds"
        kill "$SERVER_PID" 2>/dev/null
        wait "$SERVER_PID" 2>/dev/null
        SERVER_PID=""
        FAIL_FLAG=1
        finish
    fi

    wait "$SERVER_PID"
    SERVER_STATUS=$?
    SERVER_PID=""

    if [[ "$SERVER_STATUS" -ne 0 ]]; then
        echo "FAIL @@ iperf3 server test failed"
        FAIL_FLAG=1
        finish
    fi

    check_threshold "$(get_gbps "$IPERF_JSON")"

# --------------------------------------------------
# Client Mode: does not wait for the server
# --------------------------------------------------

else

    echo ""
    echo "========================================"
    echo "Starting iperf3 Client"
    echo "========================================"

    if ! ping -c 1 -W 2 "$PEER_IP" >/dev/null 2>&1; then
        echo "FAIL @@ Server is not reachable"
        FAIL_FLAG=1
        finish
    fi

    echo "Running 10G throughput test ($IPERF_DURATION seconds)..."

    # --connect-timeout : give up fast if the server is not listening
    # timeout           : hard stop so the client can never hang
    timeout "$HARD_LIMIT" taskset -c 6,7 iperf3 \
        -c "$PEER_IP" \
        -p "$PORT" \
        -P "$IPERF_PARALLEL" \
        -l 128K \
        -t "$IPERF_DURATION" \
        --connect-timeout "$CONNECT_TIMEOUT_MS" \
        -J > "$IPERF_JSON"

    IPERF_STATUS=$?

    if [[ "$IPERF_STATUS" -ne 0 ]]; then
        echo "FAIL @@ iperf3 client failed (server not ready or test error)"
        FAIL_FLAG=1
        finish
    fi

    check_threshold "$(get_gbps "$IPERF_JSON")"
fi

finish