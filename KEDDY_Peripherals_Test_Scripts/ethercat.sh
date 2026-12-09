#!/bin/bash
# =============================================================================
# ethercat_test.sh - EtherCAT validation for Safety (Keddy) board
#
# 1. slaveinfo
# 2. Wait 10 seconds
# 3. Start demo
# 4. Wait 30 seconds
# 5. Run simple_ng for 20 seconds
# 6. Validate EVERY WKC reading (must equal 6)
#
# Usage: sudo -E ./ethercat_test.sh [ETH_IFACE]
# =============================================================================
 
BASE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT_NAME=$(basename "$0")
 
[ -f "$BASE_DIR/HEADER" ] && source "$BASE_DIR/HEADER"
 
# ----------------------------- Settings --------------------------------------
 
ETH_IF="${1:-${ETH_IF:-mgbe1_0}}"
LOG_DIR="${LOG_DIR:-$BASE_DIR/logs}"
 
EXPECTED_SLAVES="${EXPECTED_SLAVES:-}"
EXPECTED_WKC="${EXPECTED_WKC:-6}"
 
SLAVEINFO_TIMEOUT="${SLAVEINFO_TIMEOUT:-60}"
WAIT_AFTER_SLAVEINFO="${WAIT_AFTER_SLAVEINFO:-10}"
WAIT_AFTER_DEMO="${WAIT_AFTER_DEMO:-30}"
SIMPLE_NG_RUNTIME="${SIMPLE_NG_RUNTIME:-20}"
 
SPI_DEV="${SPI_DEV:-/dev/spidev0.0}"
USE_TERMINALS="${USE_TERMINALS:-auto}"
 
TITLE="SAFETY_PERCEPTION_PERIPHERALS_AUTOMATION"
 
# ----------------------------- Root check ------------------------------------
 
if [ "$(id -u)" -ne 0 ]; then
    echo "Not root, re-running with sudo -E ..."
    exec sudo -E "$BASE_DIR/$SCRIPT_NAME" "$@"
fi
 
mkdir -p "$LOG_DIR" || {
    echo "Cannot create $LOG_DIR"
    echo "$SCRIPT_NAME FAIL @@"
    exit 1
}
 
LOG_FILE="$LOG_DIR/${SCRIPT_NAME}.log"
LOG_SLAVEINFO="$LOG_DIR/ethercat_slaveinfo.txt"
LOG_DEMO="$LOG_DIR/ethercat_demo.txt"
LOG_SIMPLE="$LOG_DIR/ethercat_simple_ng.txt"
LOG_TERMDBG="$LOG_DIR/ethercat_terminal_debug.txt"
 
: > "$LOG_FILE"
: > "$LOG_SLAVEINFO"
: > "$LOG_DEMO"
: > "$LOG_SIMPLE"
: > "$LOG_TERMDBG"
 
FAIL_FLAG=0
 
log() {
    echo "[$(date '+%F %T')] $*" | tee -a "$LOG_FILE"
}
 
pass() {
    log "[PASS] $*"
}
 
fail() {
    log "[FAIL] $*"
    FAIL_FLAG=1
}
 
# ----------------------- Process helpers -------------------------------------
 
alive() {
    pgrep -x "$1" >/dev/null 2>&1
}
 
stop_proc() {
    local n="$1"
    local i
 
    alive "$n" || return 0
 
    kill $(pgrep -x "$n") 2>/dev/null
 
    for i in 1 2 3 4 5; do
        alive "$n" || return 0
        sleep 1
    done
 
    kill -9 $(pgrep -x "$n") 2>/dev/null
}
 
cleanup() {
    stop_proc simple_ng
    stop_proc demo
    stop_proc slaveinfo
}
 
trap cleanup EXIT
 
trap 'log "Interrupted"; FAIL_FLAG=1; cleanup; echo "$SCRIPT_NAME FAIL @@" | tee -a "$LOG_FILE"; exit 1' INT TERM
 
# ----------------------- Terminal setup --------------------------------------
 
GUI_USER=""
GUI_UID=""
TERM_MODE=0
 
setup_terminals() {
 
    [ "$USE_TERMINALS" = "0" ] && return
 
    command -v gnome-terminal >/dev/null 2>&1 || return
 
    if [ -z "${DISPLAY:-}" ] && [ -S /tmp/.X11-unix/X0 ]; then
        export DISPLAY=:0
    fi
 
    [ -n "${DISPLAY:-}" ] || return
 
    GUI_USER="${SUDO_USER:-}"
    [ "$GUI_USER" = "root" ] && GUI_USER=""
 
    if [ -n "$GUI_USER" ]; then
 
        GUI_UID="$(id -u "$GUI_USER" 2>/dev/null)"
 
        if [ -z "${XAUTHORITY:-}" ] &&
           [ -f "/run/user/$GUI_UID/gdm/Xauthority" ]; then
 
            export XAUTHORITY="/run/user/$GUI_UID/gdm/Xauthority"
        fi
    fi
 
    TERM_MODE=1
}
 
setup_terminals
 
# ----------------------- Log permissions -------------------------------------
 
for f in "$LOG_SLAVEINFO" "$LOG_DEMO" "$LOG_SIMPLE" "$LOG_TERMDBG"; do
 
    [ -e "$f" ] || : > "$f"
 
    chmod 666 "$f" 2>/dev/null
 
    [ -n "$GUI_USER" ] && chown "$GUI_USER" "$f" 2>/dev/null
 
done
 
# ----------------------- Start tool ------------------------------------------
 
start_tool() {
 
    local NAME="$1"
    local BIN="$2"
    local LOG="$3"
 
    shift 3
 
    # Hardware tools run as root from the main script.
    # No sudo password prompt inside individual terminals.
 
    if command -v stdbuf >/dev/null 2>&1; then
 
        (
            cd "$BASE_DIR" &&
            exec stdbuf -o0 -e0 "./$BIN" "$@"
        ) > "$LOG" 2>&1 &
 
    else
 
        (
            cd "$BASE_DIR" &&
            exec "./$BIN" "$@"
        ) > "$LOG" 2>&1 &
 
    fi
 
    # Terminal windows only display the corresponding log.
 
    if [ "$TERM_MODE" -eq 1 ]; then
 
        local VIEW_CMD
 
        VIEW_CMD="echo '=== $NAME output ==='; echo 'Log: $LOG'; tail -n +1 -f '$LOG'"
 
        local LAUNCH=(
            gnome-terminal
            --title="$TITLE - $NAME"
            --
            bash -lc "$VIEW_CMD"
        )
 
        if [ -n "$GUI_USER" ]; then
 
            sudo -u "$GUI_USER" env \
                "DISPLAY=$DISPLAY" \
                ${XAUTHORITY:+"XAUTHORITY=$XAUTHORITY"} \
                "XDG_RUNTIME_DIR=/run/user/$GUI_UID" \
                "DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/$GUI_UID/bus" \
                "${LAUNCH[@]}" >> "$LOG_TERMDBG" 2>&1
 
        else
 
            "${LAUNCH[@]}" >> "$LOG_TERMDBG" 2>&1
 
        fi
 
    fi
}
 
# ----------------------- Wait for process ------------------------------------
 
wait_started() {
 
    local n="$1"
    local max="$2"
    local logfile="$3"
    local i
 
    for ((i=0; i<max; i++)); do
 
        alive "$n" && return 0
 
        [ -s "$logfile" ] && return 0
 
        sleep 1
 
    done
 
    return 1
}
 
# ----------------------- Start checked ---------------------------------------
 
start_checked() {
 
    local NAME="$1"
    local BIN="$2"
    local LOG="$3"
 
    shift 3
 
    start_tool "$NAME" "$BIN" "$LOG" "$@"
 
    wait_started "$BIN" 15 "$LOG" && return 0
 
    return 1
}
 
# ----------------------- Log dumping -----------------------------------------
 
dump_log() {
 
    local f="$1"
    local title="$2"
 
    {
        echo "----- $title -----"
 
        tr '\r' '\n' < "$f" 2>/dev/null |
            sed 's/\x1b\[[0-9;?]*[a-zA-Z]//g' |
            grep -v 'usec WKC' |
            sed '/^[[:space:]]*$/d'
 
        echo "----- end $title -----"
 
    } >> "$LOG_FILE"
}
 
# ----------------------- Extract every WKC ----------------------------------
 
get_wkc_values() {
 
    # Extract every WKC, including negative values such as -1.
 
    tr '\r' '\n' < "$1" 2>/dev/null |
        grep -iE 'WKC[[:space:]]*[:=]?[[:space:]]*-?[0-9]+' |
        sed -nE 's/.*WKC[[:space:]]*[:=]?[[:space:]]*(-?[0-9]+).*/\1/ip'
}
 
# ----------------------- Test information -----------------------------------
 
log "=============================================="
log "EtherCAT test - Safety board"
log "Interface : $ETH_IF"
log "Folder    : $BASE_DIR"
log "Expected WKC: $EXPECTED_WKC"
log "Log       : $LOG_FILE"
log "=============================================="
 
# ----------------------- Pre-checks ------------------------------------------
 
for b in slaveinfo demo simple_ng; do
 
    if [ ! -f "$BASE_DIR/$b" ]; then
 
        fail "Executable not found: $BASE_DIR/$b"
 
    else
 
        chmod +x "$BASE_DIR/$b"
 
    fi
 
done
 
if ! ip link show "$ETH_IF" >/dev/null 2>&1; then
 
    fail "Interface $ETH_IF does not exist"
 
else
 
    ip link set "$ETH_IF" up 2>/dev/null
 
    CARRIER=0
 
    for _ in {1..10}; do
 
        CARRIER="$(cat /sys/class/net/$ETH_IF/carrier 2>/dev/null)"
 
        [ "$CARRIER" = "1" ] && break
 
        sleep 1
 
    done
 
    if [ "$CARRIER" = "1" ]; then
        pass "Link detected on $ETH_IF"
    else
        fail "No link (cable) on $ETH_IF"
    fi
 
fi
 
if [ ! -e "$SPI_DEV" ]; then
    fail "$SPI_DEV not found"
fi
 
if [ "$FAIL_FLAG" -ne 0 ]; then
 
    log "Pre-checks failed, tests skipped"
 
    echo "$SCRIPT_NAME FAIL @@" | tee -a "$LOG_FILE"
 
    exit 1
 
fi
 
cleanup
 
# ============================================================================
# STEP 1: SLAVEINFO
# ============================================================================
 
log ""
log "STEP 1/3: slaveinfo $ETH_IF"
 
TIMED_OUT=0
 
if ! start_checked "EtherCAT slaveinfo" slaveinfo "$LOG_SLAVEINFO" "$ETH_IF"; then
 
    fail "slaveinfo did not start"
 
else
 
    for ((i=0; i<SLAVEINFO_TIMEOUT; i++)); do
 
        alive slaveinfo || break
 
        sleep 1
 
    done
 
    sleep 1
 
    if alive slaveinfo; then
 
        stop_proc slaveinfo
 
        TIMED_OUT=1
 
    fi
 
fi
 
dump_log "$LOG_SLAVEINFO" "slaveinfo output"
 
if [ "$TIMED_OUT" -eq 1 ]; then
 
    fail "slaveinfo timed out"
 
elif grep -qiE "No socket connection|No slaves found" "$LOG_SLAVEINFO"; then
 
    fail "slaveinfo reported an EtherCAT error"
 
else
 
    N="$(grep -ioE '[0-9]+ slaves found and configured' "$LOG_SLAVEINFO" |
        head -1 | awk '{print $1}')"
 
    if [ -n "$EXPECTED_SLAVES" ] &&
       [ -n "$N" ] &&
       [ "$N" != "$EXPECTED_SLAVES" ]; then
 
        fail "slaveinfo: found $N slaves, expected $EXPECTED_SLAVES"
 
    elif [ -n "$N" ] && [ "$N" -ge 1 ]; then
 
        pass "slaveinfo: $N slaves found and configured"
 
    else
 
        log "[WARN] slaveinfo success wording not recognized; checking simple_ng independently"
 
    fi
 
fi
 
# ============================================================================
# STEP 2: DEMO
# ============================================================================
 
log ""
log "Waiting ${WAIT_AFTER_SLAVEINFO}s after slaveinfo ..."
 
sleep "$WAIT_AFTER_SLAVEINFO"
 
log ""
log "STEP 2/3: demo"
 
if ! start_checked "EtherCAT demo" demo "$LOG_DEMO"; then
 
    fail "demo did not start"
 
fi
 
log "Waiting ${WAIT_AFTER_DEMO}s for demo ..."
 
DEMO_OK=1
DEMO_SEEN=0
 
for ((i=1; i<=WAIT_AFTER_DEMO; i++)); do
 
    sleep 1
 
    if alive demo; then
 
        DEMO_SEEN=1
 
    elif [ "$DEMO_SEEN" -eq 1 ]; then
 
        fail "demo exited after ${i}s"
 
        DEMO_OK=0
 
        break
 
    elif [ "$i" -ge 15 ]; then
 
        fail "demo did not start"
 
        DEMO_OK=0
 
        break
 
    fi
 
done
 
if [ "$DEMO_OK" -eq 1 ]; then
 
    if grep -qiE "assert|abort|segmentation|No such file|Permission denied|[1-9][0-9]*[[:space:]]+failed" "$LOG_DEMO"; then
 
        fail "demo reported an error"
 
        DEMO_OK=0
 
    else
 
        pass "demo stayed alive for ${WAIT_AFTER_DEMO}s"
 
    fi
 
fi
 
[ "$DEMO_OK" -eq 0 ] && dump_log "$LOG_DEMO" "demo output"
 
# ============================================================================
# STEP 3: SIMPLE_NG AND CONTINUOUS WKC VALIDATION
# ============================================================================
 
log ""
log "STEP 3/3: simple_ng $ETH_IF"
log "Runtime: ${SIMPLE_NG_RUNTIME}s"
log "Every WKC reading must equal $EXPECTED_WKC"
 
if ! start_checked "EtherCAT simple_ng" simple_ng "$LOG_SIMPLE" "$ETH_IF"; then
 
    fail "simple_ng did not start"
 
fi
 
SNG_SEEN=0
SNG_EARLY=0
 
for ((i=1; i<=SIMPLE_NG_RUNTIME; i++)); do
 
    sleep 1
 
    if alive simple_ng; then
 
        SNG_SEEN=1
 
    elif [ "$SNG_SEEN" -eq 1 ] || [ "$i" -ge 15 ]; then
 
        SNG_EARLY=1
 
        break
 
    fi
 
done
 
[ "$SNG_EARLY" -eq 0 ] && stop_proc simple_ng
 
sleep 1
 
dump_log "$LOG_SIMPLE" "simple_ng output"
 
# Read all WKC values from the entire raw log.
 
WKC_VALUES="$(get_wkc_values "$LOG_SIMPLE")"
 
LAST_WKC="$(printf '%s\n' "$WKC_VALUES" | tail -1)"
 
WKC_COUNT="$(printf '%s\n' "$WKC_VALUES" |
    sed '/^[[:space:]]*$/d' | wc -l)"
 
BAD_WKC="$(printf '%s\n' "$WKC_VALUES" |
    awk -v expected="$EXPECTED_WKC" '$1 != expected {print $1}' |
    sort -u)"
 
log "Total WKC readings: $WKC_COUNT"
log "Last WKC: ${LAST_WKC:-NONE}"
log "Expected WKC: $EXPECTED_WKC"
 
# Check EtherCAT errors.
 
if grep -qiE "no socket connection|no slaves found|SAFE_OP[+]ERROR|slave.*lost" "$LOG_SIMPLE"; then
 
    fail "simple_ng: EtherCAT socket/slave error"
 
elif grep -qiE '[1-9][0-9]*[[:space:]]+failed,' "$LOG_SIMPLE"; then
 
    fail "simple_ng: one or more slaves failed configuration"
 
elif ! grep -qi "all slaves are now operational" "$LOG_SIMPLE"; then
 
    fail "simple_ng: slaves never reached OPERATIONAL"
 
elif [ "$WKC_COUNT" -eq 0 ]; then
 
    fail "simple_ng: no WKC readings found"
 
elif [ -n "$BAD_WKC" ]; then
 
    fail "simple_ng: WKC dropped! Unexpected value(s): $(echo "$BAD_WKC" | tr '\n' ' ')"
 
elif [ "$SNG_EARLY" -eq 1 ]; then
 
    fail "simple_ng: stopped before ${SIMPLE_NG_RUNTIME}s"
 
else
 
    pass "simple_ng: ALL $WKC_COUNT WKC readings equal $EXPECTED_WKC"
 
fi
 
# ============================================================================
# STOP DEMO
# ============================================================================
 
if [ "$DEMO_OK" -eq 1 ]; then
 
    if alive demo; then
 
        log "demo still running after simple_ng - OK, stopping it"
 
    else
 
        fail "demo stopped while simple_ng was running"
 
    fi
 
    dump_log "$LOG_DEMO" "demo output"
 
fi
 
cleanup
 
# ============================================================================
# FINAL RESULT
# ============================================================================
 
log ""
log "=============== FINAL RESULT ==============="
 
log "Logs: $LOG_DIR"
 
if [ "$FAIL_FLAG" -eq 0 ]; then
 
    echo "$SCRIPT_NAME SUCCESS @@" | tee -a "$LOG_FILE"
 
    sync
 
    exit 0
 
else
 
    echo "$SCRIPT_NAME FAIL @@" | tee -a "$LOG_FILE"
 
    sync
 
    exit 1
 
fi
 