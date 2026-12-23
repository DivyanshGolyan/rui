#!/usr/bin/env python3
import fnmatch
import sys

STORE_AND_MIGRATIONS = ("src/store*", "src/store/")
STRICT = STORE_AND_MIGRATIONS + (
    "src/*schema*", "src/server*", "src/execution*", "src/*recovery*",
    "tests/integration/*recovery*", "tests/integration/bash*",
    "build.zig", "build.zig.zon", "install.sh",
)


def matches(path, pattern):
    # GitHub: path filters do not let `*` cross `/`; fnmatch does.
    if pattern.endswith("/"):
        return path.startswith(pattern)
    return fnmatch.fnmatchcase(path, pattern) and path.count("/") == pattern.count("/")


def strict(paths, patterns=STRICT):
    return sorted({path for path in paths for pattern in patterns if matches(path, pattern)})


if __name__ == "__main__":
    print("\n".join(strict(line.strip() for line in sys.stdin if line.strip())))
