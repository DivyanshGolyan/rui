#!/usr/bin/env python3
import sys

import host_process

GROUPS = ("smoke", "groups", "counts", "clicks", "keyboard", "tree_counts")


def smoke():
    from overview_fixture import world
    with world("smoke") as w, w.overview() as screen:
        shown = screen.contains("Chats  Archived")
        assert "Settings" in shown and "What shall we work on?" not in shown, shown
        assert "enter open" not in shown and "New chat" not in shown, shown
    print("overview smoke: an empty Store's overview opens on a PTY", flush=True)


def main():
    selected = sys.argv[2] if len(sys.argv) > 2 else None
    assert selected in (None, *GROUPS), (selected, GROUPS)
    for group in GROUPS:
        if selected not in (None, group):
            continue
        if group == "smoke":
            smoke()
        else:
            __import__(f"overview_{group}_cases").cases()
        print(f"overview integration: {group} passed", flush=True)


if __name__ == "__main__":
    host_process.enter()
    main()
