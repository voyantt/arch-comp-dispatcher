#include "dispatch_common.h"
#include <elf.h>
#include <limits.h>

#ifndef HAVE_BOX64_RT
#define HAVE_BOX64_RT 1
#endif

#ifndef HAVE_BOX64_STATIC
#define HAVE_BOX64_STATIC 0
#endif

#ifndef BOX64_STATIC_PATH
#define BOX64_STATIC_PATH "/usr/local/lib/box64-static"
#endif

#ifndef QEMU_X86_64_PATH
#define QEMU_X86_64_PATH "/usr/bin/qemu-x86_64"
#endif

#define MAX_BOX64_NESTING 32

#if HAVE_BOX64_RT
#include "box64_rt.h"
#endif

#if HAVE_BOX64_STATIC
EMBED_FILE(box64_bin, BOX64_STATIC_PATH);
#endif
EMBED_FILE(qemu_bin, QEMU_X86_64_PATH);

#if HAVE_BOX64_RT || HAVE_BOX64_STATIC
/* Return 1 if path is a dynamically linked glibc x86_64 ELF; 0 for musl/static/unknown. */
static int elf_is_glibc_x86_64(const char *path) {
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) return 0;

    Elf64_Ehdr eh;
    if (pread(fd, &eh, sizeof(eh), 0) != (ssize_t)sizeof(eh)) {
        close(fd);
        return 0;
    }
    if (memcmp(eh.e_ident, ELFMAG, SELFMAG) != 0 ||
        eh.e_ident[EI_CLASS] != ELFCLASS64 ||
        eh.e_machine != EM_X86_64 ||
        eh.e_phentsize != sizeof(Elf64_Phdr) ||
        eh.e_phnum == 0 || eh.e_phnum > 128) {
        close(fd);
        return 0;
    }

    int is_glibc = 0;
    for (uint16_t i = 0; i < eh.e_phnum; i++) {
        Elf64_Phdr ph;
        off_t off = (off_t)(eh.e_phoff + (uint64_t)i * sizeof(Elf64_Phdr));
        if (pread(fd, &ph, sizeof(ph), off) != (ssize_t)sizeof(ph)) break;
        if (ph.p_type == PT_INTERP && ph.p_filesz > 0 && ph.p_filesz < 256) {
            char interp[256];
            ssize_t n = pread(fd, interp, (size_t)ph.p_filesz, (off_t)ph.p_offset);
            if (n > 0) {
                interp[n < 256 ? n : 255] = '\0';
                if (strstr(interp, "musl") == NULL &&
                    strstr(interp, "ld-linux-x86-64.so") != NULL) {
                    is_glibc = 1;
                }
            }
            break;
        }
    }

    close(fd);
    return is_glibc;
}

/* Compute/server runtimes that may live under /usr/bin or /usr/lib/jvm and should still
   get Box64 DynaRec speed inside containers. */
static int is_fast_runtime_path(const char *p) {
    if (strncmp(p, "/usr/lib/jvm/", 13) == 0) return 1;
    const char *base = strrchr(p, '/');
    base = base ? base + 1 : p;
    return strcmp(base, "java") == 0 ||
           strcmp(base, "javac") == 0 ||
           strncmp(base, "python3", 7) == 0 ||
           strcmp(base, "node") == 0 ||
           strcmp(base, "nodejs") == 0 ||
           strcmp(base, "dotnet") == 0 ||
           strncmp(base, "mono", 4) == 0 ||
           strncmp(base, "wine", 4) == 0 ||
           strncmp(base, "7z", 2) == 0 ||
           strcmp(base, "ffmpeg") == 0 ||
           strncmp(base, "php", 3) == 0 ||
           strcmp(base, "ruby") == 0 ||
           strncmp(base, "luajit", 6) == 0;
}

/* Package managers spawn many short-lived OS plumbing helpers (gpgv, debconf, dpkg, triggers);
   run the entire package-manager subtree under QEMU for 100% distro compatibility without
   affecting parent shells or subsequent game/app workloads. */
static int is_pkg_manager_in_container(const char *p) {
    return strcmp(p, "/usr/bin/apt") == 0 ||
           strcmp(p, "/usr/bin/apt-get") == 0 ||
           strcmp(p, "/usr/bin/apt-cache") == 0 ||
           strcmp(p, "/usr/bin/dpkg") == 0 ||
           strncmp(p, "/usr/bin/dpkg-", 14) == 0 ||
           strcmp(p, "/usr/bin/dnf") == 0 ||
           strcmp(p, "/usr/bin/yum") == 0 ||
           strcmp(p, "/usr/bin/rpm") == 0 ||
           strcmp(p, "/usr/bin/pacman") == 0;
}

/* System OS utilities (/bin, /sbin, /usr/bin, /usr/sbin, /lib, /usr/lib) run under QEMU for
   100% distro compatibility across Debian 12/13, Ubuntu 22.04/24.04+, Fedora, etc., while
   all user apps, game servers (/home/container, /opt, /app, /usr/local) and compute runtimes
   run under Box64 DynaRec. */
static int is_system_os_util(const char *p) {
    if (is_fast_runtime_path(p)) return 0;
    return strncmp(p, "/bin/", 5) == 0 ||
           strncmp(p, "/sbin/", 6) == 0 ||
           strncmp(p, "/usr/bin/", 9) == 0 ||
           strncmp(p, "/usr/sbin/", 10) == 0 ||
           strncmp(p, "/lib/", 5) == 0 ||
           strncmp(p, "/usr/lib/", 9) == 0;
}
#endif

#if HAVE_BOX64_STATIC
static int run_embedded_box64_static(int argc, char **argv, char **envp, int next_depth) {
    const char *arg0 = (strcmp(argv[1], argv[2]) != 0) ? argv[2] : NULL;
    char **nenv = build_box64_env(envp, arg0, DEFAULT_CONTAINER_NOBANNER);
    char dbuf[16];
    snprintf(dbuf, sizeof(dbuf), "%d", next_depth);
    nenv = set_env_var(nenv, "_ACD_BOX64_DEPTH", dbuf);

    char **nargv = calloc((size_t)argc + 1, sizeof(char *));
    if (!nargv) return 126;

    /* Pass an existing non-executable regular file as argv[0] so Box64's realpath(argv[0])
       is non-NULL while access(box64path, X_OK) != 0 delegates child execs to kernel binfmt. */
    static const char *const nonexec_paths[] = {
        "/etc/hosts", "/etc/resolv.conf", "/etc/hostname", "/etc/passwd", NULL
    };
    nargv[0] = "/etc/hosts";
    for (int i = 0; nonexec_paths[i]; i++) {
        if (access(nonexec_paths[i], F_OK) == 0 && access(nonexec_paths[i], X_OK) != 0) {
            nargv[0] = (char *)nonexec_paths[i];
            break;
        }
    }
    nargv[1] = argv[1];
    for (int i = 3; i < argc; i++) nargv[i - 1] = argv[i];
    return exec_embedded("acd-x86_64", "box64-static",
                         box64_bin_start, box64_bin_end, nargv, nenv);
}
#endif

/* HotSpot JVM (OpenJDK) generates self-modifying JIT code and relies on strong x86 memory
   ordering. Under Box64 DynaRec on ARM64, two distinct issues occur with default settings:
     1. Default AVX2/BIGBLOCK/CALLRET/DIRTY/STRONGMEM=0 settings can livelock or SIGILL.
     2. HotSpot C1 TieredCompilation aggressively patches nmethod entries (overwriting 7-byte
        stack bangs with 5-byte deopt jumps) concurrently while Box64's byte-by-byte decoder
        reads the same code page, causing torn instruction reads (SIGSEGV/SIGILL).
   Inject safe Box64 defaults for JVM binaries and disable C1 tiered entry-patching churn
   (-XX:-TieredCompilation, keeping C2 JIT active) for java/javaw unless the user sets
   ACD_NO_JVM_FIX=1 or explicitly passes their own Tiered/JIT/BOX64_* flags. */
static int is_java_launcher(const char *p) {
    const char *base = strrchr(p, '/');
    base = base ? base + 1 : p;
    return strcmp(base, "java") == 0 || strcmp(base, "javaw") == 0;
}

static int is_jvm_binary(const char *p) {
    const char *base = strrchr(p, '/');
    base = base ? base + 1 : p;
    return strcmp(base, "java") == 0 ||
           strcmp(base, "javaw") == 0 ||
           strcmp(base, "javac") == 0 ||
           strcmp(base, "jshell") == 0;
}

static int jvm_fix_disabled(char **envp) {
    const char *v = find_env_val(envp, "ACD_NO_JVM_FIX");
    return v && strcmp(v, "1") == 0;
}

static char **apply_jvm_box64_defaults(const char *target_path, char **envp) {
    if (jvm_fix_disabled(envp) || !is_jvm_binary(target_path)) return envp;
    static const char *const defaults[][2] = {
        { "BOX64_AVX", "0" },
        { "BOX64_SSE42", "0" },
        { "BOX64_DYNAREC_STRONGMEM", "2" },
        { "BOX64_DYNAREC_BIGBLOCK", "0" },
        { "BOX64_DYNAREC_SAFEFLAGS", "2" },
        { "BOX64_DYNAREC_CALLRET", "0" },
        { "BOX64_DYNAREC_DIRTY", "0" },
        { "BOX64_DYNAREC_INTERP_SIGNAL", "1" },
        { "BOX64_DYNACACHE", "0" },
        { NULL, NULL }
    };
    char **cur = envp;
    for (int i = 0; defaults[i][0]; i++) {
        if (!find_env_val(cur, defaults[i][0])) {
            cur = set_env_var(cur, defaults[i][0], defaults[i][1]);
        }
    }
    return cur;
}

static void maybe_inject_jvm_args(int *argc_p, char ***argv_p, char **envp) {
    int argc = *argc_p;
    char **argv = *argv_p;
    if (argc <= 3 || jvm_fix_disabled(envp) || !is_java_launcher(argv[1])) return;

    for (int i = 3; i < argc; i++) {
        const char *a = argv[i];
        if (strcmp(a, "-version") == 0 || strcmp(a, "--version") == 0 ||
            strcmp(a, "-fullversion") == 0 || strcmp(a, "-showversion") == 0 ||
            strcmp(a, "-help") == 0 || strcmp(a, "-h") == 0 ||
            strcmp(a, "--help") == 0 || strcmp(a, "-?") == 0 ||
            strcmp(a, "-Xint") == 0 || strcmp(a, "-Xcomp") == 0 ||
            strstr(a, "TieredCompilation") != NULL ||
            strstr(a, "TieredStopAtLevel") != NULL) {
            return;
        }
    }

    char **nargv = calloc((size_t)argc + 2, sizeof(char *));
    if (!nargv) return;
    nargv[0] = argv[0];
    nargv[1] = argv[1];
    nargv[2] = argv[2];
    nargv[3] = "-XX:-TieredCompilation";
    for (int i = 3; i < argc; i++) nargv[i + 1] = argv[i];
    *argc_p = argc + 1;
    *argv_p = nargv;
}

static int run_container_box64(int argc, char **argv, char **envp, int next_depth) {
    char **jenv = apply_jvm_box64_defaults(argv[1], envp);
    maybe_inject_jvm_args(&argc, &argv, envp);
#if HAVE_BOX64_RT
    run_container_box64_rt(argc, argv, jenv, next_depth);
#endif
#if HAVE_BOX64_STATIC
    return run_embedded_box64_static(argc, argv, jenv, next_depth);
#else
    (void)argc; (void)argv; (void)jenv; (void)next_depth;
    return -1;
#endif
}

static int run_host_box64(const char *box64_path, int argc, char **argv, char **envp) {
    const char *arg0 = (strcmp(argv[1], argv[2]) != 0) ? argv[2] : NULL;
    char **jenv = apply_jvm_box64_defaults(argv[1], envp);
    maybe_inject_jvm_args(&argc, &argv, envp);
    char **nenv = build_box64_env(jenv, arg0, DEFAULT_HOST_NOBANNER);
    char **nargv = calloc((size_t)argc + 1, sizeof(char *));
    if (!nargv) return 126;
    nargv[0] = (char *)box64_path;
    nargv[1] = argv[1];
    for (int i = 3; i < argc; i++) nargv[i - 1] = argv[i];
    execve(box64_path, nargv, nenv);
    fprintf(stderr, "acd-x86_64: execve(%s) failed: %s\n", box64_path, strerror(errno));
    return 127;
}

static int run_embedded_qemu(int argc, char **argv, char **envp) {
    char **nargv = calloc((size_t)argc + 3, sizeof(char *));
    if (!nargv) return 126;
    nargv[0] = "qemu-x86_64";
    nargv[1] = "-0";
    nargv[2] = argv[2];
    nargv[3] = argv[1];
    for (int i = 3; i < argc; i++) nargv[i + 1] = argv[i];
    return exec_embedded("acd-x86_64", "qemu-x86_64",
                         qemu_bin_start, qemu_bin_end, nargv, envp);
}

int main(int argc, char **argv, char **envp) {
    if (argc < 3) {
        fprintf(stderr, "acd-x86_64: expected binfmt_misc :FP arguments\n");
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

    /* Short-circuit Box64's internal startup popen("lscpu") probe inside containers */
    if (container && depth > 0 && is_box64_lscpu_probe(argc, argv)) {
        return 1;
    }

    /* Hard circuit breaker against any recursive Box64 startup loop */
    if (container && depth >= MAX_BOX64_NESTING) {
        char **qenv = set_env_var(envp, "ACD_MODE", "qemu");
        return run_embedded_qemu(argc, argv, qenv);
    }

    if (mode && strcmp(mode, "box64") == 0) {
        if (host_box64) return run_host_box64(host_box64, argc, argv, envp);
        run_container_box64(argc, argv, envp, depth + 1);
        return run_embedded_qemu(argc, argv, envp);
    }

    /* Automatic routing */
    if (host_box64) {
        return run_host_box64(host_box64, argc, argv, envp);
    }
#if HAVE_BOX64_RT || HAVE_BOX64_STATIC
    char resolved[PATH_MAX];
    const char *canon = realpath(argv[1], resolved) ? resolved : argv[1];
    if (is_pkg_manager_in_container(canon)) {
        char **qenv = set_env_var(envp, "ACD_MODE", "qemu");
        return run_embedded_qemu(argc, argv, qenv);
    }
    if (is_system_os_util(canon)) {
        return run_embedded_qemu(argc, argv, envp);
    }
    if (elf_is_glibc_x86_64(argv[1])) {
        run_container_box64(argc, argv, envp, depth + 1);
    }
#endif
    return run_embedded_qemu(argc, argv, envp);
}
