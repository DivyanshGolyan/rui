#ifdef __APPLE__
#define _DARWIN_C_SOURCE
#else
#define _GNU_SOURCE
#endif

#include <errno.h>
#include <fcntl.h>
#ifdef __APPLE__
#include <libproc.h>
#include <sys/event.h>
#else
#include <sched.h>
#include <sys/epoll.h>
#include <sys/mman.h>
#include <sys/syscall.h>
#include <dirent.h>
#include <stdio.h>
#include <stdlib.h>
#endif
#include <limits.h>
#include <signal.h>
#include <spawn.h>
#include <stdint.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <unistd.h>

#include "process_platform.h"

int rui_bash_exit_watch(pid_t pid) {
#ifdef __APPLE__
    int watch = kqueue();
    if (watch < 0) return -errno;
    if (fcntl(watch, F_SETFD, FD_CLOEXEC) < 0) {
        int error = errno;
        close(watch);
        return -error;
    }
    struct kevent change;
    EV_SET(&change, (uintptr_t)pid, EVFILT_PROC, EV_ADD, NOTE_EXIT, 0, NULL);
    int result;
    do {
        result = kevent(watch, &change, 1, NULL, 0, NULL);
    } while (result < 0 && errno == EINTR);
    if (result < 0) {
        int error = errno;
        close(watch);
        return -error;
    }
    return watch;
#else
    long watch = syscall(SYS_pidfd_open, pid, 0);
    return watch < 0 ? -errno : (int)watch;
#endif
}

int rui_bash_ready_set(void) {
#ifdef __APPLE__
    int set = kqueue();
    if (set < 0) return -errno;
    if (fcntl(set, F_SETFD, FD_CLOEXEC) < 0) {
        int error = errno;
        close(set);
        return -error;
    }
    return set;
#else
    int set = epoll_create1(EPOLL_CLOEXEC);
    return set < 0 ? -errno : set;
#endif
}

int rui_bash_ready_watch(int set, int fd, uint32_t token) {
#ifdef __APPLE__
    struct kevent change;
    EV_SET(&change, (uintptr_t)fd, EVFILT_READ, EV_ADD, 0, 0, (void *)(uintptr_t)token);
    int result;
    do {
        result = kevent(set, &change, 1, NULL, 0, NULL);
    } while (result < 0 && errno == EINTR);
    return result < 0 ? -errno : 0;
#else
    struct epoll_event event;
    memset(&event, 0, sizeof(event));
    event.events = EPOLLIN;
    event.data.u32 = token;
    return epoll_ctl(set, EPOLL_CTL_ADD, fd, &event) < 0 ? -errno : 0;
#endif
}

int rui_bash_ready_take(int set, uint32_t *tokens, int capacity) {
    enum { batch = 64 };
    int taken = 0;
    while (taken < capacity) {
        int wanted = capacity - taken < batch ? capacity - taken : batch;
        int count;
#ifdef __APPLE__
        struct kevent events[batch];
        struct timespec zero = {0, 0};
        do {
            count = kevent(set, NULL, 0, events, wanted, &zero);
        } while (count < 0 && errno == EINTR);
        if (count < 0) return -errno;
        for (int index = 0; index < count; index++) tokens[taken + index] = (uint32_t)(uintptr_t)events[index].udata;
#else
        struct epoll_event events[batch];
        do {
            count = epoll_wait(set, events, wanted, 0);
        } while (count < 0 && errno == EINTR);
        if (count < 0) return -errno;
        for (int index = 0; index < count; index++) tokens[taken + index] = events[index].data.u32;
#endif
        taken += count;
        if (count < wanted) break;
    }
    return taken;
}

int rui_bash_reap(pid_t pid, struct rui_process_observation *observation) {
    int status = 0;
    pid_t result;
    do {
        result = waitpid(pid, &status, WNOHANG);
    } while (result < 0 && errno == EINTR);
    if (result < 0) {
        return -errno;
    }
    if (result == 0) {
        return 0;
    }
    if (result != pid) {
        return -ECHILD;
    }
    if (WIFEXITED(status)) {
        observation->kind = 1;
        observation->value = WEXITSTATUS(status);
    } else if (WIFSIGNALED(status)) {
        observation->kind = 2;
        observation->value = WTERMSIG(status);
    } else {
        observation->kind = 3;
        observation->value = status;
    }
    return 1;
}

int rui_bash_group_absent(pid_t pgid) {
    if (kill(-pgid, 0) == 0) {
        return 0;
    }
    if (errno == ESRCH) {
        return 1;
    }
    if (errno == EPERM) {
        return 0;
    }
    return -errno;
}

struct rui_bash_pad {
    int null_device;
    int slots[3];
    void *stack;
};

#ifdef __APPLE__
void rui_bash_pad_open(struct rui_bash_pad *pad) {
    (void)pad;
}

void rui_bash_pad_close(struct rui_bash_pad *pad) {
    (void)pad;
}
#else
enum { pad_stack_bytes = 64 * 1024, pad_close_range_unshare = 2 };

static size_t pad_guard_bytes(void) {
    return (size_t)sysconf(_SC_PAGESIZE);
}

void rui_bash_pad_close(struct rui_bash_pad *pad) {
    for (int i = 0; i < 3; i++) {
        if (pad->slots[i] >= 0) close(pad->slots[i]);
    }
    if (pad->null_device >= 0) close(pad->null_device);
    if (pad->stack != NULL) munmap(pad->stack, pad_guard_bytes() + pad_stack_bytes);
    *pad = (struct rui_bash_pad){.null_device = -1, .slots = {-1, -1, -1}, .stack = NULL};
}

void rui_bash_pad_open(struct rui_bash_pad *pad) {
    void *stack = mmap(NULL, pad_guard_bytes() + pad_stack_bytes, PROT_READ | PROT_WRITE,
                       MAP_PRIVATE | MAP_ANONYMOUS | MAP_STACK, -1, 0);
    if (stack == MAP_FAILED) return;
    pad->stack = stack;
    int result = mprotect(stack, pad_guard_bytes(), PROT_NONE) != 0 ? errno : 0;
    if (result == 0) {
        pad->null_device = open("/dev/null", O_RDWR | O_CLOEXEC);
        result = pad->null_device < 0 ? errno : rui_child_fd(&pad->null_device);
    }
    for (int i = 0; result == 0 && i < 3; i++) {
        pad->slots[i] = fcntl(pad->null_device, F_DUPFD_CLOEXEC, 3);
        if (pad->slots[i] < 0) result = errno;
    }
    if (result != 0) rui_bash_pad_close(pad);
}

struct pad_child {
    const struct rui_bash_pad *pad;
    unsigned int first_unshared;
    const char *path;
    const char *search;
    char *const *argv;
    char *const *envp;
    const char *cwd;
    int captured_stdin;
    int unshare_failed;
    int error;
};

static int exec_candidate(const char *candidate, void *context) {
    const struct pad_child *child = context;
    execve(candidate, child->argv, child->envp);
    return errno;
}

static int null_stdin(void) {
    int null_device = open("/dev/null", O_RDWR);
    if (null_device <= 0) return null_device;
    if (dup2(null_device, 0) < 0) return -1;
    return close(null_device);
}

/* Linux: until close_range unshares it, a CLONE_FILES child edits its parent's descriptor table.
   The child also shares the parent's memory, so only async-signal-safe calls are allowed. */
static int run_pad_child(void *context) {
    struct pad_child *child = context;
    if (syscall(SYS_close_range, child->first_unshared, ~0U, pad_close_range_unshare) != 0) {
        child->unshare_failed = 1;
        goto failed;
    }
    const uint64_t default_action[8] = {0};
    const uint64_t unblocked = 0;
    for (int number = 1; number < _NSIG; number++) {
        syscall(SYS_rt_sigaction, number, default_action, NULL, sizeof(unblocked));
    }
    if (setsid() < 0 || chdir(child->cwd) != 0) goto failed;
    if ((child->captured_stdin ? dup2(child->pad->slots[0], 0) : null_stdin()) < 0) goto failed;
    if (dup2(child->pad->slots[1], 1) < 0 || dup2(child->pad->slots[2], 2) < 0) goto failed;
    syscall(SYS_rt_sigprocmask, SIG_SETMASK, &unblocked, NULL, sizeof(unblocked));
    child->error = child->search == NULL ? exec_candidate(child->path, child)
                                         : rui_search_path(child->search, child->path, exec_candidate, child);
    _exit(127);
failed:
    child->error = errno;
    _exit(127);
}

static int replace_fd(int from, int onto) {
    int result;
    do {
        result = dup3(from, onto, O_CLOEXEC);
    } while (result < 0 && errno == EINTR);
    return result < 0 ? errno : 0;
}

static int clone_unavailable(int error) {
    return error == ENOSYS || error == EPERM || error == EINVAL;
}

static int pad_spawn(const struct rui_bash_pad *pad, const char *path, char *const argv[], char *const envp[],
                     const char *cwd, pid_t *pid, int *stdout_read, int *stderr_read, int stdin_read,
                     int *unavailable) {
    int out[2], err_pipe[2];
    int result = rui_make_pipe(out);
    if (result != 0) return result;
    result = rui_make_pipe(err_pipe);
    if (result != 0) {
        close(out[0]);
        close(out[1]);
        return result;
    }
    const int ends[3] = {stdin_read, out[1], err_pipe[1]};
    struct pad_child child = {.pad = pad, .path = path, .argv = argv, .envp = envp, .cwd = cwd,
                              .captured_stdin = stdin_read >= 0};
    for (int i = 0; i < 3; i++) {
        if (result == 0 && ends[i] >= 0) result = replace_fd(ends[i], pad->slots[i]);
        if ((unsigned int)pad->slots[i] >= child.first_unshared) child.first_unshared = (unsigned int)pad->slots[i] + 1;
    }
    close(out[1]);
    close(err_pipe[1]);
    if (strchr(path, '/') == NULL) {
        child.search = getenv("PATH");
        if (child.search == NULL) child.search = "/bin:/usr/bin";
    }
    pid_t started = -1;
    if (result == 0) {
        const uint64_t every_signal = ~(uint64_t)0;
        uint64_t previous = 0;
        /* Linux: glibc's sigprocmask leaves signals 32 and 33 unblocked, so pass the kernel mask. */
        syscall(SYS_rt_sigprocmask, SIG_BLOCK, &every_signal, &previous, sizeof(previous));
        started = clone(run_pad_child, (char *)pad->stack + pad_guard_bytes() + pad_stack_bytes,
                        CLONE_VM | CLONE_VFORK | CLONE_FILES | SIGCHLD, &child);
        if (started < 0) {
            result = errno;
            *unavailable = clone_unavailable(result);
        }
        syscall(SYS_rt_sigprocmask, SIG_SETMASK, &previous, NULL, sizeof(previous));
    }
    for (int i = 0; i < 3; i++) replace_fd(pad->null_device, pad->slots[i]);
    if (started >= 0 && child.error != 0) {
        result = child.error;
        *unavailable = child.unshare_failed && clone_unavailable(result);
        int status;
        while (waitpid(started, &status, 0) < 0 && errno == EINTR) {
        }
    }
    if (result != 0) {
        close(out[0]);
        close(err_pipe[0]);
        return result;
    }
    *pid = started;
    *stdout_read = out[0];
    *stderr_read = err_pipe[0];
    return 0;
}
#endif

int rui_bash_spawn(const char *path, char *const argv[], char *const envp[], const char *cwd,
                   pid_t *pid, int *stdout_read, int *stderr_read, int stdin_read,
                   const struct rui_bash_pad *pad) {
#ifdef __APPLE__
    (void)pad;
#else
    if (pad->stack != NULL) {
        int unavailable = 0;
        int result = pad_spawn(pad, path, argv, envp, cwd, pid, stdout_read, stderr_read, stdin_read, &unavailable);
        if (!unavailable) return result;
    }
#endif
    return rui_spawn_redirected(path, argv, envp, cwd, pid, stdout_read, stderr_read, stdin_read, 0);
}
