#!/usr/bin/env python3
"""Select existing build targets for fresh execution.

A changed file selects the unit roots and process fixtures that reach it
through literal imports (`Graph`), plus the targets its path rules name and
fixtures that assert text found in the changed production source.
"""
import argparse
import ast
import difflib
from functools import cache
import fnmatch
import io
import json
from pathlib import Path
import re
import subprocess
import tokenize
from typing import NamedTuple

import build_files
import fixture_reach
import trusted_main
from dependency_manifest import dependency_entries
from import_architecture import direct_imports, production_imports, relative_file, zig_tokens
from platform_boundary import SCANNED as PLATFORM_SCANNED, mac_path
from strict_paths import strict
from release_numbers import STEPS_OWNER, SCHEMA_SOURCES, code_changed, touches_mysql_migration


ROOT = Path(__file__).resolve().parents[2]
RUI = "src/cli.zig"
HOST = "src/server.zig"
CALLER = "src/client.zig"
FUNCTIONAL_CORES = "src/logic_tests.zig"
HOST_ROOTS = (HOST, "src/preferences.zig")
LINK_TABLE = "build/link_table.json"
DEPENDENCY_MANIFEST = "build.zig.zon"

MODULES = {
    "url": "src/url.zig", "http1": "src/http1/http1.zig", "mysql_limits": "src/mysql_limits.zig", "os": "src/os/os.zig",
    "test_poll": "src/testing/poll.zig", "http": "src/http/http.zig", "tls_client": "src/tls_client/tls_client.zig", "rui_client": CALLER, "client": CALLER,
    "mysql_connection": "src/store/wire/mysql_connection.zig", "preferences": "src/preferences.zig",
    "codex_credentials": "src/codex_credentials.zig", "AnswerRenderer": "src/AnswerRenderer.zig",
    "openapi.json": "openapi.json", "rejections.ts": "clients/ts/src/rejections.ts",
    "session-update.ts": "clients/ts/src/session-update.ts",
    "host-environment.ts": "clients/ts/src/host-environment.ts", "turn-endings.ts": "clients/ts/src/turn-endings.ts",
    "transport_environment": "src/tls_client/environment.zig",
    "wire_identity": "openapi.json",
}
PACKAGES = {"std", "builtin", "pele", "vaxis", "terminal_width", "terminal_unicode", "h2_c", "openssl_c", "posix",
            "transport_options", "build_options", "yaml", "sqlite", "unit_test_options", "unit_test_partition",
            "store_sources"}

PR_UNIT_ROOTS = frozenset({"test-native", "test-store", "test-logic", "test-http"})


def unit_gate_sources(root=ROOT):
    gates = {gate: [] for gate in sorted(PR_UNIT_ROOTS | {"mysql-wire-integration"})}
    for row in build_files.unit_root_rows(root, include_probes=True):
        if row.get("filtered_only"):
            continue
        for gate, part in row["owners"]:
            if gate in gates and part == "all":
                gates[gate].append(row["source"])
                if "partition" in row:
                    gates[gate].append(build_files.PARTITION_SOURCE)
    return {gate: tuple(sources) for gate, sources in gates.items()}


UNIT_ROOTS = unit_gate_sources()

I = "tests/integration/"
DISPATCH_RETENTION_INPUTS = ("src/retry_policy.zig", "src/failed_responses.zig", I + "model_fixture.py", I + "dispatch_integration.py")
UPGRADE = "src/[Uu]pgrade*.zig"
FIXTURES = {
    "admission-integration": ((I + "admission_integration.sh",), (), ()),
    "admission-debug-integration": ((I + "admission_integration.sh",), (), ()),
    "dispatch-integration": ((I + "dispatch_integration.py",), (), ()),
    "dispatch-debug-integration": ((I + "dispatch_integration.py",), (), ()),
    "cli-image-integration": ((I + "cli_image_integration.py",), (), ()),
    "public-parts-integration": ((I + "public_parts_integration.py",), ("src/store/tests/public_parts.zig",), ()),
    "read-image-integration": ((I + "read_image_integration.py",), (), ()),
    "bash-integration": ((I + "bash_integration.py", I + "github_pr_watch_integration.py"), (), ()),
    "bash-owner-integration": ((I + "bash_owner_integration.py",), (), ()),
    "bash-lifecycle-integration": ((I + "bash_lifecycle_integration.py",), (), ()),
    "bash-recovery-integration": ((I + "bash_recovery_integration.py",), (), ()),
    "bash-environment-integration": ((I + "bash_environment_integration.py",), (), ()),
    "peer-integration": ((I + "peer_integration.py",), (), ("src/peer_message.txt",)),
    "codex-integration": ((I + "codex_integration.py",), (), ()),
    "codex-h2-integration": ((I + "codex_h2_integration.py",), (), ()),
    "chatgpt-plan-integration": ((I + "chatgpt_plan_integration.py",), (), ()),
    "chatgpt-login-integration": ((I + "chatgpt_login_integration.py",), (), ()),
    "transport-h2-integration": ((I + "transport_h2_integration.py", I + "transport_h2_integration_test.py"), (), ()),
    "login-signal-integration": ((I + "login_signal_integration.py",), (), ()),
    "codex-credential-integration": ((I + "codex_credential_integration.py",), (I + "codex_credential_actor.zig",), ("src/providers.zig", "src/api_key.zig", "src/codex_auth.zig", "src/codex_credential_policy.zig", "src/codex_token_wire.zig")),
    "preference-policy-integration": ((I + "preference_policy_integration.py",), (I + "preference_policy.zig",), ()),
    "mysql-wire-integration": ((I + "mysql_wire_integration.py",), (), ()),
    "skills-integration": ((I + "skills_integration.py",), (), ()),
    "settings-integration": ((I + "settings_integration.py", I + "settings_mysql_integration.py", I + "mysql_loss_integration.py", I + "settings_fixture.py", I + "typescript_configure_fixture.py", I + "store_rounds_cases.py", I + "attached_creation_cases.py"), (I + "mysql_launch_admin.zig",), ()),
    "ts-client": ((I + "host_process.py", "clients/ts/test/settings-host.test.ts", "clients/ts/test/mcp-stdio-host.test.ts"), (), ()),
    "pause-socket-test": ((I + "pause_socket_test.py", I + "pause_client.py"), ("src/pause_socket_fixture.zig",), ("src/testing/pause.zig", "src/testing/pause_socket.zig")),
    "request-wait-integration": ((I + "request_wait_integration.py", I + "attached_creation_cases.py"), (), ()),
    "current-facts-integration": ((I + "current_facts_integration.py",), (), ()),
    "server-delivery-integration": ((I + "server_delivery_integration.py",), (), ()),
    "control-integration": ((I + "control_integration.py",), (), ()),
    "conversation-page-integration": ((I + "conversation_page_integration.py",), (), ()),
    "history-import-integration": ((I + "history_import_integration.py",), (),
                                   ("src/server_import.zig", "src/import_transcript.zig", "src/import_output.zig")),
    "session-list-integration": ((I + "session_list_integration.py",), (I + "session_list_client.zig",), ()),
    "activity-integration": ((I + "activity_integration.py",), (I + "activity_client.zig",), ()),
    "host-status-integration": ((I + "host_status_integration.py",), (I + "host_status_actor.zig",), ()),
    "host-stop-integration": ((I + "host_stop_integration.py",), (I + "host_status_actor.zig",), ()),
    "host-launch-integration": ((I + "host_launch_integration.py",), (), ()),
    "descriptor-capacity-integration": ((I + "descriptor_capacity_integration.py",), (), ()),
    "host-allocator-integration": ((I + "host_allocator_test.py",), (), ()),
    "host-process-test": ((I + "host_process_test.py",), (), ()),
    "installer-integration": ((I + "installer_integration.py",), (), ()),
    "upgrade-integration": ((I + "upgrade_integration.py",), (), (UPGRADE, "src/HostLifecycle.zig", "src/host_activation.zig", "src/Installation.zig")),
    "terminal-restoration-integration": ((I + "terminal_restoration_integration.py",), ("src/terminal_notice_test.zig",), ()),
    "canonical-failure-integration": ((I + "canonical_failure_integration.py",), (), ()),
    "overview-integration": ((I + "overview_integration.py", I + "overview_fixture.py", I + "overview_inspect_cases.py", I + "overview_tree_counts_cases.py"), (), ("src/host_identity.c",)),
    "human-cli-integration": ((I + "human_cli_integration.py",), ("src/terminal_notice_test.zig",), ()),
}
FIXTURE_COVERS = {"human-cli-integration": {"canonical-failure-integration", "terminal-restoration-integration"},
                  "dispatch-integration": {"dispatch-retention-integration"}}
TEST_CODE = ("src/*tests.zig", "src/*tests/*", "src/*_test.zig", "src/*testing.zig", "src/*testing/*", "src/mcp/test_server.zig", "src/store/engine_contract.zig",
             "src/socket_fixture.zig", "src/store/mysql_dialect_check.zig", "src/store/old_store.zig")
LINUX_ONLY = {"login-signal-integration", "mysql-wire-integration", "deep-modules", "deep-modules-test"}

EMBED = re.compile(r'@embedFile\(\s*"([^"]+)"\s*\)')
PYTHON_IMPORT = re.compile(r"^\s*(?:from\s+([A-Za-z_]\w*)\S*\s+import\b|import\s+([A-Za-z_]\w*(?:\s*,\s*[A-Za-z_]\w*)*))", re.M)
SOURCE_READ = re.compile(r"\b(src/[\w./-]+)")
SOURCE_JOIN = re.compile(r'/\s*"src"\s*/\s*"([\w./-]+)"')


def uses_live_mysql(source, *, entry):
    if "MYSQL_" not in source:
        return False
    tree = ast.parse(source)
    if not entry:
        tree.body = [node for node in tree.body if not (
            isinstance(node, ast.If) and any(isinstance(part, ast.Constant) and part.value == "__main__"
                                            for part in ast.walk(node.test)))]
    nodes = list(ast.walk(tree))
    modules = {alias.asname or alias.name for node in nodes if isinstance(node, ast.Import)
               for alias in node.names if alias.name == "live_engines"}
    names = {alias.asname or alias.name for node in nodes
             if isinstance(node, ast.ImportFrom) and node.module == "live_engines"
             for alias in node.names if alias.name.startswith("MYSQL_")}
    pending = [(tree, False)]
    while pending:
        node, in_input = pending.pop()
        if (isinstance(node, ast.Attribute) and isinstance(node.value, ast.Name)
            and node.value.id in modules and node.attr.startswith("MYSQL_")) or (
                isinstance(node, ast.Name) and node.id in names):
            return True
        if (in_input and isinstance(node, ast.Constant) and isinstance(node.value, str)
            and node.value.startswith("RUI_TEST_MYSQL_")):
            return True
        in_input = in_input or isinstance(node, (ast.Call, ast.Subscript))
        pending.extend((child, in_input) for child in ast.iter_child_nodes(node))
    return False



SELECTOR = "tests/ci/select_tests.py"


def module_table(source):
    constants = {}
    for node in ast.parse(source).body:
        if isinstance(node, ast.Assign) and len(node.targets) == 1 and isinstance(node.targets[0], ast.Name):
            value = _Constants(constants).visit(node.value)
            try:
                constants[node.targets[0].id] = ast.literal_eval(value)
            except ValueError:
                continue
    return constants["MODULES"], constants["PACKAGES"]


class _Constants(ast.NodeTransformer):
    def __init__(self, constants):
        self.constants = constants

    def visit_Name(self, node):
        return ast.Constant(self.constants[node.id]) if isinstance(self.constants.get(node.id), str) else node


class Graph:

    def __init__(self, names, read):
        names = set(names)
        self.modules, self.packages = module_table(read(SELECTOR)) if SELECTOR in names else (MODULES, PACKAGES)
        self.production, self.every, self.python, self.missing = {}, {}, {}, {}
        self.store_test_importers = {}
        entries = {script for scripts, _, _ in FIXTURES.values() for script in scripts}
        mysql_cases = set()
        for name in sorted(names):
            if name.endswith(".zig") and name.startswith(("src/", I)):
                self.zig(name, read(name))
            elif name.startswith(I) and name.endswith((".py", ".sh")):
                source = read(name)
                if (uses_live_mysql(source, entry=name in entries) if name.endswith(".py")
                    else "RUI_TEST_MYSQL_" in source):
                    mysql_cases.add(name)
                strings = (" ".join(token.string for token in tokenize.generate_tokens(io.StringIO(source).readline)
                                    if token.type == tokenize.STRING) if name.endswith(".py") else source)
                imported = ({f"{I}{module}.py" for match in PYTHON_IMPORT.finditer(source)
                             for module in (match[1] and [match[1]] or re.split(r"\s*,\s*", match[2]))}
                            | set(SOURCE_READ.findall(strings))
                            | {"src/" + joined for joined in SOURCE_JOIN.findall(source)})
                self.python[name] = imported & names - {name}
                for module in imported - names:
                    if module.startswith(I) and module.endswith(".py"):
                        self.missing.setdefault(module, set()).add(name)
            elif name in entries and name.endswith(".ts"):
                self.python[name] = set()
                if "RUI_TEST_MYSQL_" in read(name):
                    mysql_cases.add(name)
        self.compiled = set(self.every).union(*self.every.values())
        self.links = ({target: set(packages) for target, packages in json.loads(read(LINK_TABLE))["targets"].items()}
                      if LINK_TABLE in names else {})
        unit_tests = read(FUNCTIONAL_CORES)
        self.cores = {"src/" + core for core in re.findall(
            r'\.\{ "([^"]+\.zig)", @import', unit_tests.split("const cores = .{", 1)[1].split("\n};", 1)[0])}
        self.boundary = self.cores | {"src/" + path for path in re.findall(
            r'core_boundary\.check\(@embedFile\("([^"]+\.zig)"\)', unit_tests)}
        self.tests = {name for name in self.production if matches(name, TEST_CODE)}
        product = {source: targets - self.tests for source, targets in self.production.items() if source not in self.tests}
        self.host = self.closure(product, HOST_ROOTS)
        rui = self.closure(product, [RUI])
        callers = {}
        for source, targets in product.items():
            for target in targets:
                callers.setdefault(target, set()).add(source)
        self.reached = {target: self.closure(self.every, roots) for target, roots in UNIT_ROOTS.items()}
        conformance = [name for name in self.reached["test-native"]
                       if name.startswith("src/") and not name.startswith("src/store/")
                       and name.endswith(".zig") and name in names
                       and calls_engine_fixture(read(name))]
        self.live_conformance = self.closure(self.every, conformance)
        self.driven, self.owners, self.live_mysql = {}, {}, set()
        for target, (scripts, executables, owners) in FIXTURES.items():
            if self.scripts(scripts) & mysql_cases:
                self.live_mysql.add(target)
            self.owners[target] = {name for name in names if matches(name, owners)}
            self.reached[target] = self.reached.get(target, set()) | self.scripts(scripts)
            dispatch = self.closure(callers, self.owners[target]) & (self.host | {RUI})
            self.driven[target] = ((self.closure(product, self.owners[target]) | dispatch) & rui
                                   | self.closure(self.production, executables))

    def zig(self, name, source):
        production, in_tests = direct_imports(source)

        def resolve(imported):
            if imported in self.modules:
                return {self.modules[imported]}
            if imported in self.packages:
                return set()
            if not imported.endswith(".zig"):
                raise ValueError(f"{name} imports module {imported!r}: name its file in select_tests.MODULES "
                                 "or list it in PACKAGES")
            return {relative_file(name, imported)}

        production_files = set().union(*map(resolve, production))
        direct = production_files.union(*map(resolve, in_tests - production))
        if name.startswith(STORE_TESTS):
            for target in direct:
                self.store_test_importers.setdefault(target, set()).add(name)
        embedded = {self.modules.get(path) or relative_file(name, path) for path in EMBED.findall(source)}
        self.production[name] = production_files | embedded
        self.every[name] = direct | embedded

    def scripts(self, scripts):
        return self.closure(self.python, scripts)

    @staticmethod
    def closure(edges, roots):
        reached, pending = set(), list(roots)
        while pending:
            name = pending.pop()
            if name not in reached:
                reached.add(name)
                pending.extend(edges.get(name, ()))
        return reached

    def targets(self, path):
        owned = {target for target, owners in self.owners.items() if path in owners}
        if not (owned or path in self.production or path in self.python
                or any(path in edges for graph in (self.every, self.python) for edges in graph.values())):
            return None
        return (owned | {target for target, reached in self.reached.items() if path in reached}
                | {target for target, driven in self.driven.items() if path in driven and path not in self.cores})


@cache
def tree_graph():
    tracked = subprocess.check_output(["git", "-C", str(ROOT), "ls-files", "-z"]).decode().split("\0")
    return Graph([name for name in tracked if name and (ROOT / name).is_file()], lambda name: (ROOT / name).read_text())


def script_literals(source, suffix):
    if suffix == ".py":
        return {node.value for node in ast.walk(ast.parse(source))
                if isinstance(node, ast.Constant) and isinstance(node.value, str)}
    return {single or double for single, double in re.findall(
        r''''((?:\\.|[^'\\])*)'|"((?:\\.|[^"\\])*)"''', source)}


def fixture_text(literal):
    text = literal.strip()
    return text if len(text) >= 12 and " " in text else ""


def source_strings(source):
    tokens = re.finditer(r'//[^\n]*|"(?:\\.|[^"\\])*"|\\\\[^\n]*', source)
    return "\n".join(token[1:-1] if token.startswith('"') else token[2:]
                     for match in tokens if not (token := match.group()).startswith("//"))


def fixture_literals_of(graph, read):
    return {target: {text for script in graph.scripts(scripts)
                     if Path(script).suffix in {".py", ".sh"} and read(script) is not None
                     for literal in script_literals(read(script), Path(script).suffix)
                     if (text := fixture_text(literal))}
            for target, (scripts, _, _) in FIXTURES.items()}


@cache
def tree_fixture_literals():
    def read(name):
        return (ROOT / name).read_text() if (ROOT / name).is_file() else None
    return fixture_literals_of(tree_graph(), read)


@cache
def tree_uncommon_texts(candidates):
    if not candidates:
        return frozenset()
    counts = dict.fromkeys(candidates, 0)
    tracked = subprocess.check_output(["git", "-C", str(ROOT), "ls-files", "-z", "src/"]).decode().split("\0")
    for name in tracked:
        if not name or matches(name, TEST_CODE) or not (ROOT / name).is_file():
            continue
        source = source_strings((ROOT / name).read_text(encoding="utf-8", errors="surrogateescape"))
        for text, count in counts.items():
            if count < 3 and text in source:
                counts[text] += 1
    return frozenset(text for text, count in counts.items() if count < 3)


CLI_GRAMMAR = ("src/cli_grammar.zig", "src/cli_option_names.zig", "src/serve_grammar.zig")

UPGRADE_PATHS = (UPGRADE, "src/installation_path.zig", "src/TerminalEditor.zig", "src/Installation.zig", "src/release_candidate.zig",
                 "src/installation_admission.zig", "src/release_archive.zig",
                 "src/HostLifecycle.zig", "src/host_activation.zig", "src/host_identity.zig",
                 "src/host_identity.c", "src/stderr.zig", "src/host_launch.c",
                 "src/cli.zig", "src/cli_args.zig", *CLI_GRAMMAR, "src/client.zig", "src/slash_commands.zig",
                 "src/Overview.zig", "src/overview_view.zig", "src/SessionFrontend.zig",
                 "tests/integration/upgrade_integration.py", "release/*", "install.sh", "build.zig")

INSTALLER_PATHS = ("tests/integration/installer_integration.py", "tests/ci/fake_rui.py",
                   "tests/ci/test_install.py", "tests/ci/test_installer_boundary.py", "tests/ci/test_release.py",
                   "tests/ci/release.py", "tests/ci/release_publication.py", "tests/ci/git_command.py", "tests/ci/test_release_publication.py", "tests/ci/release_numbers.py", "tests/ci/qualification.py",
                   "src/Installation.zig", "src/installation_path.zig", "src/release_candidate.zig",
                   "src/installation_admission.zig", "src/release_archive.zig",
                   "src/cli.zig", "src/cli_args.zig", *CLI_GRAMMAR, *SCHEMA_SOURCES,
                   "src/fetch_dependencies.sh", "release/*", "install.sh", "build.zig", "build.zig.zon")

UPGRADE_CHECK_PATHS = (UPGRADE, "src/Installation.zig", "src/installation_path.zig", "src/release_candidate.zig",
                       "src/installation_admission.zig", "src/release_archive.zig",
                       "src/HostLifecycle.zig", "src/host_activation.zig", "src/host_identity.*", "src/host_launch.c",
                       "src/host_endpoint.zig", "src/host_restart_all.zig",
                       "src/store/migration_*", "install.sh", "release/*", "build.zig", "build.zig.zon",
                       "tests/integration/previous_release_upgrade.py", "tests/ci/historical_upgrade_artifact.py",
                       ".github/workflows/previous-release-upgrade.yml")


def store_format_changed(path, before, after):
    return code_changed(before, after)


CACHE_CONFIG = ("build.zig", "build/*.zig", ".github/actions/*", ".github/workflows/*.yml")
SETUP_CACHE_LINE = re.compile(r"cache", re.IGNORECASE)
CACHE_LINE = re.compile(r"zig[-_ ]?cache|\.cache/zig|cache[-_]dir|cache_root|has_side_effects|ci-compiled|build-cache"
                        r"|publish-caches|cache-execution", re.IGNORECASE)
CACHE_POLICY = (".github/actions/setup/caches/save-keys.cjs", ".github/scripts/prune-caches.cjs", "tests/ci/cache_execution.py", "tests/ci/zig_cache_restat.c",
                "tests/ci/run_selected.py", "tests/ci/cache_snapshot.py")
ACCEPTANCE_INPUTS = ("build.zig", "build/ci.zig", "build/darwin.zig", "tests/ci/native_acceptance_test.py")


def code_lines(source):
    return [line for line in (source or "").splitlines() if line.strip() and not line.lstrip().startswith(("#", "//"))]


def workflow_job(source, name):
    match = re.search(rf"(?ms)^  {re.escape(name)}:\n.*?(?=^  [A-Za-z_][\w-]*:\n|\Z)", source or "")
    return code_lines(match[0]) if match else None


def yaml_context(lines, index):
    def indent(line):
        return len(line) - len(line.lstrip())
    context, level, item = [lines[index]], indent(lines[index]), index if lines[index].lstrip().startswith("- ") else None
    for above in range(index - 1, -1, -1):
        if indent(lines[above]) < level:
            context.append(lines[above])
            level = indent(lines[above])
            if item is None and lines[above].lstrip().startswith("- "):
                item = above
    if item is not None:
        end = item + 1
        while end < len(lines) and indent(lines[end]) > indent(lines[item]):
            end += 1
        context += lines[item:end]
    return context


def cache_policy_changed(path, before, after):
    pattern = SETUP_CACHE_LINE if path.startswith(".github/actions/") else CACHE_LINE
    old, new = code_lines(before), code_lines(after)
    changed = []
    for tag, old_start, old_end, new_start, new_end in difflib.SequenceMatcher(None, old, new, autojunk=False).get_opcodes():
        if tag != "equal":
            changed += [(old, index) for index in range(old_start, old_end)] + [(new, index) for index in range(new_start, new_end)]
    context = (yaml_context if path.endswith(".yml") else lambda lines, index: [lines[index]])
    return (any(pattern.search(line) for lines, index in changed for line in context(lines, index))
            or workflow_job(before, "cache_execution") != workflow_job(after, "cache_execution"))


CONTENT_RULES = {
    "store_format": ((STEPS_OWNER,), store_format_changed),
    "cache_policy": (CACHE_CONFIG, cache_policy_changed),
}

RENDERER_HARNESSES = ("tests/integration/input_equivalence.py",)

BOOTSTRAP_INPUTS = ("build.zig", "build.zig.zon", "install.sh", "src/fetch_dependencies.sh", "src/build_*",
                    "src/*.patch", "src/fetch_screen_dependencies.sh", "tests/integration/requirements.txt",
                    ".agents/setup", ".github/actions/setup/action.yml", "screen-emulator/*",
                    "tests/ci/build_artifact.py", "tests/ci/cache_snapshot.py", "tests/ci/tree_inventory.py", LINK_TABLE)

RULES = (
    (INSTALLER_PATHS, ("installer-integration",), ("installer-integration",),
     "Installer: real publication and PATH boundary"),
    (UPGRADE_PATHS, ("upgrade-integration",), ("upgrade-integration",),
     "Stable upgrade: installed binary, lifecycle and installer boundary"),
    (CLI_GRAMMAR[:2], ("human-cli-integration", "request-wait-integration"), ("human-cli-integration", "request-wait-integration"),
     "The option grammar engine every human CLI command and request wait parse with"),
    (("src/models_dev.zig", "src/model_catalog*.zig"), ("test-logic",), ("test-logic",),
     "Shipped model facts and the models.dev token-walk parser, without production callers"),
    (("src/model_list.zig",), ("codex-h2-integration",), ("codex-h2-integration",),
     "Provider model lists: the Host's fetch and the wire reply follow"),
    (RENDERER_HARNESSES, (), (), "Renderer harnesses: only the promotion renderer contracts run them"),
    (("src/openapi*.zig", "openapi.json", "clients/ts/src/rejections.ts", "clients/ts/src/host-environment.ts", "clients/ts/src/turn-endings.ts", "clients/ts/src/session-update.ts"), ("test",), ("test",),
     "WIR-4 published request schemas, generated wire contract and the TS rejection sentences, Turn ending signs, update fields and transport variables generated beside it"),
    (("clients/ts/*", "release/platforms.json"), ("ts-client",), ("ts-client",), "The TypeScript client and its launch of a real Host"),
    (("clients/ts/test/fixtures/*",),
     ("settings-integration",), ("settings-integration",),
     "Three-client creation parity uses the TypeScript helper against both Store engines"),
    (("tests/integration/mcp_sdk/*",), ("settings-integration", "ts-client"), ("settings-integration", "ts-client"),
     "The MCP SDK servers a settings document starts"),
    (("src/mcp/Connection.zig", "src/mcp/stdio_process.zig", "src/server_mcp*.zig"),
     ("ts-client",), ("ts-client",), "The native Host's configured MCP stdio server and Action lifecycle"),
    (("src/mcp/*", "src/http1/*"), ("settings-integration",), ("settings-integration",),
     "The MCP and HTTP/1.1 clients, value cores included, against the real MCP SDK servers"),
    (("src/environment.zig",), ("bash-integration", "bash-environment-integration"),
     ("bash-integration", "bash-environment-integration"),
     "The Bash child environment core; Bash and peer calls read what it builds"),
    (("src/bash_platform.c",),
     ("test", "bash-owner-integration", "bash-lifecycle-integration", "bash-recovery-integration", "bash-integration"),
     ("test", "bash-owner-integration", "bash-lifecycle-integration", "bash-recovery-integration", "bash-integration"),
     "Bash's native platform adapter, linked into the unit roots and Rui"),
    (("src/host_launch.c", "src/host_identity.c"),
     ("test", "host-launch-integration", "descriptor-capacity-integration", "codex-h2-integration", "transport-h2-integration"),
     ("test", "host-launch-integration", "descriptor-capacity-integration", "codex-h2-integration", "transport-h2-integration"),
     "Host launch adapters: every startup refusal boundary and managed transport"),
    (("src/openssl_cpu_capabilities.c",),
     ("test", "codex-h2-integration", "transport-h2-integration"),
     ("test", "codex-h2-integration", "transport-h2-integration"),
     "OpenSSL's processor capabilities, linked into the unit roots and every TLS connection"),
    (("src/host_serve_*.zig", "src/runtime_options.zig"),
     ("host-launch-integration", "public-parts-integration", "upgrade-integration"),
     ("host-launch-integration", "public-parts-integration", "upgrade-integration"),
     "Host serving boundary: startup, caller traffic and upgrade"),
    (("src/os/*",), ("codex-credential-integration", "codex-h2-integration", "transport-h2-integration"),
     ("codex-credential-integration", "codex-h2-integration", "transport-h2-integration"),
     "Platform boundary: the managed transport and credential store it serves on each OS"),
    (("src/descriptor*", "src/os/descriptor_limit.zig", "src/server*.zig", "src/platform.zig", "src/runtime_directory.zig", "src/cli.zig",
            "tests/integration/descriptor*", "tests/integration/host_launch*", "src/product_defaults.zig",
            "tests/integration/product_defaults.py"),
     ("test", "host-launch-integration", "descriptor-capacity-integration", "codex-h2-integration", "transport-h2-integration"),
     ("test", "host-launch-integration", "descriptor-capacity-integration", "codex-h2-integration", "transport-h2-integration"),
     "Startup capacity: every refusal boundary, managed transport and its companion oracle"),
    (("src/model_instructions.txt", "src/model_instructions/*.txt"),
     ("transport-h2-integration", "codex-h2-integration", "current-facts-integration",
            "server-delivery-integration"),
     ("transport-h2-integration", "codex-h2-integration", "current-facts-integration",
            "server-delivery-integration"),
     "Shared model context prose: fixture consumers"),
    (("src/server*.zig", "src/cli.zig", "src/cli_args.zig", *CLI_GRAMMAR, "src/client.zig", "src/caller_*.zig", "src/cli_value.zig",
            "src/slash_commands.zig", "src/protocol_reply.zig", "src/ResponseTiming.zig", "src/preferences.zig", "src/preference_document.zig",
            "src/defaults_report.zig",
            "src/provider_selection.zig", "src/client_defaults.zig", "src/configure_input.zig", "src/new_session_selection.zig",
            "src/preference_values.zig", "src/product_defaults.zig", "tests/integration/product_defaults.py"),
     ("admission-debug-integration",), ("admission-debug-integration",),
     "Admission, capture and CLI selection: the complete Debug recovery matrix"),
    (("src/store.zig", "src/store/*", "!src/store/wire/*"), ("dispatch-debug-integration",), ("dispatch-debug-integration",),
     "Store SQL owners: Debug failure provenance through SQLite"),
    (DISPATCH_RETENTION_INPUTS,
     ("dispatch-retention-integration",), (), "Failed provider response evidence and its persisted retry"),
    (("tests/integration/check.sh",), ("check-full",), ("check-full",),
     "Shared process inventory: native cases once, scheduling modes checked by driver tests"),
    (("tests/integration/login_signal_integration.py", "build.zig"), ("login-signal-integration",), (),
     "Linux-only native login signal loader witness"),
    (("tests/integration/current_facts_integration.py", "build.zig"),
     ("current-facts-integration",), ("current-facts-integration",), "Current producer/consumer oracle"),
    (("tests/integration/server_delivery_integration.py", "build.zig"),
     ("server-delivery-integration",), ("server-delivery-integration",), "Real reply inactivity and Host drain"),
    (("tests/integration/canonical_failure_integration.py", "build.zig"),
     ("canonical-failure-integration",), ("canonical-failure-integration",), "Canonical failure caller oracle"),
    (BOOTSTRAP_INPUTS,
     ("check-full", "admission-debug-integration", "test-full"),
     ("check-full", "admission-debug-integration", "test-full"),
     "Build, dependency or bootstrap inputs"),
    (("build.zig", "build.zig.zon", "install.sh", "src/fetch_dependencies.sh", "src/build_transport*.sh", ".agents/setup",
            ".github/actions/setup/action.yml"),
     ("transport-h2-integration", "codex-h2-integration"),
     ("transport-h2-integration", "codex-h2-integration"), "Transport build and managed TLS/H2 bootstrap"),
    (("release/publish.sh",), ("host-status-integration",), ("host-status-integration",),
     "Installer report reads the selected Store from the CLI's defaults JSON"),
    (("src/tool_digest_generator.zig", "src/tool_digests_generated.zig"), ("test-logic",), ("test-logic",),
     "Tool digest generator and its table: the logic root checks the digests"),
)

RULES += ((('src/host_reply.zig', 'src/command_reply.zig', 'src/command_spec.zig',
            'src/store/domain/command.zig', 'src/session_skills.zig'),
           ('request-wait-integration', 'skills-integration'), (),
           'Message input identity and skill binding remain valid through admission and recovery'),)

RULES += ((("src/InputCapture.zig", "src/client.zig", "src/mutation_answer.zig", "src/cli_args.zig", "src/cli_grammar.zig"),
           ("test-native", "cli-image-integration", "human-cli-integration", "request-wait-integration", "read-image-integration",
            "session-list-integration", "dispatch-integration", "codex-integration"),
           ("test-native", "cli-image-integration", "human-cli-integration", "request-wait-integration", "read-image-integration",
            "session-list-integration", "dispatch-integration", "codex-integration"),
           "Ordered message capture, recovery and provider delivery invariants"),)

LIVE_MYSQL_DIALECT_TARGETS = frozenset({"test", "test-store", "check", "check-full"})

STORE_LIVE_MYSQL_PATHS = ("src/store.zig", "src/store/*", "!src/store/wire/tls.zig",
                          "tests/integration/mysql_server.py", "tests/integration/live_engines.py", "tests/ci/live_engine_step.py")

LIVE_RULES = (
    (("src/host_settings.zig", "src/host_start.zig", "src/server_mcp_settings.zig", "src/mysql_url.zig", "tests/integration/settings*", "tests/integration/mysql_launch_admin.zig", "tests/integration/attached_creation_cases.py"),
     ("test", "settings-integration"), ("settings-integration",),
     "The settings-document Host opens a live MySQL Store on Linux; macOS skips the live server",
     frozenset({"settings-integration", "check", "check-full"})),
    (("src/store/wire/mysql.zig", "src/store/wire/mysql_connection.zig", "src/store/wire/tls.zig", "tests/integration/mysql_wire*",
            "tests/integration/mysql_server.py", "build.zig"),
     ("test-logic", "mysql-wire-integration"), ("test-logic",),
     "MySQL wire client: replayed exchanges and a real MySQL 8.4 server (Docker, Linux only)",
     frozenset({"mysql-wire-integration"})),
    (STORE_LIVE_MYSQL_PATHS,
     ("test-store",), (),
     "The Store's live MySQL dialect check drives MySQL 8.4 through the wire client; macOS skips it",
     LIVE_MYSQL_DIALECT_TARGETS),
)
RULES += tuple(rule[:4] for rule in LIVE_RULES)
RULES += ((("src/store.zig", "src/store/*", "!src/store/wire/*", "src/server_execution.zig", "src/server_execution_slots.zig", "src/execution_turn.zig",
            "src/model_adapter.zig", "tests/integration/store_rounds_cases.py"),
           ("settings-integration",), (),
           "The Store's MySQL round trips per model operation and while idle stay within their budget"),)

BUILD_HUB = "build.zig"
SETUP_PARTS = ".github/actions/setup/*/action.yml"
FIXTURE_TABLE = "build/fixtures.zig"
FIXTURE_ROW = re.compile(r'^ *\.\{ \.step = "([a-z0-9-]+)",.*\},\n', re.M)


def fixture_rows(before, after):
    before, after = before or "", after or ""
    if FIXTURE_ROW.sub("", before) != FIXTURE_ROW.sub("", after):
        return None
    rows = {match[1]: match[0] for match in FIXTURE_ROW.finditer(before)}
    return {match[1] for match in FIXTURE_ROW.finditer(after) if rows.get(match[1]) != match[0]}


VAXIS_CLIPBOARD_TARGETS = ("test-native", "test-vaxis-clipboard", "human-cli-integration", "terminal-restoration-integration")

BUILD_MODULES = {
    "build/product.zig": BUILD_HUB,
    "build/ci.zig": BUILD_HUB,
    "build/store_sources.zig": BUILD_HUB,
    "build/screen.zig": ("check-full", "skills-integration", "upgrade-integration"),
    "build/unit.zig": ("test", "test-full", "test-logic", "test-http", "mysql-wire-integration"),
    FIXTURE_TABLE: tuple(sorted(step for step, owner in build_files.steps().items() if owner == FIXTURE_TABLE)),
    "build/cross.zig": (),
    "build/link_table.zig": BUILD_HUB,
    "build/darwin.zig": ("test", "host-launch-integration"),
    "build/deep_modules.zig": ("deep-modules", "deep-modules-test"),
    "build/vaxis_clipboard.zig": VAXIS_CLIPBOARD_TARGETS,
    ".github/actions/setup/caches/action.yml": ("test-logic",),
    ".github/actions/setup/caches/save-keys.cjs": ("test-logic",),
    ".github/actions/setup/screen-cache/action.yml": ("terminal-restoration-integration",),
    ".github/actions/setup/transport-cache/action.yml": ("codex-h2-integration",),
    ".github/actions/setup/fixtures/action.yml":
        ("dispatch-integration", "ts-client", "upgrade-integration"),
}
RULES += tuple(((module,), targets, tuple(target for target in targets if target not in LINUX_ONLY),
                "Build module: the targets it defines or builds for")
               for module, targets in BUILD_MODULES.items() if targets != BUILD_HUB)
UNIT_HARNESS = ("tests/ci/query_growth.py", "tests/ci/query_growth.txt",
                "tests/ci/unit_test_runner.py", "tests/ci/store_shards.py", "tests/ci/unit_test_metadata.py",
                "tests/ci/unit_test_names.py")
RULES += ((UNIT_HARNESS, ("test-native", "test-store"), ("test-native", "test-store"),
           "Unit harness: the generated test runner and shard launcher of the sharded unit roots"),)
UNREAD_SCHEMA = "tests/ci/unread_schema.py"
RULES += (((UNREAD_SCHEMA,), ("test-store",), ("test-store",),
           "Unread schema check: test-store runs it over the shipped rui and the Store test binary"),)
STORE_MYSQL_TIMES = "tests/ci/unit_store_mysql_times.json"
RULES += (((STORE_MYSQL_TIMES,), ("test-store",), (),
           "Live MySQL Store shard timing profile"),)
RULES += ((("tests/ci/vaxis_test_owners.json", "tests/ci/verify_vaxis_test_owners.py"),
           VAXIS_CLIPBOARD_TARGETS, VAXIS_CLIPBOARD_TARGETS,
           "Pinned Vaxis invariant owners: verify the external source and reader tests"),)


DEEP_MODULES = ("src/*", "build.zig", "build.zig.zon", "build/deep_modules.zig", "tests/ci/deep_modules/*",
                "tests/ci/deep_modules.allow")
DEEP_MODULES_TEST = ("build/deep_modules.zig", "tests/ci/deep_modules/*")
TRUSTED_MAIN = "tests/ci/trusted_main.py"
DEEP_MODULES_ALLOWANCE_INPUTS = (TRUSTED_MAIN, "tests/ci/deep_modules.allow", "tests/ci/deep_modules_allowance.py",
                                 "tests/ci/test_deep_modules_allowance.py")
LOOP_DEBT_INPUTS = (TRUSTED_MAIN, "src/*.zig", "tests/ci/loop_debt.py", "tests/ci/test_loop_debt.py")
COMMENT_LINT_INPUTS = (TRUSTED_MAIN, "tests/ci/comments.py", "tests/ci/comment_rule.py", "tests/ci/comment_lex.py",
                       "tests/ci/comments.allow", "tests/ci/test_comments.py", "tests/ci/test_comment_rule.py",
                       "tests/ci/test_comment_lex.py")

CHECK_COVERS = {
    "test", "test-native", "test-store", "test-http", "admission-integration", "dispatch-integration",
    "dispatch-retention-integration",
    "read-image-integration", "bash-owner-integration", "bash-lifecycle-integration", "bash-recovery-integration",
    "bash-integration", "bash-environment-integration", "codex-integration", "control-integration",
    "host-status-integration", "host-launch-integration", "host-stop-integration",
    "descriptor-capacity-integration", "request-wait-integration", "pause-socket-test",
    "activity-integration", "preference-policy-integration", "session-list-integration",
    "peer-integration", "conversation-page-integration", "history-import-integration",
    "host-allocator-integration", "host-process-test", "human-cli-integration",
    "canonical-failure-integration",
    "terminal-restoration-integration",
}



TYPECHECK_INPUTS = ("*.zig", "*.zon", "*.c", "*.h", "src/*.patch", "src/*.sh", ".github/actions/setup/action.yml")


CLIENT_LOCALITY_INPUTS = (TRUSTED_MAIN, "src/*.zig", "clients/ts/src/*", "tests/ci/client_locality.py",
                          "tests/ci/test_client_locality.py", "tests/ci/caller_errors.py", "tests/ci/host_settings_locality.py",
                          "tests/ci/select_tests.py", "tests/ci/import_architecture.py")


SRC_ZIG = ("src/*.zig",)
STORE_FORMAT_SOURCES = (*SRC_ZIG, "src/*.sql")
CI_CODE_INPUTS = ("tests/ci/*", ".github/*")
BUILD_INPUTS = (*CI_CODE_INPUTS, "build.zig", "build.zig.zon", "build/*")
RELEASE_INPUTS = (*CI_CODE_INPUTS, "release/*", "install.sh", "src/download_policy.zig",
                  "tests/integration/os_semantics.py")
HOST_PROCESS_INPUTS = ("tests/integration/host_process.py", "tests/integration/live_engines.py",
                       "tests/integration/network_variables.py", "tests/integration/os_semantics.py",
                       "tests/integration/pause_client.py")
HOST_FIXTURE_INPUTS = (*BUILD_INPUTS, "openapi.json", "release/platforms.json", "src/http/http.zig",
                       "src/store/migrations.zig", *HOST_PROCESS_INPUTS)
MODEL_FIXTURE_INPUTS = (*HOST_FIXTURE_INPUTS, "tests/integration/control_fixture.py",
                        "tests/integration/fixture_socket.py", "tests/integration/h2_fixture.py",
                        "tests/integration/model_fixture.py", "tests/integration/product_defaults.py",
                        "src/action_receipt.zig", "src/built_in_tool.zig", "src/model_catalog*.zig",
                        "src/model_instructions*", "src/product_defaults.zig")
VERIFY_RUI_INPUTS = (*MODEL_FIXTURE_INPUTS, ".claude/skills/*",
                     *(f"tests/integration/{name}.py" for name in (
                         "bash_fixture", "codex_fixture", "codex_integration", "peer_integration",
                         "session_list_fixture", "terminal_leader", "terminal_process", "terminal_screen",
                         "upgrade_fixture")),
                     "src/overview_view.zig", "src/serve_grammar.zig", "src/store/rsql_table.zig",
                     "src/codecs/fixtures/image-input/*")

HARNESS_BENCH_ROOT = "harness-bench/"
LOADGEN_ROOT = HARNESS_BENCH_ROOT + "loadgen/"
MIXED_WORKLOAD_IMPORTS = tuple(f"{HARNESS_BENCH_ROOT}bench/{name}.py" for name in ("__init__", "ledger", "plan"))


class Policy(NamedTuple):
    inputs: tuple[str, ...]
    ci: tuple[str, ...] = ()
    local: tuple[str, ...] = ()


POLICY = (
    Policy(CI_CODE_INPUTS, ci=(
        "test_astra_review", "test_caller_errors.TrustedPending", "test_comments", "test_conflict_alert",
        "test_deep_modules_allowance", "test_docs_only", "test_flake_sources.FlakeSourcesTest",
        "test_fresh_candidate", "test_historical_upgrade_artifact", "test_release_under_test",
        "test_screens_cleanup", "test_sparse_checkouts", "test_typescript_policy")),
    Policy(BUILD_INPUTS, ci=(
        "test_build_artifact", "test_carry_results", "test_ci_plan", "test_coverage", "test_pr_shape",
        "test_promote_native_partitions", "test_promotion", "test_rsql_collector_fingerprint")),
    Policy((*BUILD_INPUTS, *HOST_PROCESS_INPUTS), ci=(
        "test_quarantine.ListedTest", "test_quarantine.RunSelectedTest",
        "test_selection.AssertedTextSelectionTest", "test_selection.BinarySourceSelectionTest",
        "test_selection.RuleMatchTest")),
    Policy((*CI_CODE_INPUTS, "src/build_*"), ci=("test_build_transport",)),
    Policy((*BUILD_INPUTS, "release/*", "openapi.json", "tests/formal/check.py"), ci=("test_admission",)),
    Policy((*BUILD_INPUTS, ".claude/*"), ci=("test_agent_hooks",)),
    Policy((*BUILD_INPUTS, "tests/integration/check.sh", "src/unit_test_partition.zig"), ci=(
        "test_unit_roots",)),
    Policy(RELEASE_INPUTS, ci=("test_release.PlanTest", "test_release_publication")),
    Policy((*RELEASE_INPUTS, *HOST_FIXTURE_INPUTS, "src/platform.zig", "src/store_path.zig",
            "tests/integration/installer_integration.py"), ci=("test_installer_boundary",)),
    Policy(HOST_FIXTURE_INPUTS, ci=(
        "test_case_deadline", "test_policy_suite", "test_prepush", "test_prepush_red",
        "test_stop_at_first_failure")),
    Policy((*HOST_FIXTURE_INPUTS, "tests/integration/check.sh", "src/unit_test_partition.zig"), ci=(
        "test_store_shards.LauncherTest", "test_unit_reach")),
    Policy((*HOST_FIXTURE_INPUTS, ".agents/*", "tests/integration/requirements.txt"), ci=(
        "test_fixture_user",)),
    Policy(MODEL_FIXTURE_INPUTS, ci=("test_control_fixture",)),
    Policy((*MODEL_FIXTURE_INPUTS, "harness-bench/loadgen/*"), ci=("test_loop_cost",)),
    Policy(VERIFY_RUI_INPUTS, ci=(
        "test_verify_rui", "test_verify_rui_build_here", "test_verify_rui_host_serve",
        "test_verify_rui_seed_fixture", "test_verify_rui_shots")),
    Policy((*CI_CODE_INPUTS, "build.zig", "tests/integration/check.sh", *HOST_PROCESS_INPUTS,
            "tests/integration/requirements.txt", "openapi.json"), ci=("test_selection.FullCheckPartitionTest",)),
    Policy(CLIENT_LOCALITY_INPUTS, ci=("test_client_locality",), local=("test_client_locality",)),
    Policy(("tests/formal/*", "tests/ci/test_formal_models.py", "tests/ci/formal_evidence.py"), ci=(
        "test_formal_models",)),
    Policy((*CI_CODE_INPUTS, "src/store*"), ci=("test_store_engine_boundary",)),
    Policy((TRUSTED_MAIN,), local=(
        "test_caller_errors", "test_flake_sources", "test_comments", "test_unit_reach", "test_schema_rules",
        "test_store_schema_version")),
    Policy(ACCEPTANCE_INPUTS, local=("native_acceptance_test",)),
    Policy(DEEP_MODULES_ALLOWANCE_INPUTS, local=("test_deep_modules_allowance",)),
    Policy(LOOP_DEBT_INPUTS, local=("test_loop_debt",)),
    Policy((".claude/skills/verify-rui/scripts/frames.json", ".claude/skills/verify-rui/features/*.md"), local=(
        "test_verify_rui_map",)),
    Policy((".claude/skills/verify-*.md", "src/*", "tests/formal/*"), local=("test_skill_names",)),
    Policy(("tests/integration/settings_fixture.py",), local=("test_settings_fixture",)),
    Policy(MIXED_WORKLOAD_IMPORTS, local=("test_mixed_workload",)),
    Policy(("tests/integration/previous_release_upgrade.py", "tests/integration/host_serve_dialect.py"), local=(
        "test_previous_release_upgrade",)),
    Policy(("tests/integration/upgrade_integration.py",), local=("test_upgrade_fixture",)),
    Policy(("src/*.zig", "tests/*.zig"), local=("test_import_architecture",)),
    Policy(("src/*.zig", "tests/*.zig", "tests/integration/*.py", "tests/ci/test_*.py", "tests/ci/*_test.py"), local=(
        "test_flake_sources.SleepOrderingTest.test_tree_matches_the_shrink_only_allowlist",)),
    Policy(PLATFORM_SCANNED, local=("test_platform_boundary",)),
    Policy(("src/*.zig", "tests/*.zig", "tests/integration/*.py", "tests/integration/*.sh"), local=(
        "test_fixture_literals",)),
    Policy(("src/TestObservation.zig", "tests/integration/host_process.py"), local=(
        "test_harness_contracts.ObservationCodecTest",)),
    Policy(("src/store/*.zig", "src/store.zig"), local=(
        "test_store_engine_boundary", "test_store_conformance")),
    Policy(("tests/ci/caller_errors.py", "tests/ci/import_architecture.py"), local=(
        "test_store_engine_boundary",)),
    Policy(STORE_FORMAT_SOURCES, local=(
        "test_store_engine_boundary.FormatWriteTest.test_format_writers_match_the_shrink_only_ratchet",)),
    Policy(SRC_ZIG, local=(
        "test_provider_locality", "test_content_owner", "test_key_reads", "test_display_locality",
        "test_store_engine_boundary.BaselineReferenceTest.test_baseline_references_match_the_shrink_only_ratchet",
        "test_host_start_locality", "test_harness_contracts.TemporaryDirectoryTest")),
    Policy(("src/*.zig", "build.zig", "build/*.zig", "tests/ci/build_files.py", "tests/ci/select_tests.py"), local=(
        "test_prepush.PrepushTest.test_full_runs_a_live_need_only_through_its_own_root_and_skips_every_other",
        "test_selection.GraphSelectionTest")),
    Policy(("tests/ci/*.py",), local=(
        "test_selection.SelectionTest.test_ci_test_methods_cannot_silently_replace_another_check",)),
    Policy(("tests/ci/*.py", "tests/integration/*.py", ".claude/skills/verify-rui/scripts/verify-rui"), local=(
        "test_selection.SelectionTest.test_each_policy_self_check_is_selected_by_every_module_it_imports",)),
    Policy(("tests/integration/*.py", "tests/integration/*.sh"), local=(
        "test_store_schema_fixtures", "test_harness_contracts.ChildInputTest.test_no_fixture_closes_a_child_stdin_itself",)),
    Policy(("tests/integration/*.py", "tests/integration/*.sh", "tests/qualification/*.py", "research/*.py",
            "build.zig", "build/*.zig"), local=(
        "test_harness_contracts.FixtureImportTest.test_no_fixture_module_imports_another",)),
    Policy(("tests/integration/*.py", "tests/integration/*.sh",
            "tests/qualification/direct-pty/*.py", "tests/qualification/direct-pty/*.sh"), local=(
        "test_harness_contracts.FixtureEntryTest.test_every_fixture_entry_refuses_root_before_it_starts",)),
    Policy(SCHEMA_SOURCES, local=("test_store_schema_fixtures",)),
    Policy(("build.zig.zon", "src/http/http.zig", "tests/integration/*.py",
            "tests/integration/*.sh", "tests/qualification/*.py", "tests/qualification/*.sh"), local=(
        "test_transport_version_fixtures",)),
    Policy((*SCHEMA_SOURCES, "src/store/migration_baseline.sqlite.sql",
            "src/store/migration_baseline.mysql.sql", "src/store/migration_baseline_rows.sql"), local=(
        "test_store_schema_version",)),
    Policy(("src/store/schema.zig", "tests/ci/schema_rules.py", "tests/ci/test_schema_rules.py"), local=(
        "test_schema_rules",)),
    Policy(("tests/ci/prepush.py",), local=(
        "test_prepush_red", "test_caller_errors.CallerErrors.test_gate_is_explicitly_wired_in_local_feedback",
        "test_selection.SelectionTest.test_prepush_leaves_server_targets_to_ci")),
)


def policy_inputs(unit):
    return tuple(path for rule in POLICY
                 if unit in rule.ci or any(name == unit or name.startswith(unit + ".") or unit.startswith(name + ".")
                                           for name in rule.local)
                 for path in rule.inputs)


POLICY_SELF_CHECKS = {unit: policy_inputs(unit) for rule in POLICY for unit in rule.ci}


def policy_tests(paths):
    focused = {}
    for path in paths:
        if path.startswith("tests/ci/") and path.endswith(".py"):
            name = Path(path).name
            test = name if name.startswith("test_") else f"test_{name}"
            if (ROOT / "tests/ci" / test).is_file():
                focused.setdefault(test, set()).add("*")
    for rule in POLICY:
        if rule.local and any(matches(path, rule.inputs) for path in paths):
            for unit in rule.local:
                module, _, test = unit.partition(".")
                focused.setdefault(f"{module}.py", set()).add(test or "*")
    return focused


@cache
def unit_source(unit):
    module, _, name = unit.partition(".")
    path = ROOT / "tests/ci" / f"{module}.py"
    source = path.read_text(encoding="utf-8") if path.is_file() else ""
    if not name:
        return source
    return "\n".join(ast.get_source_segment(source, node) for node in ast.parse(source).body
                     if not isinstance(node, ast.ClassDef) or node.name == name
                     or not any(getattr(member, "name", "").startswith("test_") for member in node.body))


def unchanged_self_checks(paths):
    return [unit for unit, inputs in POLICY_SELF_CHECKS.items()
            if not any(matches(path, inputs) or path in unit_source(unit) for path in paths)]


SCREEN_TARGETS = frozenset({"check", "check-full", "terminal-restoration-integration", "canonical-failure-integration",
                            "host-launch-integration", "upgrade-integration", "human-cli-integration", "overview-integration",
                            "read-image-integration", "settings-integration",
                            "skills-integration", "bash-recovery-integration", "renderer-contracts-selftest",
                            "direct-pty", "direct-pty-controls", "input-equivalence", "screen-emulator",
                            "peer-integration", "codex-h2-integration"})


def setup_requirements(targets, *, compile_only=False):
    screen = bool(SCREEN_TARGETS.intersection(targets))
    if compile_only:
        return {"mcp_sdk": False, "node": False, "python": False, "screen": screen, "tmux": False}
    mcp_sdk = bool({"settings-integration", "check", "check-full"}.intersection(targets))
    return {"mcp_sdk": mcp_sdk, "node": mcp_sdk or "ts-client" in targets, "python": bool(targets), "screen": screen, "tmux": "upgrade-integration" in targets}


ISOLATED_EXECUTION_TARGETS = {"check", "check-full", "admission-debug-integration", "test-full",
                              "host-launch-integration", "server-delivery-integration",
                              "transport-h2-integration", "codex-h2-integration", "upgrade-integration"}


TIMED_HOST_TARGETS = ("skills-integration",)


class ExecutionBatch(NamedTuple):
    args: list[str]
    process_phase: str | None = None


def execution_groups(batches, *, overlap_darwin_execution=False):
    if not overlap_darwin_execution or len(batches) < 2 or batches[1][0] in ISOLATED_EXECUTION_TARGETS:
        return [(ExecutionBatch(batch),) for batch in batches]
    processes, shared, *remaining = batches
    timed = [target for target in shared if target in TIMED_HOST_TARGETS]
    shared = [target for target in shared if target not in TIMED_HOST_TARGETS]
    initial = (ExecutionBatch([processes[0], *shared, *processes[1:]], "batch"),
               *(ExecutionBatch([target]) for target in timed),
               ExecutionBatch(processes, "exclusive"))
    return [initial, *((ExecutionBatch(batch),) for batch in remaining)]


def execution_batches(targets, check_part="all", *, parallel_clock_witnesses=False, execution_processes_only=False):
    if check_part != "all" and "check-full" not in targets:
        raise ValueError("A full-check part requires check-full in the selection")
    if check_part == "both":
        return [*execution_batches(targets, "execution", parallel_clock_witnesses=parallel_clock_witnesses,
                                   execution_processes_only=execution_processes_only),
                ["check-full", "-Dcheck-part=callers"]]
    if check_part in {"units", "processes"}:
        if targets != ["check-full"]:
            raise ValueError("An isolated execution part requires only check-full")
        return [["check-full", "-Dcheck-part=execution", f"-Dfull-execution={check_part}"]]
    if check_part == "execution":
        full = ["check-full", "-Dcheck-part=execution"]
        if execution_processes_only:
            full.append("-Dfull-execution=processes")
        return [full,
                *execution_batches([target for target in targets if target != "check-full"],
                                   parallel_clock_witnesses=parallel_clock_witnesses)]
    if check_part not in {"all", "callers"}:
        raise ValueError(f"Unknown full-check part: {check_part}")
    shared = [target for target in targets if target not in ISOLATED_EXECUTION_TARGETS]
    batches = ([shared] if shared else []) + [
        [target, "-Dcheck-part=callers"] if target == "check-full" and check_part == "callers" else [target]
        for target in targets if target in ISOLATED_EXECUTION_TARGETS
    ]
    if parallel_clock_witnesses:
        clocks = (["server-delivery-integration"], ["test-full"])
        if all(witness in batches for witness in clocks):
            first, second = sorted(batches.index(witness) for witness in clocks)
            batches[first].extend(batches.pop(second))
    return batches


def matches(path, patterns):
    included = any(fnmatch.fnmatchcase(path, pattern) for pattern in patterns if not pattern.startswith("!"))
    return included and not any(fnmatch.fnmatchcase(path, pattern[1:]) for pattern in patterns if pattern.startswith("!"))


def mysql_provisioning(targets, part, platform, mysql_suites):
    targets = set(targets)
    linux = platform == "linux"
    dialect = linux and bool(
        targets & (LIVE_MYSQL_DIALECT_TARGETS - {"check-full"})
        or "check-full" in targets and part != "callers")
    return {"live_mysql": linux and (dialect or bool(targets & mysql_suites)),
            "mysql_dialect": dialect}


def live_mysql_suites(targets, mysql_suites):
    targets = set(targets)
    selected = targets | (CHECK_COVERS if "check-full" in targets else set())
    suites = selected & set(mysql_suites)
    return suites


def covers(target, targets) -> bool:
    broader = {"test": {"test-native", "test-store"},
               "check": CHECK_COVERS | {"rsql-table", "deep-modules"},
               "check-full": CHECK_COVERS | {"check"}, **FIXTURE_COVERS}
    return target in targets or any(target in broader.get(selected, ()) for selected in targets)


def normalize(targets: set) -> set:
    checks = set(targets)
    if {"test-native", "test-store"} <= checks:
        checks.add("test")
    covered = {case for cases in FIXTURE_COVERS.values() for case in cases if covers(case, checks)}
    if CHECK_COVERS - UNIT_ROOTS.keys() - {"test"} <= checks | covered:
        checks.add("check")
    if "check-full" in checks:
        checks.discard("check")
    return {target for target in checks if not covers(target, checks - {target})}


WHOLE_SUITE_GATES = frozenset({"check", "check-full", "test", "test-full"})

CI_RUNNABLE = frozenset(PR_UNIT_ROOTS | CHECK_COVERS | {covered for cases in FIXTURE_COVERS.values() for covered in cases}
                        | set(FIXTURE_COVERS) | {"test-vaxis-clipboard"})
STORE_PATHS = ("src/store.zig", "src/store/*", STORE_MYSQL_TIMES, UNREAD_SCHEMA, *UNIT_HARNESS)


PR_OWN_FILE_TARGETS = frozenset({"mysql-wire-integration", "dispatch-retention-integration"})
PR_SELECTED_TARGETS = frozenset({"deep-modules", "deep-modules-test", "test-vaxis-clipboard", "test-build-translator"})
PROMOTION_CORE_TARGETS = frozenset({"check-full", "test-logic", "admission-debug-integration"})
PROMOTION_EXTRA_TARGETS = frozenset({"deep-modules", "mysql-wire-integration"})
PR_NEVER_TARGETS = PROMOTION_EXTRA_TARGETS - PR_OWN_FILE_TARGETS - PR_SELECTED_TARGETS


def touches_own_files(target, paths):
    return any(matches(path, own_patterns(target)) for path in paths)


BROAD_HELPER_IMPORTERS = 30


def shared_helper_importers(paths, graph):
    helpers = []
    for path in paths:
        if path.startswith(I) and path.endswith(".py"):
            reached = {target for target in graph.targets(path) or () if target in FIXTURES}
            if not reached and path in graph.missing:
                reached = {target for target in FIXTURES if graph.reached.get(target, set()) & graph.missing[path]}
            helpers.append(reached)
    union = set().union(*helpers)
    if not union or len(union) >= BROAD_HELPER_IMPORTERS:
        return set()
    return union - PR_OWN_FILE_TARGETS


def fast_tier(targets, paths, bootstrap_only=False, linked=frozenset(), unclassified=False, importers=frozenset(),
              needs=(), reach=None):
    targets = set(targets)
    fast = targets & PR_UNIT_ROOTS
    if targets & WHOLE_SUITE_GATES:
        fast |= {"test-logic"} if bootstrap_only else {"test-native", "test-logic"}
    if not any(matches(path, STORE_PATHS) for path in paths):
        fast.discard("test-store")
    fast |= set(linked) & PR_UNIT_ROOTS
    if unclassified:
        fast = set(PR_UNIT_ROOTS)
    fast |= {target for target in (targets & (FIXTURES.keys() | PR_OWN_FILE_TARGETS)) - PR_UNIT_ROOTS
             if touches_own_files(target, paths)}
    fast |= targets & PR_SELECTED_TARGETS
    fast |= set(importers) - PR_UNIT_ROOTS
    if needs:
        fast |= fixture_reach.cover([need - PR_UNIT_ROOTS for need in needs], fast, reach)
    for broad, covered in FIXTURE_COVERS.items():
        if broad in fast:
            fast -= covered
    return sorted(fast)


def changed_dependencies(before, after):
    old, new = dependency_entries(before), dependency_entries(after)
    if old is None or new is None:
        return None
    return sorted(name for name in old.keys() | new.keys() if old.get(name) != new.get(name))


def package_targets(packages, graph, available):
    targets = set()
    for package in packages:
        linked = {target for target, names in graph.links.items() if package in names}
        if not linked:
            return None
        targets |= linked
    return targets & available


def documentation(path):
    return path.endswith(".md") or path.startswith(("docs/", "research/"))


def deep_modules_input(path):
    return not documentation(path) and any(fnmatch.fnmatchcase(path, pattern) for pattern in DEEP_MODULES)


TOOLING_PATHS = (".agents/*", ".claude/*", ".gitignore", ".gitattributes")


def tooling(path):
    return matches(path, TOOLING_PATHS) and not matches(path, BOOTSTRAP_INPUTS)


def ci_policy(path):
    return (path.startswith((".github/", "tests/ci/", "tests/formal/")) and path != ".github/actions/setup/action.yml"
            or path == "tests/integration/previous_release_upgrade.py")


DIAGNOSTIC_INTEGRATIONS = (
    "tests/integration/background_action_integration.py", "tests/integration/codex_live.py",
    "tests/integration/host_serve_dialect.py", "tests/integration/message_observation_resources.py",
    "tests/integration/proc_sample.py", "tests/integration/saved_request_resources.py",
    "tests/integration/session_list_release_probe.c", "tests/integration/session_list_release_proof.py",
)


QUALIFICATION_ROOT = "tests/qualification/"


def select(paths, phase, available, graph=None, contents=None, fixture_literals=None, reach=None):
    graph = graph or tree_graph()
    changed = list(paths)
    build_paths = [BUILD_HUB if BUILD_MODULES.get(path) == BUILD_HUB else path for path in paths]
    paths = list(dict.fromkeys([*build_paths, *(path for path in paths if path in graph.cores)]))
    contents = contents or {}
    rows = fixture_rows(*contents[FIXTURE_TABLE]) if FIXTURE_TABLE in paths and FIXTURE_TABLE in contents else None
    content_changed = {rule for rule, (patterns, changed) in CONTENT_RULES.items()
                       if any(matches(path, patterns) and (path not in contents or changed(path, *contents[path]))
                              for path in paths)}
    targets, native_targets, reasons = set(), set(), set()
    if BUILD_HUB in paths:
        targets.add("test-build-translator")
        native_targets.add("test-build-translator")
        reasons.add("C translation: verify the build-host backend and preserve the bindings target")
    live_targets, live_reasons = set(), set()
    unclassified = False
    live_needs = set()
    manual_checks = set()
    linux_memory_checks = False
    for path in paths:
        if path == FIXTURE_TABLE and rows is not None:
            continue
        reached = graph.targets(path)
        shortcut = False
        if documentation(path):
            reasons.add("Documentation: references and diff whitespace, no runtime change")
            shortcut = True
        if deep_modules_input(path):
            targets.add("deep-modules")
            reasons.add("Module architecture: the deep-modules lint reads the production sources (tests/ci/deep_modules)")
        if any(fnmatch.fnmatchcase(path, pattern) for pattern in DEEP_MODULES_TEST):
            targets.add("deep-modules-test")
            reasons.add("deep-modules tool: its own tests (tests/ci/deep_modules)")
        if ci_policy(path):
            reasons.add("CI policy: the policy job runs selector and workflow checks")
            shortcut = True
        if tooling(path):
            reasons.add("Agent and repository tooling: no unit root or fixture runs it")
            shortcut = True
        if path in DIAGNOSTIC_INTEGRATIONS:
            reasons.add("Diagnostic integration script no fixture owns: run by hand, no CI target")
            shortcut = True
        if matches(path, EXTRA_OWN_FILES["host-memory"]):
            linux_memory_checks = True
            reasons.add("Host memory gate input: the bench the memory gate runs (host_memory.py, busy Host fixtures, loop_cost.py, its plan writer and reducer, harness-bench/loadgen)")
        if path.startswith(HARNESS_BENCH_ROOT):
            reasons.add("Benchmark harness: the loadgen policy check runs its Go and Python tests")
            shortcut = True
        matched = shortcut
        for patterns, checks, native_checks, reason in RULES:
            if matches(path, patterns):
                targets.update(checks)
                native_targets.update(native_checks)
                reasons.add(reason)
                matched = True
        for patterns, checks, _, reason, served_by in LIVE_RULES:
            if matches(path, patterns):
                live_targets.update(set(checks) & served_by)
                live_reasons.add((reason, served_by))
                live_needs.update((root, reason) for root in set(checks) & served_by)
        if path in graph.live_conformance and path not in graph.reached["test-store"]:
            targets.add("test")
            native_targets.add("test")
            live_targets.add("test")
            live_needs.add((None, "Native Store conformance tests require live MySQL"))
            live_reasons.add(("Native Store conformance tests require live MySQL", LIVE_MYSQL_DIALECT_TARGETS))
            reasons.add("Native Store conformance tests require live MySQL")
            matched = True
        if shortcut:
            continue
        if reached:
            targets.update(reached)
            native_targets.update(reached - LINUX_ONLY)
            reasons.add("Import graph: the unit roots and fixtures that reach the changed file")
            matched = True
        if path.startswith(QUALIFICATION_ROOT):
            if path.endswith((".py", ".c", ".sh", ".zig", ".patch")):
                targets.add("test-logic")
                linux_memory_checks |= path.startswith("tests/qualification/linux-memory/")
                manual_checks.add(f"{path}: syntax/compilation and reviewer-selected affected diagnostic when measurement claims change")
                reasons.add("Qualification executable: cheap checks do not qualify its measurement claims")
            continue
        if not matched and path.startswith("tests/integration/") and Path(path).stem.replace("_", "-") in available:
            candidate = Path(path).stem.replace("_", "-")
            targets.add(candidate)
            native_targets.add(candidate)
            reasons.add("Maintained integration target named after its file")
            matched = True
        if not matched:
            unclassified = True
            targets.add("check")
            native_targets.add("check")
            reasons.add("Source no import or rule reaches: full fallback" if path.startswith("src/")
                        else "Unclassified path: full PR set and the full check")
        if path in ("src/client.zig", "src/ResponseTiming.zig"):
            targets.add("test-full")
            native_targets.add("test-full")
    if rows:
        targets.update(rows)
        native_targets.update(rows - LINUX_ONLY)
        reasons.add("Fixture table: the fixtures whose rows changed")
    source_changes = [contents[path] for path in paths
                      if path.startswith("src/") and not matches(path, TEST_CODE) and path in contents]
    if source_changes:
        literals = tree_fixture_literals() if fixture_literals is None else fixture_literals
        texts = {text for strings in literals.values() for literal in strings if (text := fixture_text(literal))}
        sources = {source for change in source_changes for source in change if source}
        drawn = "\n".join(source_strings(source) for source in sources)
        present = {text for text in texts if text in drawn}
        if fixture_literals is None:
            present = tree_uncommon_texts(tuple(sorted(present)))
        asserted = {target for target, strings in literals.items()
                    if any(fixture_text(literal) in present for literal in strings)}
        if asserted:
            targets.update(asserted)
            native_targets.update(asserted - LINUX_ONLY)
            reasons.add("Asserted text: a fixture waits for text this file draws")
    linked = set()
    if DEPENDENCY_MANIFEST in changed:
        packages = changed_dependencies(*contents[DEPENDENCY_MANIFEST]) if DEPENDENCY_MANIFEST in contents else None
        linked = package_targets(packages, graph, available) if packages is not None else None
        if linked is not None:
            linked &= CI_RUNNABLE
        if linked is None:
            unclassified = True
            targets.add("check")
            native_targets.add("check")
            reasons.add("build.zig.zon: a changed package the link table does not know, or an unreadable manifest: full PR set")
        else:
            targets |= linked
            native_targets |= linked - LINUX_ONLY
            reasons.add("Dependency: the build targets that link a changed build.zig.zon package")
    unit_roots = targets & ({"test"} | UNIT_ROOTS.keys()) - FIXTURES.keys()
    mac_required = phase == "review" and any(mac_path(path) for path in paths)
    if mac_required:
        reasons.add("Mac-specific path: PR runs Mac Selected (tests/ci/platform_boundary.py)")
    upgrade_required = phase == "review" and (any(matches(path, UPGRADE_CHECK_PATHS) for path in paths)
                                              or "store_format" in content_changed)
    if upgrade_required:
        reasons.add("Upgrade, installer or Store-format path: PR runs the previous installed-release upgrade")
    if phase == "development":
        targets = ({"test-logic"} | unit_roots | live_targets |
                   ({"upgrade-integration"} if any(matches(path, UPGRADE_PATHS) for path in paths) else set()) |
                   ({"installer-integration"} if any(matches(path, INSTALLER_PATHS) for path in paths) else set())
                   if targets else set())
        native_targets = set()
    whole_suite_gates = sorted(targets & WHOLE_SUITE_GATES)
    bootstrap = [path for path in changed
                 if matches(BUILD_HUB if BUILD_MODULES.get(path) == BUILD_HUB else path, BOOTSTRAP_INPUTS)]
    product = [path for path in changed if path not in bootstrap]
    bootstrap_only = bool(whole_suite_gates and bootstrap) and not (
        product and select(product, phase, available, graph, contents, fixture_literals)["whole_suite_gates"])
    runnable = FIXTURES.keys() & available
    if reach is None:
        needs = []
    elif reach["fixtures"] is None:
        needs = [frozenset({fixture}) for fixture in runnable] if any(
            path.startswith("src/") and path.endswith(".zig") for path in paths) else []
    else:
        needs = [need & runnable for need in fixture_reach.needs(paths, contents, reach)]
    if any(needs):
        reasons.add("Fixture reach: at least one fixture that ran each function this change edits (tests/ci/fixture_reach.py)")
    fast_targets = fast_tier(targets, paths, bootstrap_only, linked or set(), unclassified,
                             shared_helper_importers(paths, graph), [need for need in needs if need], reach)
    targets |= set(fast_targets) & set().union(*needs)
    mysql_legs = mysql_leg_tests(changed, contents)
    migration_inputs = touches_mysql_migration(changed, contents)
    store_live_mysql = [path for path in changed
                        if matches(path, STORE_LIVE_MYSQL_PATHS) and not matches(path, TEST_CODE)
                        and (path not in contents or code_changed(*contents[path]))]
    mysql_migration = migration_inputs or bool(mysql_legs) or bool(store_live_mysql)
    if mysql_migration:
        fast_targets = sorted(set(fast_targets) | {"test-store"})
    if migration_inputs:
        reasons.add("Store migration step or migration input: the PR runs test-store against a live MySQL 8.4 migration check")
    if store_live_mysql:
        reasons.add("Store source: the PR runs the Store's live MySQL leg, so the plan tests read what MySQL 8.4 does "
                    "with the changed statements, schema and session settings")
    if mysql_legs:
        reasons.add("Test code with a MySQL leg (" + ", ".join(mysql_legs) + "): the PR runs it against live MySQL 8.4")
    mysql_tests = mysql_test_modules(changed, graph.store_test_importers) if mysql_migration else []
    targets = normalize(targets)
    native_targets = normalize(native_targets)
    mysql_suites = live_mysql_suites(targets, graph.live_mysql)
    targets.update(mysql_suites)
    if mysql_suites:
        reasons.add("Live MySQL fixtures also run in a MySQL-enabled Linux job")
    for reason, served_by in live_reasons:
        if not targets & served_by:
            raise ValueError(f"{reason!r} selected none of the targets that start its server: {sorted(served_by)}")
    cache_execution_checks = phase == "review" and (any(path in CACHE_POLICY or path in ACCEPTANCE_INPUTS for path in paths)
                                                    or "cache_policy" in content_changed)
    typecheck_macos = any(matches(path, TYPECHECK_INPUTS) or path in graph.compiled for path in paths)
    missing = (targets | native_targets) - available
    if missing:
        raise ValueError(f"Selected targets absent from the build: {sorted(missing)}")
    return {"phase": phase, "targets": sorted(targets), "fast_targets": fast_targets,
            "whole_suite_gates": whole_suite_gates,
            "mysql_suites": sorted(graph.live_mysql),
            "server_targets": sorted((targets & live_targets) | ({"test"} if "test" in targets and "test-store" in live_targets else set())),
            "live_needs": sorted(([root, reason] for root, reason in live_needs), key=lambda need: (need[0] or "", need[1])),
            "native_targets": sorted(native_targets), "native_required": bool(native_targets),
            "mac_required": mac_required, "upgrade_required": upgrade_required,
            "unit_compile_required": any(source in paths for source in SCHEMA_SOURCES),
            "compile_instead": ["install", *STATEMENT_TABLE_TARGETS] if changed == [STATEMENT_TABLE] else [],
            "mysql_migration": mysql_migration,
            "mysql_tests": mysql_tests,
            "retry": not strict(paths),
            "cache_execution_checks": cache_execution_checks,
            "typecheck_macos": typecheck_macos,
            "linux_memory_checks": linux_memory_checks, "manual_checks": sorted(manual_checks),
            "policy_skips": unchanged_self_checks({*changed, *paths}),
            "loadgen": any(path.startswith(HARNESS_BENCH_ROOT) and not path.endswith(".md") for path in changed),
            "reasons": sorted(reasons)}


def changed_paths(base, head):
    def commit(ref):
        return subprocess.check_output(
            ["git", "rev-parse", "--verify", "--end-of-options", f"{ref}^{{commit}}"],
            text=True, stderr=subprocess.PIPE).strip()
    head_commit, base_commit = commit(head), commit(base)
    raw = subprocess.check_output(["git", "diff", "--no-renames", "--name-only", "-z",
                                   base_commit, head_commit])
    return [p.decode("utf-8", "surrogateescape") for p in raw.split(b"\0") if p], base_commit


def revision_text(commit, path):
    data = trusted_main.blob(".", commit, path)
    if data is None:
        return None
    return data.decode("utf-8", "surrogateescape").replace("\r\n", "\n").replace("\r", "\n")


def calls_engine_fixture(source):
    if "forEachEngine" not in source:
        return False
    tokens = zig_tokens(source)
    return any(token in ("forEachEngine", "forEachEngineWith") and (i == 0 or tokens[i - 1] != "fn")
               and tokens[i + 1:i + 2] == ["("] for i, token in enumerate(tokens))


def has_mysql_leg(source):
    return calls_engine_fixture(source) or any(
        re.fullmatch(r"(?:\.\.?/)*(?:store/)?mysql_testing\.zig", path)
        for path in production_imports(source, tests=True))


MYSQL_ALWAYS = ("store.archive_tests.", "store.engine.Mysql.", "store.mysql_dialect_check.", "store.tests.round_budget.", "store.tests.session.")
STORE_TESTS = "src/store/tests/"
MYSQL_HUB_IMPORTERS = 20
MYSQL_QUICK_SECONDS = 1
MYSQL_QUICK = "~"
STORE_TESTS_OWN = ("store.tests.test.", "store.tests.test_")


def store_module(path):
    return path[len("src/"):-len(".zig")].replace("/", ".") + "."


def mysql_test_modules(paths, store_test_importers):
    changed = {path for path in paths if path.startswith("src/store/") and path.endswith(".zig")}
    full, quick = set(changed), set()
    for path in changed:
        importers = store_test_importers.get(path, ())
        (quick if len(importers) >= MYSQL_HUB_IMPORTERS else full).update(importers)
    full = {store_module(path) for path in full} | set(MYSQL_ALWAYS)
    if "store.tests." in full:
        full = full - {"store.tests."} | set(STORE_TESTS_OWN)
    quick = {store_module(path) for path in quick} - full
    return sorted(full) + [MYSQL_QUICK + module for module in sorted(quick)]


def mysql_test_names(selection, inventory, root=ROOT):
    times = json.loads((root / STORE_MYSQL_TIMES).read_text(encoding="utf-8"))
    quick = tuple(module.removeprefix(MYSQL_QUICK) for module in selection if module.startswith(MYSQL_QUICK))
    full = tuple(module for module in selection if not module.startswith(MYSQL_QUICK))
    return [name for name in inventory
            if name.startswith(full)
            or name.startswith(quick) and (name not in times or times[name] < MYSQL_QUICK_SECONDS)]


def mysql_leg_tests(paths, contents):
    return sorted(path for path in paths
                  if path.startswith("src/") and path.endswith(".zig")
                  and has_mysql_leg((contents or {}).get(path, ("", ""))[1] or ""))


def revision_contents(paths, base, head):
    return {path: (revision_text(base, path), revision_text(head, path))
            for path in paths
            if path.startswith("src/") or path in (FIXTURE_TABLE, DEPENDENCY_MANIFEST)
            or any(matches(path, patterns) for patterns, _ in CONTENT_RULES.values())}


DIRECT, GRAPH, BROAD = 0, 1, 2
EXTRA_OWN_FILES = {"dispatch-retention-integration": DISPATCH_RETENTION_INPUTS,
                   "deep-modules": ("tests/ci/deep_modules.allow", "tests/ci/deep_modules/*", "build/deep_modules.zig"),
                   "deep-modules-test": ("tests/ci/deep_modules/*", "build/deep_modules.zig"),
                   "host-memory": ("src/codecs/fixtures/image-input/pixel.png",
                                   "tests/ci/host_memory.py", "tests/ci/busy_host.py", "tests/ci/host_history.py",
                                   I + "h2_fixture.py", "tests/ci/loop_cost.py", "tests/ci/mixed_workload.py",
                                   "tests/ci/bash_timing.py", "tests/ci/mysql_cost.py", LOADGEN_ROOT + "*", *MIXED_WORKLOAD_IMPORTS),
                   "host-process-test": (I + "host_process.py",)}
STATEMENT_TABLE = "src/store/rsql_table.zig"
# Zig 0.17.1: the compiler crashes (SEGV) on some collect builds.
STATEMENT_TABLE_TARGETS = ("test-native", "test-store")


def own_patterns(target):
    scripts, executables, owners = FIXTURES.get(target, ((), (), ()))
    own = [*scripts, *executables, *owners, *UNIT_ROOTS.get(target, ()), *EXTRA_OWN_FILES.get(target, ())]
    return tuple(own)


def attribute(path, graph, available, contents=None, fixture_literals=None, reach=None):
    attributes = {}

    def record(target, tier):
        attributes[target] = min(tier, attributes.get(target, BROAD + 1))

    for target in available:
        if matches(path, own_patterns(target)):
            record(target, DIRECT)
    if reach is not None and path.startswith("src/") and path.endswith(".zig"):
        ran = (set().union(*fixture_reach.needs([path], contents or {}, reach)) if reach["fixtures"] is not None
               else set(FIXTURES))
        for target in ran & available:
            record(target, DIRECT)
    selected = select([path], "review", available, graph=graph, contents=contents or {},
                      fixture_literals=fixture_literals, reach=reach)["targets"]
    reached = graph.targets(path) or set()
    rule_named = {target for patterns, checks, *_ in RULES if matches(path, patterns) for target in checks}
    if path in graph.host:
        record("host-memory", GRAPH)
    if path == DEPENDENCY_MANIFEST and contents and DEPENDENCY_MANIFEST in contents:
        packages = changed_dependencies(*contents[DEPENDENCY_MANIFEST])
        linked = package_targets(packages, graph, available) if packages is not None else None
        for target in linked or ():
            record(target, GRAPH)
    for source in selected:
        if source in reached or source in rule_named or (path == DEPENDENCY_MANIFEST and source in graph.links) \
                or (source == "deep-modules" and path.startswith("src/")):
            tier = GRAPH
        else:
            tier = BROAD
        for target in available:
            if covers(target, {source}):
                record(target, tier)
    return attributes


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--base", required=True)
    parser.add_argument("--head", default="HEAD")
    parser.add_argument("--phase", choices=("development", "review"), default="review")
    parser.add_argument("--pr-screens", action="store_true", help="also classify screen evidence for this checkout")
    parser.add_argument("--reach", help="main's fixture reach map (tests/ci/fixture_reach.py fetch); default: fetched into the user cache; none runs every fixture")
    args = parser.parse_args()
    available = set(build_files.steps())
    paths, base = changed_paths(args.base, args.head)
    head = subprocess.check_output(["git", "rev-parse", args.head], text=True).strip()
    reach = fixture_reach.load(args.reach)
    result = select(paths, args.phase, available, contents=revision_contents(paths, base, head), reach=reach)
    result["base"] = base
    result["head"] = head
    if args.pr_screens:
        from pr_shape import screens_required
        result["screens_required"] = screens_required(paths, base=base, graph=tree_graph())
    print(json.dumps(result, indent=2))


if __name__ == "__main__":
    main()
