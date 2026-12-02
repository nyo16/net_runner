#ifndef NET_RUNNER_CGROUP_H
#define NET_RUNNER_CGROUP_H

#include <sys/types.h>

/* Called after authentication, before forking the gated command. The UDS's
 * final EOF is the completion barrier even if the shepherd dies mid-setup. */
int cgroup_prepare(const char *path, int uds_fd);
int cgroup_setup(pid_t child_pid);
void cgroup_child_close(void);
void cgroup_cleanup(void);
extern char cgroup_errmsg[256];

#endif
