# Pelican Panel & Pterodactyl Wings Guide

**arch-comp-dispatcher (ACD)** was built specifically for ARM64 game-server hosts (such as Oracle Cloud Ampere A1) running **Pelican Panel + Wings** or **Pterodactyl**, letting you import standard `linux/amd64` Eggs and Yolks **without modifying them**.

---

## How Unmodified `amd64` Eggs Run Automatically

When Wings pulls and starts an unmodified `linux/amd64` Egg/Yolk:

1. **Install scripts (`bash`, `curl`, `tar`, `unzip`, `apt-get`, `jq`):**
   - 64-bit `glibc` tools run transparently under embedded `box64-static` with `BOX64_NOBANNER=1` so `$(...)` output captures aren't polluted by `[BOX64]` banners.
   - `/bin/sh` and Alpine (`musl`) install containers run under `qemu-x86_64`.
2. **SteamCMD (`linux32/steamcmd`):**
   - Because SteamCMD lives under `/home/container/...` (outside `/usr/bin`), `acd-i386` automatically extracts `/tmp/.acd-box64-rt-v1/` (`0755`, compatible with Pelican's non-root `container` user) and runs it under **Box32 DynaRec** (with automatic fallback to `qemu-i386` if `/tmp` is read-only or `noexec`).
3. **Game server binaries:**
   - **64-bit `x86_64` game servers** (Palworld, Enshrouded, Valheim, Vintage Story, Terraria, Factorio, etc.) automatically run on **`box64-static`** at ~99% of native `yolks:box64` per-core speed.
   - **32-bit `i386` game servers** (Source/GoldSrc `srcds_linux`, older dedicated servers) automatically run on **Box32 DynaRec**.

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

## When to Still Use Native `ghcr.io/pelican-eggs/yolks:box64`

You generally don't need to edit eggs anymore, but switching a specific server to a native `arm64` Box64 Yolk can still be useful if:
- The game requires host-wrapped non-core libraries (such as audio/GUI libraries not compiled into `box64-static`), or
- You want zero container `/tmp` footprint even for heavy 32-bit workloads.

Because ACD only intercepts `x86_64` and `i386` ELFs, native `arm64` containers (`yolks:box64`, Traefik, Pelican Panel, MongoDB, native Java/Minecraft) bypass ACD completely with zero overhead.
