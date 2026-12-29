from pathlib import Path
import re
import sqlite3


SCHEMA = Path(__file__).resolve().parents[2] / "src/store/schema.zig"
APPLICATION_ID = int(re.search(r"pub const application_id: u32 = (0x[0-9a-f]+);", SCHEMA.read_text())[1], 0)


def script(version_line, wire, answer):
    return f'''#!/bin/sh
store="$HOME/.local/share/rui/store"
state() {{
    case ${{TEST_HOST-}} in
        '') echo unavailable ;;
        busy) echo owned_unavailable ;;
        {wire}) echo ready ;;
        *) echo incompatible ;;
    esac
}}
case "$*" in
    --publish-install*) exec "$RUI_TEST_PUBLISH_HELPER" "$@" ;;
    --installation-path|--installation-path-state)
        [ -z "${{TEST_PATH_FAULT-}}" ] || exit 1
        exec "$RUI_TEST_PUBLISH_HELPER" "$@" ;;
    --installation-facts|--installation-facts" "*)
        [ -z "${{TEST_UNKNOWN_FACTS-}}" ] || exit 1
        if [ -n "${{TEST_FACTS-}}" ]; then printf '%s\\n' "$TEST_FACTS"; exit 0; fi
        exec "$RUI_TEST_PUBLISH_HELPER" "$@" ;;
    --version) echo '{version_line}' ;;
    "defaults inspect")
        [ -z "${{TEST_REPORT_FAULT-}}" ] || exit 1
        host=$(state)
        if [ -z "${{TEST_HOST-}}" ] && [ ! -d "$store" ]; then host=store_unavailable; fi
        printf '{{"version":"1","type":"defaults","changed":false,"store":"%s","store_source":"home","store_available":false,"provider":null,"model":null,"local_credentials":{{"codex":"missing","openai":"missing"}},"openai_key_source":null,"next_session":{{"status":"choose_provider"}},"host":{{"status":"%s"}}}}\\n' "$store" "$host" ;;
    "host status"|"host status --store "*)
        if [ -n "${{TEST_STATUS_LOG-}}" ]; then printf '%s\\n' "$*" >>"$TEST_STATUS_LOG"; fi
        [ -z "${{TEST_REPORT_FAULT-}}" ] || exit 1
        printf '{{"version":"1","type":"host_status","status":"%s"}}\\n' "$(state)"
        [ "$(state)" != incompatible ] ;;
    *) echo '{answer}' ;;
esac
'''


def saved_work(home, schema, *, application_id=APPLICATION_ID, unwritten=False):
    path = Path(home) / ".local/share/rui/store/rui.sqlite3"
    path.parent.mkdir(parents=True, exist_ok=True)
    database = sqlite3.connect(path)
    if unwritten:
        database.execute("PRAGMA journal_mode=WAL")
    database.execute(f"PRAGMA application_id={application_id}")
    database.execute(f"PRAGMA user_version={schema}")
    database.commit()
    if unwritten:
        return database
    database.close()
    return None
