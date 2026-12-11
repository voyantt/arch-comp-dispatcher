#!/usr/bin/env bash
set -euo pipefail

PURGE=0
while [[ $# -gt 0 ]]; do
    case "$1" in
        --purge) PURGE=1; shift ;;
        -h|--help)
            echo "Usage: sudo ./uninstall.sh [--purge]"
            echo "  --purge   Also remove /usr/local/lib/box64-static, /usr/local/lib/box64-rt, and /etc/arch-comp-dispatcher"
            exit 0
            ;;
        *) echo "Unknown option: $1" >&2; exit 1 ;;
    esac
done

if [[ "$EUID" -ne 0 ]]; then
    echo "Please run as root (e.g., sudo ./uninstall.sh)." >&2
    exit 1
fi

echo "[acd-uninstall] Unregistering binfmt_misc handlers..."
for name in acd-x86_64 acd-i386 x86_64-dispatch i386-dispatch; do
    if [[ -w "/proc/sys/fs/binfmt_misc/$name" ]]; then
        echo -1 > "/proc/sys/fs/binfmt_misc/$name" 2>/dev/null || true
    fi
done

echo "[acd-uninstall] Removing dispatchers and binfmt.d configs..."
rm -f /usr/local/bin/acd-x86_64 /usr/local/bin/acd-i386
rm -f /etc/binfmt.d/acd-x86_64.conf /etc/binfmt.d/acd-i386.conf

# Remove any /dev/null masks created for stock binfmt configs
for mask in qemu-x86_64.conf qemu-i386.conf box64.conf box32.conf; do
    if [[ -L "/etc/binfmt.d/$mask" && "$(readlink "/etc/binfmt.d/$mask")" == "/dev/null" ]]; then
        rm -f "/etc/binfmt.d/$mask"
        echo "[acd-uninstall] Restored masked /etc/binfmt.d/$mask"
    fi
done

if [[ "$PURGE" -eq 1 ]]; then
    echo "[acd-uninstall] Purging /usr/local/lib/box64-static, /usr/local/lib/box64-rt, and /etc/arch-comp-dispatcher..."
    rm -rf /usr/local/lib/box64-static /usr/local/lib/box64-rt /etc/arch-comp-dispatcher
fi

if command -v systemctl >/dev/null 2>&1 && systemctl list-unit-files systemd-binfmt.service >/dev/null 2>&1; then
    systemctl restart systemd-binfmt || true
fi

echo "[acd-uninstall] Done."
