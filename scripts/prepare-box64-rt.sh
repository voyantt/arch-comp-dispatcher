#!/usr/bin/env bash
set -euo pipefail

# Assemble the self-contained Box64+Box32 mini-runtime bundle for container i386 execution.
# Usage: prepare-box64-rt.sh [host_box64_path] [output_rt_dir]

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

HOST_BOX64="${1:-/usr/local/bin/box64}"
RT_DIR="${2:-/usr/local/lib/box64-rt}"

if [[ ! -x "$HOST_BOX64" ]]; then
    if [[ -x /usr/local/bin/box64 ]]; then
        HOST_BOX64="/usr/local/bin/box64"
    elif [[ -x /usr/bin/box64 ]]; then
        HOST_BOX64="/usr/bin/box64"
    else
        echo "ERROR: dynamic host box64 binary not found at $HOST_BOX64" >&2
        exit 1
    fi
fi

find_lib() {
    local name="$1"
    local candidate
    for dir in /lib/aarch64-linux-gnu /usr/lib/aarch64-linux-gnu /lib64 /usr/lib64 /lib /usr/lib; do
        candidate="$dir/$name"
        if [[ -e "$candidate" ]]; then
            readlink -f "$candidate"
            return 0
        fi
    done
    # Fallback: ask ldconfig
    candidate="$(ldconfig -p 2>/dev/null | awk -v n="$name" '$1 == n {print $NF; exit}')"
    if [[ -n "$candidate" && -e "$candidate" ]]; then
        readlink -f "$candidate"
        return 0
    fi
    return 1
}

mkdir -p "$RT_DIR"

echo "[box64-rt] Compiling static launcher shim..."
gcc -O2 -Wall -Wextra -static -o "$RT_DIR/box64.new" "$REPO_DIR/src/box64-shim.c"
strip "$RT_DIR/box64.new"
mv -f "$RT_DIR/box64.new" "$RT_DIR/box64"

echo "[box64-rt] Copying and stripping $HOST_BOX64 -> $RT_DIR/box64.bin..."
cp -L "$HOST_BOX64" "$RT_DIR/box64.bin.new"
strip "$RT_DIR/box64.bin.new"
mv -f "$RT_DIR/box64.bin.new" "$RT_DIR/box64.bin"

REQUIRED_LIBS=(
    ld-linux-aarch64.so.1
    libc.so.6
    libm.so.6
    libresolv.so.2
    libgcc_s.so.1
    libpthread.so.0
    libdl.so.2
    librt.so.1
    libutil.so.1
)

for lib in "${REQUIRED_LIBS[@]}"; do
    src="$(find_lib "$lib" || true)"
    if [[ -z "$src" ]]; then
        echo "ERROR: could not locate ARM64 library '$lib' on host." >&2
        exit 1
    fi
    cp -L "$src" "$RT_DIR/$lib"
done

chmod 0755 "$RT_DIR"/*
echo "[box64-rt] Mini-runtime ready in $RT_DIR ($(du -sh "$RT_DIR" | cut -f1))"
