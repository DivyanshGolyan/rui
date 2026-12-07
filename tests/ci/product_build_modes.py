"""Verify configured product artifacts without compiling or running them."""
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile


def verify(zig):
    source = Path(__file__).resolve().parents[2]
    with tempfile.TemporaryDirectory(prefix="rui-product-build-modes-") as temporary:
        project = Path(temporary)
        for name in ("build", "build.zig.zon", "openapi.json", "src", "zig-pkg"):
            (project / name).symlink_to(source / name)
        shutil.copyfile(source / "tests/ci/product_build_modes.zig", project / "build.zig")
        subprocess.run([zig, "build", "verify", "--summary", "failures"], cwd=project, check=True)


if __name__ == "__main__":
    verify(sys.argv[1])
