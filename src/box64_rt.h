#ifndef BOX64_RT_H
#define BOX64_RT_H

#include "dispatch_common.h"
#include <sys/statvfs.h>

#ifndef BOX64_RT_HOST_DIR
#define BOX64_RT_HOST_DIR "/usr/local/lib/box64-rt"
#endif

#define RT_DIR "/tmp/.acd-box64-rt-v01"

EMBED_FILE(rt_box64_main, BOX64_RT_HOST_DIR "/box64");
EMBED_FILE(rt_box64_bin,  BOX64_RT_HOST_DIR "/box64.bin");
EMBED_FILE(rt_ldso,       BOX64_RT_HOST_DIR "/ld1");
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
    int skip_if_empty;
};

static const struct rt_entry rt_files[] = {
    { "box64",           rt_box64_main_start, rt_box64_main_end, 0 },
    { "box64.bin",       rt_box64_bin_start,  rt_box64_bin_end,  1 },
    { "ld1",             rt_ldso_start,       rt_ldso_end,       0 },
    { "libc.so.6",       rt_libc_start,       rt_libc_end,       0 },
    { "libm.so.6",       rt_libm_start,       rt_libm_end,       0 },
    { "libresolv.so.2",  rt_libresolv_start,  rt_libresolv_end,  0 },
    { "libgcc_s.so.1",   rt_libgcc_s_start,   rt_libgcc_s_end,   0 },
    { "libpthread.so.0", rt_libpthread_start, rt_libpthread_end, 0 },
    { "libdl.so.2",      rt_libdl_start,      rt_libdl_end,      0 },
    { "librt.so.1",      rt_librt_start,      rt_librt_end,      0 },
    { "libutil.so.1",    rt_libutil_start,    rt_libutil_end,    0 },
};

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
    snprintf(path, sizeof(path), "%s/ld-linux-aarch64.so.1", dir);
    unlink(path);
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
        if (rt_files[i].skip_if_empty && rt_files[i].end <= rt_files[i].start) continue;
        if (extract_file_atomic(tmpdir, rt_files[i].name,
                                rt_files[i].start, rt_files[i].end, 0755) != 0) {
            cleanup_tmp_rt_dir(tmpdir);
            return -1;
        }
    }

    char ldlink[256];
    snprintf(ldlink, sizeof(ldlink), "%s/ld-linux-aarch64.so.1", tmpdir);
    if (symlink("ld1", ldlink) != 0 && errno != EEXIST) {
        cleanup_tmp_rt_dir(tmpdir);
        return -1;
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

static int run_container_box64_rt(int argc, char **argv, char **envp, int next_depth) {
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
