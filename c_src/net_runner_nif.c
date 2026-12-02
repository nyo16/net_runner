/*
 * net_runner_nif.c - NIF for async I/O on raw file descriptors
 *
 * Pipe I/O and the SCM_RIGHTS receive run on NORMAL schedulers. Acquisition
 * checks fd types, sets O_NONBLOCK on the child's descriptors and uses
 * MSG_DONTWAIT for recvmsg. Readiness comes from enif_select; no scheduler
 * waits for a pipe or for the shepherd. Filesystem mkdir is dirty I/O.
 *
 * Do NOT move the hot pipe path to dirty I/O. A dirty-scheduler handoff
 * measured ~0.5-10 ms on a busy host (30 spinning scheduler threads on 10
 * cores must wait for an OS timeslice) against ~30 ns for a plain
 * normal-scheduler NIF call, and a streamed chunk pays two hops — one
 * nif_read returning data, one returning EAGAIN to re-arm enif_select. That
 * single flag cost ~280x of the achievable stdout throughput. Running on a
 * normal scheduler instead obliges nif_read/nif_write to declare the work
 * they did via enif_consume_timeslice.
 *
 * Resources:
 *   io_resource_t - wraps a raw FD with mutex protection, owner monitoring,
 *                   and proper cleanup via dtor/stop/down callbacks
 */

#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdint.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/uio.h>
#include <unistd.h>

#ifdef __linux__
#include <sys/syscall.h>
#endif

#include "erl_nif.h"
#include "protocol.h"
#include "utils.h"

/* ---- Resource type for file descriptors ---- */

typedef struct {
    int fd;
    int closed;
    ErlNifMutex *lock;
    ErlNifPid owner;
    ErlNifMonitor monitor;
    int monitor_active;
    int selected; /* ever registered: even a fired one-shot needs SELECT_STOP */
} io_resource_t;

static ErlNifResourceType *io_resource_type = NULL;

/* Resource callbacks */
static void io_resource_dtor(ErlNifEnv *env, void *obj) {
    (void)env;
    io_resource_t *res = (io_resource_t *)obj;
    if (res->lock) {
        enif_mutex_lock(res->lock);
    }
    if (!res->closed && res->fd >= 0) {
        close(res->fd);
        res->fd = -1;
        res->closed = 1;
    }
    if (res->lock) {
        enif_mutex_unlock(res->lock);
        enif_mutex_destroy(res->lock);
        res->lock = NULL;
    }
}

static void io_resource_stop(ErlNifEnv *env, void *obj, ErlNifEvent event,
                             int is_direct_call) {
    (void)env;
    (void)is_direct_call;
    io_resource_t *res = (io_resource_t *)obj;
    /* BEAM guarantees no further use of this event by the NIF is in flight
     * when this callback runs. Mark the resource closed under the lock
     * before closing, so the dtor (or any late caller) can never observe a
     * still-open-looking fd and close it a second time. */
    if (res->lock) {
        enif_mutex_lock(res->lock);
        res->closed = 1;
        res->fd = -1;
        enif_mutex_unlock(res->lock);
    }
    if ((int)event >= 0) {
        close((int)event);
    }
}

static void io_resource_down(ErlNifEnv *env, void *obj, ErlNifPid *pid,
                             ErlNifMonitor *mon) {
    (void)pid;
    (void)mon;
    io_resource_t *res = (io_resource_t *)obj;
    int fd_to_stop = -1;
    if (res->lock) {
        enif_mutex_lock(res->lock);
        if (!res->closed && res->fd >= 0) {
            fd_to_stop = res->fd;
            res->fd = -1;
            res->closed = 1;
        }
        res->monitor_active = 0;
        enif_mutex_unlock(res->lock);
    }
    if (fd_to_stop >= 0) {
        /* Hand fd off to the stop callback — it will close it after any
         * in-flight enif_select completes. */
        if (!res->selected ||
            enif_select(env, (ErlNifEvent)fd_to_stop, ERL_NIF_SELECT_STOP,
                        obj, NULL, enif_make_atom(env, "undefined")) < 0) {
            /* No stop callback will run and there is no caller to report to,
             * so close directly rather than leak the fd for the lifetime of
             * the VM. */
            close(fd_to_stop);
        }
    }
}

static ErlNifResourceTypeInit io_resource_init = {
    .dtor = io_resource_dtor,
    .stop = io_resource_stop,
    .down = io_resource_down,
    .members = 3
};

/* ---- Atoms ---- */
static ERL_NIF_TERM atom_ok;
static ERL_NIF_TERM atom_error;
static ERL_NIF_TERM atom_eagain;
static ERL_NIF_TERM atom_eof;
static ERL_NIF_TERM atom_undefined;
static ERL_NIF_TERM atom_true;
static ERL_NIF_TERM atom_false;

#define MAKE_ATOM(env, name) enif_make_atom(env, name)

/* Caller holds res->lock. Before the first successful registration (e.g.
 * an abandoned handoff), closing this fd requires no poller callback. */
static int select_locked(ErlNifEnv *env, io_resource_t *res, enum ErlNifSelectFlags mode) {
    int rc = enif_select(env, (ErlNifEvent)res->fd, mode, res, NULL, atom_undefined);
    if (rc >= 0) res->selected = 1;
    return rc;
}

/* Map errno to atom string (subset relevant to pipe I/O) */
static const char *errno_to_atom(int err) {
    switch (err) {
    case EAGAIN:     return "eagain";
    case EBADF:      return "ebadf";
    case EINVAL:     return "einval";
    case EIO:        return "eio";
    case ENOMEM:     return "enomem";
    case ENOSPC:     return "enospc";
    case EPERM:      return "eperm";
    case EPIPE:      return "epipe";
    case ESRCH:      return "esrch";
    case EACCES:     return "eacces";
    case ENOENT:     return "enoent";
    case EMFILE:     return "emfile";
    case ENFILE:     return "enfile";
    case EINTR:      return "eintr";
    case ENOSYS:     return "enotsup";
    default:         return "unknown";
    }
}

/* 1: usable pidfd; 0: wrong type; -1: Linux signal probe unavailable.
 * Never accept EPERM as evidence that an arbitrary fd is a pidfd. */
static int probe_pidfd(int fd) {
#if defined(__linux__) && defined(SYS_pidfd_send_signal)
    if (syscall(SYS_pidfd_send_signal, fd, 0, NULL, 0) == 0) return 1;
    if (errno == ENOSYS || errno == EPERM || errno == EACCES) return -1;
    return errno == ESRCH;
#elif defined(__linux__)
    (void)fd;
    return -1;
#else
    (void)fd;
    return 0;
#endif
}

/*
 * Charge the scheduler for a byte copy.
 *
 * nif_read/nif_write run on normal schedulers, so they must declare the work
 * they did or they distort the reduction budget of the calling process. Model:
 * ~1 MiB of copying counts as one full ~1 ms timeslice. That is deliberately
 * pessimistic (a 1 MiB copy measures ~30-60 us on an M1), which is the safe
 * direction — over-reporting only yields the scheduler sooner. Anything
 * smaller still pays the 1% floor, since enif_consume_timeslice rejects 0.
 */
static void consume_bytes_timeslice(ErlNifEnv *env, size_t n) {
    int pct = (int)((n * 100) / 1048576);
    if (pct < 1) pct = 1;
    if (pct > 100) pct = 100;
    (void)enif_consume_timeslice(env, pct);
}

/* ---- NIF Functions ---- */

static ERL_NIF_TERM fd_error(ErlNifEnv *env, const char *reason) {
    return enif_make_tuple2(env, atom_error, MAKE_ATOM(env, reason));
}

/* No fd is installed until all fallible steps have succeeded. The calling
 * process is the owner and cannot finish exiting during this normal NIF. */
static io_resource_t *prepare_resource(ErlNifEnv *env, const ErlNifPid *owner) {
    io_resource_t *res = enif_alloc_resource(io_resource_type, sizeof(*res));
    if (!res) return NULL;
    res->fd = -1;
    res->closed = 0;
    res->owner = *owner;
    res->monitor_active = 0;
    res->selected = 0;
    res->lock = enif_mutex_create("io_resource");
    if (!res->lock ||
        enif_monitor_process(env, res, &res->owner, &res->monitor) != 0) {
        enif_release_resource(res);
        return NULL;
    }
    res->monitor_active = 1;
    return res;
}

static ERL_NIF_TERM publish_fd(ErlNifEnv *env, io_resource_t *res, int fd) {
    res->fd = fd;
    ERL_NIF_TERM term = enif_make_resource(env, res);
    enif_release_resource(res);
    return term;
}

/* The authenticated socket is still private to its controlling process. The
 * only operation on OTP's borrowed descriptor is an atomic CLOEXEC dup.
 * We never close it, change its flags or take over its select registration. */
static ERL_NIF_TERM nif_handoff_receiver(ErlNifEnv *env, int argc,
                                         const ERL_NIF_TERM argv[]) {
    ASSERT_ARGC(env, argc, 1);
    int borrowed;
    if (!enif_get_int(env, argv[0], &borrowed)) return enif_make_badarg(env);
    int fd = fcntl(borrowed, F_DUPFD_CLOEXEC, 0);
    if (fd < 0) return fd_error(env, errno_to_atom(errno));
    int type, flags = fcntl(fd, F_GETFL);
    socklen_t len = sizeof(type);
    if (flags < 0 || !(flags & O_NONBLOCK) ||
        getsockopt(fd, SOL_SOCKET, SO_TYPE, &type, &len) != 0 || type != SOCK_STREAM) {
        close(fd);
        return fd_error(env, "invalid_socket");
    }
    ErlNifPid owner;
    enif_self(env, &owner);
    io_resource_t *res = prepare_resource(env, &owner);
    if (!res) {
        close(fd);
        return fd_error(env, "alloc_failed");
    }
    return enif_make_tuple2(env, atom_ok, publish_fd(env, res, fd));
}

static const char *configure_received_fd(int *slot, int pidfd) {
    int fd = *slot;
    /* O_NONBLOCK alone cannot keep a regular file from blocking a scheduler. */
    struct stat st;
    if (fstat(fd, &st) < 0) return "invalid_fd";
    int io_type = S_ISFIFO(st.st_mode) || S_ISSOCK(st.st_mode) || S_ISCHR(st.st_mode);
    if (pidfd) {
        int usable = io_type ? 0 : probe_pidfd(fd);
        if (usable == 0) return "unsupported_fd_type";
        if (usable < 0) {
            /* pidfd_open may be allowed but pidfd_send_signal denied. Keep
             * the existing no-pidfd fallback without ever exposing this fd. */
            close(fd);
            *slot = -1;
            return NULL;
        }
    } else if (!io_type) {
        return "unsupported_fd_type";
    }
    int flags = fcntl(fd, F_GETFL);
    if (flags < 0 || (!(flags & O_NONBLOCK) && fcntl(fd, F_SETFL, flags | O_NONBLOCK) < 0))
        return "fcntl_failed";

    /* MSG_CMSG_CLOEXEC where available; the PTY duplicate is atomic too. */
    flags = fcntl(fd, F_GETFD);
    if (flags < 0 || (!(flags & FD_CLOEXEC) && fcntl(fd, F_SETFD, flags | FD_CLOEXEC) < 0))
        return "fcntl_failed";
    return NULL;
}

/* From recvmsg until publish_fd, this stack owns every installed right.
 * Always collect them all (including a truncated/rejected message) before
 * returning errors. The kernel discards rights that did not fit. */
#define MAX_HANDOFF_FDS 4
static ERL_NIF_TERM adopt_rights(ErlNifEnv *env, struct msghdr *msg, int byte,
                                 int pty) {
    int fds[MAX_HANDOFF_FDS] = {-1, -1, -1, -1};
    io_resource_t *resources[MAX_HANDOFF_FDS] = {NULL};
    int count = 0;
    int invalid = msg->msg_flags & MSG_CTRUNC;
    for (struct cmsghdr *c = CMSG_FIRSTHDR(msg); c; c = CMSG_NXTHDR(msg, c)) {
        if (c->cmsg_len < CMSG_LEN(0)) {
            invalid = 1;
            break;
        }
        if (c->cmsg_level != SOL_SOCKET || c->cmsg_type != SCM_RIGHTS) continue;
        /* Some systems preserve the original cmsg_len on truncation. Only
         * inspect the portion that fit in our aligned control buffer. */
        unsigned char *data = (unsigned char *)CMSG_DATA(c);
        unsigned char *end = (unsigned char *)msg->msg_control + msg->msg_controllen;
        if (data > end) {
            invalid = 1;
            break;
        }
        size_t bytes = c->cmsg_len - CMSG_LEN(0);
        if (bytes > (size_t)(end - data)) {
            bytes = (size_t)(end - data);
            invalid = 1;
        }
        for (size_t pos = 0; pos + sizeof(int) <= bytes; pos += sizeof(int)) {
            int fd;
            memcpy(&fd, data + pos, sizeof(fd));
            if (count < MAX_HANDOFF_FDS) fds[count++] = fd;
            else {
                close(fd);
                invalid = 1;
            }
        }
    }
    if (!invalid && count == 0 && byte == MSG_ERROR)
        return MAKE_ATOM(env, "shepherd_error");

    const char *error = "invalid_fd_message";
    int base = pty ? 1 : 3;
    if (invalid || byte != 0 || (count != base && count != base + 1)) goto fail;
    if (pty) {
        /* Reorder into [stdin, stdout, stderr (absent), optional pidfd].
         * Independent resource lifetimes require independent master fds. */
        fds[3] = fds[1];
        fds[1] = fds[0];
        fds[0] = fcntl(fds[1], F_DUPFD_CLOEXEC, 0);
        if (fds[0] < 0) {
            error = errno_to_atom(errno);
            goto fail;
        }
    }

    ErlNifPid owner;
    enif_self(env, &owner);
    for (int i = 0; i < MAX_HANDOFF_FDS; i++) {
        if (fds[i] < 0) continue;
        error = configure_received_fd(&fds[i], i == 3);
        if (error) goto fail;
        if (fds[i] < 0) continue; /* optional pidfd was unusable */
        resources[i] = prepare_resource(env, &owner);
        if (!resources[i]) {
            error = "alloc_failed";
            goto fail;
        }
    }

    ERL_NIF_TERM terms[MAX_HANDOFF_FDS];
    for (int i = 0; i < MAX_HANDOFF_FDS; i++)
        terms[i] = resources[i] ? publish_fd(env, resources[i], fds[i]) : MAKE_ATOM(env, "nil");
    return enif_make_tuple2(env, atom_ok, enif_make_tuple_from_array(env, terms, MAX_HANDOFF_FDS));

fail:
    for (int i = 0; i < MAX_HANDOFF_FDS; i++) {
        if (fds[i] >= 0) close(fds[i]);
        if (resources[i]) enif_release_resource(resources[i]);
    }
    return fd_error(env, error);
}

static ERL_NIF_TERM nif_receive_fds(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    ASSERT_ARGC(env, argc, 2);
    io_resource_t *res;
    int pty = enif_is_identical(argv[1], atom_true);
    if ((!pty && !enif_is_identical(argv[1], atom_false)) ||
        !enif_get_resource(env, argv[0], io_resource_type, (void **)&res))
        return enif_make_badarg(env);

    unsigned char byte;
    struct iovec iov = {.iov_base = &byte, .iov_len = 1};
    union {
        struct cmsghdr align;
        unsigned char bytes[CMSG_SPACE(MAX_HANDOFF_FDS * sizeof(int))];
    } control = {0};
    struct msghdr msg = {.msg_iov = &iov, .msg_iovlen = 1, .msg_control = control.bytes,
                         .msg_controllen = sizeof(control.bytes)};
    int flags = MSG_DONTWAIT;
#ifdef MSG_CMSG_CLOEXEC
    flags |= MSG_CMSG_CLOEXEC;
#endif
    enif_mutex_lock(res->lock);
    ssize_t n = recvmsg(res->fd, &msg, flags);
    int err = errno;
    if (n < 0 && (err == EAGAIN || err == EWOULDBLOCK)) {
        int rc = select_locked(env, res, ERL_NIF_SELECT_READ);
        enif_mutex_unlock(res->lock);
        return rc < 0 ? fd_error(env, "select_failed") : atom_eagain;
    }
    enif_mutex_unlock(res->lock);
    if (n < 0) return fd_error(env, errno_to_atom(err));
    if (n == 0 && !CMSG_FIRSTHDR(&msg)) return fd_error(env, "closed");
    return adopt_rights(env, &msg, n == 0 ? -1 : byte, pty);
}

/* Snapshot of unread pipe bytes. Query under the resource lock, just like
 * read: down/close must not recycle the fd between lookup and ioctl. */
static ERL_NIF_TERM nif_pipe_readable_bytes(ErlNifEnv *env, int argc,
                                            const ERL_NIF_TERM argv[]) {
    ASSERT_ARGC(env, argc, 1);
    io_resource_t *res;
    if (!enif_get_resource(env, argv[0], io_resource_type, (void **)&res))
        return enif_make_badarg(env);

    enif_mutex_lock(res->lock);
    if (res->closed || res->fd < 0) {
        enif_mutex_unlock(res->lock);
        return fd_error(env, "closed");
    }
    int count, rc;
    do {
        rc = ioctl(res->fd, FIONREAD, &count);
    } while (rc < 0 && errno == EINTR);
    int err = errno;
    enif_mutex_unlock(res->lock);

    if (rc < 0) return fd_error(env, errno_to_atom(err));
    return enif_make_tuple2(env, atom_ok, enif_make_uint(env, (unsigned int)count));
}

/*
 * nif_read(resource, max_bytes) -> {:ok, binary} | {:error, :eagain} | :eof
 *
 * Reads up to max_bytes from the FD. Returns :eagain if would block.
 * Caller should use enif_select for readiness notification on :eagain.
 */
static ERL_NIF_TERM nif_read(ErlNifEnv *env, int argc,
                             const ERL_NIF_TERM argv[]) {
    ASSERT_ARGC(env, argc, 2);

    io_resource_t *res;
    if (!enif_get_resource(env, argv[0], io_resource_type, (void **)&res)) {
        return enif_make_badarg(env);
    }

    unsigned int max_bytes;
    if (!enif_get_uint(env, argv[1], &max_bytes) || max_bytes == 0) {
        return enif_make_badarg(env);
    }
    if (max_bytes > 1048576) max_bytes = 1048576; /* Cap at 1MB */

    /* Read into a stack buffer for the common sizes and allocate an
     * exactly-sized binary only once we know how many bytes actually arrived.
     * Allocating up front cost a full max_bytes alloc+free on every EAGAIN —
     * roughly half of all calls in a demand-driven loop — plus an
     * enif_realloc_binary shrink on every short read. 64 KiB of stack is well
     * inside a scheduler thread's stack budget; above that we keep the
     * alloc-then-shrink path rather than growing the C frame to 1 MiB. */
    unsigned char stackbuf[65536];
    ErlNifBinary bin;
    unsigned char *dst;
    int on_stack = max_bytes <= sizeof(stackbuf);

    /* Only the heap path touches bin before a successful alloc; zero it so no
     * compiler has to prove that. */
    memset(&bin, 0, sizeof(bin));

    if (on_stack) {
        dst = stackbuf;
    } else if (enif_alloc_binary(max_bytes, &bin)) {
        dst = bin.data;
    } else {
        return enif_make_tuple2(env, atom_error, MAKE_ATOM(env, "alloc_failed"));
    }

    /* Hold the lock across read() + enif_select so that a concurrent
     * nif_close / down callback cannot close the fd mid-syscall. read() is
     * non-blocking (O_NONBLOCK) so the lock is held only briefly. */
    enif_mutex_lock(res->lock);
    if (res->closed || res->fd < 0) {
        enif_mutex_unlock(res->lock);
        if (!on_stack) enif_release_binary(&bin);
        return enif_make_tuple2(env, atom_error, MAKE_ATOM(env, "closed"));
    }
    int fd = res->fd;

    /* Retry EINTR at the syscall: callers treat any result other than ok /
     * eagain as terminal without re-arming enif_select, so a stray signal
     * must not permanently kill a drain loop. O_NONBLOCK means the retry
     * cannot sleep. */
    ssize_t n;
    do {
        n = read(fd, dst, (size_t)max_bytes);
    } while (n < 0 && errno == EINTR);
    int saved_errno = errno;

    if (n > 0) {
        enif_mutex_unlock(res->lock);
        if (on_stack) {
            if (!enif_alloc_binary((size_t)n, &bin)) {
                return enif_make_tuple2(env, atom_error,
                                        MAKE_ATOM(env, "alloc_failed"));
            }
            memcpy(bin.data, stackbuf, (size_t)n);
        } else if (!enif_realloc_binary(&bin, (size_t)n)) {
            /* Shrink failed: bin still spans max_bytes with only n valid
             * bytes. Never hand Erlang the uninitialized tail — copy the
             * n bytes into an exactly-sized binary instead. */
            ErlNifBinary exact;
            if (!enif_alloc_binary((size_t)n, &exact)) {
                enif_release_binary(&bin);
                return enif_make_tuple2(env, atom_error,
                                        MAKE_ATOM(env, "alloc_failed"));
            }
            memcpy(exact.data, bin.data, (size_t)n);
            enif_release_binary(&bin);
            bin = exact;
        }
        consume_bytes_timeslice(env, (size_t)n);
        return enif_make_tuple2(env, atom_ok, enif_make_binary(env, &bin));
    }
    if (n == 0) {
        enif_mutex_unlock(res->lock);
        if (!on_stack) enif_release_binary(&bin);
        return atom_eof;
    }
    if (saved_errno == EAGAIN || saved_errno == EWOULDBLOCK) {
        int sel_ret = select_locked(env, res, ERL_NIF_SELECT_READ);
        enif_mutex_unlock(res->lock);
        if (!on_stack) enif_release_binary(&bin);
        if (sel_ret < 0) {
            return enif_make_tuple2(env, atom_error,
                                    MAKE_ATOM(env, "select_failed"));
        }
        return enif_make_tuple2(env, atom_error, atom_eagain);
    }
    enif_mutex_unlock(res->lock);
    if (!on_stack) enif_release_binary(&bin);
    return enif_make_tuple2(env, atom_error,
                            MAKE_ATOM(env, errno_to_atom(saved_errno)));
}

/*
 * nif_write(resource, binary) -> {:ok, bytes_written} | {:error, :eagain}
 *
 * Writes binary data to the FD. Returns :eagain if would block.
 */
static ERL_NIF_TERM nif_write(ErlNifEnv *env, int argc,
                              const ERL_NIF_TERM argv[]) {
    ASSERT_ARGC(env, argc, 2);

    io_resource_t *res;
    if (!enif_get_resource(env, argv[0], io_resource_type, (void **)&res)) {
        return enif_make_badarg(env);
    }

    ErlNifBinary bin;
    /* Binaries only. Iolists are normalised to a binary at the Elixir API
     * boundary (NetRunner.Process.write/2); accepting them here duplicated
     * that flattening logic and hid an extra copy inside the NIF. */
    if (!enif_inspect_binary(env, argv[1], &bin)) {
        return enif_make_badarg(env);
    }

    /* Hold the lock across write() + enif_select so that a concurrent
     * close cannot reap the fd mid-syscall. */
    enif_mutex_lock(res->lock);
    if (res->closed || res->fd < 0) {
        enif_mutex_unlock(res->lock);
        return enif_make_tuple2(env, atom_error, MAKE_ATOM(env, "closed"));
    }
    int fd = res->fd;

    /* Retry EINTR at the syscall — see nif_read. */
    ssize_t n;
    do {
        n = write(fd, bin.data, bin.size);
    } while (n < 0 && errno == EINTR);
    int saved_errno = errno;

    if (n > 0) {
        enif_mutex_unlock(res->lock);
        consume_bytes_timeslice(env, (size_t)n);
        return enif_make_tuple2(env, atom_ok, enif_make_int64(env, (int64_t)n));
    }
    /* write() returning 0 on a non-empty buffer (bin.size > 0 here) is rare
     * but legal. Treat it like EAGAIN: register for write readiness and let
     * the caller re-arm via :ready_output, rather than spinning. */
    if (n == 0 || saved_errno == EAGAIN || saved_errno == EWOULDBLOCK) {
        int sel_ret = select_locked(env, res, ERL_NIF_SELECT_WRITE);
        enif_mutex_unlock(res->lock);
        if (sel_ret < 0) {
            return enif_make_tuple2(env, atom_error,
                                    MAKE_ATOM(env, "select_failed"));
        }
        return enif_make_tuple2(env, atom_error, atom_eagain);
    }
    enif_mutex_unlock(res->lock);
    if (saved_errno == EPIPE) {
        return enif_make_tuple2(env, atom_error, MAKE_ATOM(env, "epipe"));
    }
    return enif_make_tuple2(env, atom_error,
                            MAKE_ATOM(env, errno_to_atom(saved_errno)));
}

/*
 * nif_close(resource) -> :ok | {:error, reason}
 *
 * Closes the FD and deregisters from enif_select.
 */
static ERL_NIF_TERM nif_close(ErlNifEnv *env, int argc,
                              const ERL_NIF_TERM argv[]) {
    ASSERT_ARGC(env, argc, 1);

    io_resource_t *res;
    if (!enif_get_resource(env, argv[0], io_resource_type, (void **)&res)) {
        return enif_make_badarg(env);
    }

    enif_mutex_lock(res->lock);
    if (res->closed) {
        enif_mutex_unlock(res->lock);
        return atom_ok; /* Already closed, idempotent */
    }

    int fd = res->fd;
    res->closed = 1;
    res->fd = -1;

    if (res->monitor_active) {
        enif_demonitor_process(env, res, &res->monitor);
        res->monitor_active = 0;
    }

    enif_mutex_unlock(res->lock);

    if (!res->selected) {
        close(fd);
        return atom_ok;
    }

    /* Hand fd off to the stop callback — BEAM waits for any in-flight select
     * registration to drain before calling stop, which then close()s the fd.
     * Concurrent nif_read/nif_write serialize on res->lock; once they observe
     * closed==1 they early-out without touching the fd. */
    int sel_ret = enif_select(env, (ErlNifEvent)fd, ERL_NIF_SELECT_STOP, res,
                              NULL, atom_undefined);
    if (sel_ret < 0) {
        /* Diagnostic only, not a retry request: the fd is already marked
         * closed and the monitor is already gone, so there is nothing left to
         * roll back or call again. The fd is leaked and the caller should log
         * that fact. */
        return enif_make_tuple2(env, atom_error,
                                MAKE_ATOM(env, "select_failed"));
    }

    return atom_ok;
}

/*
 * nif_mkdir_private(path) -> :ok | {:error, reason}
 *
 * Raw mkdir(path, 0700). Unlike File.mkdir_p! + File.chmod!, the directory
 * is never observable with wider permissions, and an existing directory
 * (whoever owns it) is reported as :eexist instead of being adopted.
 */
static ERL_NIF_TERM nif_mkdir_private(ErlNifEnv *env, int argc,
                                      const ERL_NIF_TERM argv[]) {
    ASSERT_ARGC(env, argc, 1);

    ErlNifBinary path_bin;
    if (!enif_inspect_binary(env, argv[0], &path_bin) ||
        path_bin.size == 0 || path_bin.size > 4095) {
        return enif_make_badarg(env);
    }

    char path[4096];
    memcpy(path, path_bin.data, path_bin.size);
    path[path_bin.size] = '\0';
    if (strlen(path) != path_bin.size) {
        return enif_make_badarg(env); /* embedded NUL */
    }

    if (mkdir(path, 0700) == 0) {
        return atom_ok;
    }
    if (errno == EEXIST) {
        return enif_make_tuple2(env, atom_error, MAKE_ATOM(env, "eexist"));
    }
    return enif_make_tuple2(env, atom_error,
                            MAKE_ATOM(env, errno_to_atom(errno)));
}

/*
 * nif_kill(os_pid, signal) -> :ok | {:error, reason}
 *
 * Sends a signal to an OS process.
 */
static ERL_NIF_TERM nif_kill(ErlNifEnv *env, int argc,
                             const ERL_NIF_TERM argv[]) {
    ASSERT_ARGC(env, argc, 2);

    int os_pid;
    if (!enif_get_int(env, argv[0], &os_pid) || os_pid <= 0) {
        return enif_make_badarg(env);
    }

    int sig;
    if (!enif_get_int(env, argv[1], &sig)) {
        return enif_make_badarg(env);
    }
    /* Reject signals outside the POSIX range, mirroring shepherd.c's
     * CMD_KILL validation. Bounds the blast radius of a stray nif_kill. */
    if (sig < 1 || sig > 31) {
        return enif_make_badarg(env);
    }

    if (kill((pid_t)os_pid, sig) == 0) {
        return atom_ok;
    }

    return enif_make_tuple2(env, atom_error,
                            MAKE_ATOM(env, errno_to_atom(errno)));
}

/*
 * nif_kill_group(pgid, signal) -> :ok | {:error, reason}
 *
 * Sends a signal to every process in a process group (killpg). Used for a
 * child orphaned by its shepherd's death: the child is its group's leader
 * (setpgid/setsid), and the kernel never reuses a pid as a group id while
 * any member of that group lives, so this cannot reach an unrelated group
 * unless the whole group is already gone and its id recycled. pgid 0 and 1
 * (our own group, init) are refused outright.
 */
static ERL_NIF_TERM nif_kill_group(ErlNifEnv *env, int argc,
                                   const ERL_NIF_TERM argv[]) {
    ASSERT_ARGC(env, argc, 2);

    int pgid;
    if (!enif_get_int(env, argv[0], &pgid) || pgid <= 1) {
        return enif_make_badarg(env);
    }

    int sig;
    if (!enif_get_int(env, argv[1], &sig) || sig < 1 || sig > 31) {
        return enif_make_badarg(env);
    }

    if (killpg((pid_t)pgid, sig) == 0) {
        return atom_ok;
    }

    return enif_make_tuple2(env, atom_error,
                            MAKE_ATOM(env, errno_to_atom(errno)));
}

/*
 * nif_pidfd_send_signal(resource, signal) -> :ok | {:error, reason}
 *
 * Signals the process referred to by an adopted pidfd. Unlike
 * kill(pid), this can never reach a recycled pid: once the process is
 * reaped the pidfd yields {:error, :esrch}. {:error, :enotsup} off Linux or
 * on kernels without pidfd_send_signal (< 5.1); {:error, :ebadf} after the
 * resource was closed.
 */
static ERL_NIF_TERM nif_pidfd_send_signal(ErlNifEnv *env, int argc,
                                          const ERL_NIF_TERM argv[]) {
    ASSERT_ARGC(env, argc, 2);

    io_resource_t *res;
    if (!enif_get_resource(env, argv[0], io_resource_type, (void **)&res)) {
        return enif_make_badarg(env);
    }

    int sig;
    if (!enif_get_int(env, argv[1], &sig) || sig < 1 || sig > 31) {
        return enif_make_badarg(env);
    }

#if defined(__linux__) && defined(SYS_pidfd_send_signal)
    /* Hold the lock across the syscall so a concurrent nif_close cannot
     * close (and let the kernel recycle) the fd number under us. */
    enif_mutex_lock(res->lock);
    if (res->closed || res->fd < 0) {
        enif_mutex_unlock(res->lock);
        return enif_make_tuple2(env, atom_error, MAKE_ATOM(env, "ebadf"));
    }
    long rc = syscall(SYS_pidfd_send_signal, res->fd, sig, NULL, 0);
    int err = errno;
    enif_mutex_unlock(res->lock);

    if (rc == 0) return atom_ok;
    return enif_make_tuple2(env, atom_error,
                            MAKE_ATOM(env, errno_to_atom(err)));
#else
    (void)res;
    return enif_make_tuple2(env, atom_error, MAKE_ATOM(env, "enotsup"));
#endif
}

/*
 * nif_is_os_pid_alive(os_pid) -> true | false
 *
 * Checks if an OS process exists using kill(pid, 0).
 */
static ERL_NIF_TERM nif_is_os_pid_alive(ErlNifEnv *env, int argc,
                                        const ERL_NIF_TERM argv[]) {
    ASSERT_ARGC(env, argc, 1);

    int os_pid;
    if (!enif_get_int(env, argv[0], &os_pid) || os_pid <= 0) {
        return enif_make_badarg(env);
    }

    if (kill((pid_t)os_pid, 0) == 0) {
        return atom_true;
    }

    return atom_false;
}

/*
 * nif_signal_number(signal_atom) -> {:ok, number} | {:error, :unknown_signal}
 *
 * Converts a signal atom to its platform-specific number. An atom that does
 * not fit the buffer (>= 32 bytes) or is not Latin-1 cannot name a signal:
 * it is an unknown signal, not a badarg — a raise here would crash the
 * Process GenServer (and with it the child) on a caller's typo. badarg is
 * kept for non-atoms only.
 */
static ERL_NIF_TERM nif_signal_number(ErlNifEnv *env, int argc,
                                      const ERL_NIF_TERM argv[]) {
    ASSERT_ARGC(env, argc, 1);

    if (!enif_is_atom(env, argv[0])) {
        return enif_make_badarg(env);
    }

    char atom_buf[32];
    if (!enif_get_atom(env, argv[0], atom_buf, sizeof(atom_buf),
                       ERL_NIF_LATIN1)) {
        return enif_make_tuple2(env, atom_error,
                                MAKE_ATOM(env, "unknown_signal"));
    }

    int sig = -1;
    if (strcmp(atom_buf, "sigterm") == 0) sig = SIGTERM;
    else if (strcmp(atom_buf, "sigkill") == 0) sig = SIGKILL;
    else if (strcmp(atom_buf, "sigint") == 0) sig = SIGINT;
    else if (strcmp(atom_buf, "sighup") == 0) sig = SIGHUP;
    else if (strcmp(atom_buf, "sigusr1") == 0) sig = SIGUSR1;
    else if (strcmp(atom_buf, "sigusr2") == 0) sig = SIGUSR2;
    else if (strcmp(atom_buf, "sigstop") == 0) sig = SIGSTOP;
    else if (strcmp(atom_buf, "sigcont") == 0) sig = SIGCONT;
    else if (strcmp(atom_buf, "sigquit") == 0) sig = SIGQUIT;
    else if (strcmp(atom_buf, "sigpipe") == 0) sig = SIGPIPE;

    if (sig < 0) {
        return enif_make_tuple2(env, atom_error,
                                MAKE_ATOM(env, "unknown_signal"));
    }

    return enif_make_tuple2(env, atom_ok, enif_make_int(env, sig));
}

/* ---- NIF Initialization ---- */

static int load(ErlNifEnv *env, void **priv_data, ERL_NIF_TERM load_info) {
    (void)priv_data;
    (void)load_info;

    io_resource_type = enif_open_resource_type_x(
        env, "io_resource", &io_resource_init,
        ERL_NIF_RT_CREATE | ERL_NIF_RT_TAKEOVER, NULL);

    if (!io_resource_type) return -1;

    atom_ok = MAKE_ATOM(env, "ok");
    atom_error = MAKE_ATOM(env, "error");
    atom_eagain = MAKE_ATOM(env, "eagain");
    atom_eof = MAKE_ATOM(env, "eof");
    atom_undefined = MAKE_ATOM(env, "undefined");
    atom_true = MAKE_ATOM(env, "true");
    atom_false = MAKE_ATOM(env, "false");

    return 0;
}

static ErlNifFunc nif_funcs[] = {
    {"nif_handoff_receiver", 1, nif_handoff_receiver, 0},
    {"nif_receive_fds", 2, nif_receive_fds, 0},
    {"nif_pipe_readable_bytes", 1, nif_pipe_readable_bytes, 0},
    {"nif_read", 2, nif_read, 0},
    {"nif_write", 2, nif_write, 0},
    {"nif_close", 1, nif_close, 0},
    {"nif_mkdir_private", 1, nif_mkdir_private, ERL_NIF_DIRTY_JOB_IO_BOUND},
    {"nif_kill", 2, nif_kill, 0},
    {"nif_kill_group", 2, nif_kill_group, 0},
    {"nif_is_os_pid_alive", 1, nif_is_os_pid_alive, 0},
    {"nif_signal_number", 1, nif_signal_number, 0},
    {"nif_pidfd_send_signal", 2, nif_pidfd_send_signal, 0}
};

ERL_NIF_INIT(Elixir.NetRunner.Nif, nif_funcs, load, NULL, NULL, NULL)
