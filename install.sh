#!/usr/bin/env bash
set -euo pipefail

# arch-comp-dispatcher (ACD) Interactive & CLI Installer
# Transparent Box64/Box32 + QEMU emulation for ARM64 Linux hosts and unmodified amd64/i386 Docker containers.

VERSION="1.0.0"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Defaults (Full Stack)
BUILD_X64=1
X64_CONTAINER="box64-rt"   # box64-rt | box64-static | qemu
BUILD_I386=1
I386_CONTAINER="box32"     # box32 | qemu
BANNER_MODE="host-only"    # host-only | silent | always
BOX64_REF="main"
INSTALL_DEPS=0
BUILD_HOST_BOX64=0
SKIP_BOX64_STATIC_BUILD=0
RUN_VERIFY=0
AUTO_YES=0
NON_INTERACTIVE=0
PRESET=""

# Colors when interactive
if [[ -t 1 ]]; then
    BOLD="\033[1m"; GREEN="\033[32m"; YELLOW="\033[33m"; CYAN="\033[36m"; RED="\033[31m"; RESET="\033[0m"
else
    BOLD=""; GREEN=""; YELLOW=""; CYAN=""; RED=""; RESET=""
fi

info() { echo -e "${CYAN}[info]${RESET} $*"; }
ok()   { echo -e "${GREEN}[ ok ]${RESET} $*"; }
warn() { echo -e "${YELLOW}[warn]${RESET} $*"; }
err()  { echo -e "${RED}[err ]${RESET} $*" >&2; }

usage() {
    cat <<EOF
arch-comp-dispatcher (ACD) v$VERSION — Transparent Box64/Box32 + QEMU binfmt_misc installer for ARM64 Linux

Usage: sudo ./install.sh [options]

Presets:
  --preset full             (Default) x86_64 (Host Box64 + Container full Box64 runtime + QEMU)
                            + i386 (Host Box32 + Container Box32 runtime + qemu-i386)
  --preset in-memory        Pure in-memory containers (zero /tmp extraction):
                            x86_64 (box64-static + QEMU) + i386 (qemu-i386 in containers)
  --preset qemu-containers  Fast install (no Box64 container runtime):
                            Host Box64/Box32 + Container QEMU for both x86_64 and i386
  --preset x64-only         Install acd-x86_64 only (no i386 handler)

Fine-grained options (combinable freely):
  --with-x64 / --no-x64             Enable or disable acd-x86_64
  --x64-container <box64-rt|box64-static|qemu>
                                    Container backend for x86_64 apps/games/runtimes
  --with-i386 / --no-i386           Enable or disable acd-i386
  --i386-container <box32|qemu>     Container backend for 32-bit glibc apps
  --banner <host-only|silent|always> Box64 startup banner policy (default: host-only)
  --box64-ref <ref>                 Git branch/tag/commit for Box64 builds (default: main)
  --install-deps                    Automatically install missing apt packages
  --build-host-box64                Build & install host dynamic Box64+Box32 if missing
  --skip-box64-build                Reuse existing /usr/local/lib/box64-static
  --verify                          Run cgroup-capped verification suite after install
  -y, --yes                         Non-interactive mode (accept selected/default options)
  -h, --help                        Show this help

Examples:
  sudo ./install.sh                                      # Interactive wizard
  sudo ./install.sh --preset full --install-deps --verify -y
  sudo ./install.sh --preset qemu-containers --banner silent -y
  sudo ./install.sh --with-x64 --x64-container box64 --with-i386 --i386-container qemu -y
EOF
}

apply_preset() {
    case "$1" in
        full)
            BUILD_X64=1; X64_CONTAINER="box64-rt"
            BUILD_I386=1; I386_CONTAINER="box32"
            ;;
        in-memory)
            BUILD_X64=1; X64_CONTAINER="box64-static"
            BUILD_I386=1; I386_CONTAINER="qemu"
            ;;
        qemu-containers)
            BUILD_X64=1; X64_CONTAINER="qemu"
            BUILD_I386=1; I386_CONTAINER="qemu"
            ;;
        x64-only)
            BUILD_X64=1; X64_CONTAINER="box64-rt"
            BUILD_I386=0; I386_CONTAINER="qemu"
            ;;
        *)
            err "Unknown preset: $1 (expected: full, in-memory, qemu-containers, x64-only)"
            exit 1
            ;;
    esac
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --preset)            PRESET="$2"; apply_preset "$2"; NON_INTERACTIVE=1; shift 2 ;;
        --with-x64)          BUILD_X64=1; NON_INTERACTIVE=1; shift ;;
        --no-x64)            BUILD_X64=0; NON_INTERACTIVE=1; shift ;;
        --x64-container)     X64_CONTAINER="$2"; NON_INTERACTIVE=1; shift 2 ;;
        --with-i386)         BUILD_I386=1; NON_INTERACTIVE=1; shift ;;
        --no-i386)           BUILD_I386=0; NON_INTERACTIVE=1; shift ;;
        --i386-container)    I386_CONTAINER="$2"; NON_INTERACTIVE=1; shift 2 ;;
        --banner)            BANNER_MODE="$2"; NON_INTERACTIVE=1; shift 2 ;;
        --box64-ref)         BOX64_REF="$2"; shift 2 ;;
        --install-deps)      INSTALL_DEPS=1; shift ;;
        --build-host-box64)  BUILD_HOST_BOX64=1; shift ;;
        --skip-box64-build)  SKIP_BOX64_STATIC_BUILD=1; shift ;;
        --verify)            RUN_VERIFY=1; shift ;;
        -y|--yes)            AUTO_YES=1; NON_INTERACTIVE=1; shift ;;
        -h|--help)           usage; exit 0 ;;
        *)                   err "Unknown option: $1"; usage; exit 1 ;;
    esac
done

# Pre-flight checks
if [[ "$(uname -m)" != "aarch64" ]]; then
    err "arch-comp-dispatcher (ACD) is designed for ARM64 (aarch64) hosts. Detected: $(uname -m)"
    exit 1
fi

if [[ "$EUID" -ne 0 ]]; then
    err "Please run as root (e.g., sudo ./install.sh)."
    exit 1
fi

detect_qemu_x64() {
    for p in /usr/bin/qemu-x86_64-static /usr/bin/qemu-x86_64; do
        if [[ -x "$p" ]] && file "$p" 2>/dev/null | grep -qi "static"; then
            echo "$p"; return 0
        fi
    done
    return 1
}

detect_qemu_i386() {
    for p in /usr/bin/qemu-i386-static /usr/bin/qemu-i386; do
        if [[ -x "$p" ]] && file "$p" 2>/dev/null | grep -qi "static"; then
            echo "$p"; return 0
        fi
    done
    return 1
}

detect_host_box64() {
    for p in /usr/local/bin/box64 /usr/bin/box64; do
        if [[ -x "$p" ]]; then echo "$p"; return 0; fi
    done
    return 1
}

prompt_yn() {
    local prompt="$1" default="$2" reply
    if [[ "$default" == "y" ]]; then
        read -rp "$prompt [Y/n]: " reply
        reply="${reply:-y}"
    else
        read -rp "$prompt [y/N]: " reply
        reply="${reply:-n}"
    fi
    [[ "$reply" =~ ^[Yy]$ ]]
}

# Interactive Wizard
if [[ "$NON_INTERACTIVE" -eq 0 && -t 0 ]]; then
    echo -e "\n${BOLD}==================================================================${RESET}"
    echo -e "${BOLD}  arch-comp-dispatcher (ACD) v$VERSION — ARM64 x86 Compatibility Setup${RESET}"
    echo -e "${BOLD}==================================================================${RESET}\n"

    echo "Environment snapshot:"
    echo "  Kernel:      $(uname -r)"
    echo "  Host Box64:  $(detect_host_box64 || echo 'not installed')"
    echo "  QEMU x86_64: $(detect_qemu_x64 || echo 'not installed / not static')"
    echo "  QEMU i386:   $(detect_qemu_i386 || echo 'not installed / not static')"
    echo "  Docker:      $(command -v docker >/dev/null 2>&1 && docker --version | awk '{print $3}' | tr -d ',' || echo 'not installed')"
    echo ""

    echo -e "${BOLD}Choose an installation profile:${RESET}"
    echo "  1) Full Stack (Recommended — full Box64 + Box32 symbols, fast install)"
    echo "     - Host: dynamic Box64 + Box32 (no prefix needed)"
    echo "     - Containers (x86_64): full Box64 mini-runtime (apps/games/Java) + qemu-x86_64 (OS/musl)"
    echo "     - Containers (i386):   shared Box32 mini-runtime (apps/games) + qemu-i386 (OS/musl)"
    echo "  2) Pure In-Memory Containers (Zero /tmp files in containers; compiles box64-static)"
    echo "     - Host: dynamic Box64 + Box32"
    echo "     - Containers: box64-static (x86_64 workloads) + qemu-x86_64 / qemu-i386 (memfd only)"
    echo "  3) QEMU-Only Containers (Host Box64/Box32 + Container QEMU)"
    echo "  4) 64-bit Only (acd-x86_64 only, no i386 handler)"
    echo "  5) Custom (pick every option individually)"
    echo ""
    read -rp "Select profile [1-5] (default: 1): " choice
    choice="${choice:-1}"

    case "$choice" in
        1) apply_preset full ;;
        2) apply_preset in-memory ;;
        3) apply_preset qemu-containers ;;
        4)
            apply_preset x64-only
            if prompt_yn "Use full Box64 runtime inside amd64 containers (vs QEMU-only)?" "y"; then
                X64_CONTAINER="box64-rt"
            else
                X64_CONTAINER="qemu"
            fi
            ;;
        5)
            echo ""
            if prompt_yn "Install 64-bit acd-x86_64?" "y"; then
                BUILD_X64=1
                echo "  Container x86_64 backend:"
                echo "    1) Full Box64 mini-runtime + QEMU (Recommended — full symbols incl. Java NIO)"
                echo "    2) box64-static (pure in-memory memfd) + QEMU"
                echo "    3) QEMU only"
                read -rp "  Choose [1-3] (default: 1): " x64c
                case "${x64c:-1}" in
                    1) X64_CONTAINER="box64-rt" ;;
                    2) X64_CONTAINER="box64-static" ;;
                    3) X64_CONTAINER="qemu" ;;
                    *) X64_CONTAINER="box64-rt" ;;
                esac
            else
                BUILD_X64=0
            fi

            if prompt_yn "Install 32-bit acd-i386?" "y"; then
                BUILD_I386=1
                if prompt_yn "  Enable Box32 mini-runtime for 32-bit apps/games inside containers (extracts ~31MB to container /tmp)?" "y"; then
                    I386_CONTAINER="box32"
                else
                    I386_CONTAINER="qemu"
                fi
            else
                BUILD_I386=0
            fi

            echo ""
            echo "Box64 startup banner policy:"
            echo "  1) Show on host, silent in containers (Recommended — avoids breaking container scripts)"
            echo "  2) Silent everywhere (BOX64_NOBANNER=1)"
            echo "  3) Show everywhere"
            read -rp "Choose banner policy [1-3] (default: 1): " bchoice
            case "${bchoice:-1}" in
                1) BANNER_MODE="host-only" ;;
                2) BANNER_MODE="silent" ;;
                3) BANNER_MODE="always" ;;
                *) BANNER_MODE="host-only" ;;
            esac
            ;;
        *)
            err "Invalid choice: $choice"
            exit 1
            ;;
    esac

    echo ""
    if [[ "$BUILD_X64" -eq 1 && "$X64_CONTAINER" == "box64-static" && -x /usr/local/lib/box64-static ]]; then
        if prompt_yn "Existing /usr/local/lib/box64-static found. Reuse it instead of recompiling?" "y"; then
            SKIP_BOX64_STATIC_BUILD=1
        fi
    fi

    if ! detect_host_box64 >/dev/null 2>&1; then
        if prompt_yn "Host Box64 not detected. Build and install dynamic Box64+Box32 from source?" "y"; then
            BUILD_HOST_BOX64=1
        fi
    fi

    if command -v apt-get >/dev/null 2>&1; then
        if prompt_yn "Automatically install any missing apt build/QEMU dependencies?" "y"; then
            INSTALL_DEPS=1
        fi
    fi

    if command -v docker >/dev/null 2>&1; then
        if prompt_yn "Run cgroup-capped verification suite after install?" "y"; then
            RUN_VERIFY=1
        fi
    fi
fi

# Validate options
if [[ "$BUILD_X64" -eq 0 && "$BUILD_I386" -eq 0 ]]; then
    err "Nothing selected to install (both x86_64 and i386 disabled)."
    exit 1
fi
# Normalize backwards-compatible --x64-container box64 -> box64-rt
[[ "$X64_CONTAINER" == "box64" ]] && X64_CONTAINER="box64-rt"
case "$X64_CONTAINER" in box64-rt|box64-static|qemu) ;; *) err "Invalid --x64-container: $X64_CONTAINER"; exit 1 ;; esac
case "$I386_CONTAINER" in box32|qemu) ;; *) err "Invalid --i386-container: $I386_CONTAINER"; exit 1 ;; esac
case "$BANNER_MODE" in
    host-only) DEFAULT_HOST_NOBANNER=0; DEFAULT_CONTAINER_NOBANNER=1 ;;
    silent)    DEFAULT_HOST_NOBANNER=1; DEFAULT_CONTAINER_NOBANNER=1 ;;
    always)    DEFAULT_HOST_NOBANNER=0; DEFAULT_CONTAINER_NOBANNER=0 ;;
    *)         err "Invalid --banner: $BANNER_MODE"; exit 1 ;;
esac

HAVE_BOX64_RT=0
[[ "$BUILD_X64" -eq 1 && "$X64_CONTAINER" == "box64-rt" ]] && HAVE_BOX64_RT=1
HAVE_BOX64_STATIC=0
[[ "$BUILD_X64" -eq 1 && "$X64_CONTAINER" == "box64-static" ]] && HAVE_BOX64_STATIC=1
HAVE_BOX32_RT=0
[[ "$BUILD_I386" -eq 1 && "$I386_CONTAINER" == "box32" ]] && HAVE_BOX32_RT=1
NEED_BOX64_RT=0
[[ "$HAVE_BOX64_RT" -eq 1 || "$HAVE_BOX32_RT" -eq 1 ]] && NEED_BOX64_RT=1

echo ""
echo -e "${BOLD}Installation Plan:${RESET}"
echo "  acd-x86_64:      $( [[ "$BUILD_X64" -eq 1 ]] && echo "YES (container: $X64_CONTAINER)" || echo "NO" )"
echo "  acd-i386:        $( [[ "$BUILD_I386" -eq 1 ]] && echo "YES (container: $I386_CONTAINER)" || echo "NO" )"
echo "  Banner mode:     $BANNER_MODE"
echo "  Build host Box64:$( [[ "$BUILD_HOST_BOX64" -eq 1 ]] && echo " YES" || echo " NO (use existing if present)" )"
echo "  Run verify:      $( [[ "$RUN_VERIFY" -eq 1 ]] && echo "YES" || echo "NO" )"
echo ""

if [[ "$AUTO_YES" -eq 0 && -t 0 ]]; then
    if ! prompt_yn "Proceed with installation?" "y"; then
        echo "Aborted."
        exit 0
    fi
fi

# Step 1: Dependencies
if [[ "$INSTALL_DEPS" -eq 1 ]]; then
    if command -v apt-get >/dev/null 2>&1; then
        info "Installing missing apt packages..."
        PKGS=(build-essential file)
        if [[ "$HAVE_BOX64_STATIC" -eq 1 || "$BUILD_HOST_BOX64" -eq 1 ]]; then
            PKGS+=(cmake git python3)
        fi
        DEBIAN_FRONTEND=noninteractive apt-get update -qq
        # Prefer qemu-user-static when it has a real candidate (Ubuntu 22.04/24.04, Debian 12);
        # otherwise use qemu-user (Ubuntu 25.04+/26.04, Debian 13+ provide static-pie binaries).
        QEMU_STATIC_CAND="$(apt-cache policy qemu-user-static 2>/dev/null | awk '/Candidate:/ {print $2}')"
        if [[ -n "$QEMU_STATIC_CAND" && "$QEMU_STATIC_CAND" != "(none)" ]]; then
            PKGS+=(qemu-user-static)
        else
            PKGS+=(qemu-user)
        fi
        DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends "${PKGS[@]}"
    else
        warn "--install-deps only supports apt-get; please ensure gcc, binutils, file, qemu-user(-static), cmake, and git are installed."
    fi
fi

# Check required QEMU static binaries
QEMU_X64=""
QEMU_I386=""
if [[ "$BUILD_X64" -eq 1 ]]; then
    QEMU_X64="$(detect_qemu_x64 || true)"
    if [[ -z "$QEMU_X64" ]]; then
        err "No static/static-pie qemu-x86_64 binary found. Install qemu-user-static (or qemu-user on Ubuntu 25.04+/Debian 13+) or re-run with --install-deps."
        exit 1
    fi
    ok "Found static QEMU x86_64: $QEMU_X64"
fi
if [[ "$BUILD_I386" -eq 1 ]]; then
    QEMU_I386="$(detect_qemu_i386 || true)"
    if [[ -z "$QEMU_I386" ]]; then
        err "No static/static-pie qemu-i386 binary found. Install qemu-user-static (or qemu-user) or re-run with --install-deps."
        exit 1
    fi
    ok "Found static QEMU i386: $QEMU_I386"
fi

# Ensure helper scripts are executable even if cloned/uploaded from Windows
chmod +x "$SCRIPT_DIR/install.sh" "$SCRIPT_DIR/uninstall.sh" "$SCRIPT_DIR/scripts/"*.sh 2>/dev/null || true

# Step 2: Optional host Box64 build
if [[ "$BUILD_HOST_BOX64" -eq 1 ]]; then
    info "Building host dynamic Box64 + Box32..."
    bash "$SCRIPT_DIR/scripts/build-box64-static.sh" --host --ref "$BOX64_REF"
fi

HOST_BOX64="$(detect_host_box64 || echo "/usr/local/bin/box64")"
if [[ -x "$HOST_BOX64" ]]; then
    ok "Host Box64 detected: $HOST_BOX64"
else
    warn "Host Box64 not found at $HOST_BOX64. Host x86 binaries will fall back to QEMU until Box64 is installed."
    if [[ "$NEED_BOX64_RT" -eq 1 ]]; then
        err "Container Box64/Box32 mini-runtime requires dynamic host Box64+Box32 to be installed first (re-run with --build-host-box64 or choose --preset qemu-containers)."
        exit 1
    fi
fi

# Step 3: Build static Box64 if needed
if [[ "$HAVE_BOX64_STATIC" -eq 1 ]]; then
    if [[ "$SKIP_BOX64_STATIC_BUILD" -eq 1 && -x /usr/local/lib/box64-static ]]; then
        ok "Reusing existing /usr/local/lib/box64-static"
    else
        info "Building patched static Box64 for container use (takes ~2-4 minutes)..."
        bash "$SCRIPT_DIR/scripts/build-box64-static.sh" --static --ref "$BOX64_REF" --output /usr/local/lib/box64-static
    fi
fi

# Step 4: Prepare shared Box64+Box32 mini-runtime if needed
if [[ "$NEED_BOX64_RT" -eq 1 ]]; then
    info "Preparing shared Box64+Box32 mini-runtime in /usr/local/lib/box64-rt..."
    bash "$SCRIPT_DIR/scripts/prepare-box64-rt.sh" "$HOST_BOX64" /usr/local/lib/box64-rt
fi

# Step 5: Remove or mask conflicting binfmt_misc configs
info "Checking for conflicting binfmt.d entries..."
if [[ "$BUILD_X64" -eq 1 ]]; then
    rm -f /etc/binfmt.d/box64.conf /etc/binfmt.d/x86_64-dispatch.conf
    for f in /usr/lib/binfmt.d/qemu-x86_64.conf /usr/lib/binfmt.d/box64.conf; do
        if [[ -e "$f" && ! -e "/etc/binfmt.d/$(basename "$f")" ]]; then
            ln -sf /dev/null "/etc/binfmt.d/$(basename "$f")"
            warn "Masked conflicting $f -> /etc/binfmt.d/$(basename "$f")"
        fi
    done
    # Remove any legacy kernel registration that shares x86_64 magic
    for reg in /proc/sys/fs/binfmt_misc/qemu-x86_64 /proc/sys/fs/binfmt_misc/box64 /proc/sys/fs/binfmt_misc/x86_64 /proc/sys/fs/binfmt_misc/x86_64-dispatch; do
        [[ -w "$reg" ]] && echo -1 > "$reg" 2>/dev/null || true
    done
fi
if [[ "$BUILD_I386" -eq 1 ]]; then
    rm -f /etc/binfmt.d/box32.conf /etc/binfmt.d/i386-dispatch.conf
    for f in /usr/lib/binfmt.d/qemu-i386.conf /usr/lib/binfmt.d/box32.conf; do
        if [[ -e "$f" && ! -e "/etc/binfmt.d/$(basename "$f")" ]]; then
            ln -sf /dev/null "/etc/binfmt.d/$(basename "$f")"
            warn "Masked conflicting $f -> /etc/binfmt.d/$(basename "$f")"
        fi
    done
    for reg in /proc/sys/fs/binfmt_misc/qemu-i386 /proc/sys/fs/binfmt_misc/box32 /proc/sys/fs/binfmt_misc/i386 /proc/sys/fs/binfmt_misc/i386-dispatch; do
        [[ -w "$reg" ]] && echo -1 > "$reg" 2>/dev/null || true
    done
fi

# Step 6: Compile & install dispatchers + save persistent source copy
info "Compiling and installing dispatchers..."
make -C "$SCRIPT_DIR" clean
make -C "$SCRIPT_DIR" install \
    BUILD_X64="$BUILD_X64" \
    BUILD_I386="$BUILD_I386" \
    HAVE_BOX64_RT="$HAVE_BOX64_RT" \
    HAVE_BOX64_STATIC="$HAVE_BOX64_STATIC" \
    HAVE_BOX32_RT="$HAVE_BOX32_RT" \
    DEFAULT_HOST_NOBANNER="$DEFAULT_HOST_NOBANNER" \
    DEFAULT_CONTAINER_NOBANNER="$DEFAULT_CONTAINER_NOBANNER" \
    QEMU_X86_64="${QEMU_X64:-/usr/bin/qemu-x86_64}" \
    QEMU_I386="${QEMU_I386:-/usr/bin/qemu-i386}" \
    HOST_BOX64="$HOST_BOX64"

# Save build configuration so future rebuilds remember chosen flags
mkdir -p /etc/arch-comp-dispatcher
cat <<EOF > /etc/arch-comp-dispatcher/config.env
BUILD_X64=$BUILD_X64
BUILD_I386=$BUILD_I386
HAVE_BOX64_RT=$HAVE_BOX64_RT
HAVE_BOX64_STATIC=$HAVE_BOX64_STATIC
HAVE_BOX32_RT=$HAVE_BOX32_RT
DEFAULT_HOST_NOBANNER=$DEFAULT_HOST_NOBANNER
DEFAULT_CONTAINER_NOBANNER=$DEFAULT_CONTAINER_NOBANNER
QEMU_X86_64=${QEMU_X64:-/usr/bin/qemu-x86_64}
QEMU_I386=${QEMU_I386:-/usr/bin/qemu-i386}
HOST_BOX64=$HOST_BOX64
EOF

echo ""
ok "arch-comp-dispatcher (ACD) installation complete!"
[[ "$BUILD_X64" -eq 1 ]] && ls -lh /usr/local/bin/acd-x86_64
[[ "$BUILD_I386" -eq 1 ]] && ls -lh /usr/local/bin/acd-i386

if [[ "$RUN_VERIFY" -eq 1 ]]; then
    echo ""
    info "Running verification suite..."
    bash "$SCRIPT_DIR/scripts/verify.sh"
fi

echo ""
echo "Tips:"
echo "  - Force QEMU on any command or Pelican container:  ACD_MODE=qemu"
echo "  - Reveal Box64 banner inside a container:          BOX64_NOBANNER=0"
echo "  - Uninstall anytime:                               sudo ./uninstall.sh"
