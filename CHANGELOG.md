# Changelog

## v1.0.0 — Initial Release (`arch-comp-dispatcher` / ACD)

- **Smart `acd-x86_64` (`binfmt_misc :FP`):**
  - Routes bare-metal host `x86_64` binaries to dynamic host Box64 with zero prefix.
  - Inspects ELF64 `PT_INTERP` and canonical path inside containers:
    - Workload / app / JVM / runtime `glibc` ELFs default (`--preset full`) to the shared full-symbol **Box64+Box32 mini-runtime** (`/tmp/.acd-box64-rt-v01/box64`, using exact-length in-place `PT_INTERP` + `ld.so` search-path patching so the kernel maps `box64` directly at `0x34800000` with a 32-bit `brk()` heap required by Box32/SteamCMD, supporting 100% of upstream Box64 symbols including `__xmknod` for OpenJDK `libnio.so` and zero static Box64 compile time).
    - Optional `--preset in-memory` embeds patched `box64-static` (`patches/box64-static.patch`) for zero `/tmp` writes in containers.
    - Container OS plumbing (`/bin/*`, `/sbin/*`, `/usr/bin/*`, `/usr/sbin/*`, `apt*`/`dpkg*`), `musl`/Alpine, static ELFs, and read-only/`noexec` `/tmp` containers route cleanly to pure in-memory `qemu-x86_64`.
  - Includes automatic HotSpot JVM Box64 safety defaults (`BOX64_DYNAREC_INTERP_SIGNAL=1`, `BOX64_DYNACACHE=0`, `BOX64_DYNAREC_STRONGMEM=2`, `BOX64_AVX=0`, etc.) and `-XX:-TieredCompilation` injection for `java`/`javaw` (eliminating C1 `nmethod` entry-patching torn-read crashes while keeping C2 JIT active; opt out via `ACD_NO_JVM_FIX=1`), startup `popen("lscpu")` recursion short-circuit, stale `BOX64_ARG0` sanitization, `BOX64_LOG=0` PTY spam suppression, and `_ACD_BOX64_DEPTH` circuit breaker.
  - Fixes AArch64 static `.incbin` GOT folding via `.global` + `.hidden` symbols.
- **Smart `acd-i386` (`binfmt_misc :FP`):**
  - Routes bare-metal host 32-bit `i386` binaries to host Box32.
  - Shares the race-free atomic (`mkdtemp` + `rename`) Box64+Box32 mini-runtime (`src/box64_rt.h`) for 32-bit `glibc` apps/games/SteamCMD inside unmodified containers (`0755` permissions for non-root users).
  - Routes 32-bit OS coreutils, `musl`, static ELFs, and read-only/`noexec` `/tmp` containers to pure in-memory `qemu-i386`.
- **Interactive & CLI `install.sh` + `uninstall.sh`:**
  - Supports 4 presets (`full`, `in-memory`, `qemu-containers`, `x64-only`) plus custom mix-and-match options, `ACD_MODE` runtime overrides (with `X86_DISPATCH` fallback alias), conflicting `binfmt.d` masking, and a cgroup-capped `scripts/verify.sh` test suite.
