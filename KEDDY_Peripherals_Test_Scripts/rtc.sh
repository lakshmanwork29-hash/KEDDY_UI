#!/usr/bin/env bash
# ==============================================================================
# rtc.sh - KION Carrier Board RTC Retention & Battery Validation
# ==============================================================================

source HEADER

# ------------------------------------------------------------------------------
# Logging & Validation Configuration
# ------------------------------------------------------------------------------
SCRIPT_NAME=$(basename "$0")
LOG_DIR="${LOG_DIR:-/tmp}"
LOGFILE="$LOG_DIR/${SCRIPT_NAME}.log"

TARGET_TZ="Asia/Kolkata"
BASE_DIR="/var/lib/rtc_test"
BASE_FILE="$BASE_DIR/rtc_baseline_epoch.txt"
BASE_STR_FILE="$BASE_DIR/rtc_baseline_hwclock.txt"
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
echo "===== KION RTC RETENTION & BATTERY VALIDATION =====" | tee -a "$LOGFILE"

# ------------------------------------------------------------------------------
# Root Privilege Check
# ------------------------------------------------------------------------------
if [ "$(id -u)" -ne 0 ]; then
    echo "ERROR: Run with sudo -E" | tee -a "$LOGFILE"
    echo "$SCRIPT_NAME FAIL @@" | tee -a "$LOGFILE"
    exit 1
fi

# Validate baseline directory creation and write permissions
if ! mkdir -p "$BASE_DIR" >> "$LOGFILE" 2>&1 || [ ! -w "$BASE_DIR" ]; then
    echo "ERROR: Baseline directory '$BASE_DIR' cannot be created or is not writable" | tee -a "$LOGFILE"
    echo "===== FINAL RESULT =====" | tee -a "$LOGFILE"
    echo "$SCRIPT_NAME FAIL @@" | tee -a "$LOGFILE"
    sync
    exit 1
fi

# ------------------------------------------------------------------------------
# 1. Hardware RTC Presence Check & UTC Epoch Extraction
# ------------------------------------------------------------------------------
if ! hwclock --show --utc >/dev/null 2>&1; then
    echo "ERROR: Hardware RTC device (/dev/rtc0) not responding" | tee -a "$LOGFILE"
    echo "===== FINAL RESULT =====" | tee -a "$LOGFILE"
    echo "$SCRIPT_NAME FAIL @@" | tee -a "$LOGFILE"
    sync
    exit 1
fi

RTC_NOW_STR=$(hwclock --show --utc 2>/dev/null)
RTC_NOW_EPOCH=$(date -u -d "$(echo "$RTC_NOW_STR" | awk -F'.' '{print $1}')" +%s 2>/dev/null)

if [[ ! "$RTC_NOW_EPOCH" =~ ^[0-9]+$ ]]; then
    echo "ERROR: Failed to parse valid UTC epoch from current RTC '$RTC_NOW_STR'" | tee -a "$LOGFILE"
    echo "===== FINAL RESULT =====" | tee -a "$LOGFILE"
    echo "$SCRIPT_NAME FAIL @@" | tee -a "$LOGFILE"
    sync
    exit 1
fi

echo "Hardware RTC   : Present ($RTC_NOW_STR UTC)" | tee -a "$LOGFILE"

# ------------------------------------------------------------------------------
# 2. Timezone Configuration
# ------------------------------------------------------------------------------
CUR_TZ=$(timedatectl show -p Timezone --value 2>/dev/null)
if [ "$CUR_TZ" != "$TARGET_TZ" ]; then
    echo "Updating timezone from '$CUR_TZ' to '$TARGET_TZ'..." | tee -a "$LOGFILE"
    if ! timedatectl set-timezone "$TARGET_TZ" >> "$LOGFILE" 2>&1; then
        echo "ERROR: Failed to set timezone to '$TARGET_TZ'" | tee -a "$LOGFILE"
        echo "===== FINAL RESULT =====" | tee -a "$LOGFILE"
        echo "$SCRIPT_NAME FAIL @@" | tee -a "$LOGFILE"
        sync
        exit 1
    fi
fi
echo "Active Timezone: $(timedatectl show -p Timezone --value)" | tee -a "$LOGFILE"

# ------------------------------------------------------------------------------
# 3. Stage 1: Initial RTC Calibration & Latch (First Run)
# ------------------------------------------------------------------------------
if [ ! -f "$BASE_FILE" ]; then
    echo "--- STAGE 1: INITIAL RTC CALIBRATION & LATCH ---" | tee -a "$LOGFILE"
    echo "Synchronizing system clock into hardware RTC registers (UTC)..." | tee -a "$LOGFILE"

    if ! hwclock -w --utc >> "$LOGFILE" 2>&1; then
        echo "ERROR: Failed to write system clock to hardware RTC" | tee -a "$LOGFILE"
        FAIL_FLAG=1
    else
        RTC_LATCHED_STR=$(hwclock --show --utc 2>/dev/null)
        RTC_LATCHED_EPOCH=$(date -u -d "$(echo "$RTC_LATCHED_STR" | awk -F'.' '{print $1}')" +%s 2>/dev/null)

        if [[ ! "$RTC_LATCHED_EPOCH" =~ ^[0-9]+$ ]]; then
            echo "ERROR: Failed to parse valid UTC epoch from latched RTC '$RTC_LATCHED_STR'" | tee -a "$LOGFILE"
            FAIL_FLAG=1
        else
            if ! echo "$RTC_LATCHED_EPOCH" > "$BASE_FILE" 2>>"$LOGFILE" || [ ! -s "$BASE_FILE" ]; then
                echo "ERROR: Failed to write baseline epoch file '$BASE_FILE'" | tee -a "$LOGFILE"
                FAIL_FLAG=1
            fi

            if ! echo "$RTC_LATCHED_STR" > "$BASE_STR_FILE" 2>>"$LOGFILE" || [ ! -s "$BASE_STR_FILE" ]; then
                echo "ERROR: Failed to write baseline string file '$BASE_STR_FILE'" | tee -a "$LOGFILE"
                FAIL_FLAG=1
            fi

            # Roll back partial baseline files so next run cleanly restarts Stage 1
            if [ "$FAIL_FLAG" -ne 0 ]; then
                echo "Cleaning up partial baseline files..." | tee -a "$LOGFILE"
                if ! rm -f "$BASE_FILE" "$BASE_STR_FILE" 2>>"$LOGFILE" || [ -e "$BASE_FILE" ] || [ -e "$BASE_STR_FILE" ]; then
                    echo "ERROR: Failed to clean up partial baseline files ('$BASE_FILE', '$BASE_STR_FILE')" | tee -a "$LOGFILE"
                    FAIL_FLAG=1
                    
                fi
            else
                sync
                echo "Current System Time : $(date)" | tee -a "$LOGFILE"
                echo "Latched RTC Time    : $RTC_LATCHED_STR UTC ($RTC_LATCHED_EPOCH)" | tee -a "$LOGFILE"
                echo "================================================================" | tee -a "$LOGFILE"
                echo " STAGE 1 COMPLETED: BASELINE SAVED" | tee -a "$LOGFILE"
                echo " 1. Turn off main power to the KION board." | tee -a "$LOGFILE"
                echo " 2. Leave power disconnected for 10 to 15 minutes." | tee -a "$LOGFILE"
                echo " 3. Power ON and re-run: sudo -E ./peripheral_test.sh --rtc" | tee -a "$LOGFILE"
                echo "================================================================" | tee -a "$LOGFILE"
            fi
        fi
    fi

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
fi

# ------------------------------------------------------------------------------
# 4. Stage 2: Post-Power-Off Retention Verification (Second Run)
# ------------------------------------------------------------------------------
echo "--- STAGE 2: POST-POWER-OFF RETENTION CHECK ---" | tee -a "$LOGFILE"

RTC_BEFORE_EPOCH=$(tr -d '[:space:]' < "$BASE_FILE" 2>/dev/null)
RTC_BEFORE_STR=$(cat "$BASE_STR_FILE" 2>/dev/null || echo "N/A")

if [[ ! "$RTC_BEFORE_EPOCH" =~ ^[0-9]+$ ]]; then
    echo "ERROR: Baseline epoch file '$BASE_FILE' is missing, empty, or corrupted ('$RTC_BEFORE_EPOCH')" | tee -a "$LOGFILE"
    FAIL_FLAG=1
else
    DIFF_SEC=$((RTC_NOW_EPOCH - RTC_BEFORE_EPOCH))

    echo "RTC Timestamp Before Power-Off : $RTC_BEFORE_STR UTC ($RTC_BEFORE_EPOCH)" | tee -a "$LOGFILE"
    echo "RTC Timestamp After Power-On   : $RTC_NOW_STR UTC ($RTC_NOW_EPOCH)" | tee -a "$LOGFILE"

    if [ "$DIFF_SEC" -gt 0 ]; then
        DIFF_MIN=$((DIFF_SEC / 60))
        DIFF_REM_SEC=$((DIFF_SEC % 60))
        echo "RTC Retention  : PASS (advanced by ${DIFF_MIN} min ${DIFF_REM_SEC} sec)" | tee -a "$LOGFILE"

        # Cleanup baseline so the next execution starts fresh
        if ! rm -f "$BASE_FILE" "$BASE_STR_FILE" >> "$LOGFILE" 2>&1 || [ -e "$BASE_FILE" ] || [ -e "$BASE_STR_FILE" ]; then
            echo "ERROR: Failed to remove baseline files ('$BASE_FILE', '$BASE_STR_FILE')" | tee -a "$LOGFILE"
            FAIL_FLAG=1
        else
            echo "Baseline Cleanup : PASS (next test will initiate a new cycle)" | tee -a "$LOGFILE"
        fi
    else
        echo "ERROR: RTC did not retain time properly (delta: ${DIFF_SEC}s)" | tee -a "$LOGFILE"
        echo "ERROR: Check battery coin-cell voltage and VDD_RTC connections." | tee -a "$LOGFILE"
        FAIL_FLAG=1
    fi
fi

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
