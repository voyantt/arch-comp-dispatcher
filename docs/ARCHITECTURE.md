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

## 3. Smart ELF `PT_INTERP` Routing (`acd-x86_64`)

Inside containers (`/.dockerenv` or `/run/.containerenv` present), `acd-x86_64` reads the target binary's ELF64 program headers directly via `pread()`:

- **`PT_INTERP` contains `ld-linux-x86-64.so` (and not `musl`):** Routed to embedded `box64-static` with `BOX64_NOBANNER=1` (unless overridden).
- **No `PT_INTERP` (static `x86_64` ELF, e.g., Go tools, `7zzs`, `busybox-static`) or `musl` (Alpine `ld-musl-x86_64.so.1`):** Routed to embedded `qemu-x86_64`.
- **`/bin/sh`, `/bin/dash`, `/usr/bin/lscpu`:** Routed to embedded `qemu-x86_64` for fast shell startup and to prevent startup recursion.

### Why `patches/box64-static.patch` Is Required

Upstream Box64 marks `-DSTATICBUILD=ON` as experimental and has two blockers inside containers:

1. **Broken `getopt` / `getopt_long`:** Upstream excludes `globalsymbols.c` in `STATICBUILD` and stubs `my_updateGlobalOpt()` / `my_checkGlobalOpt()` as empty no-ops, causing GNU coreutils (`uname -m`, `ls -la`, `grep -i`, `head -n1`, `tar`, `apt`) to fail because `optind`/`optarg` are never synced back to guest memory. Our patch restores `optarg`/`optind`/`opterr`/`optopt` synchronization under `#ifdef STATICBUILD`.
2. **`memfd` child-process `execve`:** Box64 normally intercepts `execv`/`execve`/`execvp`/`execvpe`/`posix_spawn`/`posix_spawnp` and prepends `my_context->box64path`. When launched from a `memfd`, `box64path` is not an executable file on disk, so child processes would fail with `ENOENT`. Our patch checks `access(my_context->box64path, X_OK) != 0` and delegates child execs directly to the kernel so `binfmt_misc` dispatches each child (`glibc`, `musl`, static, `i386`) cleanly.
3. **Non-executable `argv[0]` for `realpath()`:** Box64 calls `realpath(argv[0], NULL)` during startup and crashes if it returns `NULL`. `acd-x86_64` passes an existing non-executable regular file (`/etc/hosts`, falling back to `/etc/resolv.conf`, `/etc/hostname`, `/etc/passwd`) as `argv[0]` so `realpath()` succeeds while `access(box64path, X_OK) != 0` still activates kernel `binfmt_misc` delegation.

### Startup `popen("lscpu")` Recursion Guard

During startup, Box64 calls `popen("lscpu", "r")`, which executes `/bin/sh -c -- lscpu`. Inside an `amd64` container, `/bin/sh` is an `x86_64` glibc binary — without protection, `box64-static` would invoke `/bin/sh` → `acd-x86_64` → `box64-static` in an infinite fork bomb.

Three independent guards prevent this permanently:
1. Short-circuiting `/bin/sh -c -- lscpu` when `_ACD_BOX64_DEPTH > 0` (returns `1` in <0.01 ms; Box64 falls back cleanly).
2. Routing `/bin/sh`, `/bin/dash`, and `lscpu` to `qemu-x86_64` in containers.
3. Enforcing a hard `_ACD_BOX64_DEPTH` circuit breaker (max depth `12` → forces `ACD_MODE=qemu`).

---

## 4. Container Box32 Mini-Runtime (`acd-i386`)

Upstream Box64 explicitly disables `BOX32` in `STATICBUILD=ON` builds. To still deliver full Box32 DynaRec inside unmodified containers:

1. `scripts/prepare-box64-rt.sh` packages the unpatched stripped dynamic `box64` (`box64.bin`, untouched so its custom `0x34800000` linker layout stays intact), a tiny static C launcher shim (`src/box64-shim.c`), and the 9 ARM64 glibc runtime libraries (`ld-linux-aarch64.so.1`, `libc.so.6`, `libm.so.6`, `libresolv.so.2`, `libgcc_s.so.1`, `libpthread.so.0`, `libdl.so.2`, `librt.so.1`, `libutil.so.1`) into `/usr/local/lib/box64-rt/`.
2. `acd-i386` embeds all 11 files plus `qemu-i386`.
3. Inside a container:
   - 32-bit OS coreutils (`/bin/*`, `/sbin/*`, `/usr/bin/*`, `/usr/sbin/*`, `/lib/*`, `/usr/lib/*`) route to `qemu-i386` because modern Debian 12+ 32-bit coreutils use `RELR` and 64-bit `time_t` symbols not yet wrapped by Box32.
   - Non-system 32-bit `glibc` application/game binaries (e.g., `/home/container/steamcmd/linux32/steamcmd`, dedicated game servers) trigger a one-time atomic extraction (`mkstemp` + `fchmod(0755)` + `rename`, gated by `.ready`) into `/tmp/.acd-box64-rt-v1/` and run via `/tmp/.acd-box64-rt-v1/box64` (Box32 DynaRec).
   - If `/tmp` is read-only or `noexec` (`statvfs` checks `ST_RDONLY | ST_NOEXEC`), extraction is skipped cleanly and execution falls back to pure in-memory `qemu-i386`.
