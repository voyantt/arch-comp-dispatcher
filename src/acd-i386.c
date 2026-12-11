#include "dispatch_common.h"
#include <elf.h>
#include <limits.h>
#include <sys/statvfs.h>

#ifndef HAVE_BOX32_RT
#define HAVE_BOX32_RT 1
#endif

#ifndef QEMU_I386_PATH
#define QEMU_I386_PATH "/usr/bin/qemu-i386"
#endif

#ifndef BOX64_RT_HOST_DIR
#define BOX64_RT_HOST_DIR "/usr/local/lib/box64-rt"
#endif

#define RT_DIR "/tmp/.acd-box64-rt-v1"
#define MAX_BOX32_NESTING 32

EMBED_FILE(qemu_bin, QEMU_I386_PATH);

#if HAVE_BOX32_RT
EMBED_FILE(rt_box64_shim, BOX64_RT_HOST_DIR "/box64");
EMBED_FILE(rt_box64_bin,  BOX64_RT_HOST_DIR "/box64.bin");
EMBED_FILE(rt_ldso,       BOX64_RT_HOST_DIR "/ld-linux-aarch64.so.1");
EMBED_FILE(rt_libc,       BOX64_RT_HOST_DIR "/libc.so.6");
EMBED_FILE(rt_libm,       BOX64_RT_HOST_DIR "/libm.so.6");
EMBED_FILE(rt_libresolv,  BOX64_RT_HOST_DIR "/libresolv.so.2");
EMBED_FILE(rt_libgcc_s,   BOX64_RT_HOST_DIR "/libgcc_s.so.1");
EMBED_FILE(rt_libpthread, BOX64_RT_HOST_DIR "/libpthread.so.0");
EMBED_FILE(rt_libdl,      BOX64_RT_HOST_DIR "/libdl.so.2");
EMBED_FILE(rt_librt,      BOX64_RT_HOST_DIR "/librt.so.1");
EMBED_FILE(rt_libutil,    BOX64_RT_HOST_DIR "/libutil.so.1");

struct rt_entry {
    const char *name;
    const unsigned char *start;
    const unsigned char *end;
};

static const struct rt_entry rt_files[] = {
    { "box64",                 rt_box64_shim_start, rt_box64_shim_end },
    { "box64.bin",             rt_box64_bin_start,  rt_box64_bin_end  },
    { "ld-linux-aarch64.so.1", rt_ldso_start,       rt_ldso_end       },
    { "libc.so.6",             rt_libc_start,       rt_libc_end       },
    { "libm.so.6",             rt_libm_start,       rt_libm_end       },
    { "libresolv.so.2",        rt_libresolv_start,  rt_libresolv_end  },
    { "libgcc_s.so.1",         rt_libgcc_s_start,   rt_libgcc_s_end   },
    { "libpthread.so.0",       rt_libpthread_start, rt_libpthread_end },
    { "libdl.so.2",            rt_libdl_start,      rt_libdl_end      },
    { "librt.so.1",            rt_librt_start,      rt_librt_end      },
    { "libutil.so.1",          rt_libutil_start,    rt_libutil_end    },
};

static int elf_is_glibc_i386(const char *path) {
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) return 0;

    Elf32_Ehdr eh;
    if (pread(fd, &eh, sizeof(eh), 0) != (ssize_t)sizeof(eh)) {
        close(fd);
        return 0;
    }
    if (memcmp(eh.e_ident, ELFMAG, SELFMAG) != 0 ||
        eh.e_ident[EI_CLASS] != ELFCLASS32 ||
        eh.e_machine != EM_386 ||
        eh.e_phentsize != sizeof(Elf32_Phdr) ||
        eh.e_phnum == 0 || eh.e_phnum > 128) {
        close(fd);
        return 0;
    }

    int is_glibc = 0;
    for (uint16_t i = 0; i < eh.e_phnum; i++) {
        Elf32_Phdr ph;
        off_t off = (off_t)(eh.e_phoff + (uint32_t)i * sizeof(Elf32_Phdr));
        if (pread(fd, &ph, sizeof(ph), off) != (ssize_t)sizeof(ph)) break;
        if (ph.p_type == PT_INTERP && ph.p_filesz > 0 && ph.p_filesz < 256) {
            char interp[256];
            ssize_t n = pread(fd, interp, (size_t)ph.p_filesz, (off_t)ph.p_offset);
            if (n > 0) {
                interp[n < 256 ? n : 255] = '\0';
                if (strstr(interp, "musl") == NULL &&
                    strstr(interp, "ld-linux.so") != NULL) {
                    is_glibc = 1;
                }
            }
            break;
        }
    }

    close(fd);
    return is_glibc;
}

static int is_system_coreutil_path(const char *path) {
    char resolved[PATH_MAX];
    const char *p = realpath(path, resolved) ? resolved : path;
    return strncmp(p, "/bin/", 5) == 0 ||
           strncmp(p, "/sbin/", 6) == 0 ||
           strncmp(p, "/usr/bin/", 9) == 0 ||
           strncmp(p, "/usr/sbin/", 10) == 0 ||
           strncmp(p, "/lib/", 5) == 0 ||
           strncmp(p, "/usr/lib/", 9) == 0;
}

static int extract_file_atomic(const char *dir, const char *name,
                               const unsigned char *start, const unsigned char *end,
                               mode_t mode) {
    if (end < start) return -1;
    char tmpl[256], dest[256];
    snprintf(tmpl, sizeof(tmpl), "%s/.tmp-XXXXXX", dir);
    snprintf(dest, sizeof(dest), "%s/%s", dir, name);

    int fd = mkstemp(tmpl);
    if (fd < 0) return -1;
    if (end > start && write_all(fd, start, (size_t)(end - start)) < 0) {
        close(fd);
        unlink(tmpl);
        return -1;
    }
    if (fchmod(fd, mode) < 0) {
        close(fd);
        unlink(tmpl);
        return -1;
    }
    close(fd);
    if (rename(tmpl, dest) < 0) {
        unlink(tmpl);
        return -1;
    }
    return 0;
}

static void cleanup_tmp_rt_dir(const char *dir) {
    char path[256];
    size_t nfiles = sizeof(rt_files) / sizeof(rt_files[0]);
    for (size_t i = 0; i < nfiles; i++) {
        snprintf(path, sizeof(path), "%s/%s", dir, rt_files[i].name);
        unlink(path);
    }
    snprintf(path, sizeof(path), "%s/.ready", dir);
    unlink(path);
    rmdir(dir);
}

static int ensure_box64_rt(void) {
    struct stat st;
    if (lstat(RT_DIR, &st) == 0) {
        if (!S_ISDIR(st.st_mode) || (st.st_mode & 0002)) return -1;
        if (access(RT_DIR "/.ready", F_OK) == 0 &&
            access(RT_DIR "/box64", X_OK) == 0) {
            return 0;
        }
    }

    struct statvfs vfs;
    if (statvfs("/tmp", &vfs) != 0) return -1;
    if ((vfs.f_flag & ST_RDONLY) || (vfs.f_flag & ST_NOEXEC)) return -1;

    /* Extract into a private staging directory, then publish atomically via rename(). */
    char tmpdir[] = "/tmp/.acd-rt-tmp-XXXXXX";
    if (!mkdtemp(tmpdir)) return -1;
    if (chmod(tmpdir, 0755) < 0) {
        rmdir(tmpdir);
        return -1;
    }

    size_t nfiles = sizeof(rt_files) / sizeof(rt_files[0]);
    for (size_t i = 0; i < nfiles; i++) {
        if (extract_file_atomic(tmpdir, rt_files[i].name,
                                rt_files[i].start, rt_files[i].end, 0755) != 0) {
            cleanup_tmp_rt_dir(tmpdir);
            return -1;
        }
    }

    static const unsigned char ready_byte = '1';
    if (extract_file_atomic(tmpdir, ".ready", &ready_byte, &ready_byte + 1, 0644) != 0) {
        cleanup_tmp_rt_dir(tmpdir);
        return -1;
    }

    if (rename(tmpdir, RT_DIR) == 0) {
        return 0;
    }

    /* Another concurrent process won the race; clean up our staging dir and verify RT_DIR. */
    cleanup_tmp_rt_dir(tmpdir);
    if (lstat(RT_DIR, &st) == 0 && S_ISDIR(st.st_mode) && !(st.st_mode & 0002) &&
        access(RT_DIR "/.ready", F_OK) == 0 && access(RT_DIR "/box64", X_OK) == 0) {
        return 0;
    }
    return -1;
}

static int run_container_box32(int argc, char **argv, char **envp, int next_depth) {
    if (ensure_box64_rt() != 0) return -1;

    const char *arg0 = (strcmp(argv[1], argv[2]) != 0) ? argv[2] : NULL;
    char **nenv = build_box64_env(envp, arg0, DEFAULT_CONTAINER_NOBANNER);
    char dbuf[16];
    snprintf(dbuf, sizeof(dbuf), "%d", next_depth);
    nenv = set_env_var(nenv, "_ACD_BOX64_DEPTH", dbuf);

    char **nargv = calloc((size_t)argc + 1, sizeof(char *));
    if (!nargv) return -1;
    nargv[0] = RT_DIR "/box64";
    nargv[1] = argv[1];
    for (int i = 3; i < argc; i++) nargv[i - 1] = argv[i];
    execve(RT_DIR "/box64", nargv, nenv);
    return -1;
}
#endif

static int run_host_box64(const char *box64_path, int argc, char **argv, char **envp) {
    const char *arg0 = (strcmp(argv[1], argv[2]) != 0) ? argv[2] : NULL;
    char **nenv = build_box64_env(envp, arg0, DEFAULT_HOST_NOBANNER);
    char **nargv = calloc((size_t)argc + 1, sizeof(char *));
    if (!nargv) return 126;
    nargv[0] = (char *)box64_path;
    nargv[1] = argv[1];
    for (int i = 3; i < argc; i++) nargv[i - 1] = argv[i];
    execve(box64_path, nargv, nenv);
    fprintf(stderr, "acd-i386: execve(%s) failed: %s\n", box64_path, strerror(errno));
    return 127;
}

static int run_embedded_qemu(int argc, char **argv, char **envp) {
    char **nargv = calloc((size_t)argc + 3, sizeof(char *));
    if (!nargv) return 126;
    nargv[0] = "qemu-i386";
    nargv[1] = "-0";
    nargv[2] = argv[2];
    nargv[3] = argv[1];
    for (int i = 3; i < argc; i++) nargv[i + 1] = argv[i];
    return exec_embedded("acd-i386", "qemu-i386",
                         qemu_bin_start, qemu_bin_end, nargv, envp);
}

int main(int argc, char **argv, char **envp) {
    if (argc < 3) {
        fprintf(stderr, "acd-i386: expected binfmt_misc :FP arguments\n");
        return 1;
    }

    const char *mode = find_acd_mode(envp);
    const char *depth_str = find_env_val(envp, "_ACD_BOX64_DEPTH");
    int depth = depth_str ? atoi(depth_str) : 0;
    int container = in_container();
    const char *host_box64 = container ? NULL : find_host_box64();

    if (mode && strcmp(mode, "qemu") == 0) {
        return run_embedded_qemu(argc, argv, envp);
    }

    if (container && depth > 0 && is_box64_lscpu_probe(argc, argv)) {
        return 1;
    }

    if (container && depth >= MAX_BOX32_NESTING) {
        char **qenv = set_env_var(envp, "ACD_MODE", "qemu");
        return run_embedded_qemu(argc, argv, qenv);
    }

    if (host_box64) {
        return run_host_box64(host_box64, argc, argv, envp);
    }

#if HAVE_BOX32_RT
    if (mode && (strcmp(mode, "box32") == 0 || strcmp(mode, "box64") == 0)) {
        run_container_box32(argc, argv, envp, depth + 1);
        return run_embedded_qemu(argc, argv, envp);
    }

    /* Container automatic routing:
       - System coreutils (/bin, /usr/bin, etc.) -> qemu-i386 for full OS compatibility
       - Non-system 32-bit glibc apps/games/SteamCMD -> Box32 mini-runtime (fallback to qemu-i386)
       - musl / static 32-bit ELFs -> qemu-i386 */
    if (!is_system_coreutil_path(argv[1]) && elf_is_glibc_i386(argv[1])) {
        run_container_box32(argc, argv, envp, depth + 1);
    }
#endif
    return run_embedded_qemu(argc, argv, envp);
}
