#ifndef DISPATCH_COMMON_H
#define DISPATCH_COMMON_H

#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <unistd.h>

#ifndef MFD_EXEC
#define MFD_EXEC 0x0010U
#endif

#ifndef HOST_BOX64_PATH
#define HOST_BOX64_PATH "/usr/local/bin/box64"
#endif

#ifndef DEFAULT_HOST_NOBANNER
#define DEFAULT_HOST_NOBANNER 0
#endif

#ifndef DEFAULT_CONTAINER_NOBANNER
#define DEFAULT_CONTAINER_NOBANNER 1
#endif

#define EMBED_FILE(sym, path) \
    extern const unsigned char sym##_start[]; \
    extern const unsigned char sym##_end[]; \
    __asm__( \
        ".section .rodata\n" \
        ".balign 8\n" \
        ".global " #sym "_start\n" \
        ".hidden " #sym "_start\n" \
        #sym "_start:\n" \
        ".incbin \"" path "\"\n" \
        ".global " #sym "_end\n" \
        ".hidden " #sym "_end\n" \
        #sym "_end:\n" \
        ".previous\n" \
    )

static int in_container(void) {
    return access("/.dockerenv", F_OK) == 0 ||
           access("/run/.containerenv", F_OK) == 0;
}

static const char *find_host_box64(void) {
    if (access(HOST_BOX64_PATH, X_OK) == 0) return HOST_BOX64_PATH;
    if (access("/usr/local/bin/box64", X_OK) == 0) return "/usr/local/bin/box64";
    if (access("/usr/bin/box64", X_OK) == 0) return "/usr/bin/box64";
    return NULL;
}

static int write_all(int fd, const unsigned char *buf, size_t len) {
    size_t left = len;
    const unsigned char *p = buf;
    while (left > 0) {
        ssize_t n = write(fd, p, left);
        if (n < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        p += n;
        left -= (size_t)n;
    }
    return 0;
}

/* Reopen a writable fd read-only via /proc/self/fd to avoid ETXTBSY on strict kernels. */
static int reopen_ro_and_close(int wfd) {
    char procpath[64];
    snprintf(procpath, sizeof(procpath), "/proc/self/fd/%d", wfd);
    int rfd = open(procpath, O_RDONLY | O_CLOEXEC);
    if (rfd >= 0) {
        close(wfd);
        return rfd;
    }
    /* If /proc is unavailable, fall back to executing the original fd directly. */
    return wfd;
}

static int try_exec_memfd(const char *tag, const unsigned char *start, size_t len,
                          char *const argv[], char *const envp[], int *err_out) {
    int fd = memfd_create(tag, MFD_CLOEXEC | MFD_EXEC);
    if (fd < 0 && errno == EINVAL) {
        fd = memfd_create(tag, MFD_CLOEXEC);
    }
    if (fd < 0) {
        *err_out = errno;
        return -1;
    }
    if (write_all(fd, start, len) < 0) {
        *err_out = errno;
        close(fd);
        return -1;
    }
    int exec_fd = reopen_ro_and_close(fd);
    syscall(SYS_execveat, exec_fd, "", argv, envp, AT_EMPTY_PATH);
    *err_out = errno;
    close(exec_fd);
    return -1;
}

static int try_exec_otmpfile(const char *dir, const unsigned char *start, size_t len,
                             char *const argv[], char *const envp[], int *err_out) {
    int fd = open(dir, O_TMPFILE | O_RDWR | O_CLOEXEC, 0700);
    if (fd < 0) {
        *err_out = errno;
        return -1;
    }
    if (write_all(fd, start, len) < 0) {
        *err_out = errno;
        close(fd);
        return -1;
    }
    int exec_fd = reopen_ro_and_close(fd);
    syscall(SYS_execveat, exec_fd, "", argv, envp, AT_EMPTY_PATH);
    *err_out = errno;
    close(exec_fd);
    return -1;
}

static int try_exec_named_tmp(const char *dir, const char *tag, const unsigned char *start, size_t len,
                              char *const argv[], char *const envp[], int *err_out) {
    char path[128];
    snprintf(path, sizeof(path), "%s/.%s-XXXXXX", dir, tag);
    int fd = mkstemp(path);
    if (fd < 0) {
        *err_out = errno;
        return -1;
    }
    if (fchmod(fd, 0700) < 0 || write_all(fd, start, len) < 0) {
        *err_out = errno;
        close(fd);
        unlink(path);
        return -1;
    }
    close(fd);
    execve(path, argv, envp);
    *err_out = errno;
    unlink(path);
    return -1;
}

static int exec_embedded(const char *self_name, const char *tag,
                         const unsigned char *start, const unsigned char *end,
                         char *const argv[], char *const envp[]) {
    if (end <= start) {
        fprintf(stderr, "%s: embedded %s payload is empty\n", self_name, tag);
        return 126;
    }
    size_t len = (size_t)(end - start);
    int err_memfd = 0, err_last = 0;

    try_exec_memfd(tag, start, len, argv, envp, &err_memfd);
    err_last = err_memfd;

    try_exec_otmpfile("/tmp", start, len, argv, envp, &err_last);
    try_exec_otmpfile("/dev/shm", start, len, argv, envp, &err_last);

    /* Last resort only if execveat itself is blocked */
    try_exec_named_tmp("/tmp", tag, start, len, argv, envp, &err_last);
    try_exec_named_tmp("/dev/shm", tag, start, len, argv, envp, &err_last);

    fprintf(stderr, "%s: failed to exec embedded %s (memfd: %s [%d], last: %s [%d])\n",
            self_name, tag, strerror(err_memfd), err_memfd, strerror(err_last), err_last);
    return 127;
}

static const char *find_env_val(char **envp, const char *key) {
    size_t klen = strlen(key);
    if (!envp) return NULL;
    for (char **e = envp; *e; e++) {
        if (strncmp(*e, key, klen) == 0 && (*e)[klen] == '=') {
            return *e + klen + 1;
        }
    }
    return NULL;
}

static const char *find_acd_mode(char **envp) {
    const char *v = find_env_val(envp, "ACD_MODE");
    return v ? v : find_env_val(envp, "X86_DISPATCH");
}

static char **set_env_var(char **envp, const char *key, const char *val) {
    size_t klen = strlen(key);
    size_t count = 0;
    if (envp) while (envp[count]) count++;

    char **nenv = calloc(count + 2, sizeof(char *));
    if (!nenv) return envp;

    size_t entry_len = klen + 1 + strlen(val) + 1;
    char *entry = malloc(entry_len);
    if (!entry) { free(nenv); return envp; }
    snprintf(entry, entry_len, "%s=%s", key, val);

    int replaced = 0;
    size_t idx = 0;
    for (size_t i = 0; i < count; i++) {
        if (strncmp(envp[i], key, klen) == 0 && envp[i][klen] == '=') {
            if (!replaced) {
                nenv[idx++] = entry;
                replaced = 1;
            }
        } else {
            nenv[idx++] = envp[i];
        }
    }
    if (!replaced) nenv[idx++] = entry;
    nenv[idx] = NULL;
    return nenv;
}

static char **build_box64_env(char **envp, const char *arg0_override, int default_nobanner) {
    int has_nobanner = (find_env_val(envp, "BOX64_NOBANNER") != NULL);
    int has_log = (find_env_val(envp, "BOX64_LOG") != NULL);
    int need_nobanner = default_nobanner && !has_nobanner;
    int need_log0 = default_nobanner && !has_log && !has_nobanner;

    size_t count = 0;
    if (envp) while (envp[count]) count++;

    char **nenv = calloc(count + 4, sizeof(char *));
    if (!nenv) return envp;

    /* Copy envp while stripping any stale BOX64_ARG0 inherited from a parent process */
    size_t idx = 0;
    for (size_t i = 0; i < count; i++) {
        if (strncmp(envp[i], "BOX64_ARG0=", 11) == 0) continue;
        nenv[idx++] = envp[i];
    }

    if (need_nobanner) {
        nenv[idx++] = "BOX64_NOBANNER=1";
    }
    if (need_log0) {
        nenv[idx++] = "BOX64_LOG=0";
    }
    if (arg0_override != NULL) {
        size_t alen = strlen("BOX64_ARG0=") + strlen(arg0_override) + 1;
        char *buf = malloc(alen);
        if (buf) {
            snprintf(buf, alen, "BOX64_ARG0=%s", arg0_override);
            nenv[idx++] = buf;
        }
    }
    nenv[idx] = NULL;
    return nenv;
}

/* Detect Box64's internal startup popen("lscpu", "r") -> /bin/sh -c -- lscpu */
static int is_box64_lscpu_probe(int argc, char **argv) {
    if (strcmp(argv[1], "/bin/sh") != 0 && strcmp(argv[1], "/usr/bin/sh") != 0) return 0;
    if (argc == 6 && strcmp(argv[3], "-c") == 0 && strcmp(argv[4], "--") == 0 && strcmp(argv[5], "lscpu") == 0) return 1;
    if (argc == 5 && strcmp(argv[3], "-c") == 0 && strcmp(argv[4], "lscpu") == 0) return 1;
    return 0;
}

#endif
