#include "dispatch_common.h"
#include <elf.h>
#include <limits.h>

#ifndef HAVE_BOX32_RT
#define HAVE_BOX32_RT 1
#endif

#ifndef QEMU_I386_PATH
#define QEMU_I386_PATH "/usr/bin/qemu-i386"
#endif

#define MAX_BOX32_NESTING 32

EMBED_FILE(qemu_bin, QEMU_I386_PATH);

#if HAVE_BOX32_RT
#include "box64_rt.h"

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
        run_container_box64_rt(argc, argv, envp, depth + 1);
        return run_embedded_qemu(argc, argv, envp);
    }

    /* Container automatic routing:
       - System coreutils (/bin, /usr/bin, etc.) -> qemu-i386 for full OS compatibility
       - Non-system 32-bit glibc apps/games/SteamCMD -> Box32 mini-runtime (fallback to qemu-i386)
       - musl / static 32-bit ELFs -> qemu-i386 */
    if (!is_system_coreutil_path(argv[1]) && elf_is_glibc_i386(argv[1])) {
        run_container_box64_rt(argc, argv, envp, depth + 1);
    }
#endif
    return run_embedded_qemu(argc, argv, envp);
}
