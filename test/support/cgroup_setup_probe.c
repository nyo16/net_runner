/* Test the interval after native ownership is established but before a command
 * has even been forked. No timing hooks or extra controls in the shepherd. */
#include "cgroup.h"
#include "protocol.h"
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdio.h>
#include <string.h>
#include <sys/file.h>
#include <sys/prctl.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

/* Build more than PATH_MAX worth of components, including non-UTF-8 bytes.
 * Like a real container runtime the child operates relative to its cwd. */
static int deep_tree(const char *leaf) {
    char name[241];
    memset(name, 'a', sizeof(name));
    name[0] = (char)0xff;
    name[sizeof(name) - 1] = 0;
    if (chdir(leaf) < 0) return 1;
    for (int i = 0; i < 20; i++) {
        if (mkdir(name, 0700) < 0 || chdir(name) < 0) return 1;
    }
    return 0;
}

static int probe(const char *path, int crash) {
    int uds[2];
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, uds) < 0) return 1;
    /* Adopt the guardian if its shepherd dies. A test must not leave an
     * orphan zombie even when run in a container with a non-reaping pid 1. */
    if (prctl(PR_SET_CHILD_SUBREAPER, 1, 0, 0, 0) < 0) return 1;
    pid_t owner = fork();
    if (owner < 0) return 1;
    if (owner == 0) {
        close(uds[0]);
        int rc = cgroup_prepare(path, uds[1]);
        if (rc < 0) fprintf(stderr, "%s\n", cgroup_errmsg);
        if (rc == 0 && crash) {
            if (write(uds[1], "C", 1) != 1) _exit(1);
            /* Park on the real completion socket; test parent sends SIGKILL
             * only after 'C'. A lost test parent gives EOF, not a hang. */
            char byte;
            (void)!read(uds[1], &byte, 1);
        }
        cgroup_cleanup();
        int status;
        if (waitpid(-1, &status, WNOHANG) != -1 || errno != ECHILD) _exit(1);
        _exit(rc != 0);
    }
    close(uds[1]);
    char byte;
    int status;
    if (!crash) {
        if (read(uds[0], &byte, 1) != 0 || waitpid(owner, &status, 0) != owner) return 1;
        return !(WIFEXITED(status) && WEXITSTATUS(status) == 0);
    }
    if (read(uds[0], &byte, 1) != 1 || byte != 'C') return 1;
    /* Block the final rmdir, then kill and reap the pre-fork shepherd. With
     * the guardian still holding the UDS, a read MUST not report EOF yet. */
    char full[sizeof("/sys/fs/cgroup/") + CGROUP_PATH_MAX];
    snprintf(full, sizeof(full), "/sys/fs/cgroup/%s", path);
    char *slash = strrchr(full, '/');
    *slash = 0;
    int parent = open(full, O_RDONLY | O_DIRECTORY);
    *slash = '/';
    if (parent < 0 || flock(parent, LOCK_EX) < 0 || kill(owner, SIGKILL) < 0) return 1;
    if (waitpid(owner, &status, 0) != owner || !WIFSIGNALED(status) || WTERMSIG(status) != SIGKILL) return 1;
    int held = recv(uds[0], &byte, 1, MSG_DONTWAIT) < 0 && errno == EAGAIN;
    close(parent);
    if (read(uds[0], &byte, 1) != 0 || !held || access(full, F_OK) == 0 || errno != ENOENT) return 1;
    return !(waitpid(-1, &status, 0) > 0 && WIFEXITED(status) && WEXITSTATUS(status) == 0);
}

int main(int argc, char **argv) {
    if (argc != 3) return 1;
    if (strcmp(argv[1], "deep") == 0) return deep_tree(argv[2]);
    if (strlen(argv[2]) >= CGROUP_PATH_MAX) return 1;
    alarm(10);
    return probe(argv[2], strcmp(argv[1], "crash") == 0);
}
