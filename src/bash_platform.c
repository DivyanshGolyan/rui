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

struct rui_bash_observation {
    int32_t kind;
    int32_t value;
};

int rui_bash_observe(pid_t pid, struct rui_bash_observation *observation) {
    siginfo_t info;
    memset(&info, 0, sizeof(info));
    int result;
    do {
        result = waitid(P_PID, (id_t)pid, &info, WEXITED | WNOHANG | WNOWAIT);
    } while (result != 0 && errno == EINTR);
    if (result != 0) {
        return -errno;
    }
    if (info.si_pid == 0) {
        return 0;
    }
    switch (info.si_code) {
    case CLD_EXITED:
        observation->kind = 1;
        /* Darwin: waitid can report the full exit value; waitpid reports only its low byte. */
        observation->value = (uint8_t)info.si_status;
        break;
    case CLD_KILLED:
    case CLD_DUMPED:
        observation->kind = 2;
        observation->value = info.si_status;
        break;
    default:
        observation->kind = 3;
        observation->value = info.si_status;
        break;
    }
    return 1;
}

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

int rui_bash_reap(pid_t pid, struct rui_bash_observation *observation) {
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

int rui_bash_pipe_queued_bytes(int fd, uint64_t *bytes) {
    int queued = 0;
    if (ioctl(fd, FIONREAD, &queued) != 0) {
        return -errno;
    }
    if (queued < 0) {
        return -EIO;
    }
    *bytes = (uint64_t)queued;
    return 0;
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

#ifdef __APPLE__
static int darwin_group_holds_only(pid_t pgid, pid_t leader) {
    pid_t members[64];
    int bytes = proc_listpids(PROC_PGRP_ONLY, (uint32_t)pgid, members, sizeof(members));
    if (bytes < 0) return -errno;
    if ((size_t)bytes >= sizeof(members)) return 0;
    for (int i = 0; i < bytes / (int)sizeof(pid_t); i++) {
        if (members[i] != 0 && members[i] != leader) return 0;
    }
    return 1;
}
#endif

int rui_bash_groups_alone(const pid_t *pgids, const pid_t *leaders, size_t count, uint8_t *alone) {
    for (size_t i = 0; i < count; i++) alone[i] = 0;
#ifdef __APPLE__
    for (size_t i = 0; i < count; i++) {
        int holds = darwin_group_holds_only(pgids[i], leaders[i]);
        alone[i] = holds == 1 ? 1 : 0;
    }
    return 0;
#else
    DIR *proc = opendir("/proc");
    if (proc == NULL) return -errno;
    size_t undecided = 0;
    for (size_t i = 0; i < count; i++) {
        alone[i] = 1;
        undecided++;
    }
    struct dirent *entry;
    while (undecided > 0 && (entry = readdir(proc)) != NULL) {
        char *end;
        long pid = strtol(entry->d_name, &end, 10);
        if (*end != '\0' || pid <= 0) continue;
        int wanted = 0;
        for (size_t i = 0; i < count; i++) {
            if (alone[i] == 1 && leaders[i] != pid) wanted = 1;
        }
        if (!wanted) continue;
        pid_t group = getpgid((pid_t)pid);
        int failed = group < 0 && errno != ESRCH;
        for (size_t i = 0; i < count; i++) {
            if (alone[i] != 1 || leaders[i] == pid) continue;
            if (failed || (group >= 0 && group == pgids[i])) {
                alone[i] = 0;
                undecided--;
            }
        }
    }
    closedir(proc);
    return 0;
#endif
}

int rui_bash_group_holds_only(pid_t pgid, pid_t leader) {
    uint8_t alone = 0;
    int status = rui_bash_groups_alone(&pgid, &leader, 1, &alone);
    if (status < 0) return status;
    return alone;
}

static int make_pipe(int fds[2]) {
#ifdef __APPLE__
    if (pipe(fds) != 0) return errno;
    if (fcntl(fds[0], F_SETFD, FD_CLOEXEC) == 0 && fcntl(fds[1], F_SETFD, FD_CLOEXEC) == 0) return 0;
    int err = errno;
    close(fds[0]);
    close(fds[1]);
    return err;
#else
    return pipe2(fds, O_CLOEXEC) == 0 ? 0 : errno;
#endif
}

static int nonblocking(int fd) {
    int flags = fcntl(fd, F_GETFL);
    return flags < 0 || fcntl(fd, F_SETFL, flags | O_NONBLOCK) < 0 ? errno : 0;
}

static int child_fd(int *fd) {
    if (*fd >= 3) return 0;
    int duplicate = fcntl(*fd, F_DUPFD_CLOEXEC, 3);
    if (duplicate < 0) return errno;
    close(*fd);
    *fd = duplicate;
    return 0;
}

static int search_path(const char *search, const char *name,
                       int (*attempt)(const char *candidate, void *context), void *context) {
    int failure = ENOENT;
    size_t name_bytes = strlen(name);
    char candidate[PATH_MAX];
    for (;;) {
        size_t dir_bytes = strcspn(search, ":");
        if (dir_bytes < sizeof(candidate) && name_bytes < sizeof(candidate) - dir_bytes - (dir_bytes != 0)) {
            size_t prefix = dir_bytes;
            memcpy(candidate, search, dir_bytes);
            if (dir_bytes != 0) candidate[prefix++] = '/';
            memcpy(candidate + prefix, name, name_bytes + 1);
            int result = attempt(candidate, context);
            if (result == EACCES) failure = EACCES;
            else if (result != ENOENT && result != ENOTDIR) return result;
        }
        if (search[dir_bytes] == '\0') return failure;
        search += dir_bytes + 1;
    }
}

struct spawn_request {
    pid_t *pid;
    const posix_spawn_file_actions_t *actions;
    const posix_spawnattr_t *attributes;
    char *const *argv;
    char *const *envp;
};

static int spawn_candidate(const char *candidate, void *context) {
    const struct spawn_request *request = context;
    return posix_spawn(request->pid, candidate, request->actions, request->attributes, request->argv, request->envp);
}

/* POSIX: posix_spawnp searches the caller's PATH, not the PATH in envp. */
static int spawn_from_environment(pid_t *pid, const char *path, const posix_spawn_file_actions_t *actions,
                                  const posix_spawnattr_t *attributes, char *const argv[], char *const envp[]) {
    if (strchr(path, '/') != NULL) return posix_spawn(pid, path, actions, attributes, argv, envp);
    const char *search = "/usr/bin:/bin";
    for (size_t i = 0; envp[i] != NULL; i++) {
        if (strncmp(envp[i], "PATH=", 5) != 0) continue;
        search = envp[i] + 5;
        break;
    }
    struct spawn_request request = {pid, actions, attributes, argv, envp};
    return search_path(search, path, spawn_candidate, &request);
}

static int spawn_redirected(const char *path, char *const argv[], char *const envp[], const char *cwd,
                            pid_t *pid, int *stdout_read, int *stderr_read, int stdin_read, int stdio_only) {
    int out[2], err_pipe[2];
    int result = make_pipe(out);
    if (result != 0) return result;
    result = make_pipe(err_pipe);
    if (result != 0) {
        close(out[0]);
        close(out[1]);
        return result;
    }
    if (stdio_only) {
        result = nonblocking(out[0]);
        if (result == 0) result = nonblocking(err_pipe[0]);
        if (result == 0) result = child_fd(&out[1]);
        if (result == 0) result = child_fd(&err_pipe[1]);
    }
    posix_spawn_file_actions_t actions;
    posix_spawnattr_t attributes;
    sigset_t empty, all;
    sigemptyset(&empty);
    sigfillset(&all);
    int have_actions = 0, have_attributes = 0;
    if (result == 0) result = posix_spawn_file_actions_init(&actions);
    if (result == 0) have_actions = 1;
    if (result == 0 && cwd != NULL) result = posix_spawn_file_actions_addchdir_np(&actions, cwd);
    if (result == 0) result = stdin_read < 0
        ? posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDWR, 0)
        : posix_spawn_file_actions_adddup2(&actions, stdin_read, 0);
    if (result == 0) result = posix_spawn_file_actions_adddup2(&actions, out[1], 1);
    if (result == 0) result = posix_spawn_file_actions_adddup2(&actions, err_pipe[1], 2);
#ifndef __APPLE__
    if (result == 0 && stdio_only) result = posix_spawn_file_actions_addclosefrom_np(&actions, 3);
#endif
    if (result == 0) result = posix_spawnattr_init(&attributes);
    if (result == 0) have_attributes = 1;
    short flags = POSIX_SPAWN_SETSID | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF;
#ifdef __APPLE__
    if (stdio_only) flags |= POSIX_SPAWN_CLOEXEC_DEFAULT;
#endif
    if (result == 0) result = posix_spawnattr_setflags(&attributes, flags);
    if (result == 0) result = posix_spawnattr_setsigmask(&attributes, &empty);
    if (result == 0) result = posix_spawnattr_setsigdefault(&attributes, &all);
    if (result == 0) result = stdio_only
        ? spawn_from_environment(pid, path, &actions, &attributes, argv, envp)
        : posix_spawnp(pid, path, &actions, &attributes, argv, envp);
    if (have_attributes) posix_spawnattr_destroy(&attributes);
    if (have_actions) posix_spawn_file_actions_destroy(&actions);
    close(out[1]);
    close(err_pipe[1]);
    if (result != 0) {
        close(out[0]);
        close(err_pipe[0]);
        return result;
    }
    *stdout_read = out[0];
    *stderr_read = err_pipe[0];
    return 0;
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
        result = pad->null_device < 0 ? errno : child_fd(&pad->null_device);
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
                                         : search_path(child->search, child->path, exec_candidate, child);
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
    int result = make_pipe(out);
    if (result != 0) return result;
    result = make_pipe(err_pipe);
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
    return spawn_redirected(path, argv, envp, cwd, pid, stdout_read, stderr_read, stdin_read, 0);
}

int rui_stdio_spawn(char *const argv[], char *const envp[], const char *cwd,
                    pid_t *pid, int fds[3]) {
    int input[2];
    int result = make_pipe(input);
    if (result != 0) return result;
    result = child_fd(&input[0]);
    if (result == 0) result = nonblocking(input[1]);
    if (result == 0) result = spawn_redirected(argv[0], argv, envp, cwd, pid, &fds[1], &fds[2], input[0], 1);
    close(input[0]);
    if (result != 0) {
        close(input[1]);
        return result;
    }
    fds[0] = input[1];
    return 0;
}
