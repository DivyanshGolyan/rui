#ifdef __APPLE__
#define _DARWIN_C_SOURCE
#else
#define _GNU_SOURCE
#endif

#include <errno.h>
#include <fcntl.h>
#ifdef __APPLE__
#include <libproc.h>
#else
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
        /* Darwin waitid can retain the full exit value; waitpid exposes only
           its low byte. Keep observation and final reap on the same status. */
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

int rui_bash_group_holds_only(pid_t pgid, pid_t leader) {
#ifdef __APPLE__
    pid_t members[64];
    int bytes = proc_listpids(PROC_PGRP_ONLY, (uint32_t)pgid, members, sizeof(members));
    if (bytes < 0) return -errno;
    if ((size_t)bytes >= sizeof(members)) return 0;
    for (int i = 0; i < bytes / (int)sizeof(pid_t); i++) {
        if (members[i] != 0 && members[i] != leader) return 0;
    }
    return 1;
#else
    DIR *proc = opendir("/proc");
    if (proc == NULL) return -errno;
    int alone = 1;
    struct dirent *entry;
    while (alone == 1 && (entry = readdir(proc)) != NULL) {
        char *end;
        long pid = strtol(entry->d_name, &end, 10);
        if (*end != '\0' || pid <= 0 || pid == leader) continue;
        char path[64], stat[512];
        snprintf(path, sizeof(path), "/proc/%ld/stat", pid);
        int fd = open(path, O_RDONLY | O_CLOEXEC);
        if (fd < 0) {
            if (errno != ENOENT && errno != ESRCH) alone = 0;
            continue;
        }
        ssize_t count = read(fd, stat, sizeof(stat) - 1);
        close(fd);
        if (count <= 0) {
            if (count < 0 && errno != ESRCH) alone = 0;
            continue;
        }
        stat[count] = '\0';
        /* comm may hold spaces or parentheses; fields resume after the last ')'. */
        char *fields = strrchr(stat, ')');
        int parent, group;
        char state;
        if (fields == NULL || sscanf(fields + 1, " %c %d %d", &state, &parent, &group) != 3) {
            alone = 0;
        } else if (group == pgid) {
            alone = 0;
        }
    }
    closedir(proc);
    return alone;
#endif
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

/* posix_spawnp searches ambient PATH. A configured child uses its own PATH. */
static int spawn_from_environment(pid_t *pid, const char *path, const posix_spawn_file_actions_t *actions,
                                  const posix_spawnattr_t *attributes, char *const argv[], char *const envp[]) {
    if (strchr(path, '/') != NULL) return posix_spawn(pid, path, actions, attributes, argv, envp);
    const char *search = "/usr/bin:/bin";
    for (size_t i = 0; envp[i] != NULL; i++) {
        if (strncmp(envp[i], "PATH=", 5) != 0) continue;
        search = envp[i] + 5;
        break;
    }
    int failure = ENOENT;
    size_t name_bytes = strlen(path);
    char candidate[PATH_MAX];
    for (;;) {
        size_t dir_bytes = strcspn(search, ":");
        if (dir_bytes < sizeof(candidate) && name_bytes < sizeof(candidate) - dir_bytes - (dir_bytes != 0)) {
            size_t prefix = dir_bytes;
            memcpy(candidate, search, dir_bytes);
            if (dir_bytes != 0) candidate[prefix++] = '/';
            memcpy(candidate + prefix, path, name_bytes + 1);
            int result = posix_spawn(pid, candidate, actions, attributes, argv, envp);
            if (result == EACCES) failure = EACCES;
            else if (result != ENOENT && result != ENOTDIR) return result;
        }
        if (search[dir_bytes] == '\0') return failure;
        search += dir_bytes + 1;
    }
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

int rui_bash_spawn(const char *path, char *const argv[], char *const envp[], const char *cwd,
                   pid_t *pid, int *stdout_read, int *stderr_read, int stdin_read) {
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
