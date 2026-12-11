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

echo "[box64-rt] Copying and stripping $HOST_BOX64..."
cp -L "$HOST_BOX64" "$RT_DIR/box64.raw"
strip "$RT_DIR/box64.raw"

# Direct-exec mode (preferred): patch PT_INTERP and ld.so default search paths in-place
# with exact-length replacements (zero patchelf, zero ELF layout changes). This lets the
# kernel exec box64 directly at 0x34800000 so brk() stays < 4 GB — required by Box32
# (SteamCMD, srcds_linux, etc.) to avoid 48-bit heap pointers.
DIRECT_OK=0
if command -v python3 >/dev/null 2>&1; then
    if python3 - "$RT_DIR" << 'PY'
import os, sys, pathlib

rt_dir = pathlib.Path(sys.argv[1])
rt_path = "/tmp/.acd-box64-rt-v01"

ld_in = (rt_dir / "ld-linux-aarch64.so.1").read_bytes()
b64_in = (rt_dir / "box64.raw").read_bytes()

old_interp = b"/lib/ld-linux-aarch64.so.1\x00"
new_interp = (rt_path + "/ld1\x00").encode()
old_cache  = b"/etc/ld.so.cache\x00"
new_cache  = b"/tmp/.acd-nocach\x00"
old_dir1   = b"/lib/aarch64-linux-gnu/\x00"
new_dir1   = (rt_path + "/\x00").encode()
old_dir2   = b"/usr/lib/aarch64-linux-gnu/\x00"
new_dir2   = (rt_path + "/////\x00").encode()

assert len(old_interp) == len(new_interp)
assert len(old_cache) == len(new_cache)
assert len(old_dir1) == len(new_dir1)
assert len(old_dir2) == len(new_dir2)

if b64_in.count(old_interp) != 1 or old_dir1 not in ld_in or old_cache not in ld_in:
    sys.exit(2)

ld_out = ld_in.replace(old_cache, new_cache)
ld_out = ld_out.replace(old_dir2, new_dir2)
ld_out = ld_out.replace(old_dir1, new_dir1)
b64_out = b64_in.replace(old_interp, new_interp, 1)

(rt_dir / "ld1").write_bytes(ld_out)
(rt_dir / "box64").write_bytes(b64_out)
(rt_dir / "box64.bin").write_bytes(b"")
PY
    then
        DIRECT_OK=1
        echo "[box64-rt] Prepared direct-exec Box64+Box32 mini-runtime (32-bit brk preserved)"
    fi
fi

if [[ "$DIRECT_OK" -eq 0 ]]; then
    echo "[box64-rt] Falling back to static launcher shim mode..."
    cp -f "$RT_DIR/ld-linux-aarch64.so.1" "$RT_DIR/ld1"
    mv -f "$RT_DIR/box64.raw" "$RT_DIR/box64.bin"
    gcc -O2 -Wall -Wextra -static -o "$RT_DIR/box64.new" "$REPO_DIR/src/box64-shim.c"
    strip "$RT_DIR/box64.new"
    mv -f "$RT_DIR/box64.new" "$RT_DIR/box64"
else
    rm -f "$RT_DIR/box64.raw"
fi

rm -f "$RT_DIR/ld-linux-aarch64.so.1"
chmod 0755 "$RT_DIR"/*
echo "[box64-rt] Mini-runtime ready in $RT_DIR ($(du -sh "$RT_DIR" | cut -f1))"
