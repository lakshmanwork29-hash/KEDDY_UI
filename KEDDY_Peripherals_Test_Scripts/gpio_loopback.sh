#!/usr/bin/env bash
# ==============================================================================
# gpioloopback.sh - GPIO Detection & Loopback Hardware Validation
#
# Hardware Mappings:
#   Perception (Kion)  -> gpiochip0:
#                         Pair 1: OUT=139 -> IN=138
#                         Pair 2: OUT=96  -> IN=104
#   Safety (Keddy)     -> gpiochip2:
#                         Pair 1: OUT=37  -> IN=11
#                         Pair 2: None (Safety only has Pair 1)
# ==============================================================================

source HEADER

# ------------------------------------------------------------------------------
# Logging & Validation Configuration
# ------------------------------------------------------------------------------
SCRIPT_NAME=$(basename "$0")
LOG_DIR="${LOG_DIR:-/tmp}"
LOGFILE="$LOG_DIR/${SCRIPT_NAME}.log"

BOARD="${1:-}"
ACTIVE_GPIO_PID=""
FAIL_FLAG=0

# Validate log directory and log file initialization
if ! mkdir -p "$LOG_DIR" 2>/dev/null || [ ! -w "$LOG_DIR" ]; then
    echo "ERROR: Log directory '$LOG_DIR' cannot be created or is not writable"
    echo "$SCRIPT_NAME FAIL @@"
    exit 1
fi

if ! : > "$LOGFILE" 2>/dev/null || [ ! -w "$LOGFILE" ]; then
    echo "ERROR: Log file '$LOGFILE' cannot be created or is not writable"
    echo "$SCRIPT_NAME FAIL @@"
    exit 1
fi

echo "$SCRIPT_NAME $(date)" >> "$LOGFILE"
echo "===== GPIO LOOPBACK HARDWARE VALIDATION =====" | tee -a "$LOGFILE"

# ------------------------------------------------------------------------------
# Root Privilege & Tool Check
# ------------------------------------------------------------------------------
if [ "$(id -u)" -ne 0 ]; then
    echo "ERROR: Run with sudo -E" | tee -a "$LOGFILE"
    echo "$SCRIPT_NAME FAIL @@" | tee -a "$LOGFILE"
    exit 1
fi

if ! command -v gpioset >/dev/null 2>&1 || ! command -v gpioget >/dev/null 2>&1; then
    echo "ERROR: libgpiod tools (gpioset / gpioget) not found" | tee -a "$LOGFILE"
    echo "===== FINAL RESULT =====" | tee -a "$LOGFILE"
    echo "$SCRIPT_NAME FAIL @@" | tee -a "$LOGFILE"
    sync
    exit 1
fi

# ------------------------------------------------------------------------------
# Interrupt / Cleanup Handler
# ------------------------------------------------------------------------------
cleanup_gpio() {
    if [ -n "$ACTIVE_GPIO_PID" ]; then
        kill "$ACTIVE_GPIO_PID" 2>/dev/null || true
        wait "$ACTIVE_GPIO_PID" 2>/dev/null || true
        ACTIVE_GPIO_PID=""
    fi
}

ctrl_c() {
    echo "" | tee -a "$LOGFILE"
    echo "ERROR: GPIO loopback test interrupted by user (Ctrl+C)" | tee -a "$LOGFILE"
    cleanup_gpio
    echo "===== FINAL RESULT =====" | tee -a "$LOGFILE"
    echo "$SCRIPT_NAME FAIL @@" | tee -a "$LOGFILE"
    sync
    exit 1
}
trap ctrl_c INT TERM

# ------------------------------------------------------------------------------
# Board & Pin Configuration
# ------------------------------------------------------------------------------
if [ -z "$BOARD" ]; then
    echo "========================================="
    echo " GPIO LOOPBACK TEST SUITE"
    echo "========================================="
    echo "1) Safety (Keddy)"
    echo "2) Perception (Kion)"
    echo ""
    read -rp "Select Board [1-2]: " choice
    case "$choice" in
        1) BOARD="safety" ;;
        2) BOARD="perception" ;;
        *)
            echo "ERROR: Invalid board selection '$choice'" | tee -a "$LOGFILE"
            echo "===== FINAL RESULT =====" | tee -a "$LOGFILE"
            echo "$SCRIPT_NAME FAIL @@" | tee -a "$LOGFILE"
            sync
            exit 1
            ;;
    esac
fi

if [ "$BOARD" = "perception" ]; then
    CHIP="gpiochip0"
    P1_OUT=139
    P1_IN=138
    P2_OUT=96
    P2_IN=104
    HAS_PAIR2=1
elif [ "$BOARD" = "safety" ]; then
    CHIP="gpiochip2"
    P1_OUT=37
    P1_IN=11
    P2_OUT=0
    P2_IN=0
    HAS_PAIR2=0
else
    echo "ERROR: Unknown board '$BOARD' (expected 'safety' or 'perception')" | tee -a "$LOGFILE"
    echo "===== FINAL RESULT =====" | tee -a "$LOGFILE"
    echo "$SCRIPT_NAME FAIL @@" | tee -a "$LOGFILE"
    sync
    exit 1
fi

echo "Selected Board : $BOARD" | tee -a "$LOGFILE"
echo "GPIO Chip      : $CHIP" | tee -a "$LOGFILE"
echo "Pair 1 Pins    : OUT=$P1_OUT -> IN=$P1_IN" | tee -a "$LOGFILE"
if [ "$HAS_PAIR2" -eq 1 ]; then
    echo "Pair 2 Pins    : OUT=$P2_OUT -> IN=$P2_IN" | tee -a "$LOGFILE"
fi

if [ ! -e "/dev/$CHIP" ]; then
    echo "ERROR: GPIO chip device /dev/$CHIP not found" | tee -a "$LOGFILE"
    echo "===== FINAL RESULT =====" | tee -a "$LOGFILE"
    echo "$SCRIPT_NAME FAIL @@" | tee -a "$LOGFILE"
    sync
    exit 1
fi

get_gpio() {
    local chip="$1"
    local line="$2"
    gpioget "$chip" "$line" 2>/dev/null | tr -d '[:space:]'
}

# ------------------------------------------------------------------------------
# Phase 0: Hardware Loopback Cable Detection Check
# ------------------------------------------------------------------------------
echo "--- PHASE 0: GPIO LOOPBACK CABLE DETECTION ($BOARD on $CHIP) ---" | tee -a "$LOGFILE"

detect_cable() {
    local out=$1
    local in=$2
    local label=$3

    # Check Logic 1
    gpioset -m time -s 1 "$CHIP" "$out=1" >/dev/null 2>&1 &
    ACTIVE_GPIO_PID=$!
    sleep 0.15
    local high
    high=$(get_gpio "$CHIP" "$in")
    cleanup_gpio

    # Check Logic 0
    gpioset -m time -s 1 "$CHIP" "$out=0" >/dev/null 2>&1 &
    ACTIVE_GPIO_PID=$!
    sleep 0.15
    local low
    low=$(get_gpio "$CHIP" "$in")
    cleanup_gpio

    if [ "$high" = "1" ] && [ "$low" = "0" ]; then
        echo "  [PASS] Loopback cable verified on $label ($out -> $in)" | tee -a "$LOGFILE"
        return 0
    else
        echo "  [FAIL] Loopback cable NOT detected on $label (Expected 1/0, Got ${high:-empty}/${low:-empty})" | tee -a "$LOGFILE"
        return 1
    fi
}

if ! detect_cable "$P1_OUT" "$P1_IN" "Pair 1"; then
    echo "ERROR: Aborting - GPIO Pair 1 loopback cable not detected or faulty" | tee -a "$LOGFILE"
    FAIL_FLAG=1
fi

if [ "$FAIL_FLAG" -eq 0 ] && [ "$HAS_PAIR2" -eq 1 ]; then
    if ! detect_cable "$P2_OUT" "$P2_IN" "Pair 2"; then
        echo "ERROR: Aborting - GPIO Pair 2 loopback cable not detected or faulty" | tee -a "$LOGFILE"
        FAIL_FLAG=1
    fi
fi

# ------------------------------------------------------------------------------
# Phase 1: Test Cases (Steady High, Steady Low, 5-Cycle Rapid Toggle)
# ------------------------------------------------------------------------------
run_cases() {
    local out_line=$1
    local in_line=$2
    local name=$3
    local errs=0

    echo "--- PHASE 1: TESTING $name ($CHIP line $out_line -> $in_line) ---" | tee -a "$LOGFILE"

    # Case 1: Steady Logic HIGH
    echo "  [Case 1/3] Steady Logic HIGH..." | tee -a "$LOGFILE"
    gpioset -m time -s 1 "$CHIP" "$out_line=1" >/dev/null 2>&1 &
    ACTIVE_GPIO_PID=$!
    sleep 0.1
    local v1
    v1=$(get_gpio "$CHIP" "$in_line")
    cleanup_gpio

    if [ "$v1" = "1" ]; then
        echo "  [PASS] Logic HIGH steady (Read: 1)" | tee -a "$LOGFILE"
    else
        echo "  [FAIL] Logic HIGH failed (Expected: 1, Got: ${v1:-empty})" | tee -a "$LOGFILE"
        errs=$((errs + 1))
    fi

    # Case 2: Steady Logic LOW
    echo "  [Case 2/3] Steady Logic LOW..." | tee -a "$LOGFILE"
    gpioset -m time -s 1 "$CHIP" "$out_line=0" >/dev/null 2>&1 &
    ACTIVE_GPIO_PID=$!
    sleep 0.1
    local v0
    v0=$(get_gpio "$CHIP" "$in_line")
    cleanup_gpio

    if [ "$v0" = "0" ]; then
        echo "  [PASS] Logic LOW steady (Read: 0)" | tee -a "$LOGFILE"
    else
        echo "  [FAIL] Logic LOW failed (Expected: 0, Got: ${v0:-empty})" | tee -a "$LOGFILE"
        errs=$((errs + 1))
    fi

    # Case 3: Rapid Toggle (Exactly 5 cycles)
    echo "  [Case 3/3] Rapid Toggle (5 cycles)..." | tee -a "$LOGFILE"
    local toggle_fail=0
    for ((i=1; i<=5; i++)); do
        local target=$((i % 2))
        gpioset -m time -s 1 "$CHIP" "$out_line=$target" >/dev/null 2>&1 &
        ACTIVE_GPIO_PID=$!
        sleep 0.05
        local val
        val=$(get_gpio "$CHIP" "$in_line")
        cleanup_gpio

        if [ "$val" != "$target" ]; then
            toggle_fail=1
            echo "  [FAIL] Cycle $i failed: Sent $target, Read ${val:-empty}" | tee -a "$LOGFILE"
            break
        fi
    done

    if [ "$toggle_fail" -eq 0 ]; then
        echo "  [PASS] Completed 5 toggle cycles successfully" | tee -a "$LOGFILE"
    else
        errs=$((errs + 1))
    fi

    # Ensure pin ends in LOW state
    gpioset -m time -s 1 "$CHIP" "$out_line=0" >/dev/null 2>&1 &
    ACTIVE_GPIO_PID=$!
    sleep 0.02
    cleanup_gpio

    return "$errs"
}

if [ "$FAIL_FLAG" -eq 0 ]; then
    # Run Pair 1
    if ! run_cases "$P1_OUT" "$P1_IN" "GPIO Pair 1"; then
        echo "ERROR: GPIO Pair 1 validation failed" | tee -a "$LOGFILE"
        FAIL_FLAG=1
    fi

    # Run Pair 2 (Perception only)
    if [ "$HAS_PAIR2" -eq 1 ]; then
        if ! run_cases "$P2_OUT" "$P2_IN" "GPIO Pair 2"; then
            echo "ERROR: GPIO Pair 2 validation failed" | tee -a "$LOGFILE"
            FAIL_FLAG=1
        fi
    fi
fi

# ------------------------------------------------------------------------------
# Final Validation Result
# ------------------------------------------------------------------------------
echo "===== FINAL RESULT =====" | tee -a "$LOGFILE"
if [ "$FAIL_FLAG" -eq 0 ]; then
    echo "ALL GPIO TESTS PASSED FOR $BOARD!" | tee -a "$LOGFILE"
    echo "$SCRIPT_NAME SUCCESS @@" | tee -a "$LOGFILE"
    sync
    exit 0
else
    echo "GPIO TESTS FAILED FOR $BOARD!" | tee -a "$LOGFILE"
    echo "$SCRIPT_NAME FAIL @@" | tee -a "$LOGFILE"
    sync
    exit 1
fi
