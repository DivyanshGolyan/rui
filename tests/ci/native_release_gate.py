import os
from pathlib import Path
import platform

import build_artifact
import release_under_test


def main():
    target = release_under_test.PLATFORMS[platform.system(), platform.machine()]
    if build_artifact.git("rev-parse", "HEAD") != os.environ["SHA"]:
        raise ValueError("Release checkout differs from candidate")
    destination = Path(os.environ["RUNNER_TEMP"]) / "release-under-test"
    destination.mkdir()
    actor = build_artifact.fetch_native_release(os.environ["ARTIFACT_ID"], target, os.environ["VERSION"], destination)
    with open(os.environ["GITHUB_OUTPUT"], "a") as output:
        print(f"rui={actor}", file=output)


if __name__ == "__main__":
    main()
