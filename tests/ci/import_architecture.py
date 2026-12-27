#!/usr/bin/env python3
"""Check Rui's Python-owned source boundaries and test reachability.

This is a source architecture check, not Zig's lazy declaration analysis. Both
platform branches count; test declarations, comments and string contents do not.
It owns the widgets, server-overview and Store boundaries, and that every test file is named by a test that a test root reaches. Module cycles
belong to `zig build deep-modules` (tests/ci/deep_modules/ModuleCycle.zig).
The Store's boundary is checked over every file under src/, tests included.
"""
import argparse
import json
import os
from pathlib import Path

import build_files
from caller_errors import NAME, TOKEN


ROOT = Path(__file__).resolve().parents[2]
TEST_ONLY_ROOTS = ("src/tests.zig", "src/store_tests.zig", "src/logic_tests.zig", "src/parser_fuzz_tests.zig",
                   "tests/integration/mysql_wire_test.zig", "tests/ci/deep_modules/tests.zig")
MODULE_TEST_ROOTS = ("src/http/http.zig", "src/url.zig", "src/http1/http1.zig", "src/os/os.zig")
STORE_DIRECTORY = "src/store/"
STORE_FACADE = "src/store.zig"
STORE_WIRE = "src/store/wire/"
ZIG_KEYWORDS = frozenset("""addrspace align allowzero and anyframe anytype asm break callconv catch comptime const
continue defer else enum errdefer error export extern fn for if inline noalias noinline nosuspend opaque or orelse
packed pub resume return linksection struct suspend switch test threadlocal try union unreachable var volatile while""".split())


def zig_tokens(source):
    return [m.group() for m in TOKEN.finditer(source)
            if not m.group().startswith(("//", "\\\\"))]


def import_literal(tokens, i):
    if tokens[i + 1:i + 2] != ["("] or i + 3 >= len(tokens):
        raise ValueError("unrecognized @import syntax")
    literal = tokens[i + 2]
    if not literal.startswith('"') or tokens[i + 3] != ")":
        raise ValueError("architecture check requires literal @import")
    return literal, json.loads(literal)


def relative_file(source, imported):
    return os.path.normpath(Path(source).parent / imported)


def import_sites(tokens):
    depth = 0
    test_depth = None
    production, in_tests, bodies = {}, set(), []
    for i, token in enumerate(tokens):
        if token == "test" and test_depth is None:
            following = i + 1
            if following < len(tokens) and tokens[following].startswith('"'):
                following += 1
            if following < len(tokens) and tokens[following] == "{":
                test_depth = depth + 1
                start = following + 1
        if token == "{":
            depth += 1
        elif token == "}":
            if test_depth == depth:
                bodies.append(range(start, i))
                test_depth = None
            depth -= 1
        elif token == "@import":
            _, imported = import_literal(tokens, i)
            if test_depth is None:
                production[i] = imported
            else:
                in_tests.add(imported)
    return production, in_tests, bodies


def direct_imports(source):
    production, in_tests, _ = import_sites(zig_tokens(source))
    return set(production.values()), in_tests


def production_imports(source, tests=False):
    production, in_tests = direct_imports(source)
    return production | in_tests if tests else production


def identifier(token):
    if token.startswith('@"') and NAME.fullmatch(token[2:-1]) and token[2:-1] not in ZIG_KEYWORDS:
        return token[2:-1]
    return token


class ImportBindings:
    def __init__(self, tokens):
        self.tokens = tokens
        self.enclosing = []
        self.declarations = {}
        self.containers = {}
        self.namespaces = {}
        self.declared_names = set()
        current = {}
        scope = -1
        for i, token in enumerate(tokens):
            self.enclosing.append(scope)
            if token in ("{", "(", "["):
                if token == "{":
                    self.record_container(i, current.get(scope))
                scope = i
            elif token in ("}", ")", "]"):
                scope = self.enclosing[scope]
            elif token == ";":
                current.pop(scope, None)
            elif token == "=" and scope in current:
                self.declarations.setdefault(current[scope], i + 1)
            elif token in ("const", "var") and i + 2 < len(tokens) and tokens[i + 2] in ("=", ":"):
                if not i or tokens[i - 1] not in ("*", "]", ")"):
                    current[scope] = (scope, identifier(tokens[i + 1]))
                    self.declared_names.add(i + 1)

    def record_container(self, brace, declaration):
        tokens = self.tokens
        tag = self.enclosing[brace - 1] - 1 if brace and tokens[brace - 1] == ")" else brace - 1
        if tag >= 0 and tokens[tag] in ("struct", "union", "enum", "opaque", "error"):
            self.containers[brace] = tokens[tag]
            if declaration in self.declarations:
                self.namespaces.setdefault(self.declarations[declaration], []).append(brace)

    def lookup(self, i):
        name = identifier(self.tokens[i])
        scope = self.enclosing[i]
        while scope != -1 and (scope, name) not in self.declarations:
            scope = self.enclosing[scope]
        return self.declarations.get((scope, name))

    def starts_reference(self, i):
        tokens = self.tokens
        before = tokens[i - 1]
        if before == "." and tokens[i - 2] != ".":
            return False
        if i in self.declared_names or before == "fn" or tokens[i + 1] == ":":
            return False
        if before == ":" and tokens[i - 2] in ("break", "continue"):
            return False
        if before in ("{", ",") and tokens[i + 1] in (",", "}", "="):
            return self.containers.get(self.enclosing[i]) not in ("enum", "union", "error")
        return True

    def member_path(self, start):
        tokens = self.tokens
        while tokens[start:start + 1] == ["("]:
            start += 1
        root = start
        end = start + 3 if tokens[start:start + 1] == ["@This"] else start + 1
        members = []
        while end < len(tokens):
            if tokens[end] == "." and end + 1 < len(tokens) and tokens[end + 1] != ".":
                members.append(identifier(tokens[end + 1]))
                end += 2
            elif (tokens[end] == ")" and self.enclosing[end] == start - 1
                  and tokens[start - 2] in ("=", "(", "[", "{", ",", "return", "=>")):
                start -= 1
                end += 1
            else:
                break
        return root, tuple(members), end

    def targets(self, use, production):
        pending = [(use, ())]
        seen = set()
        while pending:
            i, members = pending.pop()
            if i is None or i in seen:
                continue
            seen.add(i)
            if i in production:
                yield production[i]
                continue
            if i in self.namespaces:
                scopes = self.namespaces[i]
            else:
                root, path, end = self.member_path(i)
                if i != use and self.tokens[end:end + 1] != [";"]:
                    continue
                members = path + members
                if self.tokens[root] != "@This":
                    pending.append((self.lookup(root), members))
                    continue
                scope = self.enclosing[root]
                while scope != -1 and scope not in self.containers:
                    scope = self.enclosing[scope]
                scopes = [scope]
            if members:
                for scope in scopes:
                    pending.append((self.declarations.get((scope, members[0])), members[1:]))

    def imports_in(self, bodies, production):
        names = {name for _, name in self.declarations}
        for body in bodies:
            for i in body:
                if (self.tokens[i] == "@This" or identifier(self.tokens[i]) in names) and self.starts_reference(i):
                    yield from self.targets(i, production)


def scoped_imports(source):
    tokens = zig_tokens(source)
    production, tested, bodies = import_sites(tokens)
    if production and bodies:
        tested.update(ImportBindings(tokens).imports_in(bodies, production))
    return set(production.values()), tested, bool(bodies)


def tests_reached(root, test_only=TEST_ONLY_ROOTS, modules=MODULE_TEST_ROOTS):
    build = build_files.source(root)
    registered = ({row["source"] for row in build_files.unit_root_rows(root)}
                  if (root / "build/unit.zig").is_file() else set())
    if stale := [name for name in (*test_only, *modules)
                 if name not in registered and f'b.path("{name}")' not in build]:
        raise ValueError(f"The build no longer builds test roots {stale}; update TEST_ONLY_ROOTS/MODULE_TEST_ROOTS")
    scanned = {path.resolve(): scoped_imports(path.read_text())
               for directory in ("src", "tests") for path in (root / directory).rglob("*.zig")}
    reached = set()
    pending = [((root / name).resolve(), name in test_only) for name in (*test_only, *modules)]
    while pending:
        path, every_import = pending.pop()
        if path in reached or path not in scanned:
            continue
        reached.add(path)
        production, tested, _ = scanned[path]
        pending.extend(((path.parent / imported).resolve(), False)
                       for imported in (production | tested if every_import else tested)
                       if imported.endswith(".zig"))
    resolved = root.resolve()
    unreached = sorted(path.relative_to(resolved).as_posix()
                       for path, (_, _, has_tests) in scanned.items() if has_tests and path not in reached)
    if unreached:
        raise ValueError("no test names these files, so their tests may never compile; import each "
                         "from a test that a test root reaches (src/tests.zig, for example):\n"
                         + "\n".join(f"  {name}" for name in unreached))


def widgets_boundary(root):
    directory = root / "src/widgets"
    resolved = directory.resolve()
    for path in sorted(directory.rglob("*.zig")):
        for imported in production_imports(path.read_text(), tests=True):
            if imported in ("std", "vaxis"):
                continue
            target = (path.parent / imported).resolve()
            if (Path(imported).is_absolute() or not imported.endswith(".zig")
                    or not target.is_relative_to(resolved)):
                raise ValueError(f"{path.relative_to(root)} imports {imported}; widgets import only "
                                 "std, vaxis or files inside src/widgets/")


def server_overview_boundary(root):
    overview = (root / "src/overview_view.zig").resolve()
    for path in sorted((root / "src").glob("server*.zig")):
        for imported in production_imports(path.read_text(), tests=True):
            if (path.parent / imported).resolve() == overview:
                raise ValueError(f"{path.relative_to(root)} imports overview_view.zig; the Host server must not "
                                 "hold the client's overview view or its Store rows")


def store_boundary(root):
    resolved = root.resolve()
    for path in sorted((root / "src").rglob("*.zig")):
        source = path.relative_to(root).as_posix()
        for imported in production_imports(path.read_text(), tests=True):
            if not imported.endswith(".zig"):
                continue
            target = (path.parent / imported).resolve()
            if not target.is_relative_to(resolved):
                continue
            target = target.relative_to(resolved).as_posix()
            if source.startswith(STORE_WIRE) and target.startswith(STORE_DIRECTORY) and not target.startswith(STORE_WIRE):
                raise ValueError(f"{source} imports {target}; a wire client imports only wire/")
            if target.startswith(STORE_WIRE):
                continue
            if source == "src/logic_tests.zig" and target in ("src/store/command_replay.zig", "src/store/engine/mysql_commit.zig", "src/store/engine/mysql_refusal.zig",
                                                                 "src/store/mail_value.zig", "src/store/page_slots.zig", "src/store/pass_plan.zig",
                                                                 "src/store/round_order.zig", "src/store/row_value.zig", "src/store/rules/char_set.zig", "src/store/rules/eval.zig", "src/store/rules/row.zig", "src/store/rules/rule.zig",
                                                                 "src/store/schema_catalog.zig", "src/store/session_mail.zig", "src/store/sqlite_cell.zig", "src/store/write_batch.zig"):
                continue
            if target.startswith(STORE_DIRECTORY) and not source.startswith(STORE_DIRECTORY) and source != STORE_FACADE:
                raise ValueError(f"{source} imports {target}; import {STORE_FACADE} instead")
            if target == STORE_FACADE and source.startswith(STORE_DIRECTORY):
                raise ValueError(f"{source} imports {STORE_FACADE}; Store files import each other directly")
            if source.startswith(STORE_DIRECTORY) and target.startswith("src/http/"):
                raise ValueError(f"{source} imports {target}; the Store does not depend on HTTP")
    if "fn" in TOKEN.findall((root / STORE_FACADE).read_text()):
        raise ValueError(f"{STORE_FACADE} declares a function; the Store source-scan tests read only {STORE_DIRECTORY}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=ROOT)
    args = parser.parse_args()
    try:
        widgets_boundary(args.root)
        server_overview_boundary(args.root)
        store_boundary(args.root)
        tests_reached(args.root)
    except ValueError as error:
        parser.exit(1, f"{error}\n")


if __name__ == "__main__":
    main()
