import json
import os
import pathlib
import subprocess

import host_process
from human_cli_fixture import overview_frame, overview_title, terminal_exit
from product_defaults import DEFAULTS, compaction_trigger, start_effort
import settings_fixture
from settings_first_send_fixture import first_chat_message
from typescript_configure_fixture import typescript_configure_witness
from terminal_process import close_pty, open_pty, spawn


def empty_creation(binary, root, store_settings, env):
    root = pathlib.Path(root)
    root.mkdir(mode=0o700)
    home, workspace = root / "home", root / "workspace"
    home.mkdir(mode=0o700)
    workspace.mkdir(mode=0o700)
    config = home / ".config/rui"
    config.mkdir(parents=True, mode=0o700)
    fixture_key = "sk-empty-creation-fixture"
    key_file = config / "openai.key"
    key_file.write_text(fixture_key + "\n")
    key_file.chmod(0o600)
    clean = dict(env, HOME=str(home))
    for name in ("RUI_STORE", "RUI_ADDRESS", "RUI_SENDER_HANDLE", "RUI_RUNTIME_DIR"):
        clean.pop(name, None)
    binding = {"connection": "openai", "model": DEFAULTS.recommended_model, "workspace": str(workspace)}
    expected = {
        "tools": sorted(DEFAULTS.tools.split(",")),
        "loaded_tools": sorted(DEFAULTS.tools.split(",")),
        "permission_mode": DEFAULTS.permission_mode,
        "reasoning_effort": start_effort(binding["model"]),
        "compaction_trigger": str(compaction_trigger(binding["connection"], binding["model"])),
    }

    def check_defaults(report):
        saved = report["session"]
        assert {name: saved[name] for name in binding} == binding, saved
        assert {name: saved[name] for name in expected} == expected, saved
        return {name: value for name, value in saved.items() if name not in ("reference", "created_at")}

    def check_empty(report):
        assert report["first_message"] is None and report["pending_messages"] == "0", report
        return check_defaults(report)

    with host_process.short_interface_directory() as runtime:
        clean["RUI_RUNTIME_DIR"] = str(runtime)
        if "sqlite" in store_settings:
            placement = subprocess.run([str(binary), "host", "set", "--store", store_settings["sqlite"]["dir"],
                                        "interface.dir", str(runtime)], env=clean, cwd=workspace,
                                       text=True, capture_output=True, timeout=20)
            assert placement.returncode == 0, placement
        document = {
            "store": store_settings,
            "interface": {"dir": str(runtime), "lifetime": "stdin"},
            "execution": {"paused": True},
            "providers": {"openai": {"endpoint": "https://api.openai.com/v1/responses",
                                      "key": {"value": fixture_key}}},
        }
        report, requests = typescript_configure_witness(
            "empty-creation.ts", {"binary": str(binary), "settings": document, "binding": binding},
            env=clean, cwd=workspace, timeout=40)
        assert len(requests) == 1 and requests[0]["configuration"] == binding, requests
        resolved = check_empty(report)

        host = subprocess.Popen([str(binary), "host", "serve", "--settings", "-"], env=clean,
                                stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        def close_host():
            try:
                host_process.close_stdin(host)
                assert host.wait(timeout=30) == 0, settings_fixture.output(host)
            finally:
                host_process.stop_process(host)

        try:
            host.stdin.write(settings_fixture.frame(document))
            host.stdin.flush()
            sock = runtime / "rui.sock"
            settings_fixture.wait_for_host(sock, "", host)
            store = settings_fixture.host_info(sock, "")["store"]

            def invoke(*args):
                result = subprocess.run([str(binary), *map(str, args)], env=clean, cwd=workspace,
                                        text=True, capture_output=True, timeout=20)
                assert result.returncode == 0, (args, result)
                return json.loads(result.stdout)

            def inspect(session):
                return invoke("session", "inspect", "--store", store, "--session", session)

            record = root / "cli.json"
            cli = invoke("session", "configure", "--store", store, "--record", record, "--key", "empty-creation:cli",
                         "--connection", binding["connection"], "--model", binding["model"], "--workspace", workspace)
            assert json.loads(record.read_text())["configuration"] == binding
            assert check_empty(inspect(cli["context"]["session"])) == resolved

            master, slave = open_pty()
            caller = None
            try:
                caller = spawn([str(binary), "--store", store, "--connection", binding["connection"],
                                "--model", binding["model"]], cwd=workspace, env=clean,
                               stdin=slave, stdout=slave, stderr=subprocess.PIPE)
                overview_frame(master, overview_title)
                configuration, session = first_chat_message(
                    master, invoke, store, config / "requests")
                assert configuration == binding, configuration
                report = inspect(session)
                assert report["pending_messages"] == "1", report
                assert check_defaults(report) == resolved
                os.write(master, b"\x04")
                _, errors = terminal_exit(caller, master)
                assert caller.wait(timeout=5) == 0, errors
            finally:
                host_process.dispose_all(
                    lambda: host_process.stop_process(caller, timeout=5) if caller is not None else None,
                    lambda: close_pty(master), lambda: close_pty(slave))
        finally:
            host_process.dispose_all(close_host)
    print("creation defaults: CLI and TypeScript Configure match the TUI first Message")
