#!/usr/bin/env bash
set -euo pipefail

# Cgroup-capped end-to-end verification suite for arch-comp-dispatcher (ACD).
# All Docker tests enforce strict memory, PID, CPU, and timeout limits for host safety.

RUN_BENCH=0
KEEP_IMAGES=0

while [[ $# -gt 0 ]]; do
    case "$1" in
        --bench)       RUN_BENCH=1; shift ;;
        --keep-images) KEEP_IMAGES=1; shift ;;
        -h|--help)
            echo "Usage: $(basename "$0") [--bench] [--keep-images]"
            exit 0
            ;;
        *) echo "Unknown option: $1" >&2; exit 1 ;;
    esac
done

PASS=0
FAIL=0
PULLED_IMAGES=()

ok()   { echo "  [PASS] $*"; PASS=$((PASS + 1)); }
fail() { echo "  [FAIL] $*" >&2; FAIL=$((FAIL + 1)); }

echo "=== Checking binfmt_misc registration ==="
for name in acd-x86_64 acd-i386; do
    if [[ -r "/proc/sys/fs/binfmt_misc/$name" ]]; then
        ok "$name registered ($(grep '^flags:' "/proc/sys/fs/binfmt_misc/$name"))"
    else
        echo "  [INFO] $name not registered (skipped)"
    fi
done

WORK="$(mktemp -d /tmp/acd-verify.XXXXXX)"
cleanup() {
    rm -rf "$WORK"
    if [[ "$KEEP_IMAGES" -eq 0 && "${#PULLED_IMAGES[@]}" -gt 0 ]]; then
        docker rmi -f "${PULLED_IMAGES[@]}" >/dev/null 2>&1 || true
    fi
}
trap cleanup EXIT

# Build tiny 32-bit static i386 ELF (write "i386-ok\n"; exit 0)
if command -v python3 >/dev/null 2>&1; then
    python3 - << PY
import struct
base = 0x08048000
ehdr_sz, phdr_sz = 52, 32
hdr_sz = ehdr_sz + phdr_sz
msg = b"i386-ok\n"
code_len = 5 + 5 + 5 + 5 + 2 + 5 + 2 + 2
msg_addr = base + hdr_sz + code_len
code = (
    b"\xb8" + struct.pack("<I", 4) +
    b"\xbb" + struct.pack("<I", 1) +
    b"\xb9" + struct.pack("<I", msg_addr) +
    b"\xba" + struct.pack("<I", len(msg)) +
    b"\xcd\x80" +
    b"\xb8" + struct.pack("<I", 1) +
    b"\x31\xdb" +
    b"\xcd\x80"
)
filesz = hdr_sz + len(code) + len(msg)
ehdr = struct.pack(
    "<16sHHIIIIIHHHHHH",
    b"\x7fELF\x01\x01\x01\x00" + b"\x00"*8,
    2, 3, 1, base + hdr_sz, ehdr_sz, 0, 0, ehdr_sz, phdr_sz, 1, 0, 0, 0
)
phdr = struct.pack("<IIIIIIII", 1, 0, base, base, filesz, filesz, 5, 0x1000)
with open("$WORK/test_i386", "wb") as f:
    f.write(ehdr + phdr + code + msg)
PY
    chmod 0755 "$WORK/test_i386"
fi

echo "=== Host bare-metal checks ==="
if [[ -r /proc/sys/fs/binfmt_misc/acd-i386 && -x "$WORK/test_i386" ]]; then
    out="$("$WORK/test_i386" 2>&1 || true)"
    if echo "$out" | grep -q "i386-ok"; then
        ok "Host transparent i386 execution"
    else
        fail "Host transparent i386 execution (output: $out)"
    fi
fi

if ! command -v docker >/dev/null 2>&1; then
    echo "Docker not installed; skipping container verification."
else
    ensure_image() {
        local platform="$1" img="$2"
        if ! docker image inspect "$img" >/dev/null 2>&1; then
            docker pull -q --platform "$platform" "$img" >/dev/null
            PULLED_IMAGES+=("$img")
        fi
    }

    if [[ -r /proc/sys/fs/binfmt_misc/acd-x86_64 ]]; then
        echo "=== Docker linux/amd64 checks (capped) ==="
        ensure_image "linux/amd64" "alpine:latest"
        out="$(timeout 15 docker run --rm --platform linux/amd64 --memory=256m --pids-limit=32 --cpus=1 \
            alpine:latest sh -c 'uname -m; apk --version' 2>&1 || true)"
        if echo "$out" | grep -q "x86_64" && echo "$out" | grep -q "apk-tools"; then
            ok "amd64 Alpine (musl -> qemu-x86_64)"
        else
            fail "amd64 Alpine failed: $out"
        fi

        ensure_image "linux/amd64" "debian:bookworm-slim"
        out="$(timeout 20 docker run --rm --platform linux/amd64 --memory=256m --pids-limit=32 --cpus=1 \
            debian:bookworm-slim bash -c 'set -e; uname -m; ls -la /etc/os-release >/dev/null; grep -qi debian /etc/os-release; tar --version | head -n1' 2>&1 || true)"
        if echo "$out" | grep -q "x86_64" && echo "$out" | grep -q "GNU tar"; then
            ok "amd64 Debian bash + coreutils + pipes"
        else
            fail "amd64 Debian failed: $out"
        fi

        out="$(timeout 15 docker run --rm --platform linux/amd64 --memory=256m --pids-limit=32 --cpus=1 \
            -e ACD_MODE=qemu debian:bookworm-slim uname -m 2>&1 || true)"
        if [[ "$out" == "x86_64" ]]; then
            ok "amd64 Debian ACD_MODE=qemu override"
        else
            fail "amd64 Debian ACD_MODE=qemu failed: $out"
        fi
    fi

    if [[ -r /proc/sys/fs/binfmt_misc/acd-i386 ]]; then
        echo "=== Docker linux/386 checks (capped) ==="
        ensure_image "linux/386" "i386/debian:bookworm-slim"
        out="$(timeout 20 docker run --rm --platform linux/386 --memory=256m --pids-limit=32 --cpus=1 \
            -v "$WORK:/test:ro" i386/debian:bookworm-slim bash -c 'set -e; uname -m; /test/test_i386' 2>&1 || true)"
        if echo "$out" | grep -q "i686" && echo "$out" | grep -q "i386-ok"; then
            ok "i386 Debian coreutils + static i386 child"
        else
            fail "i386 Debian check failed: $out"
        fi
    fi

    if [[ "$RUN_BENCH" -eq 1 && -r /proc/sys/fs/binfmt_misc/acd-x86_64 ]]; then
        echo "=== Optional 7-Zip benchmark ==="
        URL64="$(curl -fsSL https://api.github.com/repos/ip7z/7zip/releases/latest | python3 -c "import sys,json; d=json.load(sys.stdin); print([a['browser_download_url'] for a in d['assets'] if a['name'].endswith('linux-x64.tar.xz')][0])")"
        curl -fsSL "$URL64" -o "$WORK/7z-x64.tar.xz"
        tar -xJf "$WORK/7z-x64.tar.xz" -C "$WORK"
        echo "--- Host x86_64 (7zz b -md23) ---"
        "$WORK/7zz" b -md23 2>&1 | grep -E "Box64|Tot:" || true
        echo "--- Docker amd64 Debian (7zz b -md23) ---"
        timeout 60 docker run --rm --platform linux/amd64 --memory=1g --pids-limit=64 \
            -v "$WORK:/test:ro" debian:bookworm-slim /test/7zz b -md23 2>&1 | grep -E "Box64|Tot:" || true
    fi
fi

echo ""
echo "Verification summary: $PASS passed, $FAIL failed."
[[ "$FAIL" -eq 0 ]]
