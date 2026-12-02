#!/bin/sh

transport_report_failure() {
    # A diagnostic failure must keep the build stage's status.
    tail -100 "$2" >&2 || :
    exit "$1"
}

transport_cleanup() {
    cleanup_status=0
    rm -rf "$2" || cleanup_status=$?
    if [ "$1" -ne 0 ]; then exit "$1"; fi
    exit "$cleanup_status"
}
