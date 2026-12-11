# Pelican Panel & Pterodactyl Wings Guide

**arch-comp-dispatcher (ACD)** was built specifically for ARM64 game-server hosts (such as Oracle Cloud Ampere A1) running **Pelican Panel + Wings** or **Pterodactyl**, letting you import standard `linux/amd64` Eggs and Yolks **without modifying them**.

---

## How Unmodified `amd64` Eggs Run Automatically

When Wings pulls and starts an unmodified `linux/amd64` Egg/Yolk:

1. **Install scripts & entrypoints (`tini`, `bash`, `ip`, `sed`, `curl`, `tar`, `unzip`, `apt-get`, `jq`):**
   - Container OS plumbing (`/bin/*`, `/usr/bin/*`, `apt-get`, `dpkg`, etc.) and Alpine (`musl`) install containers run under embedded `qemu-x86_64` with zero `dlerror` or glibc version conflicts across Debian 12/13, Ubuntu 22.04/24.04+, Fedora, and Arch.
   - `BOX64_NOBANNER=1` is enabled inside containers so `$(...)` output captures aren't polluted by `[BOX64]` banners.
2. **SteamCMD (`linux32/steamcmd`):**
   - Because SteamCMD lives under `/home/container/...` or `/mnt/server/...` (outside `/usr/bin`), `acd-i386` automatically stages `/tmp/.acd-box64-rt-v01/` (`0755`, direct-exec `0x34800000` layout preserving 32-bit `brk()`) and runs it under **Box32 DynaRec** (with automatic fallback to `qemu-i386` if `/tmp` is read-only or `noexec`).
3. **Game server binaries & runtimes:**
   - **64-bit `x86_64` game servers & JVMs** (Palworld, Enshrouded, Valheim, Vintage Story, Terraria, Factorio, OpenJDK/Minecraft, etc.) automatically run on the **shared full-symbol Box64+Box32 mini-runtime** (`/tmp/.acd-box64-rt-v01/box64`) at ~100% of native `yolks:box64` speed — including full glibc symbols like `__xmknod` required by OpenJDK `libnio.so`.
   - **32-bit `i386` game servers** (Source/GoldSrc `srcds_linux`, older dedicated servers) share the same **Box32 DynaRec** runtime automatically.

---

## Pelican Tips for `amd64`-Only Yolks & SteamCMD Eggs

1. **Pulling `amd64`-only Yolks (`no matching manifest for linux/arm64`):**
   Pelican Wings passes `platform: linux/arm64` when pulling Docker tags. If a Yolk only publishes an `amd64` manifest inside an OCI index (such as `ghcr.io/parkervcp/steamcmd:sniper`):
   - **Option A (No SSH):** Replace the tag in **Startup → Docker Image** with its direct `linux/amd64` manifest digest (find it with `docker manifest inspect <image:tag>`), e.g. `ghcr.io/parkervcp/steamcmd@sha256:...`.
   - **Option B (Local pre-pull):** Run `docker pull --platform linux/amd64 <image:tag>` on the host and prefix the Docker Image in Pelican with **`~`** (e.g. `~ghcr.io/parkervcp/steamcmd:sniper`) so Wings uses the local image without calling `ImagePull`.
2. **SteamCMD inside native `arm64` installer containers (`Couldn't find steamcmd at .../linuxarm64/steamcmd`):**
   Valve's updated `steamcmd.sh` checks `uname -m` and defaults to `linuxarm64` when run inside a native `arm64` install container (such as `ghcr.io/parkervcp/installers:debian`). Set **`STEAM_PLATFORM=linux32`** in the Egg/Server environment variables (or use an `amd64` installer image) so `steamcmd.sh` launches `linux32/steamcmd` transparently under Box32.

---

## Per-Server Escape Hatches (No Egg/Yolk Edits)

If a specific game server or installer hits a Box64/Box32 compatibility bug, open that server's **Startup → Environment Variables** (or Wings container env) and set:

| Env Variable | When to Use |
| --- | --- |
| `ACD_MODE=qemu` | Forces `qemu-x86_64` / `qemu-i386` for that container only (useful for debugging or incompatible JIT/anti-cheat binaries). |
| `BOX64_NOBANNER=0` | Shows `[BOX64]` startup lines in the Pelican console so you can verify Box64/Box32 is active. |
| `BOX64_LOG=1` | Prints wrapped/emulated shared library resolution to diagnose missing `.so` dependencies. |
| `BOX64_DYNAREC_STRONGMEM=1` | Enables stronger memory-ordering emulation if a multithreaded Unity/Unreal server crashes randomly on ARM64. |

---

## Note on Java / Minecraft Servers (`yolks:java_*`)

ACD includes full-symbol `box64-rt` support (fixing OpenJDK `libnio.so` `__xmknod`) and automatically applies a HotSpot JVM safety profile (`-XX:-TieredCompilation` to eliminate C1 `nmethod` entry-patching races while keeping C2 JIT active, plus conservative Box64 DynaRec settings; opt out with `ACD_NO_JVM_FIX=1`) so unmodified `amd64` Java tools, installers, and Paper/Minecraft servers boot and run reliably with zero Egg edits.

Even though `amd64` Java containers work out of the box, **prefer native `arm64` Java Yolks (such as `ghcr.io/pelican-eggs/yolks:java_25`) for production Minecraft/Java servers** whenever available: Java bytecode is architecture-independent, so native `arm64` OpenJDK runs at 100% native speed without double-JIT overhead.

> **PaperMC / Spark profiler note:** If you do run an `amd64` PaperMC container under Box64, set `spark.enabled: false` in `config/paper-global.yml`. Spark's bundled `libasyncProfiler.so` fires 100 Hz `SIGVTALRM` signals that intentionally trigger nested `SIGSEGV` faults while walking native stacks, which hits a Box64 `v0.4.5` signal-unwinding bug (`CheckExec` 100% CPU loop). With Spark disabled, `amd64` Paper runs stably under heavy chunk generation and gameplay.

## When to Still Use Native `ghcr.io/pelican-eggs/yolks:box64`

You generally don't need to edit eggs anymore, but switching a specific server to a native `arm64` Box64 Yolk can still be useful if:
- The game requires host-wrapped non-core libraries (such as audio/GUI libraries not bundled in the minimal glibc mini-runtime), or
- You want zero container `/tmp` footprint for heavy workloads.

Because ACD only intercepts `x86_64` and `i386` ELFs, native `arm64` containers (`yolks:box64`, Traefik, Pelican Panel, MongoDB, native Java/Minecraft) bypass ACD completely with zero overhead.
