import os
from pathlib import Path


def walk(root):
    def fail(error):
        raise error

    return os.walk(root, onerror=fail)


def files(root):
    for directory, _, names in walk(root):
        for name in names:
            yield Path(directory) / name
