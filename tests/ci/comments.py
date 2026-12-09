"""Refuses a comment outside the four allowed forms and holds tests/ci/comments.allow to shrink-only.

Usage: python3 tests/ci/comments.py [--base REF] [--update-allow] [PATH ...]

With no PATH, every tracked file is checked. With PATH, only those files are checked (pre-push); the whole allowance
still bounds growth. --base REF compares the allowance and the constraint notes with REF instead of the merge base of
HEAD and origin/main. --update-allow rewrites tests/ci/comments.allow from the whole tree and exits 0.
"""
import argparse
import subprocess
import sys
from collections import Counter
from pathlib import Path

import comment_lex as lex
import comment_rule as rule
from caller_errors import git

ROOT = Path(__file__).resolve().parents[2]
DOC = "CODING_STANDARDS.md, Comments"


def tracked(root):
    listed = subprocess.check_output(["git", "-C", str(root), "ls-files", "-z"], encoding="utf-8")
    return [path for path in listed.split("\0") if path]


def changed(root, base):
    listed = subprocess.check_output(["git", "-C", str(root), "diff", "--name-only", "-z", base, "--"],
                                     encoding="utf-8")
    return {path for path in listed.split("\0") if path}


def blob(root, ref, path):
    if subprocess.run(["git", "-C", str(root), "cat-file", "-e", f"{ref}:{path}"], capture_output=True).returncode:
        return None
    return subprocess.check_output(["git", "-C", str(root), "show", f"{ref}:{path}"])


def scanned(path, data):
    language = lex.language(path, data.split(b"\n", 1)[0].decode("utf-8", "replace"))
    if language is None:
        return None
    return language, data.decode("utf-8")


def read(root, path):
    if not rule.in_scope(path) or not (root / path).is_file():
        return None
    return scanned(path, (root / path).read_bytes())


def refusals(root, paths, failures):
    found = []
    for path in paths:
        try:
            text = read(root, path)
            if text is not None:
                found.extend((path, comment, result) for comment, result in rule.refused(path, *text))
        except (OSError, ValueError) as error:
            failures.append(f"{path}: cannot be read as comment source ({error})")
    return found


def tally(found):
    return Counter((path, rule.key(comment)) for path, comment, _ in found)


def constraint_notes(path, language, source):
    return [comment for comment in lex.comments(language, source)
            if rule.verdict(path, language, comment).reason == "constraint"]


def added(root, base, paths):
    modified = changed(root, base)
    before, after = {}, {}
    for path in paths:
        if path not in modified:
            continue
        now = read(root, path)
        if now is not None:
            after[path] = constraint_notes(path, *now)
        old = blob(root, base, path)
        prior = None if old is None or not rule.in_scope(path) else scanned(path, old)
        if prior is not None:
            before[path] = constraint_notes(path, *prior)
    return rule.added_notes(before, after)


def check(root, args, failures):
    base = args.base or git(root, "merge-base", "HEAD", "origin/main")
    trusted_bytes = blob(root, base, rule.ALLOWANCE)
    allowed = rule.parse((root / rule.ALLOWANCE).read_text(encoding="utf-8"))
    trusted = None if trusted_bytes is None else rule.parse(trusted_bytes.decode("utf-8"))
    checked = args.paths or tracked(root)
    found = refusals(root, checked, failures)
    scope = set(args.paths) if args.paths else None
    budget = Counter(allowed)
    for path, comment, result in found:
        entry = (path, rule.key(comment))
        if budget[entry] > 0:
            budget[entry] -= 1
        else:
            failures.append(f"{path}:{comment.line}: comment refused ({result.reason}). Delete it and let the code "
                            "say it. If it states a fact about something outside Rui, start it with the subject, "
                            f"for example `Linux: ...` ({DOC}).")
    for problem in rule.settle(tally(found), allowed, scope):
        if problem.endswith(" is stale"):
            failures.append(f"{rule.ALLOWANCE}: {problem}; run tests/ci/comments.py --update-allow.")
    for message in rule.growth(trusted, allowed):
        failures.append(f"{rule.ALLOWANCE}: {message}; fix the comment instead of allowing it ({DOC}).")
    return base, trusted is None, added(root, base, checked)


def report(failures):
    print("comment check failed:\n" + "\n".join(f"  {failure}" for failure in failures), file=sys.stderr)
    return 1


def run(root, args):
    failures = []
    if args.update_allow:
        found = refusals(root, tracked(root), failures)
        if failures:
            return report(failures)
        entries = tally(found)
        (root / rule.ALLOWANCE).write_text(rule.render(entries), encoding="utf-8")
        print(f"comments: wrote {sum(entries.values())} entries to {rule.ALLOWANCE}")
        return 0
    base, bootstrap, notes = check(root, args, failures)
    for path, comment in notes:
        print(f"{path}:{comment.line}: constraint note added: {' '.join(comment.prose)}. Check that its fact is "
              "about Rui's own code.")
    if failures:
        return report(failures)
    if bootstrap:
        print(f"comments: {rule.ALLOWANCE} is absent at {base}; bootstrap run, nothing to compare")
    else:
        print("comments: no comment outside the four allowed forms; the allowance does not grow past trusted main")
    return 0


def main(argv=None, root=ROOT):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--base", metavar="REF", help="compare with REF instead of the merge base of HEAD and origin/main")
    parser.add_argument("--update-allow", action="store_true", help=f"rewrite {rule.ALLOWANCE} from the whole tree")
    parser.add_argument("paths", nargs="*", metavar="PATH", help="check only these files")
    args = parser.parse_args(argv)
    if args.update_allow and args.paths:
        parser.error("--update-allow takes no PATH: it rewrites the allowance from the whole tree")
    try:
        return run(root, args)
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        print(f"comment check failed: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
