# arch-comp-dispatcher (ACD)

> **A total x86 & x86_64 compatibility layer for ARM64 Linux.**  
> Made specifically for **Oracle Cloud Ampere A1** instances, and works out of the box on **any ARM64 Ubuntu / Debian / Linux system** (AWS Graviton, Hetzner CAX, Raspberry Pi 4/5, and more).

**Drop-in Box64 + Box32 + QEMU `binfmt_misc` dispatchers for bare-metal ARM64 hosts and unmodified `linux/amd64` & `linux/386` Docker containers.**

- **Run x86 & x86_64 binaries natively without typing `box64`** — transparent Box64 + Box32 DynaRec on the host
- **Run unmodified `amd64` & `i386` Docker containers at Box64/Box32 speed** — no custom images, no editing Pelican Panel / Pterodactyl Wings Eggs or Yolks
- **Zero breakage on Alpine (`musl`), static binaries, or 32-bit OS tools** — automatic per-binary ELF routing with instant QEMU fallback (`ACD_MODE=qemu` override anytime)
- **Built for ARM64 game servers & SteamCMD** — supports 64-bit & 32-bit Steam/Linux dedicated servers, non-root containers, and enforcing AppArmor/seccomp defaults

---

## Why ACD Exists

Registering stock `box64` directly in Linux `binfmt_misc` breaks Docker `linux/amd64` containers because dynamic `box64` depends on host ARM64 glibc libraries that do not exist inside an `amd64` container's rootfs. Conversely, registering `qemu-x86_64` in `binfmt_misc` works in containers, but runs ~6–10× slower than Box64 DynaRec and forces you to type `box64` manually on the host.

**ACD (`arch-comp-dispatcher`)** solves both with two tiny, statically linked `binfmt_misc :FP` C dispatchers (`/usr/local/bin/acd-x86_64` and `/usr/local/bin/acd-i386`) that inspect the execution context and target ELF at launch:

```
x86_64 ELF ──► acd-x86_64 (:FP)
                  ├── Host bare-metal ────────────────────► /usr/local/bin/box64 (dynamic Box64 + Box32)
                  └── Docker / Podman container
                        ├── glibc app / runtime / JVM     ► shared Box64+Box32 mini-runtime (/tmp/.acd-box64-rt-v01)
                        │                                   (or embedded box64-static in --preset in-memory)
                        └── OS plumbing / musl / static   ► embedded qemu-x86_64 (pure in-memory memfd)
                            (or read-only / noexec /tmp)

i386 ELF   ──► acd-i386 (:FP)
                  ├── Host bare-metal ────────────────────► /usr/local/bin/box64 (dynamic Box32)
                  └── Docker / Podman container
                        ├── 32-bit glibc app / game       ► shared Box64+Box32 mini-runtime (/tmp/.acd-box64-rt-v01)
                        └── OS coreutils / musl / static  ► embedded qemu-i386 (pure in-memory memfd)
                            (or read-only / noexec /tmp)
```

---

## Benchmarks (Oracle Cloud Ampere A1 — 4× Neoverse-N1, Ubuntu 26.04, Linux 7.0)

Measured with 7-Zip `26.06` (`7zz b`):

| Workload | Backend | Total MIPS | Per-Core (R/U) MIPS | Notes |
| --- | --- | ---: | ---: | --- |
| Native `arm64` host | Native | 22,841 | 6,060 | Baseline |
| Host `x86_64` (transparent) | Dynamic Box64 `v0.4.5` | **17,084** | **4,780** | ~79% native per-core |
| Native `arm64` `yolks:box64` | Container Box64 `v0.4.5` | **17,095** | **4,797** | Native ARM64 container |
| **Unmodified `amd64` Debian** | **Auto Box64 mini-runtime** | **17,159** | **4,790** | **~100% of `yolks:box64`**, 0 image edits |
| Unmodified `amd64` Debian (`ACD_MODE=qemu`) | Embedded `qemu-x86_64` | 2,352 | 719 | ~6.9× slower than Box64 |
| **Unmodified `i386` Debian (32-bit `7zz`)** | **Auto Box32 mini-runtime** | **11,952** | **3,397** | **>10× faster than `qemu-i386`** |

---

## Quick Start

### Interactive Installer (Recommended)

```bash
git clone https://github.com/voyantt/arch-comp-dispatcher.git
cd arch-comp-dispatcher
sudo bash ./install.sh
```

The interactive wizard inspects your ARM64 system and lets you pick a preset or mix-and-match every option:

1. **Full Stack (Recommended):** Shared full-symbol Box64+Box32 mini-runtime + QEMU for both 64-bit & 32-bit containers (fast install — no `box64-static` compile needed; full glibc/Java NIO/Ubuntu 24.04 compatibility)
2. **Pure In-Memory Containers:** Zero container `/tmp` writes (patched `box64-static` for 64-bit, `qemu-i386` for 32-bit)
3. **QEMU-Only Containers (Fastest install):** Host Box64/Box32 + container QEMU only
4. **64-bit Only:** `acd-x86_64` only (choose `box64-rt + QEMU`, `box64-static + QEMU`, or `QEMU only`)
5. **Custom:** Toggle `x86_64`, `i386`, container backends, Box64 banner policy, host Box64 build, and verification independently

### Non-Interactive / Automated Install

```bash
# Full stack, auto-install apt deps, and run cgroup-capped verification
sudo ./install.sh --preset full --install-deps --verify -y

# Pure in-memory (no /tmp extraction in containers)
sudo ./install.sh --preset in-memory --install-deps -y

# Fast install: Host Box64 + Container QEMU only
sudo ./install.sh --preset qemu-containers --install-deps -y

# Custom combo: 64-bit Box64 mini-runtime + 32-bit QEMU + silent banner everywhere
sudo ./install.sh \
  --with-x64 --x64-container box64-rt \
  --with-i386 --i386-container qemu \
  --banner silent --install-deps -y
```

Run `sudo ./install.sh --help` for the full flag list.

---

## Runtime Environment Overrides

Control routing per-command or per-container (e.g., via Pelican Server Environment Variables) with zero image changes:

| Variable | Effect |
| --- | --- |
| `ACD_MODE=qemu` | Force embedded `qemu-x86_64` / `qemu-i386` (instant escape hatch if an app hits a Box64/Box32 bug) |
| `ACD_MODE=box64` | Force Box64 (mini-runtime or `box64-static` in containers, dynamic `box64` on host) |
| `ACD_MODE=box32` | Force Box32 mini-runtime for 32-bit binaries inside containers (even system paths) |
| `ACD_NO_JVM_FIX=1` | Disable ACD's automatic OpenJDK HotSpot JVM safety flags (`-XX:-TieredCompilation` and conservative Box64 DynaRec env) |
| `BOX64_NOBANNER=0` | Re-enable the `[BOX64]` startup banner inside containers for debugging |
| `BOX64_LOG=1` | Print verbose Box64/Box32 library loading logs |

*(Legacy alias `X86_DISPATCH` is also honored when `ACD_MODE` is unset.)*

---

## Requirements

- **Architecture:** ARM64 (`aarch64`) Linux host (Oracle Cloud Ampere A1, AWS Graviton, Hetzner CAX, Raspberry Pi 4/5, etc.)
- **Kernel:** Linux with `binfmt_misc` and `memfd_create` support (tested through Linux `7.0` with enforcing AppArmor `docker-default`)
- **Packages:** `gcc`, `binutils` (`strip`), `file`, `qemu-user-static` (Ubuntu 22.04/24.04, Debian 12) or `qemu-user` (Ubuntu 25.04+/Debian 13+ static-pie), plus `cmake`, `git`, `python3` when compiling host Box64 or `--preset in-memory` (`box64-static`)
- **Host Box64:** Existing `/usr/local/bin/box64` or `/usr/bin/box64` (or let `install.sh --build-host-box64` compile Box64+Box32 for you)

---

## Documentation

- [Architecture & Internals](docs/ARCHITECTURE.md) — `binfmt_misc :FP`, `PT_INTERP` ELF inspection, Box64 `STATICBUILD` patch, recursion circuit breaker, and Box32 mini-runtime design
- [Pelican Panel / Pterodactyl Guide](docs/PELICAN.md) — Running unmodified `amd64` game server Eggs, SteamCMD, non-root `uid=988` containers, and per-server overrides
- [Troubleshooting & Maintenance](docs/TROUBLESHOOTING.md) — Debugging containers, rebuilding after `apt upgrade`, and known Box64/Box32 caveats

---

## Verification & Uninstall

Run the cgroup-capped verification suite anytime (optionally with `--bench` for 7-Zip benchmarks):

```bash
sudo ./scripts/verify.sh
sudo ./scripts/verify.sh --bench
```

Uninstall cleanly (removes handlers, dispatchers, and restores any masked stock `binfmt.d` configs):

```bash
sudo ./uninstall.sh          # Keep /usr/local/lib/box64-static & box64-rt
sudo ./uninstall.sh --purge  # Remove everything
```

---

## License

MIT — see [LICENSE](LICENSE). Built on top of [ptitSeb/box64](https://github.com/ptitSeb/box64) and [QEMU](https://www.qemu.org/).
