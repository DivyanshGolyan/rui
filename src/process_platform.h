#ifndef RUI_PROCESS_PLATFORM_H
#define RUI_PROCESS_PLATFORM_H

#include <stdint.h>
#include <sys/types.h>

struct rui_process_observation {
    int32_t kind;
    int32_t value;
};

int rui_make_pipe(int fds[2]);
int rui_child_fd(int *fd);
int rui_search_path(const char *search, const char *name,
                       int (*attempt)(const char *candidate, void *context), void *context);
int rui_spawn_redirected(const char *path, char *const argv[], char *const envp[], const char *cwd,
                            pid_t *pid, int *stdout_read, int *stderr_read, int stdin_read, int stdio_only);

#endif
