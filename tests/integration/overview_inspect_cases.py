import difflib
import json
import threading

import model_fixture as fixture
from host_process import wait_for
from overview_fixture import world


def answer(name, text):
    return fixture.sse_answer(f"{name}-answer", f"{name}-reasoning", f"{name}-message", text)[0]


def finished(report):
    return report["work"]["state"]["kind"] == "finished"


def settled_inspection(w, session):
    return wait_for(lambda: w.inspect(session), "finished Session and retired Host resources", timeout=60,
                    ready=lambda report: finished(report) and report["execution"]["custody_occupied"] == "0"
                    and report["execution"]["scratch_used_bytes"] == "0")


def assert_inspection_unchanged(before, after):
    assert after == before, "\n" + "".join(difflib.unified_diff(
        json.dumps(before, indent=2, sort_keys=True).splitlines(keepends=True),
        json.dumps(after, indent=2, sort_keys=True).splitlines(keepends=True),
        fromfile="before", tofile="after"))


def inspection_waits_for_host_retirement():
    release = threading.Event()
    observed = threading.Event()
    responses = {"old task": answer("old", "Old answer retained"),
                 "held task": (answer("held", "Held answer"), release)}
    with world("inspect-retirement", responses) as w:
        try:
            old = w.session("--label", "Old unchanged")
            w.run("session", "send", "--store", w.store, "--session", old, input="old task")
            before = settled_inspection(w, old)
            held = w.session("--label", "Held work")
            w.run("session", "send", "--store", w.store, "--session", held, input="held task")
            busy = wait_for(lambda: w.inspect(old), "unrelated Host custody", timeout=60,
                            ready=lambda report: report["execution"]["custody_occupied"] != "0")
            assert busy != before
            assert {**busy, "execution": before["execution"]} == before

            class Observer:
                def inspect(self, session):
                    report = w.inspect(session)
                    if report["execution"]["custody_occupied"] != "0":
                        observed.set()
                    return report

            def release_after_observation():
                if observed.wait(30):
                    release.set()

            thread = threading.Thread(target=release_after_observation, daemon=True)
            thread.start()
            after = settled_inspection(Observer(), old)
            thread.join(timeout=30)
            assert observed.is_set() and not thread.is_alive()
            assert_inspection_unchanged(before, after)
        finally:
            release.set()
    print("overview inspect: finished Session reports wait for unrelated Host custody to retire", flush=True)


def cases():
    inspection_waits_for_host_retirement()
