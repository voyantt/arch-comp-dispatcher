# Changelog

## v1.0.0 — Initial Release (`arch-comp-dispatcher` / ACD)

- **Smart `acd-x86_64` (`binfmt_misc :FP`):**
  - Routes bare-metal host `x86_64` binaries to dynamic host Box64 with zero prefix.
  - Inspects ELF64 `PT_INTERP` inside containers to route `glibc` binaries to embedded patched `box64-static` (pure in-memory `memfd_create` + `execveat`) and `musl`/Alpine/static ELFs to embedded `qemu-x86_64`.
  - Includes `patches/box64-static.patch` restoring `getopt`/`getopt_long` global syncing (`optind`/`optarg`) and delegating child `exec*`/`posix_spawn*` calls to kernel `binfmt_misc` when launched from `memfd`.
  - Includes startup `popen("lscpu")` recursion short-circuit and `_ACD_BOX64_DEPTH` circuit breaker.
  - Fixes AArch64 static `.incbin` GOT folding via `.global` + `.hidden` symbols.
- **Smart `acd-i386` (`binfmt_misc :FP`):**
  - Routes bare-metal host 32-bit `i386` binaries to host Box32.
  - Embeds a self-contained Box64+Box32 mini-runtime + static launcher shim for 32-bit `glibc` apps/games/SteamCMD inside unmodified containers (atomically extracted once to `/tmp/.acd-box64-rt-v1` with `0755` permissions for non-root users).
  - Routes 32-bit OS coreutils, `musl`, static ELFs, and read-only/`noexec` `/tmp` containers to pure in-memory `qemu-i386`.
- **Interactive & CLI `install.sh` + `uninstall.sh`:**
  - Supports 4 presets (`full`, `in-memory`, `qemu-containers`, `x64-only`) plus custom mix-and-match options, `ACD_MODE` runtime overrides (with `X86_DISPATCH` fallback alias), conflicting `binfmt.d` masking, and a cgroup-capped `scripts/verify.sh` test suite.
