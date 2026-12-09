#!/bin/bash
# igx-performance-tuning.sh - performance tuning at boot (run by igx-performance-tuning.service)
#   Clocks & power mode, network buffers, 10G interface tuning, non-root NVMe tuning.
# Usage: igx-performance-tuning.sh [safety|perception]     (default: safety)
set -u

BOARD="${1:-safety}"

# Network interface and NetworkManager connection per board
case "$BOARD" in
    safety)
        NET_IFACE="mgbe0_0"
        NM_CONN="Profile 1"
        ;;
    perception)
        NET_IFACE="eno1"
        NM_CONN="Wired connection 4"
        ;;
    *)
        echo "Unknown board '$BOARD' (use safety or perception)"
        exit 1
        ;;
esac

[ "$EUID" -eq 0 ] || { echo "Please run as root."; exit 1; }

wr() { [ -w "$2" ] && echo "$1" > "$2" 2>/dev/null; }
rd() { cat "$1" 2>/dev/null || echo "n/a"; }

set_dmafq() {
    local g; g=$(readlink -f "$1/iommu_group" 2>/dev/null)
    if [ -d "$g" ]; then
        wr DMA-FQ "$g/type" || true
        echo "    IOMMU group $(basename "$g") type -> $(rd "$g/type")"
    fi
}

tune_queue() {
    local q=/sys/block/$1/queue
    wr none "$q/scheduler"
    wr 2 "$q/rq_affinity"
    wr 0 "$q/iostats"
    wr 0 "$q/add_random"
    echo "    Queue $1: scheduler=[$(rd $q/scheduler)], rq_affinity=$(rd $q/rq_affinity)"
}

echo "========================================="
echo " APPLYING PERFORMANCE TUNING ($BOARD)"
echo "========================================="

echo "[1/4] Clocks & Power Mode"
jetson_clocks
command -v nvpmodel >/dev/null && nvpmodel -q 2>/dev/null | head -n1

echo "[2/4] Network Buffers Optimization"
sysctl -w net.core.wmem_max=268435456 >/dev/null
sysctl -w net.core.wmem_default=16777216 >/dev/null
sysctl -w net.core.rmem_max=268435456 >/dev/null
sysctl -w net.ipv4.tcp_rmem="4096 131072 268435456" >/dev/null
sysctl -w net.ipv4.tcp_wmem="4096 131072 268435456" >/dev/null
sysctl -w net.core.netdev_max_backlog=250000 >/dev/null

echo "[3/4] Interface Tuning & Hardware Offloads"
if ip link show "$NET_IFACE" >/dev/null 2>&1; then
    # Set MTU 9000
    nmcli connection modify "$NM_CONN" 802-3-ethernet.mtu 0 2>/dev/null || true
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
        echo DMA-FQ > "/sys/kernel/iommu_groups/$NET_GROUP/type" 2>/dev/null || true
    fi

    # Steer IRQs to cores 2 & 3
    for irq in $(grep -E "$NET_IFACE|ether_qos" /proc/interrupts 2>/dev/null | awk -F: '{print $1}' | tr -d ' '); do
        echo "0c" > "/proc/irq/$irq/smp_affinity" 2>/dev/null || true
    done
    echo "    $NET_IFACE MTU: $(rd /sys/class/net/$NET_IFACE/mtu), Threaded: $(rd /sys/class/net/$NET_IFACE/threaded)"
else
    echo "    $NET_IFACE not found -> skipping interface tuning"
fi

echo "[4/4] Storage Subsystem Tuning"
# Identify and protect the root filesystem device
ROOT_SRC=$(findmnt -n -o SOURCE / 2>/dev/null)
ROOT_PK=$(lsblk -no PKNAME "$ROOT_SRC" 2>/dev/null | head -n1)
ROOT_BASE=$(basename "$ROOT_SRC")

FOUND_NVME=0
for d in /sys/block/nvme*n*; do
    [ -e "$d" ] || continue
    DEV_NAME=$(basename "$d")

    # Skip rootfs disk or root partition
    if [ "$DEV_NAME" = "$ROOT_PK" ] || [ "$DEV_NAME" = "$ROOT_BASE" ]; then
        echo "    NVMe ($DEV_NAME): Root disk detected -> skipping queue tuning"
        continue
    fi

    FOUND_NVME=1
    NVME_PCI=$(readlink -f "/sys/block/$DEV_NAME/device/device" 2>/dev/null)
    [ -d "$NVME_PCI" ] && set_dmafq "$NVME_PCI"
    wr on "$NVME_PCI/power/control"
    tune_queue "$DEV_NAME"
    echo "    Tuned NVMe ($DEV_NAME) link: $(rd "$NVME_PCI/current_link_speed") x$(rd "$NVME_PCI/current_link_width")"
done

[ "$FOUND_NVME" -eq 0 ] && echo "    No non-root NVMe drives found to tune."

echo "Performance tuning complete."
exit 0
