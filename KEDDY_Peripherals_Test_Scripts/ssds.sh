#!/usr/bin/env bash
# ==============================================================================
# nvme_validation.sh - NVMe Sequential Read/Write Speed Validation
# ==============================================================================
# DESTRUCTIVE: wipes, partitions and formats every NVMe disk except the OS disk.
# Tests: SMART info, PCIe link, format/mount/unmount, sequential WRITE and READ
# speed (fio) against minimum MiB/s thresholds.
 
source HEADER
 
SCRIPT_NAME=$(basename "$0")
LOG_DIR="${LOG_DIR:-/tmp}"
mkdir -p "$LOG_DIR"
LOGFILE="$LOG_DIR/${SCRIPT_NAME}.log"
 
MOUNT_BASE="/mnt/nvme_test"
FIO_RUNTIME=15
FIO_FILE_SIZE="1G"
IODEPTH=32
WRITE_MIN_MIBPS=5100     # sequential write minimum (MiB/s)
READ_MIN_MIBPS=5500      # sequential read minimum (MiB/s)
EXPECT_LINK_SPEED="16.0" # PCIe Gen4 = 16.0 GT/s
EXPECT_LINK_WIDTH="4"    # x4
CURRENT_MOUNT=""
FAIL_FLAG=0
TESTFILE=""
DEV=""
 
echo "" > "$LOGFILE"
echo "$SCRIPT_NAME $(date)" >> "$LOGFILE"
echo "===== NVME SSD SEQUENTIAL SPEED VALIDATION (DESTRUCTIVE) =====" | tee -a "$LOGFILE"
 
# ==========================================================
# ROOT CHECK
# ==========================================================
if [ "$(id -u)" -ne 0 ]; then
    echo "ERROR: Run with sudo -E" | tee -a "$LOGFILE"
    echo "$SCRIPT_NAME FAIL @@"
    exit 1
fi
 
# ==========================================================
# CLEANUP & INTERRUPT HANDLER
# ==========================================================
cleanup() {
    if [ -n "$CURRENT_MOUNT" ] && mountpoint -q "$CURRENT_MOUNT"; then
        echo "Cleaning up active mount: $CURRENT_MOUNT..." | tee -a "$LOGFILE"
        if ! umount -f "$CURRENT_MOUNT" >> "$LOGFILE" 2>&1; then
            echo "WARNING: Force unmount failed, trying lazy unmount on $CURRENT_MOUNT..." | tee -a "$LOGFILE"
            umount -lf "$CURRENT_MOUNT" >> "$LOGFILE" 2>&1
        fi
        if ! mountpoint -q "$CURRENT_MOUNT"; then
            rm -rf "$CURRENT_MOUNT" 2>/dev/null
        fi
    fi
}
 
ctrl_c() {
    echo "" | tee -a "$LOGFILE"
    echo "ERROR: NVMe validation interrupted by user (Ctrl+C)" | tee -a "$LOGFILE"
 
    # Stop any active fio worker processes and release open files on the mount
    pkill -9 -x fio 2>/dev/null
    if [ -n "$CURRENT_MOUNT" ]; then
        fuser -km "$CURRENT_MOUNT" 2>/dev/null
        sleep 1
    fi
 
    cleanup
    echo "===== FINAL RESULT =====" | tee -a "$LOGFILE"
    echo "$SCRIPT_NAME FAIL @@" | tee -a "$LOGFILE"
    sync
    exit 1
}
trap ctrl_c INT TERM
 
# ==========================================================
# SEQUENTIAL SPEED TEST
# run_seq_test <fio-name> <rw: write|read> <min MiB/s> <label>
# Uses fio JSON output so the unit is always known (bw = KiB/s)
# ==========================================================
run_seq_test() {
    local name="$1" rw="$2" min="$3" label="$4"
    local out rc kib mibps
 
    out=$(mktemp)
    echo "--- Running Sequential ${label} test (min ${min} MiB/s) ---" | tee -a "$LOGFILE"
 
    fio --name="$name" \
        --filename="$TESTFILE" \
        --size="$FIO_FILE_SIZE" \
        --rw="$rw" \
        --bs=1M \
        --direct=1 \
        --iodepth="$IODEPTH" \
        --runtime="$FIO_RUNTIME" \
        --time_based \
        --numjobs=4 \
        --ioengine=libaio \
        --group_reporting \
        --output-format=json \
        --output="$out" 2>>"$LOGFILE"
    rc=$?
    cat "$out" >> "$LOGFILE"
 
    if [ "$rc" -ne 0 ]; then
        echo "ERROR: Sequential ${label} test failed on $DEV (fio error)" | tee -a "$LOGFILE"
        FAIL_FLAG=1
        rm -f "$out"
        return
    fi
 
    # "bw" in fio JSON is KiB/s; the unused direction is 0, so take the max
    kib=$(grep -oE '"bw"[[:space:]]*:[[:space:]]*[0-9]+' "$out" | grep -oE '[0-9]+$' | sort -n | tail -1)
    rm -f "$out"
 
    if [ -z "$kib" ]; then
        echo "ERROR: Could not read ${label} speed from fio output" | tee -a "$LOGFILE"
        FAIL_FLAG=1
        return
    fi
 
    mibps=$(awk -v k="$kib" 'BEGIN { printf("%.0f", k/1024) }')
    echo "Sequential ${label} Speed : ${mibps} MiB/s" | tee -a "$LOGFILE"
 
    if [ "$mibps" -lt "$min" ]; then
        echo "ERROR: Sequential ${label} speed ${mibps} MiB/s is below threshold (${min} MiB/s)" | tee -a "$LOGFILE"
        FAIL_FLAG=1
    else
        echo "Sequential ${label} Validation : PASS" | tee -a "$LOGFILE"
    fi
}
 
# ==========================================================
# DETECT ONLY NON-OS NVME DISKS
# ==========================================================
ROOT_DEVICE=$(findmnt -n -o SOURCE /)
ROOT_DISK=$(lsblk -no PKNAME "$ROOT_DEVICE" 2>/dev/null)
 
echo "OS/Rootfs Device : ${ROOT_DEVICE:-Unknown}" | tee -a "$LOGFILE"
echo "OS/Rootfs Disk   : ${ROOT_DISK:-Unknown}" | tee -a "$LOGFILE"
 
if [ -z "$ROOT_DISK" ]; then
    echo "ERROR: Could not determine OS/root disk. Aborting to avoid wiping the wrong drive." | tee -a "$LOGFILE"
    echo "===== FINAL RESULT =====" | tee -a "$LOGFILE"
    echo "$SCRIPT_NAME FAIL @@" | tee -a "$LOGFILE"
    sync
    exit 1
fi
 
NVME_DISKS=$(lsblk -dn -o NAME,TYPE | awk -v root="$ROOT_DISK" '$2=="disk" && $1 ~ /^nvme/ && $1 != root {print $1}')
 
if [ -z "$NVME_DISKS" ]; then
    echo "ERROR: No secondary NVMe SSDs detected" | tee -a "$LOGFILE"
    echo "===== FINAL RESULT =====" | tee -a "$LOGFILE"
    echo "$SCRIPT_NAME FAIL @@" | tee -a "$LOGFILE"
    sync
    exit 1
fi
 
echo "Detected NVMe SSDs:" | tee -a "$LOGFILE"
nvme list 2>&1 | tee -a "$LOGFILE"
echo "Write Threshold  : ${WRITE_MIN_MIBPS} MiB/s" | tee -a "$LOGFILE"
echo "Read Threshold   : ${READ_MIN_MIBPS} MiB/s" | tee -a "$LOGFILE"
 
# ==========================================================
# MAIN VALIDATION LOOP (SINGLE PASS)
# ==========================================================
IDX=1
 
for DISK in $NVME_DISKS; do
    DEV="/dev/$DISK"
 
    SIZE_BYTES=$(lsblk -b -dn -o SIZE "$DEV")
    SIZE_GB=$((SIZE_BYTES / 1024 / 1024 / 1024))
 
    echo "-------------------------------------------" | tee -a "$LOGFILE"
    echo "Validating NVMe-${IDX} : $DEV (${SIZE_GB} GB)" | tee -a "$LOGFILE"
    echo "-------------------------------------------" | tee -a "$LOGFILE"
 
    # =====================================
    # SMART / Health
    # =====================================
    echo "SMART / Health Info ($DEV):" | tee -a "$LOGFILE"
    if ! nvme smart-log "$DEV" 2>&1 | head -n 20 | tee -a "$LOGFILE"; then
        echo "WARNING: Failed to read SMART log on $DEV" | tee -a "$LOGFILE"
    fi
 
    # =====================================
    # Partition & Format (DESTRUCTIVE)
    # =====================================
    echo "Creating partition and ext4 filesystem on $DEV..." | tee -a "$LOGFILE"
 
    umount -f -l "${DEV}"* 2>/dev/null
    fuser -km "${DEV}"* 2>/dev/null
    sleep 1
    wipefs -a "$DEV" >> "$LOGFILE" 2>&1
 
    if ! parted -s "$DEV" mklabel gpt >> "$LOGFILE" 2>&1; then
        echo "ERROR: Failed to create GPT label on $DEV" | tee -a "$LOGFILE"
        FAIL_FLAG=1
        continue
    fi
 
    if ! parted -s "$DEV" mkpart primary ext4 0% 100% >> "$LOGFILE" 2>&1; then
        echo "ERROR: Failed to create partition on $DEV" | tee -a "$LOGFILE"
        FAIL_FLAG=1
        continue
    fi
 
    partprobe "$DEV" 2>/dev/null
    sleep 2
 
    PART="${DEV}p1"
 
    if [ ! -b "$PART" ]; then
        echo "ERROR: Partition node $PART not found after creation" | tee -a "$LOGFILE"
        FAIL_FLAG=1
        continue
    fi
 
    if ! mkfs.ext4 -F "$PART" >> "$LOGFILE" 2>&1; then
        echo "ERROR: mkfs.ext4 failed on $PART" | tee -a "$LOGFILE"
        FAIL_FLAG=1
        continue
    fi
 
    echo "Format Validation : PASS ($PART)" | tee -a "$LOGFILE"
 
    # =====================================
    # Mount
    # =====================================
    MOUNT_POINT="${MOUNT_BASE}_${IDX}"
    CURRENT_MOUNT="$MOUNT_POINT"
 
    mkdir -p "$MOUNT_POINT"
    if ! mount "$PART" "$MOUNT_POINT" >> "$LOGFILE" 2>&1; then
        echo "ERROR: Mount failed on $PART! Skipping to protect root filesystem." | tee -a "$LOGFILE"
        CURRENT_MOUNT=""
        FAIL_FLAG=1
        continue
    fi
 
    echo "Mount Validation  : PASS ($PART mounted on $MOUNT_POINT)" | tee -a "$LOGFILE"
 
    TESTFILE="$MOUNT_POINT/fio_testfile"
 
    # =====================================
    # PCIe link check (a Gen3 or x2 link would fail the speed test)
    # =====================================
    CTRL="${DISK%n[0-9]*}"
    LINK_SPEED=$(cat "/sys/class/nvme/${CTRL}/device/current_link_speed" 2>/dev/null)
    LINK_WIDTH=$(cat "/sys/class/nvme/${CTRL}/device/current_link_width" 2>/dev/null)
    echo "PCIe Link : ${LINK_SPEED:-Unknown}, x${LINK_WIDTH:-?}" | tee -a "$LOGFILE"
    if [[ "$LINK_SPEED" != ${EXPECT_LINK_SPEED}* ]] || [ "$LINK_WIDTH" != "$EXPECT_LINK_WIDTH" ]; then
        echo "ERROR: PCIe link is not Gen4 x4 (expected ${EXPECT_LINK_SPEED} GT/s x${EXPECT_LINK_WIDTH})" | tee -a "$LOGFILE"
        FAIL_FLAG=1
    else
        echo "PCIe Link Validation : PASS" | tee -a "$LOGFILE"
    fi
 
    # =====================================
    # FIO PERFORMANCE TESTS (SEQUENTIAL ONLY)
    # =====================================
    run_seq_test seqwrite write "$WRITE_MIN_MIBPS" "WRITE"
    run_seq_test seqread  read  "$READ_MIN_MIBPS"  "READ"
 
    # =====================================
    # Cleanup & Unmount Validation
    # =====================================
    rm -f "$TESTFILE"
    sync
 
    if ! umount "$MOUNT_POINT" >> "$LOGFILE" 2>&1; then
        echo "ERROR: Normal unmount failed on $MOUNT_POINT, attempting force unmount..." | tee -a "$LOGFILE"
        FAIL_FLAG=1
        umount -lf "$MOUNT_POINT" >> "$LOGFILE" 2>&1
    fi
 
    if mountpoint -q "$MOUNT_POINT"; then
        echo "ERROR: $MOUNT_POINT is still mounted! Skipping rm -rf for safety." | tee -a "$LOGFILE"
        FAIL_FLAG=1
    else
        rm -rf "$MOUNT_POINT"
        echo "Unmount Validation : PASS ($MOUNT_POINT)" | tee -a "$LOGFILE"
    fi
 
    CURRENT_MOUNT=""
 
    echo "NVMe-${IDX} ($DEV) validation completed" | tee -a "$LOGFILE"
    IDX=$((IDX + 1))
done
 
# ==========================================================
# FINAL RESULT
# ==========================================================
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
 