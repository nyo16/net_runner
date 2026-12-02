#include "cgroup.h"
#include "protocol.h"
#include "utils.h"

char cgroup_errmsg[256] = "cgroup setup failed";

#ifdef __linux__
#include <dirent.h>
#include <fcntl.h>
#include <signal.h>
#include <stdint.h>
#include <sys/file.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/wait.h>
#include <unistd.h>

/* Only the guardian opens the hierarchy. The shepherd gets a migration fd,
 * not permission to resolve the path again. The command inherits neither. */
static pid_t guardian;
static int control = -1, migration = -1;

struct leaf {
    int parent, dir, kill_fd;
    const char *name;
};

static int setup_error(const char *op) {
    snprintf(cgroup_errmsg, sizeof(cgroup_errmsg), "cgroup_setup: %s: %s", op, strerror(errno));
    return -1;
}

/* Linux openat2 UAPI (5.6); cgroup.kill already requires 5.14. No pathname
 * fallback: a bind mount, even of the same cgroupfs, is outside this subtree. */
static int open_beneath(int dir, const char *name, int flags) {
#ifdef SYS_openat2
    struct { uint64_t flags, mode, resolve; } how = {
        .flags = (unsigned)(flags | O_NOFOLLOW | O_CLOEXEC),
        .resolve = 0x01 | 0x04  /* RESOLVE_NO_XDEV | RESOLVE_NO_SYMLINKS */
    };
    return (int)syscall(SYS_openat2, dir, name, &how, sizeof(how));
#else
    (void)dir; (void)name; (void)flags;
    errno = ENOSYS;
    return -1;
#endif
}

static int lock_parent(int dir) {
    for (unsigned delay = 1000;; delay *= 2) {
        if (flock(dir, LOCK_EX | LOCK_NB) == 0) return 0;
        if (errno != EWOULDBLOCK || delay > 512000) return -1;
        usleep(delay);
    }
}

/* The owner keeps cgroup.procs exclusively flocked until cleanup. That
 * protects the empty window before migration and a leaf whose processes
 * have moved into child cgroups. Also reject non-NetRunner populated leaves. */
static int populated_or_owned(int dir) {
    int fd = open_beneath(dir, "cgroup.procs", O_RDONLY);
    if (fd < 0) return -1;
    int r = flock(fd, LOCK_SH | LOCK_NB);
    if (r < 0) {
        r = errno == EWOULDBLOCK ? 1 : -1;
    } else {
        char byte;
        do { r = (int)read(fd, &byte, 1); } while (r < 0 && errno == EINTR);
    }
    close(fd);
    return r;
}

/* All NetRunner mkdir and final rmdir operations on a name take the same
 * lock on its parent. Other coordinators never see a half-claimed leaf. */
static int descend(int parent, const char *name) {
    if (lock_parent(parent) < 0) return setup_error("lock parent cgroup");
    if (mkdirat(parent, name, 0755) < 0 && errno != EEXIST) {
        snprintf(cgroup_errmsg, sizeof(cgroup_errmsg),
                 "cgroup_setup: cannot create parent cgroup %.140s: %s", name, strerror(errno));
        return -1;
    }
    int dir = open_beneath(parent, name, O_DIRECTORY | O_RDONLY);
    int occupied = dir < 0 ? -1 : populated_or_owned(dir);
    if (occupied != 0) {
        snprintf(cgroup_errmsg, sizeof(cgroup_errmsg), occupied > 0
                 ? "cgroup_setup: parent cgroup %.160s has live processes or is owned (nested cgroup_path)"
                 : "cgroup_setup: cannot read parent cgroup %.160s", name);
        if (dir >= 0) close(dir);
        return -1;
    }
    return dir;
}

static int claim_leaf(struct leaf *l, const char *path, char *components) {
    int parent = open("/sys/fs/cgroup", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (parent < 0) return setup_error("open cgroup root");
    char *rest = NULL;
    char *name = strtok_r(components, "/", &rest);
    char *next;
    while (name && (next = strtok_r(NULL, "/", &rest)) != NULL) {
        int dir = descend(parent, name);
        close(parent); /* releases the parent lock */
        if (dir < 0) return -1;
        parent = dir;
        name = next;
    }
    l->parent = parent;
    l->name = name;
    if (!name || (strncmp(path, "net_runner/", 11) == 0 && name == components)) {
        errno = EINVAL;
        return setup_error("invalid leaf name");
    }
    if (lock_parent(parent) < 0) return setup_error("lock leaf parent");
    if (mkdirat(parent, name, 0700) < 0) {
        if (errno != EEXIST) return setup_error("mkdir failed");
        snprintf(cgroup_errmsg, sizeof(cgroup_errmsg),
                 "cgroup_setup: %.180s already exists; teardown would not be owned", path);
        return -1;
    }
    l->dir = open_beneath(parent, name, O_RDONLY | O_DIRECTORY);
    if (l->dir < 0) {
        setup_error("open new cgroup");
        /* Still inside the exclusive mkdir critical section. */
        if (unlinkat(parent, name, AT_REMOVEDIR) < 0) ERROR_LOG("remove new cgroup: %s", strerror(errno));
        return -1;
    }
    l->kill_fd = open_beneath(l->dir, "cgroup.kill", O_WRONLY);
    if (l->kill_fd < 0) {
        snprintf(cgroup_errmsg, sizeof(cgroup_errmsg),
                 "cgroup_setup: cgroup.kill unavailable (%s); teardown could not reach escaped descendants",
                 strerror(errno));
        return -1;
    }
    int fd = open_beneath(l->dir, "cgroup.procs", O_WRONLY);
    if (fd < 0) return setup_error("open cgroup.procs failed");
    if (flock(fd, LOCK_EX | LOCK_NB) < 0) {
        setup_error("lock cgroup.procs");
        close(fd);
        return -1;
    }
    return fd;
}

/* unlinkat cannot remove a directory by fd. Check the pinned identity under
 * its parent's namespace lock; a missing or replaced name is not ours. */
static int unlink_owned(int parent, const char *name, int fd) {
    struct stat pinned, current;
    if (fstat(fd, &pinned) < 0) return -1;
    if (fstatat(parent, name, &current, AT_SYMLINK_NOFOLLOW) < 0) return errno == ENOENT ? 0 : -1;
    if (current.st_dev != pinned.st_dev || current.st_ino != pinned.st_ino) return 0;
    return unlinkat(parent, name, AT_REMOVEDIR);
}

/* Each level uses one component of opaque filesystem bytes, never an
 * accumulated PATH_MAX buffer or a UTF-8 conversion. Open a fresh directory
 * description on every retry so readdir starts at zero. */
static int prune_children(int dir) {
    int iter = open_beneath(dir, ".", O_RDONLY | O_DIRECTORY);
    if (iter < 0) return errno == ENOENT ? 0 : -1;
    DIR *d = fdopendir(iter);
    if (!d) { close(iter); return -1; }
    int error = 0;
    for (;;) {
        errno = 0;
        struct dirent *e = readdir(d);
        if (!e) { error = errno; break; }
        if (e->d_type != DT_DIR && e->d_type != DT_UNKNOWN) continue;
        if (strcmp(e->d_name, ".") == 0 || strcmp(e->d_name, "..") == 0) continue;
        int sub = open_beneath(dir, e->d_name, O_RDONLY | O_DIRECTORY);
        if (sub < 0) {
            if (errno == ENOENT || errno == ENOTDIR) continue;
            error = errno;
            break;
        }
        if (prune_children(sub) < 0 || unlink_owned(dir, e->d_name, sub) < 0) error = errno;
        close(sub);
        if (error) break;
    }
    closedir(d);
    errno = error;
    return error ? -1 : 0;
}

static void remove_leaf(struct leaf *l) {
    if (l->dir < 0) return;
    if (l->kill_fd >= 0 && write(l->kill_fd, "1", 1) != 1 && errno != ENOENT && errno != ENODEV)
        ERROR_LOG("cgroup_cleanup: write to cgroup.kill failed: %s", strerror(errno));
    for (unsigned delay = 1000;; delay *= 2) {
        int r = prune_children(l->dir);
        if (r == 0 && lock_parent(l->parent) == 0) {
            r = unlink_owned(l->parent, l->name, l->dir);
            int err = errno;
            (void)flock(l->parent, LOCK_UN);
            errno = err;
        } else if (r == 0) {
            r = -1;
        }
        if (r == 0 || errno == ENOENT) return;
        if ((errno != EBUSY && errno != ENOTEMPTY) || delay > 512000) break;
        usleep(delay);
    }
    ERROR_LOG("cgroup_cleanup: %.180s not removed: %s", l->name, strerror(errno));
}

/* Private SOCK_SEQPACKET response: one NUL byte with a migration fd, or a
 * single diagnostic packet with no rights. Both peers have only this record
 * to exchange, so a fresh socket's send buffer is always sufficient. */
static int send_migration_fd(int sock, int fd) {
    char byte = 0;
    struct iovec iov = {&byte, 1};
    union { struct cmsghdr align; char bytes[CMSG_SPACE(sizeof(int))]; } buf = {0};
    struct msghdr msg = {.msg_iov = &iov, .msg_iovlen = 1,
                         .msg_control = buf.bytes, .msg_controllen = sizeof(buf.bytes)};
    struct cmsghdr *c = CMSG_FIRSTHDR(&msg);
    c->cmsg_level = SOL_SOCKET;
    c->cmsg_type = SCM_RIGHTS;
    c->cmsg_len = CMSG_LEN(sizeof(fd));
    memcpy(CMSG_DATA(c), &fd, sizeof(fd));
    return sendmsg(sock, &msg, MSG_NOSIGNAL) == 1 ? 0 : -1;
}

static void guardian_main(const char *path, int sock, int uds) {
    /* No inherited port ends, self-pipe or child stdio. Signal mask was
     * blocked before fork: no inherited handler writes to a recycled fd.
     * Keep stderr for diagnostics and the idle UDS solely as an EOF fence. */
    if (dup2(sock, STDIN_FILENO) < 0 || dup2(uds, STDOUT_FILENO) < 0) _exit(1);
#ifdef SYS_close_range
    if (syscall(SYS_close_range, 3U, ~0U, 0U) < 0)
#endif
    {
        long max = sysconf(_SC_OPEN_MAX);
        if (max < 0) _exit(1);
        for (long i = 3; i < max; i++) close((int)i);
    }
    struct leaf l = {.parent = -1, .dir = -1, .kill_fd = -1, .name = NULL};
    char components[CGROUP_PATH_MAX];
    memcpy(components, path, strlen(path) + 1); /* CLI length checked */
    int fd = claim_leaf(&l, path, components);
    if (fd < 0) {
        /* We never published a migration fd. Roll back the empty leaf before
         * letting another coordinator walk it as an unowned ancestor. */
        if (l.dir >= 0 && unlink_owned(l.parent, l.name, l.dir) < 0)
            ERROR_LOG("cgroup_setup: remove incomplete leaf: %s", strerror(errno));
        if (l.parent >= 0) close(l.parent);
        (void)send(STDIN_FILENO, cgroup_errmsg, strlen(cgroup_errmsg), MSG_NOSIGNAL);
        _exit(0);
    }
    (void)flock(l.parent, LOCK_UN);
    if (send_migration_fd(STDIN_FILENO, fd) == 0) {
        char ignored;
        while (read(STDIN_FILENO, &ignored, 1) < 0 && errno == EINTR) {}
    }
    remove_leaf(&l);
    _exit(0);
}

static int receive_migration_fd(void) {
    char payload[sizeof(cgroup_errmsg)] = {0};
    struct iovec iov = {payload, sizeof(payload) - 1};
    union { struct cmsghdr align; char bytes[CMSG_SPACE(sizeof(int))]; } buf = {0};
    struct msghdr msg = {.msg_iov = &iov, .msg_iovlen = 1,
                         .msg_control = buf.bytes, .msg_controllen = sizeof(buf.bytes)};
    ssize_t n;
    do { n = recvmsg(control, &msg, MSG_CMSG_CLOEXEC); } while (n < 0 && errno == EINTR);
    struct cmsghdr *c = CMSG_FIRSTHDR(&msg);
    if (n == 1 && payload[0] == 0 && c && c->cmsg_level == SOL_SOCKET &&
        c->cmsg_type == SCM_RIGHTS && c->cmsg_len == CMSG_LEN(sizeof(int))) {
        memcpy(&migration, CMSG_DATA(c), sizeof(migration));
        return 0;
    }
    if (n > 0 && payload[0]) {
        memcpy(cgroup_errmsg, payload, (size_t)n + 1);
        return -1;
    }
    if (n >= 0) errno = EPIPE;
    return setup_error("receive guardian migration fd");
}

int cgroup_prepare(const char *path, int uds_fd) {
    if (!*path) return 0;
    int pair[2];
    if (socketpair(AF_UNIX, SOCK_SEQPACKET | SOCK_CLOEXEC, 0, pair) < 0)
        return setup_error("guardian socketpair");
    sigset_t all, old;
    sigfillset(&all);
    sigprocmask(SIG_SETMASK, &all, &old);
    guardian = fork();
    if (guardian == 0) guardian_main(path, pair[1], uds_fd);
    int err = errno;
    sigprocmask(SIG_SETMASK, &old, NULL);
    close(pair[1]);
    if (guardian < 0) {
        close(pair[0]);
        errno = err;
        return setup_error("fork guardian");
    }
    control = pair[0];
    return receive_migration_fd();
}

void cgroup_child_close(void) {
    if (control >= 0) close(control);
    if (migration >= 0) close(migration);
}

int cgroup_setup(pid_t child_pid) {
    if (migration < 0) return 0;
    char pid[32];
    int len = snprintf(pid, sizeof(pid), "%d\n", (int)child_pid);
    ssize_t n;
    do { n = write(migration, pid, (size_t)len); } while (n < 0 && errno == EINTR);
    if (n != len) {
        if (n >= 0) errno = EIO;
        return setup_error("write to cgroup.procs failed");
    }
    close(migration);
    migration = -1;
    return 0;
}

void cgroup_cleanup(void) {
    if (guardian <= 0) return;
    cgroup_child_close();
    migration = control = -1;
    int status;
    pid_t r;
    do { r = waitpid(guardian, &status, 0); } while (r < 0 && errno == EINTR);
    if (r < 0 || !WIFEXITED(status) || WEXITSTATUS(status) != 0)
        ERROR_LOG("cgroup_cleanup: guardian failed before completing cleanup");
    guardian = 0;
}
#else
int cgroup_prepare(const char *path, int uds_fd) {
    (void)uds_fd;
    if (!*path) return 0;
    snprintf(cgroup_errmsg, sizeof(cgroup_errmsg), "cgroup_setup: cgroups are only supported on Linux");
    return -1;
}
int cgroup_setup(pid_t child_pid) { (void)child_pid; return 0; }
void cgroup_child_close(void) {}
void cgroup_cleanup(void) {}
#endif
