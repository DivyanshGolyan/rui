#define _GNU_SOURCE
#include <errno.h>
#include <stdint.h>
#include <string.h>
#include <sys/types.h>
#if defined(__APPLE__)
#include <sys/mount.h>
#else
#include <linux/magic.h>
#include <sys/vfs.h>
#endif

#define LINKED_INTO_BOTH_RELEASE_HALVES __attribute__((weak))

LINKED_INTO_BOTH_RELEASE_HALVES int rui_scratch_space(const char *path, uint64_t *available, int *memory) {
    struct statfs stats;
    if (statfs(path, &stats) != 0) return errno;
#if defined(__APPLE__)
    *memory = strcmp(stats.f_fstypename, "tmpfs") == 0;
    uint64_t unit = stats.f_bsize;
#else
    *memory = stats.f_type == TMPFS_MAGIC || stats.f_type == RAMFS_MAGIC;
    uint64_t unit = stats.f_frsize ? stats.f_frsize : stats.f_bsize;
#endif
    if (!unit || stats.f_bavail > stats.f_blocks || stats.f_bavail > UINT64_MAX / unit) return EOVERFLOW;
    *available = stats.f_bavail * unit;
    return 0;
}
