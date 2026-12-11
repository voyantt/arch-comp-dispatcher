#!/usr/bin/env bash
set -euo pipefail

# Build a patched static Box64 (-DSTATICBUILD=ON -DBOX32=OFF) for in-memory container use,
# or build host dynamic Box64+Box32 when invoked with --host.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
PATCH_FILE="$REPO_DIR/patches/box64-static.patch"

MODE="static"
BOX64_REF="main"
OUT_PATH="/usr/local/lib/box64-static"
KEEP_SRC=0
JOBS="$(nproc 2>/dev/null || echo 4)"

usage() {
    cat <<EOF
Usage: $(basename "$0") [options]
  --static              Build patched static Box64 for containers (default)
  --host                Build and install dynamic host Box64 with Box32 enabled
  --ref <git-ref>       Box64 git branch, tag, or commit (default: main)
  --output <path>       Output path for static binary (default: /usr/local/lib/box64-static)
  --jobs <N>            Parallel make jobs (default: $(nproc 2>/dev/null || echo 4))
  --keep-src            Keep temporary /tmp/box64-build-src directory after build
  -h, --help            Show this help
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --static)   MODE="static"; shift ;;
        --host)     MODE="host"; shift ;;
        --ref)      BOX64_REF="$2"; shift 2 ;;
        --output)   OUT_PATH="$2"; shift 2 ;;
        --jobs)     JOBS="$2"; shift 2 ;;
        --keep-src) KEEP_SRC=1; shift ;;
        -h|--help)  usage; exit 0 ;;
        *)          echo "Unknown option: $1" >&2; usage; exit 1 ;;
    esac
done

for cmd in git cmake make gcc strip; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        echo "ERROR: required tool '$cmd' not found. Install build-essential, cmake, and git." >&2
        exit 1
    fi
done

WORK_DIR="/tmp/box64-build-src"
cleanup() {
    if [[ "$KEEP_SRC" -eq 0 && -d "$WORK_DIR" ]]; then
        rm -rf "$WORK_DIR"
    fi
}
trap cleanup EXIT

echo "[box64] Cloning ptitSeb/box64 (ref: $BOX64_REF)..."
rm -rf "$WORK_DIR"
if [[ "$BOX64_REF" == "main" ]]; then
    git clone --depth=1 https://github.com/ptitSeb/box64.git "$WORK_DIR"
else
    git clone --depth=100 https://github.com/ptitSeb/box64.git "$WORK_DIR"
    (cd "$WORK_DIR" && git checkout "$BOX64_REF")
fi

cd "$WORK_DIR"

if [[ "$MODE" == "host" ]]; then
    echo "[box64] Building dynamic host Box64 + Box32 (ARM_DYNAREC=ON, BOX32=ON)..."
    mkdir -p build-host
    cd build-host
    cmake .. -DARM_DYNAREC=ON -DBOX32=ON -DCMAKE_BUILD_TYPE=RelWithDebInfo
    make -j"$JOBS"
    make install
    # Remove default box64 binfmt so acd-x86_64 / acd-i386 stay in control
    rm -f /etc/binfmt.d/box64.conf /etc/binfmt.d/box32.conf
    echo "[box64] Host Box64 installed: $(/usr/local/bin/box64 --version)"
    exit 0
fi

echo "[box64] Applying STATICBUILD getopt + memfd binfmt delegation patch..."
if git apply --check "$PATCH_FILE" 2>/dev/null; then
    git apply "$PATCH_FILE"
    echo "[box64] Applied patch cleanly via git apply."
elif command -v patch >/dev/null 2>&1 && patch -p1 --fuzz=3 --dry-run < "$PATCH_FILE" >/dev/null 2>&1; then
    patch -p1 --fuzz=3 < "$PATCH_FILE"
    echo "[box64] Applied patch via patch --fuzz=3."
else
    echo "[box64] Patch context shifted on this Box64 revision; applying targeted Python patcher..."
    python3 - << 'PY'
import sys

p = "src/wrapped/wrappedlibc.c"
s = open(p).read()

# 1. Restore getopt global syncing in STATICBUILD
old_opt = """#ifdef STATICBUILD
void my_updateGlobalOpt() {}
void my_checkGlobalOpt() {}
#endif"""
new_opt = """#ifdef STATICBUILD
static void sync_global_opt(int to_host)
{
    uintptr_t globoffs, globend;
    #define SYNC_OPT(A) do { \\
        if (GetGlobalNoWeakSymbolStartEnd(my_context->maplib, #A, &globoffs, &globend, -1, NULL, 0, NULL)) { \\
            if (to_host) memcpy(&A, (void*)globoffs, sizeof(A)); \\
            else memcpy((void*)globoffs, &A, sizeof(A)); \\
        } \\
        if (GetGlobalNoWeakSymbolStartEnd(my_context->maplib, #A, &globoffs, &globend, 2, "GLIBC_2.2.5", 1, NULL)) { \\
            if (to_host) memcpy(&A, (void*)globoffs, sizeof(A)); \\
            else memcpy((void*)globoffs, &A, sizeof(A)); \\
        } \\
    } while(0)
    SYNC_OPT(optarg);
    SYNC_OPT(optind);
    SYNC_OPT(opterr);
    SYNC_OPT(optopt);
    #undef SYNC_OPT
}
void my_updateGlobalOpt() { sync_global_opt(1); }
void my_checkGlobalOpt()  { sync_global_opt(0); }
#endif"""
if old_opt in s:
    s = s.replace(old_opt, new_opt, 1)
else:
    print("WARN: getopt STATICBUILD stub not found (may already be fixed upstream)", file=sys.stderr)

# 2. Delegate child execs to kernel binfmt_misc when box64path is not on disk (memfd)
helper = """#ifdef STATICBUILD
static int box64_use_kernel_binfmt(void)
{
    return !my_context->box64path || access(my_context->box64path, X_OK) != 0;
}
#endif

"""
t_execv = "EXPORT int32_t my_execv(x64emu_t* emu, const char* path, char* const argv[])\n{"
assert t_execv in s, "my_execv signature not found"
s = s.replace(t_execv, helper + t_execv + """
#ifdef STATICBUILD
    if (box64_use_kernel_binfmt()) {
        if (isProcSelf(path, "exe")) path = emu->context->fullpath;
        char** envv = NULL;
        if (my_environ != my_context->envv) envv = my_environ;
        if (my__environ != my_context->envv) envv = my__environ;
        if (my___environ != my_context->envv) envv = my___environ;
        return envv ? execve(path, argv, envv) : execv(path, argv);
    }
#endif""", 1)

t_execve = "EXPORT int32_t my_execve(x64emu_t* emu, const char* path, char* const argv[], char* const envp[])\n{\n    if(!isPathValid(path))\n        return execve(path, argv, envp);"
assert t_execve in s, "my_execve signature not found"
s = s.replace(t_execve, t_execve + """
#ifdef STATICBUILD
    if (box64_use_kernel_binfmt()) {
        if (envp == my_context->envv && environ) envp = environ;
        if (isProcSelf(path, "exe")) path = emu->context->fullpath;
        return execve(path, argv, envp);
    }
#endif""", 1)

t_execvp = "EXPORT int32_t my_execvp(x64emu_t* emu, const char* path, char* const argv[])\n{"
assert t_execvp in s, "my_execvp signature not found"
s = s.replace(t_execvp, t_execvp + """
#ifdef STATICBUILD
    if (box64_use_kernel_binfmt()) {
        if (isProcSelf(path, "exe")) path = emu->context->fullpath;
        char** envv = NULL;
        if (my_environ != my_context->envv) envv = my_environ;
        if (my__environ != my_context->envv) envv = my__environ;
        if (my___environ != my_context->envv) envv = my___environ;
        return envv ? execvpe(path, argv, envv) : execvp(path, argv);
    }
#endif""", 1)

t_execvpe = "EXPORT int32_t my_execvpe(x64emu_t* emu, const char* path, char* argv[], char* const envp[])\n{"
assert t_execvpe in s, "my_execvpe signature not found"
s = s.replace(t_execvpe, t_execvpe + """
#ifdef STATICBUILD
    if (box64_use_kernel_binfmt()) {
        if (envp == my_context->envv && environ) envp = environ;
        if (isProcSelf(path, "exe")) path = emu->context->fullpath;
        return execvpe(path, argv, envp);
    }
#endif""", 1)

t_spawn = "EXPORT int32_t my_posix_spawn(x64emu_t* emu, pid_t* pid, const char* fullpath,\n    const posix_spawn_file_actions_t *actions, const posix_spawnattr_t* attrp,  char* const argv[], char* const envp[])\n{"
assert t_spawn in s, "my_posix_spawn signature not found"
s = s.replace(t_spawn, t_spawn + """
#ifdef STATICBUILD
    if (box64_use_kernel_binfmt()) {
        if (envp == my_context->envv && environ) envp = environ;
        if (isProcSelf(fullpath, "exe")) fullpath = emu->context->fullpath;
        return posix_spawn(pid, fullpath, actions, attrp, argv, envp);
    }
#endif""", 1)

t_spawnp = "EXPORT int32_t my_posix_spawnp(x64emu_t* emu, pid_t* pid, const char* path,\n    const posix_spawn_file_actions_t *actions, const posix_spawnattr_t* attrp,  char* const argv[], char* const envp[])\n{"
assert t_spawnp in s, "my_posix_spawnp signature not found"
s = s.replace(t_spawnp, t_spawnp + """
#ifdef STATICBUILD
    if (box64_use_kernel_binfmt()) {
        if (envp == my_context->envv && environ) envp = environ;
        if (isProcSelf(path, "exe")) return posix_spawn(pid, emu->context->fullpath, actions, attrp, argv, envp);
        return posix_spawnp(pid, path, actions, attrp, argv, envp);
    }
#endif""", 1)

open(p, "w").write(s)
print("[box64] Python fallback patch applied cleanly.")
PY
fi

echo "[box64] Building static Box64 (-DARM_DYNAREC=ON -DSTATICBUILD=ON -DBOX32=OFF)..."
mkdir -p build-static
cd build-static
cmake .. -DARM_DYNAREC=ON -DSTATICBUILD=ON -DBOX32=OFF -DCMAKE_BUILD_TYPE=Release
make -j"$JOBS"

mkdir -p "$(dirname "$OUT_PATH")"
cp box64 "${OUT_PATH}.new"
strip "${OUT_PATH}.new"
chmod 0755 "${OUT_PATH}.new"
mv -f "${OUT_PATH}.new" "$OUT_PATH"
echo "[box64] Installed static Box64 to $OUT_PATH ($(du -h "$OUT_PATH" | cut -f1))"
"$OUT_PATH" --version
