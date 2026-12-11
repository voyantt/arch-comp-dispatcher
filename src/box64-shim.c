#define _GNU_SOURCE
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define RT_DIR "/tmp/.acd-box64-rt-v01"

int main(int argc, char **argv, char **envp) {
    char **nargv = calloc((size_t)argc + 6, sizeof(char *));
    if (!nargv) return 126;
    nargv[0] = RT_DIR "/ld-linux-aarch64.so.1";
    nargv[1] = "--library-path";
    nargv[2] = RT_DIR;
    nargv[3] = "--argv0";
    nargv[4] = RT_DIR "/box64";
    nargv[5] = RT_DIR "/box64.bin";
    for (int i = 1; i < argc; i++) nargv[i + 5] = argv[i];
    execve(nargv[0], nargv, envp);
    fprintf(stderr, "acd-box64-rt shim: execve failed: %s\n", strerror(errno));
    return 127;
}
