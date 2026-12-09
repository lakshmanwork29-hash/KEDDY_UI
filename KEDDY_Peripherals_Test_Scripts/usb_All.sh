#!/bin/bash
 
source HEADER
 
SCRIPT_NAME=$(basename "$0")
LOGFILE="$LOG_DIR/${SCRIPT_NAME}.log"
 
# FILE_DIR normally comes from HEADER; fall back to /tmp
FILE_DIR="${FILE_DIR:-/tmp}"
 
MNT="/mnt/usb_simple"
 
MIN_DEVICE_COUNT=2
EXPECTED_USB3_COUNT=2
DEVICE_DELAY=2
FAIL_FLAG=0
 
# ==========================================================
# PORT MAPPING (bus-port path as seen in /sys/bus/usb/devices)
#   USB-A -> 2-1
#   USB-C -> 2-2
# ==========================================================
 
PORT_ORDER=("2-1" "2-2")
 
declare -A PORT_NAME=(
    ["2-1"]="USB-A"
    ["2-2"]="USB-C"
)
 
declare -A PORT_STATE    # OK | SLOW | NOSPEED (unset = nothing found)
declare -A PORT_FAILED   # 1 if any test failed on that port
 
CURRENT_PORT=""          # e.g. "USB-A (2-1)"
CURRENT_PORT_ID=""       # e.g. "2-1"
 
mkdir -p "$MNT" "$FILE_DIR"
 
echo "" > "$LOGFILE"
echo "$SCRIPT_NAME $(date)" >> "$LOGFILE"
echo "===== TWO USB (USB-A + USB-C) MASS STORAGE MD5 VALIDATION =====" >> "$LOGFILE"
 
# ==========================================================
# LOGGING FUNCTIONS
# ==========================================================
 
log()
{
    echo "$1" | tee -a "$LOGFILE"
}
 
device_fail()
{
    local DEVICE="$1"
    local TEST="$2"
    local REASON="$3"
 
    log "FAIL: [PORT=${CURRENT_PORT:-N/A}] [DEVICE=$DEVICE] [TEST=$TEST] [REASON=$REASON]"
    FAIL_FLAG=1
 
    if [ -n "$CURRENT_PORT_ID" ]; then
        PORT_FAILED["$CURRENT_PORT_ID"]=1
    fi
}
 
# Returns the mapped port id (2-1 / 2-2) a sysfs path belongs to
get_port_id()
{
    local P
    for P in "${PORT_ORDER[@]}"; do
        if [[ "$1" == *"/$P/"* ]]; then
            echo "$P"
            return
        fi
    done
}
 
# ==========================================================
# ROOT CHECK
# ==========================================================
 
if [ "$(id -u)" -ne 0 ]; then
    echo "Run with sudo -E"
    exit 1
fi
 
# ==========================================================
# USB TOPOLOGY
# ==========================================================
 
log "Detected USB topology:"
lsusb -t 2>&1 | tee -a "$LOGFILE"
log ""
 
# ==========================================================
# DEVICE DISCOVERY (USB 2.0 / 3.x)
# ==========================================================
 
DEVICES=()
DEVICE_LABELS=()
DEVICE_PORT_IDS=()
 
for blk in /sys/block/sd*; do
 
    [ -e "$blk" ] || continue
 
    dev="/dev/$(basename "$blk")"
 
    REAL_PATH=$(readlink -f "$blk")
 
    # Check whether device belongs to USB subsystem
    if ! echo "$REAL_PATH" | grep -qi "/usb"; then
        continue
    fi
 
    # Which physical port is this disk on?
    PORT_ID=$(get_port_id "$REAL_PATH")
 
    if [ -n "$PORT_ID" ]; then
        PORT_DESC="${PORT_NAME[$PORT_ID]} ($PORT_ID)"
    else
        PORT_ID="UNMAPPED"
        PORT_DESC="UNMAPPED PORT"
    fi
 
    # Use whole disk. Fall back to partition 1 if no filesystem
    DEVICE_NODE="$dev"
 
    if [ -z "$(blkid -o value -s TYPE "$dev" 2>/dev/null)" ] && [ -b "${dev}1" ]; then
        DEVICE_NODE="${dev}1"
    fi
 
    SEARCH_PATH="$REAL_PATH"
    SPEED=""
 
    while [ "$SEARCH_PATH" != "/" ]; do
 
        if [ -f "$SEARCH_PATH/speed" ]; then
            SPEED=$(cat "$SEARCH_PATH/speed" 2>/dev/null)
            break
        fi
 
        SEARCH_PATH=$(dirname "$SEARCH_PATH")
 
    done
 
    SPEED_INT="${SPEED%.*}"
 
    if [ -z "$SPEED_INT" ] || [[ ! "$SPEED_INT" =~ ^[0-9]+$ ]]; then
        log "WARNING: Could not determine speed for $DEVICE_NODE on $PORT_DESC"
        PORT_STATE["$PORT_ID"]="NOSPEED"
        continue
    fi
 
    if [ "$SPEED_INT" -ge 20000 ]; then
 
        DEVICES+=("$DEVICE_NODE")
        DEVICE_LABELS+=("USB 3.2 Gen 2x2 (${SPEED} Mbps)")
        DEVICE_PORT_IDS+=("$PORT_ID")
        PORT_STATE["$PORT_ID"]="OK"
 
    elif [ "$SPEED_INT" -ge 10000 ]; then
 
        DEVICES+=("$DEVICE_NODE")
        DEVICE_LABELS+=("USB 3.2 Gen 2 (${SPEED} Mbps)")
        DEVICE_PORT_IDS+=("$PORT_ID")
        PORT_STATE["$PORT_ID"]="OK"
 
    elif [ "$SPEED_INT" -ge 5000 ]; then
 
        DEVICES+=("$DEVICE_NODE")
        DEVICE_LABELS+=("USB 3.2 Gen 1 (${SPEED} Mbps)")
        DEVICE_PORT_IDS+=("$PORT_ID")
        PORT_STATE["$PORT_ID"]="OK"
 
    else
 
        log "WARNING: Ignoring $DEVICE_NODE on $PORT_DESC (${SPEED} Mbps is below USB 3.2 speed)"
        PORT_STATE["$PORT_ID"]="SLOW"
 
    fi
 
done
 
DEVICE_COUNT=${#DEVICES[@]}
 
log "USB 3.2 Devices : $DEVICE_COUNT"
 
# ==========================================================
# PORT PRESENCE CHECK (tells exactly which port is missing)
# ==========================================================
 
for P in "${PORT_ORDER[@]}"; do
 
    CURRENT_PORT="${PORT_NAME[$P]} ($P)"
    CURRENT_PORT_ID="$P"
 
    case "${PORT_STATE[$P]}" in
 
        OK)
            log "PASS: [PORT=$CURRENT_PORT] [TEST=PORT_DETECT]"
            ;;
 
        SLOW)
            device_fail "N/A" "PORT_DETECT" "Device found but link speed is below USB 3.2"
            ;;
 
        NOSPEED)
            device_fail "N/A" "PORT_DETECT" "Device found but link speed could not be read"
            ;;
 
        *)
            if [ -d "/sys/bus/usb/devices/$P" ]; then
                device_fail "N/A" "PORT_DETECT" "USB device enumerated on port but no mass-storage disk (device not working)"
            else
                device_fail "N/A" "PORT_DETECT" "No device detected on port (not connected or port not working)"
            fi
            ;;
 
    esac
 
done
 
CURRENT_PORT=""
CURRENT_PORT_ID=""
 
# ==========================================================
# VALIDATION CHECK
# ==========================================================
 
if [ "$DEVICE_COUNT" -ne "$EXPECTED_USB3_COUNT" ]; then
 
    log "ERROR: Exactly $EXPECTED_USB3_COUNT USB 3.2 devices required. Detected: $DEVICE_COUNT"
 
    FAIL_FLAG=1
 
fi
 
if [ "$DEVICE_COUNT" -lt "$MIN_DEVICE_COUNT" ]; then
 
    log "ERROR: Minimum $MIN_DEVICE_COUNT devices required"
 
    FAIL_FLAG=1
 
fi
 
log "Detected Devices : $DEVICE_COUNT"
 
# ==========================================================
# MAIN EXECUTION LOOP
# ==========================================================
 
for i in "${!DEVICES[@]}"; do
 
    DEVICE="${DEVICES[$i]}"
    LABEL="${DEVICE_LABELS[$i]}"
 
    CURRENT_PORT_ID="${DEVICE_PORT_IDS[$i]}"
 
    if [ -n "${PORT_NAME[$CURRENT_PORT_ID]}" ]; then
        CURRENT_PORT="${PORT_NAME[$CURRENT_PORT_ID]} ($CURRENT_PORT_ID)"
    else
        CURRENT_PORT="UNMAPPED PORT"
    fi
 
    log "---------------------------------"
    log "Testing Device : $DEVICE ($LABEL) on $CURRENT_PORT"
 
    # ------------------------------------------------------
    # UNMOUNT EXISTING DEVICE
    # ------------------------------------------------------
 
    umount "$DEVICE" 2>/dev/null
 
    if findmnt -rn -S "$DEVICE" >/dev/null; then
 
        if ! umount -lf "$DEVICE" 2>/dev/null; then
            device_fail "$DEVICE" "UNMOUNT" "Unable to unmount existing device"
            continue
        fi
 
    fi
 
    if mountpoint -q "$MNT"; then
 
        if ! umount "$MNT" 2>/dev/null; then
            device_fail "$DEVICE" "UNMOUNT" "Unable to unmount $MNT"
            continue
        fi
 
    fi
 
    # ------------------------------------------------------
    # FILESYSTEM DETECTION
    # ------------------------------------------------------
 
    FS_TYPE=$(blkid -o value -s TYPE "$DEVICE" 2>/dev/null)
 
    log "Detected FS: $FS_TYPE"
 
    case "$FS_TYPE" in
 
        exfat)
            MOUNT_OUTPUT=$(mount.exfat-fuse "$DEVICE" "$MNT" 2>&1)
            MOUNT_STATUS=$?
            ;;
 
        vfat|ext4|ntfs)
            MOUNT_OUTPUT=$(mount -t "$FS_TYPE" "$DEVICE" "$MNT" 2>&1)
            MOUNT_STATUS=$?
            ;;
 
        *)
            device_fail "$DEVICE" "FILESYSTEM" "Unsupported filesystem: $FS_TYPE"
            continue
            ;;
 
    esac
 
    if [ "$MOUNT_STATUS" -ne 0 ]; then
        device_fail "$DEVICE" "MOUNT" "$MOUNT_OUTPUT"
        continue
    fi
 
    sleep 1
 
    # ------------------------------------------------------
    # STRICT MOUNT VALIDATION
    # ------------------------------------------------------
 
    MOUNT_SRC=$(findmnt -n -o SOURCE --target "$MNT" 2>/dev/null)
 
    if [ -z "$MOUNT_SRC" ]; then
        device_fail "$DEVICE" "MOUNT_VALIDATION" "No mounted source found"
        umount "$MNT" 2>/dev/null
        continue
    fi
 
    if [ ! -b "$MOUNT_SRC" ] || [ "$(readlink -f "$MOUNT_SRC")" != "$(readlink -f "$DEVICE")" ]; then
 
        device_fail "$DEVICE" "MOUNT_VALIDATION" "Mounted source mismatch: $MOUNT_SRC"
 
        umount "$MNT" 2>/dev/null
        continue
 
    fi
 
    if ! mountpoint -q "$MNT"; then
 
        device_fail "$DEVICE" "MOUNT_VALIDATION" "$MNT is not a mountpoint"
 
        continue
 
    fi
 
    log "PASS: [PORT=$CURRENT_PORT] [DEVICE=$DEVICE] [TEST=MOUNT_VALIDATION]"
 
    sleep 1
 
    # ------------------------------------------------------
    # UNIQUE FILE GENERATION
    # ------------------------------------------------------
 
    UNIQUE_FILE="$FILE_DIR/usb_test_${i}_$(date +%s%N).bin"
 
    if ! head -c 1M </dev/urandom > "$UNIQUE_FILE"; then
 
        device_fail "$DEVICE" "FILE_GENERATION" "Unable to generate test file"
 
        rm -f "$UNIQUE_FILE"
        umount "$MNT" 2>/dev/null
        continue
 
    fi
 
    SRC_MD5=$(md5sum "$UNIQUE_FILE" | awk '{print $1}')
 
    log "SRC_MD5 : $SRC_MD5"
 
    BASENAME=$(basename "$UNIQUE_FILE")
    DST_FILE="$MNT/$BASENAME"
 
    # ------------------------------------------------------
    # COPY TO USB
    # ------------------------------------------------------
 
    if ! cp "$UNIQUE_FILE" "$DST_FILE" >> "$LOGFILE" 2>&1; then
 
        device_fail "$DEVICE" "WRITE" "Copy to USB failed"
 
        rm -f "$UNIQUE_FILE"
        umount "$MNT" 2>/dev/null
        continue
 
    fi
 
    # Flush pending writes
    sync
 
    # ------------------------------------------------------
    # VERIFY MD5
    # ------------------------------------------------------
 
    if [ ! -f "$DST_FILE" ]; then
 
        device_fail "$DEVICE" "MD5_VALIDATION" "File not found on USB"
 
    else
 
        DST_MD5=$(md5sum "$DST_FILE" | awk '{print $1}')
 
        log "DST_MD5 : $DST_MD5"
 
        if [ "$SRC_MD5" = "$DST_MD5" ]; then
 
            log "PASS: [PORT=$CURRENT_PORT] [DEVICE=$DEVICE] [TEST=MD5_VALIDATION]"
 
        else
 
            device_fail "$DEVICE" "MD5_VALIDATION" "Hash mismatch"
 
        fi
 
    fi
 
    # ------------------------------------------------------
    # READ BACK VALIDATION
    # ------------------------------------------------------
 
    READ_BACK_FILE="$FILE_DIR/readback_$BASENAME"
 
    sync
 
    if ! cp "$DST_FILE" "$READ_BACK_FILE" >> "$LOGFILE" 2>&1; then
 
        device_fail "$DEVICE" "READ_BACK" "Read-back copy failed"
 
    else
 
        READ_MD5=$(md5sum "$READ_BACK_FILE" | awk '{print $1}')
 
        log "READ_MD5 : $READ_MD5"
 
        if [ "$SRC_MD5" = "$READ_MD5" ]; then
 
            log "PASS: [PORT=$CURRENT_PORT] [DEVICE=$DEVICE] [TEST=READ_BACK_MD5]"
 
        else
 
            device_fail "$DEVICE" "READ_BACK_MD5" "Hash mismatch"
 
        fi
 
    fi
 
    rm -f "$READ_BACK_FILE"
 
    # ------------------------------------------------------
    # CLEANUP
    # ------------------------------------------------------
 
    rm -f "$DST_FILE" "$UNIQUE_FILE"
 
    sync
 
    if ! umount "$MNT" >> "$LOGFILE" 2>&1; then
 
        device_fail "$DEVICE" "CLEANUP" "Unable to unmount $MNT"
 
    else
 
        log "PASS: [PORT=$CURRENT_PORT] [DEVICE=$DEVICE] [TEST=UNMOUNT]"
 
    fi
 
    if findmnt -rn -S "$DEVICE" >/dev/null; then
 
        if ! umount -lf "$DEVICE" 2>/dev/null; then
            device_fail "$DEVICE" "CLEANUP" "Device still mounted"
        fi
 
    fi
 
    log "Sleeping ${DEVICE_DELAY}s..."
    sleep "$DEVICE_DELAY"
 
done
 
CURRENT_PORT=""
CURRENT_PORT_ID=""
 
# ==========================================================
# REMOVE MOUNT DIRECTORY
# ==========================================================
 
if [ -z "$MNT" ] || [ "$MNT" = "/" ]; then
 
    log "ERROR: Invalid mount path"
    FAIL_FLAG=1
 
elif mountpoint -q "$MNT"; then
 
    log "ERROR: $MNT is still mounted, not removing it"
    FAIL_FLAG=1
 
else
 
    if rm -rf "$MNT"; then
        log "Mount point $MNT removed successfully"
    else
        log "Mount point removal failed"
        FAIL_FLAG=1
    fi
 
fi
 
# ==========================================================
# FINAL RESULT
# ==========================================================
 
log "================================="
log "USB DEVICE TEST SUMMARY"
log "================================="
 
log "Expected USB Devices : $EXPECTED_USB3_COUNT"
log "Detected USB Devices : $DEVICE_COUNT"
 
for P in "${PORT_ORDER[@]}"; do
 
    if [ "${PORT_STATE[$P]}" = "OK" ] && [ -z "${PORT_FAILED[$P]}" ]; then
        log "${PORT_NAME[$P]} ($P) : PASS"
    else
        log "${PORT_NAME[$P]} ($P) : FAIL"
    fi
 
done
 
if [ "$FAIL_FLAG" -eq 0 ]; then
 
    log "===== FINAL RESULT ====="
    echo "$SCRIPT_NAME SUCCESS @@"
    sync
    exit 0
 
else
 
    log "===== FINAL RESULT ====="
    echo "$SCRIPT_NAME FAIL @@"
    sync
    exit 1
 
fi
 