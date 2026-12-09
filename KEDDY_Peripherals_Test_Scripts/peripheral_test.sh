#!/usr/bin/env bash
# ==============================================================================
# peripheral_test.sh - Master Safety & Perception Hardware Validation Launcher
# ==============================================================================
 
 source HEADER
TITLE="SAFETY_PERCEPTION_PERIPHERALS_AUTOMATION"
SCRIPT_NAME=$(basename "$0")
 
 
LOGFILE="$LOG_DIR/${SCRIPT_NAME}.log"
 
FAIL_FLAG=0
SUMMARY_RESULTS=()
 
wr() { [ -w "$2" ] && echo "$1" > "$2" 2>/dev/null; }
rd() { cat "$1" 2>/dev/null || echo "n/a"; }
 
echo "" > "$LOGFILE"
echo "$SCRIPT_NAME $(date)" >> "$LOGFILE"
echo "===== $TITLE =====" | tee -a "$LOGFILE"
 
if [ "$(id -u)" -ne 0 ]; then
    echo "ERROR: Root privileges required. Run with sudo -E" | tee -a "$LOGFILE"
    echo "$SCRIPT_NAME FAIL @@"
    exit 1
fi
 
ctrl_c() {
    echo "" | tee -a "$LOGFILE"
    echo "ERROR: Master validation launcher interrupted by user (Ctrl+C)" | tee -a "$LOGFILE"
    echo "===== FINAL RESULT =====" | tee -a "$LOGFILE"
    echo "$SCRIPT_NAME FAIL @@" | tee -a "$LOGFILE"
    sync
    exit 1
}
trap ctrl_c INT TERM
 
set_dmafq() {
    local g
    g=$(readlink -f "$1/iommu_group" 2>/dev/null)
    if [ -d "$g" ]; then
        wr DMA-FQ "$g/type" || true
        echo "    IOMMU group $(basename "$g") type -> $(rd "$g/type")" | tee -a "$LOGFILE"
    fi
}
 
tune_queue() {
    local q=/sys/block/$1/queue
    wr none "$q/scheduler"
    wr 2 "$q/rq_affinity"
    wr 0 "$q/iostats"
    wr 0 "$q/add_random"
    echo "    Queue $1: scheduler=[$(rd "$q/scheduler")], rq_affinity=$(rd "$q/rq_affinity")" | tee -a "$LOGFILE"
}
 
show_help() {
    echo ""
    echo "========================================="
    echo " $TITLE"
    echo "========================================="
    echo ""
    echo "Usage:"
    echo "  sudo -E ./peripheral_test.sh [OPTION]"
    echo ""
    echo "Note: Only ONE option can be selected at a time."
    echo ""
    echo "Available Options:"
    echo "  --auto                 Run full peripheral suite and optimizations sequentially"
    echo "  --boost                Run hardware performance tuning only (Clocks/Storage/10G)"
    echo "  --usb                  Run USB test only"
    echo "  --rtc                  Run RTC test only (Perception only)"
    echo "  --ssd                  Run SSD test only"
    echo "  --ufs                  Run UFS test only (DESTRUCTIVE)"
    echo "  --gpio                 Run GPIO test only"
    echo "  --10g                  Run 10G test only"
    echo "  --lidar                Run LiDAR loopback test only"
    echo "  --lidar-backup         Cleanup LiDAR namespaces only"
    echo "  --ethercat             Run EtherCAT test only (Safety only)"
    echo "  --hdmi                 runs HDMI test "
    echo "  --hdmi-off             ends HDMI test "
    echo "  --help, -h             Show this help menu"
    echo ""
}
 
if [ $# -eq 0 ]; then
    ACTION="auto"
elif [ $# -gt 1 ]; then
    echo "ERROR: Only one option can be entered at a time." | tee -a "$LOGFILE"
    show_help
    exit 1
else
    case "$1" in
        --help|-h)
            show_help
            exit 0
            ;;
        --auto)         ACTION="auto" ;;
        --boost)        ACTION="boost" ;;
        --usb)          ACTION="usb" ;;
        --rtc)          ACTION="rtc" ;;
        --ssd)          ACTION="ssd" ;;
        --ufs)          ACTION="ufs" ;;
        --gpio)         ACTION="gpio" ;;
        --10g)          ACTION="10g" ;;
        --lidar)        ACTION="lidar" ;;
        --lidar-backup) ACTION="lidar-backup" ;;
        --ethercat)     ACTION="ethercat" ;;
        --hdmi)         ACTION="hdmi" ;;
        --hdmi-off)     ACTION="hdmi-off" ;;
        *)
            echo "ERROR: Unknown option: $1" | tee -a "$LOGFILE"
            show_help
            exit 1
            ;;
    esac
fi
 
BASE_DIR="$(cd "$(dirname "$0")" && pwd)"
 
USB_SCRIPT="$BASE_DIR/usb_All.sh"
SSD_SCRIPT="$BASE_DIR/ssds.sh"
UFS_SCRIPT="$BASE_DIR/ufs.sh"
RTC_SCRIPT="$BASE_DIR/rtc.sh"
TEN_G_SCRIPT="$BASE_DIR/test_10g.sh"
LIDAR_SAFETY_SCRIPT="$BASE_DIR/safety_lidar_loopback.sh"
LIDAR_PERCEPTION_SCRIPT="$BASE_DIR/perception_lidar_loopback.sh"
GPIO_SCRIPT="$BASE_DIR/gpio_loopback.sh"
HDMI_SCRIPT="$BASE_DIR/HDMI.sh"
ETHERCAT_SCRIPT="$BASE_DIR/ethercat_test.sh"
 
echo "========================================="
echo " $TITLE"
echo " Action: --$ACTION"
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
        echo "$SCRIPT_NAME FAIL @@" | tee -a "$LOGFILE"
        exit 1
        ;;
esac
 
echo "Action         : --$ACTION" | tee -a "$LOGFILE"
echo "Selected Board : $BOARD" | tee -a "$LOGFILE"
echo "Log Directory  : $LOG_DIR" | tee -a "$LOGFILE"
 
run_subtest() {
    local LABEL="$1"
    local FILE="$2"
    shift 2
 
    if [ ! -f "$FILE" ]; then
        echo "ERROR: Missing $LABEL script: $FILE" | tee -a "$LOGFILE"
        SUMMARY_RESULTS+=("$LABEL : FAIL (Missing Script)")
        FAIL_FLAG=1
        return 1
    fi
 
    chmod +x "$FILE"
    echo ">>> Starting $LABEL ($FILE)..." | tee -a "$LOGFILE"
 
    if bash "$FILE" "$@"; then
        echo "<<< $LABEL : PASS" | tee -a "$LOGFILE"
        SUMMARY_RESULTS+=("$LABEL : PASS")
        return 0
    else
        echo "<<< $LABEL : FAIL" | tee -a "$LOGFILE"
        SUMMARY_RESULTS+=("$LABEL : FAIL")
        FAIL_FLAG=1
        return 1
    fi
}
 
do_lidar_backup() {
    if [ "$BOARD" = "safety" ]; then
        run_subtest "Safety LiDAR Backup" "$LIDAR_SAFETY_SCRIPT" --lidar-backup
    else
        run_subtest "Perception LiDAR Backup" "$LIDAR_PERCEPTION_SCRIPT" --lidar-backup
    fi
}
 
do_boost() {
    echo "=========================================" | tee -a "$LOGFILE"
    echo " APPLYING PERFORMANCE BOOSTS ($BOARD)" | tee -a "$LOGFILE"
    echo "=========================================" | tee -a "$LOGFILE"
 
    echo "[1/4] Clocks & Power Mode" | tee -a "$LOGFILE"
    if command -v jetson_clocks >/dev/null 2>&1; then
        jetson_clocks >> "$LOGFILE" 2>&1 || echo "WARNING: jetson_clocks returned non-zero" | tee -a "$LOGFILE"
    fi
    if command -v nvpmodel >/dev/null 2>&1; then
        nvpmodel -q 2>/dev/null | head -n1 | tee -a "$LOGFILE"
    fi
 
    echo "[2/4] Network Buffers Optimization" | tee -a "$LOGFILE"
    sysctl -w net.core.wmem_max=268435456 >/dev/null
    sysctl -w net.core.wmem_default=16777216 >/dev/null
    sysctl -w net.core.rmem_max=268435456 >/dev/null
    sysctl -w net.ipv4.tcp_rmem="4096 131072 268435456" >/dev/null
    sysctl -w net.ipv4.tcp_wmem="4096 131072 268435456" >/dev/null
    sysctl -w net.core.netdev_max_backlog=250000 >/dev/null
 
    echo "[3/4] Interface Tuning & Hardware Offloads" | tee -a "$LOGFILE"
    if [ "$BOARD" = "safety" ]; then
        NET_IFACE="mgbe0_0"
        NM_CONN="Profile 1"
    else
        NET_IFACE="eno1"
        NM_CONN="Wired connection 4"
    fi
 
    if ip link show "$NET_IFACE" >/dev/null 2>&1; then
        # Set MTU 9000 persistently in NetworkManager and kernel
        nmcli connection modify "$NM_CONN" 802-3-ethernet.mtu 9000 2>/dev/null || true
        nmcli connection down "$NM_CONN" 2>/dev/null || true
        ip link set "$NET_IFACE" down 2>/dev/null || true
        ip link set "$NET_IFACE" mtu 9000 2>/dev/null || true
        nmcli connection up "$NM_CONN" 2>/dev/null || true
        ip link set "$NET_IFACE" up 2>/dev/null || true
 
        # Offloads & Descriptors
        ethtool -K "$NET_IFACE" tso on gso on gro on rx on tx on 2>/dev/null || true
        MAX_RX=$(ethtool -g "$NET_IFACE" 2>/dev/null | awk '/Pre-set maximums/,/Current hardware settings/' | awk '/RX:/{print $2}' | head -n1)
        [ -n "$MAX_RX" ] && [ "$MAX_RX" -gt 0 ] && ethtool -G "$NET_IFACE" rx "$MAX_RX" 2>/dev/null || true
 
        # Threaded NAPI & SMMU DMA-FQ
        wr 1 "/sys/class/net/$NET_IFACE/threaded"
        if [ -e "/sys/class/net/$NET_IFACE/device/iommu_group" ]; then
            NET_GROUP=$(basename "$(readlink /sys/class/net/$NET_IFACE/device/iommu_group)")
            echo DMA-FQ | tee "/sys/kernel/iommu_groups/$NET_GROUP/type" >/dev/null 2>&1 || true
        fi
 
        # Steer IRQs to cores 2 & 3
        for irq in $(grep -E "$NET_IFACE|ether_qos" /proc/interrupts 2>/dev/null | awk -F: '{print $1}' | tr -d ' '); do
            echo "0c" > "/proc/irq/$irq/smp_affinity" 2>/dev/null || true
        done
        echo "    $NET_IFACE MTU: $(rd /sys/class/net/$NET_IFACE/mtu), Threaded: $(rd /sys/class/net/$NET_IFACE/threaded)" | tee -a "$LOGFILE"
    else
        echo "WARNING: Interface $NET_IFACE not found during boost" | tee -a "$LOGFILE"
    fi
 
    echo "[4/4] Storage Subsystem Tuning" | tee -a "$LOGFILE"
    ROOT_SRC=$(findmnt -n -o SOURCE / 2>/dev/null)
    ROOT_PK=$(lsblk -no PKNAME "$ROOT_SRC" 2>/dev/null | head -n1)
    ROOT_BASE=$(basename "$ROOT_SRC")
 
    FOUND_NVME=0
    for d in /sys/block/nvme*n*; do
        [ -e "$d" ] || continue
        DEV_NAME=$(basename "$d")
 
        if [ "$DEV_NAME" = "$ROOT_PK" ] || [ "$DEV_NAME" = "$ROOT_BASE" ]; then
            echo "    NVMe ($DEV_NAME): Root disk detected -> skipping queue tuning" | tee -a "$LOGFILE"
            continue
        fi
 
        FOUND_NVME=1
        NVME_PCI=$(readlink -f "/sys/block/$DEV_NAME/device/device" 2>/dev/null)
        [ -d "$NVME_PCI" ] && set_dmafq "$NVME_PCI"
        wr on "$NVME_PCI/power/control"
        tune_queue "$DEV_NAME"
        echo "    Boosted NVMe ($DEV_NAME) link: $(rd "$NVME_PCI/current_link_speed") x$(rd "$NVME_PCI/current_link_width")" | tee -a "$LOGFILE"
    done
 
    [ "$FOUND_NVME" -eq 0 ] && echo "    No non-root NVMe drives found to boost." | tee -a "$LOGFILE"
    SUMMARY_RESULTS+=("Performance Boost ($BOARD) : DONE")
}
 
do_lidar() {
    if [ "$BOARD" = "safety" ]; then
        run_subtest "Safety LiDAR Loopback" "$LIDAR_SAFETY_SCRIPT"
    else
        run_subtest "Perception LiDAR Loopback" "$LIDAR_PERCEPTION_SCRIPT"
    fi
}
 
do_usb() {
    run_subtest "USB Validation" "$USB_SCRIPT"
}
 
 
do_hdmi() {
    run_subtest "HDMI Video ON ($BOARD)" "$HDMI_SCRIPT" ON
}
 
do_hdmi_off() {
    run_subtest "HDMI Video OFF ($BOARD)" "$HDMI_SCRIPT" OFF
}
 
do_rtc() {
    if [ "$BOARD" = "perception" ]; then
        run_subtest "RTC Validation" "$RTC_SCRIPT"
    else
        echo "RTC test is only applicable for Perception board. Skipping." | tee -a "$LOGFILE"
    fi
}
 
do_ethercat() {
    if [ "$BOARD" = "safety" ]; then
        run_subtest "EtherCAT Validation" "$ETHERCAT_SCRIPT"
    else
        echo "EtherCAT test is only applicable for Safety board. Skipping." | tee -a "$LOGFILE"
    fi
}
 
do_gpio() {
    run_subtest "GPIO Loopback Validation" "$GPIO_SCRIPT" "$BOARD"
}
 
do_ssd() {
    run_subtest "SSD Validation" "$SSD_SCRIPT"
}
 
do_ufs() {
    run_subtest "UFS Validation" "$UFS_SCRIPT"
}
 
do_10g() {
    run_subtest "10G Throughput Validation" "$TEN_G_SCRIPT" "$BOARD"
}
 
case "$ACTION" in
    lidar-backup) do_lidar_backup ;;
    boost)        do_boost ;;
    lidar)        do_lidar ;;
    usb)          do_usb ;;
    rtc)          do_rtc ;;
    gpio)         do_gpio ;;
    ssd)          do_ssd ;;
    ufs)          do_ufs ;;
    10g)          do_10g ;;
    ethercat)     do_ethercat ;;
    hdmi)         do_hdmi ;;
    hdmi-off)     do_hdmi_off ;;
    auto)
        do_boost
        do_lidar
        do_usb
        [ "$BOARD" = "perception" ] && do_rtc
        do_gpio
        [ "$BOARD" = "safety" ] && do_ethercat
        do_ssd
        do_ufs
        do_10g
        ;;
esac
 
# ------------------------------------------------------------------------------
# Execution Summary & Final Validation Result
# ------------------------------------------------------------------------------
echo "" | tee -a "$LOGFILE"
echo "===== SUITE EXECUTION SUMMARY ($BOARD) =====" | tee -a "$LOGFILE"
for entry in "${SUMMARY_RESULTS[@]}"; do
    echo "  $entry" | tee -a "$LOGFILE"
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
 