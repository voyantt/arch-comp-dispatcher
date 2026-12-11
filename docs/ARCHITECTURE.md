# Architecture & Internals

This document explains how **arch-comp-dispatcher (ACD)** routes foreign `x86_64` and `i386` ELF binaries transparently across bare-metal hosts and isolated container mount namespaces without weakening Docker's AppArmor or seccomp security profiles.

---

## 1. Kernel Registration (`binfmt_misc :FP`)

Both dispatchers are registered in `/etc/binfmt.d/` with the `:FP` flags:

- **`F` (`fix-binary`):** The kernel opens `/usr/local/bin/acd-x86_64` and `/usr/local/bin/acd-i386` at registration time and pins their file descriptors. Even inside an isolated Docker container whose rootfs contains only `x86_64` or `i386` files, the kernel can still execute the host dispatcher directly.
- **`P` (`preserve-argv[0]`):** Passes `argv[1]` = executable path, `argv[2]` = original `argv[0]`, and `argv[3..]` = original arguments.
  - For QEMU, the dispatcher passes `-0 <argv[2]> <argv[1]> <argv[3..]>`, keeping multi-call binaries (`busybox`, `ash`, `sh`) working cleanly.
  - For Box64/Box32, when `argv[2] != argv[1]`, the dispatcher exports `BOX64_ARG0=<argv[2]>`.

> **Important:** Because `:F` pins the open inode at registration time, replacing `/usr/local/bin/acd-x86_64` or `acd-i386` requires restarting `systemd-binfmt` (which `make install` and `install.sh` do automatically).

---

## 2. In-Memory Payload Execution (`memfd_create` + `execveat`)

To embed static payloads (`box64-static`, `qemu-x86_64`, `qemu-i386`) inside the statically linked ARM64 dispatchers:

1. **`.global` + `.hidden` on `.incbin` symbols:** On AArch64 with GCC `-O2 -static`, omitting `.global` on inline-assembly labels referenced via `extern` in C causes `ld` to fold both `start` and `end` to the same GOT entry (`end - start == 0`), producing an empty `memfd` and `ENOEXEC`. Declaring `.global` + `.hidden` eliminates this linker pitfall.
2. **Defense-in-depth exec chain (`src/dispatch_common.h`):**
   - **Primary (`memfd`):** `memfd_create(tag, MFD_CLOEXEC | MFD_EXEC)` (falling back to `MFD_CLOEXEC` on older kernels), write payload, reopen `/proc/self/fd/<fd>` as `O_RDONLY | O_CLOEXEC` (closing the writable fd first to prevent `ETXTBSY`), and invoke `SYS_execveat(exec_fd, "", argv, envp, AT_EMPTY_PATH)`.
   - **Fallback 1 (`O_TMPFILE`):** Unlinked `O_TMPFILE` in `/tmp`, then `/dev/shm`, reopened `O_RDONLY` before `execveat`.
   - **Fallback 2 (named temp file):** Only attempted if `execveat` itself is blocked by a custom seccomp/AppArmor policy.

---

## 3. Smart ELF `PT_INTERP` & Path Routing (`acd-x86_64`)

Inside containers (`/.dockerenv` or `/run/.containerenv` present), `acd-x86_64` canonicalizes the target path and reads the ELF64 program headers directly via `pread()`:

- **Workload / app / runtime `glibc` ELFs** (`PT_INTERP` contains `ld-linux-x86-64.so` and not `musl` — including `/home/container/*`, `/opt/*`, `/app/*`, `/usr/local/*`, and compute runtimes like `java`, `python3`, `node`, `dotnet`, `mono`, `wine`, `7z`, `ffmpeg`):
  - **Default (`--preset full`, `HAVE_BOX64_RT=1`):** Routed to the **shared full-symbol Box64+Box32 mini-runtime** (`/tmp/.acd-box64-rt-v01/box64`). Because this is the full dynamic Box64 binary paired with its 9 ARM64 glibc `.so` files, it includes 100% of upstream Box64's wrapped glibc symbols (including `__xmknod` required by OpenJDK `libnio.so`, `ether_ntoa_r`, `__fgets_unlocked_chk`, `arc4random_buf`, etc.) and requires zero `box64-static` compilation during install.
  - **Automatic HotSpot JVM profile:** When launching `java` / `javaw` / `javac` / `jshell`, `acd-x86_64` automatically injects safe Box64 DynaRec defaults (`BOX64_AVX=0`, `BOX64_SSE42=0`, `BOX64_DYNAREC_STRONGMEM=2`, `BOX64_DYNAREC_BIGBLOCK=0`, `BOX64_DYNAREC_SAFEFLAGS=2`, `BOX64_DYNAREC_CALLRET=0`, `BOX64_DYNAREC_DIRTY=0`, `BOX64_DYNAREC_INTERP_SIGNAL=1`, `BOX64_DYNACACHE=0`) unless explicitly overridden in the environment. For `java`/`javaw` application launches (skipping `-version`/`-help` and explicit Tiered/`-Xint`/`-Xcomp` overrides), it also prepends `-XX:-TieredCompilation` to disable HotSpot C1's concurrent `nmethod` entry patching (which otherwise races with Box64's byte-by-byte x86 decoder and causes torn-read `SIGSEGV`/`SIGILL`), keeping C2 JIT active. Set `ACD_NO_JVM_FIX=1` to opt out. Non-Java workloads keep full AVX2/BIGBLOCK speed untouched.
  - **Optional pure in-memory mode (`--preset in-memory`, `HAVE_BOX64_STATIC=1`):** Routed to embedded patched `box64-static` directly via `memfd_create` + `execveat` with zero `/tmp` writes.
  - **Read-only / `noexec` `/tmp`:** Automatically falls back to `box64-static` (if embedded) or pure in-memory `qemu-x86_64`.
- **Container OS plumbing** (`/bin/*`, `/sbin/*`, `/usr/bin/*`, `/usr/sbin/*`, `/lib/*`, `/usr/lib/*` minus compute runtimes, plus package-manager subtrees `apt*`/`dpkg*`/`dnf`/`yum`/`rpm`/`pacman` with scoped `ACD_MODE=qemu`): Routed to embedded `qemu-x86_64` for 100% compatibility across Debian 12/13, Ubuntu 22.04/24.04+, Fedora, and Arch entrypoints (`tini`, `bash`, `ip`, `sed`, `gpgv`, `apt-get`).
- **No `PT_INTERP` (static `x86_64` ELF, e.g., Go tools, `7zzs`, `busybox-static`) or `musl` (Alpine `ld-musl-x86_64.so.1`):** Routed to embedded `qemu-x86_64`.

### Why `patches/box64-static.patch` Exists (for `--preset in-memory`)

When `--preset in-memory` (`HAVE_BOX64_STATIC=1`) is chosen instead of the default shared mini-runtime, upstream Box64's experimental `-DSTATICBUILD=ON` has two blockers inside containers:

1. **Broken `getopt` / `getopt_long`:** Upstream excludes `globalsymbols.c` in `STATICBUILD` and stubs `my_updateGlobalOpt()` / `my_checkGlobalOpt()` as empty no-ops, causing GNU coreutils (`uname -m`, `ls -la`, `grep -i`, `head -n1`, `tar`, `apt`) to fail because `optind`/`optarg` are never synced back to guest memory. Our patch restores `optarg`/`optind`/`opterr`/`optopt` synchronization under `#ifdef STATICBUILD`.
2. **`memfd` child-process `execve`:** Box64 normally intercepts `execv`/`execve`/`execvp`/`execvpe`/`posix_spawn`/`posix_spawnp` and prepends `my_context->box64path`. When launched from a `memfd`, `box64path` is not an executable file on disk, so child processes would fail with `ENOENT`. Our patch checks `access(my_context->box64path, X_OK) != 0` and delegates child execs directly to the kernel so `binfmt_misc` dispatches each child (`glibc`, `musl`, static, `i386`) cleanly.
3. **Non-executable `argv[0]` for `realpath()`:** Box64 calls `realpath(argv[0], NULL)` during startup and crashes if it returns `NULL`. `acd-x86_64` passes an existing non-executable regular file (`/etc/hosts`, falling back to `/etc/resolv.conf`, `/etc/hostname`, `/etc/passwd`) as `argv[0]` so `realpath()` succeeds while `access(box64path, X_OK) != 0` still activates kernel `binfmt_misc` delegation.

*(Note: Upstream `STATICBUILD=ON` also strips ~50 glibc symbol wrappers such as `__xmknod` needed by OpenJDK `libnio.so`, which is why `--preset full` uses the full dynamic `box64-rt` mini-runtime by default.)*

### Startup `popen("lscpu")` Recursion Guard

During startup, Box64 calls `popen("lscpu", "r")`, which executes `/bin/sh -c -- lscpu`. Inside an `amd64` container, `/bin/sh` is an `x86_64` glibc binary — without protection, Box64 would invoke `/bin/sh` → `acd-x86_64` → Box64 in an infinite fork bomb.

Three independent guards prevent this permanently:
1. Short-circuiting `/bin/sh -c -- lscpu` when `_ACD_BOX64_DEPTH > 0` (returns `1` in <0.01 ms; Box64 falls back cleanly).
2. Routing container OS plumbing (`/bin/sh`, `/bin/dash`, `lscpu`, `tini`, `bash`) to `qemu-x86_64`.
3. Enforcing a hard `_ACD_BOX64_DEPTH` circuit breaker (max depth `32` → forces `ACD_MODE=qemu`).

---

## 4. Shared Box64 + Box32 Mini-Runtime (`src/box64_rt.h`)

Both `acd-x86_64` (`--preset full`) and `acd-i386` share the same self-contained ARM64 Box64+Box32 mini-runtime (`src/box64_rt.h`):

1. `scripts/prepare-box64-rt.sh` packages stripped dynamic `box64` and the 9 ARM64 glibc runtime libraries (`ld1` / `ld-linux-aarch64.so.1`, `libc.so.6`, `libm.so.6`, `libresolv.so.2`, `libgcc_s.so.1`, `libpthread.so.0`, `libdl.so.2`, `librt.so.1`, `libutil.so.1`) into `/usr/local/lib/box64-rt/`.
   - **Direct-exec `PT_INTERP` patching (32-bit `brk()` preservation):** Launching `box64` indirectly via `ld-linux-aarch64.so.1 box64` causes the Linux kernel to place `brk()` at a 48-bit PIE address (`0xaaaa...`), breaking Box32 binaries like SteamCMD (`[BOX32] Warning, pointer 0xaaaa... is not a 32bits value`). Instead of `patchelf` (which corrupts Box64's custom `0x34800000` linker layout), `prepare-box64-rt.sh` performs exact-length in-place string replacements: `PT_INTERP` `/lib/ld-linux-aarch64.so.1` → `/tmp/.acd-box64-rt-v01/ld1` (26 bytes), `ld.so` default dirs `/lib/aarch64-linux-gnu/` → `/tmp/.acd-box64-rt-v01/` (23 bytes) and `/usr/lib/aarch64-linux-gnu/` → `/tmp/.acd-box64-rt-v01/////` (27 bytes), and `/etc/ld.so.cache` → `/tmp/.acd-nocach` (16 bytes). The kernel executes `/tmp/.acd-box64-rt-v01/box64` directly at `0x34800000` with `brk()` below 4 GB — 100% identical to host Box64. (Non-Debian distros without `/lib/aarch64-linux-gnu/` automatically fall back to `src/box64-shim.c`.)
2. Both `acd-x86_64` and `acd-i386` embed the mini-runtime alongside their static QEMU fallback (`qemu-x86_64` / `qemu-i386`).
3. Inside a container, the first 64-bit or 32-bit `glibc` workload binary triggers a race-free atomic directory staging (`mkdtemp("/tmp/.acd-rt-tmp-XXXXXX")` → write all files `0755` + `ld-linux-aarch64.so.1 -> ld1` symlink → single atomic `rename()` to `/tmp/.acd-box64-rt-v01/`, safe under concurrent multi-process launches and non-root users). Subsequent 64-bit and 32-bit launches reuse the same `/tmp/.acd-box64-rt-v01/box64` immediately.
4. For 32-bit containers (`acd-i386`), OS coreutils (`/bin/*`, `/sbin/*`, `/usr/bin/*`, `/usr/sbin/*`, `/lib/*`, `/usr/lib/*`) route to `qemu-i386` because modern Debian 12+ 32-bit coreutils use `RELR` and 64-bit `time_t` symbols not yet wrapped by Box32, while non-system 32-bit apps/games (e.g., `/home/container/steamcmd/linux32/steamcmd`, `srcds_linux`) run under Box32 DynaRec.
5. If `/tmp` is read-only or `noexec` (`statvfs` checks `ST_RDONLY | ST_NOEXEC`), staging is skipped cleanly and execution falls back to `box64-static` (if compiled in) or pure in-memory QEMU (`qemu-x86_64` / `qemu-i386`).
