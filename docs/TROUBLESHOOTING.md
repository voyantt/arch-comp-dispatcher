# Troubleshooting & Maintenance

## Quick Health Check

Verify active `binfmt_misc` registrations:

```bash
ls -la /proc/sys/fs/binfmt_misc/
cat /proc/sys/fs/binfmt_misc/acd-x86_64
cat /proc/sys/fs/binfmt_misc/acd-i386
```

Both should show `enabled` and `flags: PF`.

Run the built-in cgroup-capped verification suite:

```bash
sudo ./scripts/verify.sh
```

---

## Common Issues

### 1. A specific `amd64` container crashes or exits with `SIGSEGV`
Test whether the issue is Box64/Box32 compatibility vs. the container itself:

```bash
# Force QEMU on that container
docker run --rm --platform linux/amd64 -e ACD_MODE=qemu <image> <cmd>

# Or inspect Box64 library loading
docker run --rm --platform linux/amd64 -e BOX64_LOG=1 -e BOX64_NOBANNER=0 <image> <cmd>
```

If it works with `ACD_MODE=qemu`, keep `ACD_MODE=qemu` set on that specific container/Pelican server. For multithreaded x86 game servers that crash sporadically under ARM64's weaker memory model, try `BOX64_DYNAREC_STRONGMEM=1` (or `2`).

### 2. `Exec format error` inside Docker containers
Check for conflicting `binfmt_misc` entries:

```bash
ls -la /etc/binfmt.d/ /usr/lib/binfmt.d/ /proc/sys/fs/binfmt_misc/
```

If a stock `/etc/binfmt.d/box64.conf` or `/usr/lib/binfmt.d/qemu-x86_64.conf` was re-added by a package install, re-run `sudo ./install.sh --skip-box64-build` (or remove the conflicting file and run `sudo systemctl restart systemd-binfmt`).

### 3. `install.sh` says "No static/static-pie qemu-x86_64 binary found"
- On **Ubuntu 22.04 / 24.04** and **Debian 12**, install `qemu-user-static` (provides `/usr/bin/qemu-x86_64-static` and `/usr/bin/qemu-i386-static`).
- On **Ubuntu 25.04 / 26.04** and **Debian 13+**, `qemu-user` itself provides static-pie `/usr/bin/qemu-x86_64` and `/usr/bin/qemu-i386`.
- Or pass `--install-deps` to `install.sh`.

### 4. Upgrading after `apt upgrade qemu-user` or a new Box64 release
Because `:FP` pins the dispatcher binary inode and the dispatchers embed `qemu-*`, `box64-static`, and `/usr/local/lib/box64-rt/`, updating host packages does not affect containers until you rebuild:

```bash
# Refresh using your saved /etc/arch-comp-dispatcher/config.env (fast if skipping static Box64 rebuild)
sudo ./install.sh --skip-box64-build -y

# Or rebuild static Box64 against the latest ptitSeb/box64 too
sudo ./install.sh --preset full -y
```

### 5. Container `/tmp` is `noexec` or read-only
- Both `acd-x86_64` and `acd-i386` check `statvfs("/tmp")` for `ST_RDONLY | ST_NOEXEC` before staging `/tmp/.acd-box64-rt-v1`. When `/tmp` is read-only or `noexec`, they automatically fall back without writing anything to `/tmp` (using `box64-static` if built with `--preset in-memory`, or pure in-memory `qemu-x86_64` / `qemu-i386`).

### 6. Intermittent `SIGILL` / `SIGSEGV` in `amd64` OpenJDK / Java JIT frames
ACD automatically applies safe Box64 DynaRec defaults for `java`/`javac`/`jshell`, which fixes startup hangs and allows `amd64` OpenJDK tools and servers to boot. However, modern HotSpot C1/C2 concurrent JIT compilation can still occasionally race with Box64's ARM64 DynaRec under heavy load. For long-running Java servers (Minecraft, Paper, Forge, etc.), use a native `arm64` OpenJDK / Pelican Yolk image whenever available (Java bytecode runs natively on `arm64` with zero emulation overhead).
