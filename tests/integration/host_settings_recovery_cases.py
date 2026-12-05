"""Exercise settings recovery through the real New Session terminal entry."""
from contextlib import contextmanager
import json
import os
from pathlib import Path
import subprocess
import tempfile

from composer_first_send_cases import connection
from host_process import short_interface_directory, stop_process
from human_cli_fixture import panel_frame
from model_fixture import RUI
from terminal_process import close_pty, open_pty, spawn


def main():
    with tempfile.TemporaryDirectory(prefix="rui-recovery-", dir=Path("/tmp").resolve()) as tmp, short_interface_directory() as interface:
        root = Path(tmp)
        home, directory, workspace = (root / name for name in ("home", "host", "workspace"))
        for path in (home, directory, workspace):
            path.mkdir(mode=0o700)
        data = directory / "history"
        settings = directory / "host.json"
        sign_in = home / "sign-in.json"
        sign_in.write_text("{}")
        sign_in.chmod(0o600)
        document = {"providers": {}, "connections": [connection("alpha")], "retiredConnections": ["historic"],
                    "store": {"sqlite": {"dir": str(data)}}, "interface": {"dir": str(interface)}}
        proven = json.dumps(document).encode()
        malformed = b'{"store":'
        env = dict(HOME=str(home), TERM="xterm-256color", PATH=os.environ["PATH"], LANG="en_US.UTF-8",
                   RUI_CODEX_CREDENTIAL_FILE=str(sign_in))

        def call(*args, at=directory):
            result = subprocess.run([str(RUI), *args, "--store", str(at)], env=env, cwd=workspace,
                                    capture_output=True, timeout=20)
            assert result.returncode == 0, (args, result.stdout, result.stderr)
            return json.loads(result.stdout)

        @contextmanager
        def terminal(at=directory):
            master, slave = open_pty(columns=140, rows=32)
            try:
                process = spawn([str(RUI), "--store", str(at), "--connection", "alpha", "--model", "recovery-model"],
                                env=env, cwd=workspace, stdin=slave, stdout=slave, stderr=slave)
            finally:
                close_pty(slave)
            try:
                yield master
            finally:
                stop_process(process, timeout=5)
                close_pty(master)

        def broken(master, expected_store=data):
            panel_frame(master, lambda frame: "Rui couldn’t start" in frame and "Restore last working settings" in frame
                        and str(expected_store) in frame and str(interface / "rui.sock") in frame)

        def composer(master, key):
            panel_frame(master, lambda frame: "What shall we work on?" in frame and "recovery-model" in frame, key)

        settings.write_bytes(proven)
        settings.chmod(0o600)
        ready = call("host", "start")
        try:
            assert ready["store"] == str(data), ready
            checkpoint = directory / "host.applied"
            loaded_checkpoint = checkpoint.read_bytes()
            prior = call("session", "configure", "--connection", "alpha", "--model", "history-model")["answer"]["session"]
            settings.write_bytes(malformed)
            with terminal() as master:
                broken(master)
                settings.write_bytes(proven)
                composer(master, b"\r")
                other = directory / "unconfirmed-store"
                drifted = {**document, "store": {"sqlite": {"dir": str(other)}}}
                settings.write_text(json.dumps(drifted))
                panel_frame(master, lambda frame: "Send only to the recovered Store" in frame
                            and "What shall we work on?" not in frame, b"Send only to the recovered Store\r")
                assert not other.exists(), "first send used the newly saved Store selection"
                settings.write_bytes(proven)
            assert settings.read_bytes() == proven
            assert call("host", "status")["instance"] == ready["instance"]
            assert len(call("session", "list", "--all")["sessions"]) == 2

            settings.write_bytes(malformed)
            with terminal() as master:
                broken(master)
                composer(master, b"\x1b[B\r")
                settings.write_text(json.dumps(drifted))
                workspace_screen = panel_frame(master, lambda frame: "Settings" in frame and "What shall we work on?" in frame)
                row, line = next((i, line) for i, line in enumerate(workspace_screen.splitlines(), 1) if "Settings" in line)
                col = line.index("Settings") + 1
                click = f"\x1b[<0;{col};{row}M\x1b[<0;{col};{row}m".encode()
                hint = lambda frame: "Sign-in" in frame and "Reopen Rui first" in frame
                panel_frame(master, hint, click)
                panel_frame(master, hint, b"\x1b[B" * 4 + b"\r")
                composer(master, b"\x1b")
                assert not other.exists(), "Sign-in tried to activate a different Store"
                assert sign_in.read_text() == "{}"
                settings.write_bytes(proven)
            assert settings.read_bytes() == proven
            assert call("host", "status")["instance"] == ready["instance"]

            settings.write_bytes(malformed)
            with terminal() as master:
                broken(master)
                panel_frame(master, lambda frame: "Reset Host settings?" in frame and "Back up and reset" in frame,
                            b"\x1b[B\x1b[B\r")
                assert settings.read_bytes() == malformed and not list(directory.glob("host.json.invalid-*"))
                composer(master, b"\x1b[B\r")
            backups = list(directory.glob("host.json.invalid-*"))
            assert len(backups) == 1 and backups[0].read_bytes() == malformed
            assert backups[0].stat().st_mode & 0o777 == 0o600
            reset = json.loads(settings.read_bytes())
            assert reset["store"] == document["store"] and reset["interface"] == document["interface"]
            assert "connections" not in reset
            assert set(reset["retiredConnections"]) == {"historic", "alpha"}
            assert sign_in.read_text() == "{}"
            assert call("host", "status")["instance"] == ready["instance"]
            assert call("session", "inspect", "--session", prior)["session"]["model"] == "history-model"
            assert not (directory / "rui.sqlite3").exists(), "the settings folder became a Store"
            assert checkpoint.read_bytes() == loaded_checkpoint, "attaching to the running Host advanced its checkpoint"
            print("Recovery Retry, Restore and Reset kept the exact Host, history and sign-in")
        finally:
            settings.write_bytes(proven)
            assert call("host", "pause")["retirement"] == "confirmed"

        unknown, new_store = root / "unknown-host", root / "selected-new-store"
        unknown.mkdir(mode=0o700)
        unknown_settings = unknown / "host.json"
        detached_invalid = json.dumps({**document, "interface": {**document["interface"], "lifetime": "stdin"}}).encode()
        unknown_settings.write_bytes(detached_invalid)
        unknown_settings.chmod(0o600)
        cleanup_settings = detached_invalid
        checkpoint = unknown / "host.applied"
        try:
            with terminal(unknown) as master:
                def no_restore(frame):
                    return "Rui couldn’t start" in frame and "Restore last working settings" not in frame

                panel_frame(master, no_restore)
                panel_frame(master, lambda frame: "Choose a Store location" in frame
                            and "Choose a new Store location" in frame, b"\x1b[B\r")
                panel_frame(master, no_restore, b"\r")
                assert unknown_settings.read_bytes() == detached_invalid
                assert not list(unknown.glob("host.json.invalid-*"))
                assert not (unknown / "rui.sqlite3").exists()
                repaired = {**document, "store": {"sqlite": {"dir": str(new_store)}}}
                cleanup_settings = json.dumps(repaired).encode()
                unknown_settings.write_bytes(cleanup_settings)
                panel_frame(master, lambda frame: "Confirm Store location" in frame and "Create a new Store here" in frame
                            and str(new_store) in frame and str(interface / "rui.sock") in frame, b"\r")
                assert not new_store.exists() and not (interface / "rui.sock").exists() and not checkpoint.exists()
                composer(master, b"\x1b[B\r")
                assert call("host", "status", at=unknown)["store"] == str(new_store)
                assert (new_store / "rui.sqlite3").is_file() and not (unknown / "rui.sqlite3").exists()
            first_checkpoint = checkpoint.read_bytes()
            assert checkpoint.stat().st_mode & 0o777 == 0o600
            prior = call("session", "configure", "--connection", "alpha", "--model", "cold-history", at=unknown)["answer"]["session"]
            assert call("host", "pause", at=unknown)["retirement"] == "confirmed"

            moved_store = root / "moved-store"
            unknown_settings.write_bytes(malformed)
            with terminal(unknown) as master:
                broken(master, new_store)
                cleanup_settings = json.dumps({**document, "store": {"sqlite": {"dir": str(moved_store)}}}, indent=2).encode()
                unknown_settings.write_bytes(cleanup_settings)
                panel_frame(master, lambda frame: "Confirm Store location" in frame and "Create a new Store here" in frame
                            and str(moved_store) in frame and str(interface / "rui.sock") in frame, b"\r")
                assert not moved_store.exists() and checkpoint.read_bytes() == first_checkpoint
                composer(master, b"\x1b[B\r")
            moved = call("host", "status", at=unknown)
            assert moved["store"] == str(moved_store)
            assert (moved_store / "rui.sqlite3").is_file()
            moved_checkpoint = checkpoint.read_bytes()
            assert moved_checkpoint != first_checkpoint
            unknown_settings.write_bytes(malformed)
            with terminal(unknown) as master:
                broken(master, moved_store)
                composer(master, b"\x1b[B\r")
            assert unknown_settings.read_bytes() == cleanup_settings, "Restore did not use the exact moved-Store document"
            assert checkpoint.read_bytes() == moved_checkpoint
            assert call("host", "status", at=unknown)["instance"] == moved["instance"]
            assert call("host", "pause", at=unknown)["retirement"] == "confirmed"
            cleanup_settings = json.dumps(repaired).encode()
            unknown_settings.write_bytes(cleanup_settings)
            assert call("host", "start", at=unknown)["store"] == str(new_store)
            assert call("session", "inspect", "--session", prior, at=unknown)["session"]["model"] == "cold-history"
            print("Cold recovery created only confirmed Stores and restored the latest proven settings after a move")
        finally:
            if (interface / "rui.sock").is_socket():
                unknown_settings.write_bytes(cleanup_settings)
                assert call("host", "pause", at=unknown)["retirement"] == "confirmed"


if __name__ == "__main__":
    main()
